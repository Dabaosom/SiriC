#define _XOPEN_SOURCE 700
#import "SiriBridge.h"
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <stdarg.h>
#include <string.h>
#include <dlfcn.h>
#include <signal.h>
#include <ucontext.h>
#include <sys/time.h>
#include <sys/stat.h>
#include <errno.h>
#include <time.h>
#include <unistd.h>
#include <fcntl.h>
#include <dirent.h>

// ============ 日志（纯 C） ============
// 通道：32 槽 notify，com.doubao.nd2test 还原后写 /var/mobile/Documents/aiassist/text.log

#define NB_SLOT 32

static int g_tok[NB_SLOT];
static int g_tokFlush = -1;
static unsigned long long g_seq = 1;
static int g_notifyReady = 0;
static int (*p_reg)(const char *, int *) = 0;
static int (*p_set)(int, unsigned long long) = 0;
static int (*p_post)(const char *) = 0;

static void sbNotifyInit(void) {
    if (g_notifyReady) return;
    p_reg = (int (*)(const char *, int *))dlsym(RTLD_DEFAULT, "notify_register_check");
    p_set = (int (*)(int, unsigned long long))dlsym(RTLD_DEFAULT, "notify_set_state");
    p_post = (int (*)(const char *))dlsym(RTLD_DEFAULT, "notify_post");
    if (!p_reg || !p_set || !p_post) return;
    char nm[48];
    for (int i = 0; i < NB_SLOT; i++) {
        g_tok[i] = -1;
        snprintf(nm, sizeof nm, "com.doubao.t%d", i);
        p_reg(nm, &g_tok[i]);
    }
    p_reg("com.doubao.tflush", &g_tokFlush);
    if (g_tokFlush >= 0) g_notifyReady = 1;
}

static void sbStageMarker(unsigned long long v) {
    int tok = -1;
    if (!p_reg) {
        p_reg = (int (*)(const char *, int *))dlsym(RTLD_DEFAULT, "notify_register_check");
        p_set = (int (*)(int, unsigned long long))dlsym(RTLD_DEFAULT, "notify_set_state");
        p_post = (int (*)(const char *))dlsym(RTLD_DEFAULT, "notify_post");
    }
    if (!p_reg || !p_set || !p_post) return;
    if (p_reg("com.doubao.stage", &tok) != 0 || tok < 0) return;
    p_set(tok, v);
    p_post("com.doubao.stage");
}

static pthread_mutex_t g_wmu = PTHREAD_MUTEX_INITIALIZER;

// 调用方已持有 g_wmu 时的真实发送（每条 32 字符一批，每批 250ms）
static void sbWriteTextUnlocked(const char *s) {
    if (!s) return;
    const unsigned char *p = (const unsigned char *)s;
    while (*p) {
        unsigned long cps[NB_SLOT];
        int nc = 0;
        while (*p && nc < NB_SLOT) {
            unsigned long cp = 0;
            if (p[0] < 0x80) { cp = p[0]; p += 1; }
            else if ((p[0] & 0xE0) == 0xC0) { cp = ((p[0] & 0x1F) << 6) | (p[1] & 0x3F); p += 2; }
            else if ((p[0] & 0xF0) == 0xE0) { cp = ((p[0] & 0x0F) << 12) | ((p[1] & 0x3F) << 6) | (p[2] & 0x3F); p += 3; }
            else { cp = ((p[0] & 0x07) << 18) | ((p[1] & 0x3F) << 12) | ((p[2] & 0x3F) << 6) | (p[3] & 0x3F); p += 4; }
            cps[nc++] = cp;
        }
        for (int i = 0; i < NB_SLOT; i++) {
            if (g_tok[i] < 0) continue;
            unsigned long cp = (i < nc) ? cps[i] : 0UL;
            p_set(g_tok[i], g_seq * 2097152ULL + (unsigned long long)cp);
        }
        p_set(g_tokFlush, g_seq);
        p_post("com.doubao.tflush");
        g_seq++;
        usleep(250000);
    }
}

// 1.6.37：notify 通道依赖 notifd，整机重启后它就不写文件了，日志全盲。
// 所以加一条完全独立的文件通道：直接 fopen 追加，不走 notify。
// SpringBoard 在 RootHide 的 jbroot 视图里，写 /var/mobile/Documents/aiassist/text.log
// 会落到 jbroot 那份（root 侧从 .jbroot-*/var/mobile/Documents/aiassist/text.log 读）。
static int g_lfInit = 0;
static FILE *g_lfArr[6] = {0};

static void sbFileOpen(void) {
    if (g_lfInit) return;
    g_lfInit = 1;
    char homePath[420];
    const char *hp = getenv("HOME");
    const char *cand[6];
    int nc = 0;
    cand[nc++] = SB_HOME_DIR "/sb.log";          // 1.6.39：sb.conf 同目录，已验证可读写
    cand[nc++] = "/var/mobile/Documents/aiassist/text.log";
    if (hp && *hp) {
        snprintf(homePath, sizeof homePath, "%s/Documents/sb.log", hp);
        cand[nc++] = strdup(homePath);
    }
    if (hp && *hp) {
        snprintf(homePath, sizeof homePath, "%s/Library/Caches/sb.log", hp);
        cand[nc++] = strdup(homePath);
    }
    cand[nc++] = "/var/mobile/Containers/Data/Application/E2865C3B-E526-43CF-AAC0-2AD87C0C18AC/Documents/sb_sb.log";
    cand[nc++] = NULL;
    for (int i = 0; i < nc; i++) {
        g_lfArr[i] = fopen(cand[i], "a");
    }
}

static void sbFileWrite(const char *s) {
    if (!s) return;
    sbFileOpen();
    for (int i = 0; i < 6; i++) {
        if (!g_lfArr[i]) continue;
        fprintf(g_lfArr[i], "%s\n", s);
        fflush(g_lfArr[i]);
    }
}

// 阻塞写：仅后台写线程与崩溃取证使用（会占住写锁若干百毫秒）
static void sbWriteText(const char *s) {
    if (!s) return;
    sbNotifyInit();
    pthread_mutex_lock(&g_wmu);
    sbFileWrite(s);                          // 文件通道，与 notify 无关
    if (g_notifyReady) sbWriteTextUnlocked(s);
    pthread_mutex_unlock(&g_wmu);
}

#define QN 512
static char *g_q[QN];
static int g_qh = 0, g_qt = 0;
static pthread_mutex_t g_qm = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_qc = PTHREAD_COND_INITIALIZER;
static int g_logStarted = 0;

static void *sbLogThread(void *a) {
    (void)a;
    for (;;) {
        pthread_mutex_lock(&g_qm);
        while (g_qh == g_qt) pthread_cond_wait(&g_qc, &g_qm);
        char *s = g_q[g_qh];
        g_q[g_qh] = NULL;
        g_qh = (g_qh + 1) % QN;
        pthread_mutex_unlock(&g_qm);
        sbWriteText(s);
        free(s);
    }
    return NULL;
}

static void sbEnqueue(const char *s) {
    if (!s || !*s) return;
    if (!g_logStarted) {
        g_logStarted = 1;
        pthread_t th;
        if (pthread_create(&th, NULL, sbLogThread, NULL) == 0) pthread_detach(th);
    }
    char *dup = strdup(s);
    if (!dup) return;
    pthread_mutex_lock(&g_qm);
    int next = (g_qt + 1) % QN;
    if (next == g_qh) { free(g_q[g_qh]); g_q[g_qh] = NULL; g_qh = (g_qh + 1) % QN; }
    g_q[g_qt] = dup;
    g_qt = next;
    pthread_cond_signal(&g_qc);
    pthread_mutex_unlock(&g_qm);
}

// 毫秒时间戳（相对首条日志），用于判读「识别 → 请求 → 响应 → 原生 AddViews → 窗口消失」的精确先后
static long long sbMs(void) {
    struct timeval tv;
    gettimeofday(&tv, NULL);
    long long now = (long long)tv.tv_sec * 1000LL + (long long)(tv.tv_usec / 1000);
    static long long t0 = 0;
    if (t0 == 0) t0 = now;
    return now - t0;
}

// 1.8.44：日志行改成「月-日 时:分:秒.毫秒 +进程内毫秒」。
// 以前只有 +Nms，SpringBoard 一重启就归零，同一个 sb.log 里新旧两段交错，看着很乱。
static void sbStamp(char *dst, int sz) {
    struct timeval tv;
    gettimeofday(&tv, NULL);
    struct tm tmv;
    time_t t = tv.tv_sec;
    localtime_r(&t, &tmv);
    char hms[40];
    strftime(hms, sizeof hms, "%m-%d %H:%M:%S", &tmv);
    snprintf(dst, (size_t)sz, "%s.%03d +%lldms", hms, (int)(tv.tv_usec / 1000), sbMs());
}

static int g_logBooted = 0;

static void sbBootOnce(void) {
    if (g_logBooted) return;
    g_logBooted = 1;
    char st[64], bl[160];
    struct timeval tv;
    gettimeofday(&tv, NULL);
    struct tm tmv;
    time_t t = tv.tv_sec;
    localtime_r(&t, &tmv);
    strftime(st, sizeof st, "%m-%d %H:%M:%S", &tmv);
    snprintf(bl, sizeof bl, "=== BOOT %s ===", st);
    sbEnqueue(bl);
}

void SBLogF(const char *fmt, ...) {
    char body[512], buf[600], st[80];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(body, sizeof body, fmt, ap);
    va_end(ap);
    sbBootOnce();
    sbStamp(st, (int)sizeof st);
    snprintf(buf, sizeof buf, "%s %s", st, body);
    sbEnqueue(buf);
}

// 同步日志：1.4.8 起只入队、不发送 —— 任何调用线程（含主线程）都不再被 notify 通道阻塞。
void SBLogSync(const char *fmt, ...) {
    char body[512], buf[600], st[80];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(body, sizeof body, fmt, ap);
    va_end(ap);
    sbBootOnce();
    sbStamp(st, (int)sizeof st);
    snprintf(buf, sizeof buf, "%s %s", st, body);
    sbEnqueue(buf);
}

// 崩溃取证专用：真的写完才返回（会占住写锁）。只用在 SIG 处理与提交指令前一瞬间。
void SBLogCrit(const char *fmt, ...) {
    char body[512], buf[600], st[80];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(body, sizeof body, fmt, ap);
    va_end(ap);
    sbBootOnce();
    sbStamp(st, (int)sizeof st);
    snprintf(buf, sizeof buf, "%s %s", st, body);
    sbWriteText(buf);
}

// ============ 运行时常量（禁止编译器字面量） ============

id SBMsgC(id obj, const char *sel) {
    if (!obj) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(obj, sel_registerName(sel));
}

id SBStr(const char *s) {
    static Class c;
    if (!c) c = objc_getClass("NSString");
    return ((id (*)(id, SEL, const char *))objc_msgSend)(
        (id)c, sel_registerName("stringWithUTF8String:"), s ? s : "");
}

id SBArr1(id o) {
    static Class c;
    if (!c) c = objc_getClass("NSArray");
    if (!o) return ((id (*)(id, SEL))objc_msgSend)((id)c, sel_registerName("array"));
    // 单参数，非变参：arrayWithObject:
    return ((id (*)(id, SEL, id))objc_msgSend)(
        (id)c, sel_registerName("arrayWithObject:"), o);
}

id SBDict2(id v1, id k1, id v2, id k2) {
    static Class c;
    if (!c) c = objc_getClass("NSMutableDictionary");
    id d = ((id (*)(id, SEL))objc_msgSend)((id)c, sel_registerName("dictionary"));
    if (!d) return nil;
    if (v1 && k1) ((void (*)(id, SEL, id, id))objc_msgSend)(
        d, sel_registerName("setObject:forKey:"), v1, k1);
    if (v2 && k2) ((void (*)(id, SEL, id, id))objc_msgSend)(
        d, sel_registerName("setObject:forKey:"), v2, k2);
    return d;
}

BOOL SBClassIs(id o, const char *clsName) {
    if (!o) return NO;
    Class c = object_getClass(o);
    const char *n = c ? class_getName(c) : NULL;
    if (!n) return NO;
    if (strcmp(n, clsName) == 0) return YES;
    // 子类也算（NSString/NSArray 常见簇）
    Class want = objc_getClass(clsName);
    while (c) {
        if (c == want) return YES;
        c = class_getSuperclass(c);
    }
    return NO;
}

BOOL SBHasClassC(const char *name) { return objc_getClass(name) != Nil; }

BOOL SBHasSelC(id obj, const char *sel) {
    if (!obj) return NO;
    return ((BOOL (*)(id, SEL, SEL))objc_msgSend)(
        obj, sel_registerName("respondsToSelector:"), sel_registerName(sel));
}

BOOL SBSetC(id obj, const char *sel, id value) {
    if (!obj || !value) return NO;
    if (!SBHasSelC(obj, sel)) return NO;
    ((void (*)(id, SEL, id))objc_msgSend)(obj, sel_registerName(sel), value);
    return YES;
}

id SBNewC(const char *clsName) {
    Class c = objc_getClass(clsName);
    if (!c) return nil;
    id o = ((id (*)(id, SEL))objc_msgSend)((id)c, sel_registerName("alloc"));
    if (!o) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(o, sel_registerName("init"));
}

id SBUUIDStr(void) {
    static Class c;
    if (!c) c = objc_getClass("NSUUID");
    id u = ((id (*)(id, SEL))objc_msgSend)((id)c, sel_registerName("UUID"));
    id s = SBMsgC(u, "UUIDString");
    return SBMsgC(s, "lowercaseString");
}

// ============ 运行时空 block（reply 参数用） ============
// 不使用 block 字面量：isa/invoke 全部运行时落地。

typedef struct { unsigned long reserved; unsigned long size; void *copy; void *dispose; } SBBlkDesc;
typedef struct {
    void *isa;
    int flags;
    int reserved;
    void *invoke;
    SBBlkDesc *desc;
} SBBlk;

static SBBlk g_noopBlk;
static SBBlkDesc g_noopDesc;

static void sbNoopInvoke(void *blkSelf) {
    (void)blkSelf;
    SBLog("NOOP invoked");
}

// 用与 objc_msgSend 相同的方式给数据指针补 PAC 签名：
//   上下文 = 对象地址 | 0x6ae1<<48（obj 里 isa 的认证判别值，与 movk 一致）
static void *sbSignAsda(void *ptr, void *ctx) {
    void *p = ptr;
    __asm__ volatile(
        "mov x16, %[p]\n\t"
        "mov x10, %[c]\n\t"
        ".word 0xdac10950\n\t"          // pacda x16, x10（arm64 切片无 pauth 也能汇编）
        "mov %[p], x16\n\t"
        : [p] "+r"(p)
        : [c] "r"(ctx)
        : "x10", "x16", "memory");
    return p;
}

static void *sbSignAsia(void *ptr, void *ctx) {
    void *p = ptr;
    __asm__ volatile(
        "mov x16, %[p]\n\t"
        "mov x10, %[c]\n\t"
        ".word 0xdac10150\n\t"          // pacia x16, x10
        "mov %[p], x16\n\t"
        : [p] "+r"(p)
        : [c] "r"(ctx)
        : "x10", "x16", "memory");
    return p;
}

void *SBMakeNoopBlock(void) {
    // 真 clang block；RootHide 注入时 dyld 的认证重定位没执行，
    // 静态对象的 isa 是裸指针，这里替 dyld 把 isa 的签名补上。
    void (^blk)(void) = ^{
        SBLog("NOOP invoked");
    };
    void *rawIsa = *(void **)blk;
    SBBlk *copy = (SBBlk *)malloc(sizeof(SBBlk));
    if (!copy) return NULL;
    memcpy(copy, (const void *)blk, sizeof(SBBlk));
    void *ctx = (void *)((uintptr_t)copy | (0x6ae1ULL << 48));
    void *rawIsaClean = (void *)((uintptr_t)rawIsa & 0x000000ffffffffffULL);
    copy->isa = sbSignAsda(rawIsaClean, ctx);
    // invoke：A 密钥 + 字段地址（系统为 ldr x9,[x8,#0x10]! → blraa x9,x8）。
    // chained-fixup 条目的高位是编码位，必须先剥掉再签名（40 位掩码，
    // 同时兼容共享缓存类指针与本 dylib 地址）。
    void *rawInvoke = (void *)((uintptr_t)copy->invoke & 0x000000ffffffffffULL);
    copy->invoke = sbSignAsia(rawInvoke, (void *)&copy->invoke);
    SBLogSync("NOOP blk=%p rawisa=%p signed=%p", (void *)copy, rawIsa, copy->isa);
    SBLogSync("NOOP invoke raw=%p signed=%p", rawInvoke, copy->invoke);
    return (void *)copy;
}

// ============ 主链路 ============

static void sbConstructProbe(void);

