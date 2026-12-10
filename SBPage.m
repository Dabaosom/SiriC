//  SBPage.m — 1.9.0：页面签名 + 条件等待
//
//  目的：把散落各处的 usleep(1.2s) 换成"等条件成立"，并给动作验收一个可比的依据。
//
//  两条硬约束（都是踩出来的）：
//    1) 截图只能在 sc 线程上做（scCapture 有线程亲和性，走错线程不是等待是死锁），
//       所以这里不直接调 SBScreen 内部函数，统一投 screen.cmd → 读 sig.txt。
//    2) SpringBoard 沙盒只能写 SB_HOME_DIR（/var/mobile/Library/SiriBridge），
//       命令文件和采样结果都放在那里。
//
//  指纹口径：4x4 分区，每格内部 8x8 采样，输出 R/G/B 各 1 位 + 亮度方差档 1 位 = 64 个十六进制字符。
//    （1.8.192 只有 RGB 三位共 48 字符，白底页面每格均值都接近 255，指纹退化成全 7、翻页判不出来，
//      1.8.193 起加方差维。实测：同一页重复采样差异 0.22%，翻一屏差异 35%，信噪比够用。）
//  差异口径：逐位绝对差求和 / 满量程（n*7），得 0..100。
//    0..2   两次采样基本一致（静止画面）
//    3..10  轻微变化（时钟跳秒、状态栏刷新）
//    >15    页面明显换了

#import "SiriBridge.h"
#include <stdio.h>
#include <string.h>
#include <stdlib.h>
#include <unistd.h>
#include <time.h>
#include <pthread.h>
#include <sys/types.h>
#include <sys/sysctl.h>
#include <sys/param.h>

#define PG_CMD_FILE  SB_HOME_DIR "/screen.cmd"
#define PG_SIG_FILE  SB_HOME_DIR "/sig.txt"

// 同一条 screen.cmd 只有一行会被处理，两个采样并发会互相吃掉命令，所以这里串行化。
static pthread_mutex_t g_pgLock = PTHREAD_MUTEX_INITIALIZER;

static long pgNowMs(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return ts.tv_sec * 1000L + ts.tv_nsec / 1000000L;
}

