//
//  SBExec.m  —  Siri 侧执行层（阶段 7 的「接入」部分）
//
//  模型不再只能说“我做不到”：它输出 {"action":"ui","verb":...,"text":...,...}，
//  由本文件在 SpringBoard 进程内直接调用观察层（SBAxis / SBTouch / SBScreen）执行，
//  结果压成一句简报回灌给模型，模型据此继续下一步或直接回答。
//
//  为什么在进程内而不是走文件命令：
//  Siri 的回答线程就在 SpringBoard 里，写 ax.cmd 再等外部轮询（8~10 秒）没法接受；
//  这里直接调 axHandleLine 的入口，同步拿到结果，单步通常 1~3 秒。
//
//  注意：所有 ObjC 常量仍然禁止（RootHide 下会 SIGBUS），本文件只用纯 C。
//
#import "SiriBridge.h"
#import <stdio.h>
#import <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <time.h>

#define EX_OUT_CAP 1400

static void exSleepMs(int ms) {
    if (ms <= 0) return;
    struct timespec ts;
    ts.tv_sec = ms / 1000;
    ts.tv_nsec = (long)(ms % 1000) * 1000000L;
    nanosleep(&ts, NULL);
}

// 1.8.188：把文本塞进 out 的 JSON 字符串前先转义。
// 之前所有 "app":"%s" 都是裸拼，遇到用户的引号/反斜杠/换行会把 JSON 打断，
// 上游（daemon 手写括号配对）就会读错一层。新增的 say/input 回显走这里。
static void exEscJson(const char *in, char *out, int sz) {
    int n = 0;
    out[0] = 0;
    if (!in) return;
    for (const unsigned char *p = (const unsigned char *)in; *p && n < sz - 8; p++) {
        switch (*p) {
            case '"':  out[n++] = '\\'; out[n++] = '"';  break;
            case '\\': out[n++] = '\\'; out[n++] = '\\'; break;
            case '\n': out[n++] = '\\'; out[n++] = 'n';  break;
            case '\r': out[n++] = '\\'; out[n++] = 'r';  break;
            case '\t': out[n++] = '\\'; out[n++] = 't';  break;
            default:
                if (*p < 0x20) { n += snprintf(out + n, (size_t)(sz - n), "\\u%04x", *p); }
                else out[n++] = (char)*p;
        }
    }
    out[n] = 0;
}

static int exReadFile(const char *path, char *buf, int sz) {
    buf[0] = 0;
    FILE *f = fopen(path, "r");
    if (!f) return 0;
    int n = (int)fread(buf, 1, (size_t)(sz - 1), f);
    fclose(f);
    if (n < 0) n = 0;
    buf[n] = 0;
    // 去掉尾部换行/空格
    while (n > 0 && (buf[n - 1] == '\n' || buf[n - 1] == '\r' || buf[n - 1] == ' ')) buf[--n] = 0;
    return n;
}

// 从 JSON 里取 "key":"value"（纯字节扫描，与 SBCore 的 sbJsonStr 同思路）
static const char *exJsonStr(const char *json, const char *key, char *buf, int sz) {
    if (!json || !key) return NULL;
    char k[48];
    snprintf(k, sizeof k, "\"%s\"", key);
    const char *p = json;
    while ((p = strstr(p, k))) {
        const char *q = p + strlen(k);
        while (*q == ' ' || *q == '\t' || *q == '\n') q++;
        if (*q != ':') { p = q; continue; }
        q++;
        while (*q == ' ' || *q == '\t' || *q == '\n') q++;
        if (*q != '"') { p = q; continue; }
        q++;
        int n = 0;
        while (*q && *q != '"' && n < sz - 1) {
            if (*q == '\\' && q[1]) q++;
            buf[n++] = *q++;
        }
        buf[n] = 0;
        return buf;
    }
    return NULL;
}

static int exJsonNum(const char *json, const char *key, double *out) {
    if (!json || !key) return 0;
    char k[48];
    snprintf(k, sizeof k, "\"%s\"", key);
    const char *p = strstr(json, k);
    if (!p) return 0;
    const char *q = p + strlen(k);
    while (*q == ' ' || *q == ':' || *q == '\t') q++;
    if (*q != '-' && (*q < '0' || *q > '9')) return 0;
    *out = strtod(q, NULL);
    return 1;
}

// 1.8.63：把结尾不完整/非法的 UTF-8 字节砍掉。
// 起因：apps 清单被 1500 字节截断，末尾留下半个汉字；回灌时 SBStr 返回 nil，
// 整轮反馈被静默丢掉 —— 用户看到的就是"执行了但 Siri 不再出现、没有回答"。
static void exUtf8Trim(char *s) {
    if (!s) return;
    size_t n = strlen(s), i = 0;
    while (i < n) {
        unsigned char c = (unsigned char)s[i];
        int len = 0;
        if (c < 0x80) len = 1;
        else if ((c & 0xE0) == 0xC0) len = 2;
        else if ((c & 0xF0) == 0xE0) len = 3;
        else if ((c & 0xF8) == 0xF0) len = 4;
        else { s[i] = 0; return; }
        if (i + (size_t)len > n) { s[i] = 0; return; }
        for (int k = 1; k < len; k++) {
            if (((unsigned char)s[i + (size_t)k] & 0xC0) != 0x80) { s[i] = 0; return; }
        }
        i += (size_t)len;
    }
}

static void exSet(char *out, int sz, const char *s) {
    if (!out || sz <= 0) return;
    snprintf(out, (size_t)sz, "%s", s ? s : "");
}

// 把一段文件内容压成一行（去换行/缩进），再截断
static void exFlatten(const char *in, char *out, int sz, int cap) {
    int n = 0;
    for (const char *p = in; *p && n < sz - 1 && n < cap; p++) {
        if (*p == '\n' || *p == '\r' || *p == '\t') continue;
        out[n++] = *p;
    }
    out[n] = 0;
    exUtf8Trim(out);
}

// ---------------- 结果文件解析 ----------------

// ax_query.json → 紧凑版：总数 / 命中数 / 前 3 条文案与中心点
static void exCompactFind(const char *file, char *out, int sz) {
    char raw[4096];
    if (!exReadFile(file, raw, (int)sizeof raw)) { exSet(out, sz, "{\"ok\":0,\"err\":\"no-result-file\"}"); return; }
    double total = 0, count = 0;
    exJsonNum(raw, "total", &total);
    exJsonNum(raw, "count", &count);

    char items[600];
    int in = 0;
    items[0] = 0;
    const char *p = raw;
    int shown = 0;
    while (shown < 3 && (p = strstr(p, "\"label\":\""))) {
        p += 9;
        char label[96];
        int n = 0;
        while (*p && *p != '"' && n < 95) {
            if (*p == '\\' && p[1]) p++;
            label[n++] = *p++;
        }
        label[n] = 0;
        const char *c = strstr(p, "\"center\":[");
        double cx = 0, cy = 0;
        if (c) { sscanf(c + 10, "%lf , %lf", &cx, &cy); }
        in += snprintf(items + in, sizeof items - (size_t)in, "%s{\"t\":\"%s\",\"x\":%.1f,\"y\":%.1f}",
                       shown ? "," : "", label, cx, cy);
        if (in >= (int)sizeof items - 80) break;
        shown++;
    }
    snprintf(out, (size_t)sz, "{\"ok\":1,\"total\":%d,\"count\":%d,\"items\":[%s]}",
             (int)total, (int)count, items);
}

// ax_where.json → {"state","pid","app"}
static int exReadWhere(char *state, int stateSz, int *pid, char *app, int appSz) {
    char raw[1024];
    if (!exReadFile(SB_HOME_DIR "/ax_where.json", raw, (int)sizeof raw)) return 0;
    state[0] = 0; app[0] = 0; *pid = 0;
    exJsonStr(raw, "state", state, stateSz);
    exJsonStr(raw, "app", app, appSz);
    double d = 0;
    if (exJsonNum(raw, "pid", &d)) *pid = (int)d;
    return 1;
}

static void exWhereJson(char *out, int sz) {
    char state[16], app[64];
    int pid = 0;
    if (!exReadWhere(state, sizeof state, &pid, app, sizeof app)) {
        exSet(out, sz, "{\"ok\":0,\"err\":\"no-where-file\"}");
        return;
    }
    snprintf(out, (size_t)sz, "{\"ok\":1,\"state\":\"%s\",\"pid\":%d,\"app\":\"%s\"}", state, pid, app);
}

// ---------------- 单步执行 ----------------

static int exRunWhere(char *out, int sz) {
    SBAxisExec("whereami");
    exWhereJson(out, sz);
    return 0;
}

// 前台目标串：优先 App 名，其次 pid；都拿不到时退回「上次操作过的 App pid」
// （1.8.43：Siri 面板盖上来时 whereami 会判成 home，靠这条兜住同 App 内的后续步骤）
static int g_lastPid = 0;
static char g_lastApp[96];

