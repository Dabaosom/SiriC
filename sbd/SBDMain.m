//
//  SBDMain.m —— 自动化任务中心独立进程（Phase A：骨架 + socket 握手）
//
//  为什么搬出 SpringBoard：
//    1. Agent 循环 + 模型请求跑在桌面进程里会占主线程、拖慢系统；
//    2. 长任务期间 SpringBoard 一旦崩就是安全模式（1.8.158 的 SIG11 已验证）；
//    3. 自动化任务需要常驻，SpringBoard 会被系统回收，不适合做宿主。
//
//  Phase A 只做三件事：建 socket、应答 ping、应答 status。
//  不加载任何私有框架、不碰 UI、不读任务文件 —— 这一版在原理上不具备搞挂系统的能力。
//

#import <Foundation/Foundation.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <unistd.h>
#include <pthread.h>
#include <stdarg.h>
#include <time.h>
#include <string.h>
#include <errno.h>

#import "SBDJobs.h"
#include <sys/types.h>
#include <dlfcn.h>

#define SBD_HOME        "/var/mobile/Library/SiriBridge"
#define SBD_SOCK_PATH   SBD_HOME "/sbd.sock"
#define SBD_LOG_PATH    SBD_HOME "/sbd.log"
#define SBD_VER         "0.5.5"

// SBDEnv.m：sbd 侧的系统状态采样（电量/充电/低电量/蓝牙/静音/耳机）
void SBDEnvStart(void);
void SBDEnvStop(void);

// SBDOcr.m：本地 Vision OCR 搬出 SpringBoard 后在这里执行（0.5.5）
// 契约与原来的 SBAVisionOCR 一致：传 JPEG 路径 + 屏幕点尺寸，回一段 JSON。
int  SBDOcrRun(const char *jpgPath, int ptW, int ptH, int maxItems, char *json, int jsonSz);
int  SBDOcrState(void);

// 0.3.0（Phase C）：反向指令通道 —— SpringBoard 连上来发 hello 注册成 executor，
// daemon 需要执行 UI 动作时写 {"op":"exec","id":N,"json":...} 过去，等它回 execres。
// 只用一条连接、按 id 对齐，不搞双端口。
static int g_sb = -1;                       // executor 连接 fd（-1=没接上）
static int g_sbReqId = 0;                   // 已发出的请求号
static int g_sbDoneId = 0;                  // 已回来的请求号
static int g_sbRc = 0;
static char g_sbOut[8192];
static pthread_mutex_t g_sbMx = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t  g_sbCv = PTHREAD_COND_INITIALIZER;


// 0.1.1：路径不再是常量。RootHide 下 daemon 的 /var/mobile 可能落不到 SpringBoard
// 看到的那份目录上，所以启动时逐候选试探，谁可写就用谁；同时把每个失败原因打到
// stderr（launchd 的 StandardErrorPath 会收走），避免再出现「无日志 + exit 1」的黑盒。
static char g_home[256] = SBD_HOME;
static char g_sock[320] = SBD_SOCK_PATH;
static char g_log[320]  = SBD_LOG_PATH;

static void sbdSetHome(const char *p) {
    strncpy(g_home, p, sizeof(g_home) - 1);
    g_home[sizeof(g_home) - 1] = 0;
    snprintf(g_sock, sizeof g_sock, "%s/sbd.sock", g_home);
    snprintf(g_log,  sizeof g_log,  "%s/sbd.log",  g_home);
}

static time_t g_start = 0;
static volatile int g_clients = 0;
static pthread_mutex_t g_logMx = PTHREAD_MUTEX_INITIALIZER;