static BOOL g_busy = NO;
// 1.6.18：g_busy 是「我们这一轮在途」（吞原生指令、按住关窗都看它），
// 而 g_reqBusy 只负责「AI 请求是否还没回来」的并发互斥 —— 两者混用会让
// 一条卡住的快捷指令把后续所有语音请求都按 REQ busy drop 丢掉。
static BOOL g_reqBusy = NO;
static time_t g_pendAt = 0;
// 1.6.19：答案一提交 g_busy 就清了，但此时还在念。打断必须看「本轮是否还在屏幕上」，
// 这个标志由提交处置 YES、viewWillDisappear 置 NO。
static BOOL g_onScreen = NO;
void SBTurnOnScreen(BOOL v) { g_onScreen = v; }
BOOL SBAIPending(void) { return g_busy; }
void SBAISetPending(BOOL v) { g_busy = v; g_pendAt = v ? time(NULL) : 0; }
static int g_gen = 0;

// 1.8.60：轮次号对外只读，异步动作（快捷指令、开 App、开链接）要带着自己那一轮的号回来，
// 回来时如果用户已经说了下一句，就丢掉，别再往新窗口里塞上一轮的话。
int SBGenNow(void) { return g_gen; }
// 任务账本的前向声明（定义在下面，SBAbandonTurn 先用）
void SBTaskReset(const char *why);

// 新一句用户话进来时先弃掉上一轮：作废在途答案、取消网络、放行回执、清 busy。
// 用户接着说「今天几号」这类原生问题时，上一轮 AI 的答案不能再补进来。
void SBAbandonTurn(const char *why) {
    // 1.8.155：新一句话进来，先把还没念完的播报掐掉，别和这轮的回复叠音。
    SBTTSSpeakStop();
    if (g_busy || g_reqBusy) {
        SBLogSync("TURN abandon (%s) busy=%d req=%d", why ? why : "-", g_busy ? 1 : 0, g_reqBusy ? 1 : 0);
        SBNetCancel();
        SBFlushHeldReply();
        g_busy = NO;
        g_reqBusy = NO;
        g_onScreen = NO;
        SBAISetPending(NO);
    } else {
        SBLogSync("TURN new (%s)", why ? why : "-");
    }
    SBTaskReset("new turn");
    g_gen++;
}

// ============ 1.8.61 最小任务账本 ============
// 目的只有一个：让「这一轮到底在干什么、干了多久」有唯一一处记录，替掉散落的
// g_busy / g_reqBusy / g_pendAt 三个标志各说各话。状态只留四个：
//   1=planning（在等模型） 2=executing（在动屏幕） 3=responding（在交答案） 0=idle
#define SB_TASK_TMO_SEC 25
static unsigned long g_taskSeq = 0;
static unsigned long g_taskId = 0;
static int g_taskState = 0;
static time_t g_taskAt = 0;

unsigned long SBTaskStart(const char *what, int state) {
    g_taskId = ++g_taskSeq;
    g_taskState = state;
    g_taskAt = time(NULL);
    SBLogSync("TASK #%lu start %s state=%d", g_taskId, what ? what : "-", state);
    return g_taskId;
}
void SBTaskState(int st, const char *note) {
    g_taskState = st;
    g_taskAt = time(NULL);
    SBLogSync("TASK #%lu state=%d %s", g_taskId, st, note ? note : "");
}
void SBTaskReset(const char *why) {
    if (g_taskState) SBLogSync("TASK #%lu reset (%s)", g_taskId, why ? why : "-");
    g_taskState = 0;
    g_taskAt = 0;
}
int SBTaskStateNow(void) { return g_taskState; }
int SBTaskExpired(void) {
    if (!g_taskState || !g_taskAt) return 0;
    return (time(NULL) - g_taskAt) > SB_TASK_TMO_SEC;
}
static int g_probed = 0;

typedef struct { id conn; int gen; id answer; id err; id prompt; } SBJob;

// ============ 多轮上下文（1.6.5）============
// Siri 的对话上下文存在 assistantd 的服务端会话里，我们注入的 ACE 不在那里面，
// 所以历史只能自己留：保留最近 4 轮问答，超过 90 秒视为新会话（Siri 一轮交互很短，
// 隔久了接上一句会答非所问）。
#define SB_CTX_MAX 4
#define SB_CTX_GAP 90

static id g_cxUser[SB_CTX_MAX];
static id g_cxAns[SB_CTX_MAX];
static int g_cxN = 0;
static time_t g_cxLast = 0;

// 1.8.101：最近一次动作落脚的 App（只记我们自己打开/回桌面的），供下一句 prompt 用。
// 用户「去拼多多…」→「奶茶」这种跨句场景，模型以前完全不知道手机停在哪个 App，
// 只能靠猜（于是把「奶茶」猜成了打开美团）。
static char g_actApp[64] = "";
static time_t g_actAppAt = 0;
static pthread_mutex_t g_cxLock = PTHREAD_MUTEX_INITIALIZER;

void SBNoteActApp(const char *name) {
    if (!name) return;
    size_t n = strlen(name);
    if (n >= sizeof g_actApp) n = sizeof g_actApp - 1;
    if (n) memcpy(g_actApp, name, n);
    g_actApp[n] = 0;
    g_actAppAt = time(NULL);
    SBLogSync("CTX actApp=%s", g_actApp[0] ? g_actApp : "home");
}

const char *SBActAppName(void) {
    if (!g_actApp[0]) return "";
    if (time(NULL) - g_actAppAt > 1200) return "";   // 超过 20 分钟当无效
    return g_actApp;
}

static void sbCtxClear(void) {
    pthread_mutex_lock(&g_cxLock);
    for (int i = 0; i < g_cxN; i++) {
        if (g_cxUser[i]) { SBMsgC(g_cxUser[i], "release"); g_cxUser[i] = nil; }
        if (g_cxAns[i]) { SBMsgC(g_cxAns[i], "release"); g_cxAns[i] = nil; }
    }
    g_cxN = 0;
    pthread_mutex_unlock(&g_cxLock);
}

static void sbCtxAppend(id prompt, id answer) {
    if (!prompt || !answer) return;
    const char *a = (const char *)SBMsgC(answer, "UTF8String");
    if (!a || !*a) return;
    // 1.6.23：回答留前 800 字节进历史，且尽量切在句末，别把一句话砍成半句
    id keep = answer;
    NSUInteger len = [answer length];
    if (len > 800) {
        id cut = ((id (*)(id, SEL, unsigned long))objc_msgSend)(answer,
            sel_registerName("substringToIndex:"), 800UL);
        if (cut) {
            // 从尾部往前找最近的句末标点（中文 3 字节，用字符串查找即可）
            const char *cs = (const char *)SBMsgC(cut, "UTF8String");
            if (cs) {
                size_t cutLen = 0;
                for (size_t i = strlen(cs); i > 0; i--) {
                    if (!strncmp(cs + i - 3, "。", 3) || !strncmp(cs + i - 3, "！", 3) ||
                        !strncmp(cs + i - 3, "？", 3)) { cutLen = i; break; }
                }
                if (cutLen > 200) {
                    id t2 = NULL;
                    char *tmp = strndup(cs, cutLen);
                    if (tmp) { t2 = SBStr(tmp); free(tmp); }
                    if (t2) cut = t2;
                }
            }
        }
        if (cut) keep = cut;
    }
    pthread_mutex_lock(&g_cxLock);
    if (g_cxN >= SB_CTX_MAX) {
        if (g_cxUser[0]) SBMsgC(g_cxUser[0], "release");
        if (g_cxAns[0]) SBMsgC(g_cxAns[0], "release");
        for (int i = 1; i < SB_CTX_MAX; i++) { g_cxUser[i-1] = g_cxUser[i]; g_cxAns[i-1] = g_cxAns[i]; }
        g_cxN = SB_CTX_MAX - 1;
    }
    g_cxUser[g_cxN] = SBMsgC(prompt, "copy");
    g_cxAns[g_cxN] = SBMsgC(keep, "copy");
    g_cxN++;
    g_cxLast = time(NULL);
    int cn = g_cxN;
    pthread_mutex_unlock(&g_cxLock);
    SBLogSync("CTX append n=%d", cn);
}

// 1.8.101：给「动作轮」用的入口——把用户原话 + 一句动作摘要存进历史。
// 以前只有闲聊轮调 sbCtxAppend，执行动作的轮次整轮不进历史，下一句就断链了。
static void sbCtxAppendText(const char *q, const char *a) {
    if (!q || !*q || !a || !*a) return;
    id p = SBStr(q);
    id an = SBStr(a);
    if (p && an) sbCtxAppend(p, an);
}

// ============ 长期记忆（1.6.23）============
// 1.6.25：改放 /var/mobile/Library/SiriBridge/。原来放 Documents 下，SpringBoard 里 fopen 失败
// （RootHide 的视图隔离 + 沙盒），日志里一直是 MEM none / CONF none。Library 是 SpringBoard 自己的目录，稳定可读写。
#define SB_MEM_PATH SB_HOME_DIR "/memory.txt"
#define SB_MEM_OLD  "/var/mobile/Documents/aiassist/memory.txt"
#define SB_MEM_MAX 8
#define SB_MEM_LEN 160

static char g_mem[SB_MEM_MAX][SB_MEM_LEN];
static int g_memN = -1;

static void sbMemLoad(void) {
    if (g_memN >= 0) return;
    g_memN = 0;
    FILE *f = fopen(SB_MEM_PATH, "r");
    if (!f) f = fopen(SB_MEM_OLD, "r");   // 兼容旧路径
    if (!f) { SBLogSync("MEM none errno=%d", errno); return; }
    char line[SB_MEM_LEN + 8];
    while (fgets(line, sizeof line, f) && g_memN < SB_MEM_MAX) {
        size_t n = strlen(line);
        while (n && (line[n-1] == '\n' || line[n-1] == '\r')) line[--n] = 0;
        if (!n) continue;
        strncpy(g_mem[g_memN], line, SB_MEM_LEN - 1);
        g_mem[g_memN][SB_MEM_LEN - 1] = 0;
        g_memN++;
    }
    fclose(f);
    SBLogSync("MEM load n=%d", g_memN);
}

static void sbMemAdd(const char *text) {
    if (!text || !*text) return;
    sbMemLoad();
    mkdir(SB_HOME_DIR, 0777);
    FILE *f = fopen(SB_MEM_PATH, "a");
    if (f) { fprintf(f, "%s\n", text); fclose(f); }
    else SBLogSync("MEM write fail errno=%d", errno);
    if (g_memN < SB_MEM_MAX) {
        strncpy(g_mem[g_memN], text, SB_MEM_LEN - 1);
        g_mem[g_memN][SB_MEM_LEN - 1] = 0;
        g_memN++;
    } else {
        for (int i = 1; i < SB_MEM_MAX; i++) memcpy(g_mem[i-1], g_mem[i], SB_MEM_LEN);
        strncpy(g_mem[SB_MEM_MAX-1], text, SB_MEM_LEN - 1);
    }
    SBLogSync("MEM add <%s>", text);
}

static id sbMemText(void) {
    sbMemLoad();
    if (g_memN <= 0) return nil;
    char buf[1400];
    size_t used = 0;
    buf[0] = 0;
    for (int i = 0; i < g_memN; i++) {
        size_t n = strlen(g_mem[i]);
        if (used + n + 2 >= sizeof buf) break;
        if (used) buf[used++] = ';';   // 用分号分隔，避免和模型的分句冲突
        memcpy(buf + used, g_mem[i], n);
        used += n;
    }
    buf[used] = 0;
    return SBStr(buf);
}

id SBMessagesFor(id prompt) {
    if (!prompt) return nil;
    time_t now = time(NULL);
    if (g_cxN > 0 && now - g_cxLast > SB_CTX_GAP) {
        SBLogSync("CTX clear gap=%ld", (long)(now - g_cxLast));
        sbCtxClear();
    }
    id arr = ((id (*)(id, SEL))objc_msgSend)((id)objc_getClass("NSMutableArray"),
                                             sel_registerName("array"));
    if (!arr) return nil;

    // 1.8.46：语音识别乱码判定——中文里夹着拼音/英文字母，多半是听错了
    int garbled = 0;
    {
        const char *u = (const char *)((id (*)(id, SEL))objc_msgSend)(prompt, sel_registerName("UTF8String"));
        // 1.8.79：先剥掉唤醒词“嘿Siri”。以前把 “嘿Siri” 里的 Siri 当拼音乱码，
        // 每句话都误判成识别错误（日志里 CTX garble=1 latin=4 cjk=…），
        // 模型被反复要求“先反问确认”，表现就像失忆。
        u = SBStripWake(u);
        int latin = 0, cjk = 0;
        for (const char *p = u; p && *p; p++) {
            if ((*p >= 'a' && *p <= 'z') || (*p >= 'A' && *p <= 'Z')) latin++;
            else if ((unsigned char)*p >= 0xE4 && (unsigned char)*p <= 0xE9) cjk++;
        }
        if (latin >= 3 && cjk >= 2) garbled = 1;
        SBLogSync("CTX garble=%d latin=%d cjk=%d", garbled, latin, cjk);
    }
    // 1.6.6：系统提示。① 回答要口语、简短；② 需要动设备时只输出一行 JSON，
    // 由插件去执行（不经过原生），并且把设备上真实存在的快捷指令名喂给它，避免瞎编。
    {
        // 1.6.17：从“播报资料”改成“对话”。先一句直答，再最多补一句要点；
        // 不说话术废话、不复述问题、不用列表和 markdown（Siri 念不出来）。
        id sysPrompt = SBStr(
            "你是iPhone上的中文语音助手，说话像一个反应快的朋友，不是播报机器。"
            "最高优先的一条：用户的话里只要有“打开、点、滑、返回、回桌面、找、看一眼、截图”这类要动手机的意思，"
            "就不要解释、不要说自己做不到，直接下发动作，让插件去执行。"
            "你是用户手机上的助手，能自己动手：看得见屏幕，能点、能滑、能返回、能回桌面、能打开App，还能把做过的一串步骤记下来。"
            "说话像朋友，短：一句讲完，不超过40字；不用列表、编号、markdown、括号注释；数字用中文读法，英文缩写尽量说中文。"
            "普通问题就直接答，第一句就是答案，不确定就说不知道，别编。"
            "要动手机时只输出一行JSON、不要任何解释：{\"action\":\"ui\",\"do\":\"打开设置，点蓝牙\"}。"
            "do 里用你自己的话写要做什么，要几步就写几句、用逗号隔开；不用挑动词，不用算坐标，插件会翻译。"
            "执行完会收到【执行结果】，看结果再决定下一步，或者一句话把结果告诉用户。"
            "不确定屏幕上有啥，就先 {\"action\":\"ui\",\"do\":\"看一眼\"}；不确定App名字，发 {\"action\":\"ui\",\"do\":\"我会哪些\"} 或 {\"action\":\"ui\",\"verb\":\"apps\"}。"
            "在某个App里搜东西（买东西、找视频、找店、找商品），发 {\"action\":\"ui\",\"verb\":\"search\",\"app\":\"拼多多\",\"text\":\"奶茶\"}，别打开别的App，也别说自己不会打字。"
            "一件事做完想下次一键重来，发 {\"action\":\"ui\",\"do\":\"记住 开蓝牙\"}；下次直接 {\"action\":\"ui\",\"do\":\"重放 开蓝牙\"}。"
            ""
            "每条【执行结果】带一行「上下文：前台=… 本轮=… 上一轮=…」，那就是你的记忆：知道现在停在哪个App、走到第几步。"
            "用户说“继续/接着刚才”，按上一轮步骤往下做，别重新问。"
            "一次对话最多连做10步，能一口气做完就别停半路。"
            "老的快捷动作也还留着：{\"action\":\"shortcut\",\"name\":\"…\"} / {\"action\":\"app\",\"name\":\"…\"} / {\"action\":\"url\",\"value\":\"…\"} / {\"action\":\"remember\",\"text\":\"…\"}。"
            "可用的快捷指令名如下（只能从中选，名字要一字不差）：");
        // 1.8.46：识别乱码时额外加一句，让模型先反问而不是猜
        if (garbled) {
            id gnote = SBStr("。注意：用户这句话的语音识别可能有错（中文里夹着拼音字母，像“早搜索Kuang”）。"
                             "看不清要什么时，先用一句话反问确认（比如“你是要找搜索框吗”），不要猜着执行，也不要当闲聊乱答。");
            id g1 = gnote ? ((id (*)(id, SEL, id))objc_msgSend)(sysPrompt, sel_registerName("stringByAppendingString:"), gnote) : nil;
            if (g1) sysPrompt = g1;
        }
        id names = SBShortcutNamesCSV();
        id full = nil;
        if (names) {
            full = ((id (*)(id, SEL, id))objc_msgSend)(sysPrompt, sel_registerName("stringByAppendingString:"), names);
        }
        // 1.8.37：已保存的操作步骤清单也拼进去，模型可直接 run 重放
        {
            id rn = SBRoutineNamesCSV();
            if (rn) {
                id base0 = full ? full : sysPrompt;
                id pre = SBStr("。已保存的操作步骤（同类请求直接用 {\"action\":\"ui\",\"verb\":\"重放\",\"name\":\"名字\"}，名字要一字不差）：");
                id r1 = ((id (*)(id, SEL, id))objc_msgSend)(base0, sel_registerName("stringByAppendingString:"), pre);
                id r2 = r1 ? ((id (*)(id, SEL, id))objc_msgSend)(r1, sel_registerName("stringByAppendingString:"), rn) : nil;
                if (r2) full = r2;
                SBLogSync("MEM routines injected");
            }
        }
        // 1.6.23：长期记忆里的用户事实也拼进系统提示
        id mem = sbMemText();
        id base = full ? full : sysPrompt;
        if (mem) {
            id pre = SBStr("。已知用户信息（可直接当真）：");
            id m1 = ((id (*)(id, SEL, id))objc_msgSend)(base, sel_registerName("stringByAppendingString:"), pre);
            if (m1) {
                id m2 = ((id (*)(id, SEL, id))objc_msgSend)(m1, sel_registerName("stringByAppendingString:"), mem);
                if (m2) { base = m2; SBLogSync("MEM inject n=%d", g_memN); }
            }
        }
        // 1.8.101：把「手机现在停在哪个 App」当事实喂进去。
        // 1.8.97 停掉执行结果回灌后，模型彻底丢了这条信息，只能靠猜。
        if (g_actApp[0]) {
            // 1.8.103：缓冲原来是 260，那段中文有 280+ 字节，snprintf 会把一个汉字切一半，
            // SBStr 遇到非法 UTF-8 直接返回 nil → 整段注入静默丢失（1.8.102 实测日志里
            // 只有 CTX build，没有 CTX actApp inject，就是这个原因）。这里放大到 640。
            char nb[640];
            nb[0] = 0;
            long age = (long)(time(NULL) - g_actAppAt);
            if (age >= 0 && age < 600)
                snprintf(nb, sizeof nb,
                         "。当前状态：你刚才把手机切到了「%s」，现在还停在那里。"
                         "用户如果只说一个名词（比如「奶茶」「手机」「耳机」），就在这个App里搜这个词，"
                         "不要换App；只有用户明确说出别的App名字时才换。",
                         g_actApp);
            if (nb[0]) {
                id n2 = SBStr(nb);
                id b2 = n2 ? ((id (*)(id, SEL, id))objc_msgSend)(base, sel_registerName("stringByAppendingString:"), n2) : nil;
                if (b2) { base = b2; SBLogSync("CTX actApp inject=%s", g_actApp); }
            }
        }
        id sd = SBDict2(base, SBStr("content"), SBStr("system"), SBStr("role"));
        if (sd) ((void (*)(id, SEL, id, unsigned long))objc_msgSend)(arr, sel_registerName("insertObject:atIndex:"), sd, 0UL);
    }

    pthread_mutex_lock(&g_cxLock);
    int turns = g_cxN;
    for (int i = 0; i < turns; i++) {
        id m1 = SBDict2(g_cxUser[i], SBStr("content"), SBStr("user"), SBStr("role"));
        id m2 = SBDict2(g_cxAns[i], SBStr("content"), SBStr("assistant"), SBStr("role"));
        if (m1) ((void (*)(id, SEL, id))objc_msgSend)(arr, sel_registerName("addObject:"), m1);
        if (m2) ((void (*)(id, SEL, id))objc_msgSend)(arr, sel_registerName("addObject:"), m2);
    }
    pthread_mutex_unlock(&g_cxLock);
    id mc = SBDict2(prompt, SBStr("content"), SBStr("user"), SBStr("role"));
    if (mc) ((void (*)(id, SEL, id))objc_msgSend)(arr, sel_registerName("addObject:"), mc);
    SBLogSync("CTX build turns=%d", turns);
    return arr;
}


