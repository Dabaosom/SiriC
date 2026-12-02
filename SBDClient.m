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
#import <UIKit/UIKit.h>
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
#include <notify.h>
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

    const char *hello = "{\"op\":\"hello\",\"role\":\"sb\",\"ver\":\"1.8.170\"}\n";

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

// ---------------- 0.5.1：系统事件监听（解锁 / Wi-Fi，纯轮询）----------------
//
// 0.5.0 的教训：这里原来在主线程调 CFNotificationCenterAddObserver 注册 Darwin 通知，
// 直接把 SpringBoard 主线程卡死 —— 桌面画得出来、触摸不响应，sb.log 停在
// "SBD executor thread up"，后面一行都没有，只能重装回 1.8.168 才恢复。
// 现在：主线程只起一条线程，别的什么都不做；注册/读取/上报全在线程内，且不再用
// CFNotificationCenter。
//
// 解锁判定优先读 notifyd 的状态槽（SpringBoard 自己 notify_set_state 过的
// com.apple.springboard.lockstate），纯 C、不碰私有类；读不到才回退 SBLockScreenManager，
// 回退也在后台线程里，最坏只卡这一条线程，不影响界面。
// Wi-Fi 用 getifaddrs 看 en0 有没有 IPv4，零系统依赖。

static volatile int g_evtRun = 0;
static int g_lockToken = -1;
static int g_lockTokenTried = 0;

