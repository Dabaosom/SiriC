// SBProbe —— 只回答两个问题：
//   1) 我们的 dylib 到底有没有被注入进 SpringBoard
//   2) SpringBoard 这个进程能往哪些目录写文件
// 不做任何 AX / 定时器 / 音频操作，加载即返回，不会拖住主线程。
#include <stdio.h>
#include <string.h>
#include <unistd.h>
#include <sys/stat.h>
#include <sys/types.h>

static void probeWrite(const char *path, const char *tag) {
    FILE *f = fopen(path, "a");
    if (!f) return;
    fprintf(f, "%s pid=%d\n", tag, (int)getpid());
    fflush(f);
    fclose(f);
}

__attribute__((constructor)) static void sbProbeMain(void) {
    mkdir("/var/mobile/Documents", 0755);
    mkdir("/var/mobile/Documents/SiriBridge", 0777);
    mkdir("/var/mobile/Documents/SiriBridge/io", 0777);
    mkdir("/var/mobile/Library/Caches/SiriBridge", 0777);
    mkdir("/var/mobile/Media/SiriBridge", 0777);

    probeWrite("/var/mobile/Documents/SiriBridge/io/probe.txt", "LOADED-docs");
    probeWrite("/var/mobile/Library/Caches/SiriBridge/probe.txt", "LOADED-caches");
    probeWrite("/var/mobile/Library/SiriBridge/probe.txt", "LOADED-lib");
    probeWrite("/var/mobile/Media/SiriBridge/probe.txt", "LOADED-media");
    probeWrite("/tmp/sbprobe.txt", "LOADED-tmp");
}