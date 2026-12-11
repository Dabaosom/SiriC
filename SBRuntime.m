//  SBRuntime.m —— Phase 2：Execution Runtime
//  只做四件事：工具是否存在 → 参数是否合法 → 调用真实能力 → 返回统一 JSON。
//  绝不理解自然语言、绝不自己排执行顺序、绝不伪造成功。

#import "SiriBridge.h"
#import <objc/runtime.h>
#import <objc/message.h>
#include <string.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>
#include <sys/stat.h>
#include <dlfcn.h>

// 1.8.190：OCR 已搬到 daemon（sbd）里执行，这里只负责发请求和降级。
// 契约与原来的 SBAVisionOCR 完全一致：传 JPEG 路径，回一段 JSON，返回 1/0。
// 为什么搬：Vision 调用链极深（SpringBoard 崩过一次 ___chkstk_darwin 栈溢出），
// 模型首次加载的内存峰值也顶 jetsam 线。搬到 daemon 后崩也只崩自己。
// daemon 没起来 / 超时一律返回空结果 + error，绝不让调用方卡住 ——
// 这是方案里明确的降级承诺：OCR 可以暂时没有，但不能把桌面拖死。
static int sbdOcrCall(const char *jpgPath, int ptW, int ptH, int maxItems, char *json, int jsonSz) {
    if (!json || jsonSz < 128) return 0;
    json[0] = 0;
    if (!jpgPath || !jpgPath[0]) {
        snprintf(json, jsonSz, "{\"count\":0,\"items\":[],\"error\":\"NO_IMAGE\"}");
        return 0;
    }
    if (maxItems <= 0) maxItems = 40;

    char req[1024];
    snprintf(req, sizeof req,
             "{\"op\":\"ocr\",\"path\":\"%s\",\"w\":%d,\"h\":%d,\"max\":%d}",
             jpgPath, ptW, ptH, maxItems);

    // 12 秒：首次 OCR 要加载模型，冷启动 1~3 秒，给足余量但仍会超时返回。
    int ok = SBDReq(req, json, jsonSz, 12000);
    if (!ok || !json[0]) {
        snprintf(json, jsonSz,
                 "{\"count\":0,\"items\":[],\"error\":\"OCR_DAEMON_UNAVAILABLE\"}");
        SBLogSync("RT ocr: daemon unavailable");
        return 0;
    }
    if (strstr(json, "\"error\"")) {
        SBLogSync("RT ocr: daemon returned error");
        return 0;
    }
    return 1;
}

// 1.8.130：给 input_text 用的「截图 + OCR」原子操作。
// 输入框的编辑菜单是浮层，必须现拍一张才能看清「粘贴」在哪。
static int rtShotAndOCR(char *ocrJson, int ocrSz, int maxItems) {
    const char *jpgPath = SB_HOME_DIR "/shot.jpg";
    const char *cmdPath = SB_HOME_DIR "/screen.cmd";
    unlink(jpgPath);
    FILE *cf = fopen(cmdPath, "w");
    if (!cf) return 0;
    fprintf(cf, "shot 860 1864\n");
    fclose(cf);
    int got = 0;
    for (int i = 0; i < 30; i++) {
        usleep(100000);
        struct stat stq;
        if (stat(jpgPath, &stq) == 0 && stq.st_size > 2000) { got = 1; break; }
    }
    if (!got) {
        unlink(cmdPath);
        SBLogSync("RT rtShotAndOCR: shot timeout");
        return 0;
    }
    return sbdOcrCall(jpgPath, 430, 932, maxItems, ocrJson, ocrSz);
}

// 极简 JSON 取值：只处理一层的 "key" : "value"
static const char *rtJsonStr(const char *json, const char *key, char *buf, int sz) {    if (buf && sz > 0) buf[0] = 0;
    if (!json || !key) return NULL;
    char pat[64];
    snprintf(pat, sizeof pat, "\"%s\"", key);
    const char *p = strstr(json, pat);
    if (!p) return NULL;
    p += strlen(pat);
    while (*p == ' ' || *p == '\t' || *p == '\n' || *p == '\r') p++;
    if (*p != ':') return NULL;
    p++;
    while (*p == ' ' || *p == '\t' || *p == '\n' || *p == '\r') p++;
    if (*p != '"') return NULL;
    p++;
    int used = 0;
    while (*p && *p != '"' && used < sz - 1) {
        if (*p == '\\' && p[1]) {
            p++;
            if (*p == 'n') buf[used++] = '\n';
            else buf[used++] = *p;
            p++;
            continue;
        }
        buf[used++] = *p++;
    }
    buf[used] = 0;
    return buf;
}

// 极简 JSON 取整数：只处理一层的 "key" : 123
static int rtJsonInt(const char *json, const char *key, int defv) {
    if (!json || !key) return defv;
    char pat[64];
    snprintf(pat, sizeof pat, "\"%s\"", key);
    const char *p = strstr(json, pat);
    if (!p) return defv;
    p += strlen(pat);
    while (*p == ' ' || *p == '\t') p++;
    if (*p != ':') return defv;
    p++;
    while (*p == ' ' || *p == '\t') p++;
    if (*p < '0' || *p > '9') {
        if (*p == '-') return atoi(p);
        return defv;
    }
    return atoi(p);
}

// FNV-1a 32：任务名 -> 稳定 id，同名任务总是覆盖同一条
static unsigned rtHash(const char *s) {
    unsigned h = 2166136261u;
    if (!s) return h;
    while (*s) { h ^= (unsigned char)*s++; h *= 16777619u; }
    return h;
}

// 从 p 指向的引号开始读一个 JSON 字符串，返回其后位置
static __attribute__((unused)) const char *rtReadStr(const char *p, char *out, int sz) {
    if (out && sz > 0) out[0] = 0;
    if (!p || *p != '"') return p;
    p++;
    int u = 0;
    while (*p && *p != '"') {
        if (*p == '\\' && p[1]) {
            p++;
            char c = *p;
            if (c == 'n') c = ' ';
            if (c == 't') c = ' ';
            if (u < sz - 1) out[u++] = c;
            p++;
            continue;
        }
        if (u < sz - 1) out[u++] = *p;
        p++;
    }
    if (*p == '"') p++;
    if (out && sz > 0) out[u < sz ? u : sz - 1] = 0;
    return p;
}

static void rtEsc(const char *in, char *out, int sz) {
    if (!out || sz <= 0) return;
    int u = 0;
    for (const char *p = in; p && *p && u < sz - 8; p++) {
        unsigned char c = (unsigned char)*p;
        if (c == '"' || c == '\\') { out[u++] = '\\'; out[u++] = (char)c; }
        else if (c == '\n' || c == '\r' || c == '\t') { out[u++] = ' '; }
        else if (c < 0x20) { }
        else out[u++] = (char)c;
    }
    out[u] = 0;
}

