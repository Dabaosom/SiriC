//  SBRuntime.m —— Phase 2：Execution Runtime
//  只做四件事：工具是否存在 → 参数是否合法 → 调用真实能力 → 返回统一 JSON。
//  绝不理解自然语言、绝不自己排执行顺序、绝不伪造成功。

#import "SiriBridge.h"
#include <string.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>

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
static const char *rtReadStr(const char *p, char *out, int sz) {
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

    // Phase 5 第一个迁移模块：UI 树（只读）
    // 关键约束：不在 Agent 线程直接碰 AX API。1.8.114~1.8.116 三次都是这么干，
    // 每次都被 watchdog 杀进程（AX 私有 API 对调用线程有亲和性，走错线程是死锁不是等待）。
    // 这里改回 1.8.25 已经验证过的通道：投 ax.cmd → ax 线程执行 → 读 ax_out.json。
    if (!strcmp(name, "get_ui_tree")) {
        int limit = 12;
        const char *lp = strstr(argsJson ? argsJson : "", "\"limit\"");
        if (lp) {
            const char *c = strchr(lp, ':');
            if (c) { int v = atoi(c + 1); if (v > 0) limit = v; }
        }
        if (limit > 24) limit = 24;
        SBLogSync("RT get_ui_tree limit=%d via ax.cmd", limit);

        const char *cmdPath = SB_HOME_DIR "/ax.cmd";
        const char *resPath = SB_HOME_DIR "/ax_out.json";

        // 先删旧结果，用「文件重新出现」判定本轮完成，避免读到上一轮的数据
        unlink(resPath);

        FILE *cf = fopen(cmdPath, "w");
        if (!cf) {
            SBLogSync("RT get_ui_tree: cannot write ax.cmd");
            rtOut(out, sz, taskId, "failed", NULL, "AX_CMD_WRITE_FAILED", "cannot write ax.cmd");
            return 0;
        }
        fprintf(cf, "dump\n");
        fclose(cf);

        // 3 秒上限：ax 线程 300ms 轮询一次，dump 本身几百毫秒
        int got = 0;
        for (int i = 0; i < 30; i++) {
            usleep(100000);
            if (access(resPath, F_OK) == 0) { got = 1; break; }
        }
        if (!got) {
            unlink(cmdPath);   // 别留一条迟到的 dump 给下一轮
            SBLogSync("RT get_ui_tree: ax_out.json not produced in 3s");
            rtOut(out, sz, taskId, "failed", NULL, "UI_TREE_TIMEOUT", "ax dump produced nothing in 3s");
            return 0;
        }

        // 读回 ax_out.json
        char *js = NULL;
        long jn = 0;
        FILE *rf = fopen(resPath, "r");
        if (rf) {
            fseek(rf, 0, SEEK_END);
            long len = ftell(rf);
            fseek(rf, 0, SEEK_SET);
            if (len > 0 && len < 262144) {
                js = (char *)malloc((size_t)len + 1);
                if (js) {
                    jn = (long)fread(js, 1, (size_t)len, rf);
                    js[jn] = 0;
                }
            }
            fclose(rf);
        }
        if (!js) {
            rtOut(out, sz, taskId, "failed", NULL, "UI_TREE_UNREADABLE", "ax_out.json unreadable");
            return 0;
        }

        // 压成给模型看的最小结构：app + 每项的文字和坐标
        char res[1700];
        char bundle[128];
        bundle[0] = 0;
        rtJsonStr(js, "bundle", bundle, (int)sizeof bundle);

        int used = snprintf(res, sizeof res, "{\"app\":\"%s\",\"items\":[", bundle);
        if (used < 0) used = 0;
        int cnt = 0, total = 0;
        const char *p = strstr(js, "\"elements\":[");
        if (p) {
            p += 12;
            for (;;) {
                const char *lbp = strstr(p, "\"label\":\"");
                if (!lbp) break;
                char lbl[96];
                const char *afterLbl = rtReadStr(lbp + 8, lbl, (int)sizeof lbl);
                const char *cp = strstr(lbp, "\"center\":");
                if (!cp) break;
                float cx = 0, cy = 0;
                if (sscanf(cp + 9, "[%f,%f", &cx, &cy) != 2) { p = afterLbl; continue; }
                total++;
                if (lbl[0] && cnt < limit && used < (int)sizeof res - 120) {
                    char esc[200];
                    rtEsc(lbl, esc, (int)sizeof esc);
                    int w = snprintf(res + used, sizeof res - used,
                        "%s{\"l\":\"%s\",\"x\":%.0f,\"y\":%.0f}", cnt ? "," : "", esc, cx, cy);
                    if (w > 0) { used += w; cnt++; }
                }
                p = cp + 9;
            }
        }
        if (used < (int)sizeof res - 40) snprintf(res + used, sizeof res - used, "],\"seen\":%d}", total);
        free(js);

        SBLogSync("RT get_ui_tree app=%s seen=%d sent=%d", bundle, total, cnt);
        rtOut(out, sz, taskId, "success", res, NULL, NULL);
        return 1;
    }

    // 已注册但还没实现执行体的工具，必须如实报「未实现」，不能假装成功
    rtOut(out, sz, taskId, "failed", NULL, "TOOL_NOT_IMPLEMENTED", name);
    return 0;
}
