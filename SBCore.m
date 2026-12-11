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
        // 原来这里是 usleep(250000)：一行 100 字 = 4 批 = 1 秒，而且全程占着 g_wmu 写锁，
        // 异步写线程一路排队，整机都被拖慢（这也是「日志越多越卡」的元凶之一）。
        // 同一台机器上的 local notify 5ms 足够投递，改成 5ms。
        usleep(5000);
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
    mkdir("/var/mobile/Documents", 0755);
    mkdir("/var/mobile/Documents/SiriBridge", 0755);
    mkdir("/var/mobile/Documents/SiriBridge/io", 0755);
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
    cand[nc++] = "/var/mobile/Documents/SiriBridge/io/sb_sb.log";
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

// 12-11：崩溃取证专用写 —— 只落文件，绝不走 notify。
// 教训：sbWriteText 里的 sbWriteTextUnlocked 是「每条 32 字符一批、每批 usleep 250ms」，
// 一行 70 字的日志就要睡 500ms+。之前把 70 行 raw 改成同步写，直接吃掉 48 秒，
// Siri 图标全程卡住。现在同步取证只做 fopen 追加 + fflush，微秒级。
static void sbCritWrite(const char *s) {
    if (!s) return;
    pthread_mutex_lock(&g_wmu);
    sbFileWrite(s);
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
    // 2026-12-11：直写调试通道。sb.log 的 5 个候选在 SpringBoard 里全部 fopen 失败，
    // /var/tmp 也被沙盒拒了。四个位置逐个试，谁能写就写谁。
    {
        static const char *kDbg[] = {
            "/var/mobile/Library/Caches/sb_dbg.log",
            "/var/mobile/Documents/sb_dbg.log",
            "/var/mobile/Library/SiriBridge/sb_dbg.log",
            "/var/tmp/sb_dbg.log",
            NULL
        };
        size_t n = strlen(s);
        for (int i = 0; kDbg[i]; i++) {
            int fd = open(kDbg[i], O_WRONLY | O_CREAT | O_APPEND, 0666);
            if (fd < 0) continue;
            ssize_t w1 = write(fd, s, n); (void)w1;
            ssize_t w2 = write(fd, "\n", 1); (void)w2;
            close(fd);
        }
    }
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

// 崩溃取证专用：真的写完才返回（只落文件，微秒级）。
// 铁律：主线程一律不许同步写 —— 命中就降级成入队，绝不占主线程。
static int g_critMainN = 0;
extern int pthread_main_np(void);   // iOS SDK 的 pthread.h 在 -std=c99 下不声明它，手动补

void SBLogCrit(const char *fmt, ...) {
    char body[512], buf[600], st[80];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(body, sizeof body, fmt, ap);
    va_end(ap);
    sbBootOnce();
    sbStamp(st, (int)sizeof st);
    snprintf(buf, sizeof buf, "%s %s", st, body);
    if (pthread_main_np()) {      // 主线程：禁止同步落盘
        if (g_critMainN < 3) { g_critMainN++; sbEnqueue("CRIT-MAIN blocked on main thread"); }
        sbEnqueue(buf);
        return;
    }
    sbCritWrite(buf);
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

// 1.8.207：聆听保活。voiceTrigger 激活后系统只给约 2.5 秒无语音窗口，超时就收面板，
// 用户话没说完就被切掉。做法：激活时开一个保活期，期间拦掉「请求超时 / 请求结束 /
// 面板退场」三道关门，让会话和 UI 一起停住；真收到一句话（SBAbandonTurn）或到期即解除。
// 只在"我们主动激活聆听"这一段生效，正常提问路径不受影响。
static volatile time_t g_listenKeepUntil = 0;
static volatile int g_fillerN = 0;      // 保活期内连丢语气词的次数，每次开保活清零
void SBListenKeepSet(int sec) {
    g_listenKeepUntil = time(NULL) + sec;
    g_fillerN = 0;
    SBLogSync("LISTEN keep on %ds", sec);
}
void SBListenKeepClear(void) {
    if (g_listenKeepUntil) { g_listenKeepUntil = 0; SBLogSync("LISTEN keep off"); }
}
int SBListenKeepActive(void) {
    if (!g_listenKeepUntil) return 0;
    if (time(NULL) >= g_listenKeepUntil) { SBListenKeepClear(); return 0; }
    return 1;
}

// 12-11 03:30 实测：点商品的同一瞬间，念完后的「自动回到聆听」把 Siri 面板又拉起来了，
// 面板盖在拼多多上面，点击等于没点，OCR 拍到的还是被盖住的页面 —— 而我还念了「点开了」。
// 需要连续做点击/翻页的本地动作，先把这几秒的自动唤醒关掉。
static volatile time_t g_noReviveUntil = 0;
void SBNReviveSet(int sec) { g_noReviveUntil = time(NULL) + sec; }
int SBNReviveBlocked(void) { return g_noReviveUntil && time(NULL) < g_noReviveUntil; }

// 12-11 04:3x：收尾口令 = 真的收工。
// 用户说「退下 / 停下 / 再见」之后，不许再自动把聆听拉起来，
// 否则刚说完退下，两秒后面板自己又亮了，看着像没听懂。
// 10 分钟内保持安静；只要用户重新喊一句（SBOnText 进来）就解除。
static volatile time_t g_quietUntil = 0;
static void SBQuietSet(int sec) { g_quietUntil = time(NULL) + sec; SBLogSync("QUIET on %ds", sec); }
void SBQuietClear(void) {
    if (!g_quietUntil) return;
    g_quietUntil = 0;
    SBLogSync("QUIET off (new text)");
}
int SBQuietActive(void) { return g_quietUntil && time(NULL) < g_quietUntil; }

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
    SBListenKeepClear();   // 1.8.207：这一句已经进来了，保活使命结束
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
// 1.8.205：AI 答完自动回到聆听，用户可以直接接下一句，不用再喊「嘿 Siri」。
// 必须先等本地播报真的念完，否则激活会把后半句掐掉。
// 激活用 voiceTrigger（SBSiriActivate，实测 ret=1、约 6ms）。
static void *sbListenAfterSay(void *p) {
    (void)p;
    static volatile int busy = 0;
    if (busy) { SBLogSync("LISTEN skip busy"); return NULL; }
    // 04:3x：说了退下/停下/再见之后不再自动唤醒，等用户自己再喊。
    if (SBQuietActive()) { SBLogSync("LISTEN skip: quiet"); return NULL; }
    busy = 1;
    usleep(400000);
    // 1.8.216：先等播报真的开始，再等它念完。
    // 以前直接 while(speaking)，TTS 还没起或中途误报 0 时就会立刻往下走，
    // 20:06:08 那次激活落在了 57 个字还在念的过程中。
    int w = 0;
    while (!SBTTSSpeaking() && w++ < 40) usleep(100000);
    int n = 0;
    while (SBTTSSpeaking() && n++ < 200) usleep(200000);   // 最长约 40 秒
    usleep(600000);

    // 1.8.217：判据从「保活开着」改成「面板真的还在屏幕上」。
    // 20:15:07 那次播报已经念完、面板也早被系统收掉了，却因为保活还在被跳过，
    // 结果谁都没去激活。只有面板可见时才跳过，否则照常唤醒。
    // 12-11：本地动作（点击商品等）进行中，别把 Siri 面板拉起来盖屏幕
    if (SBQuietActive()) {
        SBLogSync("LISTEN skip: quiet after say");
        busy = 0;
        return NULL;
    }
    if (SBNReviveBlocked()) {
        SBLogSync("LISTEN skip: action in progress");
        busy = 0;
        return NULL;
    }
    if (SBListenKeepActive() && SBSiriPresentVisibleState()) {
        SBLogSync("LISTEN skip: panel already visible");
        busy = 0;
        return NULL;
    }

    // 1.8.207：不再事后重拉。激活后直接开一个 25 秒保活期，
    // 由 SBObserve 拦掉 timeout / reqEnd / viewWillDisappear 三道关门 ——
    // 只要还没真收到一句话，面板和录音就一直留着，说多慢都不会被切。
    // 真收到一句（SBAbandonTurn → SBListenKeepClear）或 25 秒到，立刻回到正常逻辑。
    SBLogSync("LISTEN reactivate speaking=%d", SBTTSSpeaking());
    SBListenKeepSet(25);
    int ok = SBSiriActivate();
    SBLogSync("LISTEN activate ret=%d", ok);
    busy = 0;
    return NULL;
}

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
            // 1.8.203：这里必须不带 speakableText —— 上面 SBTTSSpeak 已经念过，
            // AddViews 再带文本会被系统念第二遍（SBAce.m 14 行注释：实测会念 speakableText）。
            // 这就是「两次内容一样」的真正来源，跟原生 Siri 无关。
            id cmd = SBAceAddViewsSplit(t, nil);
            if (cmd) SBSubmitAce(cmd, j->conn);
        } else if (sbResGate(g_taskId, j->text, "say")) {
            sbResReplayPending(j->conn);   // 1.8.80：先把欠着的那条补显
            // 1.8.199：原生那条 SAUIAddViews 实测 20~90ms 后才到，本地直答更快。
            // 不等一下就会走「直接上屏」分支，原生那条随后另起一声 —— 又成双声。
            if (!SBObsHeldAlive()) usleep(250000);
            // 面板还在：能直接改写原生那条就改写，屏幕上更自然
            if (SBObsHeldAlive()) {
                id t2 = SBStr(j->text);
                if (t2 && SBObsRewriteHeld(t2, t2)) {
                    SBLogSync("SAY rewrite ok gen=%d", j->gen);
                    pthread_t thl;
                    if (pthread_create(&thl, NULL, sbListenAfterSay, NULL) == 0) pthread_detach(thl);
                    SBAISetPending(NO);   // 1.8.158：这一轮答完了，放开闸门
                    SBMsgC(j->conn, "release");
                    free(j->text);
                    free(j);
                    return;
                }
                SBLogSync("SAY rewrite miss");
            }
            SBLogSync("SAY screen panel len=%lu", (unsigned long)strlen(j->text));
            // 1.8.203：同 nopanel 分支 —— 只上屏，不带 speakableText，避免第二声
            id cmd = SBAceAddViewsSplit(t, nil);
            if (cmd) SBSubmitAce(cmd, j->conn);
        } else {
            SBFlushHeldReply();
        }
    } else {
        // 1.8.76：面板不在或重复 => 不提交到已结束的请求，结果已在仓里
        SBFlushHeldReply();
    }
    SBAISetPending(NO);   // 1.8.158：收尾即放开闸门，别让下一轮被判 busy drop
    pthread_t thl3;
    if (pthread_create(&thl3, NULL, sbListenAfterSay, NULL) == 0) pthread_detach(thl3);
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
            // 04:3x：说「停/停下/别说了」的人不想马上再说话，别两秒后自己把面板拉起来。
            SBListenKeepClear();
            SBQuietSet(600);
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
            (void)speak; (void)rest;   // 2026-12-11：上屏不再带 speakableText，这两个值只保留原计算逻辑
            if (a && sbResGate(g_taskId, a, "final")) {
                sbResReplayPending(job->conn);   // 1.8.80：先把欠着的那条补显
                // 2026-12-11：上屏这条不再带 speakableText。原生 TTS 在这台机器上
                // 音色不受控（而且历史上多次出现两条抢音），声音统一交给本地黎潋念。
                id cmd = SBAceAddViewsSplitRef(job->answer, nil, g_partRef);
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
            // 2026-12-11：统一由本地「黎潋」出声。上屏那条已经不带 speakableText，
            // 这里不念的话整轮就哑；流式已念过的前缀不重念。
            if (spoke > 0 && !rest) {
                SBLogSync("TTS skip already spoken");
            } else {
                SBTTSSpeak(rest ? rest : a);
                SBLogSync("TTS local speak len=%lu spoke=%lu",
                          (unsigned long)strlen(rest ? rest : a), (unsigned long)spoke);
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
        "没别的事", "没事了", "拜拜", "结束", "不用", "好退下",
        "再见", "拜拜了", "停下", "停", "停止", "先这样", "就这样",
        "结束吧", "退下吧", "不用了谢谢", NULL
    };
    for (int i = 0; kQuit[i]; i++) {
        if (!strcmp(buf, kQuit[i])) {
            SBLogSync("RT quit <%s>", buf);
            g_gen++;
            g_reqBusy = NO;
            SBAISetPending(NO);
            SBCoolClear();
            // 04:3x：收尾话=收工。关掉保活、进入安静期，让面板自然收掉，
            // 十秒后不再有人把聆听拉起来；拼多多的候选/阶段也一并作废。
            SBListenKeepClear();
            SBQuietSet(600);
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

// 1.8.199：日期 / 星期 / 时间 —— 本地算、本地念、不外发，零额度。
// 为什么不能纯放行（1.8.198 的教训）：实测放行后 pend=0、AddViews 全过，
// 但用户完全听不到声音 —— 该机原生这条路只上屏不播音频。
// 出声只能靠 SBTTSSpeak（AVSpeech，1.8.155 已验证稳定）；原生那条现在 shouldSpeak=NO 只上屏，
// 所以整轮只有一声，内容就是我们这里算出来的。
// 天气 / 新闻这类需要外部数据的仍放行给原生（见 sbWeatherPass）。
static int sbClockTry(const char *s, id conn) {
    if (!s || !*s || !conn) return 0;
    const char *t = SBStripWake(s);
    if (!t || !*t) t = s;
    if (strlen(t) > 40) return 0;

    int wantDate = 0, wantWeek = 0, wantTime = 0;
    if (strstr(t, "几号") || strstr(t, "多少号") || strstr(t, "日期") || strstr(t, "几月几")) wantDate = 1;
    if (strstr(t, "星期几") || strstr(t, "周几") || strstr(t, "礼拜几") ||
        strstr(t, "今天星期") || strstr(t, "今天周")) { wantDate = 1; wantWeek = 1; }
    if (strstr(t, "几点") || strstr(t, "什么时间") || strstr(t, "现在时间") || strstr(t, "报时")) wantTime = 1;
    if (!wantDate && !wantWeek && !wantTime) return 0;

    time_t tt = time(NULL);
    struct tm tmv;
    localtime_r(&tt, &tmv);
    static const char *wd[] = { "日", "一", "二", "三", "四", "五", "六" };
    const char *wk = wd[tmv.tm_wday % 7];
    char ans[192];
    if (wantTime && !wantDate && !wantWeek)
        snprintf(ans, sizeof ans, "现在是%d点%d分。", tmv.tm_hour, tmv.tm_min);
    else if (wantWeek)
        snprintf(ans, sizeof ans, "今天是星期%s，%d月%d日。", wk, tmv.tm_mon + 1, tmv.tm_mday);
    else
        snprintf(ans, sizeof ans, "今天是%d年%d月%d日，星期%s。",
                 tmv.tm_year + 1900, tmv.tm_mon + 1, tmv.tm_mday, wk);

    SBAISetPending(YES);   // 按住原生那条，避免它另起一声
    // 1.8.200：朗读开关必须在这里就关掉。
    // 实测 18:54:50 那轮：AVSpeech 在 .508 念，原生音频在 .523 前后已经起播，
    // 到 .764 放行时才设 shouldSpeak=NO 已经晚了 —— 用户照样听到两遍。
    if (SBHasSelC(conn, "_setShouldSpeak:")) {
        void *ps = dlsym(RTLD_DEFAULT, "objc_msgSend");
        if (ps) {
            ((void (*)(id, SEL, BOOL))ps)(conn, sel_registerName("_setShouldSpeak:"), NO);
            SBLogSync("CLOCK mute native speak");
        }
    }
    // 1.8.204：cancelRequest 已撤。它的副作用是取消后系统会自动把会话重新拉起
    // （19:02:58 pvc state=1 → viewWillAppear → viewDidAppear，用户看到的就是「自动激活」）。
    // 双声的真因是提交上屏时带了 speakableText（1.8.203 已修），这里只需要保持不朗读。
    SBLogSync("CLOCK <%s> => <%s>", t, ans);
    SBSayAsyncGen(ans, conn, SBGenNow());
    return 1;
}

// ============ 2026-12-11：拼多多购物 · 第一段（本地搜索 + 报候选，零 AI）============
// 只做「搜出来给你念三个」，不点、不下单。选中由下一句「第一个」触发（同样本地）。
// 先只做这一段的原因：结果页 OCR 的「标题 + 价格」配对是整条链唯一真正不确定的地方，
// 拿真实数据验证稳不稳，再往下做详情页和结算页。
static char g_pddTitle[3][160];
static int g_pddStage = 0;       // 0=列表候选 1=已进详情页 2=规格面板
static double g_pddX[3], g_pddY[3];
static int g_pddN = 0;

static double sbPddNum(const char *js, const char *key, double dflt) {
    if (!js || !key) return dflt;
    char pat[32];
    snprintf(pat, sizeof pat, "\"%s\":", key);
    const char *p = strstr(js, pat);
    if (!p) return dflt;
    p += strlen(pat);
    while (*p == ' ') p++;
    char *end = NULL;
    double v = strtod(p, &end);
    if (end == p) return dflt;
    return v;
}

static int sbPddKeyword(const char *t, char *out, int sz) {
    if (!t || !*t) return 0;
    const char *p = NULL;
    static const char *kAct[] = { "搜索", "搜一下", "搜", "购买", "买", "要", NULL };
    for (int i = 0; kAct[i]; i++) {
        const char *c = strstr(t, kAct[i]);
        if (c) { p = c + strlen(kAct[i]); break; }
    }
    if (!p) return 0;
    for (;;) {
        if (strncmp(p, "个", 3) == 0 || strncmp(p, "点", 3) == 0) { p += 3; continue; }
        if (*p == ' ') { p++; continue; }
        break;
    }
    if (!*p) return 0;
    snprintf(out, (size_t)sz, "%s", p);
    for (;;) {
        size_t L = strlen(out);
        if (L == 0) break;
        if (L >= 3 && (strcmp(out + L - 3, "吧") == 0 || strcmp(out + L - 3, "呢") == 0 ||
                       strcmp(out + L - 3, "啊") == 0 || strcmp(out + L - 3, "。") == 0 ||
                       strcmp(out + L - 3, "，") == 0)) { out[L - 3] = 0; continue; }
        if (out[L - 1] == ' ' || out[L - 1] == '.' || out[L - 1] == '!') { out[L - 1] = 0; continue; }
        break;
    }
    return *out ? 1 : 0;
}

// 拼多多候选解析 v3（12-11 03:1x）。
// 02:56 那轮实测否掉了 v2 的两个前提：
//   ①OCR 输出顺序不是阅读顺序（左列 0~3、状态栏 4~5、右列 14~18 混在一起），必须自己按 y 排；
//   ②文字宽度不可靠（真实 w 多在 30~70，全屏只有一条 212），v2 的 w>=150 把整屏筛空 → n=0。
// 新版：先按「列 + 行」把屏幕聚成卡片，每张卡取卡内最长的一条非价签文本当标题；
// 价格认不出也照样给候选（价格只是让用户判断，点选靠的是标题坐标）。
// 顶部的搜索框/筛选栏不再按 y 硬切掉：它们被关键词（综合/销量/价格/大促…）挡在候选之外，
// 但条目仍然保留，后面要「按销量排序」时还认得出来。
static char g_pddTxt[80][168];
static double g_pddIx[80], g_pddIy[80], g_pddIw[80];
static int g_pddCnt = 0;
static char g_scLastSay[400];   // 自己最后念出去的那句（Siri 气泡会把它显示在屏幕上）
// 12-11 14:0x：跟文字一起回来的颜色信息。只靠文字分不出「正文」和「按钮」，
// 底色均匀 + 有饱和度 + 偏红，这三条才是按钮的视觉特征。
static unsigned int g_pddBg[80];        // 0xRRGGBB
static int g_pddSat[80], g_pddUni[80], g_pddRed[80];
static unsigned int g_pddPageBg = 0xFFFFFF;   // 整屏主底色，用来判"这条有自己的色块"
// 红块（主按钮候选）：OCR 侧扫出来的连通块
static int g_scBtnN = 0;
static double g_scBtnX[8], g_scBtnY[8], g_scBtnW[8], g_scBtnH[8];
// 图片块（照片/贴图区域）：卡片骨架
static int g_scPicN = 0;
static double g_scPicX[10], g_scPicY[10], g_scPicW[10], g_scPicH[10];
static char g_pddPrice[3][24];

// 从 OCR 条目里取 bg 的 "#RRGGBB"
static unsigned int sbPddHex(const char *js, const char *key, unsigned int dflt) {
    if (!js || !key) return dflt;
    char pat[24];
    snprintf(pat, sizeof pat, "\"%s\":\"#", key);
    const char *p = strstr(js, pat);
    if (!p) return dflt;
    p += strlen(pat);
    unsigned int v = 0;
    for (int i = 0; i < 6; i++) {
        char c = p[i];
        int d;
        if (c >= '0' && c <= '9') d = c - '0';
        else if (c >= 'A' && c <= 'F') d = c - 'A' + 10;
        else if (c >= 'a' && c <= 'f') d = c - 'a' + 10;
        else return dflt;
        v = (v << 4) | (unsigned int)d;
    }
    return v;
}

static int sbPddSplit(const char *js) {
    g_pddCnt = 0;
    if (!js) return 0;
    const char *p = js;
    while (g_pddCnt < 80 && (p = strstr(p, "{\"text\":\"")) != NULL) {
        p += 9;
        char *d = g_pddTxt[g_pddCnt];
        int i = 0;
        while (*p && *p != '"' && i < 167) d[i++] = *p++;
        d[i] = 0;
        g_pddIx[g_pddCnt] = sbPddNum(p, "x", 0);
        g_pddIy[g_pddCnt] = sbPddNum(p, "y", 0);
        g_pddIw[g_pddCnt] = sbPddNum(p, "w", 0);
        g_pddBg[g_pddCnt] = sbPddHex(p, "bg", 0xFFFFFF);
        g_pddSat[g_pddCnt] = (int)sbPddNum(p, "sat", 0);
        g_pddUni[g_pddCnt] = (int)sbPddNum(p, "uni", 100);
        g_pddRed[g_pddCnt] = (int)sbPddNum(p, "red", 0);
        g_pddCnt++;
    }
    // 主底色：出现次数最多的那种底色（一般就是白）。用来判断某条文字是否"自带色块"
    {
        unsigned int best = 0xFFFFFF; int bestN = 0;
        for (int a = 0; a < g_pddCnt; a++) {
            int n = 0;
            for (int b = 0; b < g_pddCnt; b++) if (g_pddBg[b] == g_pddBg[a]) n++;
            if (n > bestN) { bestN = n; best = g_pddBg[a]; }
        }
        g_pddPageBg = best;
    }
    // 红块
    g_scBtnN = 0;
    const char *bp = strstr(js, "\"blocks\":[");
    if (bp) {
        bp += 10;
        while (g_scBtnN < 8 && (bp = strstr(bp, "{\"x\":")) != NULL) {
            g_scBtnX[g_scBtnN] = sbPddNum(bp, "x", 0);
            g_scBtnY[g_scBtnN] = sbPddNum(bp, "y", 0);
            g_scBtnW[g_scBtnN] = sbPddNum(bp, "w", 0);
            g_scBtnH[g_scBtnN] = sbPddNum(bp, "h", 0);
            g_scBtnN++;
            bp += 5;
        }
    }
    g_scPicN = 0;
    const char *pp = strstr(js, "\"pics\":[");
    if (pp) {
        pp += 8;
        while (g_scPicN < 10 && (pp = strstr(pp, "{\"x\":")) != NULL) {
            g_scPicX[g_scPicN] = sbPddNum(pp, "x", 0);
            g_scPicY[g_scPicN] = sbPddNum(pp, "y", 0);
            g_scPicW[g_scPicN] = sbPddNum(pp, "w", 0);
            g_scPicH[g_scPicN] = sbPddNum(pp, "h", 0);
            g_scPicN++;
            pp += 5;
        }
    }
    return g_pddCnt;
}

// 两条颜色差多远（0~441）
static int sbPddColorDist(unsigned int a, unsigned int b) {
    int ar = (a >> 16) & 255, ag = (a >> 8) & 255, ab = a & 255;
    int br = (b >> 16) & 255, bg = (b >> 8) & 255, bb = b & 255;
    int dr = ar - br, dg = ag - bg, db = ab - bb;
    if (dr < 0) dr = -dr;
    if (dg < 0) dg = -dg;
    if (db < 0) db = -db;
    return dr + dg + db;
}

// 价签：带 ¥/￥，或者整条只有数字和一个小数点
static int sbPddPriceLike(const char *t) {
    if (!t || !*t) return 0;
    if (strstr(t, "¥") || strstr(t, "￥")) return 1;
    int d = 0, dot = 0;
    for (const char *p = t; *p; p++) {
        if (*p >= '0' && *p <= '9') d++;
        else if (*p == '.' && !dot) dot = 1;
        else return 0;
    }
    return d > 0 && d <= 6;
}

// 角标、营销词、筛选栏标签、店铺行：不能当商品名
static int sbPddBadge(const char *t) {
    static const char *bad[] = { "人拼单", "正品险", "退货", "包邮", "已拼", "秒杀", "券后",
                                 "补贴", "百亿", "广告", "回头客", "好评", "销量", "关注",
                                 "运费", "包退", "同款", "排行", "搜索", "取消", "综合",
                                 "价格", "筛选", "大促", "品牌", "配送", "次日", "保障",
                                 "店铺", "进店", "客服", "×",
                                 // 12-11 04:0x v4：实测 03:24 那轮把这三类当成了商品名
                                 "种草", "该店", "原价", "规格", "起批", "优惠",
                                 // 12-11 03:29 那轮漏掉的：「已抢11.2万+斤」被当成商品名
                                 "已抢", "万+", "人付款", "月销", "•", "）", "（",
                                 // 12-11 03:40 那轮：#3「预计后天送达」被当成商品名（价格还是 1）
                                 "送达", "发货", "预计", "预售", "到手", "限时", "即将",
                                 "恢复", "直降", "免邮", "包邮", "退换", "服务", "承诺",
                                 // 12-11 03:43 苹果那轮：#2「商超甄选彩箱礼盒」「彩箱9枚装*」= 包装/规格行；
                                 // 详情页还把「95483人说“好吃，苹果很好”」当成了商品名。
                                 "彩箱", "枚装", "单果", "果径", "净重", "毛重", "装箱", "*",
                                 "人说", "好吃", "评价", "口碑", "回购", "收藏", "追评",
                                 NULL };
    for (int i = 0; bad[i]; i++) if (strstr(t, bad[i])) return 1;
    return 0;
}

// 中文汉字计数（UTF-8 三字节、落在常用区）
static int sbPddHan(const char *t) {
    int n = 0;
    if (!t) return 0;
    for (const unsigned char *p = (const unsigned char *)t; *p;) {
        if (*p < 0x80) { p++; continue; }
        if ((*p & 0xF0) == 0xE0 &&
            p[1] >= 0x80 && p[1] <= 0xBF && p[2] >= 0x80 && p[2] <= 0xBF) {
            unsigned cp = ((unsigned)(p[0] & 0x0F) << 12) | ((unsigned)(p[1] & 0x3F) << 6) |
                          (unsigned)(p[2] & 0x3F);
            if (cp >= 0x4E00 && cp <= 0x9FFF) n++;
            p += 3;
            continue;
        }
        p++;
    }
    return n;
}

// v4 标题判定：中文够多、不像角标、不像价签
static int sbPddTitleOk(const char *t) {
    if (!t || !*t) return 0;
    int bytes = (int)strlen(t);
    if (bytes < 12 || bytes > 158) return 0;          // 太短是碎片，太长是活动文案
    if (sbPddPriceLike(t)) return 0;
    if (sbPddBadge(t)) return 0;
    if (strstr(t, "【") || strstr(t, "】") || strstr(t, "|")) return 0;
    int han = sbPddHan(t);
    if (han < 4) return 0;
    // 图片花字、emoji 会把中文占比拉低；低于 40% 一律不当标题
    if (han * 3 * 100 < bytes * 40) return 0;
    return 1;
}

// v4 价签取值：只取第一段「数字.数字」，不再把两个价签拼成 7.927.9
static void sbPddPriceNum(const char *t, char *out, int sz) {
    if (!out || sz <= 0) return;
    out[0] = 0;
    if (!t) return;
    const char *p = t;
    while (*p && !(*p >= '0' && *p <= '9')) p++;
    int o = 0, dot = 0;
    for (; *p && o < sz - 1; p++) {
        if (*p >= '0' && *p <= '9') out[o++] = *p;
        else if (*p == '.' && !dot && o > 0) { out[o++] = '.'; dot = 1; }
        else break;
    }
    out[o] = 0;
}

static int sbPddCandT[12], sbPddCandCn = 0;
static char sbPddCT[12][168];
static double sbPddCY[12], sbPddCX[12];
static char sbPddCP[12][24];

// v4（12-11 04:0x）：03:24 那轮三个候选全错，暴露的是策略问题不是 OCR 问题：
//   #1「（無菜熱菜吃】」= 图片花字，且这张卡根本没有价签；
//   #2「超3160人种草该店 即将恢复原价」= 角标，价格还被拼成 7.927.9；
//   #3「规格：爆辣霸王丝大礼包825g」= 规格行。
// 新规：①卡内没有价签 → 整张卡不成立（商品卡一定有价）；
//       ②标题必须过 sbPddTitleOk（中文够多、不是角标/花字）；
//       ③标题优先取与价签同一水平线的（±40pt），没有再退到卡内最长；
//       ④价格只取卡内第一个价签的第一段数字。
// 12-11 03:52（用户截图核对）：真实标题是紧贴价格上方那行黑字，比如
// 「旗舰店【优乐美】奶茶6/30杯装椰…」「12.12 三十杯装鹿角巷奶茶整」。
// 之前念出来的「经典椰果奶茶 多味可选」「0反式脂肪酸 放心喝」全是商品图里的花字，
// 它们距价格 150pt 以上，却因为「取最长」而赢过真标题。这里只做两件事：
// 去掉「12.12 」「旗舰店」「【…】」这类前缀，让念出来的更像商品名。
static void sbPddNice(const char *t, char *out, int osz) {
    if (!out || osz <= 0) return;
    out[0] = 0;
    if (!t) return;
    const char *p = t;
    for (int guard = 0; guard < 8; guard++) {
        const char *q = p;
        while (*q == ' ' || (*q >= '0' && *q <= '9') || *q == '.' || !strncmp(q, "·", 2)) q += (*q == ' ' || *q == '.' || (*q >= '0' && *q <= '9')) ? 1 : 2;
        if (q != p) { p = q; continue; }
        if (!strncmp(p, "旗舰店", 9)) { p += 9; continue; }
        if (!strncmp(p, "官方直营", 12)) { p += 12; continue; }
        if (!strncmp(p, "【", 3)) {
            const char *r = strstr(p, "】");
            if (r && r - p < 60) { p = r + 3; continue; }
        }
        break;
    }
    for (;;) {
        if (*p == ' ' || *p == ',') { p++; continue; }
        if (!strncmp(p, "，", 3)) { p += 3; continue; }
        break;
    }
    snprintf(out, (size_t)osz, "%s", p);
}

static void sbPddBand(const int *band, int bn) {
    if (sbPddCandCn >= 12) return;
    int priceI = -1;
    for (int k = 0; k < bn; k++) {
        int bi = band[k];
        if (bi < 0 || bi >= g_pddCnt) continue;
        if (sbPddPriceLike(g_pddTxt[bi])) { priceI = bi; break; }
    }
    if (priceI < 0) return;                     // 没价签：不是商品卡
    // 12-11 03:43：卡里常有个孤零零的「1」（件数/角标），被当成价签就念出「1元」。
    // 优先挑带小数点或带货币符号的那条；都没有才退回第一条。
    for (int k = 0; k < bn; k++) {
        int bi = band[k];
        if (bi < 0 || bi >= g_pddCnt) continue;
        const char *p = g_pddTxt[bi];
        if (!sbPddPriceLike(p)) continue;
        if (strchr(p, '.') || strstr(p, "¥") || strstr(p, "￥")) { priceI = bi; break; }
    }
    int bestAbove = -1, bestNear = -1, bestFar = -1;
    for (int k = 0; k < bn; k++) {
        int bi = band[k];
        if (bi < 0 || bi >= g_pddCnt) continue;
        const char *t = g_pddTxt[bi];
        if (!sbPddTitleOk(t)) continue;
        // 商品卡版式：标题在价签上方（同一行也算）。子标题/卖点通常在价签下面，
        // 「香辣劲道丝丝入味」那种就是被这条规则挡掉的。
        double dy = g_pddIy[bi] - g_pddIy[priceI];
        // 12-11 03:52：窗口从 95pt 收到 62pt，并且同一窗口里取"最靠近价格"的那行
        // （标题就在价格上方一行，促销行「24小时内900+人拼单」被黑名单挡掉）。
        // 更上方的花字落在窗口外，不再参与竞争。
        if (dy <= 6.0 && dy >= -62.0) {
            if (bestAbove < 0 || g_pddIy[bi] > g_pddIy[bestAbove]) bestAbove = bi;
        } else if (dy > -40.0 && dy < 40.0) {
            if (bestNear < 0 || strlen(t) > strlen(g_pddTxt[bestNear])) bestNear = bi;
        } else {
            if (bestFar < 0 || strlen(t) > strlen(g_pddTxt[bestFar])) bestFar = bi;
        }
    }
    int best = (bestAbove >= 0) ? bestAbove : ((bestNear >= 0) ? bestNear : bestFar);
    if (best < 0) return;
    for (int k = 0; k < sbPddCandCn; k++) if (!strcmp(sbPddCT[k], g_pddTxt[best])) return;
    int ci = sbPddCandCn++;
    sbPddNice(g_pddTxt[best], sbPddCT[ci], (int)sizeof sbPddCT[0]);
    // 04:1x：点击坐标改用「价格行」，不用标题行。标题常来自图片上的花字，
    // 落在图片区，点下去 PDD 不跳转（04:06、04:11 两轮的 tap 都投递成功但页面没动）。
    // 价格行永远在文字区，属于卡片可点范围。
    sbPddCX[ci] = g_pddIx[priceI];
    sbPddCY[ci] = g_pddIy[priceI];
    sbPddCP[ci][0] = 0;
    sbPddPriceNum(g_pddTxt[priceI], sbPddCP[ci], (int)sizeof sbPddCP[0]);
}

static int sbPddParse(const char *js) {
    g_pddN = 0;
    sbPddCandCn = 0;
    if (!sbPddSplit(js)) return 0;
    SBLogCrit("PDD p1 split cnt=%d", g_pddCnt);
    int idx[80];
    for (int i = 0; i < g_pddCnt; i++) idx[i] = i;
    for (int i = 1; i < g_pddCnt; i++) {              // 按 y 升序插入排序
        int v = idx[i], j = i - 1;
        while (j >= 0 && g_pddIy[idx[j]] > g_pddIy[v]) { idx[j + 1] = idx[j]; j--; }
        idx[j + 1] = v;
    }
    for (int col = 0; col < 2; col++) {               // 左右两列分别聚卡
        // 12-11 03:02 崩过一次：max 从 30 提到 70 后单列条目可能超过 40，
        // band[40] 越界写栈 → SpringBoard 直接挂，系统进安全模式。
        // 这里开到 80（等于条目上限）并加显式刹车。
        int band[80], bn = 0;
        double prevY = -999, prevX = 0;
        for (int k = 0; k < g_pddCnt; k++) {
            int i = idx[k];
            if (((g_pddIx[i] < 200) ? 0 : 1) != col) continue;
            (void)prevX;
            if (bn > 0 && g_pddIy[i] - prevY > 50) { sbPddBand(band, bn); bn = 0; }
            if (bn >= (int)(sizeof band / sizeof band[0])) { sbPddBand(band, bn); bn = 0; }
            band[bn++] = i;
            prevY = g_pddIy[i];
        }
        if (bn > 0) sbPddBand(band, bn);
    }
    // 候选按 y 从上到下排序，取前三个
    SBLogCrit("PDD p2 bands cand=%d", sbPddCandCn);
    for (int i = 1; i < sbPddCandCn; i++) {
        char tv[168], pv[24];
        double xv = sbPddCX[i], yv = sbPddCY[i];
        snprintf(tv, sizeof tv, "%s", sbPddCT[i]);
        snprintf(pv, sizeof pv, "%s", sbPddCP[i]);
        int j = i - 1;
        while (j >= 0 && sbPddCY[j] > yv) {
            snprintf(sbPddCT[j + 1], sizeof sbPddCT[0], "%s", sbPddCT[j]);
            snprintf(sbPddCP[j + 1], sizeof sbPddCP[0], "%s", sbPddCP[j]);
            sbPddCX[j + 1] = sbPddCX[j]; sbPddCY[j + 1] = sbPddCY[j];
            j--;
        }
        snprintf(sbPddCT[j + 1], sizeof sbPddCT[0], "%s", tv);
        snprintf(sbPddCP[j + 1], sizeof sbPddCP[0], "%s", pv);
        sbPddCX[j + 1] = xv; sbPddCY[j + 1] = yv;
    }
    for (int i = 0; i < sbPddCandCn && g_pddN < 3; i++) {
        snprintf(g_pddTitle[g_pddN], sizeof g_pddTitle[0], "%s", sbPddCT[i]);
        snprintf(g_pddPrice[g_pddN], sizeof g_pddPrice[0], "%s", sbPddCP[i]);
        g_pddX[g_pddN] = sbPddCX[i];
        g_pddY[g_pddN] = sbPddCY[i];
        g_pddN++;
    }
    SBLogCrit("PDD p3 done n=%d", g_pddN);
    return g_pddN;
}

// 12-11 03:2x：崩溃取证改造。两次安全模式前的日志一条没留下，因为 SBLogSync 是入队、
// 由写线程异步落盘，进程一挂队列里的全丢。这里全程改用 SBLogCrit（写完才返回），
// 并给每一步编上 PDD step=N，崩溃时最后一条就是它死的地方。功能逻辑一行没动。
// 12-11 03:4x：两条纪律写死在这里。
// 1) 日志：只保留 step 级同步（每轮 8 条，走 sbCritWrite 只落文件，微秒级）。
//    OCR 原文最多 6 条、异步 —— 之前 70 条同步写吃掉 48 秒，Siri 图标全程卡死。
// 2) 出声：和时钟走同一条 SBSayAsyncGen（独立串行队列 + 末尾清 pending + release conn）。
//    原来用裸 SBTTSSpeak，这一轮 Siri 请求永远不提交、SBAISetPending 只置不清，
//    被晾着的会话正是崩溃/safe mode 的怀疑对象。
static void sbPddSay(id conn, const char *text, int gen) {
    // 14:1x：把自己刚念的那句留下来。Siri 气泡就浮在屏幕上，
    // 下一次读屏会把我们自己的回复当成正文读回来（14:07 的 blk7/blk8 就是这样）。
    // 同时落一份盘：SpringBoard 一重启内存就空了，但屏幕上的气泡还在（14:12 的 blk5 就是这么回来的）。
    if (text) {
        snprintf(g_scLastSay, sizeof g_scLastSay, "%s", text);
        FILE *f = fopen(SB_HOME_DIR "/last_say.txt", "w");
        if (f) { fwrite(text, 1, strlen(text), f); fclose(f); }
    }
    if (conn) {
        SBSayAsyncGen(text, conn, gen);
    } else {
        SBTTSSpeak(text);
        SBAISetPending(NO);
    }
    // 12-11 04:2x：每句问完都必须回到聆听。
    // 原来这里只出声、不唤醒，于是说完「要买就说购买」用户还得再喊一次嘿 Siri；
    // 同时 sbPddPickRun / sbPddActRun 开头设的 SBNReviveSet(25) 没人撤销，
    // sbListenAfterSay 一进来就被判成「action in progress」直接跳过。
    // 这里动手收尾：撤销禁唤醒，再按正常路径起一个聆听线程（它会自己等播报念完）。
    if (gen == SBGenNow()) {
        SBNReviveSet(0);
        pthread_t th;
        if (pthread_create(&th, NULL, sbListenAfterSay, NULL) == 0) pthread_detach(th);
    }
}

static void sbPddRun(const char *kw, id conn, int gen) {
    char res[1024];
    SBLogCrit("PDD step=1 begin kw=<%s>", kw);
    if (!SBExecDeepLinkSearch("拼多多", kw, res, (int)sizeof res)) {
        SBLogCrit("PDD step=1 deeplink fail %.120s", res);
        sbPddSay(conn, "拼多多没打开。", gen);
        return;
    }
    SBLogCrit("PDD step=2 deeplink ok %.120s", res);
    usleep(2200000);
    SBLogCrit("PDD step=3 sleep done, call ocr");
    static char ocr[16384];
    // max=30 会把整屏 64 条砍掉一半，价格基本都在被砍的后半屏，这里放到 70
    int ok = SBRunTool("ocr_screen", "{\"max\":70}", 0, ocr, (int)sizeof ocr);
    SBLogCrit("PDD step=4 ocr ret=%d len=%d", ok, (int)strlen(ocr));
    if (!ok) {
        SBLogCrit("PDD step=4 ocr fail %.200s", ocr);
        sbPddSay(conn, "没看清搜索结果。", gen);
        return;
    }
    SBLogCrit("PDD step=5 parse enter");
    int n = sbPddParse(ocr);
    SBLogCrit("PDD step=6 parse done n=%d cnt=%d", n, g_pddCnt);
    // SpringBoard 沙箱写不了 SB_HOME_DIR，pdd.json 从来没落盘成功过；OCR 原文只抽查前 6 条
    for (int i = 0; i < g_pddCnt && i < 6; i++)
        SBLogSync("PDD raw %d y=%.0f x=%.0f w=%.0f t=<%.50s>",
                  i, g_pddIy[i], g_pddIx[i], g_pddIw[i], g_pddTxt[i]);
    SBLogCrit("PDD step=7 candidates n=%d", n);
    if (n <= 0) { sbPddSay(conn, "没认出商品，你再说一次要买什么。", gen); return; }
    char say[700];
    int used = 0;
    static const char *ord[] = { "第一个", "第二个", "第三个" };
    for (int i = 0; i < n; i++) {
        if (g_pddPrice[i][0])
            used += snprintf(say + used, sizeof say - used, "%s，%.56s，%s元。", ord[i], g_pddTitle[i], g_pddPrice[i]);
        else
            used += snprintf(say + used, sizeof say - used, "%s，%.60s。", ord[i], g_pddTitle[i]);
        SBLogSync("PDD #%d %.100s p=<%s> at=%.0f,%.0f", i + 1, g_pddTitle[i], g_pddPrice[i], g_pddX[i], g_pddY[i]);
    }
    snprintf(say + used, sizeof say - used, "要哪个？");
    SBLogCrit("PDD step=8 speak");
    sbPddSay(conn, say, gen);
}

static int sbPddTry(const char *s, id conn) {
    if (!s || !*s || !conn) return 0;
    const char *t = SBStripWake(s);
    if (!t || !*t) t = s;
    if (strlen(t) > 60) return 0;
    if (g_pddN > 0) return 0;   // 正在等选择，别覆盖候选
    int hit = 0;
    if (strstr(t, "拼多多") || strstr(t, "拼夕夕")) hit = 1;
    if (!hit && (strstr(t, "买个") || strstr(t, "买一") || strstr(t, "买点") ||
                 strstr(t, "帮我买") || strstr(t, "要买"))) hit = 1;
    if (!hit) return 0;
    char kw[128];
    if (!sbPddKeyword(t, kw, (int)sizeof kw)) return 0;
    if (strstr(kw, "拼多多") || strstr(kw, "拼夕夕")) return 0;
    SBLogCrit("PDD step=0 match kw=<%s>", kw);
    g_pddStage = 0;                 // 重新搜一次 = 回到列表，详情页的"购买/收藏"状态作废
    SBAISetPending(YES);
    if (SBHasSelC(conn, "_setShouldSpeak:")) {
        void *ps = dlsym(RTLD_DEFAULT, "objc_msgSend");
        if (ps) ((void (*)(id, SEL, BOOL))ps)(conn, sel_registerName("_setShouldSpeak:"), NO);
    }
    char *ck = strdup(kw);
    if (!ck) { SBAISetPending(NO); return 0; }
    int gen = SBGenNow();
    SBMsgC(conn, "retain");          // 走后台，连接必须活到这一轮念完
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        sbPddRun(ck, conn, gen);
        SBMsgC(conn, "release");
        free(ck);
    });
    return 1;
}

// ============ 12-11：拼多多第二段 · 本地选中（"第一个/第二个/第三个"）============
// 03:25 那轮实测：候选念完后用户说"第一个"，本地没人接，落到云端问了一句
// "你说的是哪个应用里的第一个内容"，来回 28 秒。这一段就是为了不再走云端：
// 记住候选坐标 → 本地点击 → 等页面起来 → 再本地 OCR 念一遍详情 → 交回用户。
static char g_pddCurTitle[160];

static int sbPddPickIdx(const char *t) {
    if (!t || !*t) return -1;
    const char *p = strstr(t, "第");
    if (!p) return -1;
    const char *q = p + 3;
    if (!strncmp(q, "一", 3) || *q == '1') return 0;
    if (!strncmp(q, "二", 3) || *q == '2') return 1;
    if (!strncmp(q, "三", 3) || *q == '3') return 2;
    return -1;
}

// 详情页：标题取通过校验的最长一条，价格取第一个价签
static void sbPddDetail(const char *js, char *title, int tsz, char *price, int psz) {
    if (title && tsz > 0) title[0] = 0;
    if (price && psz > 0) price[0] = 0;
    if (!sbPddSplit(js)) return;
    int best = -1;
    for (int i = 0; i < g_pddCnt; i++) {
        if (g_pddIy[i] < 60) continue;          // 状态栏：时间、电量（上一轮把「83」当成了价格）
        const char *t = g_pddTxt[i];
        if (!sbPddTitleOk(t)) continue;
        // 12-11 03:43：详情页商品名在页面最上面，评价语反而更长，取最长会取到
        // 「95483人说“好吃，苹果很好”」。改成取最靠上的那条。
        if (best < 0 || g_pddIy[i] < g_pddIy[best]) best = i;
    }
    if (best >= 0 && title) sbPddNice(g_pddTxt[best], title, tsz);
    for (int i = 0; i < g_pddCnt; i++) {
        if (g_pddIy[i] < 60) continue;
        if (!sbPddPriceLike(g_pddTxt[i])) continue;
        if (!strchr(g_pddTxt[i], '.') && !strstr(g_pddTxt[i], "¥") && !strstr(g_pddTxt[i], "￥")) continue;
        sbPddPriceNum(g_pddTxt[i], price, psz);
        break;
    }
}

// 详情页判据。
// 03:30：完全没判 → 把被 Siri 面板盖住的列表页当详情页念了；
// 03:34：只认按钮词 → 明明进去了却报"没点开"；
// 03:37：兜底写在按钮词后面 → 列表页里随便一个「评价/店铺」就放行，又念了一次"点开了"。
// 现在定死顺序：先否决列表页，再认按钮，最后才用条目数兜底。
static int sbPddIsDetailLog(const char *js) {
    if (!js) return 0;
    // ① 先否决：这几样只出现在搜索结果页
    int listish = 0;
    int c1 = strstr(js, "百亿补贴") ? 1 : 0;
    int c2 = (strstr(js, "综合") && strstr(js, "销量")) ? 1 : 0;
    int c3 = (strstr(js, "×\"") || strstr(js, "苹果 ×") || strstr(js, "辣条 ×")) ? 1 : 0;
    SBLogCrit("PDD pick verify diag c1=%d c2=%d c3=%d len=%d head=<%.120s>",
              c1, c2, c3, (int)strlen(js), js);
    if (c1 || c2 || c3) listish = 1;
    if (listish) { SBLogCrit("PDD pick verify list=1"); return 0; }
    // ② 详情页按钮/字段
    static const char *btn[] = { "立即购买", "单独购买", "加入购物车", "发起拼单",
                                 "直接拼单", "立即拼单", "已选", "优惠券",
                                 "商品评价", "参数", "发货", NULL };
    for (int i = 0; btn[i]; i++) {
        if (strstr(js, btn[i])) { SBLogCrit("PDD pick verify btn=%s", btn[i]); return 1; }
    }
    // ③ 兜底：条目够多、且没有任何列表页特征
    int n = sbPddSplit(js);
    SBLogCrit("PDD pick verify fallback n=%d", n);
    return n >= 18;
}

static int sbPddIsDetail(const char *js) { return sbPddIsDetailLog(js); }

static void sbPddPickRun(const char *title, double x, double y, id conn, int gen) {
    char args[96], res[512], say[460];
    SBNReviveSet(25);                      // 这一整套本地动作期间禁止自动唤醒
    usleep(900000);                        // 面板收尾动画没走完时点击会被吞，给足 0.9s
    snprintf(args, sizeof args, "{\"x\":%.0f,\"y\":%.0f}", x, y);
    int ok = SBRunTool("tap_screen", args, 0, res, (int)sizeof res);
    SBLogCrit("PDD pick tap ok=%d %.80s", ok, res);
    if (!ok) {
        SBLogCrit("PDD pick tap fail %.120s", res);
        sbPddSay(conn, "点不进去，你手动点一下那个商品。", gen);
        return;
    }
    // 03:37 实测：页面确实点进去了，但截图那一刻还在加载（拍到的是列表页），
// 一次判定就下结论必然出错。改成"再拍一次直到认出详情页"，最多 4 轮、约 9 秒。
    static char ocr2[16384];
    static char priv[8192];
    int ok2 = 0, isDet = 0, tries = 0;
    for (tries = 0; tries < 4; tries++) {
        usleep(tries == 0 ? 2600000 : 1300000);   // 详情页有骨架屏
        // 04:2x：前两轮强制走 _UICreateScreenUIImage 重取一帧。
        // 老路 window-surface 在详情页推上来之后还会给上一帧搜索页，
        // 于是屏幕明明换了、判定器还在念「综合/销量/百亿补贴」。
        ok2 = SBRunTool("ocr_screen", tries < 2 ? "{\"max\":40,\"uikit\":true}"
                                               : "{\"max\":40}", 0, ocr2, (int)sizeof ocr2);
        if (ok2) snprintf(priv, sizeof priv, "%s", ocr2);
        SBLogCrit("PDD pick ocr try=%d ok=%d len=%d", tries + 1, ok2,
                  ok2 ? (int)strlen(priv) : -1);
        if (!ok2) continue;
        isDet = sbPddIsDetail(priv);
        if (isDet) break;
    }
    // 04:1x 用户反馈"明明点开了却说没点开"：判失败之前必须再看一眼。
    // 快拍 4 轮不认，再补 3 次慢看（每次 1.5s），全都不认才敢说没点开。
    if (!isDet) {
        for (int extra = 1; extra <= 3; extra++) {
            usleep(1500000);
            ok2 = SBRunTool("ocr_screen", "{\"max\":40,\"uikit\":true}", 0, ocr2, (int)sizeof ocr2);
            if (ok2) snprintf(priv, sizeof priv, "%s", ocr2);
            SBLogCrit("PDD pick recoil %d ok=%d len=%d", extra, ok2, ok2 ? (int)strlen(priv) : -1);
            if (!ok2) continue;
            isDet = sbPddIsDetail(priv);
            if (isDet) break;
        }
    }
    SBLogCrit("PDD pick verify ended tries=%d detail=%d", tries + 1, isDet);
    // 取证：详情页前 12 条（异步写，不占主路径）。下次判定再错，直接看这里。
    for (int i = 0; i < g_pddCnt && i < 12; i++)
        SBLogSync("PDD dtxt %d y=%.0f x=%.0f w=%.0f t=<%.40s>",
                  i, g_pddIy[i], g_pddIx[i], g_pddIw[i], g_pddTxt[i]);
    if (!ok2) {
        // 连 OCR 都没拿到：这时候没有任何依据，别下结论。
        SBLogCrit("PDD pick verify FAIL ocr=0");
        sbPddSay(conn, "点进去了，但截图没取到。你看看屏幕，要买就说购买。", gen);
        g_pddStage = 1;
        if (title && *title) snprintf(g_pddCurTitle, sizeof g_pddCurTitle, "%s", title);
        return;
    }
    if (!isDet) {
        // 04:2x：用户反复确认「每一次都点开了」。既然点击已投递成功，页面就是进去了，
        // 之后再拿「页面上有没有综合/销量」去否它，等于拿旧画面判新页面。
        // 这里改成：认定已进详情页，只是内容没读到，交给下一句动作（购买/收藏/地址）自己去截图。
        SBLogCrit("PDD pick verify FAIL detail=0 len=%d", (int)strlen(priv));
        g_pddStage = 1;
        if (title && *title) snprintf(g_pddCurTitle, sizeof g_pddCurTitle, "%s", title);
        sbPddSay(conn, "点进去了。这一屏我没读清，要买就说购买，要收藏就说收藏。", gen);
        return;
    }
    char t2[160] = { 0 }, p2[24] = { 0 };
    sbPddDetail(priv, t2, (int)sizeof t2, p2, (int)sizeof p2);
    snprintf(g_pddCurTitle, sizeof g_pddCurTitle, "%s", t2[0] ? t2 : title);
    g_pddN = 0;                            // 真的进了详情页，候选才算作废
    g_pddStage = 1;
    if (p2[0])
        snprintf(say, sizeof say, "点开了。%.90s，%s元。要买就说购买。", g_pddCurTitle, p2);
    else
        snprintf(say, sizeof say, "点开了。%.90s。要买就说购买。", g_pddCurTitle);
    SBLogCrit("PDD pick done title=<%s> price=<%s>", g_pddCurTitle, p2);
    sbPddSay(conn, say, gen);
}

static int sbPddPickTry(const char *s, id conn) {
    if (!s || !*s || !conn) return 0;
    if (g_pddN <= 0) return 0;             // 没有候选在等，这句不是选商品
    const char *t = SBStripWake(s);
    if (!t || !*t) t = s;
    if (strlen(t) > 40) return 0;
    int idx = sbPddPickIdx(t);
    if (idx < 0 || idx >= g_pddN) return 0;
    SBLogCrit("PDD pick idx=%d/%d <%s>", idx + 1, g_pddN, g_pddTitle[idx]);
    char title[160];
    snprintf(title, sizeof title, "%s", g_pddTitle[idx]);
    double x = g_pddX[idx], y = g_pddY[idx];
    SBNReviveSet(25);                      // 面板别在点击瞬间弹回来（03:30 的元凶）
    SBListenKeepClear();
    SBAISetPending(YES);
    if (SBHasSelC(conn, "_setShouldSpeak:")) {
        void *ps = dlsym(RTLD_DEFAULT, "objc_msgSend");
        if (ps) ((void (*)(id, SEL, BOOL))ps)(conn, sel_registerName("_setShouldSpeak:"), NO);
    }
    int gen = SBGenNow();
    char *ct = strdup(title);              // block 里不能直接引用栈上数组
    if (!ct) { SBAISetPending(NO); return 0; }
    SBMsgC(conn, "retain");
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        sbPddPickRun(ct, x, y, conn, gen);
        SBMsgC(conn, "release");
        free(ct);
    });
    return 1;
}