#if SB_STAGE >= 3
static void SBOnAnswer(void *ctx, id answer, id err);
static void SBDoAnswer(void *ctx);

// 1.8.63：截断可能切掉半个汉字，SBStr 遇到非法 UTF-8 会返回 nil，整轮反馈静默丢失。
static void sbUtf8Trim(char *s) {
    if (!s) return;
    size_t n = strlen(s), i = 0;
    while (i < n) {
        unsigned char c = (unsigned char)s[i];
        int len = 0;
        if (c < 0x80) len = 1;
        else if ((c & 0xE0) == 0xC0) len = 2;
        else if ((c & 0xF0) == 0xE0) len = 3;
        else if ((c & 0xF8) == 0xF0) len = 4;
        else { s[i] = 0; return; }
        if (i + (size_t)len > n) { s[i] = 0; return; }
        for (int k = 1; k < len; k++) {
            if (((unsigned char)s[i + (size_t)k] & 0xC0) != 0x80) { s[i] = 0; return; }
        }
        i += (size_t)len;
    }
}

// 从 JSON 里取 "key":"value"（不建 ObjC 字典，纯字节扫描，够用就行）
static const char *sbJsonStr(const char *json, const char *key, int keylen, char *buf, int sz) {
    const char *p = json;
    while ((p = strstr(p, key))) {
        const char *q = p + keylen;
        while (*q == ' ' || *q == '\t' || *q == '\n') q++;
        if (*q != ':') { p = q; continue; }
        q++;
        while (*q == ' ' || *q == '\t' || *q == '\n') q++;
        if (*q != '"') { p = q; continue; }
        q++;
        int n = 0;
        while (*q && *q != '"' && n < sz - 1) {
            if (*q == '\\' && q[1]) q++;
            buf[n++] = *q++;
        }
        buf[n] = 0;
        return buf;
    }
    return NULL;
}

// 1.8.80：撤掉全部本地朗读。
// 1.8.77 AVSpeechSynthesizer：queue 了但静默，且之后第二次命令把主线程拖死（watchdog -9）。
// 1.8.79 VSSpeechSynthesizer：startSpeakingRequest:=1、VSSpeechRequest.setText: 都在，
// 但一碰这套栈主线程就停住（日志打在 TTS rq[22] 之后彻底断掉，setText 都没走到）。
// 两条引擎同一性质，停止尝试。面板不可见时结果只入库，等下一次面板出现补显。

// ============ 1.8.76：结果仓（结果与面板解耦，第一层） ============
// 目标：答案先入库，再决定能不能上屏。
// - 面板仍在 => 照旧提交，记 task+hash 作为"已展示"
// - 面板已收 => 不提交（旧 AFConnection 的请求已经结束，提交只会假成功），只入库并打 RES hold
// - 同一 task 同一段文字再次经过 => RES dup skip，从源头掐掉"一句话提交两遍"
#define SB_RES_MAX 8
typedef struct {
    unsigned long task;
    unsigned hash;
    size_t len;
    char kind[16];
    char *text;
    time_t at;
    int shown;
    int gen;          // 1.8.88：这条属于哪一轮；跨轮的欠条不补显，否则新会话会冒出旧话
} SBResultRec;

static SBResultRec g_res[SB_RES_MAX];
static int g_resNext = 0;
static int g_resCount = 0;
static unsigned long g_resShownTask = 0;
static unsigned g_resShownHash = 0;
static pthread_mutex_t g_resMx = PTHREAD_MUTEX_INITIALIZER;

static unsigned sbResHash(const char *s) {
    unsigned h = 2166136261u;
    while (s && *s) { h ^= (unsigned char)*s++; h *= 16777619u; }
    return h;
}

int SBResultPending(void) {
    int n = 0;
    pthread_mutex_lock(&g_resMx);
    for (int i = 0; i < SB_RES_MAX; i++) if (g_res[i].text) n++;
    pthread_mutex_unlock(&g_resMx);
    return n;
}

static SBResultRec *sbResSlotLocked(unsigned long task) {
    for (int i = 0; i < SB_RES_MAX; i++)
        if (g_res[i].text && g_res[i].task == task) return &g_res[i];
    SBResultRec *r = &g_res[g_resNext];
    g_resNext = (g_resNext + 1) % SB_RES_MAX;
    if (r->text) free(r->text);
    memset(r, 0, sizeof *r);
    if (g_resCount < SB_RES_MAX) g_resCount++;
    r->task = task;
    return r;
}

static void sbResKeep(unsigned long task, const char *text, const char *kind) {
    if (!text || !*text) return;
    int pend;
    pthread_mutex_lock(&g_resMx);
    SBResultRec *r = sbResSlotLocked(task);
    if (r->text) free(r->text);
    r->text = strdup(text);
    r->hash = sbResHash(text);
    r->len = strlen(text);
    r->at = time(NULL);
    r->shown = 0;
    r->gen = g_gen;   // 1.8.88：记轮次，补显时只认同一轮
    snprintf(r->kind, sizeof r->kind, "%s", kind ? kind : "-");
    pend = 0;
    for (int i = 0; i < SB_RES_MAX; i++) if (g_res[i].text) pend++;
    pthread_mutex_unlock(&g_resMx);
    SBLogSync("RES store task=%lu kind=%s len=%lu pend=%d",
              task, kind ? kind : "-", (unsigned long)(text ? strlen(text) : 0UL), pend);
}

// 返回 1=可以提交（首次出现且面板在）；0=不要提交（重复，或面板不在、无处可放）
static int sbResGate(unsigned long task, const char *text, const char *kind) {
    if (!text || !*text) return 0;
    unsigned h = sbResHash(text);
    size_t len = strlen(text);
    sbResKeep(task, text, kind);
    int dup = 0;
    pthread_mutex_lock(&g_resMx);
    if (task && task == g_resShownTask && h == g_resShownHash) dup = 1;
    pthread_mutex_unlock(&g_resMx);
    if (dup) {
        SBLogSync("RES dup skip task=%lu kind=%s len=%lu", task, kind, (unsigned long)len);
        return 0;
    }
    int vis = SBSiriVisible();
    long st = SBSiriPVCStateNow();
    if (!vis) {
        SBLogSync("RES hold task=%lu kind=%s len=%lu siri=0 pvcstate=%ld",
                  task, kind, (unsigned long)len, st);
        // 1.8.80：不再本地朗读（AVSpeech 静默+拖死主线程，VSSpeech 一碰就停住）。
        // 完整结果只入库，等下一次面板出现时补显。
        if (kind && strcmp(kind, "part") != 0) {
            SBFlushHeldReply();
        }
        return 0;
    }
    pthread_mutex_lock(&g_resMx);
    g_resShownTask = task;
    g_resShownHash = h;
    for (int i = 0; i < SB_RES_MAX; i++)
        if (g_res[i].text && g_res[i].task == task) g_res[i].shown = 1;
    pthread_mutex_unlock(&g_resMx);
    SBLogSync("RES show task=%lu kind=%s len=%lu pvcstate=%ld",
              task, kind, (unsigned long)len, st);
    return 1;
}

// 1.8.80：补显。只在“面板可见 + 手上有一条活的 conn + 正在提交新结果”这三件事同时成立时，
// 把仓里最老的一条待展示结果补一发。时机跟正常上屏完全一致，不额外创造提交路径。
static void sbResReplayPending(id conn) {
    if (!conn) return;
    char buf[600];
    buf[0] = 0;
    unsigned long task = 0;
    long age = 0;
    pthread_mutex_lock(&g_resMx);
    int idx = -1;
    time_t best = 0;
    for (int i = 0; i < SB_RES_MAX; i++) {
        SBResultRec *r = &g_res[i];
        if (!r->text || r->shown) continue;
        // 1.8.88：跨轮的欠条一律不补。实测「结束会话后重新拉起，Siri 又把上一轮的答案
        // 念/显示一遍」，就是这里把旧结果捞出来重提交。同一轮内（gen 相同）照旧补显。
        if (r->gen != g_gen) {
            SBLogSync("RES replay drop stale task=%lu gen=%d now=%d age=%lds",
                      r->task, r->gen, g_gen, (long)(time(NULL) - r->at));
            free(r->text); r->text = NULL; r->shown = 1;
            continue;
        }
        if (r->kind[0] && strcmp(r->kind, "part") == 0) continue;
        if (idx < 0 || r->at < best) { idx = i; best = r->at; }
    }
    if (idx >= 0) {
        SBResultRec *r = &g_res[idx];
        snprintf(buf, sizeof buf, "%s", r->text);
        task = r->task;
        age = (long)(time(NULL) - r->at);
        free(r->text);
        r->text = NULL;
        r->shown = 1;
    }
    pthread_mutex_unlock(&g_resMx);
    if (!buf[0]) return;
    id t = SBStr(buf);
    if (!t) { SBLogSync("RES replay str nil task=%lu", task); return; }
    id cmd = SBAceAddViews(t);
    SBLogSync("RES replay task=%lu len=%lu age=%lds cmd=%d",
              task, (unsigned long)strlen(buf), age, cmd ? 1 : 0);
    if (cmd) SBSubmitAceNoFlush(cmd, conn);
}

// 1.6.7：动作类回答统一用一句自造文本收尾（不念模型给的 JSON）。
typedef struct { id conn; char *text; int gen; } SBSayJob;

static void sbSayRun(void *p) {
    SBSayJob *j = (SBSayJob *)p;
    // 1.8.60：这条话属于哪一轮，回来时对一下轮次号；用户已经说下一句就丢掉
    if (j->gen != g_gen) {
        SBLogSync("SAY stale drop gen=%d now=%d text=%s", j->gen, g_gen, j->text);
        SBMsgC(j->conn, "release");
        free(j->text);
        free(j);
        return;
    }
    SBLogSync("SAY %s", j->text);
    id t = SBStr(j->text);
    if (t) {
        // 1.8.155：先本地念出来 —— 这是唯一稳定出声的通道。
        // Siri 的回复语音来自服务端音频，客户端注入/改写的文本永远没有对应音频
        // （1.8.148~1.8.151 反复验证：改写成 AddViews 一样静音）。
        // 本地 AVSpeechSynthesizer 合成正常，只差音频会话，1.8.154 已实测出声。
        SBTTSSpeak(j->text);
        // 再决定要不要上屏（面板不在时上屏本来就难，文字也已在结果仓里）
        if (!SBSiriVisible()) {
            sbResKeep(g_taskId, j->text, "say");
            SBLogSync("SAY screen nopanel len=%lu", (unsigned long)strlen(j->text));
            id cmd = SBAceAddViews(t);
            if (cmd) SBSubmitAce(cmd, j->conn);
        } else if (sbResGate(g_taskId, j->text, "say")) {
            sbResReplayPending(j->conn);   // 1.8.80：先把欠着的那条补显
            // 面板还在：能直接改写原生那条就改写，屏幕上更自然
            if (SBObsHeldAlive()) {
                id t2 = SBStr(j->text);
                if (t2 && SBObsRewriteHeld(t2, t2)) {
                    SBLogSync("SAY rewrite ok gen=%d", j->gen);
                    SBAISetPending(NO);   // 1.8.158：这一轮答完了，放开闸门
                    SBMsgC(j->conn, "release");
                    free(j->text);
                    free(j);
                    return;
                }
                SBLogSync("SAY rewrite miss");
            }
            SBLogSync("SAY screen panel len=%lu", (unsigned long)strlen(j->text));
            id cmd = SBAceAddViews(t);
            if (cmd) SBSubmitAce(cmd, j->conn);
        } else {
            SBFlushHeldReply();
        }
    } else {
        // 1.8.76：面板不在或重复 => 不提交到已结束的请求，结果已在仓里
        SBFlushHeldReply();
    }
    SBAISetPending(NO);   // 1.8.158：收尾即放开闸门，别让下一轮被判 busy drop
    SBMsgC(j->conn, "release");
    free(j->text);
    free(j);
}

// 1.6.10 流式首句：只提交 TTS，不提交 AddViews。
// 关键：TTS 提交不结账（SBSubmit 只在非 TTS 时 flush held reply），
// 所以窗口还留着；等整段答案到了再出 UI 并只念剩下的部分。
typedef struct { id conn; char *text; } SBPartJob;
static id g_partRef = NULL;   // 1.6.14：首句那条的 refId，收尾复用，争取原地合并成一条气泡