static void sbdLog(const char *fmt, ...) {
    char buf[2048];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(buf, sizeof buf, fmt, ap);
    va_end(ap);

    // 0.1.5：0.1.4 加 entitlements 后，进程恰好在第一次写日志时被内核挂起
    // （procinfo 显示 status = stopped，SIGCONT 无效），且连 LOGFAIL 都没打出。
    // 说明卡在 sbdLog 内部，而不是 fopen 失败。这里逐段打裸标记，定位到底哪一步。
    #define SBD_MARK(s) do { write(2, "SBD " s "\n", sizeof("SBD " s "\n") - 1); } while (0)
    SBD_MARK("t0");

    struct timeval tv;
    gettimeofday(&tv, NULL);
    SBD_MARK("t1");
    struct tm tm;
    localtime_r(&tv.tv_sec, &tm);
    SBD_MARK("t2");
    char ts[32];
    strftime(ts, sizeof ts, "%m-%d %H:%M:%S", &tm);
    SBD_MARK("t3");

    pthread_mutex_lock(&g_logMx);
    FILE *f = fopen(g_log, "a");
    if (f) SBD_MARK("t4 fopen-ok");
    else   SBD_MARK("t4 fopen-fail");
    if (f) {
        fprintf(f, "%s.%03d %s\n", ts, (int)(tv.tv_usec / 1000), buf);
        fclose(f);
        SBD_MARK("t5 wrote");
    } else {
        fprintf(stderr, "SBD LOGFAIL %s errno=%d | %s\n", g_log, errno, buf);
    }
    pthread_mutex_unlock(&g_logMx);
}

// SBDJobs.m 是独立编译单元，拿不到这里的 static sbdLog，转发一层。
void SBDJobsLog(const char *fmt, ...) {
    char b[1024];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(b, sizeof b, fmt, ap);
    va_end(ap);
    sbdLog("%s", b);
}

// SBDOcr.m 同理。
void SBDOcrLog(const char *fmt, ...) {
    char b[1024];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(b, sizeof b, fmt, ap);
    va_end(ap);
    sbdLog("%s", b);
}

// 0.1.3：直接问内核「这条路径的 file-write-create 是否被沙箱拒」。
// 返回 0 = 允许，非 0 = 拒绝，-999 = 拿不到 sandbox_check。
static int sbdSbx(const char *op, const char *path) {
    static void *chk = NULL;
    static int tried = 0;
    if (!tried) {
        tried = 1;
        void *h = dlopen("/usr/lib/system/libsystem_sandbox.dylib", RTLD_LAZY);
        if (!h) h = dlopen("/usr/lib/libsystem_sandbox.dylib", RTLD_LAZY);
        if (h) chk = dlsym(h, "sandbox_check");
        fprintf(stderr, "SBD sbx lib=%p sym=%p\n", h, chk);
    }
    if (!chk) return -999;
    int (*f)(pid_t, const char *, int, const char *) =
        (int (*)(pid_t, const char *, int, const char *))chk;
    // sandbox_filter_type: SANDBOX_FILTER_PATH = 3
    return f(getpid(), op, 3, path);
}

// 返回 0 表示 bind 成功，非 0 失败，*outErr 带 errno。
static int sbdProbeBind(const char *dir, int *outErr) {
    char sp[400];
    snprintf(sp, sizeof sp, "%s/.bindtest", dir);
    unlink(sp);
    int s = socket(AF_UNIX, SOCK_STREAM, 0);
    if (s < 0) { *outErr = errno; return -1; }
    struct sockaddr_un a;
    memset(&a, 0, sizeof a);
    a.sun_family = AF_UNIX;
    strncpy(a.sun_path, sp, sizeof(a.sun_path) - 1);
    int r = bind(s, (struct sockaddr *)&a, sizeof a);
    int e = errno;
    if (r == 0) unlink(sp);
    close(s);
    *outErr = e;
    return r;
}

static void sbdWriteLine(int fd, id obj) {
    if (!obj) return;
    NSData *d = [NSJSONSerialization dataWithJSONObject:obj options:0 error:nil];
    if (!d) return;
    NSMutableData *m = [d mutableCopy];
    const char nl = '\n';
    [m appendBytes:&nl length:1];

    const uint8_t *p = (const uint8_t *)m.bytes;
    size_t left = m.length;
    while (left > 0) {
        ssize_t n = write(fd, p, left);
        if (n <= 0) {
            if (errno == EINTR) continue;
            break;
        }
        p += n;
        left -= (size_t)n;
    }
}

