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
    return SBAVisionOCR(jpgPath, 430, 932, maxItems, ocrJson, ocrSz);
}

// 极简 JSON 取值：只处理一层的 "key" : "value"
static const char *rtJsonStr(const char *json, const char *key, char *buf, int sz) {
    if (buf && sz > 0) buf[0] = 0;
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

// 前台 App 的 pid：只走 SpringBoard 自己的对象图（SBApplicationController / SBWorkspace），
// 绝不碰 AX。实测 axFrontApp 在设置这类 App 前台时会走 _accessibilityFrontMostApplication 拖死进程。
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

        if (!ok) {
            rtOut(out, sz, taskId, "failed", NULL, "APP_LAUNCH_FAILED", "Application launch failed");
            return 0;
        }
        char res[320];
        snprintf(res, sizeof res,
                 "{\"app_opened\":true,\"bundle_id\":\"%s\"}", bid[0] ? bid : "");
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
        int maxItems = 40;
        int reuse = 0;
        const char *mp = argsJson ? strstr(argsJson, "\"max\"") : NULL;
        if (mp) {
            const char *c = strchr(mp, ':');
            if (c) { int v = atoi(c + 1); if (v > 0 && v <= 80) maxItems = v; }
        }
        const char *rp = argsJson ? strstr(argsJson, "\"reuse\"") : NULL;
        if (rp && strstr(rp, "true")) reuse = 1;

        const char *jpgPath = SB_HOME_DIR "/shot.jpg";
        const char *cmdPath = SB_HOME_DIR "/screen.cmd";
        int haveShot = 0;

        if (reuse) {
            struct stat st;
            if (stat(jpgPath, &st) == 0 && st.st_size > 2000) haveShot = 1;
        }
        if (!haveShot) {
            unlink(jpgPath);
            FILE *cf = fopen(cmdPath, "w");
            if (!cf) {
                SBLogSync("RT ocr_screen: cannot write screen.cmd");
                rtOut(out, sz, taskId, "failed", NULL, "SHOT_CMD_WRITE_FAILED", "cannot write screen.cmd");
                return 0;
            }
            fprintf(cf, "shot 860 1864\n");
            fclose(cf);
            // 同 screenshot：必须等文件真正写完（>2000 字节），不能只看存在
            for (int i = 0; i < 30; i++) {
                usleep(100000);
                struct stat stq;
                if (stat(jpgPath, &stq) == 0 && stq.st_size > 2000) { haveShot = 1; break; }
            }
            if (!haveShot) {
                unlink(cmdPath);
                SBLogSync("RT ocr_screen: shot.jpg not produced in 3s");
                rtOut(out, sz, taskId, "failed", NULL, "SHOT_TIMEOUT", "screen capture produced nothing in 3s");
                return 0;
            }
        }

        char buf[8192];
        int ok = SBAVisionOCR(jpgPath, 430, 932, maxItems, buf, (int)sizeof buf);
        // 完整结果落一份 ocr.json：日志行有长度上限，长 JSON 会被截断，
        // 而这份结果既要给 Agent，也要能事后审计，所以单独落盘。
        FILE *of = fopen(SB_HOME_DIR "/ocr.json", "w");
        if (of) { fwrite(buf, 1, strlen(buf), of); fclose(of); }
        SBLogSync("RT ocr_screen reuse=%d ok=%d len=%d", reuse, ok, (int)strlen(buf));
        if (!ok) {
            rtOut(out, sz, taskId, "failed", NULL, "OCR_FAILED", buf);
            return 0;
        }
        rtOut(out, sz, taskId, "success", buf, NULL, NULL);
        return 1;
    }

    // Phase 5 第五个模块：文本输入。
    //
    // 1.8.129 先走了 AX 写值（AXUIElementSetAttributeValue），实测不通：
    //   AXFocusedUIElement 返回 kAXErrorNoValue(-25212)，AX 在本进程没被激活（client=0），
    //   连焦点元素都取不到，不是实现问题，是这条路整个堵死。好在没崩。
    // 1.8.130 改走「剪贴板 + 长按菜单 + 点粘贴」，全程不碰 AX：
    //   写剪贴板 → 点一下输入框聚焦 → 长按唤出编辑菜单 → 截图 OCR 找「粘贴」→ 点它。
    //   只用 tap / longpress / OCR 三个已验证能力。代价是慢（约 3 秒）且可能弹系统粘贴授权。
    if (!strcmp(name, "input_text")) {
        char text[256];
        rtJsonStr(argsJson, "text", text, (int)sizeof text);
        if (!text[0]) {
            rtOut(out, sz, taskId, "failed", NULL, "BAD_ARGS", "text required");
            return 0;
        }
        if (!SBTouchReady()) {
            rtOut(out, sz, taskId, "failed", NULL, "TOUCH_NOT_READY", SBTouchStatus());
            return 0;
        }

        double tx = 0, ty = 0;
        int hasXY = rtJsonNum(argsJson, "x", &tx) && rtJsonNum(argsJson, "y", &ty);
        if (!hasXY) { tx = 215; ty = 320; }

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
            SBLogSync("RT input_text: setString threw");
            rtOut(out, sz, taskId, "failed", NULL, "CLIPBOARD_WRITE_FAILED", "setString threw");
            return 0;
        }
        SBLogSync("RT input_text clip len=%d at %.0f,%.0f", (int)strlen(text), tx, ty);

        // 先点一下让输入框拿到焦点，再长按唤出编辑菜单
        SBTouchTap(tx, ty);
        usleep(450000);
        SBTouchLongPress(tx, ty, 800);
        usleep(950000);

        char ocrBuf[8192];
        if (!rtShotAndOCR(ocrBuf, (int)sizeof ocrBuf, 60)) {
            SBLogSync("RT input_text: shot/ocr failed");
            rtOut(out, sz, taskId, "failed", NULL, "MENU_OCR_FAILED", "cannot capture edit menu");
            return 0;
        }

        // 在 OCR 结果里逐条找「粘贴」/Paste，取同一条目的 x、y
        double px = -1, py = -1;
        char found[64] = { 0 };
        const char *cur = ocrBuf;
        while ((cur = strstr(cur, "\"text\":\"")) != NULL) {
            cur += 8;
            char item[128] = { 0 };
            int n = 0;
            while (*cur && *cur != '"' && n < 127) item[n++] = *cur++;
            const char *endP = strstr(cur, "}");
            const char *xp = strstr(cur, "\"x\":");
            const char *yp = strstr(cur, "\"y\":");
            if (endP && xp && yp && xp < endP && yp < endP &&
                (strstr(item, "粘贴") || strstr(item, "粘貼") || strstr(item, "Paste"))) {
                px = atof(xp + 4);
                py = atof(yp + 4);
                snprintf(found, sizeof found, "%s", item);
                break;
            }
        }

        if (px < 0) {
            SBLogSync("RT input_text: no paste item in menu OCR");
            rtOut(out, sz, taskId, "failed", NULL, "NO_PASTE_MENU",
                  "long press menu has no paste item (maybe no focus, or menu blocked)");
            return 0;
        }

        SBLogSync("RT input_text paste item '%s' at %.0f,%.0f", found, px, py);
        SBTouchTap(px, py);
        usleep(400000);

        char etxt[300];
        rtEsc(text, etxt, (int)sizeof etxt);
        char res[460];
        snprintf(res, sizeof res,
                 "{\"typed\":true,\"text\":\"%s\",\"via\":\"clipboard+menu\",\"paste_at\":[%.0f,%.0f],\"note\":\"已点粘贴，是否生效需截图确认\"}",
                 etxt, px, py);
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

    // 已注册但还没实现执行体的工具，必须如实报「未实现」，不能假装成功
    rtOut(out, sz, taskId, "failed", NULL, "TOOL_NOT_IMPLEMENTED", name);
    return 0;
}