static void sbPartRun(void *p) {
    SBPartJob *j = (SBPartJob *)p;
    SBLogSync("PART submit len=%lu +%llums", (unsigned long)strlen(j->text), SBNetElapsedMs());
    id t = SBStr(j->text);
    if (t && sbResGate(g_taskId, j->text, "part")) {
        // 1.6.13：实测 AddViews 会念 speakableText，所以首句只发一条不结账的 AddViews 即可，
        // 不再需要 TTS（之前纯 TTS 无声、AddViews+TTS 又重复，都是这条性质造成的）。
        // 1.6.16：回退 1.6.15 的 Acknowledgment（实测那一档会把收尾的全文吃掉，只剩首句）。
        //         仍用 Completion，就是 1.6.14 的表现：两条气泡、声音正确。
        id cmd = SBAceAddViewsPhase(t, t, nil, "Completion");
        if (cmd) {
            id ref = ((id (*)(id, SEL))objc_msgSend)(cmd, sel_registerName("refId"));
            if (ref) {
                if (g_partRef) SBMsgC(g_partRef, "release");
                g_partRef = SBMsgC(ref, "copy");
            }
            SBSubmitAceNoFlush(cmd, j->conn);
        }
    }
    SBMsgC(j->conn, "release");
    free(j->text);
    free(j);
}

void SBNetPartial(const char *text, void *ctx) {
    SBJob *job = (SBJob *)ctx;
    if (!text || !*text || !job || !job->conn) return;
    SBPartJob *j = calloc(1, sizeof(SBPartJob));
    if (!j) return;
    j->conn = SBMsgC(job->conn, "retain");
    j->text = strdup(text);
    dispatch_async_f(dispatch_get_main_queue(), j, sbPartRun);
}

void SBSayAsyncGen(const char *text, id conn, int gen) {
    if (!text || !*text || !conn) return;
    SBSayJob *j = calloc(1, sizeof(SBSayJob));
    if (!j) return;
    j->conn = SBMsgC(conn, "retain");
    j->text = strdup(text);
    j->gen = gen;
    // 1.8.92：不能回主队列。sbSayRun 里会同步调 AFConnection._handleCommand:reply:，
    // 实测在主线程上与该方法内部的主队列等待互锁 —— 日志就停在这一行，主屏一起卡死
    // （19:18:39.790 SUBMIT call addviews 之后全无输出即此症）。
    // 改到独立串行队列：顺序仍然串行，但不再占用主线程。
    static dispatch_queue_t q = NULL;
    if (!q) q = dispatch_queue_create("com.doubao.say", NULL);
    dispatch_async_f(q, j, sbSayRun);
}

// 1.8.148：fresh 播报。
// 问题：Agent 任务动辄几十秒，原来那一轮请求在 SBObserve 的 12 秒兜底时就放行结束了；
// 之后往同一连接塞 AddViews 只上屏不朗读（1.8.96 的实测结论）。
// 办法：另起一轮请求，让 Siri 自己下发一条原生 SAUIAddViews，我们在 SBObserve 里
// 把它改写成真正的答案再放行 —— 那条走原生渲染 + 原生 TTS，才会真的念出来。
static char *g_freshText = NULL;
static pthread_mutex_t g_freshMx = PTHREAD_MUTEX_INITIALIZER;

const char *SBSpeakFreshText(void) {
    const char *r = NULL;
    pthread_mutex_lock(&g_freshMx);
    r = g_freshText;
    pthread_mutex_unlock(&g_freshMx);
    return r;
}

void SBSpeakFreshClear(void) {
    pthread_mutex_lock(&g_freshMx);
    if (g_freshText) { free(g_freshText); g_freshText = NULL; }
    pthread_mutex_unlock(&g_freshMx);
    SBAISetPending(NO);
}

typedef struct { id conn; int gen; } SBFreshJob;

static void sbFreshRun(void *p) {
    SBFreshJob *j = (SBFreshJob *)p;
    id conn = j->conn;
    int gen = j->gen;
    free(j);
    if (!conn) return;
    if (gen != g_gen || !SBSpeakFreshText()) {
        SBLogSync("FRESH drop stale gen=%d now=%d", gen, g_gen);
        SBMsgC(conn, "release");
        SBSpeakFreshClear();
        return;
    }
    if (!SBHasSelC(conn, "startRequestWithText:") &&
        !SBHasSelC(conn, "_startUIRequestWithText:completion:")) {
        SBLogSync("FRESH no sel");
        SBMsgC(conn, "release");
        SBSpeakFreshClear();
        SBFlushHeldReply();
        return;
    }
    static void *p_send = NULL;
    if (!p_send) p_send = dlsym(RTLD_DEFAULT, "objc_msgSend");
    if (!p_send) { SBLogSync("FRESH no msgSend"); SBMsgC(conn, "release"); SBSpeakFreshClear(); return; }
    id t = SBStr("任务完成了");
    if (!t) { SBMsgC(conn, "release"); SBSpeakFreshClear(); return; }
    // 1.8.150：_startUIRequestWithText: 实测走 Breadcrumb 源（requestSource=20），
    // Siri 只弹 1 秒面板就收，根本不发 assistantd 请求，也就没有 AddViews 可改写。
    // 1.8.151：文本源请求默认 shouldSpeak=NO。起请求前先扳成 YES，
    // 否则 Siri 只把结果上屏、不念（这也是 fresh 第一版改写成功但完全静音的原因）。
    if (SBHasSelC(conn, "_setShouldSpeak:")) {
        ((void (*)(id, SEL, BOOL))p_send)(conn, sel_registerName("_setShouldSpeak:"), YES);
        SBLogSync("FRESH shouldSpeak=YES");
    }
    // startRequestWithText: 是标准文本请求入口，会自己建 requestInfo（Text 源）。
    if (SBHasSelC(conn, "startRequestWithText:")) {
        SBLogSync("FRESH fire text gen=%d", gen);
        ((void (*)(id, SEL, id))p_send)(conn, sel_registerName("startRequestWithText:"), t);
    } else {
        SBLogSync("FRESH fire ui gen=%d", gen);
        ((void (*)(id, SEL, id, id))p_send)(conn, sel_registerName("_startUIRequestWithText:completion:"), t, nil);
    }
    // 8 秒兜底：Siri 一直没下发原生 AddViews（离线/服务异常）时清掉待播文本并放行窗口，
    // 免得面板一直挂着。
    int fgen = gen;
    id keep = SBMsgC(conn, "retain");   // 兜底上屏要用，block 里保它活着
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(8 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (g_gen != fgen) { if (keep) SBMsgC(keep, "release"); return; }
        const char *ft2 = SBSpeakFreshText();
        if (!ft2) { if (keep) SBMsgC(keep, "release"); return; }   // 已被改写路径消费
        SBLogSync("FRESH timeout fallback");
        id t3 = SBStr(ft2);
        SBSpeakFreshClear();
        SBFlushHeldReply();
        if (t3 && keep) {
            id cmd = SBAceAddViews(t3);
            if (cmd) { SBSubmitAce(cmd, keep); SBMsgC(cmd, "release"); }
            SBLogSync("FRESH fallback screen cmd=%d", cmd ? 1 : 0);
        }
        if (keep) SBMsgC(keep, "release");
    });
    SBMsgC(conn, "release");
}

void SBSpeakFresh(id conn, const char *text) {
    if (!conn || !text || !*text) return;
    // 1.8.153：sb.conf 里 speak_fresh=0 时退回老行为 —— 只上屏，不另起请求、不多弹面板。
    if (!SBNetSpeakFresh()) {
        SBLogSync("FRESH disabled by conf, screen only");
        id cmd = SBAceAddViews(SBStr(text));
        if (cmd) { SBSubmitAce(cmd, conn); SBMsgC(cmd, "release"); }
        return;
    }
    pthread_mutex_lock(&g_freshMx);
    if (g_freshText) free(g_freshText);
    g_freshText = strdup(text);
    pthread_mutex_unlock(&g_freshMx);
    // 1.8.148：不递增轮次 —— 播报仍属于这一轮，用户开口说下一句时 g_gen 自然变，fresh 就作废。
    int gen = g_gen;
    SBAISetPending(YES);
    SBLogSync("FRESH start len=%lu gen=%d", (unsigned long)strlen(text), gen);
    SBFreshJob *j = calloc(1, sizeof(SBFreshJob));
    if (!j) { SBSpeakFreshClear(); return; }
    j->conn = SBMsgC(conn, "retain");
    j->gen = gen;
    dispatch_async_f(dispatch_get_main_queue(), j, sbFreshRun);
}

void SBSayAsync(const char *text, id conn) { SBSayAsyncGen(text, conn, g_gen); }

// 1.6.8：打开 App / 打开链接一律丢到后台线程做。
// 实测在主线程调 openURL 时带了中文未编码地址，直接把 SpringBoard 卡死（日志停在 URL open 之前）。
typedef struct { id conn; char *arg; int isUrl; int gen; } SBActJob;

static void *sbActThread(void *p) {
    SBActJob *j = (SBActJob *)p;
    BOOL ok = j->isUrl ? SBOpenURLString(j->arg) : SBOpenAppNamed(j->arg);
    char *msg = calloc(1, 256);
    if (msg) {
        if (j->isUrl) snprintf(msg, 256, ok ? "已经打开了" : "这个链接打不开");
        else snprintf(msg, 256, ok ? "已打开%s" : "没找到%s这个 App", j->arg);
        SBSayAsyncGen(msg, j->conn, j->gen);
        free(msg);
    }
    SBMsgC(j->conn, "release");
    free(j->arg);
    free(j);
    return NULL;
}

static int sbActDispatch(const char *arg, int isUrl, id conn) {
    SBActJob *j = calloc(1, sizeof(SBActJob));
    if (!j) return 0;
    j->conn = SBMsgC(conn, "retain");
    j->arg = strdup(arg);
    j->isUrl = isUrl;
    j->gen = g_gen;
    pthread_t th;
    if (pthread_create(&th, NULL, sbActThread, j) != 0) {
        SBMsgC(j->conn, "release");
        free(j->arg);
        free(j);
        return 0;
    }
    pthread_detach(th);
    return 1;
}

static void SBRequest(id text, id conn);   // 1.6.23：剪贴板分支要再起一轮请求
static id sbClipReadCached(void);          // 1.6.24：剪贴板统一走带缓存的读取

// 1.6.23：读剪贴板文字（clip 动作的兜底路径，正常不会走到——1.6.24 已在识别阶段预判）
static id sbClipText(void) { return sbClipReadCached(); }

// ============ 1.8.35：ui 动作接入（模型 → 进程内执行 → 结果回灌 → 再请求） ============
// 之前模型只能说「我做不到」，或者只能 open/url/shortcut 这类一次性的动作。
// 现在它可以下发 {"action":"ui","verb":"tap","text":"设置"}，由 SpringBoard 进程内的
// SBExec 直接调用观察层执行，结果压成一行回灌给模型，模型据此继续下一步或直接回答。
#define SB_UI_MARK "【执行结果】"
#define SB_UI_CAP 4

static int g_uiDepth = 0;
static int g_uiCap = SB_UI_CAP;
static int g_uiRunning = 0;   // 1.8.61：单飞——同一时刻只允许一条动作序列在动屏幕

typedef struct { id conn; char *json; char *orig; int depth; int *done; } SBUiJob;
typedef struct { id conn; char *text; } SBFbJob;

// 1.8.62：动作看门狗。执行层可能在内核里堵死（美团首页枚举那次就卡住了），
// SBUiExec 不返回 → 没有回灌 → 模型永远等不到下一轮，用户看到就是"不回复"。
// 这里十秒兜底：标记放弃、放开单飞锁、直接把一句人话交给 Siri，保证一定有声音。
#define SB_UI_WDG_SEC 10
typedef struct { int *done; id conn; int depth; int gen; } SBUiWatch;

static void *sbUiWatchThread(void *p) {
    SBUiWatch *w = (SBUiWatch *)p;
    for (int i = 0; i < SB_UI_WDG_SEC * 10; i++) {
        if (*w->done) { SBMsgC(w->conn, "release"); free(w); return NULL; }
        usleep(100000);
    }
    if (!*w->done) {
        *w->done = 1;
        SBLogSync("UI watchdog timeout step=%d (>%ds)", w->depth, SB_UI_WDG_SEC);
        g_uiRunning = 0;
        SBTaskReset("ui-timeout");
        SBSayAsyncGen("这一步卡住了，我先停下，你可以再说一次", w->conn, w->gen);
    }
    SBMsgC(w->conn, "release");
    free(w);
    return NULL;
}

static void sbUiFeedbackRun(void *p) {
    SBFbJob *j = (SBFbJob *)p;
    if (j->text) {
        id t = SBStr(j->text);
        // 1.8.63：字符串建不起来（截断留下半个汉字）时不再静默丢掉，给一句人话兜底
        if (!t) {
            SBLogSync("UI feedback str nil len=%lu", (unsigned long)strlen(j->text));
            SBSayAsyncGen("这一步执行完了，但结果没法整理，你再说一次", j->conn, SBGenNow());
        } else {
            SBRequest(t, j->conn);
        }
    }
    if (j->conn) SBMsgC(j->conn, "release");
    free(j->text);
    free(j);
}

static void *sbUiThread(void *p) {
    SBUiJob *j = (SBUiJob *)p;
    char out[1500];
    out[0] = 0;
    // 1.8.72：撤销"隐藏 SBAssistantWindow"那条路（会把 Siri 主线程卡死，SB 被 watchdog 杀）。
    // 回到 1.8.48 的原始做法：动作前等 Siri 面板自己收走（最多 2 秒）。
    if (SBSiriVisible()) {
        long st0 = SBSiriPVCStateNow();
        SBLogSync("UI wait siri hide step=%d vis=%d pvcstate=%ld keep=%d",
                  j->depth, SBSiriVisible(), st0, SBNetKeepSiri());
        for (int i = 0; i < 20 && SBSiriVisible(); i++) usleep(100000);
        SBLogSync("UI siri hidden=%d step=%d vis=%d pvcstate=%ld→%ld",
                  SBSiriVisible() ? 0 : 1, j->depth, SBSiriVisible(),
                  st0, SBSiriPVCStateNow());
    } else {
        SBLogSync("UI siri gone before act step=%d vis=0 pvcstate=%ld keep=%d",
                  j->depth, SBSiriPVCStateNow(), SBNetKeepSiri());
    }
    SBUiExec(j->json, out, (int)sizeof out);

    // 1.8.45：一步一行人话日志，失败直接说原因，不用再翻原始 JSON
    {
        char v[32], t[160], ap[64];
        v[0] = t[0] = ap[0] = 0;
        sbJsonStr(j->json, "\"verb\"", 6, v, sizeof v);
        sbJsonStr(j->json, "\"text\"", 6, t, sizeof t);
        sbJsonStr(j->json, "\"app\"", 5, ap, sizeof ap);
        int okk = strstr(out, "\"ok\":1") ? 1 : 0;
        if (okk) {
            if (t[0]) SBLogSync("第%d步 %s『%s』→ 成功", j->depth, v, t);
            else if (ap[0]) SBLogSync("第%d步 %s %s → 成功", j->depth, v, ap);
            else SBLogSync("第%d步 %s → 成功", j->depth, v);
        } else {
            const char *why = "失败";
            if (strstr(out, "not-found")) why = "没找到这个文字";
            else if (strstr(out, "no-front-app")) why = "当前不在任何App里";
            else if (strstr(out, "no-pid")) why = "找不到这个App";
            else if (strstr(out, "need-")) why = "参数不全";
            else if (strstr(out, "multiple")) why = "有多处同名，没敢点";
            else if (strstr(out, "not-front")) why = "这个App不在前台";
            else if (strstr(out, "timeout")) why = "超时";
            if (t[0]) SBLogSync("第%d步 %s『%s』→ %s", j->depth, v, t, why);
            else if (ap[0]) SBLogSync("第%d步 %s %s → %s", j->depth, v, ap, why);
            else SBLogSync("第%d步 %s → %s", j->depth, v, why);
        }
    }

    SBLogSync("UI done step=%d out=%s", j->depth, out);

    // 1.8.101：动作轮也写进历史。以前只有闲聊轮进 ctx，所以「打开拼多多」这一整轮
    // 是隐形的，用户接着说「奶茶」，模型看到的是白纸，只能瞎猜（于是跳去美团）。
    {
        char doTxt[160];
        doTxt[0] = 0;
        sbJsonStr(j->json, "\"do\"", 4, doTxt, sizeof doTxt);
        if (!doTxt[0]) sbJsonStr(j->json, "\"text\"", 6, doTxt, sizeof doTxt);
        char sum[260];
        snprintf(sum, sizeof sum, "（在手机上执行：%s → %s）",
                 doTxt[0] ? doTxt : "动作",
                 strstr(out, "\"ok\":0") ? "有一步没做成" : "成功");
        sbCtxAppendText(j->orig, sum);
    }

    // 1.8.71：先把"执行完成"记下来，再去动 UI / 回灌。
    // 1.8.69 顺序反了：UI done 之后先做 SBSiriPresentShow（可能卡住），
    // 看门狗 10 秒到点时 *done 还是 0，于是把一次成功的动作误判成超时，还多喊一句"卡住了"。
    if (j->done) {
        if (*j->done) {
            SBLogSync("UI late after watchdog step=%d", j->depth);
            if (j->conn) SBMsgC(j->conn, "release");
            free(j->json); free(j->orig); free(j);
            return NULL;
        }
        *j->done = 1;
    }

    // 1.8.97：执行完不再回灌 AI（那会把原指令再发给模型，导致重复执行），
    // 改成「把面板重新拉回来，问一句，然后停在这儿等用户下一句话」。
    // 动作执行期间面板必须完全不在前台，否则 AX 看到的是面板、点不到 App 元素；
    // 面板本来就在你说完 0.37 秒后退场了（pvcstate=5），所以这里只管事后拉起。
    BOOL okAll = !strstr(out, "\"ok\":0");
    const char *askTxt = okAll ? "还有别的要做的吗" : "这一步没做成";
    SBLogSync("UI ask reopen ok=%d", okAll ? 1 : 0);
    if (!SBSiriVisible()) {
        SBSiriReopenPanel();
        // 关键：必须等面板真的出现再提交。1.8.76 的死锁就是「重开后立刻提交」——
        // present 还在主队列上跑，_handleCommand:reply: 也在等主队列，直接互锁。
        for (int i = 0; i < 25 && !SBSiriVisible(); i++) usleep(100000);
    }
    SBLogSync("UI ask visible=%d pvcstate=%ld", SBSiriVisible(), SBSiriPVCStateNow());
    if (SBSiriVisible() && j->conn) {
        id connR = SBMsgC(j->conn, "retain");
        const char *cp = strdup(askTxt);
        // 提交放后台队列：面板刚起来时主队列很忙，这条路不结账，
        // 面板会留在原地等你下一句（结账早了面板立刻收，用户就接不上了）。
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            id t = cp ? SBStr(cp) : nil;
            id cmd = t ? SBAceAddViews(t) : nil;
            if (cmd) { SBLogSync("UI ask submit"); SBSubmitAceNoFlush(cmd, connR); }
            else SBLogSync("UI ask no cmd");
            SBMsgC(connR, "release");
            if (cp) free((void *)cp);
        });
    } else {
        SBLogSync("UI ask giveup vis=%d conn=%d", SBSiriVisible(), j->conn ? 1 : 0);
        if (j->conn) SBSayAsyncGen(askTxt, j->conn, SBGenNow());
    }
    if (j->conn) SBMsgC(j->conn, "release");
    j->conn = NULL;
    g_uiRunning = 0;
    SBTaskState(0, "ui-done");
    free(j->json); free(j->orig); free(j);
    return NULL;
}

