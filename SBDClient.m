//
//  SBDClient.m —— SpringBoard 侧与独立进程 sbd 的通信
//
//  Phase A：一次性握手（SBDPing）。
//  Phase C：常驻 executor。SpringBoard 连上 sbd 后发 hello 注册，然后一直挂着读指令；
//           daemon 触发任务时下发 {"op":"exec","id":N,"json":{...}}，这里把它交给
//           SBUiExec 执行（点击/输入/开 App/看屏幕都在这个入口里），执行完把结果回过去。
//           指令本身由 daemon 决定，SpringBoard 不解释任务语义。
//           连接断了就 3 秒后重连，不依赖 launchd 之外的东西。
//
//  为什么不做成 daemon 起端口、SB 连进来反问：
//    只有一条连接、一问一答，daemon 侧用 id 对齐即可，不需要两套监听。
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

#define SBD_SOCK_PATH "/var/mobile/Library/SiriBridge/sbd.sock"

static volatile int g_serveRun = 0;
static int g_serveFd = -1;

// Phase C 诊断：绕开 SBLogSync（它在工作线程里行为未知），直接 fopen 追加
static void sbdMark(const char *fmt, ...) {
    char buf[512];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(buf, sizeof buf, fmt, ap);
    va_end(ap);
    FILE *f = fopen("/var/mobile/Library/SiriBridge/sbd_exec.log", "a");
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

// ---------------- Phase C：常驻 executor ----------------

static void sbdWrObj(int fd, id obj) {
    if (fd < 0 || !obj) return;
    NSData *d = [NSJSONSerialization dataWithJSONObject:obj options:0 error:NULL];
    if (!d || d.length == 0) return;
    NSMutableData *m = [d mutableCopy];
    uint8_t nl = '\n';
    [m appendBytes:&nl length:1];

    const uint8_t *p = (const uint8_t *)m.bytes;
    size_t left = m.length;
    while (left > 0) {
        ssize_t n = write(fd, p, left);
        if (n < 0) {
            if (errno == EINTR) continue;
            break;
        }
        if (n == 0) break;
        p += n;
        left -= (size_t)n;
    }
}

// 把 SBUiExec 的结果原样当字符串回给 daemon（能解析成对象就嵌对象，省一层转义）
static id sbdPackOut(const char *out) {
    if (!out || !*out) return @"";
    NSData *d = [NSData dataWithBytes:out length:strlen(out)];
    id obj = [NSJSONSerialization JSONObjectWithData:d options:0 error:NULL];
    if (obj) return obj;
    return [NSString stringWithUTF8String:out] ?: @"";
}

static void sbdRunExec(int fd, NSDictionary *req) {
    int rid = [req[@"id"] intValue];
    id sub = req[@"json"];
    char out[8192];
    out[0] = 0;

    if (![sub isKindOfClass:[NSDictionary class]] && ![sub isKindOfClass:[NSString class]]) {
        sbdWrObj(fd, @{ @"op": @"execres", @"id": @(rid), @"rc": @(-3),
                        @"out": @{ @"ok": @0, @"err": @"bad-json" } });
        return;
    }

    NSString *js = nil;
    if ([sub isKindOfClass:[NSString class]]) {
        js = (NSString *)sub;
    } else {
        NSData *d = [NSJSONSerialization dataWithJSONObject:sub options:0 error:NULL];
        js = d ? [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] : nil;
    }
    if (js.length == 0) {
        sbdWrObj(fd, @{ @"op": @"execres", @"id": @(rid), @"rc": @(-3),
                        @"out": @{ @"ok": @0, @"err": @"empty-json" } });
        return;
    }

    int rc = -1;
    @try {
        rc = SBUiExec(js.UTF8String, out, (int)sizeof out);
    } @catch (NSException *e) {
        snprintf(out, sizeof out, "{\"ok\":0,\"err\":\"exception\"}");
        rc = -9;
    }

    @autoreleasepool {
        sbdMark("exec id=%d rc=%d out=%.400s", rid, rc, out);
        sbdWrObj(fd, @{ @"op": @"execres", @"id": @(rid), @"rc": @(rc),
                        @"out": sbdPackOut(out) });
    }
}

static void sbdServeLoop(void) {
    char line[16384];
    char buf[4096];
    size_t len = 0;

    while (g_serveRun) {
        sbdMark("loop: connecting run=%d", g_serveRun);
        int fd = sbdConnect(2000);
        if (fd < 0) {
            sbdMark("loop: connect fail errno=%d", errno);
            sleep(3);
            continue;
        }
        sbdMark("loop: connected fd=%d", fd);
        // 常驻连接：读不设超时，空闲时不占 CPU
        struct timeval tv;
        tv.tv_sec = 0;
        tv.tv_usec = 0;
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
        tv.tv_sec = 5;
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof tv);

        g_serveFd = fd;
        sbdWrObj(fd, @{ @"op": @"hello", @"role": @"sb", @"ver": @"1.8.167" });
        sbdMark("loop: hello sent fd=%d", fd);
        

        len = 0;
        for (;;) {
            ssize_t n = read(fd, buf, sizeof buf);
            if (n <= 0) { sbdMark("loop: read end n=%ld errno=%d", (long)n, errno); break; }
            sbdMark("loop: read %ld bytes", (long)n);
            for (ssize_t i = 0; i < n; i++) {
                char c = buf[i];
                if (c == '\n') {
                    line[len] = 0;
                    if (len > 0) {
                        @autoreleasepool {
                            NSData *d = [NSData dataWithBytes:line length:len];
                            id obj = [NSJSONSerialization JSONObjectWithData:d options:0 error:NULL];
                            if ([obj isKindOfClass:[NSDictionary class]]) {
                                NSDictionary *req = (NSDictionary *)obj;
                                NSString *op = req[@"op"];
                                if ([op isEqualToString:@"exec"]) {
                                    sbdRunExec(fd, req);
                                } else if ([op isEqualToString:@"say"]) {
                                    NSString *t = req[@"text"];
                                    if ([t isKindOfClass:[NSString class]] && t.length) {
                                        SBTTSSpeak(t.UTF8String);
                                        sbdWrObj(fd, @{ @"op": @"sayres", @"id": req[@"id"] ?: @0 });
                                    }
                                } else if ([op isEqualToString:@"ping"]) {
                                    sbdWrObj(fd, @{ @"op": @"pong", @"ver": @"1.8.167" });
                                } else if ([op isEqualToString:@"welcome"]) {
                                    sbdMark("loop: registered %s", line);
                                }
                            }
                        }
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
    sbdServeLoop();
    return NULL;
}

void SBDServeStart(void) {
    sbdMark("start: enter");
    if (__sync_lock_test_and_set(&g_serveRun, 1)) { sbdMark("start: already"); return; }   // 已经在跑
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
