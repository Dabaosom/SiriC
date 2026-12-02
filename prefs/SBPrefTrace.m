//
//  SBPrefTrace.m —— 面包屑 + 崩溃现场落盘
//
//  1. constructor 写第一行：能看见 "BOOT" 就说明 bundle 被 dlopen 成功了，
//     闪退发生在代码里；看不见就说明根本没跑到我们的代码（签名/架构/路径问题）。
//  2. 每走一步写一行，崩溃时最后一行就是现场。
//  3. 顺带装 signal / NSException 处理器，把调用栈也写进同一个文件。
//
#import "SBPrefTrace.h"
#import <Foundation/Foundation.h>
#include <stdio.h>
#include <stdarg.h>
#include <unistd.h>
#include <fcntl.h>
#include <signal.h>
#include <string.h>
#include <execinfo.h>

#define SBPTRACE_PATH "/var/mobile/Library/Preferences/sbpreftrace.log"

static int gFd = -2;

static int SBTraceFD(void) {
    if (gFd == -2) {
        gFd = open(SBPTRACE_PATH, O_WRONLY | O_CREAT | O_APPEND, 0644);
    }
    return gFd;
}

void SBTrace(const char *fmt, ...) {
    char body[900];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(body, sizeof body, fmt, ap);
    va_end(ap);

    char line[1024];
    int n = snprintf(line, sizeof line, "[%d] %s\n", (int)getpid(), body);
    if (n <= 0) return;

    int fd = SBTraceFD();
    if (fd < 0) return;
    ssize_t w = write(fd, line, (size_t)n);
    (void)w;
}

// 崩溃时只做最小动作：尽量把栈写下去，别在 handler 里再触发新崩溃
static void SBTraceBacktrace(const char *tag) {
    void *bt[48];
    int n = backtrace(bt, 48);
    SBTrace("!!! %s bt=%d", tag, n);
    char **syms = backtrace_symbols(bt, n);
    if (!syms) return;
    for (int i = 0; i < n; i++) SBTrace("  #%d %s", i, syms[i] ? syms[i] : "?");
    free(syms);
}

static void SBPSignalHandler(int sig) {
    SBTrace("!!! signal %d (%s)", sig, strsignal(sig));
    SBTraceBacktrace("signal");
    signal(sig, SIG_DFL);
    raise(sig);
}

static void SBPExceptionHandler(NSException *e) {
    SBTrace("!!! exception %s: %s", e.name.UTF8String ?: "?", e.reason.UTF8String ?: "?");
    NSArray *st = e.callStackSymbols;
    for (NSUInteger i = 0; i < st.count && i < 40; i++) {
        SBTrace("  #%lu %s", (unsigned long)i, [st[i] UTF8String]);
    }
    SBTraceBacktrace("exception");
}

__attribute__((constructor)) static void SBPTraceBoot(void) {
    // 每次 dlopen 截断，只保留本次启动的过程，避免文件无限增长
    int fd = open(SBPTRACE_PATH, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (fd >= 0) close(fd);
    gFd = -2;

    SBTrace("BOOT bundle dlopen ok pid=%d", (int)getpid());

    signal(SIGSEGV, SBPSignalHandler);
    signal(SIGBUS,  SBPSignalHandler);
    signal(SIGABRT, SBPSignalHandler);
    signal(SIGILL,  SBPSignalHandler);
    NSSetUncaughtExceptionHandler(&SBPExceptionHandler);

    SBTrace("BOOT handlers installed");
}