static int sbUiStart(const char *brace, id conn, SBJob *job) {
    if (!brace || !*brace) return 0;
    // 1.8.61：单飞锁。上一条动作序列还在动屏幕时，这一条直接拒绝，
    // 避免两个线程同时点/滑，落点全乱（模型重试和用户改口最容易撞上）。
    if (g_uiRunning) {
        SBLogSync("UI single-flight drop (running=%d)", g_uiRunning);
        return 0;
    }
    g_uiRunning = 1;
    g_uiDepth++;
    SBLogSync("UI step=%d", g_uiDepth);
    SBTaskState(2, "ui-exec");
    // 1.8.94：撤掉「好的」预提交。
    // 1.8.89 的设想是「趁面板还在先应一声」，但日志实测（19:51:36.751）
    //   SAY 好的 → 同一毫秒 UI siri gone before act vis=0 pvcstate=5
    // 执行类动作必须先收面板才能点屏幕/开 App，等我们提交那一刻面板已经 pvcstate=5，
    // 出站塞进去的 AddViews 只入库、不出声，纯属白占一次提交通道。
    // 执行前的应答这个机制上不存在，反馈只能放在执行后的新一轮里。
    SBUiJob *j = calloc(1, sizeof(SBUiJob));
    if (!j) { g_uiRunning = 0; return 0; }
    j->conn = SBMsgC(conn, "retain");
    j->json = strdup(brace);
    const char *q = (job && job->prompt) ? (const char *)SBMsgC(job->prompt, "UTF8String") : "";
    j->orig = strdup(q ? q : "");
    j->depth = g_uiDepth;
    j->done = calloc(1, sizeof(int));   // 与看门狗共用；故意不回收，避免两边抢着 free
    {
        SBUiWatch *w = calloc(1, sizeof(SBUiWatch));
        if (w && j->done) {
            w->done = j->done;
            w->conn = SBMsgC(conn, "retain");
            w->depth = j->depth;
            w->gen = g_gen;
            pthread_t wt;
            if (pthread_create(&wt, NULL, sbUiWatchThread, w) == 0) pthread_detach(wt);
            else { SBMsgC(w->conn, "release"); free(w); }
        } else if (w) {
            free(w);
        }
    }
    pthread_t th;
    if (pthread_create(&th, NULL, sbUiThread, j) != 0) {
        SBMsgC(j->conn, "release");
        g_uiRunning = 0;
        free(j->json); free(j->orig); free(j);
        return 0;
    }
    pthread_detach(th);
    return 1;
}

// 1.6.6：识别并执行 AI 下发的动作。action 支持 shortcut / app / url / clip / remember。
static int sbTryAct(const char *a, id conn, SBJob *job) {
    if (!a) return 0;
    const char *brace = strchr(a, '{');
    if (!brace) return 0;
    char act[32];
    if (!sbJsonStr(brace, "\"action\"", 8, act, sizeof act)) return 0;
    SBLogSync("ACT detect %s", act);
    char val[512];

    if (!strcmp(act, "shortcut")) {
        if (!sbJsonStr(brace, "\"name\"", 6, val, sizeof val) || !val[0]) {
            SBLogSync("ACT shortcut noname");
            return 0;
        }
        SBLogSync("ACT run shortcut %s", val);
        // 1.6.18：先核对设备真实名单，模型编的名字直接回一句，绝不交给 springcuts 去挂
        if (!SBShortcutExists(val)) {
            SBLogSync("ACT shortcut missing %s", val);
            char msg[640];
            snprintf(msg, sizeof msg, "设备上没有「%.60s」这条快捷指令", val);
            SBSayAsync(msg, conn);
            return 1;
        }
        return SBShortcutRunNamed(val, conn) ? 1 : 0;
    }
    if (!strcmp(act, "app")) {
        if (!sbJsonStr(brace, "\"name\"", 6, val, sizeof val) || !val[0]) return 0;
        SBLogSync("ACT run app %s", val);
        return sbActDispatch(val, 0, conn);
    }
    if (!strcmp(act, "url")) {
        if (!sbJsonStr(brace, "\"value\"", 7, val, sizeof val) || !val[0]) return 0;
        SBLogSync("ACT run url %s", val);
        return sbActDispatch(val, 1, conn);
    }
    if (!strcmp(act, "clip")) {
        id clip = sbClipText();
        const char *cs = clip ? (const char *)SBMsgC(clip, "UTF8String") : NULL;
        if (!cs || !*cs) {
            SBSayAsync("剪贴板里没有文字", conn);
            return 1;
        }
        SBLogSync("ACT clip len=%lu", (unsigned long)strlen(cs));
        // 带着剪贴板内容重开一轮：走正常请求，答案照常上屏朗读
        size_t need = strlen(cs) + 1200;
        char *buf = calloc(1, need);
        if (!buf) { SBSayAsync("剪贴板太长了", conn); return 1; }
        const char *q = (job && job->prompt) ? (const char *)SBMsgC(job->prompt, "UTF8String") : "";
        snprintf(buf, need,
                 "我之前问的是：%.400s\n我剪贴板里的文字是：%.900s\n请结合这段剪贴板内容直接回答我原来的问题。",
                 q ? q : "", cs);
        id np = SBStr(buf);
        free(buf);
        if (np) SBRequest(np, conn);
        else SBSayAsync("没能读到剪贴板", conn);
        return 1;
    }
    if (!strcmp(act, "remember")) {
        if (!sbJsonStr(brace, "\"text\"", 6, val, sizeof val) || !val[0]) {
            SBLogSync("ACT remember empty");
            return 0;
        }
        sbMemAdd(val);
        SBSayAsync("记住了", conn);
        return 1;
    }
    if (!strcmp(act, "ui")) {
        // 1.8.35：进程内执行屏幕动作，结果回灌成新一轮请求
        if (sbUiStart(brace, conn, job)) return 1;
        SBSayAsync("这个屏幕动作我没能执行起来", conn);
        return 1;
    }
    SBLogSync("ACT unsupported %s", act);
    return 0;
}

// 1.6.19 打断：本轮在途时，一句短口令要能把它掐掉。
// 实现上就是「放行存下的原生回执」——1.5.4 已验证回执一放，UI 认为本轮已了结，
// 0.3 秒内 viewWillDisappear，朗读随之停止；同时 g_gen++ 让还在路上的答案作废。
static const char *kStopWords[] = {
    "停", "停止", "停下", "停一下", "别念了", "别说了", "不要念了", "安静",
    "闭嘴", "取消", "算了", "不用了", "退出", "结束", NULL
};

BOOL SBInterruptTry(const char *s) {
    if (!g_busy && !g_onScreen) return NO;
    if (!s || !*s) return NO;
    const char *p = SBStripWake(s);
    if (!p || !*p) return NO;
    // 去掉尾部的标点与空格，避免「停。」「停，」这种差异
    // 注意：中文标点是多字节，不能用 char 字面量比较（编译期会报 character too large）
    char buf[64];
    size_t n = 0;
    while (*p && n < sizeof(buf) - 1) {
        if (*p == ' ' || *p == '\t' || *p == ',' || *p == '!' || *p == '?') break;
        if (!strncmp(p, "，", 3) || !strncmp(p, "。", 3) ||
            !strncmp(p, "！", 3) || !strncmp(p, "？", 3)) break;
        buf[n++] = *p++;
    }
    buf[n] = 0;
    if (!n || n > 8) return NO;            // 只认短口令，长句照常往下走
    for (int i = 0; kStopWords[i]; i++) {
        if (!strcmp(buf, kStopWords[i])) {
            SBLogSync("INT stop <%s>", buf);
            g_gen++;                        // 作废在途答案
            g_reqBusy = NO;
            SBAISetPending(NO);
            g_onScreen = NO;
            SBFlushHeldReply();             // 结束本轮 → 关窗 → 停念
            return YES;
        }
    }
    return NO;
}

static void SBRequest(id text, id conn) {
    // 1.8.35：新的一句用户话重置动作步数；「执行结果」回灌的轮次继续累加
    {
        const char *pd0 = text ? (const char *)SBMsgC(text, "UTF8String") : NULL;
        if (pd0 && strncmp(pd0, SB_UI_MARK, strlen(SB_UI_MARK)) != 0) { g_uiDepth = 0; SBUiTraceReset(); }
    }
    // 1.6.18：上一轮如果挂着超过 25 秒（快捷指令卡住、网络没回来），先强拆，别让后面全部丢请求
    // 1.8.61：判断统一交给任务账本，时间常量只留一处（SB_TASK_TMO_SEC）
    if (SBTaskExpired() || (g_busy && g_pendAt && time(NULL) - g_pendAt > SB_TASK_TMO_SEC)) {
        SBLogSync("REQ stale reset pend=%lds task=%d", g_pendAt ? (long)(time(NULL) - g_pendAt) : -1L, SBTaskStateNow());
        SBTaskReset("timeout");
        SBAISetPending(NO);
    }
    if (g_busy || g_reqBusy) {
        // 1.6.25：上轮还没答完用户又说了一句 —— 当“改口”处理，作废旧轮开新轮。
        // 原来的做法是 busy drop，那新句就白说了，这一轮只能让系统自己答。
        // 但 2 秒内的重复触发仍按抖动丢弃，避免把自己打断。
        if (g_pendAt && time(NULL) - g_pendAt < 2) { SBLog("REQ busy drop"); return; }
        SBLogSync("REQ takeover new q pend=%lds", g_pendAt ? (long)(time(NULL) - g_pendAt) : -1L);
        SBNetCancel();
        SBFlushHeldReply();
        g_busy = NO;
        g_reqBusy = NO;
    }
    g_reqBusy = YES;
    SBTaskStart("ai", 1);
    SBJob *job = calloc(1, sizeof(SBJob));
    if (!job) return;
    const char *cc = conn ? class_getName(object_getClass(conn)) : "(nil)";
    SBLogSync("REQ conn=%p cls=%s", (void *)conn, cc);
    job->conn = SBMsgC(conn, "retain");
    job->prompt = SBMsgC(text, "copy");
    job->gen = ++g_gen;
    g_busy = YES;
    if (g_partRef) { SBMsgC(g_partRef, "release"); g_partRef = NULL; }   // 1.6.14 新一轮清掉上轮 ref

#if SB_SYNC_AI
    // 1.4.5：在识别链里同步等答案（与 SiriPlus 时序一致），拿到后回主队列异步提交。
    SBLogSync("SYNC begin main=%d", pthread_main_np() ? 1 : 0);
    id err = nil;
    job->answer = SBNetPostSync(text, 3.0, &err);
    job->err = err;
    const char *sy = job->answer ? (const char *)SBMsgC(job->answer, "UTF8String") : NULL;
    SBLogSync("SYNC end len=%lu", sy ? (unsigned long)strlen(sy) : 0UL);
    g_busy = NO;
    SBLogSync("SYNC main submit");
    dispatch_async_f(dispatch_get_main_queue(), job, SBDoAnswer);
    return;
#endif

    SBLog("REQ start gen=%d", job->gen);
    SBNetPost(text, SBOnAnswer, job);
}

static void SBDoAnswer(void *ctx) {
    SBJob *job = (SBJob *)ctx;
    // 1.6.25：被改口作废的旧答案直接丢，而且绝不能清 g_busy——
    // 此时新的一轮已经把它设成 YES，旧 job 晚到一步就会把新轮的保护窗拆掉。
    if (job->gen != g_gen) {
        SBLogSync("RES stale drop gen=%d now=%d", job->gen, g_gen);
        // 1.8.76：作废只是"不再上屏"，结果本身要留下，不许凭空消失
        if (job->answer) {
            const char *sa = (const char *)SBMsgC(job->answer, "UTF8String");
            if (sa && *sa) sbResKeep(0, sa, "stale");
        }
        SBMsgC(job->conn, "release");
        if (job->prompt) SBMsgC(job->prompt, "release");
        free(job);
        return;
    }
    g_busy = NO;
    g_reqBusy = NO;
    const char *a = job->answer ? (const char *)SBMsgC(job->answer, "UTF8String") : NULL;
    int acted = 0;
    if (!a || !*a) {
        const char *e = job->err ? (const char *)SBMsgC(job->err, "UTF8String") : "?";
        SBLog("RES fail %s", e);
        // 1.6.5 兜底：AI 失败时把存下的原生回执放行，让 Siri 自己收尾，避免窗口永远在途。
        // 1.6.9：改成自己先说一句失败话术（AI 的 AddViews 提交时会顺带结账），
        // 不再无条件放行原生回答——否则失败就直接念出系统那句，一看就露馅。
        SBSayAsync("抱歉，我这边没有连上，过一会儿再问我一次吧", job->conn);
    } else {
        SBLogSync("RES answer len=%lu +%llums", (unsigned long)strlen(a), SBNetElapsedMs());
        // 1.6.6：先看是不是结构化动作指令（模型按系统提示只会输出一行 JSON）。
        int acted0 = sbTryAct(a, job->conn, job);
        acted = acted0;
        // 1.6.5：只有真的出了答案才记入上下文（失败轮不进历史，避免污染下一轮）。
        if (!acted && job->gen == g_gen) sbCtxAppend(job->prompt, job->answer);
#if SB_STAGE >= 4 && SB_NET_SUBMIT
        if (!acted) {
            // 1.6.13：首句若已经念过（spoke>0），收尾这条用「全文显示 + 只念剩下的」，
            // 否则全文显示 + 全文念。不再提交 TTS——AddViews 自己会念。
            size_t spoke = SBNetSpokeLen();
            id speak = job->answer;
            char *rest = NULL;
            if (spoke > 0) {
                const char *cs = (const char *)SBMsgC(job->answer, "UTF8String");
                if (cs && strlen(cs) > spoke) {
                    rest = strdup(cs + spoke);
                    if (rest) {
                        speak = SBStr(rest);
                        SBLogSync("ACE rest speak len=%lu", (unsigned long)strlen(rest));
                    }
                } else {
                    speak = nil;   // 整段都念过了，这条只显示不念
                    SBLogSync("ACE rest none");
                }
            }
            if (a && sbResGate(g_taskId, a, "final")) {
                sbResReplayPending(job->conn);   // 1.8.80：先把欠着的那条补显
                id cmd = SBAceAddViewsSplitRef(job->answer, speak, g_partRef);
                if (g_partRef) SBLogSync("ACE ref reuse=%d", cmd ? 1 : 0);
                if (cmd) {
                    // 1.8.96：改回「不结账提交」—— 这是历史上唯一真的会念出来的路径
                    // （1.6.10/1.6.11 的实测：noFlush 时窗口还留着，Siri 才会朗读）。
                    // 一旦 SBFlushHeldReply 放行原生 reply，本轮就算结束，之后提交只上屏不出声。
                    // 所以这里只提交、不结账，把结账推到后面自己掌握（8 秒兜底）。
                    SBSubmitAceNoFlush(cmd, job->conn);
                    int fgen = g_gen;
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(8 * NSEC_PER_SEC)),
                                   dispatch_get_main_queue(), ^{
                        if (g_gen != fgen) {
                            SBLogSync("RES flush after speak skip gen=%d now=%d", fgen, g_gen);
                            return;
                        }
                        SBLogSync("RES flush after speak");
                        SBFlushHeldReply();
                    });
                }
            } else {
                // 1.8.76：重复或面板不在 => 不提交到已结束的请求，结果已在仓里
                // 1.8.88：但回执不能当场放。首段（PART）已经提交、Siri 正在念这句，
                // 这里秒 flush 会把音频会话掐掉 —— 用户听感就是「第二阶段起全哑」。
                // 延迟 1.5 秒再结账，让这句话念完；带轮次校验，用户已说下一句就跳过。
                int fgen = g_gen;
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1500 * NSEC_PER_MSEC)),
                               dispatch_get_main_queue(), ^{
                    if (g_gen != fgen) { SBLogSync("RES flush skip gen=%d now=%d", fgen, g_gen); return; }
                    SBLogSync("RES flush delayed");
                    SBFlushHeldReply();
                });
            }
            if (rest) free(rest);
        }
