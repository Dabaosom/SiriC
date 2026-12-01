//  SBRuntime.m —— Phase 2：Execution Runtime
//  只做四件事：工具是否存在 → 参数是否合法 → 调用真实能力 → 返回统一 JSON。
//  绝不理解自然语言、绝不自己排执行顺序、绝不伪造成功。

#import "SiriBridge.h"
#include <string.h>
#include <stdio.h>
#include <stdlib.h>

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

    // Phase 5 第一个迁移模块：UI 树（只读，不改状态）
    if (!strcmp(name, "get_ui_tree")) {
        int limit = 12;
        const char *lp = strstr(argsJson ? argsJson : "", "\"limit\"");
        if (lp) {
            const char *c = strchr(lp, ':');
            if (c) { int v = atoi(c + 1); if (v > 0) limit = v; }
        }
        SBLogSync("RT get_ui_tree limit=%d", limit);
        char res[1700];
        // 1.8.116：改走等待侧超时，卡住最多 2 秒就返回 TIMEOUT，不会拖住 Agent 线程
        int ok = SBAxisUITreeWait(limit, res, (int)sizeof res, 2000);
        if (!ok) {
            // 拿不到树不是「工具不存在」，把具体原因如实交给 AI
            char code[64], msg[96];
            snprintf(code, sizeof code, "UI_TREE_UNAVAILABLE");
            snprintf(msg, sizeof msg, "%s", res[0] ? res : "no foreground app");
            rtOut(out, sz, taskId, "failed", NULL, code, msg);
            return 0;
        }
        rtOut(out, sz, taskId, "success", res, NULL, NULL);
        return 1;
    }

    // 已注册但还没实现执行体的工具，必须如实报「未实现」，不能假装成功
    rtOut(out, sz, taskId, "failed", NULL, "TOOL_NOT_IMPLEMENTED", name);
    return 0;
}
