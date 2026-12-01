//  SBRegistry.m —— Phase 2：Tool Registry
//  只存「工具是什么」，绝不执行。
//  Agent 拿这里的 schema 生成 tools[]，Runtime 拿这里的 name 做合法性校验。
//  新增能力 = 注册一个工具，不改 Agent/Runtime 调度逻辑。

#import "SiriBridge.h"
#include <string.h>
#include <stdio.h>

#define SB_TOOL_MAX 24

typedef struct {
    char name[40];
    char desc[224];
    char schema[896];
} SBToolEnt;

static SBToolEnt g_tools[SB_TOOL_MAX];
static int g_toolN = 0;

int SBRegAdd(const char *name, const char *desc, const char *schemaJson) {
    if (!name || !*name) return 0;
    for (int i = 0; i < g_toolN; i++) if (!strcmp(g_tools[i].name, name)) return 0;
    if (g_toolN >= SB_TOOL_MAX) { SBLogSync("TOOL full, drop %s", name); return 0; }
    SBToolEnt *e = &g_tools[g_toolN++];
    snprintf(e->name, sizeof e->name, "%s", name);
    snprintf(e->desc, sizeof e->desc, "%s", desc ? desc : "");
    snprintf(e->schema, sizeof e->schema, "%s",
             (schemaJson && *schemaJson) ? schemaJson
                                         : "{\"type\":\"object\",\"properties\":{}}");
    SBLogSync("TOOL reg %s", e->name);
    return 1;
}

int SBRegCount(void) { return g_toolN; }

int SBRegExists(const char *name) {
    if (!name || !*name) return 0;
    for (int i = 0; i < g_toolN; i++) if (!strcmp(g_tools[i].name, name)) return 1;
    return 0;
}

const char *SBRegDesc(const char *name) {
    for (int i = 0; i < g_toolN; i++) if (!strcmp(g_tools[i].name, name)) return g_tools[i].desc;
    return "";
}

// 生成 OpenAI 兼容的 tools 数组
int SBRegToolsJSON(char *out, int sz) {
    if (!out || sz <= 8) return 0;
    int used = 0;
    used += snprintf(out + used, (size_t)(sz - used), "[");
    for (int i = 0; i < g_toolN && used < sz - 8; i++) {
        used += snprintf(out + used, (size_t)(sz - used),
            "%s{\"type\":\"function\",\"function\":{\"name\":\"%s\",\"description\":\"%s\",\"parameters\":%s}}",
            i ? "," : "", g_tools[i].name, g_tools[i].desc, g_tools[i].schema);
    }
    used += snprintf(out + used, (size_t)(sz - used), "]");
    return used;
}

// Phase 2 只注册一个工具，用它把「AI → Tool → Result → AI」整条链路验证通。
// 其它能力（screenshot / get_ui_tree / tap / swipe）等这一步跑稳再逐个加。
void SBRegBoot(void) {
    if (g_toolN) return;
    SBRegAdd("open_app", "打开一个已安装的应用",
        "{\"type\":\"object\",\"properties\":{\"bundle_id\":{\"type\":\"string\",\"description\":\"应用 bundle id，例如 com.tencent.xin（微信）\"}},\"required\":[\"bundle_id\"]}");
    // Phase 5 迁移的第一个只读能力：读前台 App 的界面元素（名字 + 屏幕坐标）
    SBRegAdd("get_ui_tree", "读取当前前台应用的界面元素列表，返回每个元素的文字和屏幕坐标，用于决定下一步点哪里",
        "{\"type\":\"object\",\"properties\":{\"limit\":{\"type\":\"integer\",\"description\":\"最多返回多少个元素，默认12，最大24\"}}}");
}