#endif
    }
    SBMsgC(job->conn, "release");
    if (job->prompt) SBMsgC(job->prompt, "release");
    free(job);
    // 1.6.25：答案已经呈现，再守 2 秒——系统自己那句往往晚这一两百毫秒才到。
    // 1.8.92：执行类（ui/app/shortcut）不能开冷却。冷却会把 SAUIAddViews /
    // SAPreSynthesizeTTS 一律吞掉，而我们刚交给原生管线的那句「好的」正要从这里过，
    // 一吞就是「说了不出声」，还会连累系统自己的命令。
    if (!acted) SBCoolStart(2.0);
    else SBLogSync("COOL skip act");
}

static void SBOnAnswer(void *ctx, id answer, id err) {
    SBJob *job = (SBJob *)ctx;
    job->answer = answer ? SBMsgC(answer, "copy") : nil;
    if (err) job->err = SBMsgC(err, "copy");
#if SB_STAGE >= 4
    // 与 SiriPlus 一致：AI 文本落地后 DispatchQueue.main.async 提交 ACE。
    // isa 签名问题解决后，提交不再依赖调用线程。
    SBLogSync("RES main submit siri=%d pvc=%d", SBSiriPresentVisibleState(), SBSiriPVCReady());
    dispatch_async_f(dispatch_get_main_queue(), job, SBDoAnswer);
#else
    dispatch_async_f(dispatch_get_main_queue(), job, SBDoAnswer);
#endif
}
#endif

static void SBProbeOnce(void) {
    if (g_probed) return;
    g_probed = 1;
    const char *classes[] = { "AFConnection", "AFConnectionClientServiceDelegate",
                              "SAUIAddViews", "SAUIAssistantUtteranceView", "SAPreSynthesizeTTS" };
    for (int i = 0; i < 5; i++) SBLog("PROBE class %s=%d", classes[i], SBHasClassC(classes[i]) ? 1 : 0);
    Class conn = objc_getClass("AFConnection");
    if (conn) {
        const char *sels[] = { "_tellSpeechDelegateSpeechRecognized:", "_handleCommand:reply:",
                               "startRequestWithText:", "speechRecognized:" };
        for (int i = 0; i < 4; i++) {
            Method m = class_getInstanceMethod(conn, sel_registerName(sels[i]));
            SBLog("PROBE sel %s=%d", sels[i], m ? 1 : 0);
        }
    }
}

// ============ 1.6.24：剪贴板本地预判 ============
// 原来的做法是「AI 回 {"action":"clip"} 再重开一轮」，但 AI 看不见剪贴板，
// 最可能的反应是自己编一段；就算回了 JSON，也要作废当前轮、重开窗口，观感很差。
// 改成识别阶段就判断：句子里提到剪贴板，本地读一次、内容直接拼进 prompt，只发一次请求。
// changeCount 未变就复用缓存，避免每句都读、反复弹「允许粘贴」。
static BOOL sbClipWanted(const char *t) {
    static const char *kw[] = { "剪贴板", "粘贴板", "我复制", "刚复制", "复制的内容",
                                "复制的那段", "复制的文字", NULL };
    if (!t) return NO;
    for (int i = 0; kw[i]; i++) if (strstr(t, kw[i])) return YES;
    return NO;
}

static long long g_clipCC = -1;
static char *g_clipCache = NULL;

static id sbClipReadCached(void) {
    Class pbCls = objc_getClass("UIPasteboard");
    if (!pbCls) { SBLogSync("CLIP no class"); return nil; }
    id pb = SBMsgC((id)pbCls, "generalPasteboard");
    if (!pb) { SBLogSync("CLIP no pb"); return nil; }
    long long cc = ((long long (*)(id, SEL))objc_msgSend)(pb, sel_registerName("changeCount"));
    if (cc == g_clipCC && g_clipCache) return SBStr(g_clipCache);
    id s = SBMsgC(pb, "string");
    if (!s) { SBLogSync("CLIP empty"); return nil; }
    const char *cs = (const char *)SBMsgC(s, "UTF8String");
    if (!cs || !*cs) { SBLogSync("CLIP empty"); return nil; }
    free(g_clipCache);
    g_clipCache = strdup(cs);
    g_clipCC = cc;
    return SBStr(cs);
}

// 命中剪贴板意图时，把「剪贴板内容 + 原问题」合成一条 prompt
static id sbClipAugment(const char *t) {
    id clip = sbClipReadCached();
    const char *cs = clip ? (const char *)SBMsgC(clip, "UTF8String") : NULL;
    if (!cs || !*cs) return nil;
    size_t need = strlen(cs) + strlen(t) + 300;
    if (need > 1600) need = 1600;
    char *buf = calloc(1, need);
    if (!buf) return nil;
    snprintf(buf, need, "我剪贴板里的文字是：%.900s\n我的问题是：%.400s\n请结合剪贴板内容直接回答。", cs, t);
    id r = SBStr(buf);
    free(buf);
    SBLogSync("CLIP pre len=%lu", (unsigned long)strlen(cs));
    return r;
}

// 1.8.101：收尾话短路。「还有别的要做的吗」之后用户说「没有了」，以前会被当成
// 新任务发去云端（日志里 TEXT q=<退下> 也走了 TASK start ai），白等 1.5 秒还占一次会话。
static int sbQuitTry(const char *s) {
    if (!s || !*s) return 0;
    const char *p = SBStripWake(s);
    if (!p || !*p) return 0;
    char buf[64];
    size_t n = 0;
    while (*p && n < sizeof(buf) - 1) {
        if (*p == ' ' || *p == '\t') break;
        if (!strncmp(p, "，", 3) || !strncmp(p, "。", 3) ||
            !strncmp(p, "！", 3) || !strncmp(p, "？", 3)) break;
        buf[n++] = *p++;
    }
    buf[n] = 0;
    if (!n || n > 12) return 0;   // 只认短口令，长句照常往下走
    static const char *kQuit[] = {
        "退下", "退出", "不用了", "算了", "没了", "没有了", "没别的",
        "没别的事", "没事了", "拜拜", "结束", "不用", "好退下", NULL
    };
    for (int i = 0; kQuit[i]; i++) {
        if (!strcmp(buf, kQuit[i])) {
            SBLogSync("RT quit <%s>", buf);
            g_gen++;
            g_reqBusy = NO;
            SBAISetPending(NO);
            SBCoolClear();
            return 1;
        }
    }
    return 0;
}

// 1.8.104：手势词表。手势是有限词汇，本地直通、不发云端，免得「往上滑」被 ASR 听成
// 「晚上好」之后又变成一次新会话。「晚上好/晚上滑」这类只在接续任务窗口里才当上滑，
// 平时说「晚上好」还是问候。
typedef struct { double x1, y1, x2, y2; int ms; int home; char nm[8]; } SBGesTask;

static void *sbGesThread(void *p) {
    SBGesTask *t = (SBGesTask *)p;
    if (!t) return NULL;
    // 面板还在前台就滑不到 App 上；等它收（与执行层同一套 2.5 秒上限）
    if (SBSiriVisible()) {
        for (int i = 0; i < 25 && SBSiriVisible(); i++) usleep(100000);
    }
    int rc = 0;
    if (t->home) {
        SBAxisExec("home2");
    } else {
        rc = SBTouchSwipe(t->x1, t->y1, t->x2, t->y2, t->ms);
    }
    SBLogSync("GEST done <%s> rc=%d vis=%d", t->nm, rc, SBSiriVisible());
    free(t);
    return NULL;
}

// 1.8.107：手势判定改为音素结构匹配。
// 不再枚举「往上滑 / 上滑 / 上华 / 晚上滑」—— 只问两件事：
//   ① 有没有「动作音」（hua=滑/划/华/画/花，fan=翻，gun=滚，sao=扫，tui=推）
//   ② 有没有「方向音」（shang=上，xia=下，zuo=左，you=右）
// 同音字共享拼音组，所以 ASR 错成哪个字都不影响判定；以后新增同音也不需要改代码。
static int sbGesDir(const char *p, int inTask) {
    if (!p || !*p) return -1;
    if (strlen(p) > 36) return -1;   // 长句不猜

    static const char *kHome[] = { "桌面", "主屏", "首页", NULL };
    for (int i = 0; kHome[i]; i++) if (strstr(p, kHome[i])) return 5;
    if (strstr(p, "返回") || strstr(p, "退回")) return 4;

    int hasAct = SBHasPy(p, "hua") || SBHasPy(p, "fan") || SBHasPy(p, "gun")
              || SBHasPy(p, "sao") || SBHasPy(p, "tui");

    int pu = SBFindPyPos(p, "shang");
    int pd = SBFindPyPos(p, "xia");
    int pl = SBFindPyPos(p, "zuo");
    int pr = SBFindPyPos(p, "you");

    if (!hasAct) {
        // 接续态兜底：短句里只有方向音、且没有任何动词音 —— 接续任务时用户几乎只会说动作词。
        // 「晚上好」在接续态也算上滑（ASR 把「往上滑」听成「晚上好」是实测高发）。
        // 但有动词音就不算：「看一下」= kan+yixia，不能被当成下滑。
        static const char *kVerb[] = {
            "kan", "da", "dian", "zhao", "sou", "cha", "xie", "fa", "mai",
            "kai", "guan", "xuan", "shuo", "wen", "ting", NULL
        };
        int hasVerb = 0;
        for (int i = 0; kVerb[i]; i++) if (SBHasPy(p, kVerb[i])) { hasVerb = 1; break; }
        if (inTask && !hasVerb && SBHanCount(p) <= 5) {
            if (pu >= 0 && pd < 0) return 0;
            if (pd >= 0 && pu < 0) return 1;
            if (pl >= 0) return 2;
            if (pr >= 0) return 3;
        }
        return -1;
    }

    // 上下同时出现按后出现的为准（「从上往下」→ down）
    if (pu >= 0 && pd >= 0) return (pd > pu) ? 1 : 0;
    if (pd >= 0) return 1;
    if (pu >= 0) return 0;
    if (pl >= 0) return 2;
    if (pr >= 0) return 3;
    return -1;
}

static int sbGestureTry(const char *s) {
    if (!s || !*s) return 0;
    const char *p = SBStripWake(s);
    if (!p || !*p) return 0;
    if (strlen(p) > 40) return 0;
    const char *act = SBActAppName();
    int inTask = (act && act[0]) ? 1 : 0;
    SBGesTask *t = calloc(1, sizeof(SBGesTask));
    if (!t) return 0;

    int dir = sbGesDir(p, inTask);
    if (dir < 0) { free(t); return 0; }

    if (dir == 0) {
        t->x1 = 215; t->y1 = 760; t->x2 = 215; t->y2 = 220; t->ms = 350;
        snprintf(t->nm, sizeof t->nm, "up");
    } else if (dir == 1) {
        t->x1 = 215; t->y1 = 220; t->x2 = 215; t->y2 = 760; t->ms = 350;
        snprintf(t->nm, sizeof t->nm, "down");
    } else if (dir == 2) {
        t->x1 = 380; t->y1 = 470; t->x2 = 40; t->y2 = 470; t->ms = 300;
        snprintf(t->nm, sizeof t->nm, "left");
    } else if (dir == 3) {
        t->x1 = 40; t->y1 = 470; t->x2 = 380; t->y2 = 470; t->ms = 300;
        snprintf(t->nm, sizeof t->nm, "right");
    } else if (dir == 4) {
        t->x1 = 4; t->y1 = 480; t->x2 = 380; t->y2 = 480; t->ms = 500;
        snprintf(t->nm, sizeof t->nm, "back");
    } else {
        t->home = 1;
        snprintf(t->nm, sizeof t->nm, "home");
    }

    char pybuf[192];
    SBPySeq(p, pybuf, (int)sizeof pybuf);
    SBLogSync("GEST <%s> py=<%s> -> %s inTask=%d", p, pybuf, t->nm, inTask);
    pthread_t th;
    if (pthread_create(&th, NULL, sbGesThread, t) == 0) pthread_detach(th);
    else free(t);
    SBCoolClear();
    SBAISetPending(NO);
    return 1;
}

// 1.8.107：给文本请求入口（打字）用 —— 只跑手势判定/执行，命中返回 1
int SBLocalGestureTry(const char *s) {
    return sbGestureTry(s);
}

// 1.8.104：接续任务里的「搜索X」本地直通。
// 以前规则层把「搜索和平精英」判成 app:和平精英+搜索 交系统，系统就去 App Store 搜，
// 于是跳到 App Store。现在只要还停在某个 App 里，就把关键词交给 search 动词本 App 内搜。
typedef struct { char cmd[400]; } SBCsTask;

static void *sbCsThread(void *p) {
    SBCsTask *t = (SBCsTask *)p;
    if (t) {
        SBAxisExec(t->cmd);
        free(t);
    }
    return NULL;
}

static int sbContSearchTry(const char *s) {
    const char *act = SBActAppName();
    if (!act || !act[0]) return 0;
    if (!s || !*s) return 0;
    if (strlen(s) > 80) return 0;
    if (strstr(s, "打开") || strstr(s, "关掉")) return 0;   // 有打开/关闭动作，交给正常路由
    if (strstr(s, "怎么") || strstr(s, "为什么") || strstr(s, "如何")) return 0;

    const char *hit = NULL;
    static const char *kSv[] = { "搜索一下", "搜索", "搜一下", "搜搜", "查一下", "查找", "找一下", NULL };
    for (int i = 0; kSv[i]; i++) {
        const char *q = strstr(s, kSv[i]);
        if (q) { hit = q + strlen(kSv[i]); break; }
    }
    if (!hit) {
        const char *q = strstr(s, "搜");
        if (q) hit = q + 3;
    }
    if (!hit || !*hit) return 0;

    // 去掉前导空格标点、尾部语气词
    while (*hit == ' ' || *hit == '\t') hit++;
    if (!strncmp(hit, "一下", 6)) hit += 6;
    while (*hit == ' ' || *hit == '\t') hit++;
    char kw[96];
    size_t kn = 0;
    while (hit[kn] && kn < sizeof kw - 1) {
        if (!strncmp(hit + kn, "一下", 6) || !strncmp(hit + kn, "看看", 6) ||
            !strncmp(hit + kn, "吧", 3) || !strncmp(hit + kn, "啊", 3)) break;
        if (hit[kn] == ' ' || hit[kn] == '\t') break;
        kw[kn] = hit[kn]; kn++;
    }
    kw[kn] = 0;
    if (kn < 3 || kn > 60) return 0;   // 至少一个字（中文 3 字节）

    SBCsTask *t = calloc(1, sizeof(SBCsTask));
    if (!t) return 0;
    snprintf(t->cmd, sizeof t->cmd,
             "ui {\"verb\":\"search\",\"app\":\"%s\",\"text\":\"%s\"}", act, kw);
    SBLogSync("GEST search cont app=%s kw=%s", act, kw);
    pthread_t th;
    if (pthread_create(&th, NULL, sbCsThread, t) == 0) pthread_detach(th);
    else { free(t); return 0; }
    SBCoolClear();
    SBAISetPending(NO);
    return 1;
}