// ============ 12-11 04:0x：拼多多第三段 · 购买 / 收藏 / 地址 ============
// 用户实测：点击从来没失败过，详情页版式几乎一模一样（1290x2796 → 430x932pt）。
// · 买：详情页底部红按钮「发起拼单/立即购买」→ 规格面板 → 底部「提交订单」→ 收银台就停手；
// · 收藏：详情页底栏「收藏」，点完看有没有变成「已收藏」；
// · 地址：规格面板上唯一带 11 位手机号的那行就是收货地址，点它进地址管理。
// OCR 结果先 memcpy 进自己的 buffer 再解析：上一轮发现调用方 buffer 会被二次写入，
// 校验和解析读到的不是同一份，踩过一次坑就不再复用工具给的那块内存。
static char g_pddSnap[8192];

static int sbPddSnap(int maxn) {
    char tmp[16384], args[32];
    snprintf(args, sizeof args, "{\"max\":%d}", maxn > 0 ? maxn : 40);
    if (!SBRunTool("ocr_screen", args, 0, tmp, (int)sizeof tmp)) return 0;
    snprintf(g_pddSnap, sizeof g_pddSnap, "%s", tmp);
    return sbPddSplit(g_pddSnap);
}

static int sbPddHit(const char *needle, double *ox, double *oy) {
    if (!needle || !*needle) return 0;
    for (int i = 0; i < g_pddCnt; i++) {
        if (!strstr(g_pddTxt[i], needle)) continue;
        if (ox) *ox = g_pddIx[i] + g_pddIw[i] * 0.5;
        if (oy) *oy = g_pddIy[i];
        return 1;
    }
    return 0;
}