static void exFrontTarget(char *buf, int sz) {
    char state[16], app[64];
    int pid = 0;
    buf[0] = 0;
    if (exReadWhere(state, sizeof state, &pid, app, sizeof app)) {
        if (strcmp(state, "home") != 0) {
            if (pid > 0) { g_lastPid = pid; if (app[0]) snprintf(g_lastApp, sizeof g_lastApp, "%s", app); }
            if (app[0]) { snprintf(buf, (size_t)sz, "%s", app); return; }
            if (pid > 0) { snprintf(buf, (size_t)sz, "%d", pid); return; }
        }
    }
    if (g_lastPid > 0) snprintf(buf, (size_t)sz, "%d", g_lastPid);
}

static int exRunFind(const char *text, const char *appIn, char *out, int sz) {
    char cmd[384], target[96], app[96];
    target[0] = 0;
    if (appIn && appIn[0]) snprintf(app, sizeof app, "%s", appIn);
    else { SBAxisExec("whereami"); exFrontTarget(app, sizeof app); }
    if (!app[0]) { exSet(out, sz, "{\"ok\":0,\"err\":\"no-front-app\"}"); return 0; }
    snprintf(target, sizeof target, "%s", app);
    snprintf(cmd, sizeof cmd, "findq %s label=%s", target, text);
    SBAxisExec(cmd);
    exCompactFind(SB_HOME_DIR "/ax_query.json", out, sz);
    return 0;
}

static int exRunTapq(const char *text, const char *appIn, char *out, int sz) {
    char cmd[448], app[96], ent[192];
    // 1.8.105：先剥「第一个/第二条/第3个」—— 老逻辑把整串当 label，
    // 于是「第一个粮贸街店」永远匹配不到「蜜雪冰城（粮贸街店）」。
    int ord = SBStripOrdinal(text, ent, sizeof ent);
    if (ord >= 0) SBLogSync("UI tap ordinal=%d ent='%s' (raw='%s')", ord, ent, text);

    if (appIn && appIn[0]) {
        snprintf(app, sizeof app, "%s", appIn);
    } else {
        // 1.8.105：优先用路由期记下的动作 App（pid 判断不再靠坐标探测，那会命错进程）
        const char *a = SBActAppName();
        if (a && a[0]) { snprintf(app, sizeof app, "%s", a); SBLogSync("UI tap app=%s (actApp)", app); }
        else { SBAxisExec("whereami"); exFrontTarget(app, sizeof app); }
    }
    if (!app[0]) { exSet(out, sz, "{\"ok\":0,\"err\":\"no-front-app\"}"); return 0; }

    const char *want = ent[0] ? ent : text;
    if (!want[0]) { exSet(out, sz, "{\"ok\":0,\"err\":\"need-text\"}"); return 0; }

    if (ord >= 0) snprintf(cmd, sizeof cmd, "tapq %s label=%s&sel=%d", app, want, ord);
    else          snprintf(cmd, sizeof cmd, "tapq %s label=%s", app, want);
    SBAxisExec(cmd);
    char raw[2048];
    if (!exReadFile(SB_HOME_DIR "/ax_act.json", raw, (int)sizeof raw)) {
        exSet(out, sz, "{\"ok\":0,\"err\":\"no-act-file\"}");
        return 0;
    }
    // 1.8.39：文案同时命中标题/说明文字时（reason=multiple），按面积最大的那个再点一次
    // —— 列表行的 frame 一般铺满屏宽，标题和说明只有一小段，面积最大者就是用户想点的行。
    if (strstr(raw, "\"reason\":\"multiple\"")) {
        SBLogSync("UI tap multiple → pick=area");
        if (ord >= 0) snprintf(cmd, sizeof cmd, "tapq %s label=%s&sel=%d", app, want, ord);
        else          snprintf(cmd, sizeof cmd, "tapq %s label=%s&pick=area", app, want);
        SBAxisExec(cmd);
        if (!exReadFile(SB_HOME_DIR "/ax_act.json", raw, (int)sizeof raw)) {
            exSet(out, sz, "{\"ok\":0,\"err\":\"no-act-file\"}");
            return 0;
        }
    }
    // 1.8.105：找不到文案时，去掉口语壳（「那个/一下」）再模糊试一次
    if (strstr(raw, "not-found") || strstr(raw, "no-tree")) {
        // 1.8.105：「点第一个结果」—— 文案根本不存在于 AX 树（美团卡片是自绘的），
        // 改成"内容区里自上而下第 N 个元素"直接点。
        if (ord >= 0 || strstr(text, "第一个") || strstr(text, "首个") || strstr(text, "第一条")) {
            SBLogSync("UI tap retry clickable sel=%d", ord >= 0 ? ord : 0);
            snprintf(cmd, sizeof cmd, "tapq %s clickable=1&sel=%d", app, ord >= 0 ? ord : 0);
            SBAxisExec(cmd);
            if (exReadFile(SB_HOME_DIR "/ax_act.json", raw, (int)sizeof raw) && strstr(raw, "\"ok\":1")) {
                exFlatten(raw, out, sz, EX_OUT_CAP);
                return 0;
            }
        }
        char f[192];
        SBStripFill(want, f, sizeof f);
        if (f[0] && strcmp(f, want) != 0) {
            SBLogSync("UI tap retry stripped='%s'", f);
            snprintf(cmd, sizeof cmd, "tapq %s label=%s%s", app, f, ord >= 0 ? "&sel=0" : "");
            SBAxisExec(cmd);
            if (exReadFile(SB_HOME_DIR "/ax_act.json", raw, (int)sizeof raw) && strstr(raw, "\"ok\":1")) {
                exFlatten(raw, out, sz, EX_OUT_CAP);
                return 0;
            }
        }
        // 仍然没有：按最近操作过的 pid 再试（老兜底，保留）
        if (g_lastPid > 0) {
            char alt[24];
            snprintf(alt, sizeof alt, "%d", g_lastPid);
            if (strcmp(alt, app) != 0) {
                SBLogSync("UI tap retry by pid=%d", g_lastPid);
                if (ord >= 0) snprintf(cmd, sizeof cmd, "tapq %s label=%s&sel=%d", alt, want, ord);
                else          snprintf(cmd, sizeof cmd, "tapq %s label=%s", alt, want);
                SBAxisExec(cmd);
                if (!exReadFile(SB_HOME_DIR "/ax_act.json", raw, (int)sizeof raw)) {
                    exSet(out, sz, "{\"ok\":0,\"err\":\"no-act-file\"}");
                    return 0;
                }
            }
        }
    }
    exFlatten(raw, out, sz, EX_OUT_CAP);
    return 0;
}

static int exRunAct(const char *app, const char *text, char *out, int sz) {
    char cmd[384];
    if (!app || !app[0]) { exSet(out, sz, "{\"ok\":0,\"err\":\"need-app\"}"); return 0; }
    if (!text || !text[0]) { exSet(out, sz, "{\"ok\":0,\"err\":\"need-text\"}"); return 0; }
    snprintf(cmd, sizeof cmd, "act %s %s", app, text);
    SBAxisExec(cmd);
    char raw[2048];
    if (!exReadFile(SB_HOME_DIR "/ax_act.json", raw, (int)sizeof raw)) {
        exSet(out, sz, "{\"ok\":0,\"err\":\"no-act-file\"}");
        return 0;
    }
    // 1.8.43：按名字找不到 App pid 时，用上次操作过的 App pid 重试一次
    if ((strstr(raw, "\"no-pid\"") || strstr(raw, "\"not-front\"")) && g_lastPid > 0) {
        char alt[24];
        snprintf(alt, sizeof alt, "%d", g_lastPid);
        if (strcmp(alt, app) != 0) {
            SBLogSync("UI act retry by pid=%d", g_lastPid);
            snprintf(cmd, sizeof cmd, "act %s %s", alt, text);
            SBAxisExec(cmd);
            if (!exReadFile(SB_HOME_DIR "/ax_act.json", raw, (int)sizeof raw)) {
                exSet(out, sz, "{\"ok\":0,\"err\":\"no-act-file\"}");
                return 0;
            }
        }
    }
    exFlatten(raw, out, sz, EX_OUT_CAP);
    return 0;
}