// 0.5.5：原样写一行字符串。OCR 的回包本身就是一段完整的 JSON，
// 再套一层字典序列化只会多一次解析和转义，没必要。
static void sbdWriteRaw(int fd, const char *s) {
    if (!s) s = "";
    const char *p = s;
    size_t left = strlen(s);
    while (left > 0) {
        ssize_t n = write(fd, p, left);
        if (n <= 0) {
            if (errno == EINTR) continue;
            break;
        }
        p += n;
        left -= (size_t)n;
    }
    const char nl = '\n';
    write(fd, &nl, 1);
}

// ---- Phase C：反向指令（daemon → SpringBoard 执行 UI 动作）----
//
// 同步语义：一次只等一条，调用方在 jobs tick 线程里串行执行，不并发。
// 返回：>=0 = SB 回了（rc 原样：0=已执行，-3=参数问题…）
//       -1  = 超时（SB 卡住或动作太慢）
//       -2  = 没有 executor（SpringBoard 没连上/正在重启）
//       -3  = json 参数不是对象
int SBDExecReady(void) {
    int r;
    pthread_mutex_lock(&g_sbMx);
    r = (g_sb >= 0) ? 1 : 0;
    pthread_mutex_unlock(&g_sbMx);
    return r;
}

int SBDExec(const char *json, char *out, int outSz, int timeoutMs) {
    if (!json || !out || outSz <= 1) return -3;
    out[0] = 0;
    if (timeoutMs <= 0) timeoutMs = 20000;

    NSData *jd = [NSData dataWithBytes:json length:strlen(json)];
    id sub = [NSJSONSerialization JSONObjectWithData:jd options:0 error:NULL];
    if (![sub isKindOfClass:[NSDictionary class]]) {
        snprintf(out, (size_t)outSz, "{\"ok\":0,\"err\":\"bad-json\"}");
        return -3;
    }

    int rc = -2;
    pthread_mutex_lock(&g_sbMx);
    if (g_sb < 0) {
        pthread_mutex_unlock(&g_sbMx);
        snprintf(out, (size_t)outSz, "{\"ok\":0,\"err\":\"no-executor\"}");
        return -2;
    }

    int rid = ++g_sbReqId;
    sbdWriteLine(g_sb, @{ @"op": @"exec", @"id": @(rid), @"json": sub });

    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);
    ts.tv_sec  += timeoutMs / 1000;
    ts.tv_nsec += (long)(timeoutMs % 1000) * 1000000L;
    if (ts.tv_nsec >= 1000000000L) { ts.tv_sec += 1; ts.tv_nsec -= 1000000000L; }

    while (g_sbDoneId < rid && g_sb >= 0) {
        if (pthread_cond_timedwait(&g_sbCv, &g_sbMx, &ts) == ETIMEDOUT) break;
    }

    if (g_sbDoneId >= rid) {
        snprintf(out, (size_t)outSz, "%s", g_sbOut);
        rc = g_sbRc;
    } else {
        snprintf(out, (size_t)outSz, "{\"ok\":0,\"err\":\"%s\"}",
                 (g_sb < 0) ? "executor-lost" : "timeout");
        rc = (g_sb < 0) ? -2 : -1;
    }
    pthread_mutex_unlock(&g_sbMx);

    sbdLog("SBD exec done id=%d rc=%d out=%.300s", rid, rc, out);
    return rc;
}