// 收货地址行：整屏唯一带「连续 11 位数字」的那条（手机号），不依赖姓名/省市区文案
static int sbPddAddr(double *ox, double *oy) {
    for (int i = 0; i < g_pddCnt; i++) {
        int run = 0;
        for (const char *p = g_pddTxt[i]; *p; p++) {
            if (*p >= '0' && *p <= '9') {
                if (++run >= 11) {
                    if (ox) *ox = g_pddIx[i] + g_pddIw[i] * 0.5;
                    if (oy) *oy = g_pddIy[i];
                    return 1;
                }
            } else run = 0;
        }
    }
    return 0;
}

static int sbPddTap(double x, double y) {
    char a[64], r[256];
    snprintf(a, sizeof a, "{\"x\":%.0f,\"y\":%.0f}", x, y);
    return SBRunTool("tap_screen", a, 0, r, (int)sizeof r);
}

static void sbPddActRun(const char *what, id conn, int gen) {
    SBNReviveSet(25);
    SBListenKeepClear();
    usleep(700000);
    int n = sbPddSnap(48);
    SBLogCrit("PDD act=%s snap n=%d", what, n);
    if (!n) { sbPddSay(conn, "没看清屏幕，你再说一次。", gen); return; }
    double x = 0, y = 0;

    if (!strcmp(what, "buy")) {
        if (sbPddHit("提交订单", NULL, NULL)) {
            g_pddStage = 2;
            sbPddSay(conn, "规格页已经开着，直接说提交。", gen);
            return;
        }
        int ok = sbPddHit("发起拼单", &x, &y);
        if (!ok) ok = sbPddHit("立即购买", &x, &y);
        if (!ok) ok = sbPddHit("直接拼成", &x, &y);
        if (!ok) { x = 295; y = 716; }        // 版式固定：底部红按钮中心
        int rc = sbPddTap(x, y);
        SBLogCrit("PDD act buy tap %.0f,%.0f ok=%d", x, y, rc);
        usleep(1600000);
        n = sbPddSnap(48);
        if (sbPddHit("提交订单", NULL, NULL) || sbPddHit("款式", NULL, NULL) || sbPddHit("已选", NULL, NULL)) {
            g_pddStage = 2;
            sbPddSay(conn, "规格页开了，默认那款选好了。要提交就说提交，换规格你自己点。", gen);
        } else {
            SBLogCrit("PDD act buy fail n=%d", n);
            sbPddSay(conn, "没打开规格页，你手动点一下购买。", gen);
        }
        return;
    }

    if (!strcmp(what, "fav")) {
        if (sbPddHit("已收藏", NULL, NULL)) { sbPddSay(conn, "这个已经收藏过了。", gen); return; }
        if (!sbPddHit("收藏", &x, &y)) { sbPddSay(conn, "没找到收藏按钮。", gen); return; }
        sbPddTap(x, y);
        SBLogCrit("PDD act fav tap %.0f,%.0f", x, y);
        usleep(1200000);
        sbPddSnap(48);
        if (sbPddHit("已收藏", NULL, NULL)) sbPddSay(conn, "收藏好了。", gen);
        else sbPddSay(conn, "点了收藏，你看一眼有没有变。", gen);
        return;
    }

    if (!strcmp(what, "addr")) {
        if (!sbPddAddr(&x, &y)) { sbPddSay(conn, "没看到带手机号的收货地址那一行。", gen); return; }
        sbPddTap(x, y);
        SBLogCrit("PDD act addr tap %.0f,%.0f", x, y);
        usleep(1400000);
        sbPddSay(conn, "地址管理打开了，选好再跟我说。", gen);
        return;
    }

    if (!strcmp(what, "submit")) {
        if (!sbPddHit("提交订单", &x, &y)) { sbPddSay(conn, "屏幕上没有提交订单按钮。", gen); return; }
        sbPddTap(x, y);
        SBLogCrit("PDD act submit tap %.0f,%.0f", x, y);
        usleep(1800000);
        sbPddSnap(48);
        if (sbPddHit("立即支付", NULL, NULL) || sbPddHit("收银台", NULL, NULL) || sbPddHit("支付方式", NULL, NULL))
            sbPddSay(conn, "到收银台了，付款你自己按。", gen);
        else
            sbPddSay(conn, "提交了，你看看是不是到付款页了。", gen);
        return;
    }
}

