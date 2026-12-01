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

#define SBD_HOME        "/var/mobile/Library/SiriBridge"
#define SBD_SOCK_PATH   SBD_HOME "/sbd.sock"
#define SBD_LOG_PATH    SBD_HOME "/sbd.log"
#define SBD_VER         "0.1.1"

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

    struct timeval tv;
    gettimeofday(&tv, NULL);
    struct tm tm;
    localtime_r(&tv.tv_sec, &tm);
    char ts[32];
    strftime(ts, sizeof ts, "%m-%d %H:%M:%S", &tm);

    pthread_mutex_lock(&g_logMx);
    FILE *f = fopen(g_log, "a");
    if (f) {
        fprintf(f, "%s.%03d %s\n", ts, (int)(tv.tv_usec / 1000), buf);
        fclose(f);
    } else {
        fprintf(stderr, "SBD LOGFAIL %s errno=%d | %s\n", g_log, errno, buf);
    }
    pthread_mutex_unlock(&g_logMx);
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

static void sbdHandle(int fd, NSDictionary *req) {
    NSString *op = req[@"op"];
    if (![op isKindOfClass:[NSString class]] || op.length == 0) {
        sbdWriteLine(fd, @{ @"op": @"err", @"msg": @"no op" });
        return;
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
    __sync_fetch_and_sub(&g_clients, 1);
    sbdLog("SBD client down clients=%d", g_clients);
    return NULL;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        g_start = time(NULL);
        fprintf(stderr, "SBD start ver=%s pid=%d uid=%d euid=%d\n",
                SBD_VER, getpid(), getuid(), geteuid());

        const char *cands[] = {
            "/var/mobile/Library/SiriBridge",
            "/private/var/mobile/Library/SiriBridge",
            "/var/jb/var/mobile/Library/SiriBridge",
        };
        int homeOk = 0;
        for (unsigned i = 0; i < sizeof(cands) / sizeof(cands[0]); i++) {
            int mr = mkdir(cands[i], 0755);
            int me = errno;
            sbdSetHome(cands[i]);
            char probe[400];
            snprintf(probe, sizeof probe, "%s/.probe", g_home);
            FILE *pf = fopen(probe, "a");
            int pe = errno;
            int ok = (pf != NULL);
            if (pf) { fclose(pf); unlink(probe); }
            fprintf(stderr, "SBD try %s mkdir=%d(%d) probe=%s(%d)\n",
                    cands[i], mr, me, ok ? "ok" : "fail", ok ? 0 : pe);
            if (ok) { homeOk = 1; break; }
        }
        if (!homeOk) {
            sbdSetHome(SBD_HOME);
            fprintf(stderr, "SBD no writable home, fallback %s\n", g_home);
        }

        sbdLog("SBD boot ver=%s pid=%d uid=%d home=%s", SBD_VER, getpid(), getuid(), g_home);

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