static int sbdLockedNow(void) {
    if (!g_lockTokenTried) {
        g_lockTokenTried = 1;
        int t = 0;
        if (notify_register_check("com.apple.springboard.lockstate", &t) == NOTIFY_STATUS_OK) {
            g_lockToken = t;
            sbdMark("evt: notify token ok");
        } else {
            sbdMark("evt: notify token fail, fallback to class");
        }
    }
    if (g_lockToken >= 0) {
        uint64_t st = 0;
        if (notify_get_state(g_lockToken, &st) == NOTIFY_STATUS_OK) return st ? 1 : 0;
    }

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

// ---------- 统一事件采样（1.8.180）----------
// 事件从「锁屏一路、Wi-Fi 一路」改成「一条线程一次读全」。
// 事件多了以后每类各开一个循环会重复读状态、也难保证顺序，这里统一采样再逐个比对变化。
// 全部只读，不注册任何系统回调（0.5.0 就是死在往主线程注册上）。

static void sbdEmit2(const char *name, const char *app, int pct);

// 屏幕是否被熄灭。锁屏之外还有「亮屏但已 blank」的状态，单独用这条通知判断。
static int sbdScreenBlank(void) {
    static int tok = -2;
    if (tok == -2) {
        int t = 0;
        tok = (notify_register_check("com.apple.springboard.hasBlankedScreen", &t) == NOTIFY_STATUS_OK) ? t : -1;
    }
    if (tok >= 0) {
        uint64_t st = 0;
        if (notify_get_state(tok, &st) == NOTIFY_STATUS_OK) return st ? 1 : 0;
    }
    return -1;
}

// 电池：UIDevice 只能在主线程碰，这里主线程读、缓存给采样线程看
static volatile int g_batPct = -1;
static volatile int g_batChg = -1;

static void sbdReadBatteryMain(void) {
    UIDevice *d = [UIDevice currentDevice];
    if (!d.batteryMonitoringEnabled) d.batteryMonitoringEnabled = YES;
    float lv = d.batteryLevel;
    g_batPct = (lv < 0.0f) ? -1 : (int)(lv * 100.0f + 0.5f);
    UIDeviceBatteryState s = d.batteryState;
    g_batChg = (s == UIDeviceBatteryStateCharging || s == UIDeviceBatteryStateFull) ? 1
             : (s == UIDeviceBatteryStateUnplugged ? 0 : -1);
}

// 蓝牙总开关：SpringBoard 里本来就有 BluetoothManager 单例
static int sbdBtOn(void) {
    static id mgr = nil;
    static int tried = 0;
    if (!tried) {
        tried = 1;
        Class c = objc_getClass("BluetoothManager");
        if (c && [c respondsToSelector:sel_registerName("sharedInstance")])
            mgr = ((id (*)(id, SEL))objc_msgSend)((id)c, sel_registerName("sharedInstance"));
    }
    if (!mgr) return -1;
    SEL s = sel_registerName("enabled");
    if (![mgr respondsToSelector:s]) {
        s = sel_registerName("isEnabled");
        if (![mgr respondsToSelector:s]) return -1;
    }
    @try {
        return ((BOOL (*)(id, SEL))objc_msgSend)(mgr, s) ? 1 : 0;
    } @catch (NSException *e) {
        return -1;
    }
}

// 音频系统控制器：静音拨片与音频路由都从它读，读不到就返回 -1（当作「未知」，不触发）
static id sbdAVSysCtl(void) {
    static id inst = nil;
    static int tried = 0;
    if (!tried) {
        tried = 1;
        Class c = objc_getClass("AVSystemController");
        if (c && [c respondsToSelector:sel_registerName("sharedAVSystemController")])
            inst = ((id (*)(id, SEL))objc_msgSend)((id)c, sel_registerName("sharedAVSystemController"));
    }
    return inst;
}

static int sbdSilentOn(void) {
    id ctl = sbdAVSysCtl();
    if (!ctl) return -1;
    @try {
        id v = [ctl valueForKey:@"silentMode"];
        if ([v isKindOfClass:[NSNumber class]]) return [v boolValue] ? 1 : 0;
    } @catch (NSException *e) {}
    return -1;
}

static int sbdHeadphoneOn(void) {
    id ctl = sbdAVSysCtl();
    if (!ctl) return -1;
    @try {
        id v = [ctl valueForKey:@"audioRoute"];
        if ([v isKindOfClass:[NSString class]])
            return (([v rangeOfString:@"Headphone"].location != NSNotFound) ||
                    ([v rangeOfString:@"Headset"].location != NSNotFound)) ? 1 : 0;
    } @catch (NSException *e) {}
    return -1;
}

// 当前前台 App 的 bundle id，取不到就留空
static void sbdFrontBundle(char *out, size_t sz) {
    if (sz) out[0] = 0;
    static Class ctl = NULL;
    static int looked = 0;
    if (!looked) { looked = 1; ctl = objc_getClass("SBApplicationController"); }
    if (!ctl) return;
    id inst = ((id (*)(id, SEL))objc_msgSend)((id)ctl, sel_registerName("sharedInstance"));
    if (!inst) return;
    SEL fm = sel_registerName("frontmostApplication");
    if (![inst respondsToSelector:fm]) return;
    id app = ((id (*)(id, SEL))objc_msgSend)(inst, fm);
    if (!app) return;
    SEL bs = sel_registerName("bundleIdentifier");
    if (![app respondsToSelector:bs]) return;
    id bid = ((id (*)(id, SEL))objc_msgSend)(app, bs);
    if ([bid isKindOfClass:[NSString class]] && [bid length])
        snprintf(out, sz, "%s", [bid UTF8String]);
}


// 发事件。app 非空带上 app，pct>=0 带上电量，其余就是纯名字。
// 这里手拼 JSON：这条线程里不能碰 NSJSONSerialization（见文件头）。
static void sbdEmit2(const char *name, const char *app, int pct) {
    char req[320], out[1024];
    if (app && app[0])
        snprintf(req, sizeof req, "{\"op\":\"event\",\"name\":\"%s\",\"app\":\"%s\"}", name, app);
    else if (pct >= 0)
        snprintf(req, sizeof req, "{\"op\":\"event\",\"name\":\"%s\",\"pct\":%d}", name, pct);
    else
        snprintf(req, sizeof req, "{\"op\":\"event\",\"name\":\"%s\"}", name);
    int ok = SBDReq(req, out, (int)sizeof out, 4000);
    sbdMark("evt emit %s app=%s pct=%d ok=%d out=%.160s", name, (app && app[0]) ? app : "-", pct, ok, out);
    if (!ok) SBLogSync("SBD event %s fail", name);
}

static void sbdEmit(const char *name) { sbdEmit2(name, NULL, -1); }

// ---------- 收到 App 通知 ----------
// 通知在 SpringBoard 进程内分发，挂一个最外层的方法就能拿到。只读 bundle id，立刻返回，
// 不改通知流程；取不到类就当作没这功能，不重试到死。
static IMP g_origNotifRecv = NULL;

static NSString *sbdBundleFromNotifReq(id req) {
    if (!req) return nil;
    const char *keys[] = { "sectionIdentifier", "_sectionIdentifier", "bundleIdentifier", "sectionId" };
    for (int i = 0; i < 4; i++) {
        SEL s = sel_registerName(keys[i]);
        if (![req respondsToSelector:s]) continue;
        @try {
            id v = ((id (*)(id, SEL))objc_msgSend)(req, s);
            if ([v isKindOfClass:[NSString class]] && [v length]) return v;
        } @catch (NSException *e) {}
    }
    return nil;
}

static void sbdNotifRecv(id self, SEL _cmd, id req) {
    if (g_origNotifRecv) ((void (*)(id, SEL, id))g_origNotifRecv)(self, _cmd, req);
    @autoreleasepool {
        NSString *bid = sbdBundleFromNotifReq(req);
        if ([bid length]) sbdEmit2("notif", [bid UTF8String], -1);
    }
}

static void sbdInstallNotifHook(void) {
    static int attempts = 0, finished = 0;
    if (finished || attempts >= 20) return;
    attempts++;

    const char *classes[] = { "NCNotificationDispatcher", "SBNotificationDispatcher" };
    const char *sels[] = { "didReceiveNotificationRequest:", "_didReceiveNotificationRequest:" };
    for (int ci = 0; ci < 2 && !g_origNotifRecv; ci++) {
        Class c = objc_getClass(classes[ci]);
        if (!c) continue;
        for (int si = 0; si < 2; si++) {
            Method m = class_getInstanceMethod(c, sel_registerName(sels[si]));
            if (!m) continue;
            g_origNotifRecv = method_setImplementation(m, (IMP)sbdNotifRecv);
            sbdMark("notif hook ok %s %s", classes[ci], sels[si]);
            break;
        }
    }
    if (g_origNotifRecv) { finished = 1; return; }
    if (attempts >= 20) {
        finished = 1;
        sbdMark("notif hook: class/method not found (gave up)");
    }
}

static void *sbdEvtThread(void *p) {
    (void)p;
    int lockBad = 0, tick = 0;
    int lastLock = -1, lastWifi = -1, lastBlank = -1;
    int lastChg = -1, lastLpm = -1, lastBt = -1, lastSil = -1, lastHp = -1, lastPct = -1;
    char lastApp[128] = {0};
    sbdMark("evt: thread enter (unified sample 500ms / slow 5s)");

    while (g_evtRun) {
        sbdInstallNotifHook();   // 通知分发类可能晚于 SpringBoard 加载，前 20 轮反复试

        // 锁屏 / 解锁
        if (!lockBad) {
            int lk = sbdLockedNow();
            if (lk < 0) {
                lockBad = 1;
                sbdMark("evt: lock state unavailable, disabled");
            } else if (lastLock < 0) {
                lastLock = lk;                       // 首次只记基线，不补发
                sbdMark("evt: lock baseline=%d", lk);
            } else if (lk != lastLock) {
                lastLock = lk;
                sbdEmit(lk ? "lock" : "unlock");
            }
        }

        // Wi-Fi 连上 / 断开
        int wf = sbdWiFiUp();
        if (wf >= 0) {
            if (lastWifi < 0) {
                lastWifi = wf;
                sbdMark("evt: wifi baseline=%d", wf);
            } else if (wf != lastWifi) {
                lastWifi = wf;
                sbdEmit(wf ? "wifi_on" : "wifi_off");
            }
        }

        // 屏幕点亮 / 熄灭
        int blank = sbdScreenBlank();
        if (blank >= 0) {
            if (lastBlank < 0) lastBlank = blank;
            else if (blank != lastBlank) {
                lastBlank = blank;
                sbdEmit(blank ? "screen_off" : "screen_on");
            }
        }

        // 前台 App 进 / 出
        char cur[128] = {0};
        sbdFrontBundle(cur, sizeof cur);
        if (cur[0]) {
            if (!lastApp[0]) {
                snprintf(lastApp, sizeof lastApp, "%s", cur);
            } else if (strcmp(cur, lastApp)) {
                char old[128];
                snprintf(old, sizeof old, "%s", lastApp);
                snprintf(lastApp, sizeof lastApp, "%s", cur);
                sbdEmit2("app_leave", old, -1);
                sbdEmit2("app_enter", cur, -1);
            }
        }

        // 变化慢的一组，5 秒一次
        if ((tick % 10) == 0) {
            dispatch_async(dispatch_get_main_queue(), ^{ sbdReadBatteryMain(); });

            int chg = g_batChg;
            if (chg >= 0) {
                if (lastChg < 0) lastChg = chg;
                else if (chg != lastChg) {
                    lastChg = chg;
                    sbdEmit(chg ? "charging" : "unplug");
                }
            }

            int pct = g_batPct;
            if (pct >= 0 && pct != lastPct) {
                lastPct = pct;
                sbdEmit2("battery", NULL, pct);   // 电量只上报，阈值判断在 sbd 那边
            }

            int lpm = [[NSProcessInfo processInfo] isLowPowerModeEnabled] ? 1 : 0;
            if (lastLpm < 0) lastLpm = lpm;
            else if (lpm != lastLpm) {
                lastLpm = lpm;
                sbdEmit(lpm ? "lowpower_on" : "lowpower_off");
            }

            int bt = sbdBtOn();
            if (bt >= 0) {
                if (lastBt < 0) lastBt = bt;
                else if (bt != lastBt) { lastBt = bt; sbdEmit(bt ? "bt_on" : "bt_off"); }
            }

            int sil = sbdSilentOn();
            if (sil >= 0) {
                if (lastSil < 0) lastSil = sil;
                else if (sil != lastSil) { lastSil = sil; sbdEmit(sil ? "silent_on" : "silent_off"); }
            }

            int hp = sbdHeadphoneOn();
            if (hp >= 0) {
                if (lastHp < 0) lastHp = hp;
                else if (hp != lastHp) { lastHp = hp; sbdEmit(hp ? "headphone_in" : "headphone_out"); }
            }

            tick = 0;
        }
        tick++;
        usleep(500000);
    }
    sbdMark("evt: thread exit");
    return NULL;
}

void SBDEventsStart(void) {
    if (__sync_lock_test_and_set(&g_evtRun, 1)) return;

    // 主线程只做这一件事：起线程。任何系统注册都不要往前挪，0.5.0 就是死在这里。
    pthread_t th;
    pthread_attr_t at;
    pthread_attr_init(&at);
    pthread_attr_setdetachstate(&at, PTHREAD_CREATE_DETACHED);
    int rc = pthread_create(&th, &at, sbdEvtThread, NULL);
    pthread_attr_destroy(&at);
    if (rc != 0) {
        g_evtRun = 0;
        SBLogSync("SBD events thread fail rc=%d", rc);
    } else {
        SBLogSync("SBD events up (poll unlock/wifi)");
    }
}

void SBDEventsStop(void) {
    g_evtRun = 0;
}