// 读一个数字型参数（坐标用）
static int rtJsonNum(const char *json, const char *key, double *out) {
    if (!json || !key || !out) return 0;
    char pat[64];
    snprintf(pat, sizeof pat, "\"%s\"", key);
    const char *p = strstr(json, pat);
    if (!p) return 0;
    p += strlen(pat);
    while (*p == ' ' || *p == '\t' || *p == '\n' || *p == '\r') p++;
    if (*p != ':') return 0;
    p++;
    while (*p == ' ' || *p == '\t' || *p == '\n' || *p == '\r') p++;
    char *end = NULL;
    double v = strtod(p, &end);
    if (!end || end == p) return 0;
    *out = v;
    return 1;
}

// 从 daemon 的 jobs 回包里按任务名解析出 id。
// 口语场景用户只说得出「起床看天气」，说不出 siri_1a2b3c4d，所以删除/开关必须支持按名字。
// 只做字符串扫描，工作线程里照样安全（不碰 NSJSONSerialization）。
static int rtFindIdByName(const char *js, const char *want, char *out, int outSz) {
    if (!js || !want || !*want || !out || outSz <= 0) return 0;
    out[0] = 0;
    const char *p = strstr(js, "\"brief\":");
    p = p ? p : js;
    p = strchr(p, '[');
    if (!p) return 0;

    char hit[64] = { 0 };
    char part[64] = { 0 };
    while ((p = strstr(p, "{\"id\":\"")) != NULL) {
        const char *ids = p + 7;
        const char *ide = strchr(ids, '"');
        if (!ide) break;
        int ilen = (int)(ide - ids);
        if (ilen <= 0 || ilen >= 64) { p = ide; continue; }
        char id[64];
        memcpy(id, ids, ilen);
        id[ilen] = 0;

        // name 必须落在同一个对象内：出现在下一个 {"id":" 之前
        const char *nextObj = strstr(ide, "{\"id\":\"");
        const char *nm = strstr(ide, "\"name\":\"");
        char nmbuf[128] = { 0 };
        if (nm && (!nextObj || nm < nextObj)) {
            const char *ns = nm + 8;
            int k = 0;
            while (*ns && *ns != '"' && k < 127) {
                if (*ns == '\\' && ns[1]) ns++;
                nmbuf[k++] = *ns++;
            }
            nmbuf[k] = 0;
        }
        if (nmbuf[0]) {
            if (!strcmp(nmbuf, want)) {
                if (!hit[0]) snprintf(hit, sizeof hit, "%s", id);
            } else if (!part[0] && strlen(nmbuf) >= 2 &&
                       (strstr(nmbuf, want) || strstr(want, nmbuf))) {
                snprintf(part, sizeof part, "%s", id);
            }
        }
        p = ide;
    }
    if (hit[0]) { snprintf(out, outSz, "%s", hit); return 1; }
    if (part[0]) { snprintf(out, outSz, "%s", part); return 1; }
    return 0;
}


static int rtFrontPid(void) {
    Class ac = objc_getClass("SBApplicationController");
    Class ws = objc_getClass("SBWorkspace");
    SEL rs = sel_registerName("respondsToSelector:");
    id inst = nil, app = nil;

    if (ac) {
        SEL sh = sel_registerName("sharedInstance");
        if (((BOOL (*)(id, SEL, SEL))objc_msgSend)((id)ac, rs, sh))
            inst = ((id (*)(id, SEL))objc_msgSend)((id)ac, sh);
    }
    if (inst) {
        SEL fm = sel_registerName("frontmostApplication");
        if (((BOOL (*)(id, SEL, SEL))objc_msgSend)(inst, rs, fm))
            app = ((id (*)(id, SEL))objc_msgSend)(inst, fm);
    }
    if (!app && ws) {
        SEL mw = sel_registerName("mainWorkspace");
        if (((BOOL (*)(id, SEL, SEL))objc_msgSend)((id)ws, rs, mw)) {
            id w = ((id (*)(id, SEL))objc_msgSend)((id)ws, mw);
            if (w) {
                SEL fm = sel_registerName("frontmostApplication");
                if (((BOOL (*)(id, SEL, SEL))objc_msgSend)(w, rs, fm))
                    app = ((id (*)(id, SEL))objc_msgSend)(w, fm);
            }
        }
    }
    SBLogSync("RT frontpid ac=%d inst=%d app=%d", ac ? 1 : 0, inst ? 1 : 0, app ? 1 : 0);
    if (!app) return 0;

    SEL sp = sel_registerName("processIdentifier");
    if (((BOOL (*)(id, SEL, SEL))objc_msgSend)(app, rs, sp))
        return (int)((int (*)(id, SEL))objc_msgSend)(app, sp);
    SEL sp2 = sel_registerName("pid");
    if (((BOOL (*)(id, SEL, SEL))objc_msgSend)(app, rs, sp2))
        return (int)((int (*)(id, SEL))objc_msgSend)(app, sp2);
    return 0;
}

static void rtOut(char *out, int sz, int taskId, const char *status,
                  const char *resultJson, const char *errCode, const char *errMsg) {
    if (!out || sz <= 0) return;
    char tid[24];
    snprintf(tid, sizeof tid, "task_%d", taskId);
    if (errCode) {
        snprintf(out, (size_t)sz,
            "{\"task_id\":\"%s\",\"status\":\"%s\",\"result\":null,"
            "\"error\":{\"code\":\"%s\",\"message\":\"%s\"}}",
            tid, status, errCode, errMsg ? errMsg : "");
    } else {
        snprintf(out, (size_t)sz,
            "{\"task_id\":\"%s\",\"status\":\"%s\",\"result\":%s,\"error\":null}",
            tid, status, resultJson ? resultJson : "{}");
    }
}