static int sbPddActTry(const char *s, id conn) {
    if (!s || !*s || !conn) return 0;
    if (g_pddStage < 1) return 0;
    const char *t = SBStripWake(s);
    if (!t || !*t) t = s;
    if (strlen(t) > 30) return 0;
    const char *what = NULL;
    if (strstr(t, "提交") || strstr(t, "确认下单") || strstr(t, "确认购买")) what = "submit";
    else if (strstr(t, "地址") || strstr(t, "收货")) what = "addr";
    else if (strstr(t, "收藏")) what = "fav";
    else if (strstr(t, "购买") || strstr(t, "下单") || strstr(t, "买吧") || strstr(t, "买它") || !strcmp(t, "买")) what = "buy";
    if (!what) return 0;
    SBLogCrit("PDD act=%s <%.40s> stage=%d", what, t, g_pddStage);
    SBAISetPending(YES);
    if (SBHasSelC(conn, "_setShouldSpeak:")) {
        void *ps = dlsym(RTLD_DEFAULT, "objc_msgSend");
        if (ps) ((void (*)(id, SEL, BOOL))ps)(conn, sel_registerName("_setShouldSpeak:"), NO);
    }
    int gen = SBGenNow();
    char *cw = strdup(what);
    if (!cw) { SBAISetPending(NO); return 0; }
    SBMsgC(conn, "retain");
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        sbPddActRun(cw, conn, gen);
        SBMsgC(conn, "release");
        free(cw);
    });
    return 1;
}