// 前台 bundleId。
//
// 1.8.193 及以前这里走 SBApplicationController.frontmostApplication —— 实测该类根本没有这个方法
// （1.9.0 在设备上列过方法表：59 个方法里没有 frontmostApplication，SBWorkspace 也没有），
// 所以 respondsToSelector 永远返回 NO，SBPageFront 恒为 "(unknown)"，open_app 的条件等待等于空转。
//
// 现在的走法（全部在 iOS 17 真机上验证过）：
//   1) UIApplication.sharedApplication 上确实有 _hasForegroundAppWithPID:（SpringBoard 专用）
//   2) SBApplicationController 上有 applicationWithPid:
//   3) SBApplication 自己没有 pid（父类直接是 NSObject），所以 pid 从 sysctl 进程表里来
// 三者一拼就是：遍历进程 → 谁被 SB 认作前台 → applicationWithPid: → bundleIdentifier。
// 仍只使用 sel_registerName，不引入任何编译期 ObjC 常量。
static const char *pgFrontRaw(void) {
    static char out[128];
    static int dbg = 0;
    out[0] = 0;

    id sb = ((id (*)(id, SEL))objc_msgSend)((id)objc_getClass("UIApplication"),
                                            sel_registerName("sharedApplication"));
    id ac = ((id (*)(id, SEL))objc_msgSend)((id)objc_getClass("SBApplicationController"),
                                            sel_registerName("sharedInstance"));
    int log = (dbg < 8);
    if (log) SBLogSync("PG front A sb=%p ac=%p", (void *)sb, (void *)ac);
    if (!sb || !ac) { dbg++; return out; }

    SEL rs  = sel_registerName("respondsToSelector:");
    SEL hfg = sel_registerName("_hasForegroundAppWithPID:");
    SEL awp = sel_registerName("applicationWithPid:");
    BOOL hOk = ((BOOL (*)(id, SEL, SEL))objc_msgSend)(sb, rs, hfg);
    BOOL aOk = ((BOOL (*)(id, SEL, SEL))objc_msgSend)(ac, rs, awp);
    if (log) SBLogSync("PG front B hfg=%d awp=%d", (int)hOk, (int)aOk);
    if (!hOk || !aOk) { dbg++; return out; }

    int mib[4] = { CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0 };
    size_t sz = 0;
    int r1 = sysctl(mib, 4, NULL, &sz, NULL, 0);
    if (log) SBLogSync("PG front C r1=%d sz=%zu kp=%zu", r1, sz, sizeof(struct kinfo_proc));
    if (r1 != 0 || sz == 0) { dbg++; return out; }
    sz += sizeof(struct kinfo_proc) * 8;           // 进程表在两次调用之间会变长
    struct kinfo_proc *kp = (struct kinfo_proc *)malloc(sz);
    if (!kp) { dbg++; return out; }
    int r2 = sysctl(mib, 4, kp, &sz, NULL, 0);
    int n = (int)(sz / sizeof(struct kinfo_proc));
    if (log) SBLogSync("PG front D r2=%d n=%d", r2, n);
    if (r2 != 0) { free(kp); dbg++; return out; }

    for (int i = 0; i < n; i++) {
        int pid = kp[i].kp_proc.p_pid;
        if (pid <= 0) continue;
        if (!((BOOL (*)(id, SEL, int))objc_msgSend)(sb, hfg, pid)) continue;
        id app = ((id (*)(id, SEL, int))objc_msgSend)(ac, awp, pid);
        if (!app) continue;                         // 前台是 SpringBoard 自己（桌面）时这里为空
        id bid = ((id (*)(id, SEL))objc_msgSend)(app, sel_registerName("bundleIdentifier"));
        if (!bid) continue;
        SEL u8 = sel_registerName("UTF8String");
        if (!((BOOL (*)(id, SEL, SEL))objc_msgSend)(bid, rs, u8)) continue;
        const char *c = ((const char *(*)(id, SEL))objc_msgSend)(bid, u8);
        if (c && *c) {
            snprintf(out, sizeof out, "%s", c);
            if (log) SBLogSync("PG front E pid=%d bid=%s", pid, out);
            break;
        }
    }
    free(kp);
    if (log) { if (!out[0]) SBLogSync("PG front F miss"); dbg++; }
    return out;
}

const char *SBPageFront(void) {
    const char *f = pgFrontRaw();
    return f[0] ? f : "(unknown)";
}

// 采一次指纹（纯 hex，不含前台 App）。0=失败。
int SBPageSigRaw(char *out, int sz) {
    if (!out || sz < 50) return 0;
    out[0] = 0;

    pthread_mutex_lock(&g_pgLock);

    unlink(PG_SIG_FILE);
    FILE *cf = fopen(PG_CMD_FILE, "w");
    if (!cf) {
        pthread_mutex_unlock(&g_pgLock);
        SBLogSync("PG cmd write fail");
        return 0;
    }
    fputs("sig\n", cf);
    fclose(cf);

    // sc 线程 30ms 一跳、每 10 跳轮询一次，正常情况下 300ms 内出结果；
    // 渲染链本身约 100~300ms，留到 1.6 秒足够，超时就是真的坏了。
    long t0 = pgNowMs();
    int ok = 0;
    while (pgNowMs() - t0 < 1600) {
        FILE *sf = fopen(PG_SIG_FILE, "r");
        if (sf) {
            char line[112];
            line[0] = 0;
            if (fgets(line, sizeof line, sf)) {
                char *sp = strchr(line, ' ');
                if (sp) *sp = 0;
                if (strlen(line) >= 48) {
                    snprintf(out, (size_t)sz, "%s", line);
                    ok = 1;
                }
            }
            fclose(sf);
            if (ok) break;
        }
        usleep(40 * 1000);
    }

    pthread_mutex_unlock(&g_pgLock);
    if (!ok) SBLogSync("PG sig timeout %ldms", pgNowMs() - t0);
    return ok;
}