static int exRunOpen(const char *app, char *out, int sz) {
    char cmd[320], state[16], name[64];
    int pid = 0;
    state[0] = 0; name[0] = 0;
    if (!app || !app[0]) { exSet(out, sz, "{\"ok\":0,\"err\":\"need-app\"}"); return 0; }
    snprintf(cmd, sizeof cmd, "openapp %s", app);
    SBAxisExec(cmd);
    // 1.8.84：openapp 返回时已经用「界面树 n>0」确认过启动（最多内部轮询 5 秒），
    // 这里原来还固定再睡 4.5 秒是纯浪费——一条「打开微信」要 7.8 秒，其中 4.5 秒耗在这。
    // 只给 300ms 让启动动画与界面稳定，拿不到前台就交给 launchfile 兜底。
    exSleepMs(300);
    SBAxisExec("whereami");
    int haveWhere = exReadWhere(state, sizeof state, &pid, name, sizeof name);
    int landed = haveWhere && (strcmp(state, "app") == 0);
    // 1.8.83：keep_siri=1 会让 Siri 面板在启动后重新盖上来，whereami 的三点命中全部
    // 落在 SpringBoard 上，于是把「微信已经起来了」读成 home，判失败 → 回灌模型重试，
    // 一轮里冒出好几个 TASK 编号。openapp 自己「界面树 n>0」的 launched-confirmed
    // 是更硬的证据（实测微信 n=18、pid 正常），用它兜住面板遮挡这种情况。
    if (!landed) {
        char raw[512];
        if (exReadFile(SB_HOME_DIR "/ax_launch.json", raw, (int)sizeof raw) &&
            strstr(raw, "\"launched-confirmed\"")) {
            SBLogSync("UI open landed-by=launchfile where=%s", haveWhere ? state : "none");
            landed = 1;
        }
    }
    if (!haveWhere && !landed) {
        exSet(out, sz, "{\"ok\":0,\"err\":\"no-where-file\"}");
        return 0;
    }
    if (pid > 0) { g_lastPid = pid; if (name[0]) snprintf(g_lastApp, sizeof g_lastApp, "%s", name); }
    snprintf(out, (size_t)sz, "{\"ok\":%d,\"state\":\"%s\",\"pid\":%d,\"app\":\"%s\",\"want\":\"%s\"}",
             landed, haveWhere ? state : "unknown", pid, name, app);
    return 0;
}

// 1.8.56：舞台（Dynamic Stage）功能已整体移除，见 Makefile 与版本说明

// ===== 1.8.102：搜索类动作 =====
// 之前没有"往输入框写字"的能力，用户说「在拼多多搜奶茶」只能靠猜（结果跳去了美团）。
// 第一步走 App 自带搜索深链：不碰 UI、不打字、一步到位。
// 没有深链才退回 AX 填词（SBAxis 的 settext）——那条要求前台就是目标 App。
static void exPctEncode(char *dst, size_t cap, const char *src) {
    static const char *hex = "0123456789ABCDEF";
    size_t j = 0;
    if (!dst || cap < 4) return;
    dst[0] = 0;
    for (size_t i = 0; src && src[i] && j + 4 < cap; i++) {
        unsigned char c = (unsigned char)src[i];
        if ((c >= '0' && c <= '9') || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
            c == '-' || c == '_' || c == '.' || c == '~') {
            dst[j++] = (char)c;
        } else {
            dst[j++] = '%';
            dst[j++] = hex[(c >> 4) & 0xF];
            dst[j++] = hex[c & 0xF];
        }
    }
    dst[j] = 0;
}

typedef struct { const char *name; const char *fmt; } SBSearchLink;

static const SBSearchLink kSearchLinks[] = {
    { "拼多多",   "pinduoduo://com.xunmeng.pinduoduo/search_result.html?search_key=%s" },
    { "淘宝",     "taobao://s.taobao.com/search?q=%s" },
    { "天猫",     "tmall://page.tm/search?q=%s" },
    { "美团",     "imeituan://www.meituan.com/search?q=%s" },
    { "大众点评", "dianping://searchshoplist?keyword=%s" },
    { "饿了么",   "eleme://search?keyword=%s" },
    { "抖音",     "snssdk1128://search?keyword=%s" },
    { "小红书",   "xhsdiscover://search/result?keyword=%s" },
    { "知乎",     "zhihu://search?q=%s" },
    { "微博",     "sinaweibo://searchall?q=%s" },
    { "哔哩哔哩", "bilibili://search?keyword=%s" },
    { "B站",      "bilibili://search?keyword=%s" },
    { "唯品会",   "vipshop://search?keyword=%s" },
    { "高德",     "iosamap://poi?sourceApplication=SiriBridge&keywords=%s" },
    { NULL, NULL }
};

// 名字宽松匹配：双向包含即可（「拼多多」/「拼多多购物」/「pdd」都能命中）
static const char *exSearchLinkFor(const char *app) {
    if (!app || !app[0]) return NULL;
    for (int i = 0; kSearchLinks[i].name; i++) {
        const char *n = kSearchLinks[i].name;
        if (strstr(app, n) || (strlen(app) >= 2 && strstr(n, app))) return kSearchLinks[i].fmt;
    }
    return NULL;
}

// ===== 1.8.132：深链搜索的单一实现 =====
// 工具 search_in_app 和上面的 search 动词都调这里 —— 只有一份表、一份编码、一次发起。
// 只做深链，不碰 AX：表里没有这个 App 就如实报 NO_DEEPLINK，由 AI 自己决定换剪贴板还是别的路。
// 返回 1 = 深链已发起；0 = 没有深链或发起失败（out 里写 {"ok":0,...}）
int SBExecDeepLinkSearch(const char *app, const char *kw, char *out, int sz) {
    if (!out || sz <= 0) return 0;
    if (!kw || !*kw) { exSet(out, sz, "{\"ok\":0,\"err\":\"need-text\"}"); return 0; }
    char useApp[64];
    useApp[0] = 0;
    if (app && app[0]) snprintf(useApp, sizeof useApp, "%s", app);
    else snprintf(useApp, sizeof useApp, "%s", SBActAppName());

    const char *fmt = exSearchLinkFor(useApp);
    if (!fmt) {
        SBLogSync("SEARCH no-deeplink app=%s", useApp);
        snprintf(out, (size_t)sz,
                 "{\"ok\":0,\"err\":\"NO_DEEPLINK\",\"app\":\"%s\",\"text\":\"%s\"}",
                 useApp, kw);
        return 0;
    }
    char enc[600], url[900];
    exPctEncode(enc, sizeof enc, kw);
    snprintf(url, sizeof url, fmt, enc);
    SBLogSync("SEARCH deeplink app=%s kw=%s url=%s", useApp, kw, url);
    BOOL ok = SBOpenSchemeURL(url);
    usleep(700000);
    snprintf(out, (size_t)sz,
             "{\"ok\":%d,\"verb\":\"search\",\"via\":\"deeplink\",\"app\":\"%s\",\"text\":\"%s\",\"url\":\"%s\"}",
             ok ? 1 : 0, useApp, kw, url);
    if (ok) SBNoteActApp(useApp);
    return ok ? 1 : 0;
}

static int exRunSearch(const char *app, const char *kw, char *out, int sz) {
    if (!kw || !*kw) { exSet(out, sz, "{\"ok\":0,\"err\":\"need-text\"}"); return 0; }
    char useApp[64];
    useApp[0] = 0;
    if (app && app[0]) snprintf(useApp, sizeof useApp, "%s", app);
    else snprintf(useApp, sizeof useApp, "%s", SBActAppName());

    // 1.8.132：深链改走单一实现（SBExecDeepLinkSearch），不再在这里复制一份
    if (SBExecDeepLinkSearch(useApp, kw, out, sz)) return 0;

    // 兜底：AX 往当前 App 的输入框里填词，再点一次搜索
    if (!useApp[0]) { exSet(out, sz, "{\"ok\":0,\"err\":\"no-app\"}"); return 0; }
    char cmd[420];
    snprintf(cmd, sizeof cmd, "settext %s %s", useApp, kw);
    SBLogSync("SEARCH ax fallback cmd=%s", cmd);
    SBAxisExec(cmd);
    usleep(400000);
    char raw[512];
    raw[0] = 0;
    if (exReadFile(SB_HOME_DIR "/ax_act.json", raw, (int)sizeof raw) && strstr(raw, "\"ok\":1")) {
        snprintf(out, (size_t)sz,
                 "{\"ok\":1,\"verb\":\"search\",\"via\":\"ax\",\"app\":\"%s\",\"text\":\"%s\"}",
                 useApp, kw);
        return 0;
    }
    snprintf(out, (size_t)sz,
             "{\"ok\":0,\"err\":\"no-deeplink\",\"app\":\"%s\",\"text\":\"%s\"}", useApp, kw);
    return 0;
}

static int exRunHome(char *out, int sz) {
    SBAxisExec("home2");
    exSleepMs(1000);
    SBAxisExec("whereami");
    char state[16], app[64];
    int pid = 0;
    if (!exReadWhere(state, sizeof state, &pid, app, sizeof app)) {
        exSet(out, sz, "{\"ok\":0,\"err\":\"no-where-file\"}");
        return 0;
    }
    int okk = !strcmp(state, "home");
    snprintf(out, (size_t)sz, "{\"ok\":%d,\"state\":\"%s\"}", okk, state);
    return 0;
}

