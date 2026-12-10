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
//  指纹口径：4x4 分区，每格 RGB 各 3 位，共 48 个十六进制字符。
//  差异口径：48 个字符逐位绝对差求和 / 满量程 336，得 0..100。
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

#define PG_CMD_FILE  SB_HOME_DIR "/screen.cmd"
#define PG_SIG_FILE  SB_HOME_DIR "/sig.txt"

// 同一条 screen.cmd 只有一行会被处理，两个采样并发会互相吃掉命令，所以这里串行化。
static pthread_mutex_t g_pgLock = PTHREAD_MUTEX_INITIALIZER;

static long pgNowMs(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return ts.tv_sec * 1000L + ts.tv_nsec / 1000000L;
}

// 前台 bundleId。不调 SBHidFront：SBHid.m 不在 Makefile 的编译单元里，引它会链接失败。
// 这里按同一套私有 API 自己取，且只用 sel_registerName —— 本 dylib 内禁止编译期 ObjC 常量。
static const char *pgFrontRaw(void) {
    static char out[128];
    out[0] = 0;
    Class ac = objc_getClass("SBApplicationController");
    Class ws = objc_getClass("SBWorkspace");
    SEL rs = sel_registerName("respondsToSelector:");
    id inst = nil, app = nil;

    if (ac) {
        SEL sh = sel_registerName("sharedInstance");
        if (((BOOL (*)(id, SEL, SEL))objc_msgSend)((id)ac, rs, sh))
            inst = ((id (*)(id, SEL))objc_msgSend)((id)ac, sh);
    }
    if (inst) {
        SEL fm = sel_registerName("frontmostApplication");
        if (((BOOL (*)(id, SEL, SEL))objc_msgSend)(inst, rs, fm))
            app = ((id (*)(id, SEL))objc_msgSend)(inst, fm);
    }
    if (!app && ws) {
        SEL mw = sel_registerName("mainWorkspace");
        if (((BOOL (*)(id, SEL, SEL))objc_msgSend)((id)ws, rs, mw)) {
            id w = ((id (*)(id, SEL))objc_msgSend)((id)ws, mw);
            if (w) {
                SEL fm = sel_registerName("frontmostApplication");
                if (((BOOL (*)(id, SEL, SEL))objc_msgSend)(w, rs, fm))
                    app = ((id (*)(id, SEL))objc_msgSend)(w, fm);
            }
        }
    }
    if (!app) return out;

    SEL bi = sel_registerName("bundleIdentifier");
    if (((BOOL (*)(id, SEL, SEL))objc_msgSend)(app, rs, bi)) {
        id s = ((id (*)(id, SEL))objc_msgSend)(app, bi);
        if (s) {
            SEL u8 = sel_registerName("UTF8String");
            if (((BOOL (*)(id, SEL, SEL))objc_msgSend)(s, rs, u8)) {
                const char *c = ((const char *(*)(id, SEL))objc_msgSend)(s, u8);
                if (c) snprintf(out, sizeof out, "%s", c);
            }
        }
    }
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