static void sbdHandle(int fd, NSDictionary *req) {
    NSString *op = req[@"op"];
    if (![op isKindOfClass:[NSString class]] || op.length == 0) {
        sbdWriteLine(fd, @{ @"op": @"err", @"msg": @"no op" });
        return;
    }
    // ---- Phase C：SpringBoard 注册成 executor ----
    if ([op isEqualToString:@"hello"]) {
        NSString *role = req[@"role"];
        if (![role isKindOfClass:[NSString class]] || ![role isEqualToString:@"sb"]) {
            sbdWriteLine(fd, @{ @"op": @"err", @"msg": @"bad role" });
            return;
        }
        pthread_mutex_lock(&g_sbMx);
        if (g_sb >= 0 && g_sb != fd) {
            shutdown(g_sb, SHUT_RDWR);       // 旧连接作废，避免两个 executor 抢
        }
        g_sb = fd;
        g_sbDoneId = g_sbReqId;              // 清掉可能挂着的等待
        pthread_cond_broadcast(&g_sbCv);
        pthread_mutex_unlock(&g_sbMx);
        sbdLog("SBD executor up fd=%d ver=%s", fd,
               [(req[@"ver"] ?: @"?") description].UTF8String);
        sbdWriteLine(fd, @{ @"op": @"welcome",
                            @"ver": @SBD_VER,
                            @"pid": @(getpid()) });
        return;
    }
    if ([op isEqualToString:@"execres"]) {
        pthread_mutex_lock(&g_sbMx);
        int rid = [req[@"id"] intValue];
        id o = req[@"out"];
        if ([o isKindOfClass:[NSString class]]) {
            snprintf(g_sbOut, sizeof g_sbOut, "%s", ((NSString *)o).UTF8String);
        } else if (o) {
            NSData *d = [NSJSONSerialization dataWithJSONObject:o options:0 error:NULL];
            if (d) {
                NSString *s = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
                snprintf(g_sbOut, sizeof g_sbOut, "%s", s.UTF8String ?: "");
            } else {
                g_sbOut[0] = 0;
            }
        } else {
            g_sbOut[0] = 0;
        }
        g_sbRc = [req[@"rc"] intValue];
        if (rid > g_sbDoneId) g_sbDoneId = rid;
        pthread_cond_broadcast(&g_sbCv);
        pthread_mutex_unlock(&g_sbMx);
        sbdLog("SBD execres id=%d rc=%d len=%lu", rid, g_sbRc,
               (unsigned long)strlen(g_sbOut));
        return;                              // 不回执，免得两边互相等
    }

    if ([op isEqualToString:@"ping"]) {
        sbdWriteLine(fd, @{ @"op": @"pong",
                            @"ver": @SBD_VER,
                            @"pid": @(getpid()),
                            @"ts": @(time(NULL)) });
        return;
    }
    if ([op isEqualToString:@"status"]) {
        sbdWriteLine(fd, @{ @"op": @"status",
                            @"ver": @SBD_VER,
                            @"pid": @(getpid()),
                            @"uptime": @(time(NULL) - g_start),
                            @"clients": @(g_clients) });
        return;
    }
    // ---- Phase B：任务中心 ----
    if ([op isEqualToString:@"jobs"]) {
        NSArray *list = SBDJobsList() ?: @[];
        // 0.5.0：附一份精简列表。语音侧（SpringBoard 工具层）只装得下两千字节，
        // 整个定义搬过去会被截断成坏 JSON，所以单独给 id/名字/开关/下次执行/上次结果。
        NSMutableArray *brief = [NSMutableArray arrayWithCapacity:list.count];
        for (NSDictionary *j in list) {
            if (![j isKindOfClass:[NSDictionary class]]) continue;
            [brief addObject:@{
                @"id":    j[@"id"] ?: @"",
                @"name":  j[@"name"] ?: @"",
                @"on":    @([j[@"enabled"] boolValue] ? 1 : 0),
                @"next":  j[@"nextAt"] ?: @0,
                @"last":  j[@"lastStatus"] ?: @"idle",
                @"runs":  j[@"runs"] ?: @0,
            }];
        }
        sbdWriteLine(fd, @{ @"op": @"jobs",
                            @"home": [NSString stringWithUTF8String:g_home],
                            @"brief": brief,
                            @"jobs": list });
        return;
    }
    if ([op isEqualToString:@"jobfire"]) {
        NSString *jid = req[@"id"];
        int rc = SBDJobsFire(jid, @"manual");
        sbdWriteLine(fd, @{ @"op": @"jobfire", @"rc": @(rc),
                            @"id": jid ?: @"", @"why": @"manual" });
        return;
    }
    if ([op isEqualToString:@"jobreload"]) {
        int n = SBDJobsReload();
        sbdWriteLine(fd, @{ @"op": @"jobreload", @"rc": @(n), @"count": @(n) });
        return;
    }
    // ---- 任务增删改（界面 / 语音创建走这几个）----
    if ([op isEqualToString:@"jobput"]) {
        id job = req[@"job"];
        int rc = [job isKindOfClass:[NSDictionary class]] ? SBDJobsPut(job) : 0;
        sbdLog("SBD jobput rc=%d", rc);
        sbdWriteLine(fd, @{ @"op": @"jobput", @"rc": @(rc),
                            @"jobs": SBDJobsList() ?: @[] });
        return;
    }
    if ([op isEqualToString:@"jobdel"]) {
        NSString *jid = req[@"id"];
        int rc = SBDJobsDel(jid);
        sbdWriteLine(fd, @{ @"op": @"jobdel", @"rc": @(rc),
                            @"id": jid ?: @"", @"jobs": SBDJobsList() ?: @[] });
        return;
    }
    if ([op isEqualToString:@"jobon"] || [op isEqualToString:@"joboff"]) {
        NSString *jid = req[@"id"];
        int on = [op isEqualToString:@"jobon"] ? 1 : 0;
        int rc = SBDJobsSetEnabled(jid, on);
        sbdWriteLine(fd, @{ @"op": op, @"rc": @(rc),
                            @"id": jid ?: @"", @"enabled": @(on),
                            @"jobs": SBDJobsList() ?: @[] });
        return;
    }
    if ([op isEqualToString:@"jobraw"]) {
        sbdWriteLine(fd, @{ @"op": @"jobraw",
                            @"raw": SBDJobsRaw(20000) ?: @"" });
        return;
    }
    // ---- 0.5.0：系统事件（SpringBoard 统一采样后送进来）----
    // 1.8.180：除了 name，还可能带 app（bundle）与 pct（电量）。
    if ([op isEqualToString:@"event"]) {
        NSString *ename = req[@"name"];
        if (![ename isKindOfClass:[NSString class]] || ename.length == 0) {
            sbdWriteLine(fd, @{ @"op": @"event", @"rc": @0, @"msg": @"no name" });
            return;
        }
        NSString *eapp = [req[@"app"] isKindOfClass:[NSString class]] ? req[@"app"] : nil;
        int epct = [req[@"pct"] isKindOfClass:[NSNumber class]] ? [req[@"pct"] intValue] : -1;
        int n = SBDJobsEvent2(ename.UTF8String, eapp.UTF8String, epct);
        sbdWriteLine(fd, @{ @"op": @"event", @"rc": @(n),
                            @"name": ename, @"fired": @(n),
                            @"jobs": SBDJobsList() ?: @[] });
        return;
    }

    // ---- 0.5.5：本地 Vision OCR（从 SpringBoard 搬过来）----
    // 为什么搬：Vision → Espresso → ANE 调用链极深（SpringBoard 崩过 ___chkstk_darwin），
    // 模型首次加载的内存峰值也顶到 SpringBoard 的 jetsam 线。
    // 回包就是 SBAVisionOCR 那套 JSON 本体，不套壳，SpringBoard 侧解析逻辑零改动。
    if ([op isEqualToString:@"ocr"]) {
        NSString *path = [req[@"path"] isKindOfClass:[NSString class]] ? req[@"path"] : nil;
        if (!path.length) {
            sbdWriteRaw(fd, "{\"count\":0,\"items\":[],\"error\":\"NO_PATH\"}");
            return;
        }
        int w  = [req[@"w"]   isKindOfClass:[NSNumber class]] ? [req[@"w"]   intValue] : 430;
        int h  = [req[@"h"]   isKindOfClass:[NSNumber class]] ? [req[@"h"]   intValue] : 932;
        int mx = [req[@"max"] isKindOfClass:[NSNumber class]] ? [req[@"max"] intValue] : 40;
        // 上限压到 8000：回包是一整行 JSON，SpringBoard 侧的读缓冲是 8192，
        // 超过就会被截断成坏 JSON。40 条 item 实测在 4KB 上下，够用。
        char *buf = (char *)malloc(8000);
        if (!buf) {
            sbdWriteRaw(fd, "{\"count\":0,\"items\":[],\"error\":\"OCR_NO_MEM\"}");
            return;
        }
        buf[0] = 0;
        int ok = SBDOcrRun(path.UTF8String, w, h, mx, buf, 8000);
        sbdLog("SBD ocr ok=%d len=%lu", ok, (unsigned long)strlen(buf));
        sbdWriteRaw(fd, buf);
        free(buf);
        return;
    }

    sbdLog("SBD unknown op <%s>", op.UTF8String);
    sbdWriteLine(fd, @{ @"op": @"err", @"msg": @"unknown op" });
}