// ---------------- 1.8.44：语义手势（不传坐标也能执行） ----------------
// 坐标一律用 0~1 归一化，SBTouch 内部按屏幕宽高换算，换机型不用改。
static int exGesture(const char *verb, double x, double y, double ms, char *out, int sz) {
    // 1.8.93：SBTouch* 是 Unix 约定 —— 返回 0 才是成功（只有入队失败才 -1）。
    // 这里原来直接当布尔用，手势明明滑了却回 {"ok":0}，上层判成失败后又回灌原指令，
    // 模型再给一次同样的动作，就成了同一句话连滑好几次。
    int rc = 0;   // 这里 0 = 还没做，1 = 成功
    double dur = ms > 0 ? ms : 0;
    if (!strcmp(verb, "up"))            rc = (SBTouchSwipe(0.5, 0.78, 0.5, 0.28, (int)(dur ? dur : 300)) == 0);
    else if (!strcmp(verb, "down"))     rc = (SBTouchSwipe(0.5, 0.28, 0.5, 0.78, (int)(dur ? dur : 300)) == 0);
    else if (!strcmp(verb, "left"))     rc = (SBTouchSwipe(0.85, 0.5, 0.18, 0.5, (int)(dur ? dur : 300)) == 0);
    else if (!strcmp(verb, "right"))    rc = (SBTouchSwipe(0.15, 0.5, 0.82, 0.5, (int)(dur ? dur : 300)) == 0);
    else if (!strcmp(verb, "scrollup")) rc = (SBTouchSwipe(0.5, 0.62, 0.5, 0.44, (int)(dur ? dur : 260)) == 0);
    else if (!strcmp(verb, "scrolldown")) rc = (SBTouchSwipe(0.5, 0.44, 0.5, 0.62, (int)(dur ? dur : 260)) == 0);
    else if (!strcmp(verb, "tapcenter")) rc = (SBTouchTap(0.5, 0.5) == 0);
    else if (!strcmp(verb, "double")) {
        double cx = (x > 0 && x <= 1) ? x : 0.5;
        double cy = (y > 0 && y <= 1) ? y : 0.5;
        rc = (SBTouchTap(cx, cy) == 0);
        exSleepMs(110);
        rc = (SBTouchTap(cx, cy) == 0) && rc;
    } else if (!strcmp(verb, "long")) {
        double cx = (x > 0 && x <= 1) ? x : 0.5;
        double cy = (y > 0 && y <= 1) ? y : 0.5;
        rc = (SBTouchLongPress(cx, cy, (int)(dur ? dur : 900)) == 0);
    } else {
        exSet(out, sz, "{\"ok\":0,\"err\":\"unknown-gesture\"}");
        return 0;
    }
    snprintf(out, (size_t)sz, "{\"ok\":%d,\"gesture\":\"%s\"}", rc ? 1 : 0, verb);
    return 0;
}

// 单条 flow 步骤：首词为动词，其余为参数
static int exRunStep(const char *step, char *out, int sz);
static int exRunFlow(const char *stepsCsv, char *out, int sz);
static void exTraceAdd(const char *s);
static int exRunElements(char *out, int sz);
static int exRoutineSave(const char *name, const char *steps);
static int exRoutineFind(const char *name, char *steps, int sz);

// ---------------- 1.8.47：中文意图解析（说人话就能动手机） ----------------
// 模型只写一行 do（例如"打开设置，点蓝牙"），这里翻成步骤串。
static void exTrimTail(char *s) {
    static const char *tail[] = {"一下", "这个", "那个", "吧", "。", "，", "、", "  "};
    int again = 1;
    while (again) {
        again = 0;
        size_t n = strlen(s);
        for (unsigned i = 0; i < sizeof tail / sizeof tail[0]; i++) {
            size_t tl = strlen(tail[i]);
            if (n >= tl && !strcmp(s + n - tl, tail[i])) { s[n - tl] = 0; again = 1; break; }
        }
    }
}

static int exMapSeg(const char *seg0, char *step, int sz) {
    char tmp[256];
    snprintf(tmp, sizeof tmp, "%s", seg0 ? seg0 : "");
    char *s = tmp;
    while (*s == ' ') s++;
    // 口语虚词前缀
    static const char *fill[] = {"然后再", "然后", "接着", "再", "帮我", "麻烦", "请", "先"};
    int again = 1;
    while (again) {
        again = 0;
        for (unsigned i = 0; i < sizeof fill / sizeof fill[0]; i++) {
            size_t fl = strlen(fill[i]);
            if (!strncmp(s, fill[i], fl)) { s += fl; while (*s == ' ') s++; again = 1; break; }
        }
    }
    if (!*s) return 0;

#define KW(p) (!strncmp(s, p, strlen(p)))
#define AFTER(p) (s + strlen(p))

    // 1.8.56：舞台相关口语解析已移除（Dynamic Stage 功能下线）

    // 顺序很重要：长词先判
    if (KW("点两下") || KW("双击")) {
        const char *r = KW("点两下") ? AFTER("点两下") : AFTER("双击");
        while (*r == ' ') r++;
        exTrimTail((char *)r);
        if (r[0]) snprintf(step, (size_t)sz, "tap %s|tap %s", r, r);
        else snprintf(step, (size_t)sz, "double");
        return 1;
    }
    if (KW("打开app") || KW("打开App")) { snprintf(step, (size_t)sz, "open %s", AFTER("打开app")); return 1; }
    if (KW("打开") || KW("启动") || KW("进入")) {
        const char *r = KW("打开") ? AFTER("打开") : (KW("启动") ? AFTER("启动") : AFTER("进入"));
        while (*r == ' ') r++;
        exTrimTail((char *)r);
        if (!r[0]) return 0;
        snprintf(step, (size_t)sz, "open %s", r);
        return 1;
    }
    if (KW("长按")) { snprintf(step, (size_t)sz, "long"); return 1; }
    if (KW("点中间") || KW("点屏幕中间") || KW("中间点")) { snprintf(step, (size_t)sz, "tapcenter"); return 1; }
    if (KW("点坐标")) return 0;   // 口语不该出现坐标，交给显式动词
    if (KW("点") || KW("按") || KW("戳") || KW("选择") || KW("选")) {
        const char *r = KW("点") ? AFTER("点") : (KW("按") ? AFTER("按") : (KW("戳") ? AFTER("戳") : (KW("选择") ? AFTER("选择") : AFTER("选"))));
        while (*r == ' ') r++;
        exTrimTail((char *)r);
        if (!r[0]) return 0;
        snprintf(step, (size_t)sz, "tap %s", r);
        return 1;
    }
    if (KW("看一眼") || KW("看屏幕") || KW("屏幕上有什么") || KW("看看屏幕上")) { snprintf(step, (size_t)sz, "elements"); return 1; }
    if (KW("截图") || KW("截个图")) { snprintf(step, (size_t)sz, "shot"); return 1; }
    if (KW("返回") || KW("退回去") || KW("后退") || KW("退一步")) { snprintf(step, (size_t)sz, "back"); return 1; }
    if (KW("回桌面") || KW("回主页") || KW("回到桌面") || KW("回首页")) { snprintf(step, (size_t)sz, "home"); return 1; }
    if (KW("往上滚") || KW("向上滚") || KW("往上翻") || KW("向上翻")) { snprintf(step, (size_t)sz, "scrollup"); return 1; }
    if (KW("往下滚") || KW("向下滚") || KW("往下翻") || KW("向下翻")) { snprintf(step, (size_t)sz, "scrolldown"); return 1; }
    if (KW("上滑") || KW("往上滑") || KW("向上滑")) { snprintf(step, (size_t)sz, "up"); return 1; }
    if (KW("下滑") || KW("往下滑") || KW("向下滑")) { snprintf(step, (size_t)sz, "down"); return 1; }
    if (KW("左滑") || KW("往左滑")) { snprintf(step, (size_t)sz, "left"); return 1; }
    if (KW("右滑") || KW("往右滑")) { snprintf(step, (size_t)sz, "right"); return 1; }
    if (KW("找") || KW("查") || KW("搜索")) {
        const char *r = KW("找") ? AFTER("找") : (KW("查") ? AFTER("查") : AFTER("搜索"));
        while (*r == ' ') r++;
        exTrimTail((char *)r);
        if (!r[0]) return 0;
        snprintf(step, (size_t)sz, "find %s", r);
        return 1;
    }
    if (KW("记住") || KW("保存步骤") || KW("保存")) {
        const char *r = KW("记住") ? AFTER("记住") : (KW("保存步骤") ? AFTER("保存步骤") : AFTER("保存"));
        while (*r == ' ') r++;
        exTrimTail((char *)r);
        if (r[0]) snprintf(step, (size_t)sz, "save %s", r);
        else snprintf(step, (size_t)sz, "save");
        return 1;
    }
    if (KW("重放") || KW("执行步骤") || KW("跑一遍")) {
        const char *r = KW("重放") ? AFTER("重放") : (KW("执行步骤") ? AFTER("执行步骤") : AFTER("跑一遍"));
        while (*r == ' ') r++;
        exTrimTail((char *)r);
        if (!r[0]) return 0;
        snprintf(step, (size_t)sz, "run %s", r);
        return 1;
    }
    if (KW("等一下") || KW("等待")) { snprintf(step, (size_t)sz, "sleep 800"); return 1; }
#undef KW
#undef AFTER
    return 0;
}

