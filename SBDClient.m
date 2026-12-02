//
//  SBDClient.m —— SpringBoard 侧与独立进程 sbd 的通信
//
//  Phase A：一次性握手（SBDPing）。
//  Phase C：常驻 executor。SpringBoard 连上 sbd 后发 hello 注册，然后一直挂着读指令；
//           daemon 触发任务时下发 {"op":"exec","id":N,"json":{...}}，这里交给 SBUiExec
//           执行（点击/输入/开 App/看元素都在这个入口里），执行完把结果回过去。
//
//  1.8.168：工作线程里不再调用 NSJSONSerialization。实测在 SpringBoard 的派生子线程里
//  首次调用它会卡住（1.8.166/167 的 sbd_exec.log 停在 "loop: connected" 就没了）。
//  改成固定串发 hello、手写括号配对取 json、手写拼 execres —— 这条线程只碰裸字符串。
//

#import "SiriBridge.h"
#include <sys/socket.h>
#include <sys/un.h>
#include <sys/time.h>
#include <unistd.h>
#include <string.h>
#include <errno.h>
#include <pthread.h>
#include <stdio.h>
#include <stdarg.h>
#include <stdlib.h>
#include <ifaddrs.h>
#include <net/if.h>
#include <netinet/in.h>
#include <CoreFoundation/CoreFoundation.h>
#import <objc/runtime.h>
#import <objc/message.h>

#define SBD_SOCK_PATH "/var/mobile/Library/SiriBridge/sbd.sock"
#define SBD_EXECLOG  "/var/mobile/Library/SiriBridge/sbd_exec.log"

static volatile int g_serveRun = 0;
static int g_serveFd = -1;

static void sbdMark(const char *fmt, ...) {
    char buf[600];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(buf, sizeof buf, fmt, ap);
    va_end(ap);
    FILE *f = fopen(SBD_EXECLOG, "a");
    if (f) { fprintf(f, "%s\n", buf); fclose(f); }
}

static int sbdConnect(int timeoutMs) {
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return -1;

    struct timeval tv;
    tv.tv_sec = timeoutMs / 1000;
    tv.tv_usec = (timeoutMs % 1000) * 1000;
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof tv);

    struct sockaddr_un addr;
    memset(&addr, 0, sizeof addr);
    addr.sun_family = AF_UNIX;
    strncpy(addr.sun_path, SBD_SOCK_PATH, sizeof(addr.sun_path) - 1);

    if (connect(fd, (struct sockaddr *)&addr, sizeof addr) < 0) {
        close(fd);
        return -1;
    }
    return fd;
}

static int sbdCall(int fd, const char *req, char *out, int sz) {
    if (fd < 0 || !req || !out || sz <= 1) return 0;
    size_t len = strlen(req);
    if (write(fd, req, len) != (ssize_t)len) return 0;
    const char nl = '\n';
    if (write(fd, &nl, 1) != 1) return 0;

    int n = 0;
    char c;
    while (n < sz - 1) {
        ssize_t r = read(fd, &c, 1);
        if (r <= 0) break;
        if (c == '\n') break;
        out[n++] = c;
    }
    out[n] = 0;
    return n > 0;
}

// 返回 1 表示拿到 pong，out 里是完整 JSON
int SBDPing(char *out, int sz) {
    if (!out || sz <= 1) return 0;
    out[0] = 0;
    int fd = sbdConnect(1500);
    if (fd < 0) return 0;
    int ok = sbdCall(fd, "{\"op\":\"ping\"}", out, sz);
    close(fd);
    return ok;
}

// ---------------- 0.5.0：通用短连接请求 ----------------
//
// 任务增删改走这里：新开一条连接、发一行、读一行、关掉。
// 不复用常驻 executor 连接 —— 那条是从 daemon 往下推 exec 的单向通道，
// 混着发业务请求会让 execres 和请求回包抢同一个读端。
int SBDReq(const char *json, char *out, int sz, int timeoutMs) {
    if (!json || !out || sz <= 1) return 0;
    out[0] = 0;
    int fd = sbdConnect(timeoutMs > 0 ? timeoutMs : 3000);
    if (fd < 0) { sbdMark("req: connect fail errno=%d", errno); return 0; }
    int ok = sbdCall(fd, json, out, sz);
    close(fd);
    return ok;
}

