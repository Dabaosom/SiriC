//
//  SBPrefTrace.h —— 设置 bundle 自己的面包屑
//
//  为什么需要它：Preferences 崩溃日志在这台机器上不落盘（libhooker 接管了
//  异常处理，CrashReporter 里只有 SpringBoard 的 ips）。所以把进度直接写进
//  Preferences 有写权限的目录，崩溃后看文件末尾就知道停在哪一步。
//
#pragma once

#ifdef __cplusplus
extern "C" {
#endif

// 写一行到 /var/mobile/Library/Preferences/sbpreftrace.log
void SBTrace(const char *fmt, ...);

#ifdef __cplusplus
}
#endif