static int exRunDo(const char *sentence, char *out, int sz) {
    if (!sentence || !*sentence) { exSet(out, sz, "{\"ok\":0,\"err\":\"need-do\"}"); return 0; }
    // 按中英文标点切段
    static const char *sep[] = {"，", "。", "；", "、", ",", ";", "!", "！", "?", "？"};
    char buf[900], steps[1000], unknown[200], saveName[80];
    snprintf(buf, sizeof buf, "%s", sentence);
    steps[0] = 0;
    unknown[0] = 0;
    saveName[0] = 0;
    int nsteps = 0;
    char *cur = buf;
    while (*cur) {
        // 找最近的切分点
        char *cut = NULL;
        const char *hitSep = NULL;
        for (unsigned i = 0; i < sizeof sep / sizeof sep[0]; i++) {
            char *p = strstr(cur, sep[i]);
            if (p && (!cut || p < cut)) { cut = p; hitSep = sep[i]; }
        }
        char seg[256];
        if (cut) {
            size_t len = (size_t)(cut - cur);
            if (len > sizeof seg - 1) len = sizeof seg - 1;
            memcpy(seg, cur, len);
            seg[len] = 0;
            cur = cut + strlen(hitSep);
        } else {
            snprintf(seg, sizeof seg, "%s", cur);
            cur += strlen(cur);
        }
        char step[200];
        step[0] = 0;
        if (exMapSeg(seg, step, (int)sizeof step) && step[0]) {
            // 「记住 xxx」不参与执行，等整串跑完再存
            if (!strncmp(step, "save", 4)) {
                snprintf(saveName, sizeof saveName, "%s", step[4] == ' ' ? step + 5 : "刚做的事");
                continue;
            }
            size_t st = strlen(steps);
            size_t need2 = strlen(step) + 2;
            if (st + need2 < sizeof steps) {
                if (st) steps[st++] = '|';
                memcpy(steps + st, step, need2);
                nsteps++;
            }
        } else {
            // 认不出来的一段，记下来原样报给模型
            char t[120];
            snprintf(t, sizeof t, "%s", seg);
            for (char *q = t; *q; q++) if (*q == '\n') *q = ' ';
            while (t[0] == ' ') memmove(t, t + 1, strlen(t));
            if (t[0]) {
                size_t un = strlen(unknown);
                if (un + strlen(t) + 4 < sizeof unknown) {
                    if (un) { memcpy(unknown + un, "、", 3); un += 3; unknown[un] = 0; }
                    snprintf(unknown + un, sizeof unknown - un, "%s", t);
                }
            }
        }
    }
    if (!nsteps) {
        snprintf(out, (size_t)sz, "{\"ok\":0,\"err\":\"not-understood\",\"do\":\"%.200s\",\"unknown\":\"%.120s\"}", sentence, unknown);
        return 0;
    }
    exRunFlow(steps, out, sz);
    if (strstr(out, "\"ok\":1")) {
        // 整串跑完再存步骤（「记住 开蓝牙」这种）
        if (saveName[0]) exRoutineSave(saveName, steps);
        char tmp[1000];
        snprintf(tmp, sizeof tmp, "%s", steps);
        char *save = NULL;
        for (char *t = strtok_r(tmp, "|", &save); t; t = strtok_r(NULL, "|", &save)) exTraceAdd(t);
    }
    return 0;
}

// ---------------- 1.8.45：口语动词归一 ----------------
// 对外只认中国人日常说法（点、上滑、返回、打开…），内部统一映射到执行动词。
// 老的英文动词全部保留为别名，旧步骤串照样能重放。
static void exNormVerb(const char *v, char *out, int sz) {
    struct { const char *cn; const char *en; } M[] = {
        {"看一眼", "elements"}, {"我在哪", "where"}, {"截图", "shot"},
        {"点两下", "double"}, {"双击", "double"},
        {"点中间", "tapcenter"}, {"点屏幕中间", "tapcenter"},
        {"点坐标", "tapxy"},
        {"点", "tap"}, {"长按", "long"},
        {"上滑", "up"}, {"下滑", "down"}, {"左滑", "left"}, {"右滑", "right"}, {"滑动", "swipe"},
        {"往上滚", "scrollup"}, {"往下滚", "scrolldown"},
        {"向上滚", "scrollup"}, {"向下滚", "scrolldown"},
        {"返回", "back"}, {"回桌面", "home"}, {"回到桌面", "home"},
        {"打开", "open"}, {"打开app", "open"},
        {"找", "find"}, {"查找", "find"},
        {"记住", "save"}, {"保存步骤", "save"}, {"保存", "save"},
        {"重放", "run"}, {"执行步骤", "run"}, {"跑一遍", "run"},
        {"我会哪些", "routines"}, {"会哪些", "routines"},
        {"等一下", "sleep"}, {"等待", "sleep"},
        // 1.8.188：多步自动化里「不碰触摸」的几类步骤也得能被中文说出来
        {"播报", "say"}, {"念", "say"}, {"说出来", "say"},
        {"打开链接", "url"}, {"访问", "url"}, {"跳转", "url"},
        {"输入", "input"}, {"填写", "input"},
        {"交给ai", "do"}, {"问ai", "do"},
    };
    out[0] = 0;
    if (!v) return;
    for (unsigned i = 0; i < sizeof M / sizeof M[0]; i++) {
        if (!strcmp(v, M[i].cn)) { snprintf(out, (size_t)sz, "%s", M[i].en); return; }
    }
    snprintf(out, (size_t)sz, "%s", v);   // 不认识的原样传下去（英文别名走这条路）
}

static int exRunFlow(const char *stepsCsv, char *out, int sz) {
    if (!stepsCsv || !stepsCsv[0]) { exSet(out, sz, "{\"ok\":0,\"err\":\"need-steps\"}"); return 0; }
    char *copy = strdup(stepsCsv);
    if (!copy) { exSet(out, sz, "{\"ok\":0,\"err\":\"no-mem\"}"); return 0; }
    char acc[EX_OUT_CAP];
    int n = 0, failed = 0, i = 0;
    acc[0] = 0;
    memset(acc, 0, sizeof acc);
    char *save = NULL;
    char *tok = strtok_r(copy, "|", &save);
    while (tok && failed == 0) {
        i++;
        char one[EX_OUT_CAP];
        while (*tok == ' ') tok++;
        exRunStep(tok, one, (int)sizeof one);
        n += snprintf(acc + n, sizeof acc - (size_t)n,
                      "%s{\"i\":%d,\"step\":\"%s\",\"r\":%s}", n ? "," : "", i, tok, one);
        if (!strstr(one, "\"ok\":1")) failed = 1;
        if (n >= (int)sizeof acc - 200) break;
        tok = strtok_r(NULL, "|", &save);
    }
    free(copy);
    snprintf(out, (size_t)sz, "{\"ok\":%d,\"failed\":%d,\"steps\":[%s]}", failed ? 0 : 1, failed, acc);
    return 0;
}