// 1.8.106：「用AI执行…」显式前缀 —— 用户手动指定这一句只走云端模型，
// 跳过本机手势/收尾/接续搜索，也跳过系统的原生规则（防止「往上滑」被系统当找人）。
// 命中返回去掉前缀后的正文，未命中返回 NULL。
static const char *sbForceAIPrefix(const char *s) {
    if (!s || !*s) return NULL;
    const char *p = SBStripWake(s);
    if (!p || !*p) return NULL;
    static const char *K[] = {
        "用AI执行", "用ai执行", "让AI执行", "让ai执行", "用AI来执行", "用ai来执行",
        "交给AI执行", "交给ai执行", "走AI执行", "走ai执行",
        "AI执行", "ai执行", "用AI", "用ai", "让AI", "让ai", "交给AI", "交给ai", "走AI", "走ai",
        NULL
    };
    for (int i = 0; K[i]; i++) {
        size_t L = strlen(K[i]);
        if (strncmp(p, K[i], L) != 0) continue;
        const char *r = p + L;
        while (*r == ' ' || *r == '\t') r++;
        // 只吃掉中文逗号/顿号这类分隔，别把正文第一个字当分隔
        if ((unsigned char)r[0] == 0xEF && (unsigned char)r[1] == 0xBC && (unsigned char)r[2] == 0x8C) r += 3; // ，
        if (*r == ',' || *r == ':') r++;
        while (*r == ' ' || *r == '\t') r++;
        if (*r) return r;
    }
    // 1.8.107：音素兜底 —— ASR 实测把「用AI」听成「用AR / 用爱 / 用哎」，
    // 汉字表怎么加都追不上，这里按拼音接住：yong/rang/zou + ai(或 a 开头的字母词)
    {
        static char pbuf[512];
        static const char *KP[] = { "yong ai", "rang ai", "zou ai", "jiao gei ai", NULL };
        for (int i = 0; KP[i]; i++) {
            if (SBPyPrefixStrip(p, KP[i], pbuf, (int)sizeof pbuf) > 0 && pbuf[0]) {
                return pbuf;
            }
        }
    }
    return NULL;
}

// 1.8.107：给文本请求入口用 —— 是否命中「用AI执行」前缀（不改文本，只判定）
int SBForceAIWanted(const char *s) {
    return sbForceAIPrefix(s) ? 1 : 0;
}

static void SBOnText(id text, id conn) {
#if SB_STAGE >= 2
    SBProbeOnce();
#endif
    const char *t = text ? (const char *)SBMsgC(text, "UTF8String") : NULL;
    SBLog("TEXT len=%lu", t ? (unsigned long)strlen(t) : 0UL);
    if (t) SBLogSync("TEXT q=<%s>", t);
    if (t && *t) {
        char pyb[192];
        SBPySeq(t, pyb, (int)sizeof pyb);
        SBLogSync("TEXT py=<%s>", pyb);
    }
#if SB_STAGE == 2
    static int probed = 0;
    if (!probed) { probed = 1; sbConstructProbe(); }
#endif
#if SB_STAGE >= 1
    if (!t || !*t) return;
    // 1.8.106：显式「用AI执行…」—— 强制只走云端，本地规则与系统原生一律让路
    int forceAI = 0;
    {
        const char *rest = sbForceAIPrefix(t);
        if (rest) {
            SBLogSync("TEXT force-ai raw=<%s> rest=<%s>", t, rest);
            id nt = SBStr(rest);
            if (nt) { text = nt; t = rest; forceAI = 1; }
        }
    }
    // 1.6.19：念读/等答案途中来一句“停”，直接结束本轮（放行回执 → 关窗 → 停念）
    if (!forceAI && SBInterruptTry(t)) return;
    // 1.8.101：收尾话（退下/没有了/算了）直接收，不发云端
    if (!forceAI && sbQuitTry(t)) return;
    // 1.8.104：手势本地直通（上滑/下滑/返回…），不发云端、不等 1.5 秒
    // 1.8.107：best 判不出来时，用 ASR 的其它候选兜底 —— best 听错、次优候选听对是常态
    if (!forceAI) {
        int gest = sbGestureTry(t);
        if (!gest) {
            char cb[6][192];
            int nc = SBLastCandidateTexts(cb, 6);
            for (int i = 0; i < nc; i++) {
                if (!strcmp(cb[i], t)) continue;
                if (sbGestureTry(cb[i])) {
                    SBLogSync("CAND #%d <%s> -> gest", i, cb[i]);
                    gest = 1;
                    break;
                }
            }
        }
        if (gest) return;
    }
    // 1.8.104：接续任务里的「搜索X」在本 App 内直通，避免被判成"搜索某个 App"跳 App Store
    if (!forceAI && sbContSearchTry(t)) return;
    // 1.8.60：每句新话先弃掉上一轮（作废在途答案 / 取消网络 / 放行回执 / 清 busy），
    // 否则上一轮的异步结果（快捷指令超时提示、旧 AI 答案）会塞进这一轮的窗口。
    SBAbandonTurn("new text");
    // Phase 2：agent=1 时，任务执行交给 Agent（模型 + 工具循环）。
    // 只有会话控制（打断/退下/手势）还留在本地，这是文档允许保留的「确定性约束」。
    if (!forceAI && SBAgentEnabled()) {
        unsigned long arid = SBRouteNextSeq();
        // 1.8.158：Agent 接管 = 这一轮由我们答，必须立刻按住原生那条回答。
        // 不设 pending 时 SBObserve 放行原生 SAUIAddViews，Siri 会先用服务端音频念一遍，
        // 我们再本地念一遍 —— 用户听到的就是「两个回答一起」（实测 pend=0 那轮）。
        SBAISetPending(YES);
        if (SBAgentStart(t, conn)) {
            SBLogSync("RT #%lu <%s> -> agent hold", arid, t);
            return;
        }
        SBAISetPending(NO);   // 起不来就放行，交回原生
        SBLogSync("RT #%lu agent start failed -> fallback", arid);
    }
    // 1.8.59：统一路由——只问一处，拿到「谁答 + 凭什么」，日志带请求序号。
    // 原来三段 if 各自打 IRX，快捷指令那条甚至先执行再判，出问题没法复盘顺序。
    {
        char why[96] = { 0 }, scName[128] = { 0 };
        unsigned long rid = SBRouteNextSeq();
        int route = SB_ROUTE_AI;
        if (forceAI) {
            SBLogSync("RT #%lu <%s> -> force-ai", rid, t);
        } else {
            route = SBRoutePlan(text, why, (int)sizeof why, scName, (int)sizeof scName);
        }
        if (route == SB_ROUTE_SHORTCUT) {
            SBLogSync("RT #%lu <%s> -> shortcut(%s)", rid, t, scName);
            if (SBShortcutRunNamed(scName, conn)) return;
            SBLogSync("RT #%lu shortcut fail -> ai", rid);
        } else if (route == SB_ROUTE_NATIVE_QUERY) {
            SBLogSync("RT #%lu <%s> -> native(%s)", rid, t, why);
            return;
        } else if (route == SB_ROUTE_NATIVE) {
            SBLogSync("RT #%lu <%s> -> native(%s)", rid, t, why);
            return;
        } else {
            // 1.8.81：AI 分支里先过一遍本地白名单，只判定不执行（结论进日志）
            // 1.8.85：open / home 不再送云端。SBRecog 的识别回调第一步就调了 g_origRec，
            // 也就是说「打开微信」「回桌面」系统原生流程早就在本地跑完了；我们再请求一次
            // 只会让用户多等 1.5 秒，还会把系统那条原生回答吞掉。这里直接放行：
            // 不请求、不提交答案，并清掉冷却让系统自己的回答能正常上屏。
            char qact[16], qarg[128];
            if (!forceAI && SBQuickClassify(t, qact, (int)sizeof qact, qarg, (int)sizeof qarg)) {
                if (!strcmp(qact, "open") || !strcmp(qact, "home")) {
                    SBLogSync("RT #%lu <%s> -> quick(%s|%s) pass-native", rid, t, qact, qarg);
                    SBCoolClear();
                    return;
                }
                SBLogSync("RT #%lu <%s> -> quick(%s|%s) cloud", rid, t, qact, qarg);
            } else if (SBQuickSensitive(t)) {
                SBLogSync("RT #%lu <%s> -> cloud(sensitive)", rid, t);
            } else {
                SBLogSync("RT #%lu <%s> -> ai", rid, t);
            }
        }
    }
#if SB_STAGE >= 3
    // 1.6.24：剪贴板类问题在这里就地取内容，一次请求搞定（读不到就按普通问题走）
    if (sbClipWanted(t)) {
        id aug = sbClipAugment(t);
        if (aug) { SBRequest(aug, conn); return; }
    }
    SBRequest(text, conn);
#endif
#endif
}

// ============ 启动：只做注册 ============

// 探针只在「用户真的触发 Siri」时才跑（铁律14：启动阶段不跑危险测试）
// 每步一条同步日志，崩在哪条就是哪条不可用。
static void sbBlockProbe(void) {
    SBLogSync("SELFTEST blk ok");
}

static void sbConstructProbe(void) {
    SBLogSync("STEP 1 str");
    id s = SBStr("selftest-plain");
    SBLogSync("STEP 1 ok p=%p", (void *)s);

    SBLogSync("STEP 2 arr");
    id arr = SBArr1(s);
    SBLogSync("STEP 2 ok p=%p", (void *)arr);

    SBLogSync("STEP 3 dict");
    id dict = SBDict2(s, SBStr("k"), arr, SBStr("a"));
    SBLogSync("STEP 3 ok p=%p", (void *)dict);

    SBLogSync("STEP 4 uuid");
    id uuid = SBUUIDStr();
    SBLogSync("STEP 4 ok p=%p", (void *)uuid);

    SBLogSync("STEP 5 block");
    dispatch_async(dispatch_get_main_queue(), ^{ sbBlockProbe(); });
}

// arm64e SDK 的 thread_state 字段是 opaque 名，这里按固定布局自读寄存器
typedef struct { unsigned long long x[29]; unsigned long long fp, lr, sp, pc; } SbTS;
typedef struct { unsigned long long far_; unsigned int esr_; unsigned int exc_; SbTS ss; } SbMC;

static void sbSigHandler(int sig, siginfo_t *si, void *uc) {
    static volatile int g_inSig = 0;
    if (g_inSig) { signal(sig, SIG_DFL); return; }
    g_inSig = 1;
    ucontext_t *u = (ucontext_t *)uc;
    if (u && u->uc_mcontext) {
        const SbMC *m = (const SbMC *)u->uc_mcontext;
        SBLogCrit("SIG%d far=%p pc=%p lr=%p", sig, si ? si->si_addr : NULL,
                  (void *)m->ss.pc, (void *)m->ss.lr);
        SBLogCrit("SIG%d x0=%p x1=%p x2=%p", sig,
                  (void *)m->ss.x[0], (void *)m->ss.x[1], (void *)m->ss.x[2]);
        SBLogCrit("SIG%d x3=%p x8=%p sp=%p", sig,
                  (void *)m->ss.x[3], (void *)m->ss.x[8], (void *)m->ss.sp);
        SBLogCrit("SIG%d x16=%p x17=%p x9=%p", sig,
                  (void *)m->ss.x[16], (void *)m->ss.x[17], (void *)m->ss.x[9]);
        SBLogCrit("SIG%d x10=%p x11=%p x12=%p", sig,
                  (void *)m->ss.x[10], (void *)m->ss.x[11], (void *)m->ss.x[12]);
        SBLogCrit("SIG%d x13=%p x14=%p x15=%p", sig,
                  (void *)m->ss.x[13], (void *)m->ss.x[14], (void *)m->ss.x[15]);
        // 读出崩溃点前后各 4 条指令，本地反汇编定位语义
        unsigned long long ppc = m->ss.pc & 0x00007fffffffffffULL;
        if (ppc > 0x100000000ULL && ppc < 0x300000000ULL) {
            const volatile unsigned int *base = (const volatile unsigned int *)(uintptr_t)(ppc - 16);
            for (int i = 0; i < 8; i += 2) {
                SBLogCrit("SIG%d iw%d %08x %08x", sig, i, base[i], base[i + 1]);
            }
        }
        // 调用方窗口：lr-4 即系统调用 reply 的那条指令，决定密钥与上下文
        unsigned long long plr = m->ss.lr & 0x00007fffffffffffULL;
        if (plr > 0x100000000ULL && plr < 0x300000000ULL) {
            const volatile unsigned int *lb = (const volatile unsigned int *)(uintptr_t)(plr - 20);
            for (int i = 0; i < 8; i += 2) {
                SBLogCrit("SIG%d lw%d %08x %08x", sig, i, lb[i], lb[i + 1]);
            }
        }
        // SEL 本质就是字符串指针：把 x1 当方法名读出来（限定 shared cache 范围）
        unsigned long long sp1 = m->ss.x[1];
        if (sp1 > 0x100000000ULL && sp1 < 0x300000000ULL) {
            char nm[33];
            int k = 0;
            const unsigned char *p = (const unsigned char *)(uintptr_t)sp1;
            for (; k < 32; k++) {
                unsigned char ch = p[k];
                if (ch < 0x20 || ch > 0x7e) break;
                nm[k] = (char)ch;
            }
            nm[k] = 0;
            if (k > 1) SBLogCrit("SIG%d sel=%s", sig, nm);
        }
    } else {
        SBLogCrit("SIG%d nocontext far=%p", sig, si ? si->si_addr : NULL);
    }
    signal(sig, SIG_DFL);
}

void SBSignalGuard(void) {
    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_sigaction = sbSigHandler;
    sa.sa_flags = SA_SIGINFO;
    sigaction(SIGBUS, &sa, NULL);
    sigaction(SIGSEGV, &sa, NULL);
    sigaction(SIGILL, &sa, NULL);
    sigaction(SIGTRAP, &sa, NULL);
}

static int sbContainsCI(const char *s, const char *sub) {
    if (!s || !sub || !*sub) return 0;
    size_t n = strlen(sub);
    for (; *s; s++) if (!strncasecmp(s, sub, n)) return 1;
    return 0;
}

// 1.8.64：只做诊断。把 SpringBoard 里所有名字带 siri 的类、以及它们身上
// 可能"呈现/开窗/激活/收起"的方法打进日志，用来找"动作跑完后重新把 Siri 面板拉起来"的入口。
// 只在后台跑一次，不调用任何方法，纯枚举。
static void *sbDumpSiriClassesThread(void *arg) {
    (void)arg;
    int n = objc_getClassList(NULL, 0);
    if (n <= 0) return NULL;
    Class *cls = (Class *)malloc(sizeof(Class) * (size_t)n);
    if (!cls) return NULL;
    n = objc_getClassList(cls, n);
    int hits = 0;
    for (int i = 0; i < n; i++) {
        const char *nm = class_getName(cls[i]);
        if (!nm) continue;
        const char *p = nm;
        int isSiri = 0;
        // 1.8.65：上一版全量扫类在中途把线程搞死了（只走到 48 个类）。
        // 收窄到真正跟"Siri 面板/界面会话"相关的三组前缀，避开 SA/SiriCore 那些数据类。
        for (; *p; p++) {
            if (!strncasecmp(p, "AFUISiri", 8) || !strncasecmp(p, "SiriUI", 6) ||
                !strncasecmp(p, "SiriPresentation", 16) || !strncasecmp(p, "SUSUI", 5)) { isSiri = 1; break; }
        }
        if (!isSiri) continue;
        hits++;
        SBLogSync("CLS %s", nm);
        unsigned mc = 0;
        Method *ms = class_copyMethodList(cls[i], &mc);
        unsigned shown = 0;
        for (unsigned k = 0; k < mc && shown < 40; k++) {
            const char *sn = sel_getName(method_getName(ms[k]));
            if (!sn) continue;
            if (sbContainsCI(sn, "present") || sbContainsCI(sn, "show") || sbContainsCI(sn, "activat") ||
                sbContainsCI(sn, "dismiss") || sbContainsCI(sn, "startUI") || sbContainsCI(sn, "begin") ||
                sbContainsCI(sn, "wake")) {
                SBLogSync("CLSM %s -%s", nm, sn);
                shown++;
            }
        }
        free(ms);
    }
    free(cls);
    SBLogSync("CLS dump done siri_classes=%d", hits);
    return NULL;
}

