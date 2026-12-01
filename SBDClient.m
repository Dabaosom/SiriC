//
//  SBDClient.m —— SpringBoard 侧与独立进程 sbd 的通信（Phase A：只做握手）
//
//  为什么用 unix socket 而不是通知/文件：
//    通知只能单向且没有返回值；文件轮询延迟高、还会和写命令的那套混在一起。
//    socket 支持一问一答，后面工具 RPC（SpringBoard 执行 UI 动作）也走同一条通道。
//
//  Phase A 只有 ping：BOOT 后连一次，拿到 pong 就证明跨进程链路通了。
//

#import "SiriBridge.h"
#include <sys/socket.h>
#include <sys/un.h>
#include <sys/time.h>
#include <sys/stat.h>
#include <spawn.h>
#include <signal.h>
#include <fcntl.h>
#include <unistd.h>
#include <string.h>
#include <errno.h>
#include <stdio.h>

#define SBD_SOCK_PATH "/var/mobile/Library/SiriBridge/sbd.sock"
// 1.8.164：不能直接 spawn /var/jb/usr/libexec/sbd —— SpringBoard 的沙箱里这个越狱路径
// 解析不到，posix_spawn 直接 rc=2 (ENOENT)。安装时把二进制复制到下面这个沙箱可见的位置。
#define SBD_BIN       "/var/mobile/Library/SiriBridge/sbd.bin"
#define SBD_PIDFILE   "/var/mobile/Library/SiriBridge/sbd.pid"
#define SBD_OUT_PATH  "/var/mobile/Library/SiriBridge/sbd.out"
#define SBD_ERR_PATH  "/var/mobile/Library/SiriBridge/sbd.err"

extern char **environ;

// 0.1.2：daemon 不再依赖 launchd。RootHide 下从 SSH 手工 bootstrap 只会落到 user/501
// 域，进程被套沙箱，mkdir/bind 全 EPERM；而 SpringBoard 无沙箱，由它 posix_spawn 出来的
// 子进程能正常写 /var/mobile。这里负责「不在就拉起来」，Restart 由 SpringBoard 每次启动兜。
static int sbdAlive(void) {
    FILE *f = fopen(SBD_PIDFILE, "r");
    if (!f) return 0;
    int pid = 0;
    if (fscanf(f, "%d", &pid) != 1) pid = 0;
    fclose(f);
    if (pid <= 0) return 0;
    return kill(pid, 0) == 0;
}

int SBDSpawn(void) {
    if (sbdAlive()) {
        SBLogSync("SBD spawn skip (alive)");
        return 1;
    }

    posix_spawn_file_actions_t fa;
    posix_spawn_file_actions_init(&fa);
    posix_spawn_file_actions_addopen(&fa, 1, SBD_OUT_PATH, O_WRONLY | O_CREAT | O_APPEND, 0644);
    posix_spawn_file_actions_addopen(&fa, 2, SBD_ERR_PATH, O_WRONLY | O_CREAT | O_APPEND, 0644);

    // 1.8.164：三处候选依次试，哪条路径在 SpringBoard 沙箱里能解析就用哪条。
    static const char *bins[] = {
        "/var/mobile/Library/SiriBridge/sbd.bin",
        "/usr/libexec/sbd",
        "/var/jb/usr/libexec/sbd",
    };
    pid_t pid = 0;
    int rc = -1;
    for (unsigned i = 0; i < sizeof(bins) / sizeof(bins[0]); i++) {
        char *argv[] = { (char *)bins[i], NULL };
        pid = 0;
        rc = posix_spawn(&pid, bins[i], &fa, NULL, argv, environ);
        SBLogSync("SBD spawn try %s rc=%d pid=%d errno=%d",
                  bins[i], rc, (int)pid, rc == 0 ? 0 : errno);
        if (rc == 0) break;
    }
    posix_spawn_file_actions_destroy(&fa);

    return rc == 0;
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
