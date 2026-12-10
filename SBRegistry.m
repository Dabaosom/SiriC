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
    char desc[512];
    // 0.5.0：1024 装不下 job_create 的多字段 schema，截断后模型会收到坏 JSON
    char schema[2048];
} SBToolEnt;

static SBToolEnt g_tools[SB_TOOL_MAX];
static int g_toolN = 0;

int SBRegAdd(const char *name, const char *desc, const char *schemaJson) {
    if (!name || !*name) return 0;
    for (int i = 0; i < g_toolN; i++) if (!strcmp(g_tools[i].name, name)) return 0;
    if (g_toolN >= SB_TOOL_MAX) { SBLogSync("TOOL full, drop %s", name); return 0; }
    SBToolEnt *e = &g_tools[g_toolN++];
    // 2026-12-01：截断要留声。前一轮 9 个工具的 desc 全都超了 224 字节被静默砍掉，
    // 模型看到的是半句话，前端日志里却什么都看不出来。
    if (desc && strlen(desc) >= sizeof e->desc) SBLogSync("TOOL desc truncated %s", name);
    if (schemaJson && strlen(schemaJson) >= sizeof e->schema) SBLogSync("TOOL schema truncated %s", name);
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
    for (int i = 0; i < g_toolN; i++) {
        if (used >= sz - 8) { SBLogSync("TOOLS json overflow at %d/%d", i, g_toolN); break; }
        used += snprintf(out + used, (size_t)(sz - used),
            "%s{\"type\":\"function\",\"function\":{\"name\":\"%s\",\"description\":\"%s\",\"parameters\":%s}}",
            i ? "," : "", g_tools[i].name, g_tools[i].desc, g_tools[i].schema);
    }
    used += snprintf(out + used, (size_t)(sz - used), "]");
    return used;
}