// ---------------- Phase C：常驻 executor ----------------

static int sbdWrRaw(int fd, const char *s, size_t n) {
    const char *p = s;
    size_t left = n;
    while (left > 0) {
        ssize_t w = write(fd, p, left);
        if (w < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        if (w == 0) return -1;
        p += w;
        left -= (size_t)w;
    }
    return 0;
}

// 从一行 JSON 里取 "key": 后面的整数
static int sbdPickInt(const char *line, const char *key, int defv) {
    const char *p = strstr(line, key);
    if (!p) return defv;
    p += strlen(key);
    while (*p == ' ' || *p == '\t') p++;
    if (*p == '"') p++;
    return atoi(p);
}

// 从一行 JSON 里取 "key": 后面的整个对象（括号配对，跳过字符串内的括号）
static int sbdPickObj(const char *line, const char *key, char *out, int sz) {
    if (!line || !key || !out || sz <= 1) return 0;
    out[0] = 0;
    const char *p = strstr(line, key);
    if (!p) return 0;
    p += strlen(key);
    while (*p == ' ' || *p == '\t') p++;
    if (*p != '{') {
        if (*p == '"') {                       // 也可能是字符串形式的 action 原文
            p++;
            int n = 0;
            while (*p && *p != '"' && n < sz - 1) {
                if (*p == '\\' && p[1]) p++;   // 简单反转义
                out[n++] = *p++;
            }
            out[n] = 0;
            return n > 0;
        }
        return 0;
    }
    int depth = 0, n = 0, inStr = 0;
    while (*p && n < sz - 2) {
        char c = *p;
        if (inStr) {
            if (c == '\\' && p[1]) { out[n++] = c; p++; out[n++] = *p; p++; continue; }
            if (c == '"') inStr = 0;
            out[n++] = c;
            p++;
            continue;
        }
        if (c == '"') { inStr = 1; out[n++] = c; p++; continue; }
        if (c == '{') depth++;
        else if (c == '}') {
            depth--;
            out[n++] = c;
            p++;
            if (depth == 0) { out[n] = 0; return 1; }
            continue;
        }
        out[n++] = c;
        p++;
    }
    out[n] = 0;
    return 0;
}

static void sbdRunExec(int fd, const char *line) {
    int rid = sbdPickInt(line, "\"id\":", 0);
    static char sub[8000];
    if (!sbdPickObj(line, "\"json\":", sub, (int)sizeof sub) || !sub[0]) {
        char r[256];
        int n = snprintf(r, sizeof r,
                         "{\"op\":\"execres\",\"id\":%d,\"rc\":-3,\"out\":{\"ok\":0,\"err\":\"bad-json\"}}\n", rid);
        sbdWrRaw(fd, r, (size_t)n);
        return;
    }

    static char out[8192];
    out[0] = 0;
    int rc = -1;
    @autoreleasepool {
        @try {
            rc = SBUiExec(sub, out, (int)sizeof out);
        } @catch (NSException *e) {
            snprintf(out, sizeof out, "{\"ok\":0,\"err\":\"exception\"}");
            rc = -9;
        }
    }
    sbdMark("exec id=%d rc=%d out=%.400s", rid, rc, out);

    static char buf[9216];
    // SBUiExec 的 out 本身就是 JSON，直接内联，省一层转义
    int n = snprintf(buf, sizeof buf, "{\"op\":\"execres\",\"id\":%d,\"rc\":%d,\"out\":%s}\n",
                     rid, rc, (out[0] == '{' || out[0] == '[') ? out : "\"\"");
    if (n > 0) sbdWrRaw(fd, buf, (size_t)n);
}

static void sbdServeLoop(void) {
    static char line[16384];
    static char buf[4096];

    const char *hello = "{\"op\":\"hello\",\"role\":\"sb\",\"ver\":\"1.8.168\"}\n";

    while (g_serveRun) {
        int fd = sbdConnect(2000);
        if (fd < 0) {
            sbdMark("loop: connect fail errno=%d", errno);
            sleep(3);
            continue;
        }
        // 常驻连接：读不设超时，空闲不占 CPU
        struct timeval tv;
        tv.tv_sec = 0;
        tv.tv_usec = 0;
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
        tv.tv_sec = 5;
        tv.tv_usec = 0;
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof tv);

        g_serveFd = fd;
        sbdWrRaw(fd, hello, strlen(hello));
        sbdMark("loop: hello sent fd=%d", fd);

        size_t len = 0;
        for (;;) {
            ssize_t nr = read(fd, buf, sizeof buf);
            if (nr <= 0) { sbdMark("loop: read end n=%ld errno=%d", (long)nr, errno); break; }
            for (ssize_t i = 0; i < nr; i++) {
                char c = buf[i];
                if (c == '\n') {
                    line[len] = 0;
                    if (len > 0 && strstr(line, "\"op\":\"exec\"")) {
                        sbdRunExec(fd, line);
                    }
                    len = 0;
                    continue;
                }
                if (len < sizeof line - 1) line[len++] = c;
                else len = 0;
            }
        }

        close(fd);
        g_serveFd = -1;
        sbdMark("loop: lost, retry in 3s");
        sleep(3);
    }
}