// 完整页面签名：前台 bundleId + '#' + 指纹。用于宏绑定起始页、动作前后比对。
int SBPageSig(char *out, int sz) {
    if (!out || sz < 8) return 0;
    out[0] = 0;
    char sig[80];
    if (!SBPageSigRaw(sig, (int)sizeof sig)) return 0;
    const char *f = pgFrontRaw();
    snprintf(out, (size_t)sz, "%s#%s", f[0] ? f : "?", sig);
    return 1;
}

static int pgHexVal(char c) {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    if (c >= 'A' && c <= 'F') return c - 'A' + 10;
    return -1;
}

// 差异 0..100。只比 '#' 之后的指纹部分；入参可以是纯 hex 也可以是完整签名。
// 1.9.1：指纹从 48 位变 64 位（每格多了一个方差位）。这里按两份里较短的长度逐字符比，
// 满量程按实际长度算，所以 48 和 64 两种格式都能出数，不会因为格式不同就直接判 100。
int SBPageDiff(const char *a, const char *b) {
    if (!a || !b) return 100;
    const char *sa = strchr(a, '#');
    const char *sb = strchr(b, '#');
    sa = sa ? sa + 1 : a;
    sb = sb ? sb + 1 : b;
    size_t la = strlen(sa), lb = strlen(sb);
    if (la < 48 || lb < 48) return 100;
    int n = (int)(la < lb ? la : lb);
    if (n > 64) n = 64;

    int sum = 0;
    for (int i = 0; i < n; i++) {
        int va = pgHexVal(sa[i]);
        int vb = pgHexVal(sb[i]);
        if (va < 0 || vb < 0) return 100;
        int d = va - vb;
        sum += (d < 0 ? -d : d);
    }
    return sum * 100 / (n * 7);
}

// 等前台变成目标 App。返回 1=到了，0=超时。
// 这是 open_app 重试的正确姿势：不猜"1.2 秒够不够"，等事件。
int SBWaitFront(const char *bid, int timeoutMs) {
    if (!bid || !*bid) return 0;
    long t0 = pgNowMs();
    for (;;) {
        const char *f = pgFrontRaw();
        if (f[0] && !strcmp(f, bid)) return 1;
        if (pgNowMs() - t0 >= timeoutMs) return 0;
        usleep(80 * 1000);
    }
}

// 等画面稳定：相邻两次采样差异 <= tol 即返回 1。
// tol 建议 2（静止）或 6（允许时钟/状态栏跳动）。
int SBWaitStable(int tol, int timeoutMs, char *lastSig, int sigSz) {
    long t0 = pgNowMs();
    char prev[80] = "";
    char cur[80] = "";
    int have = 0;

    while (pgNowMs() - t0 < timeoutMs) {
        if (!SBPageSigRaw(cur, (int)sizeof cur)) {
            usleep(120 * 1000);
            continue;
        }
        if (have) {
            int d = SBPageDiff(prev, cur);
            snprintf(prev, sizeof prev, "%s", cur);
            if (d <= tol) {
                if (lastSig && sigSz > 0) snprintf(lastSig, (size_t)sigSz, "%s", cur);
                return 1;
            }
        } else {
            snprintf(prev, sizeof prev, "%s", cur);
            have = 1;
        }
        usleep(200 * 1000);
    }

    if (lastSig && sigSz > 0) snprintf(lastSig, (size_t)sigSz, "%s", prev);
    SBLogSync("PG stable timeout %dms tol=%d", timeoutMs, tol);
    return 0;
}

// 一段动作执行前后的页面变化量，直接可以当"这一步有没有生效"的判据。
// 1 = 变化明显（生效了），0 = 几乎没变（没生效 / 点空了）。
int SBActChanged(const char *before, const char *after, int tol) {
    int d = SBPageDiff(before, after);
    SBLogSync("PG act diff=%d tol=%d", d, tol);
    return d > tol;
}