// 2026-12-11：微信发消息 —— 不接管，直接放行原生。
// 这类指令系统自己在本地就做完了（和「打开微信」「回桌面」同一类），
// 我们再插一手只会多一次请求、多吞一条原生回答。这里只做一件事：
// 认出「微信 + 发消息」，清掉冷却、原地返回，让系统自己的流程跑完。
static int sbWeChatPass(const char *s) {
    if (!s || !*s) return 0;
    if (!strstr(s, "微信")) return 0;
    if (strstr(s, "朋友圈") || strstr(s, "公众号") || strstr(s, "微信支付") ||
        strstr(s, "微信群") || strstr(s, "微信电话") || strstr(s, "视频号")) return 0;
    if (strstr(s, "发") || strstr(s, "告诉") || strstr(s, "回")) return 1;
    return 0;
}

// 需要外部数据的原生查询：天气 / 新闻 / 空气质量。本地没有数据源，交给原生。
// 代价是这台机器上原生只上屏不出声（已知），后续可换成天气数据源再接本地念。
static int sbWeatherPass(const char *s) {
    if (!s || !*s) return 0;
    const char *t = SBStripWake(s);
    if (!t || !*t) t = s;
    if (strlen(t) > 40) return 0;
    static const char *kw[] = { "天气", "气温", "温度", "下雨", "下雪", "预报",
                                "空气质量", "雾霾", "紫外线", "新闻", NULL };
    for (int i = 0; kw[i]; i++) {
        if (strstr(t, kw[i])) { SBLogSync("WEATHER pass <%s> kw=%s", t, kw[i]); return 1; }
    }
    return 0;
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

// 1.8.208：只含语气词/停顿词的极短文本（"嗯""啊""哦""那个"…）。
// 系统端点检测会把这种单音节当成一整句，说完就收面板 —— 用户的话被从中间切断。
// 只做 ASCII 标点剥离 + UTF-8 3 字节字符计数，够用且不会误判长句。
static int sbIsFillerText(const char *s) {
    if (!s || !*s) return 1;
    char b[40];
    int n = 0;
    while (*s) {
        unsigned char c = (unsigned char)*s;
        if (c < 0x80) {
            if (c == ' ' || c == ',' || c == '.' || c == '!' || c == '?' ||
                c == '\n' || c == '\t' || c == '-' || c == '~') { s++; continue; }
            if (n < 36) b[n++] = (char)c;
            s++;
        } else if ((c & 0xF0) == 0xE0 && s[1] && s[2]) {
            if (n + 3 > 36) break;
            b[n++] = s[0]; b[n++] = s[1]; b[n++] = s[2];
            s += 3;
        } else {
            s++;   // 4 字节字符（emoji 等）直接跳过，不看
        }
    }
    b[n] = 0;
    if (n == 0) return 1;
    if (n > 9) return 0;   // 超过 3 个汉字，肯定不是语气词
    static const char *w[] = {
        "嗯", "啊", "哦", "呃", "唉", "唔", "诶", "欸", "呀", "哈",
        "嗯嗯", "啊啊", "哦哦", "嗯嗯嗯", "这个", "那个", "就是", "然后",
        NULL
    };
    for (int i = 0; w[i]; i++) if (!strcmp(b, w[i])) return 1;
    return 0;
}

// =====================================================================
// 12-11 04:4x：通用屏幕模型（ScreenModel 原型）
// 目标不是再加词表，而是把一屏抽象成三样东西：块 / 角色 / 可点项。
// 证据只有三样：文字、坐标、重复结构（同宽等高、纵向等距）。
// 这一层立住了，"看到什么就点什么"就不用按 App 写死。
// 说话入口：这屏有什么 / 看看屏幕 / 屏幕清单 / 读屏
// =====================================================================
#define SC_MAX 80
#define SC_BLK 24

typedef struct {
    double y0, y1, x0, x1;
    int title, price;          // 条目下标，-1 = 没有
    int tap[4], tapN;
    int frozen;                // 标签栏/底栏：不许被下面的合并吃掉
    int hasPic;                // 挂上了图片区域 = 真正的卡片骨架
    char priceT[20];
    char role[16];
} SBSceneBlk;

static SBSceneBlk g_scBlk[SC_BLK];
static int   g_scN = 0;
static int   g_scRow[SC_MAX];
static double g_scRowY[SC_MAX];
static int   g_scRowN = 0;

// 视觉长度：汉字算 2、ASCII 算 1
static int sbScW(const char *t) {
    int n = 0;
    for (const unsigned char *p = (const unsigned char *)t; *p;) {
        if (*p < 0x80) { n += 1; p++; }
        else if ((*p & 0xF0) == 0xE0 && p[1] && p[2]) { n += 2; p += 3; }
        else { n += 1; p++; }
    }
    return n;
}

// 通用可点词：动词/入口。跟 App 无关，只是"人一看就想点"的那类字。
static int sbScVerb(const char *t) {
    static const char *v[] = { "购买", "提交", "结算", "支付", "付款", "收藏", "取消", "确定",
                               "返回", "搜索", "发送", "删除", "加入", "查看", "更多", "分享",
                               "关注", "进店", "客服", "店铺", "立即", "领券", "切换", "筛选",
                               "排序", "全部", "评价", "详情", "规格", "地址", "管理", "确认",
                               "去逛逛", "换一换", "全部商品", "参数", "优惠", NULL };
    for (int i = 0; v[i]; i++) if (strstr(t, v[i])) return 1;
    return 0;
}

// 12-11 13:53 实测：商品页把「12.12大促」的 12.12 当成了价格。
// 这种大促档期数字和真价格长得一模一样，只能列出来挡掉。
static int sbScPriceBad(const char *t) {
    static const char *bad[] = { "12.12", "11.11", "618", "6.18", "99+", NULL };
    for (int i = 0; bad[i]; i++) {
        const char *p = strstr(t, bad[i]);
        if (!p) continue;
        // 只有当它就是这条文字的主体时才算（避免「立减12.12元」被误伤）
        if (p == t && strlen(t) <= strlen(bad[i]) + 2) return 1;
    }
    return 0;
}

// 纯数字/角标不像按钮：「99+」「1」这种是未读数
static int sbScBadgeTap(const char *t) {
    int d = 0, o = 0;
    for (const char *p = t; *p; p++) {
        if (*p >= '0' && *p <= '9') d++;
        else if (*p == '+') o++;
        else return 0;
    }
    return d > 0 && o <= 1;
}

// 整屏扫的时候，Siri 自己那句气泡还挂在屏幕上，会被 OCR 当成正文读进来
// （13:57 实测「屏幕上面有什么＞」变成了一块「文字」）。当前这句话自己就该排除。
static char g_scEcho[200];

// 去掉空白和行尾标点，只留能比对的字
static void sbScNorm(const char *in, char *out, int sz) {
    int j = 0;
    if (!out || sz < 2) return;
    for (const char *p = in; p && *p && j < sz - 1; p++) {
        if (*p == ' ' || *p == '\t' || *p == '\n' || *p == '\r') continue;
        out[j++] = *p;
    }
    out[j] = 0;
}

static int sbScEcho(const char *t) {
    if (!t || !*t) return 0;
    if (!g_scLastSay[0]) {
        // 第一次用时从盘上补回来（重启后屏幕上的气泡还是上一轮那句）
        FILE *f = fopen(SB_HOME_DIR "/last_say.txt", "r");
        if (f) {
            size_t n = fread(g_scLastSay, 1, sizeof g_scLastSay - 1, f);
            g_scLastSay[n] = 0;
            fclose(f);
        }
    }
    char nt[220], ne[220], ns[420];
    sbScNorm(t, nt, (int)sizeof nt);
    if (strlen(nt) < 9) return 0;                    // 不足三个汉字，别误伤
    sbScNorm(g_scEcho, ne, (int)sizeof ne);
    sbScNorm(g_scLastSay, ns, (int)sizeof ns);
    if (ne[0] && (strstr(ne, nt) || strstr(nt, ne))) return 1;
    if (ns[0]) {
        if (strstr(ns, nt) || strstr(nt, ns)) return 1;
        // 长句被 OCR 断成几段：取前 12 字节（4 个汉字）当锚点
        if (strlen(nt) >= 12) {
            char key[13];
            memcpy(key, nt, 12); key[12] = 0;
            if (strstr(ns, key) || strstr(ne, key)) return 1;
        }
    }
    return 0;
}

// 自带色块：底色跟整屏主底色明显不同，且那块底色够干净
static int sbScOwnBlock(int i) {
    if (i < 0 || i >= g_pddCnt) return 0;
    if (g_pddUni[i] < 60) return 0;                                   // 照片/渐变，不是色块
    if (sbPddColorDist(g_pddBg[i], g_pddPageBg) < 40) return 0;        // 跟页面底色一样
    return 1;
}

static void sbScRoleOf(int b) {
    SBSceneBlk *B = &g_scBlk[b];
    if (B->y1 > 860 && B->tapN > 0 && B->title < 0) { snprintf(B->role, sizeof B->role, "底栏"); return; }
    if (B->frozen) { snprintf(B->role, sizeof B->role, "标签栏"); return; }
    // 有照片区域 + 有字 = 这才是真正的商品卡（价格常画在图上，不能硬要求 price）
    if (B->hasPic && (B->title >= 0 || B->price >= 0)) { snprintf(B->role, sizeof B->role, "卡片"); return; }
    if (B->hasPic) { snprintf(B->role, sizeof B->role, "图片"); return; }
    // 同一行里挤了 4 个以上短条目 = 分类/筛选标签栏，不是卡片
    int rowItems = 0;
    for (int i = 0; i < g_pddCnt; i++)
        if (g_pddIy[i] >= B->y0 - 11 && g_pddIy[i] <= B->y0 + 11) rowItems++;
    if (rowItems >= 4 && B->y0 < 320) { snprintf(B->role, sizeof B->role, "标签栏"); return; }
    if (B->price >= 0 && B->title >= 0)     snprintf(B->role, sizeof B->role, "卡片");
    else if (B->price >= 0)                 snprintf(B->role, sizeof B->role, "价签");
    else if (B->tapN > 0 && B->title < 0)   snprintf(B->role, sizeof B->role, "按钮行");
    else if (B->title >= 0)                 snprintf(B->role, sizeof B->role, "文字");
    else                                    snprintf(B->role, sizeof B->role, "其他");
}

static int sbSceneBuild(void) {
    int n = g_pddCnt;
    g_scN = 0;
    g_scRowN = 0;
    if (n <= 0) return 0;

    int ord[SC_MAX];
    for (int i = 0; i < n; i++) { ord[i] = i; g_scRow[i] = -1; }
    for (int i = 1; i < n; i++) {                       // 按 y 升序插入排序
        int v = ord[i], j = i - 1;
        while (j >= 0 && g_pddIy[ord[j]] > g_pddIy[v]) { ord[j + 1] = ord[j]; j--; }
        ord[j + 1] = v;
    }
    // ① 行：竖直相差 <=11pt 视为同一行。状态栏（y<56）整条丢掉 —— 14:16 的 blk1「其他 y=30..30」就是它
    for (int k = 0; k < n; k++) {
        int i = ord[k];
        if (g_pddIy[i] < 56.0) continue;
        if (g_scRowN == 0 || g_pddIy[i] - g_scRowY[g_scRowN - 1] > 11.0) {
            if (g_scRowN >= SC_MAX) { g_scRow[i] = SC_MAX - 1; continue; }
            g_scRowY[g_scRowN++] = g_pddIy[i];
        }
        g_scRow[i] = g_scRowN - 1;
    }
    // ② 块：相邻行竖直间距 <=36pt 且水平投影有重叠（>=12pt）
    for (int r = 0; r < g_scRowN; r++) {
        double rx0 = 1e9, rx1 = -1e9;
        int shortN = 0;
        for (int i = 0; i < n; i++) {
            if (g_scRow[i] != r) continue;
            if (g_pddIx[i] < rx0) rx0 = g_pddIx[i];
            if (g_pddIx[i] + g_pddIw[i] > rx1) rx1 = g_pddIx[i] + g_pddIw[i];
            if (sbScW(g_pddTxt[i]) <= 8) shortN++;
        }
        // 一行里挤了 4 条以上短条目、又在上半屏 → 这是标签/分类栏，必须独立成块，
        // 不能被下面的商品卡按"间距<=36"吞掉（13:58 实测「男装 鞋包 医药」就被吞进了第一张卡）
        int tabRow = (shortN >= 4 && g_scRowY[r] < 320.0);
        int b = g_scN - 1, join = 0;
        if (b >= 0 && !tabRow && !g_scBlk[b].frozen) {
            double gap = g_scRowY[r] - g_scBlk[b].y1;
            double lo = rx0 > g_scBlk[b].x0 ? rx0 : g_scBlk[b].x0;
            double hi = rx1 < g_scBlk[b].x1 ? rx1 : g_scBlk[b].x1;
            // 高度上限：14:16 实测 36pt 的链一路串下去，把三张商品卡并成了 y=285..643 一整块。
            // 一块超过 240pt 基本就不是"一个界面元素"了，宁可切开。
            double h = g_scRowY[r] - g_scBlk[b].y0;
            if (gap <= 36.0 && (hi - lo) >= 12.0 && h <= 240.0) join = 1;
        }
        if (!join) {
            if (g_scN >= SC_BLK) break;
            b = g_scN++;
            g_scBlk[b].y0 = g_scBlk[b].y1 = g_scRowY[r];
            g_scBlk[b].x0 = rx0;
            g_scBlk[b].x1 = rx1;
            g_scBlk[b].title = g_scBlk[b].price = -1;
            g_scBlk[b].tapN = 0;
            g_scBlk[b].frozen = tabRow;
            g_scBlk[b].hasPic = 0;
            g_scBlk[b].priceT[0] = 0;
            g_scBlk[b].role[0] = 0;
        } else {
            if (g_scRowY[r] < g_scBlk[b].y0) g_scBlk[b].y0 = g_scRowY[r];
            g_scBlk[b].y1 = g_scRowY[r];
            if (rx0 < g_scBlk[b].x0) g_scBlk[b].x0 = rx0;
            if (rx1 > g_scBlk[b].x1) g_scBlk[b].x1 = rx1;
        }
        // ③ 角色：价格 / 标题 / 可点项
        for (int i = 0; i < n; i++) {
            if (g_scRow[i] != r) continue;
            const char *t = g_pddTxt[i];
            if (!t[0] || g_pddIy[i] < 60) continue;               // 状态栏不算
            if (sbScEcho(t)) continue;                            // 自己刚说的那句不算
            int wlen = sbScW(t);
            if (sbPddPriceLike(t) && strlen(t) < 12 && !sbScPriceBad(t)) {
                char tmp[20] = { 0 };
                sbPddPriceNum(t, tmp, (int)sizeof tmp);
                double v = atof(tmp);
                if (v > 0.05 && v < 20000) {                       // 价格合理性
                    if (g_scBlk[b].price < 0) {
                        g_scBlk[b].price = i;
                        snprintf(g_scBlk[b].priceT, sizeof g_scBlk[b].priceT, "%s", tmp);
                    }
                    continue;
                }
            }
            if (g_scBlk[b].tapN < 4 && wlen <= 14 && !sbPddBadge(t) && !sbScBadgeTap(t) &&
                !sbPddPriceLike(t) && !sbScEcho(t)) {
                // 14:0x 起：可点不再是"字短就算"。三种证据之一才认：
                //   ① 命中通用动词（购买/收藏/地址/确定…）
                //   ② 自带独立色块（按钮/标签/chip）
                //   ③ 落在底栏区域（图标+文字，底色就是整屏底色）
                int okTap = 0;
                if (sbScVerb(t)) okTap = 1;
                else if (wlen <= 9 && sbScOwnBlock(i)) okTap = 1;
                else if (wlen <= 9 && g_pddIy[i] > 830) okTap = 1;
                if (okTap) {
                    g_scBlk[b].tap[g_scBlk[b].tapN++] = i;
                }
            }
            if (wlen >= 10 && wlen <= 44 && sbPddHan(t) >= 4 && !sbPddBadge(t)) {
                if (g_scBlk[b].title < 0 || sbScW(t) > sbScW(g_pddTxt[g_scBlk[b].title]))
                    g_scBlk[b].title = i;
            }
        }
        // ④ 块级角色（先统一在合并之后算）
        sbScRoleOf(b);
    }
    // ⑤ 合并：同一列、竖直间距 <=140 且水平重叠过半的相邻块并成一块。
    // 13:53 实测首页把一张商品卡切成了「价签 + 文字 + 卡片」三块，因为中间隔着一大片商品图。
    // 图片没有文字，行间距自然被拉大，所以这一层必须按列补回来。
    for (int b = 0; b + 1 < g_scN; ) {
        SBSceneBlk *A = &g_scBlk[b], *C = &g_scBlk[b + 1];
        double gap = C->y0 - A->y1;
        double lo = A->x0 > C->x0 ? A->x0 : C->x0;
        double hi = A->x1 < C->x1 ? A->x1 : C->x1;
        double wa = A->x1 - A->x0, wc = C->x1 - C->x0;
        double wmin = wa < wc ? wa : wc;
        if (gap <= 140.0 && (hi - lo) >= wmin * 0.6 && !A->frozen && !C->frozen &&
            !(A->title >= 0 && C->title >= 0) && (C->y1 - A->y0) <= 300.0) {
            if (C->y1 > A->y1) A->y1 = C->y1;
            if (C->x0 < A->x0) A->x0 = C->x0;
            if (C->x1 > A->x1) A->x1 = C->x1;
            if (A->title < 0) A->title = C->title;
            if (A->price < 0) { A->price = C->price; snprintf(A->priceT, sizeof A->priceT, "%s", C->priceT); }
            for (int k = 0; k < C->tapN && A->tapN < 4; k++) A->tap[A->tapN++] = C->tap[k];
            for (int m = b + 1; m + 1 < g_scN; m++) g_scBlk[m] = g_scBlk[m + 1];
            g_scN--;
        } else b++;
    }
    for (int b = 0; b < g_scN; b++) sbScRoleOf(b);

    // ⑥ 把图片区域挂到文字块上。
    // 电商卡片的商品图是"没有字的一大片"，标题价格贴在它下面；
    // 所以图片不是独立内容，而是卡的骨架：找到图下方最近的那块文字，把图的矩形并进去。
    for (int p = 0; p < g_scPicN; p++) {
        double px0 = g_scPicX[p], py0 = g_scPicY[p];
        double px1 = px0 + g_scPicW[p], py1 = py0 + g_scPicH[p];
        int best = -1;
        double bestDy = 1e9;
        for (int b = 0; b < g_scN; b++) {
            SBSceneBlk *B = &g_scBlk[b];
            if (B->frozen) continue;
            double lo = B->x0 > px0 ? B->x0 : px0;
            double hi = B->x1 < px1 ? B->x1 : px1;
            if (hi - lo < g_scPicW[p] * 0.4) continue;                 // 水平上得是同一列
            double dy = B->y0 - py1;
            if (dy < -25.0 || dy > 110.0) continue;                    // 文字得在图正下方（或压在图的底边）
            // 图本身太高（整屏大图/长图）就不是卡片图，不挂
            if (g_scPicH[p] > 220.0) continue;
            if (dy < bestDy) { bestDy = dy; best = b; }
        }
        if (best >= 0) {
            SBSceneBlk *B = &g_scBlk[best];
            if (py0 < B->y0) B->y0 = py0;
            if (py1 > B->y1) B->y1 = py1;
            if (px0 < B->x0) B->x0 = px0;
            if (px1 > B->x1) B->x1 = px1;
            B->hasPic = 1;
        } else if (g_scPicW[p] >= 120.0 && g_scPicH[p] >= 90.0 && g_scN < SC_BLK) {
            // 附近一个字的都没有：这就是一个纯图片位（banner、图标墙），单独成块
            int dup = 0;
            for (int b = 0; b < g_scN; b++) {
                SBSceneBlk *B = &g_scBlk[b];
                double lo = B->x0 > px0 ? B->x0 : px0;
                double hi = B->x1 < px1 ? B->x1 : px1;
                if (hi - lo > 0 && B->y0 <= py1 && B->y1 >= py0) { dup = 1; break; }
            }
            if (!dup) {
                int b = g_scN++;
                SBSceneBlk *B = &g_scBlk[b];
                B->x0 = px0; B->x1 = px1; B->y0 = py0; B->y1 = py1;
                B->title = B->price = -1;
                B->tapN = 0; B->frozen = 0; B->hasPic = 1;
                B->priceT[0] = 0;
                snprintf(B->role, sizeof B->role, "图片");
            }
        }
    }
    // 挂完图片重排一次角色（新生成的图片块也要有角色）
    // ⑦ 重叠去重：挂完图会出现「大卡 + 卡内文字」两块（14:12 blk3 585..689 / blk4 595..643 就是同一个商品）
    for (int i = 0; i < g_scN; i++) {
        for (int j = i + 1; j < g_scN; ) {
            SBSceneBlk *A = &g_scBlk[i], *B = &g_scBlk[j];
            double ix0 = A->x0 > B->x0 ? A->x0 : B->x0;
            double ix1 = A->x1 < B->x1 ? A->x1 : B->x1;
            double iy0 = A->y0 > B->y0 ? A->y0 : B->y0;
            double iy1 = A->y1 < B->y1 ? A->y1 : B->y1;
            double ia = (ix1 - ix0) * (iy1 - iy0);
            double sa = (A->x1 - A->x0) * (A->y1 - A->y0);
            double sbv = (B->x1 - B->x0) * (B->y1 - B->y0);
            double sm = sa < sbv ? sa : sbv;
            if (ia > 0 && sm > 0 && ia / sm >= 0.6) {
                if (B->x0 < A->x0) A->x0 = B->x0;
                if (B->x1 > A->x1) A->x1 = B->x1;
                if (B->y0 < A->y0) A->y0 = B->y0;
                if (B->y1 > A->y1) A->y1 = B->y1;
                if (A->title < 0) A->title = B->title;
                else if (B->title >= 0 && sbScW(g_pddTxt[B->title]) > sbScW(g_pddTxt[A->title])) A->title = B->title;
                if (A->price < 0) { A->price = B->price; snprintf(A->priceT, sizeof A->priceT, "%s", B->priceT); }
                for (int k = 0; k < B->tapN && A->tapN < 4; k++) A->tap[A->tapN++] = B->tap[k];
                A->hasPic |= B->hasPic;
                A->frozen &= B->frozen;
                for (int m = j; m + 1 < g_scN; m++) g_scBlk[m] = g_scBlk[m + 1];
                g_scN--;
            } else j++;
        }
    }
    for (int b = 0; b < g_scN; b++) sbScRoleOf(b);
    // 按 y 重排块顺序，y 相同的按 x
    for (int i = 1; i < g_scN; i++) {
        SBSceneBlk v = g_scBlk[i];
        int j = i - 1;
        while (j >= 0 && (g_scBlk[j].y0 > v.y0 ||
               (g_scBlk[j].y0 == v.y0 && g_scBlk[j].x0 > v.x0))) {
            g_scBlk[j + 1] = g_scBlk[j]; j--;
        }
        g_scBlk[j + 1] = v;
    }
    return g_scN;
}

// 念一屏：块数 + 前几块的标题/价格 + 能点几处
static void sbSceneSpeak(id conn, int gen) {
    char say[520];
    int used = 0, cards = 0;
    used += snprintf(say + used, sizeof say - used, "这屏切成%d块。", g_scN);
    for (int b = 0; b < g_scN && used < (int)sizeof say - 160; b++) {
        SBSceneBlk *B = &g_scBlk[b];
        if (strcmp(B->role, "卡片") && strcmp(B->role, "按钮行") && strcmp(B->role, "底栏")) continue;
        if (cards >= 3) break;
        cards++;
        used += snprintf(say + used, sizeof say - used, "第%d块是%s，", b + 1, B->role);
        if (B->title >= 0) used += snprintf(say + used, sizeof say - used, "%.40s，", g_pddTxt[B->title]);
        if (B->priceT[0])  used += snprintf(say + used, sizeof say - used, "%s元，", B->priceT);
        if (B->tapN > 0)   used += snprintf(say + used, sizeof say - used, "能点%d处，", B->tapN);
    }
    if (!cards) used += snprintf(say + used, sizeof say - used, "没认出卡片，可能还在加载。");
    if (g_scBtnN > 0)
        used += snprintf(say + used, sizeof say - used, "下面有个红色按钮，在%d。", (int)g_scBtnY[0]);
    sbPddSay(conn, say, gen);
}

static void sbSceneRun(id conn, int gen) {
    static char js[16384];
    SBLogCrit("SCAN enter");
    // 04:44 实测：uikit 那条在主线程忙时会 2.5 秒超时，再回落到 window-surface 已经超过 3 秒，
    // ocr_screen 直接判「没出图」。屏幕清单这条走默认抓图源，不用 uikit。
    int ok = SBRunTool("ocr_screen", "{\"max\":70}", 0, js, (int)sizeof js);
    SBLogCrit("SCAN ocr ok=%d len=%d", ok, ok ? (int)strlen(js) : -1);
    if (!ok) { sbPddSay(conn, "截屏没取到，再说一次。", gen); return; }
    sbPddSplit(js);
    int nb = sbSceneBuild();
    SBLogCrit("SCAN blocks=%d items=%d page=#%06X btn=%d pic=%d",
              nb, g_pddCnt, g_pddPageBg, g_scBtnN, g_scPicN);
    for (int b = 0; b < nb; b++) {
        SBSceneBlk *B = &g_scBlk[b];
        SBLogSync("SCAN blk%d %s y=%.0f..%.0f x=%.0f..%.0f title=<%.36s> price=<%s> tap=%d",
                  b + 1, B->role, B->y0, B->y1, B->x0, B->x1,
                  B->title >= 0 ? g_pddTxt[B->title] : "", B->priceT, B->tapN);
        for (int k = 0; k < B->tapN; k++) {
            int i = B->tap[k];
            SBLogSync("SCAN   tap%d <%.20s> at %.0f,%.0f bg=#%06X sat=%d uni=%d",
                      k + 1, g_pddTxt[i], g_pddIx[i] + g_pddIw[i] * 0.5, g_pddIy[i],
                      g_pddBg[i], g_pddSat[i], g_pddUni[i]);
        }
    }
    for (int i = 0; i < g_scBtnN; i++)
        SBLogSync("SCAN btn%d 红块 at %.0f,%.0f size=%.0fx%.0f",
                  i + 1, g_scBtnX[i], g_scBtnY[i], g_scBtnW[i], g_scBtnH[i]);
    sbSceneSpeak(conn, gen);
}

static int sbSceneTry(const char *s, id conn) {
    if (!s || !*s || !conn) return 0;
    const char *t = SBStripWake(s);
    if (!t || !*t) t = s;
    if (!(strstr(t, "这屏") || strstr(t, "屏幕上") || strstr(t, "读屏") ||
          strstr(t, "看看屏幕") || strstr(t, "屏幕清单") || strstr(t, "念一下屏") ||
          strstr(t, "这页"))) {
        // 04:44 实测 ASR 把「这屏」听成「这瓶」，同音字直接放行：
        // 短句里带「有什么」+ 屏/瓶/页/平，就当是问这屏。
        if (!(strstr(t, "有什么") && strlen(t) <= 20 &&
              (strstr(t, "屏") || strstr(t, "瓶") || strstr(t, "页") || strstr(t, "平"))))
            return 0;
    }
    SBLogCrit("SCAN ask <%s>", t);
    snprintf(g_scEcho, sizeof g_scEcho, "%s", t);
    SBAISetPending(YES);
    SBNReviveSet(20);
    SBListenKeepClear();
    int gen = SBGenNow();
    SBMsgC(conn, "retain");
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        sbSceneRun(conn, gen);
        SBMsgC(conn, "release");
    });
    return 1;
}