static void *sbdServeThread(void *p) {
    (void)p;
    sbdMark("thread: enter");
    sbdServeLoop();
    return NULL;
}

void SBDServeStart(void) {
    if (__sync_lock_test_and_set(&g_serveRun, 1)) return;   // 已经在跑
    pthread_t th;
    pthread_attr_t at;
    pthread_attr_init(&at);
    pthread_attr_setdetachstate(&at, PTHREAD_CREATE_DETACHED);
    if (pthread_create(&th, &at, sbdServeThread, NULL) != 0) {
        g_serveRun = 0;
        sbdMark("start: pthread fail");
        SBLogSync("SBD executor thread fail");
    } else {
        sbdMark("start: pthread ok");
        SBLogSync("SBD executor thread up");
    }
    pthread_attr_destroy(&at);
}

void SBDServeStop(void) {
    g_serveRun = 0;
    if (g_serveFd >= 0) shutdown(g_serveFd, SHUT_RDWR);
}

// ---------------- 0.5.0：系统事件监听（解锁 / Wi-Fi）----------------
//
// 只做「状态变化才上报」：连上事件只发一次，不会每 300ms 刷屏。
// Darwin 通知回调里绝不做重活（它在系统的 notify 线程上），只置位；
// 真正的判断放在自己的线程里，读状态 -> 比较 -> 发一行给 daemon。

static volatile int g_evtRun = 0;
static volatile int g_evtLockDirty = 0;
static volatile int g_evtNetDirty = 0;

static void sbdNotifyCB(CFNotificationCenterRef c, void *obs, CFStringRef name,
                        const void *obj, CFDictionaryRef info) {
    (void)c; (void)obs; (void)obj; (void)info;
    if (!name) return;
    if (CFStringFind(name, CFSTR("lockstate"), 0).location != kCFNotFound) g_evtLockDirty = 1;
    else g_evtNetDirty = 1;
}

// SpringBoard 内部的锁屏判定：SBLockScreenManager 的 isUILocked。
// 取不到（未来系统改名）就返回 -1，调用方据此关掉解锁事件，绝不靠猜。
static int sbdLockedNow(void) {
    static Class mgrCls = NULL;
    static int looked = 0;
    if (!looked) { looked = 1; mgrCls = objc_getClass("SBLockScreenManager"); }
    if (!mgrCls) return -1;
    id inst = ((id (*)(id, SEL))objc_msgSend)((id)mgrCls, sel_registerName("sharedInstance"));
    if (!inst) return -1;
    SEL s = sel_registerName("isUILocked");
    if (![inst respondsToSelector:s]) return -1;
    return ((BOOL (*)(id, SEL))objc_msgSend)(inst, s) ? 1 : 0;
}

