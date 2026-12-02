//
//  DSCatch — 只做一件事：把 Dynamic Stage 把 SpringBoard 打崩时的现场写进文件。
//
//  为什么需要它：这台设备上 CrashReporter 被精简（没有 /var/mobile/Library/Logs），
//  安全模式又是直接把 SpringBoard 杀掉，拿不到 .ips。所以在进程内自己接：
//    - NSSetUncaughtExceptionHandler：GCD 块里未捕获的 NSException（会走 std::terminate -> abort）
//    - SIGABRT / SIGTRAP / SIGSEGV / SIGBUS：abort、Swift trap、野指针
//
//  日志落三个位置，能写哪个算哪个：
//    /var/mobile/Library/StageFix/dscatch.log
//    /var/mobile/Library/Preferences/dscatch.log
//    /tmp/dscatch.log
//
//  抓到后 _exit(0)：让 SpringBoard 安静重启，不要因为 abort 再被判一次崩溃。
//  只过滤 com.apple.springboard，其他进程不受影响。
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <notify.h>
#import <execinfo.h>
#import <signal.h>
#import <unistd.h>
#import <fcntl.h>
#import <dlfcn.h>
#import <sys/time.h>
#import <sys/stat.h>
#import <string.h>
#import <stdlib.h>

static int g_fd = -1;

static void wraw(const char *s, size_t n) {
    if (g_fd >= 0 && s && n) write(g_fd, s, n);
}

static void wstr(const char *s) {
    if (!s) return;
    wraw(s, strlen(s));
}

static void wnum(long long v) {
    char buf[32];
    int i = 0;
    if (v < 0) { wraw("-", 1); v = -v; }
    if (v == 0) buf[i++] = '0';
    while (v > 0) { buf[i++] = (char)('0' + (v % 10)); v /= 10; }
    while (i > 0) wraw(&buf[--i], 1);
}

static void wts(void) {
    struct timeval tv;
    gettimeofday(&tv, NULL);
    wnum((long long)tv.tv_sec);
    wstr(".");
    wnum((long long)tv.tv_usec);
}

static void open_log(void) {
    if (g_fd >= 0) return;

    mkdir("/var/mobile/Library/StageFix", 0755);
    mkdir("/var/mobile/Library/SiriBridge", 0755);

    // 顺序有意义：SiriBridge 目录是本机实测 SpringBoard 可写的；其余作为兜底。
    const char *paths[] = {
        "/var/mobile/Library/SiriBridge/dscatch.log",
        "/var/mobile/Library/Caches/dscatch.log",
        "/var/mobile/Documents/dscatch.log",
        "/var/mobile/Library/StageFix/dscatch.log",
        "/tmp/dscatch.log",
        NULL
    };
    for (int i = 0; paths[i]; i++) {
        int fd = open(paths[i], O_WRONLY | O_CREAT | O_APPEND, 0644);
        if (fd >= 0) {
            g_fd = fd;
            wstr("\n=== DSCatch boot ===\n");
            return;
        }
    }
}

static void dump_frames(int skip) {
    void *frames[64];
    int n = backtrace(frames, 64);
    if (n <= skip) return;
    for (int i = skip; i < n; i++) {
        Dl_info info;
        wstr("#");
        wnum(i - skip);
        wstr(" ");
        if (dladdr(frames[i], &info) && info.dli_fname) {
            wstr(info.dli_fname);
            wstr(" + ");
            wnum((long long)((char *)frames[i] - (char *)info.dli_fbase));
        } else {
            wstr("?");
        }
        wstr("\n");
    }
}

static void on_exception(NSException *e) {
    open_log();
    wts();
    wstr(" EXCEPTION ");
    wstr([[e name] UTF8String] ?: "?");
    wstr(": ");
    wstr([[e reason] UTF8String] ?: "?");
    wstr("\n");

    NSArray *stack = [e callStackSymbols];
    for (NSString *line in stack) {
        wstr([line UTF8String]);
        wstr("\n");
    }
    wstr("--- end exception ---\n");
    if (g_fd >= 0) fsync(g_fd);
}

static void on_signal(int sig, siginfo_t *info, void *ctx) {
    (void)ctx;
    open_log();
    wts();
    wstr(" SIGNAL ");
    wnum(sig);
    if (info) {
        wstr(" addr=");
        wnum((long long)(uintptr_t)info->si_addr);
    }
    wstr("\n");
    dump_frames(2);
    wstr("--- end signal ---\n");
    if (g_fd >= 0) fsync(g_fd);
    _exit(0);
}

__attribute__((constructor)) static void dscatch_init(void) {
    open_log();
    wstr("DSCatch loaded into SpringBoard\n");

    NSSetUncaughtExceptionHandler(&on_exception);

    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_sigaction = on_signal;
    sa.sa_flags = SA_SIGINFO | SA_ONSTACK;
    sigemptyset(&sa.sa_mask);
    sigaction(SIGABRT, &sa, NULL);
    sigaction(SIGTRAP, &sa, NULL);
    sigaction(SIGSEGV, &sa, NULL);
    sigaction(SIGBUS, &sa, NULL);

    if (g_fd >= 0) fsync(g_fd);

    // 即使五个路径全部写不了，也要证明"这个 dylib 被注入了"：
    // 主机侧 `notifyutil -g com.doubao.dscatch.boot` 能读到即说明加载成功。
    notify_post("com.doubao.dscatch.boot");

    // 观测手段：注入成功就直接在屏幕上弹一张，弹窗里带上日志 fd 状态，
    // 这样一次就能区分"没注入"和"注入了但写不了盘"。确认注入链路正常后可删。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        UIViewController *root = [[[UIApplication sharedApplication] keyWindow] rootViewController];
        if (!root) return;
        NSString *msg = [NSString stringWithFormat:@"log fd=%d\npid=%d", g_fd, getpid()];
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"DSCatch"
                                                                      message:msg
                                                               preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
        [root presentViewController:alert animated:YES completion:nil];
    });
}