static int exRunStep(const char *step, char *out, int sz) {
    char work[640], verb[40], rest[560];
    snprintf(work, sizeof work, "%s", step ? step : "");
    char *p = work;
    while (*p == ' ') p++;
    if (!*p) { exSet(out, sz, "{\"ok\":0,\"err\":\"empty-step\"}"); return 0; }
    char *sp = strchr(p, ' ');
    if (sp) {
        *sp = 0;
        snprintf(rest, sizeof rest, "%s", sp + 1);
        while (rest[0] == ' ') memmove(rest, rest + 1, strlen(rest));
    } else rest[0] = 0;

    // 1.8.45：口语动词先归一（点/上滑/返回/打开…），再走下面的执行分支
    exNormVerb(p, verb, (int)sizeof verb);

    if (!strcmp(verb, "where")) return exRunWhere(out, sz);
    if (!strcmp(verb, "home")) return exRunHome(out, sz);
    // 1.8.47：一句话里也能夹「看一眼」
    if (!strcmp(verb, "elements")) return exRunElements(out, sz);
    if (!strcmp(verb, "shot")) {
        int rc = SBScreenShotNow(0, 0, 0);
        snprintf(out, (size_t)sz, "{\"ok\":%d}", rc == 0 ? 1 : 0);
        return 0;
    }
    if (!strcmp(verb, "back")) {
        int rc = SBTouchSwipe(4, 480, 380, 480, 500);
        snprintf(out, (size_t)sz, "{\"ok\":%d,\"gesture\":\"back\"}", rc == 0 ? 1 : 0);
        return 0;
    }
    if (!strcmp(verb, "sleep")) {
        exSleepMs(atoi(rest));
        snprintf(out, (size_t)sz, "{\"ok\":1,\"slept\":%d}", atoi(rest));
        return 0;
    }
    // 1.8.188：多步自动化的四类「非触摸」步骤。
    // 以前 flow 只能 open / tap / act / 手势，配出来的多步有一半跑不了；
    // 这四个补齐后，daemon 侧不需要任何改动，界面把步骤拼成字符串就够。
    if (!strcmp(verb, "wait")) {
        double s = atof(rest);
        if (s < 0) s = 0;
        if (s > 120) s = 120;                  // 单步上限 2 分钟，别把连接占死
        exSleepMs((int)(s * 1000.0));
        snprintf(out, (size_t)sz, "{\"ok\":1,\"waited\":%.1f}", s);
        return 0;
    }
    if (!strcmp(verb, "url")) {
        if (!rest[0]) { exSet(out, sz, "{\"ok\":0,\"err\":\"need-url\"}"); return 0; }
        int rc = SBOpenURLString(rest);
        char esc[600];
        exEscJson(rest, esc, (int)sizeof esc);
        snprintf(out, (size_t)sz, "{\"ok\":%d,\"url\":\"%s\"}", rc ? 1 : 0, esc);
        return 0;
    }
    if (!strcmp(verb, "say")) {
        if (!rest[0]) { exSet(out, sz, "{\"ok\":0,\"err\":\"need-text\"}"); return 0; }
        SBTTSSpeak(rest);
        char esc[600];
        exEscJson(rest, esc, (int)sizeof esc);
        snprintf(out, (size_t)sz, "{\"ok\":1,\"say\":\"%s\"}", esc);
        return 0;
    }
    if (!strcmp(verb, "do")) {
        if (!rest[0]) { exSet(out, sz, "{\"ok\":0,\"err\":\"need-text\"}"); return 0; }
        return exRunDo(rest, out, sz);
    }
    if (!strcmp(verb, "input")) {
        char iapp[96], itxt[200];
        iapp[0] = itxt[0] = 0;
        sscanf(rest, "%95s %199[^\n]", iapp, itxt);
        char *t = itxt;
        while (*t == ' ') t++;
        if (!iapp[0] || !t[0]) { exSet(out, sz, "{\"ok\":0,\"err\":\"need-app-and-text\"}"); return 0; }
        char cmd[400];
        snprintf(cmd, sizeof cmd, "settext %s %s", iapp, t);
        SBAxisExec(cmd);
        char esc[600];
        exEscJson(t, esc, (int)sizeof esc);
        snprintf(out, (size_t)sz, "{\"ok\":1,\"input\":\"%s\",\"app\":\"%s\"}", esc, iapp);
        return 0;
    }
    // 1.8.44：flow / run 里同样支持语义手势
    if (!strcmp(verb, "up") || !strcmp(verb, "down") || !strcmp(verb, "left") || !strcmp(verb, "right") ||
        !strcmp(verb, "scrollup") || !strcmp(verb, "scrolldown") || !strcmp(verb, "tapcenter") ||
        !strcmp(verb, "double") || !strcmp(verb, "long")) {
        double a = 0, b = 0, m = 0;
        sscanf(rest, "%lf %lf %lf", &a, &b, &m);
        return exGesture(verb, a, b, m, out, sz);
    }
    if (!strcmp(verb, "swipe")) {
        double a = 0, b = 0, c = 0, d = 0;
        int ms = 500;
        sscanf(rest, "%lf %lf %lf %lf %d", &a, &b, &c, &d, &ms);
        int rc = SBTouchSwipe(a, b, c, d, ms);
        snprintf(out, (size_t)sz, "{\"ok\":%d,\"gesture\":\"swipe\"}", rc == 0 ? 1 : 0);
        return 0;
    }
    if (!strcmp(verb, "tap")) {
        // 裸坐标走触摸；写成文案（tap 蓝牙）就走 AX 按文案点击（1.8.40）
        double a = 0, b = 0;
        if (sscanf(rest, "%lf %lf", &a, &b) == 2) {
            int rc = SBTouchTap(a, b);
            snprintf(out, (size_t)sz, "{\"ok\":%d,\"gesture\":\"tap\",\"x\":%.0f,\"y\":%.0f}", rc == 0 ? 1 : 0, a, b);
        } else if (rest[0]) {
            return exRunTapq(rest, "", out, sz);
        } else {
            exSet(out, sz, "{\"ok\":0,\"err\":\"need-xy\"}");
        }
        return 0;
    }
    if (!strcmp(verb, "open")) {
        // 1.8.103：flow / do 走的也是这里，成功就把「最后停在哪个 App」记下来
        int rc = exRunOpen(rest, out, sz);
        if (strstr(out, "\"ok\":1") && rest[0]) SBNoteActApp(rest);
        return rc;
    }
    if (!strcmp(verb, "act")) {
        char app[96], text[160];
        app[0] = text[0] = 0;
        sscanf(rest, "%95s %159[^\n]", app, text);
        char *t = text;
        while (*t == ' ') t++;
        return exRunAct(app, t, out, sz);
    }
    if (!strcmp(verb, "find")) {
        char text[256];
        snprintf(text, sizeof text, "%s", rest);
        return exRunFind(text, "", out, sz);
    }
    // 1.8.47：一句话或 flow 里也能「重放 xxx」
    if (!strcmp(verb, "run")) {
        char nm[80], st2[1024];
        snprintf(nm, sizeof nm, "%s", rest);
        if (nm[0] && exRoutineFind(nm, st2, (int)sizeof st2)) return exRunFlow(st2, out, sz);
        exSet(out, sz, "{\"ok\":0,\"err\":\"no-routine\"}");
        return 0;
    }
    exSet(out, sz, "{\"ok\":0,\"err\":\"unknown-step\"}");
    return 0;
}

// ---------------- 1.8.37：通用「看屏」与「App 清单」 ----------------

// ax_out.json → 当前前台 App 的可交互元素清单（文案 + 中心点，最多 12 条）
static int exRunElements(char *out, int sz) {
    char state[16], name[64];
    int pid = 0;
    SBAxisExec("whereami");
    if (!exReadWhere(state, sizeof state, &pid, name, sizeof name)) {
        exSet(out, sz, "{\"ok\":0,\"err\":\"no-where-file\"}");
        return 0;
    }
    if (!strcmp(state, "home")) { exSet(out, sz, "{\"ok\":0,\"err\":\"no-front-app\"}"); return 0; }
    if (pid > 0) {
        char cmd[64];
        snprintf(cmd, sizeof cmd, "ap %d", pid);
        SBAxisExec(cmd);
    }
    SBAxisExec("dump");

    char raw[16384];
    if (!exReadFile(SB_HOME_DIR "/ax_out.json", raw, (int)sizeof raw)) {
        exSet(out, sz, "{\"ok\":0,\"err\":\"no-dump-file\"}");
        return 0;
    }
    double totalN = 0;
    int total = 0;
    if (exJsonNum(raw, "count", &totalN)) total = (int)totalN;

    char items[1100];
    int in = 0, shown = 0;
    items[0] = 0;
    const char *p = raw;
    while ((p = strstr(p, "\"label\":\""))) {
        p += 9;
        char label[120];
        int n = 0;
        while (*p && *p != '"' && n < 119) {
            if (*p == '\\' && p[1]) p++;
            label[n++] = *p++;
        }
        label[n] = 0;
        const char *c = strstr(p, "\"center\":[");
        double cx = 0, cy = 0;
        if (c) sscanf(c + 10, "%lf , %lf", &cx, &cy);
        if (!label[0] || n == 0) continue;
        if (shown >= 12 || in >= (int)sizeof items - 160) break;
        in += snprintf(items + in, sizeof items - (size_t)in, "%s{\"t\":\"%s\",\"x\":%.1f,\"y\":%.1f}",
                       shown ? "," : "", label, cx, cy);
        shown++;
    }
    snprintf(out, (size_t)sz, "{\"ok\":1,\"pid\":%d,\"total\":%d,\"count\":%d,\"items\":[%s]}",
             pid, total, shown, items);
    return 0;
}

static int exRunApps(char *out, int sz) {
    SBAxisExec("apps");
    char raw[4096];
    if (!exReadFile(SB_HOME_DIR "/ax_apps.json", raw, (int)sizeof raw)) {
        exSet(out, sz, "{\"ok\":0,\"err\":\"no-apps-file\"}");
        return 0;
    }
    // 1.8.63：原来把 265 个 App 整坨压给模型，既超长又截断半个汉字。
    // 现在只给总数 + 前 12 个名字，模型要哪个自己点，不够可以再问。
    double totalN = 0;
    int total = exJsonNum(raw, "count", &totalN) ? (int)totalN : 0;
    char list[600];
    int in = 0, shown = 0;
    list[0] = 0;
    const char *p = raw;
    while ((p = strstr(p, "\"name\":\"")) && shown < 12) {
        p += 8;
        char nm[80];
        int n = 0;
        while (*p && *p != '"' && n < 79) {
            if (*p == '\\' && p[1]) p++;
            nm[n++] = *p++;
        }
        nm[n] = 0;
        if (!n) continue;
        in += snprintf(list + in, sizeof list - (size_t)in, "%s\"%s\"", shown ? "," : "", nm);
        shown++;
    }
    snprintf(out, (size_t)sz, "{\"ok\":1,\"count\":%d,\"shown\":%d,\"apps\":[%s]}", total, shown, list);
    return 0;
}

// ---------------- 1.8.37：步骤记忆（同一句请求下次直接重放） ----------------

#define EX_ROUTINES SB_HOME_DIR "/routines.txt"
static char g_trace[1024];
static char g_tracePrev[1024];   // 1.8.42：上一轮的步骤，供「保存刚刚步骤」跨轮使用

// 新一轮请求：把本轮步骤降级成「上一轮」，本轮清空。这样用户分两句说
// 「先打开设置点蓝牙」再「保存刚刚步骤」，第二句还能拿到第一句的步骤。
void SBUiTraceReset(void) {
    if (g_trace[0]) {
        snprintf(g_tracePrev, sizeof g_tracePrev, "%s", g_trace);
        g_trace[0] = 0;
    }
}