// en0 上是 IPv4 地址且接口 UP = 已连上 Wi-Fi。用 getifaddrs，不碰私有 API。
static int sbdWiFiUp(void) {
    struct ifaddrs *ifa = NULL;
    int up = 0;
    if (getifaddrs(&ifa) != 0) return -1;
    for (struct ifaddrs *p = ifa; p; p = p->ifa_next) {
        if (!p->ifa_name || strcmp(p->ifa_name, "en0")) continue;
        if (!(p->ifa_flags & IFF_UP)) continue;
        if (p->ifa_addr && p->ifa_addr->sa_family == AF_INET) { up = 1; break; }
    }
    freeifaddrs(ifa);
    return up;
}

static void sbdEmit(const char *name) {
    char req[160], out[1024];
    snprintf(req, sizeof req, "{\"op\":\"event\",\"name\":\"%s\"}", name);
    int ok = SBDReq(req, out, (int)sizeof out, 4000);
    sbdMark("evt emit %s ok=%d out=%.200s", name, ok, out);
    if (!ok) SBLogSync("SBD event %s fail", name);
}

static void *sbdEvtThread(void *p) {
    (void)p;
    int lastLock = -1, lastWifi = -1;
    sbdMark("evt: thread enter");
    while (g_evtRun) {
        if (g_evtLockDirty) {
            g_evtLockDirty = 0;
            int lk = sbdLockedNow();
            if (lk < 0) {
                sbdMark("evt: lock state unavailable, disable");
                g_evtLockDirty = 0;
            } else if (lastLock < 0) {
                lastLock = lk;                       // 首次只记基线，不补发
                sbdMark("evt: lock baseline=%d", lk);
            } else if (lk != lastLock) {
                lastLock = lk;
                sbdEmit(lk ? "lock" : "unlock");
            }
        }
        if (g_evtNetDirty) {
            g_evtNetDirty = 0;
            int wf = sbdWiFiUp();
            if (wf < 0) {
                sbdMark("evt: wifi probe fail");
            } else if (lastWifi < 0) {
                lastWifi = wf;
                sbdMark("evt: wifi baseline=%d", wf);
            } else if (wf != lastWifi) {
                lastWifi = wf;
                sbdEmit(wf ? "wifi_on" : "wifi_off");
            }
        }
        usleep(300000);
    }
    sbdMark("evt: thread exit");
    return NULL;
}

void SBDEventsStart(void) {
    if (__sync_lock_test_and_set(&g_evtRun, 1)) return;

    CFNotificationCenterRef dc = CFNotificationCenterGetDarwinNotifyCenter();
    if (dc) {
        CFNotificationCenterAddObserver(dc, NULL, sbdNotifyCB,
            CFSTR("com.apple.springboard.lockstate"), NULL,
            CFNotificationSuspensionBehaviorDeliverImmediately);
        CFNotificationCenterAddObserver(dc, NULL, sbdNotifyCB,
            CFSTR("com.apple.system.config.network_change"), NULL,
            CFNotificationSuspensionBehaviorDeliverImmediately);
    } else {
        sbdMark("evt: no darwin center");
    }

    pthread_t th;
    pthread_attr_t at;
    pthread_attr_init(&at);
    pthread_attr_setdetachstate(&at, PTHREAD_CREATE_DETACHED);
    if (pthread_create(&th, &at, sbdEvtThread, NULL) != 0) {
        g_evtRun = 0;
        sbdMark("evt: pthread fail");
        SBLogSync("SBD events thread fail");
    } else {
        sbdMark("evt: started");
        SBLogSync("SBD events up (unlock / wifi)");
    }
    pthread_attr_destroy(&at);
}

void SBDEventsStop(void) {
    g_evtRun = 0;
}