// Phase 2 只注册一个工具，用它把「AI → Tool → Result → AI」整条链路验证通。
// 其它能力（tap / type_text / swipe）接在截图之后逐个加。
void SBRegBoot(void) {
    if (g_toolN) return;
    SBRegAdd("open_app", "打开一个已安装的应用",
        "{\"type\":\"object\",\"properties\":{\"bundle_id\":{\"type\":\"string\",\"description\":\"应用 bundle id，例如 com.tencent.xin（微信）\"}},\"required\":[\"bundle_id\"]}");
    // Phase 5 迁移的第一个只读能力：截图。
    // 不注册 get_ui_tree：AX 全树遍历在 SpringBoard 里 1.8.114~1.8.117 四次全部拖死进程
    // （AX 语义树要求伪装请求方，日志一直是 client=0，这条链路在本环境不成立）。
    // 改走 SBScreen 已验证的渲染服务器链路（实测 268ms），坐标口径是点（pt）。
    SBRegAdd("screenshot", "截取当前屏幕，返回图片在设备上的保存路径和像素尺寸，用于查看当前界面",
        "{\"type\":\"object\",\"properties\":{\"width\":{\"type\":\"integer\",\"description\":\"输出宽度（点），默认430\"},\"height\":{\"type\":\"integer\",\"description\":\"输出高度（点），默认932\"}}}");
    // 第二个只读能力：按文字在前台 App 里定位一个元素，拿坐标。
    // 内部走 findq（只按文字查，不枚举全树），这是 1.8.25 逐条验证过、SpringBoard 全程存活的路径。
    SBRegAdd("find_element", "在当前前台应用里按文字查找界面元素，返回它的屏幕坐标（点）",
        "{\"type\":\"object\",\"properties\":{\"text\":{\"type\":\"string\",\"description\":\"要查找的文字，支持部分匹配，例如 无线、奶茶、芝士\"},\"app\":{\"type\":\"string\",\"description\":\"目标应用名或 bundle id，例如 设置、微信。省略则按当前前台应用查找\"}},\"required\":[\"text\"]}");
    // 第三个能力：坐标点击。坐标口径与 screenshot / find_element 完全一致（点，430x932）。
    SBRegAdd("tap_screen", "在屏幕指定坐标点一下，坐标单位是点，直接使用 find_element 返回的 x、y",
        "{\"type\":\"object\",\"properties\":{\"x\":{\"type\":\"number\",\"description\":\"横坐标（点）\"},\"y\":{\"type\":\"number\",\"description\":\"纵坐标（点）\"}},\"required\":[\"x\",\"y\"]}");
    // 第四个能力：视觉定位（本地 Vision OCR）。
    // 文档 Phase 5 的「视觉定位」。findq 只能按 label 匹配，第三方 App 里大量元素没 label，
    // 所以补一条看画面认字的路径：截图 → 识别文字 → 给坐标，之后接 tap_screen 点下去。
    // 纯本地，零网络，返回的 x/y 与 find_element 同一套点坐标口径。
    // 1.8.190 诊断：SpringBoard 在 tap_screen 之后不再写日志，这里打点确认
    // 到底是卡在 ocr_screen 的注册里，还是日志本身停了。
    SBLogSync("REG probe A");
    SBRegAdd("ocr_screen", "截取屏幕并识别上面的文字，返回每段文字的内容、置信度和屏幕坐标（点）。当 find_element 在某个 App 里找不到元素时，用它看界面上到底有什么",
        "{\"type\":\"object\",\"properties\":{\"max\":{\"type\":\"integer\",\"description\":\"最多返回多少条文字，默认14\"},\"reuse\":{\"type\":\"boolean\",\"description\":\"true 表示复用刚刚截图的结果，不再重新截屏，可省约300毫秒\"}}}");
    SBLogSync("REG probe B");
    // 第五个能力：写剪贴板。
    // 只提供原子能力，不替 AI 决定怎么粘贴。1.8.130 把整套粘帖塞进一个工具失败过，
    // 原因是输入框聚焦后位置会变，工具内部猜位置必错，而 AI 看不到中间过程无法纠正。
    SBRegAdd("set_clipboard", "把一段文字放进系统剪贴板，不改变屏幕。往输入框写字的标准用法：tap 输入框聚焦 → 重新截图确认位置 → long_press 该位置唤出菜单 → 截图用 ocr_screen 找「粘贴」→ tap 它",
        "{\"type\":\"object\",\"properties\":{\"text\":{\"type\":\"string\",\"description\":\"要放进剪贴板的文字，例如 奶茶\"}},\"required\":[\"text\"]}");
    // 第六个能力：长按。和 tap 同一条 IOHID 队列，只报已投递。
    SBRegAdd("long_press", "在屏幕某点按住不放。按住输入框会弹出「粘贴/自动填充」菜单，按住普通元素会出长按菜单，也可用来拖动。坐标单位是点，必须用最新截图里的位置",
        "{\"type\":\"object\",\"properties\":{\"x\":{\"type\":\"number\",\"description\":\"横坐标（点）\"},\"y\":{\"type\":\"number\",\"description\":\"纵坐标（点）\"},\"ms\":{\"type\":\"integer\",\"description\":\"按住时长毫秒，默认800，太短会变成单击\"}},\"required\":[\"x\",\"y\"]}");
    // 第七个能力：滑动手势。和 tap 同一条 IOHID 队列，只报已投递。
    SBRegAdd("swipe", "在屏幕上从一点滑到另一点，用于滚动列表。从下往上滑（y1大 y2小）内容向下滚动，方向别搞反",
        "{\"type\":\"object\",\"properties\":{\"x1\":{\"type\":\"number\",\"description\":\"起点横坐标（点）\"},\"y1\":{\"type\":\"number\",\"description\":\"起点纵坐标（点）\"},\"x2\":{\"type\":\"number\",\"description\":\"终点横坐标（点）\"},\"y2\":{\"type\":\"number\",\"description\":\"终点纵坐标（点）\"},\"ms\":{\"type\":\"integer\",\"description\":\"滑动时长毫秒，默认380，越大越慢越稳\"}},\"required\":[\"x1\",\"y1\",\"x2\",\"y2\"]}");
    // 第八个能力：App 内搜索（深链）。
    // 不输入任何字符、不碰 AX，直接跳到目标 App 的搜索结果页。
    // 只覆盖表里这些 App；其余会返回 NO_DEEPLINK，改用剪贴板路线由 AI 自己决定。
    SBRegAdd("search_in_app", "在某个 App 里搜索关键词，直接跳到它的搜索结果页，一个字都不用打。支持：淘宝、天猫、拼多多、美团、大众点评、饿了么、抖音、小红书、知乎、微博、哔哩哔哩、唯品会、高德；不在列表里的 App 会返回 NO_DEEPLINK",
        "{\"type\":\"object\",\"properties\":{\"app\":{\"type\":\"string\",\"description\":\"App 名，例如 美团、淘宝。省略则用当前 App\"},\"text\":{\"type\":\"string\",\"description\":\"要搜索的关键词，例如 奶茶\"}},\"required\":[\"text\"]}");

    // 0.5.0：任务中心。语音里说「每天八点打开微信」「连上 Wi-Fi 就播报天气」走这里。
    // 执行体在 SBRuntime，落盘由 daemon 负责；这里只描述参数。
    SBRegAdd("job_create", "创建一个自动化任务，到点或系统事件发生时自动执行。例：每天 7:30 播报天气、每隔 10 分钟检查一次、解锁后打开微信",
        "{\"type\":\"object\",\"properties\":{"
        "\"name\":{\"type\":\"string\",\"description\":\"任务名，例如 起床看天气。同名任务会覆盖更新\"},"
        "\"when\":{\"type\":\"string\",\"description\":\"daily 每天定时 / interval 每隔多少秒 / event 系统事件，默认 daily\"},"
        "\"at\":{\"type\":\"string\",\"description\":\"daily 的时间，24 小时制 HH:MM，例如 07:30\"},"
        "\"every\":{\"type\":\"integer\",\"description\":\"interval 的间隔秒数，最小 30\"},"
        "\"event\":{\"type\":\"string\",\"description\":\"event 用：unlock 解锁 / lock 上锁 / wifi_on 连上 Wi-Fi / wifi_off 断开 Wi-Fi\"},"
        "\"do\":{\"type\":\"string\",\"description\":\"到点要做什么，一句话交给 AI 执行，例如 播报今天天气\"},"
        "\"open\":{\"type\":\"string\",\"description\":\"改成直接打开某个 App 的 bundle id，例如 com.tencent.xin。给了它就不用 do\"},"
        "\"maxRuns\":{\"type\":\"integer\",\"description\":\"最多跑几次，0 或不填表示不限\"}"
        "},\"required\":[\"name\"]}");

    SBRegAdd("job_list", "列出所有自动化任务及其运行状态（下次执行时间、上次结果）。改或删任务前先用它查 id",
        "{\"type\":\"object\",\"properties\":{}}");

    SBRegAdd("job_delete", "删除一个自动化任务。用户说任务名就能删，例如 把起床看天气删了、删掉那个看天气的任务",
        "{\"type\":\"object\",\"properties\":{"
        "\"name\":{\"type\":\"string\",\"description\":\"任务名，用户怎么说就怎么填，例如 起床看天气。不用先查 id\"},"
        "\"id\":{\"type\":\"string\",\"description\":\"任务 id，形如 siri_1a2b3c4d；已经知道 id 时才给\"}"
        "}}");

    SBRegAdd("job_toggle", "启用或停用一个自动化任务，不删除。用户说名字就能开关，例如 先别跑起床看天气、把那个任务打开",
        "{\"type\":\"object\",\"properties\":{"
        "\"name\":{\"type\":\"string\",\"description\":\"任务名，用户怎么说就怎么填，例如 起床看天气\"},"
        "\"id\":{\"type\":\"string\",\"description\":\"任务 id；已经知道 id 时才给\"},"
        "\"on\":{\"type\":\"integer\",\"description\":\"1 启用，0 停用\"}"
        "},\"required\":[\"on\"]}");

    // 诊断工具：只读，不产生任何副作用。注册在册是为了过 SBRunTool 的白名单检查。
    SBRegAdd("bundle_probe", "诊断用：尝试加载指定的 dylib 或设置包，返回 dlopen 与 NSBundle 的真实错误字符串",
        "{\"type\":\"object\",\"properties\":{"
        "\"path\":{\"type\":\"string\",\"description\":\"bundle 或 dylib 的绝对路径\"}"
        "},\"required\":[\"path\"]}");

    // 1.8.196：需要用户回答时把 Siri 叫起来。
    // 背景：任务在后台跑，Siri 早被系统挂起，AI 追问"买哪种剪刀"用户听不到也点不到球。
    // 这里只负责激活（等同"嘿 Siri"），用户开口说的话由 Siri 自己进下一轮，我方不接管麦克风。
    SBRegAdd("ask_user", "需要用户补充信息、做选择时调用。会把 Siri 唤醒并进入聆听，用户直接说话就能回答。调用前先用一句话把问题说清楚、放在 question 里，Siri 起来后会连着问出来",
        "{\"type\":\"object\",\"properties\":{"
        "\"question\":{\"type\":\"string\",\"description\":\"要问用户的话，越短越好，例如 要哪种剪刀，九块九的还是二十九的\"},"
        "\"wait_ms\":{\"type\":\"integer\",\"description\":\"激活后等多久再返回，默认 800。给 Siri 一点时间起身\"}"
        "},\"required\":[\"question\"]}");
}