static void exTraceAdd(const char *s) {
    if (!s || !*s) return;
    size_t n = strlen(g_trace), add = strlen(s);
    // 1.8.40：连续重复的同一步不再追加（连点两次同一行没有意义）
    if (n) {
        const char *last = g_trace + n;
        while (last > g_trace && last[-1] != '|') last--;
        if ((size_t)((g_trace + n) - last) == add && !memcmp(last, s, add)) return;
    }
    if (n + add + 2 >= sizeof g_trace) return;
    if (n) g_trace[n++] = '|';
    memcpy(g_trace + n, s, add + 1);
}

// 读整个 routines.txt（每行 name \t steps）
static int exRoutineLoad(char *buf, int sz) {
    return exReadFile(EX_ROUTINES, buf, sz);
}

static int exRoutineFind(const char *name, char *steps, int sz) {
    char all[4096];
    steps[0] = 0;
    if (!exRoutineLoad(all, (int)sizeof all)) return 0;
    char *save = NULL;
    char *line = strtok_r(all, "\n", &save);
    while (line) {
        char *tab = strchr(line, '\t');
        if (tab) {
            *tab = 0;
            if (!strcmp(line, name)) {
                snprintf(steps, (size_t)sz, "%s", tab + 1);
                return 1;
            }
        }
        line = strtok_r(NULL, "\n", &save);
    }
    return 0;
}

// 保存/覆盖一条步骤（name 与 steps 都做过换行/制表符清洗）
static int exRoutineSave(const char *name, const char *steps) {
    if (!name || !*name || !steps || !*steps) return 0;
    char all[4096], out[4608];
    exRoutineLoad(all, (int)sizeof all);

    // 先按名字过滤掉旧条目
    int kept = 0;
    out[0] = 0;
    char *save = NULL;
    char *line = strtok_r(all, "\n", &save);
    while (line) {
        char *tab = strchr(line, '\t');
        if (tab) {
            *tab = 0;
            if (strcmp(line, name)) {
                int n = (int)strlen(out);
                n += snprintf(out + n, sizeof out - (size_t)n, "%s\t%s\n", line, tab + 1);
                kept++;
            }
        }
        line = strtok_r(NULL, "\n", &save);
    }
    int n = (int)strlen(out);
    snprintf(out + n, sizeof out - (size_t)n, "%s\t%s\n", name, steps);
    FILE *f = fopen(EX_ROUTINES, "w");
    if (!f) return 0;
    fputs(out, f);
    fclose(f);
    SBLogSync("ROUTINE save <%s> kept=%d steps=%s", name, kept, steps);
    return 1;
}

// 名字清单（给系统提示用），形如「看无线、发朋友圈」
id SBRoutineNamesCSV(void) {
    char all[4096];
    if (!exRoutineLoad(all, (int)sizeof all)) return nil;
    char buf[600];
    size_t used = 0;
    int cnt = 0;
    buf[0] = 0;
    char *save = NULL;
    char *line = strtok_r(all, "\n", &save);
    while (line && cnt < 12) {
        char *tab = strchr(line, '\t');
        if (tab) {
            *tab = 0;
            size_t n = strlen(line);
            if (used + n + 4 >= sizeof buf) break;
            if (used) { memcpy(buf + used, "、", 3); used += 3; }
            memcpy(buf + used, line, n);
            used += n;
            buf[used] = 0;
            cnt++;
        }
        line = strtok_r(NULL, "\n", &save);
    }
    if (!cnt) return nil;
    return SBStr(buf);
}

// 把本轮已执行的动作拼成步骤串（供 save 省略 steps 时使用）
static const char *exTrace(void) { return g_trace; }

// 1.8.42：给回灌文本用的上下文——当前前台 App + 本轮已做 + 上一轮做过。
// 模型据此知道「现在在哪个 App、走到第几步」，同一个 App 内多步不至于断片。
int SBUiContextText(char *buf, int sz) {
    if (!buf || sz <= 2) return 0;
    char state[16], name[64];
    int pid = 0;
    SBAxisExec("whereami");
    if (!exReadWhere(state, sizeof state, &pid, name, sizeof name)) {
        snprintf(buf, (size_t)sz, "前台=未知");
        return 0;
    }
    if (!strcmp(state, "home")) snprintf(buf, (size_t)sz, "前台=桌面");
    else snprintf(buf, (size_t)sz, "前台=%s", name);
    int n = (int)strlen(buf);
    if (g_trace[0] && n < sz - 12)
        n += snprintf(buf + n, (size_t)(sz - n), " 本轮=%s", g_trace);
    else if (n < sz - 12)
        n += snprintf(buf + n, (size_t)(sz - n), " 本轮=无");
    if (g_tracePrev[0] && n < sz - 14)
        snprintf(buf + n, (size_t)(sz - n), " 上一轮=%s", g_tracePrev);
    return 1;
}

// 从动作 JSON 里取 "steps"：支持 ["a","b"] 数组，也支持 "a|b" 这种单串（1.8.40）
static void exStepsFromJson(const char *json, char *steps, int sz) {
    steps[0] = 0;
    if (!json) return;
    const char *sp = strstr(json, "\"steps\"");
    if (!sp) return;
    const char *p = strchr(sp, ':');
    if (!p) return;
    p++;
    while (*p == ' ') p++;
    int n = 0;
    if (*p == '[') {
        const char *q = p + 1;
        while (*q && *q != ']' && n < sz - 2) {
            if (*q == '"') {
                q++;
                if (n) steps[n++] = '|';
                while (*q && *q != '"' && n < sz - 2) {
                    if (*q == '\\' && q[1]) q++;
                    steps[n++] = *q++;
                }
                if (*q == '"') q++;
            } else q++;
        }
    } else if (*p == '"') {
        p++;
        while (*p && *p != '"' && n < sz - 1) {
            if (*p == '\\' && p[1]) p++;
            steps[n++] = *p++;
        }
    }
    steps[n] = 0;
}

// 步骤串里连续重复的段去掉（"home|home|open 设置" → "home|open 设置"）
static void exStepsDedupe(const char *in, char *out, int sz) {
    char buf[1200];
    snprintf(buf, sizeof buf, "%s", in ? in : "");
    int n = 0;
    out[0] = 0;
    char *save = NULL;
    char *seg = strtok_r(buf, "|", &save);
    char prev[220];
    prev[0] = 0;
    while (seg) {
        if (seg[0] && strcmp(seg, prev)) {
            n += snprintf(out + n, (size_t)(sz - n), "%s%s", n ? "|" : "", seg);
            snprintf(prev, sizeof prev, "%s", seg);
        }
        seg = strtok_r(NULL, "|", &save);
    }
}

// ---------------- 对外入口 ----------------