// 单连接：按行读，每行一个 JSON。读不到就收工。
static void *sbdClientThread(void *arg) {
    int fd = (int)(intptr_t)arg;
    __sync_fetch_and_add(&g_clients, 1);
    sbdLog("SBD client up fd=%d clients=%d", fd, g_clients);

    char line[16384];
    size_t len = 0;
    char buf[4096];

    for (;;) {
        ssize_t n = read(fd, buf, sizeof buf);
        if (n <= 0) break;
        for (ssize_t i = 0; i < n; i++) {
            char c = buf[i];
            if (c == '\n') {
                line[len] = 0;
                if (len > 0) {
                    @autoreleasepool {
                        NSData *d = [NSData dataWithBytes:line length:len];
                        NSError *e = nil;
                        id obj = [NSJSONSerialization JSONObjectWithData:d options:0 error:&e];
                        if ([obj isKindOfClass:[NSDictionary class]]) {
                            sbdHandle(fd, (NSDictionary *)obj);
                        } else {
                            sbdLog("SBD bad json len=%lu", (unsigned long)len);
                            sbdWriteLine(fd, @{ @"op": @"err", @"msg": @"bad json" });
                        }
                    }
                }
                len = 0;
                continue;
            }
            if (len < sizeof line - 1) line[len++] = c;
            else len = 0;   // 超长直接丢弃，避免撑爆栈
        }
    }

    close(fd);
    pthread_mutex_lock(&g_sbMx);
    if (g_sb == fd) {
        g_sb = -1;                            // executor 掉了，等它重连
        pthread_cond_broadcast(&g_sbCv);      // 叫醒正在等结果的
    }
    pthread_mutex_unlock(&g_sbMx);
    __sync_fetch_and_sub(&g_clients, 1);
    sbdLog("SBD client down clients=%d", g_clients);
    return NULL;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        g_start = time(NULL);
        fprintf(stderr, "SBD start ver=%s pid=%d uid=%d euid=%d\n",
                SBD_VER, getpid(), getuid(), geteuid());

        fprintf(stderr, "SBD env HOME=%s TMPDIR=%s CFFIXED_USER_HOME=%s\n",
                getenv("HOME") ? getenv("HOME") : "-",
                getenv("TMPDIR") ? getenv("TMPDIR") : "-",
                getenv("CFFIXED_USER_HOME") ? getenv("CFFIXED_USER_HOME") : "-");

        // 0.1.3：以 uid=501 由 launchd 拉起时，/var/mobile/Library/SiriBridge 即使
        // chown mobile:mobile 755，fopen 与 bind 仍返回 EPERM(1) —— 这是 user/501 域
        // 服务的沙箱策略，不是文件权限。所以把候选面铺开，每个候选同时报
        // 「mkdir / 写探针 / sandbox_check / bind 探针」四项，一次跑出可用位置。
        const char *cands[] = {
            "/var/mobile/Library/SiriBridge",
            "/var/mobile/Documents/siriai",
            "/var/mobile/Library/Caches/SiriBridge",
            "/var/tmp",
            "/tmp",
            "/var/mobile/Media/SiriBridge",
            "/private/var/mobile/Documents/siriai",
        };
        const int nCand = (int)(sizeof(cands) / sizeof(cands[0]));

        int bestWrite = -1, bestBind = -1, bestBoth = -1;
        for (int i = 0; i < nCand; i++) {
            const char *dir = cands[i];
            int mr = mkdir(dir, 0755);
            int me = errno;

            char probe[400];
            snprintf(probe, sizeof probe, "%s/.probe", dir);
            FILE *pf = fopen(probe, "a");
            int pe = errno;
            int wok = (pf != NULL);
            if (pf) { fclose(pf); unlink(probe); }

            int sbx = sbdSbx("file-write-create", dir);

            int be = 0;
            int bok = (sbdProbeBind(dir, &be) == 0);

            fprintf(stderr,
                    "SBD cand[%d] %s mkdir=%d(%d) write=%s(%d) sbx=%d bind=%s(%d)\n",
                    i, dir, mr, me, wok ? "ok" : "fail", wok ? 0 : pe,
                    sbx, bok ? "ok" : "fail", bok ? 0 : be);

            if (wok && bestWrite < 0) bestWrite = i;
            if (bok && bestBind < 0) bestBind = i;
            if (wok && bok && bestBoth < 0) bestBoth = i;
        }

        int pick = bestBoth >= 0 ? bestBoth : (bestWrite >= 0 ? bestWrite : bestBind);
        if (pick >= 0) {
            sbdSetHome(cands[pick]);
            fprintf(stderr, "SBD pick[%d] %s (both=%d write=%d bind=%d)\n",
                    pick, g_home, bestBoth, bestWrite, bestBind);
        } else {
            sbdSetHome(SBD_HOME);
            fprintf(stderr, "SBD no usable home, fallback %s\n", g_home);
        }

        sbdLog("SBD boot ver=%s pid=%d uid=%d home=%s", SBD_VER, getpid(), getuid(), g_home);

        // 1.8.181：电量/充电/低电量/蓝牙/静音/耳机改成 sbd 自己采样。
        // 这几项原来在 SpringBoard 里读，会把界面主线程卡死；放这里崩也只崩 daemon。
        SBDEnvStart();

        // 上一个实例的 socket 残留会让 bind 报 EADDRINUSE
        unlink(g_sock);

        int ls = socket(AF_UNIX, SOCK_STREAM, 0);
        if (ls < 0) {
            fprintf(stderr, "SBD socket fail errno=%d\n", errno);
            sbdLog("SBD socket fail errno=%d", errno);
            return 1;
        }

        struct sockaddr_un addr;
        memset(&addr, 0, sizeof addr);
        addr.sun_family = AF_UNIX;
        strncpy(addr.sun_path, g_sock, sizeof(addr.sun_path) - 1);

        if (bind(ls, (struct sockaddr *)&addr, sizeof addr) < 0) {
            int be = errno;
            fprintf(stderr, "SBD bind fail %s errno=%d\n", g_sock, be);
            sbdLog("SBD bind fail %s errno=%d", g_sock, be);
            close(ls);
            return 1;
        }
        // 0666：SpringBoard 以 mobile 跑，daemon 若以别的身份跑也要能连上
        chmod(g_sock, 0666);

        if (listen(ls, 16) < 0) {
            fprintf(stderr, "SBD listen fail errno=%d\n", errno);
            sbdLog("SBD listen fail errno=%d", errno);
            close(ls);
            return 1;
        }
        sbdLog("SBD listening %s", g_sock);

        // Phase B：任务中心。读 home 下的 jobs.json，起每秒 tick 的定时线程；
        // 到点只落 runs/lastAt/nextAt 与 jobs.run.log，真正的 Agent 执行在 Phase C 接。
        SBDJobsSetHome(g_home);
        SBDJobsStart();

        // 0.1.2：落 pid 文件。SpringBoard 每次启动都会看它决定要不要再拉一个，
        // 这样 respring 后能复用同一个 daemon，不会堆出一堆实例。
        {
            char pfp[400];
            snprintf(pfp, sizeof pfp, "%s/sbd.pid", g_home);
            FILE *pf = fopen(pfp, "w");
            if (pf) {
                fprintf(pf, "%d\n", getpid());
                fclose(pf);
            } else {
                fprintf(stderr, "SBD pidfile fail %s errno=%d\n", pfp, errno);
            }
        }

        for (;;) {
            int fd = accept(ls, NULL, NULL);
            if (fd < 0) {
                if (errno == EINTR) continue;
                sbdLog("SBD accept fail errno=%d", errno);
                usleep(200000);
                continue;
            }
            pthread_t th;
            if (pthread_create(&th, NULL, sbdClientThread, (void *)(intptr_t)fd) == 0) {
                pthread_detach(th);
            } else {
                close(fd);
            }
        }
    }
    return 0;
}
