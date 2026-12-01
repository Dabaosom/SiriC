//
//  SBDClient.m —— SpringBoard 侧与独立进程 sbd 的通信（Phase A：只做握手）
//
//  为什么用 unix socket 而不是通知/文件：
//    通知只能单向且没有返回值；文件轮询延迟高、还会和写命令的那套混在一起。
//    socket 支持一问一答，后面工具 RPC（SpringBoard 执行 UI 动作）也走同一条通道。
//
//  1.8.165：删掉 SpringBoard 侧派生 sbd 的那套。实测沙箱不允许 SpringBoard exec 这些
//  路径（sbd.bin rc=1 EPERM，/usr/libexec 与 /var/jb 均 ENOENT）；而 sbd 加上
//  no-sandbox / no-container 之后由 launchd 托管，已经稳定 running、never exited。
//  所以这里只留客户端：存活由 launchd 的 KeepAlive 兜，插件只负责握手与后续 RPC。
//

#import "SiriBridge.h"
#include <sys/socket.h>
#include <sys/un.h>
#include <sys/time.h>
#include <unistd.h>
#include <string.h>
#include <errno.h>

#define SBD_SOCK_PATH "/var/mobile/Library/SiriBridge/sbd.sock"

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