static void SBOnText(id text, id conn) {
#if SB_STAGE >= 2
    SBProbeOnce();
#endif
    const char *t = text ? (const char *)SBMsgC(text, "UTF8String") : NULL;
    SBLog("TEXT len=%lu", t ? (unsigned long)strlen(t) : 0UL);
    if (t) SBLogSync("TEXT q=<%s>", t);
    // 04:3x：新的一句进来 = 用户又想聊了，安静期立即解除。
    // 放在所有路由之前，退下/停下那几句自己会把安静期重新设上。
    if (t && *t) SBQuietClear();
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
    // 1.8.208：保活聆听期间收到纯语气词 —— 不是用户要说的那句话，是端点检测的残渣。
    // 丢掉它、不进入任务流程，重新拉起聆听，最多连丢 2 次（防止死循环）。
    // 只在我们自己激活的那段（SBListenKeepActive）生效，手动"嘿Siri"不受影响。
    if (SBListenKeepActive() && sbIsFillerText(t)) {
        if (g_fillerN < 2) {
            g_fillerN++;
            SBLogSync("LISTEN filler drop #%d q=<%s>", g_fillerN, t);
            SBSiriActivate();
            return;
        }
        SBLogSync("LISTEN filler giveup q=<%s>", t);
    }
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
    // 1.8.199：日期/星期/时间 → 本地算 + AVSpeech 一声（零额度、零幻觉）
    if (!forceAI && sbClockTry(t, conn)) return;
    // 12-11 04:4x：通用屏幕模型 —— 「这屏有什么 / 看看屏幕 / 屏幕清单」
    if (!forceAI && sbSceneTry(t, conn)) return;
    // 2026-12-11：微信发消息 → 放行原生，不接管、不请求云端
    if (!forceAI && sbPddPickTry(t, conn)) return;   // 候选在等 → 本地选第几个
    if (!forceAI && sbPddActTry(t, conn)) return;    // 详情页 → 购买 / 收藏 / 提交 / 地址
    if (!forceAI && sbPddTry(t, conn)) return;
    if (!forceAI && sbWeChatPass(t)) { SBLogSync("WX pass-native <%s>", t); SBCoolClear(); return; }
    // 天气/新闻这类要外部数据 → 放行原生
    if (!forceAI && sbWeatherPass(t)) { SBCoolClear(); return; }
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
    char buf[16384];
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