// json 是模型下发的那一整行动作对象，例如
// {"action":"ui","verb":"tap","text":"设置"} 或 {"action":"ui","verb":"flow","steps":["open 设置","act 设置 无线局域网"]}
int SBUiExec(const char *json, char *out, int outSz) {
    if (!json || !*json || !out || outSz <= 0) return 0;
    out[0] = 0;
    char verb[32], text[256], app[96];
    verb[0] = text[0] = app[0] = 0;
    // 1.8.47：模型可以只写 {"action":"ui","do":"打开设置，点蓝牙"}，说人话就行
    if (!exJsonStr(json, "verb", verb, sizeof verb) || !verb[0]) {
        char doText[512];
        doText[0] = 0;
        if (exJsonStr(json, "do", doText, sizeof doText) && doText[0]) {
            snprintf(verb, sizeof verb, "%s", "do");
            snprintf(text, sizeof text, "%s", doText);
        } else {
            exSet(out, outSz, "{\"ok\":0,\"err\":\"need-verb\"}");
            return 0;
        }
    }
    // 1.8.45：口语动词归一（点/上滑/返回/打开/记住/重放…），英文别名继续可用
    {
        char vnorm[32];
        exNormVerb(verb, vnorm, (int)sizeof vnorm);
        snprintf(verb, sizeof verb, "%s", vnorm);
    }
    exJsonStr(json, "text", text, sizeof text);
    exJsonStr(json, "app", app, sizeof app);
    double x = 0, y = 0, x2 = 0, y2 = 0, ms = 500;
    exJsonNum(json, "x", &x);
    exJsonNum(json, "y", &y);
    exJsonNum(json, "x2", &x2);
    exJsonNum(json, "y2", &y2);
    exJsonNum(json, "ms", &ms);

    SBLogSync("UI exec verb=%s text=%s app=%s", verb, text, app);

    // 1.8.37：通用「看」——元素清单与 App 清单，与具体 App 无关
    if (!strcmp(verb, "elements")) { exRunElements(out, outSz); return 0; }
    if (!strcmp(verb, "apps")) { exRunApps(out, outSz); return 0; }
    // 1.8.47：一句话意图
    if (!strcmp(verb, "do")) { exRunDo(text, out, outSz); return 0; }
    // 1.8.42：调试用——ctx 看上下文状态，ctxreset 模拟「新一句请求」
    if (!strcmp(verb, "ctx")) {
        char c[900];
        SBUiContextText(c, (int)sizeof c);
        snprintf(out, (size_t)outSz, "{\"ok\":1,\"ctx\":\"%s\"}", c);
        return 0;
    }
    if (!strcmp(verb, "ctxreset")) {
        SBUiTraceReset();
        snprintf(out, (size_t)outSz, "{\"ok\":1,\"reset\":1}");
        return 0;
    }
    if (!strcmp(verb, "routines")) {
        char all[4096], buf[600];
        int in = 0;
        buf[0] = 0;
        if (exRoutineLoad(all, (int)sizeof all)) {
            char *save = NULL;
            char *line = strtok_r(all, "\n", &save);
            while (line && in < (int)sizeof buf - 80) {
                char *tab = strchr(line, '\t');
                if (tab) {
                    *tab = 0;
                    in += snprintf(buf + in, sizeof buf - (size_t)in, "%s\"%s\"", in ? "," : "", line);
                }
                line = strtok_r(NULL, "\n", &save);
            }
        }
        snprintf(out, (size_t)outSz, "{\"ok\":1,\"routines\":[%s]}", buf);
        return 0;
    }
    if (!strcmp(verb, "save")) {
        char name[64], steps[1024], norm[1200];
        name[0] = steps[0] = 0;
        exJsonStr(json, "name", name, sizeof name);
        exStepsFromJson(json, steps, (int)sizeof steps);
        // 没给 steps：优先本轮轨迹；本轮为空就退回上一轮轨迹（用户分两句说的情况）
        if (!steps[0]) {
            snprintf(steps, sizeof steps, "%s", exTrace());
            if (!steps[0]) snprintf(steps, sizeof steps, "%s", g_tracePrev);
        }
        if (!name[0] || !steps[0]) {
            exSet(out, outSz, "{\"ok\":0,\"err\":\"need-name-and-steps\"}");
            return 0;
        }
        exStepsDedupe(steps, norm, (int)sizeof norm);
        int okk = exRoutineSave(name, norm);
        snprintf(out, (size_t)outSz, "{\"ok\":%d,\"saved\":\"%s\",\"steps\":\"%s\"}", okk, name, norm);
        return 0;
    }
    if (!strcmp(verb, "run")) {
        char name[64], steps[1024];
        name[0] = 0;
        exJsonStr(json, "name", name, sizeof name);
        if (!name[0]) { exSet(out, outSz, "{\"ok\":0,\"err\":\"need-name\"}"); return 0; }
        if (!exRoutineFind(name, steps, (int)sizeof steps)) {
            snprintf(out, (size_t)outSz, "{\"ok\":0,\"err\":\"no-routine\",\"name\":\"%s\"}", name);
            return 0;
        }
        exRunFlow(steps, out, outSz);
        return 0;
    }

    // 1.8.188：顶层也支持「不碰触摸」的四类动作。单步任务和界面里的手动测试都走这里。
    if (!strcmp(verb, "wait")) {
        if (ms < 0) ms = 0;
        if (ms > 120000) ms = 120000;
        exSleepMs((int)ms);
        snprintf(out, (size_t)outSz, "{\"ok\":1,\"waited_ms\":%d}", (int)ms);
        return 0;
    }
    if (!strcmp(verb, "url")) {
        char u[512];
        u[0] = 0;
        if (!exJsonStr(json, "url", u, sizeof u) || !u[0]) snprintf(u, sizeof u, "%s", text);
        if (!u[0]) { exSet(out, outSz, "{\"ok\":0,\"err\":\"need-url\"}"); return 0; }
        int rc = SBOpenURLString(u);
        char esc[600];
        exEscJson(u, esc, (int)sizeof esc);
        snprintf(out, (size_t)outSz, "{\"ok\":%d,\"url\":\"%s\"}", rc ? 1 : 0, esc);
        return 0;
    }
    if (!strcmp(verb, "say")) {
        if (!text[0]) { exSet(out, outSz, "{\"ok\":0,\"err\":\"need-text\"}"); return 0; }
        SBTTSSpeak(text);
        snprintf(out, (size_t)outSz, "{\"ok\":1,\"said\":1}");
        return 0;
    }
    if (!strcmp(verb, "input")) {
        if (!text[0]) { exSet(out, outSz, "{\"ok\":0,\"err\":\"need-text\"}"); return 0; }
        char cmd[400];
        snprintf(cmd, sizeof cmd, "settext %s %s", app, text);
        SBAxisExec(cmd);
        char esc[600];
        exEscJson(text, esc, (int)sizeof esc);
        snprintf(out, (size_t)outSz, "{\"ok\":1,\"input\":\"%s\"}", esc);
        return 0;
    }

    // 1.8.44：语义手势单独就能执行，不必算坐标
    if (!strcmp(verb, "up") || !strcmp(verb, "down") || !strcmp(verb, "left") || !strcmp(verb, "right") ||
        !strcmp(verb, "scrollup") || !strcmp(verb, "scrolldown") || !strcmp(verb, "tapcenter") ||
        !strcmp(verb, "double") || !strcmp(verb, "long")) {
        exGesture(verb, x, y, ms, out, outSz);
        if (strstr(out, "\"ok\":1")) exTraceAdd(verb);
        return 0;
    }

    // 动作类：成功才记进轨迹，供 save 使用
    char step[220];
    step[0] = 0;
    if (!strcmp(verb, "open")) snprintf(step, sizeof step, "open %s", app);
    else if (!strcmp(verb, "tap")) snprintf(step, sizeof step, "tap %s", text);
    else if (!strcmp(verb, "act")) snprintf(step, sizeof step, "act %s %s", app, text);
    else if (!strcmp(verb, "tapxy")) snprintf(step, sizeof step, "tap %.0f %.0f", x, y);
    else if (!strcmp(verb, "swipe")) snprintf(step, sizeof step, "swipe %.0f %.0f %.0f %.0f %d", x, y, x2, y2, (int)ms);
    else if (!strcmp(verb, "home")) snprintf(step, sizeof step, "home");
    else if (!strcmp(verb, "back")) snprintf(step, sizeof step, "back");
    else if (!strcmp(verb, "search")) snprintf(step, sizeof step, "search %s %s", app, text);

    // 1.8.56：舞台动词已下线

    if (!strcmp(verb, "where")) { exRunWhere(out, outSz); return 0; }
    if (!strcmp(verb, "home")) { exRunHome(out, outSz); goto trace; }
    if (!strcmp(verb, "shot")) {
        int rc = SBScreenShotNow(0, 0, 0);
        snprintf(out, (size_t)outSz, "{\"ok\":%d,\"verb\":\"shot\"}", rc == 0 ? 1 : 0);
        return 0;
    }
    if (!strcmp(verb, "find")) { exRunFind(text, app, out, outSz); return 0; }
    if (!strcmp(verb, "tap")) { exRunTapq(text, app, out, outSz); goto trace; }
    if (!strcmp(verb, "act")) { exRunAct(app, text, out, outSz); goto trace; }
    if (!strcmp(verb, "open")) { exRunOpen(app, out, outSz); goto trace; }
    if (!strcmp(verb, "search")) { exRunSearch(app, text, out, outSz); goto trace; }
    if (!strcmp(verb, "back")) {
        int rc = SBTouchSwipe(4, 480, 380, 480, 500);
        snprintf(out, (size_t)outSz, "{\"ok\":%d,\"verb\":\"back\"}", rc == 0 ? 1 : 0);
        goto trace;
    }
    if (!strcmp(verb, "swipe")) {
        int rc = SBTouchSwipe(x, y, x2, y2, (int)ms);
        snprintf(out, (size_t)outSz, "{\"ok\":%d,\"verb\":\"swipe\"}", rc == 0 ? 1 : 0);
        goto trace;
    }
    if (!strcmp(verb, "tapxy")) {
        int rc = SBTouchTap(x, y);
        snprintf(out, (size_t)outSz, "{\"ok\":%d,\"verb\":\"tapxy\",\"x\":%.0f,\"y\":%.0f}", rc == 0 ? 1 : 0, x, y);
        goto trace;
    }
    if (!strcmp(verb, "flow")) {
        char steps[1024], norm[1200];
        exStepsFromJson(json, steps, (int)sizeof steps);
        exStepsDedupe(steps, norm, (int)sizeof norm);
        exRunFlow(norm, out, outSz);
        return 0;
    }
    if (!strcmp(verb, "ocr")) {
        exSet(out, outSz, "{\"ok\":0,\"err\":\"no-ocr-on-device\",\"hint\":\"识屏在 PC 侧；设备内只能用 elements/find/tap\"}");
        return 0;
    }
    snprintf(out, (size_t)outSz, "{\"ok\":0,\"err\":\"unknown-verb\",\"verb\":\"%s\"}", verb);
    return 0;

trace:
    if (step[0] && strstr(out, "\"ok\":1")) {
        exTraceAdd(step);
        // 1.8.101：记下"手机最后停在哪"，供下一句 prompt 用（跨句别再跳 App）
        if (!strcmp(verb, "open") && app[0]) SBNoteActApp(app);
        else if (!strcmp(verb, "home")) SBNoteActApp("");
    }
    return 0;
}