int SBRunTool(const char *name, const char *argsJson, int taskId, char *out, int sz) {
    if (!out || sz <= 0) return 0;
    if (!name || !*name) {
        rtOut(out, sz, taskId, "failed", NULL, "BAD_TOOL", "tool name empty");
        return 0;
    }
    if (!SBRegExists(name)) {
        SBLogSync("RT tool=%s unknown", name);
        rtOut(out, sz, taskId, "failed", NULL, "UNKNOWN_TOOL", name);
        return 0;
    }

    // 1.8.212：动作类工具原地打转拦截。
    // 19:48:52~19:50:48 在美团里把 search_in_app(美团,环保) 连调 4 次，拼多多那次找了 3 次剪刀，
    // 根因是 OCR 一直失败、模型拿不到屏幕内容，就一遍遍重来。这里对「有副作用的工具」
    // 统计最近 8 次调用的签名，同一签名第 3 次出现就拒掉，逼模型换策略或收尾。
    // screenshot / ocr_screen / find_element 属于取信息，不拦。
    if (!strcmp(name, "open_app") || !strcmp(name, "search_in_app") ||
        !strcmp(name, "tap_screen") || !strcmp(name, "input_text") ||
        !strcmp(name, "swipe_screen") || !strcmp(name, "launch_url")) {
        static char ring[8][200];
        static int ridx = 0;
        char sig[200];
        snprintf(sig, sizeof sig, "%s|%.160s", name, argsJson ? argsJson : "");
        int cnt = 0;
        for (int i = 0; i < 8; i++) if (!strcmp(ring[i], sig)) cnt++;
        // 1.8.215：搜索/开 App 是幂等动作，重复一次只会把已经点进去的页面顶掉
        // （20:06:43 已经在"冰糖心苹果"详情页，20:06:51 又搜一次"苹果"，被打回列表）。
        // 这两类第 2 次就拦；点击/输入保留 3 次余量（同一位置连点是双击、连输是改错）。
        int lim = (!strcmp(name, "search_in_app") || !strcmp(name, "open_app")) ? 1 : 2;
        if (cnt >= lim) {
            SBLogSync("RT repeat block %s cnt=%d sig=%s", name, cnt + 1, sig);
            rtOut(out, sz, taskId, "failed", NULL, "REPEAT_BLOCKED",
                  "这个动作刚才已经做过一次了，页面就在你面前：直接看当前 OCR 结果继续，或者告诉我做不到，不要重新搜索");
            return 0;
        }
        snprintf(ring[ridx], sizeof ring[0], "%s", sig);
        ridx = (ridx + 1) % 8;
    }

    if (!strcmp(name, "open_app")) {
        char bid[128], nm[128];
        rtJsonStr(argsJson, "bundle_id", bid, (int)sizeof bid);
        rtJsonStr(argsJson, "app_name", nm, (int)sizeof nm);
        if (!bid[0] && !nm[0]) {
            rtOut(out, sz, taskId, "failed", NULL, "BAD_ARGS", "bundle_id required");
            return 0;
        }
        SBLogSync("RT open_app bid=<%s> name=<%s>", bid, nm);
        BOOL ok = NO;
        if (bid[0]) ok = SBOpenAppID(bid);
        // bundle id 不合法（不含点）时，只有这种情况下才退回按名字打开；
        // 这是参数修正，不是意图解释。
        if (!ok && nm[0]) ok = SBOpenAppNamed(nm);
        if (!ok && bid[0] && !strchr(bid, '.')) ok = SBOpenAppNamed(bid);

        // 2026-12-10：把"盲等 1.2 秒再补发一次"换成"等前台真的切过去"。
        // 有合法 bundleId 就先等 SBWaitFront（80ms 一轮），快机立刻返回、慢机自动多等；
        // 等不到才补发一次 open —— SpringBoard 冷启动时 LSApplicationWorkspace 是冷的，
        // 那条失败并不代表 App 打不开，所以仍然保留一次兜底，只是不再固定睡 1.2 秒。
        // 按名字打开没有可等的目标，保留短固定等待。重试次数仍是硬上限 1 次。
        int retried = 0;
        if (!ok) {
            if (bid[0] && strchr(bid, '.')) {
                ok = SBWaitFront(bid, 2400);
                SBLogSync("RT open_app waitFront ok=%d", (int)ok);
                if (!ok) {
                    ok = SBOpenAppID(bid);
                    SBLogSync("RT open_app resend ok=%d", (int)ok);
                }
            } else {
                usleep(600000);
                if (bid[0]) ok = SBOpenAppNamed(bid);
                else if (nm[0]) ok = SBOpenAppNamed(nm);
                SBLogSync("RT open_app named retry ok=%d", (int)ok);
            }
            retried = 1;
        }

        if (!ok) {
            rtOut(out, sz, taskId, "failed", NULL, "APP_LAUNCH_FAILED",
                  "Application launch failed after 2 attempts");
            return 0;
        }
        char res[320];
        snprintf(res, sizeof res,
                 "{\"app_opened\":true,\"bundle_id\":\"%s\",\"retried\":%s}",
                 bid[0] ? bid : "", retried ? "true" : "false");
        rtOut(out, sz, taskId, "success", res, NULL, NULL);
        return 1;
    }

    // Phase 5 第一个迁移模块：截图（只读）
    // 不碰 AX。走 SBScreen 已验证的渲染服务器链路：投 screen.cmd → sc 线程出图 → 读 shot.jpg。
    // 坐标口径是点（pt），与 tap_screen 保持一致。
    if (!strcmp(name, "screenshot")) {
        int tw = 0, th = 0;
        const char *wp = strstr(argsJson ? argsJson : "", "\"width\"");
        if (wp) { const char *c = strchr(wp, ':'); if (c) { int v = atoi(c + 1); if (v > 0) tw = v; } }
        const char *hp = strstr(argsJson ? argsJson : "", "\"height\"");
        if (hp) { const char *c = strchr(hp, ':'); if (c) { int v = atoi(c + 1); if (v > 0) th = v; } }
        SBLogSync("RT screenshot req=%dx%d", tw, th);

        const char *jpgPath = SB_HOME_DIR "/shot.jpg";
        const char *cmdPath = SB_HOME_DIR "/screen.cmd";

        // 先删旧图，用「文件重新出现」判定本轮完成，避免读到上一轮残留
        unlink(jpgPath);

        FILE *cf = fopen(cmdPath, "w");
        if (!cf) {
            SBLogSync("RT screenshot: cannot write screen.cmd");
            rtOut(out, sz, taskId, "failed", NULL, "SHOT_CMD_WRITE_FAILED", "cannot write screen.cmd");
            return 0;
        }
        if (tw > 0 && th > 0) fprintf(cf, "shot %d %d\n", tw, th);
        // 显式指定默认尺寸：不能用裸 shot。
        // ocr_screen 会用 shot 860 1864 把 sc 线程的默认值改掉，裸 shot 之后就会出 860 宽的图，
        // 而调用方仍按 430 点算坐标，必然算错。这里把 430x932 钉死。
        else fprintf(cf, "shot 430 932\n");
        fclose(cf);

        // 3 秒上限：sc 线程 300ms 轮询一次，出图实测 268ms
        // 判完成必须看「大小」而不是「文件存在」：截图线程是先 fopen("w") 建空文件再写，
        // 只看存在会读到 0 字节，1.8.127 实测踩到 SHOT_EMPTY。
        int got = 0;
        for (int i = 0; i < 30; i++) {
            usleep(100000);
            struct stat stq;
            if (stat(jpgPath, &stq) == 0 && stq.st_size > 2000) { got = 1; break; }
        }
        if (!got) {
            unlink(cmdPath);
            SBLogSync("RT screenshot: shot.jpg not produced in 3s");
            rtOut(out, sz, taskId, "failed", NULL, "SHOT_TIMEOUT", "screen capture produced nothing in 3s");
            return 0;
        }

        struct stat st;
        long bytes = (stat(jpgPath, &st) == 0) ? (long)st.st_size : -1L;
        if (bytes <= 0) {
            rtOut(out, sz, taskId, "failed", NULL, "SHOT_EMPTY", "shot.jpg empty");
            return 0;
        }

        // 从 JPEG SOF 段读真实像素宽高，供坐标换算
        int iw = 0, ih = 0;
        FILE *jf = fopen(jpgPath, "rb");
        if (jf) {
            int m1 = fgetc(jf), m2 = fgetc(jf);
            if (m1 == 0xFF && m2 == 0xD8) {
                for (;;) {
                    int c = fgetc(jf);
                    if (c == EOF) break;
                    if (c != 0xFF) continue;
                    int mk = fgetc(jf);
                    if (mk == EOF) break;
                    if (mk == 0xD8 || mk == 0x01 || (mk >= 0xD0 && mk <= 0xD7)) continue;
                    int hi = fgetc(jf), lo = fgetc(jf);
                    if (hi == EOF || lo == EOF) break;
                    int len = (hi << 8) | lo;
                    if (len < 2) break;
                    if (mk >= 0xC0 && mk <= 0xCF && mk != 0xC4 && mk != 0xC8 && mk != 0xCC) {
                        fgetc(jf);
                        int h1 = fgetc(jf), h2 = fgetc(jf), w1 = fgetc(jf), w2 = fgetc(jf);
                        if (h1 != EOF && h2 != EOF && w1 != EOF && w2 != EOF) {
                            ih = (h1 << 8) | h2;
                            iw = (w1 << 8) | w2;
                        }
                        break;
                    }
                    fseek(jf, len - 2, SEEK_CUR);
                }
            }
            fclose(jf);
        }

        char res[400];
        snprintf(res, sizeof res,
                 "{\"image_path\":\"%s\",\"width\":%d,\"height\":%d,\"bytes\":%ld}",
                 jpgPath, iw, ih, bytes);
        SBLogSync("RT screenshot ok %dx%d bytes=%ld", iw, ih, bytes);
        rtOut(out, sz, taskId, "success", res, NULL, NULL);
        return 1;
    }

    // Phase 5 第二个只读能力：按文字找元素。
    // 绝不在 Agent 线程碰 AX：整条查询投给 ax.cmd，由 ax 线程执行 axFrontApp + findq。
    // findq 只按文字过滤，不枚举全树（dump 那条路 1.8.114~1.8.117 四次全部拖死进程）。
    if (!strcmp(name, "find_element")) {
        char text[128];
        rtJsonStr(argsJson, "text", text, (int)sizeof text);
        if (!text[0]) {
            rtOut(out, sz, taskId, "failed", NULL, "BAD_ARGS", "text required");
            return 0;
        }
        // 前台 pid 只从 SpringBoard 对象图取（SBApplicationController.frontmostApplication），
        // 不碰 AX。实测 axFrontApp 在设置前台时会拖死进程，这条链必须绕开。
        // target 两种来源：调用方显式给的 app 名（最稳，走 axPidByQuery 的进程名匹配），
        // 或前台 pid（走 SpringBoard 对象图，拿不到就如实报错，绝不去猜）。
        char appName[128];
        appName[0] = 0;
        rtJsonStr(argsJson, "app", appName, (int)sizeof appName);

        char target[192];
        if (appName[0]) {
            snprintf(target, sizeof target, "%s", appName);
            SBLogSync("RT find_element app=<%s>", appName);
        } else {
            int fpid = rtFrontPid();
            if (fpid == (int)getpid()) {
                SBLogSync("RT find_element: front is SpringBoard itself, skip AX");
                rtOut(out, sz, taskId, "failed", NULL, "NO_FRONT_APP", "front is SpringBoard itself, pass app name instead");
                return 0;
            }
            if (fpid <= 0) {
                SBLogSync("RT find_element: no front app");
                rtOut(out, sz, taskId, "failed", NULL, "NO_FRONT_APP", "no frontmost application, pass app name instead");
                return 0;
            }
            snprintf(target, sizeof target, "%d", fpid);
        }
        SBLogSync("RT find_element text=<%s> target=%s", text, target);

        const char *cmdPath = SB_HOME_DIR "/ax.cmd";
        const char *resPath = SB_HOME_DIR "/ax_query.json";

        unlink(resPath);

        char cmd[360];
        snprintf(cmd, sizeof cmd, "findq %s label=%s\n", target, text);

        FILE *cf = fopen(cmdPath, "w");
        if (!cf) {
            SBLogSync("RT find_element: cannot write ax.cmd");
            rtOut(out, sz, taskId, "failed", NULL, "AX_CMD_WRITE_FAILED", "cannot write ax.cmd");
            return 0;
        }
        fputs(cmd, cf);
        fclose(cf);

        // findq 实测几百毫秒；3 秒上限，超时清掉迟到命令
        int got = 0;
        for (int i = 0; i < 30; i++) {
            usleep(100000);
            if (access(resPath, F_OK) == 0) { got = 1; break; }
        }
        if (!got) {
            unlink(cmdPath);
            SBLogSync("RT find_element: ax_query.json not produced in 3s");
            rtOut(out, sz, taskId, "failed", NULL, "FIND_TIMEOUT", "ax query produced nothing in 3s");
            return 0;
        }

        char js[4096];
        js[0] = 0;
        FILE *rf = fopen(resPath, "r");
        if (rf) { size_t n = fread(js, 1, sizeof js - 1, rf); js[n] = 0; fclose(rf); }
        if (!js[0]) {
            rtOut(out, sz, taskId, "failed", NULL, "FIND_UNREADABLE", "ax_query.json unreadable");
            return 0;
        }

        const char *okp = strstr(js, "\"ok\":");
        int okv = okp ? atoi(okp + 5) : 0;
        if (!okv) {
            char reason[64];
            reason[0] = 0;
            rtJsonStr(js, "reason", reason, (int)sizeof reason);
            SBLogSync("RT find_element fail reason=%s", reason);
            rtOut(out, sz, taskId, "failed", NULL, "FIND_FAILED", reason[0] ? reason : "query failed");
            return 0;
        }

        int count = 0;
        const char *cp = strstr(js, "\"count\":");
        if (cp) count = atoi(cp + 8);

        char label[160];
        label[0] = 0;
        float cx = 0, cy = 0;
        const char *ip = strstr(js, "\"items\":[");
        if (ip && count > 0) {
            const char *lp = strstr(ip, "\"label\":\"");
            if (lp) rtReadStr(lp + 8, label, (int)sizeof label);
            const char *ctp = strstr(ip, "\"center\":[");
            if (ctp) sscanf(ctp + 10, "%f,%f", &cx, &cy);
        }

        char esc[200];
        rtEsc(label, esc, (int)sizeof esc);
        char res[480];
        snprintf(res, sizeof res,
                 "{\"found\":%s,\"count\":%d,\"x\":%.0f,\"y\":%.0f,\"label\":\"%s\"}",
                 count > 0 ? "true" : "false", count, cx, cy, esc);
        SBLogSync("RT find_element found=%d count=%d at=%.0f,%.0f", count > 0, count, cx, cy);
        rtOut(out, sz, taskId, "success", res, NULL, NULL);
        return 1;
    }

    // Phase 5 第三个模块：坐标点击。
    // SBTouchTap 只是入队，由 tc 线程发 IOHID 事件，任意线程调用都安全，不碰 AX。
    // 只报「已投递 + 队列结果」，点击是否生效必须由调用方截图确认，执行层不自证成功。
    if (!strcmp(name, "tap_screen")) {
        double x = 0, y = 0;
        if (!rtJsonNum(argsJson, "x", &x) || !rtJsonNum(argsJson, "y", &y)) {
            rtOut(out, sz, taskId, "failed", NULL, "BAD_ARGS", "x and y required");
            return 0;
        }
        if (x <= 0 || y <= 0 || x > 2000 || y > 3000) {
            SBLogSync("RT tap_screen out of range %.0f,%.0f", x, y);
            rtOut(out, sz, taskId, "failed", NULL, "BAD_ARGS", "coordinates out of screen range");
            return 0;
        }
        if (!SBTouchReady()) {
            SBLogSync("RT tap_screen: touch not ready (%s)", SBTouchStatus());
            rtOut(out, sz, taskId, "failed", NULL, "TOUCH_NOT_READY", SBTouchStatus());
            return 0;
        }
        SBLogSync("RT tap_screen at %.0f,%.0f", x, y);
        int rc = SBTouchTap(x, y);
        if (rc != 0) {
            rtOut(out, sz, taskId, "failed", NULL, "TOUCH_QUEUE_FULL", "touch queue full");
            return 0;
        }
        // 给 tc 线程一点时间把 down/up 发完，再如实返回「已投递」
        usleep(320000);
        char res[220];
        snprintf(res, sizeof res,
                 "{\"dispatched\":true,\"x\":%.0f,\"y\":%.0f,\"note\":\"已投递点击，是否生效需截图确认\"}",
                 x, y);
        rtOut(out, sz, taskId, "success", res, NULL, NULL);
        return 1;
    }

    // Phase 5 第四个模块：视觉定位（本地 Vision OCR）。
    // 文档 Phase 5 的「视觉定位」：UI 树(dump)在本环境不可用，findq 又只能按 label 匹配，
    // 第三方 App 大量元素没有 label（美团、蜜雪冰城那类界面），所以补一条「看画面认字」的路。
    // 全本地 Vision，零网络，不碰 AX，跑在 Agent 线程。默认 2 倍采样出图提高中文识别率，
    // 但对外坐标仍统一换算回点（430x932），和 find_element / tap_screen 一致。
    if (!strcmp(name, "ocr_screen")) {
        // 1.8.147：默认 40 -> 14。OCR 结果是单条工具返回里最大的一块（实测 2910 字节），
        // 而它每一轮都会被重发一次。14 条足够覆盖一屏主要可点区域，
        // 模型需要更多时可以显式传 max。
        int maxItems = 14;
        int reuse = 0;
        const char *mp = argsJson ? strstr(argsJson, "\"max\"") : NULL;
        if (mp) {
            const char *c = strchr(mp, ':');
            if (c) { int v = atoi(c + 1); if (v > 0 && v <= 80) maxItems = v; }
        }
        const char *rp = argsJson ? strstr(argsJson, "\"reuse\"") : NULL;
        if (rp && strstr(rp, "true")) reuse = 1;
        // 04:2x：{"uikit":true} 走 _UICreateScreenUIImage 强制重取一帧。
        // 起因：拼多多详情页已经推上来，window-surface 拿到的还是上一帧搜索页，
        // 导致判定器连着七次都说「没点开」。
        int useUikit = 0;
        const char *up = argsJson ? strstr(argsJson, "\"uikit\"") : NULL;
        if (up && strstr(up, "true")) { useUikit = 1; reuse = 0; }

        const char *jpgPath = SB_HOME_DIR "/shot.jpg";
        const char *cmdPath = SB_HOME_DIR "/screen.cmd";
        int haveShot = 0;

        SBLogCrit("RT ocr_screen enter max=%d reuse=%d", maxItems, reuse);
        if (reuse) {
            struct stat st;
            if (stat(jpgPath, &st) == 0 && st.st_size > 2000) haveShot = 1;
        }
        if (!haveShot) {
            unlink(jpgPath);
            FILE *cf = fopen(cmdPath, "w");
            if (!cf) {
                SBLogCrit("RT ocr_screen: cannot write screen.cmd");
                rtOut(out, sz, taskId, "failed", NULL, "SHOT_CMD_WRITE_FAILED", "cannot write screen.cmd");
                return 0;
            }
            fprintf(cf, useUikit ? "shot uikit 1290 2796\n" : "shot 1290 2796\n");
            fclose(cf);
            // 同 screenshot：必须等文件真正写完（>2000 字节），不能只看存在。
            // 04:44：3 秒太紧 —— uikit 抓图超时后回落到 window-surface 时整条要 3.1 秒，
            // 刚好错过窗口，于是明明出了图却报「没出图」。放到 8 秒。
            for (int i = 0; i < 80; i++) {
                usleep(100000);
                struct stat stq;
                if (stat(jpgPath, &stq) == 0 && stq.st_size > 2000) { haveShot = 1; break; }
            }
            if (!haveShot) {
                unlink(cmdPath);
                SBLogCrit("RT ocr_screen: shot.jpg not produced in 3s");
                rtOut(out, sz, taskId, "failed", NULL, "SHOT_TIMEOUT", "screen capture produced nothing in 3s");
                return 0;
            }
        }

        char buf[16384];
        // 12-11 14:0x：改成**先进程内 Vision**，daemon 退为兜底。
        // 原因：daemon 只回纯文字，而通用屏幕模型还需要底色/饱和度/红块，
        // 这些必须和 OCR 同一帧、同一次解码才能对齐（分开抓图会错帧）。
        struct timespec tt0, tt1;
        clock_gettime(CLOCK_MONOTONIC, &tt0);
        int ok = SBAVisionOCR(jpgPath, 430, 932, maxItems, buf, (int)sizeof buf);
        clock_gettime(CLOCK_MONOTONIC, &tt1);
        int msLocal = (int)((tt1.tv_sec - tt0.tv_sec) * 1000 + (tt1.tv_nsec - tt0.tv_nsec) / 1000000);
        if (!ok) {
            SBLogCrit("RT ocr_screen local failed <%s> %dms, daemon fallback",
                      buf[0] ? buf : "", msLocal);
            memset(buf, 0, sizeof buf);
            int okd = sbdOcrCall(jpgPath, 430, 932, maxItems, buf, (int)sizeof buf);
            SBLogCrit("RT ocr_screen daemon ok=%d len=%d", okd, (int)strlen(buf));
            if (okd) ok = 1;
        } else {
            SBLogCrit("RT ocr_screen local ok=1 %dms rich=1", msLocal);
        }
        // 完整结果落一份 ocr.json：日志行有长度上限，长 JSON 会被截断，
        // 而这份结果既要给 Agent，也要能事后审计，所以单独落盘。
        FILE *of = fopen(SB_HOME_DIR "/ocr.json", "w");
        if (of) { fwrite(buf, 1, strlen(buf), of); fclose(of); }
        SBLogCrit("RT ocr_screen reuse=%d ok=%d len=%d", reuse, ok, (int)strlen(buf));
        if (!ok) {
            rtOut(out, sz, taskId, "failed", NULL, "OCR_FAILED", buf);
            return 0;
        }
        rtOut(out, sz, taskId, "success", buf, NULL, NULL);
        return 1;
    }


    // Phase 5 第五个模块：写剪贴板。
    // 只做一件事：把文字放进系统剪贴板。不自己长按、不自己找菜单。
    // 1.8.130 试过把「写剪贴板→点→长按→找粘贴→点」全塞进一个工具，必然失败：
    // 输入框一聚焦就上移，工具内部算的位置立刻失效，而 Agent 看不到中间过程、无法纠正。
    // 按文档「给 AI 一套可靠的系统能力，让它自己决定如何完成」，这里只提供原子能力。
    if (!strcmp(name, "set_clipboard")) {
        char text[512];
        rtJsonStr(argsJson, "text", text, (int)sizeof text);
        if (!text[0]) {
            rtOut(out, sz, taskId, "failed", NULL, "BAD_ARGS", "text required");
            return 0;
        }
        Class PBC = objc_getClass("UIPasteboard");
        if (!PBC) {
            rtOut(out, sz, taskId, "failed", NULL, "PASTEBOARD_UNAVAILABLE", "UIPasteboard not found");
            return 0;
        }
        id pb = ((id (*)(id, SEL))objc_msgSend)((id)PBC, sel_registerName("generalPasteboard"));
        if (!pb) {
            rtOut(out, sz, taskId, "failed", NULL, "PASTEBOARD_UNAVAILABLE", "generalPasteboard nil");
            return 0;
        }
        @try {
            ((void (*)(id, SEL, id))objc_msgSend)(pb, sel_registerName("setString:"), SBStr(text));
        } @catch (id e) {
            SBLogSync("RT set_clipboard: setString threw");
            rtOut(out, sz, taskId, "failed", NULL, "CLIPBOARD_WRITE_FAILED", "setString threw");
            return 0;
        }
        char etxt[600];
        rtEsc(text, etxt, (int)sizeof etxt);
        char res[760];
        snprintf(res, sizeof res, "{\"clipboard\":true,\"len\":%d,\"text\":\"%s\"}", (int)strlen(text), etxt);
        SBLogSync("RT set_clipboard len=%d", (int)strlen(text));
        rtOut(out, sz, taskId, "success", res, NULL, NULL);
        return 1;
    }

    // Phase 5 第六个模块：长按。
    // 和 tap 同一条 IOHID 队列，任意线程投递都安全。只报已投递，
    // 编辑菜单是否真的弹出来，必须由调用方截图确认，执行层不自证成功。
    if (!strcmp(name, "long_press")) {
        double x = 0, y = 0;
        if (!rtJsonNum(argsJson, "x", &x) || !rtJsonNum(argsJson, "y", &y)) {
            rtOut(out, sz, taskId, "failed", NULL, "BAD_ARGS", "x and y required");
            return 0;
        }
        int ms = 800;
        double msv = 0;
        if (rtJsonNum(argsJson, "ms", &msv) && msv >= 300 && msv <= 3000) ms = (int)msv;
        if (!SBTouchReady()) {
            rtOut(out, sz, taskId, "failed", NULL, "TOUCH_NOT_READY", SBTouchStatus());
            return 0;
        }
        SBLogSync("RT long_press at %.0f,%.0f ms=%d", x, y, ms);
        int rc = SBTouchLongPress(x, y, ms);
        if (rc != 0) {
            rtOut(out, sz, taskId, "failed", NULL, "TOUCH_QUEUE_FULL", "touch queue full");
            return 0;
        }
        usleep((useconds_t)(ms * 1000 + 200000));
        char res[260];
        snprintf(res, sizeof res,
                 "{\"dispatched\":true,\"x\":%.0f,\"y\":%.0f,\"ms\":%d,\"note\":\"已投递长按，菜单是否出现需截图确认\"}",
                 x, y, ms);
        rtOut(out, sz, taskId, "success", res, NULL, NULL);
        return 1;
    }

    // Phase 5 第六个模块：滑动手势。
    // 和 tap 同一条 IOHID 队列，任意线程投递都安全。只报已投递，
    // 是否真的滚动了必须由调用方截图确认，执行层不自证成功。
    if (!strcmp(name, "swipe")) {
        double x1 = 0, y1 = 0, x2 = 0, y2 = 0;
        if (!rtJsonNum(argsJson, "x1", &x1) || !rtJsonNum(argsJson, "y1", &y1) ||
            !rtJsonNum(argsJson, "x2", &x2) || !rtJsonNum(argsJson, "y2", &y2)) {
            rtOut(out, sz, taskId, "failed", NULL, "BAD_ARGS", "x1 y1 x2 y2 required");
            return 0;
        }
        int ms = 380;
        double msv = 0;
        if (rtJsonNum(argsJson, "ms", &msv) && msv > 50 && msv < 3000) ms = (int)msv;
        if (!SBTouchReady()) {
            rtOut(out, sz, taskId, "failed", NULL, "TOUCH_NOT_READY", SBTouchStatus());
            return 0;
        }
        SBLogSync("RT swipe %.0f,%.0f -> %.0f,%.0f ms=%d", x1, y1, x2, y2, ms);
        int rc = SBTouchSwipe(x1, y1, x2, y2, ms);
        if (rc != 0) {
            rtOut(out, sz, taskId, "failed", NULL, "TOUCH_QUEUE_FULL", "touch queue full");
            return 0;
        }
        usleep(320000);
        char res[300];
        snprintf(res, sizeof res,
                 "{\"dispatched\":true,\"from\":[%.0f,%.0f],\"to\":[%.0f,%.0f],\"note\":\"已投递滑动，是否滚动需截图确认\"}",
                 x1, y1, x2, y2);
        rtOut(out, sz, taskId, "success", res, NULL, NULL);
        return 1;
    }

    // Phase 5 第八个模块：App 内搜索（深链）。
    // 游戏规则和别的工具一样：只做一件事、只报事实。
    // 表里没有这个 App 就返回 NO_DEEPLINK，一个字都不输入 —— 由 AI 自己决定要不要改用
    // set_clipboard + long_press 那条路，执行层不替它选。
    if (!strcmp(name, "search_in_app")) {
        char app[64], text[256], res[1024];
        app[0] = 0;
        text[0] = 0;
        rtJsonStr(argsJson, "app", app, (int)sizeof app);
        rtJsonStr(argsJson, "text", text, (int)sizeof text);
        if (!text[0]) {
            rtOut(out, sz, taskId, "failed", NULL, "BAD_ARGS", "text required");
            return 0;
        }
        SBLogSync("RT search_in_app app=%s kw=%s", app, text);
        res[0] = 0;
        int ok = SBExecDeepLinkSearch(app, text, res, (int)sizeof res);
        if (ok) {
            rtOut(out, sz, taskId, "success", res, NULL, NULL);
            return 1;
        }
        // 深链没覆盖这个 App：如实回报，不退回 AX（AX 在本环境不通，会白等 1 秒）
        if (strstr(res, "NO_DEEPLINK")) {
            rtOut(out, sz, taskId, "failed", NULL, "NO_DEEPLINK",
                  "这个 App 没有搜索深链。可改用 set_clipboard 写入关键词，再 tap 输入框、long_press 唤出菜单点粘贴");
        } else {
            rtOut(out, sz, taskId, "failed", NULL, "SEARCH_FAILED", res[0] ? res : "deep link open failed");
        }
        return 0;
    }

    // ================= 0.5.0：任务中心（语音创建 / 查询 / 删除 / 开关）=================
    //
    // 数据源只有一个：daemon 的 jobs.json。这里绝不直接写文件 ——
    // daemon 每 0.5 秒读一遍内存里的任务定义，外部改文件会读到半截，运行态也清不掉。
    // 所有写操作都走 socket 的 jobput / jobdel / jobon / joboff，由 daemon 一把锁改完。
    if (!strcmp(name, "job_create")) {
        char nm[128] = { 0 }, when[24] = { 0 }, at[24] = { 0 }, ev[24] = { 0 };
        char doText[600] = { 0 }, bundle[160] = { 0 };
        char nesc[300] = { 0 }, desc2[1400] = { 0 }, jesc[1700] = { 0 };
        char stepsRaw[1200] = { 0 };
        char req[4096], resp[6144], res[512];

        rtJsonStr(argsJson, "name", nm, (int)sizeof nm);
        rtJsonStr(argsJson, "when", when, (int)sizeof when);
        rtJsonStr(argsJson, "at", at, (int)sizeof at);
        rtJsonStr(argsJson, "event", ev, (int)sizeof ev);
        rtJsonStr(argsJson, "do", doText, (int)sizeof doText);
        rtJsonStr(argsJson, "open", bundle, (int)sizeof bundle);
        int every = rtJsonInt(argsJson, "every", 0);
        int maxRuns = rtJsonInt(argsJson, "maxRuns", 0);

        // 1.8.188：多步。steps 是字符串数组 ["open 微信","wait 2","act 微信 搜索"]，
        // 这里只做原文搬运，不改写——改写成对象反而会把 daemon 那层搞复杂。
        // 生成的 action 是 {"type":"ui","verb":"flow","steps":[...]}，
        // daemon 原样透传给 SpringBoard 的 SBUiExec，daemon 侧零改动。
        {
            const char *sp = strstr(argsJson, "\"steps\"");
            if (sp) {
                const char *p = strchr(sp, ':');
                if (p && (p = strchr(p, '[')) != NULL) {
                    int depth = 0, inStr = 0;
                    const char *q = p, *end = NULL;
                    for (; *q; q++) {
                        if (*q == '"' && (q == p || q[-1] != '\\')) inStr = !inStr;
                        if (inStr) continue;
                        if (*q == '[') depth++;
                        else if (*q == ']') { depth--; if (depth == 0) { end = q; break; } }
                    }
                    if (end) {
                        int len = (int)(end - p + 1);
                        if (len > 0 && len < (int)sizeof stepsRaw) {
                            memcpy(stepsRaw, p, (size_t)len);
                            stepsRaw[len] = 0;
                        }
                    }
                }
            }
        }

        if (!nm[0]) snprintf(nm, sizeof nm, "语音任务");
        if (!doText[0] && !bundle[0] && !stepsRaw[0]) {
            rtOut(out, sz, taskId, "failed", NULL, "BAD_ARGS",
                  "do、open、steps 至少要给一个：open 直接开 App，steps 按顺序走多步，do 交给 AI");
            return 0;
        }

        // 触发条件：三条路择一，都不给就当作每天 08:00（语音里最常见的说法）
        if (!strcmp(when, "event") || ev[0]) {
            if (!ev[0]) snprintf(ev, sizeof ev, "unlock");
            snprintf(desc2, sizeof desc2, "{\"type\":\"event\",\"name\":\"%s\"}", ev);
        } else if (!strcmp(when, "interval") || every > 0) {
            if (every < 30) every = 30;
            snprintf(desc2, sizeof desc2, "{\"type\":\"interval\",\"every\":%d}", every);
        } else {
            if (!at[0]) snprintf(at, sizeof at, "08:00");
            snprintf(desc2, sizeof desc2, "{\"type\":\"daily\",\"at\":\"%s\"}", at);
        }

        // 动作优先级：steps（多步）> open（单步开 App）> do（交给 Agent）
        if (stepsRaw[0]) {
            snprintf(jesc, sizeof jesc,
                     "{\"type\":\"ui\",\"verb\":\"flow\",\"steps\":%s}", stepsRaw);
        } else if (bundle[0]) {
            char besc[400];
            rtEsc(bundle, besc, (int)sizeof besc);
            snprintf(jesc, sizeof jesc, "{\"type\":\"open_app\",\"bundle\":\"%s\"}", besc);
        } else {
            char desc[800];
            rtEsc(doText, desc, (int)sizeof desc);
            snprintf(jesc, sizeof jesc, "{\"type\":\"prompt\",\"text\":\"%s\"}", desc);
        }

        // id 由任务名推出来：同名任务覆盖更新，而不是越说越多
        unsigned h = rtHash(nm);
        rtEsc(nm, nesc, (int)sizeof nesc);

        snprintf(req, sizeof req,
            "{\"op\":\"jobput\",\"job\":{\"id\":\"siri_%08x\",\"name\":\"%s\","
            "\"enabled\":true,\"trigger\":%s,\"action\":%s,\"maxRuns\":%d}}",
            h, nesc, desc2, jesc, maxRuns > 0 ? maxRuns : 0);

        SBLogSync("RT job_create <%s> trig=%s", nm, desc2);
        if (!SBDReq(req, resp, (int)sizeof resp, 5000)) {
            rtOut(out, sz, taskId, "failed", NULL, "SBD_UNREACHABLE",
                  "任务守护进程没有响应，任务没建成");
            return 0;
        }
        if (!strstr(resp, "\"rc\":1") && !strstr(resp, "\"rc\":2")) {
            SBLogSync("RT job_create daemon resp %.300s", resp);
            rtOut(out, sz, taskId, "failed", NULL, "JOB_REJECTED",
                  "守护进程拒绝了这条任务定义，检查时间和动作参数");
            return 0;
        }
        snprintf(res, sizeof res,
                 "{\"created\":true,\"id\":\"siri_%08x\",\"name\":\"%s\",\"trigger\":%s}",
                 h, nesc, desc2);
        rtOut(out, sz, taskId, "success", res, NULL, NULL);
        return 1;
    }

    if (!strcmp(name, "job_list")) {
        static char resp[8192];
        if (!SBDReq("{\"op\":\"jobs\"}", resp, (int)sizeof resp, 5000)) {
            rtOut(out, sz, taskId, "failed", NULL, "SBD_UNREACHABLE",
                  "任务守护进程没有响应");
            return 0;
        }
        // daemon 在 jobs 回包里带了一份 brief 精简数组，直接内联给模型，
        // 不把整个定义搬过去（那会把 2048 字节的 result 撑爆）
        const char *bp = strstr(resp, "\"brief\":");
        if (bp) {
            static char breif[2600];
            int n = 0;
            const char *p = bp + 8;
            while (*p == ' ') p++;
            if (*p == '[') {
                int depth = 0;
                do {
                    char c = *p;
                    if (c == '[' || c == '{') depth++;
                    else if (c == ']' || c == '}') depth--;
                    if (n < (int)sizeof breif - 1) breif[n++] = c;
                    p++;
                    if (!*p) break;
                } while (depth > 0);
                breif[n] = 0;
                rtOut(out, sz, taskId, "success", breif, NULL, NULL);
                return 1;
            }
        }
        rtOut(out, sz, taskId, "failed", NULL, "BAD_RESP", "守护进程回包缺任务列表");
        return 0;
    }

    if (!strcmp(name, "job_delete") || !strcmp(name, "job_toggle")) {
        char jid[64] = { 0 };
        char jname[96] = { 0 };
        char req[320], resp[6144];
        rtJsonStr(argsJson, "id", jid, (int)sizeof jid);
        rtJsonStr(argsJson, "name", jname, (int)sizeof jname);
        if (!jid[0]) {
            // 口语场景：用户只会说任务名。这里自己查一次 brief 把名字翻成 id，
            // 不指望模型先调 job_list 再回填——多步调用在语音链路里几乎必然断。
            if (!jname[0]) {
                rtOut(out, sz, taskId, "failed", NULL, "BAD_ARGS",
                      "要给 id 或 name：直接说任务名就行，例如「删掉起床看天气」");
                return 0;
            }
            static char all[6144];
            if (!SBDReq("{\"op\":\"jobs\"}", all, (int)sizeof all, 5000)) {
                rtOut(out, sz, taskId, "failed", NULL, "SBD_UNREACHABLE",
                      "任务守护进程没有响应");
                return 0;
            }
            if (!rtFindIdByName(all, jname, jid, (int)sizeof jid)) {
                rtOut(out, sz, taskId, "failed", NULL, "JOB_NOT_FOUND",
                      "没有叫这个名字的任务，先用 job_list 看准确名字");
                return 0;
            }
            SBLogSync("RT %s name=%s -> id=%s", name, jname, jid);
        }
        if (!strcmp(name, "job_delete")) {
            snprintf(req, sizeof req, "{\"op\":\"jobdel\",\"id\":\"%s\"}", jid);
        } else {
            int on = rtJsonInt(argsJson, "on", -1);
            if (on < 0) {
                rtOut(out, sz, taskId, "failed", NULL, "BAD_ARGS", "on 必须是 1 或 0");
                return 0;
            }
            snprintf(req, sizeof req, "{\"op\":\"job%s\",\"id\":\"%s\"}", on ? "on" : "off", jid);
        }
        SBLogSync("RT %s id=%s", name, jid);
        if (!SBDReq(req, resp, (int)sizeof resp, 5000)) {
            rtOut(out, sz, taskId, "failed", NULL, "SBD_UNREACHABLE",
                  "任务守护进程没有响应");
            return 0;
        }
        if (!strstr(resp, "\"rc\":1")) {
            rtOut(out, sz, taskId, "failed", NULL, "JOB_NOT_FOUND",
                  "没有这个 id 的任务");
            return 0;
        }
        char esc[160];
        char res[320];
        rtEsc(jname, esc, (int)sizeof esc);
        if (esc[0])
            snprintf(res, sizeof res, "{\"id\":\"%s\",\"name\":\"%s\",\"ok\":true}", jid, esc);
        else
            snprintf(res, sizeof res, "{\"id\":\"%s\",\"ok\":true}", jid);
        rtOut(out, sz, taskId, "success", res, NULL, NULL);
        return 1;
    }

    // 诊断：为什么某个 bundle 加载不了。只读，不改任何状态。
    // 用 dlopen + NSBundle 两条路各试一次，把真实错误字符串带回给调用方。
    if (!strcmp(name, "bundle_probe")) {
        char path[256] = { 0 };
        rtJsonStr(argsJson, "path", path, (int)sizeof path);
        if (!path[0]) {
            rtOut(out, sz, taskId, "failed", NULL, "BAD_ARGS", "需要 path");
            return 0;
        }
        void *h = dlopen(path, RTLD_LAZY);
        const char *e1 = h ? NULL : dlerror();
        NSError *berr = nil;
        NSBundle *b = [NSBundle bundleWithPath:[NSString stringWithUTF8String:path]];
        BOOL bl = b ? [b loadAndReturnError:&berr] : NO;
        Class cls = objc_getClass("SBPrefRootListController");
        char e1s[400] = { 0 }, e2s[400] = { 0 };
        rtEsc(e1 ? e1 : "", e1s, (int)sizeof e1s);
        rtEsc(berr ? [[berr localizedDescription] UTF8String] : "", e2s, (int)sizeof e2s);
        char info[1400] = { 0 };
        snprintf(info, sizeof info,
                 "{\"dlopen\":%d,\"dlerr\":\"%s\",\"bundle\":%d,\"bload\":%d,\"berr\":\"%s\",\"cls\":%d}",
                 h ? 1 : 0, e1s, b ? 1 : 0, bl ? 1 : 0, e2s, cls ? 1 : 0);
        SBLogSync("RT bundle_probe %s -> dlopen=%d bload=%d cls=%d err=%s | %s",
                  path, h ? 1 : 0, bl ? 1 : 0, cls ? 1 : 0, e1s, e2s);
        rtOut(out, sz, taskId, "success", info, NULL, NULL);
        return 1;
    }

    // 1.8.196：需要用户回答时把 Siri 叫起来。
    // 任务在后台跑时 Siri 已被系统挂起，人不点球就听不到追问。这里发起一次 VoiceTrigger 激活，
    // 效果等同用户说"嘿 Siri"：Siri 起身进聆听。麦克风仍归 Siri，我们不录音、不抢音频会话。
    // 只报「已发起激活」，Siri 是否真的画出来要调用方自己用 SBPageSig 前后对比确认。
    if (!strcmp(name, "ask_user")) {
        char q[256] = { 0 };
        rtJsonStr(argsJson, "question", q, (int)sizeof q);
        if (!q[0]) {
            rtOut(out, sz, taskId, "failed", NULL, "BAD_ARGS", "需要 question");
            return 0;
        }
        int waitMs = rtJsonInt(argsJson, "wait_ms", 800);
        if (waitMs < 0) waitMs = 0;
        if (waitMs > 4000) waitMs = 4000;
        SBLogSync("RT ask_user activate wait=%dms q=%s", waitMs, q);
        // 1.8.209：这条激活以前没开保活，19:30:52 激活、19:30:56 就被 timeout 收面板，
        // 用户刚听到问题还没答就没了。和播报后的自动聆听一样，一律保活 20 秒。
        SBListenKeepSet(20);
        int ok = SBSiriActivate();
        if (waitMs) usleep((useconds_t)waitMs * 1000);
        char qe[600] = { 0 };
        rtEsc(q, qe, (int)sizeof qe);
        char res[800];
        snprintf(res, sizeof res,
                 "{\"activated\":%s,\"state\":\"%s\",\"question\":\"%s\","
                 "\"note\":\"Siri 已唤醒并进入聆听，用户开口即可回答；失败时提示用户手动点一下球\"}",
                 ok ? "true" : "false", SBSiriState(), qe);
        rtOut(out, sz, taskId, ok ? "success" : "failed", res, ok ? NULL : "SIRI_ACTIVATE_FAIL",
              ok ? NULL : SBSiriState());
        return ok;
    }

    // 已注册但还没实现执行体的工具，必须如实报「未实现」，不能假装成功
    rtOut(out, sz, taskId, "failed", NULL, "TOOL_NOT_IMPLEMENTED", name);
    return 0;
}