// 1.8.67：精确探针（只按名字取类，不做全表枚举）。
// 1.8.64/1.8.65 的全表扫类在 RootHide 上会把 SpringBoard 打死（-9），确认不能再走那套。
// 这里只在 /var/mobile/Library/SiriBridge/dumpcls 存在时才跑，跑完删掉该文件避免反复。
static void *sbProbeSiriClassesThread(void *arg) {
    (void)arg;
    const char *names[] = {
        "SiriPresentationViewController",
        "SiriPresentationPineBoardMainScreenViewController",
        "SiriPresentationOptions",
        "SiriPresentationStateProvider",
        "SiriPresentationIdentifierTransport",
        "AFUISiriSession",
        "SiriActivationConnection",
        "SiriActivationContext",
        "SiriPresentationService",
        // 1.8.98：重开面板要补 requestOptions，先把这些候选类型摊开看参数类型
        "SiriRequestOptions",
        "AFRequestInfo",
        "AFRequestOptions",
        "SiriPresentationRequestOptions",
        "SiriPresentationRequestOptionsType",
        "SiriPresentationActivationRequest",
        NULL
    };
    // 1.8.98：AFConnection 上跟 request / present / option 有关的方法，带类型编码
    {
        Class c = objc_getClass("AFConnection");
        if (c) {
            unsigned mc = 0;
            Method *ms = class_copyMethodList(c, &mc);
            for (unsigned k = 0; k < mc; k++) {
                const char *sn = sel_getName(method_getName(ms[k]));
                if (!sn) continue;
                if (sbContainsCI(sn, "request") || sbContainsCI(sn, "present") ||
                    sbContainsCI(sn, "option") || sbContainsCI(sn, "start")) {
                    const char *enc = method_getTypeEncoding(ms[k]);
                    SBLogCrit("PROBER AFConnection -%s %s", sn, enc ? enc : "?");
                }
            }
            free(ms);
        }
    }
    for (int i = 0; names[i]; i++) {
        Class c = objc_getClass(names[i]);
        SBLogCrit("PROBE class %s exists=%d", names[i], c ? 1 : 0);
        if (!c) continue;
        unsigned mc = 0;
        Method *ms = class_copyMethodList(c, &mc);
        SBLogCrit("PROBE class %s methods=%u", names[i], mc);
        for (unsigned k = 0; k < mc && k < 400; k++) {
            const char *sn = sel_getName(method_getName(ms[k]));
            if (!sn) continue;
            if (sbContainsCI(sn, "present") || sbContainsCI(sn, "activat") || sbContainsCI(sn, "begin") ||
                sbContainsCI(sn, "start") || sbContainsCI(sn, "show") || sbContainsCI(sn, "dismiss") ||
                sbContainsCI(sn, "wake") || sbContainsCI(sn, "host") || sbContainsCI(sn, "window") ||
                sbContainsCI(sn, "session") || sbContainsCI(sn, "mode") || sbContainsCI(sn, "request") ||
                sbContainsCI(sn, "init") || sbContainsCI(sn, "option") || sbContainsCI(sn, "context")) {
                // 1.8.98：带上类型编码，才能看清每个参数到底是什么类
                const char *enc = method_getTypeEncoding(ms[k]);
                SBLogCrit("PROBEM %s -%s %s", names[i], sn, enc ? enc : "?");
            }
        }
        free(ms);
    }
    SBLogCrit("PROBE done");
    unlink(SB_HOME_DIR "/dumpcls");
    return NULL;
}

// 1.8.107：延迟扫描文本入口 —— 启动瞬间 Siri 相关类可能还没加载，
// 等 12 秒（SpringBoard 已稳定、用户多半已唤醒过一次 Siri）再扫，只读、不 swizzle。
static void *sbEntryScanThread(void *p) {
    (void)p;
    sleep(12);
    SBInstallTextRequestHooks();
    return NULL;
}

static int sbProbeRequested(void) {
    return access(SB_HOME_DIR "/dumpcls", F_OK) == 0;
}

// 1.8.191：崩溃取证。
// SpringBoard 主队列里的 block 抛出未捕获的 ObjC 异常时，系统只会
// __objc_terminate → abort，ips 里那 20 帧在 unwind 阶段就被清干净了，
// 只剩 libdispatch / CoreFoundation，看不到是谁抛的。
// 这里挂一个 handler，在 abort 之前把 name / reason / callStackSymbols 落盘。
// 注意：崩溃时刻任何锁都可能正被当前线程持有（日志写队列的锁尤其），
// 所以这里绝不能走 SBLogSync，只能裸 open/write。
static void sbUncaughtHandler(NSException *e) {
    char buf[8192];
    int n = 0;
    struct timeval tv;
    gettimeofday(&tv, NULL);
    n += snprintf(buf + n, sizeof buf - (size_t)n,
                  "=== UNCAUGHT %ld.%03d ===\n", (long)tv.tv_sec, (int)(tv.tv_usec / 1000));
    const char *nm = "?";
    const char *rs = "?";
    @try { const char *p = [[e name] UTF8String]; if (p) nm = p; } @catch (id x) {}
    @try { const char *p = [[e reason] UTF8String]; if (p) rs = p; } @catch (id x) {}
    n += snprintf(buf + n, sizeof buf - (size_t)n, "name=%s\nreason=%s\n", nm, rs);
    @try {
        NSArray *st = [e callStackSymbols];
        NSUInteger c = st ? [st count] : 0;
        for (NSUInteger i = 0; i < c && n < (int)sizeof buf - 256; i++) {
            const char *s = [[st objectAtIndex:i] UTF8String];
            if (!s) continue;
            n += snprintf(buf + n, sizeof buf - (size_t)n, "  %s\n", s);
        }
    } @catch (id x) {}
    n += snprintf(buf + n, sizeof buf - (size_t)n, "=== END UNCAUGHT ===\n");

    const char *paths[] = {
        SB_HOME_DIR "/sb.log",
        "/var/mobile/Documents/aiassist/text.log",
        NULL
    };
    for (int i = 0; paths[i]; i++) {
        int fd = open(paths[i], O_WRONLY | O_CREAT | O_APPEND, 0644);
        if (fd >= 0) {
            ssize_t w = write(fd, buf, (size_t)n);
            (void)w;
            close(fd);
        }
    }
}

__attribute__((constructor))
static void SBBoot(void) {
    // 1.8.90：注入探针。SiriBridge.plist 现在多了 assistantd 这条 filter，
    // 用来验证 RootHide 能不能把 dylib 注进 Siri 的 daemon。
    // 非 SpringBoard 进程只写一行证据、然后立刻返回 ——
    // 绝不能跑下面的 hook/AX/Touch，那套是 SpringBoard 专用的，在 daemon 里必崩。
    {
        const char *pn = getprogname();
        if (!pn || strcmp(pn, "SpringBoard") != 0) {
            // 1.8.174：设置进程自检。PreferenceBundle 是「设置」加载的，不是 SpringBoard，
            // 所以「点不进去」的真实原因只能在 Preferences 进程里问。这里只做一次只读的
            // dlopen + NSBundle load，把原始错误写进 sb.log，然后照旧立刻返回 ——
            // 不跑任何 hook、不起 serve/events，避免两个进程抢同一个 socket 与 agent.cmd。
            if (pn && !strcmp(pn, "Preferences")) {
                // 1.8.178：纯 C 同步探测。1.8.174 的延迟块能跑、1.8.177 的跑不到，
                // 说明这里的 dispatch 行为不可依赖；而 constructor 里同步写文件是稳的
                // （AD_INJECTED 每次都落盘）。所以这里只用 opendir/access，不碰 ObjC、不 dlopen。
                {
                    DIR *d = opendir("/Library/PreferenceBundles");
                    char lb[520];
                    int n = 0;
                    lb[0] = 0;
                    if (d) {
                        struct dirent *e = NULL;
                        while ((e = readdir(d)) != NULL) {
                            if (!strcmp(e->d_name, ".") || !strcmp(e->d_name, "..")) continue;
                            n += snprintf(lb + n, sizeof lb - (size_t)n, "%s,", e->d_name);
                            if (n > 430) break;
                        }
                        closedir(d);
                    } else {
                        snprintf(lb, sizeof lb, "OPENDIR_FAIL");
                    }
                    SBLogSync("PREFVIEW3 dir=<%s>", lb);
                    SBLogSync("PREFVIEW3 exe=%d plist=%d jb=%d loader=%d",
                              access("/Library/PreferenceBundles/SiriBridgePrefs.bundle/SiriBridgePrefs", R_OK),
                              access("/Library/PreferenceLoader/Preferences/SiriBridge.plist", R_OK),
                              access("/Library/PreferenceBundles/SiriBridgePrefs.bundle/.jbroot", F_OK),
                              access("/Library/PreferenceLoader/Preferences/CranePrefs.plist", R_OK));
                }
            }
            char b[192];
            struct timeval tv;
            gettimeofday(&tv, NULL);
            int n = snprintf(b, sizeof b, "%ld AD_INJECTED proc=%s pid=%d ver=191\n",
                             (long)tv.tv_sec, pn ? pn : "?", (int)getpid());
            const char *paths[] = {
                "/var/mobile/Library/Caches/sb_ad_probe.log",
                "/var/mobile/Library/SiriBridge/sb_ad_probe.log",
                "/tmp/sb_ad_probe.log",
                NULL
            };
            for (int i = 0; paths[i]; i++) {
                int fd = open(paths[i], O_WRONLY | O_CREAT | O_APPEND, 0644);
                if (fd >= 0) { ssize_t w = write(fd, b, (size_t)n); (void)w; close(fd); }
            }
            return;
        }
    }
    sbStageMarker(0x5B01);

    // 1.8.191：崩溃取证钩子。只装在这里（SpringBoard 分支），daemon 里不装。
    NSSetUncaughtExceptionHandler(sbUncaughtHandler);
    SBLogSync("CRASH hook installed");

    Class conn = objc_getClass("AFConnection");
    Class del = objc_getClass("AFConnectionClientServiceDelegate");
    sbStageMarker(0x5B11);

#if SB_STAGE >= 4
    BOOL subOk = SBSubmitInstall();
    sbStageMarker(subOk ? 0x5B21 : 0x5B22);
#endif
    BOOL recOk = SBInstallRecognitionHook(conn, del);
    sbStageMarker(recOk ? 0x5B31 : 0x5B32);
    SBSetTextFunc(SBOnText);
    sbStageMarker(0x5B41);
    SBRegBoot();                 // Phase 2：注册工具（目前只有 open_app）
    SBLogSync("AGENT tools=%d flag=%d", SBRegCount(), SBAgentEnabled());
    SBAgentCmdBoot();            // Phase 2：agent.cmd 自测通道
    {
        pthread_t eth;
        if (pthread_create(&eth, NULL, sbEntryScanThread, NULL) == 0) pthread_detach(eth);
    }

    // 1.8.184：默认不再接管 SIGBUS/SIGSEGV。原来这个处理器打完日志就 signal(SIG_DFL)
    // 然后 return，出错指令会原地重跑，一秒一次地崩，把 SpringBoard 主线程钉死 60 秒，
    // 最后被 watchdog 杀掉 —— 表现就是整机卡死。让它不装之后，真崩了就是系统直接重启
    // SpringBoard，几秒恢复。要现场取证时用 SB_SELFTEST 编译开关再打开。
#if SB_SELFTEST
    SBSignalGuard();
#endif
    SBObserveInstall();
    // 1.7.0：系统级触摸（默认开启；就绪前 SBTouchReady()=0，发包自动跳过，不影响原有链路）
#if SB_ENABLE_TOUCHCTL
    SBTouchBoot();
#endif
    // 1.7.3：观察层（截图）。同样只读式启动：不起服务、不碰 UIKit，等 screen.cmd 触发才抓图。
#if SB_ENABLE_SCREENCTL
    SBScreenBoot();
#endif
    // 1.7.5：AX 语义查询。只解析符号、不起服务；运行时激活与请求方伪装都在第一次查询时才做。
#if SB_ENABLE_AXIS
    SBAxisBoot();
#endif
    // 1.6.98：App 控制模块整体摘除（跨进程通道 / 调试通道 / 触摸探针都不再启动）
    // 1.8.134：通知类可用性探测。只调 objc_getClass 查类在不在，不调用任何方法、
    // 不遍历、不起线程 —— 跑在启动线程上，最坏也就是几次字符串查表，不会拖慢启动。
    {
        static const char *nk[] = {
            "NCNotificationDispatcher", "NCNotificationRequest", "NCNotificationStore",
            "NCNotificationSectionSettings", "SBNotificationCenterController",
            "NCBulletinDispatcher", "BulletinBoard", "BLTPBBulletin",
            "UNUserNotificationCenter", "NCNotificationAction", NULL
        };
        for (int i = 0; nk[i]; i++) {
            Class c = objc_getClass(nk[i]);
            SBLogSync("NP %s=%s", nk[i], c ? "yes" : "no");
        }
    }
    SBLog("BOOT done");
    // 1.8.162：去掉启动自播（原先 BOOT 后 6 秒会念一句测试音，注销/重启都会响一次）。
    // 1.8.165：daemon 由 launchd 托管（runs=1 / never exited），插件侧不再派生，只做握手。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(9 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        char rb[512];
        rb[0] = 0;
        // 1.8.166：Phase C —— 只握手不够了，改成常驻 executor：连上 sbd 注册 hello，
        // 之后 daemon 触发任务时反向下发 exec，由 SBUiExec 执行并回传结果。断线自愈。
        SBDServeStart();
        // 0.5.0：解锁 / 连 Wi-Fi 这类系统事件在 SpringBoard 里才看得见，
        // daemon 是独立进程，拿不到 Darwin 通知，所以由这边监听后转发。
        SBDEventsStart();
        if (SBDPing(rb, (int)sizeof rb)) SBLogSync("SBD ping ok %s", rb);
        else SBLogSync("SBD ping fail");
    });
    // 1.8.66：1.8.64/1.8.65 的"Siri 类枚举"实测会把 SpringBoard 打死（launchctl 显示 -9），
    // 全表扫类的路径整体移除。1.8.67 改成按名字精确探针，且只有 dumpcls 文件在时才跑。
    if (sbProbeRequested()) {
        pthread_t clth;
        if (pthread_create(&clth, NULL, sbProbeSiriClassesThread, NULL) == 0) pthread_detach(clth);
    }
    // 1.6.3：启动期的 204 条方法表 dump 是纯调试，每次 SpringBoard 启动要占 1~2 分钟
    // 日志锁与写盘（对耗电、启动速度都无意义）。改为编译期开关，默认关闭。
#if SB_SELFTEST
    SBSelfTestDump("boot");
#endif

    // 快捷指令名单预热：放到后台线程，启动期不阻塞（内部分失败会自己打日志）。
    pthread_t scth;
    if (pthread_create(&scth, NULL, SBShortcutLoadThreadMain, NULL) == 0) pthread_detach(scth);
    else SBLogSync("SC preload thread fail");
}

// ============ 1.8.196：Siri 自动唤醒 ============
// 背景：任务在后台跑的时候，Siri 已经被系统挂起（用户切走了应用，那一轮 Siri 会话就结束了）。
// AI 这时候要追问"买哪种剪刀"，人听不到、也点不到球，只能手动点两下把 Siri 叫回来。
//
// 这里走 SpringBoard 内的 SiriActivationService —— 它有 +service 单例，和一组 activationRequestFromXxx
// 入口（button / voiceTrigger / spotlight / continuity / breadcrumb / bluetoothKeyboard ...）。
// 真机实测：activationRequestFromVoiceTrigger 等于"嘿 Siri"被触发，Siri 起来并直接进入聆听，
// 用户开口就能答；调用耗时 6ms，SpringBoard 不崩。
//
// 只负责"发起激活"，不等 Siri 真的画出来——那是 UI 层的事。调用方若要确认，用 SBPageSig 比前后画面。
// 仍遵守铁律：只用 objc_getClass / sel_registerName，不出现任何编译期 ObjC 常量。
static char g_siriState[96] = "idle";

const char *SBSiriState(void) { return g_siriState; }

int SBSiriActivate(void) {
    Class c = objc_getClass("SiriActivationService");
    if (!c) {
        snprintf(g_siriState, sizeof g_siriState, "no SiriActivationService");
        SBLogSync("SIRI activate: class missing");
        return 0;
    }
    SEL sSvc = sel_registerName("service");
    id svc = ((id (*)(id, SEL))objc_msgSend)((id)c, sSvc);
    if (!svc) {
        snprintf(g_siriState, sizeof g_siriState, "service nil");
        SBLogSync("SIRI activate: service nil");
        return 0;
    }
    SEL sRsp = sel_registerName("respondsToSelector:");
    SEL sAct = sel_registerName("activationRequestFromVoiceTrigger");
    if (!((BOOL (*)(id, SEL, SEL))objc_msgSend)(svc, sRsp, sAct)) {
        snprintf(g_siriState, sizeof g_siriState, "no voiceTrigger selector");
        SBLogSync("SIRI activate: voiceTrigger selector missing");
        return 0;
    }
    ((id (*)(id, SEL))objc_msgSend)(svc, sAct);
    snprintf(g_siriState, sizeof g_siriState, "voiceTrigger sent");
    SBLogSync("SIRI activate voiceTrigger ok");
    return 1;
}
