#import "SiriBridge.h"
#include <string.h>
#include <stdlib.h>
#include <dlfcn.h>

//  L2：原生意图交还 Siri，其余交给 AI。纯 C 比较，不建 ObjC 常量。
//  1.5.6：前缀表只能挡住「打开 / 播放」这类开头词，用户实测「用微信给某某发消息」
//  被当成 AI 问题答掉了 —— 这类句子的动作词不在句首。改为两条判据：
//    ① 句首是原生动作词（原表 + 「几点」）；
//    ② 句子里同时出现「已安装 App 的名字」+「动作动词」→ 判原生。
//  App 名单在首次判定时从 LSApplicationWorkspace 枚举一次并缓存，失败就退回①。

static const char *kNative[] = {
    "调高", "调低", "音量", "亮度", "闪光灯",
    "打电话", "拨打", "发短信", "发消息", "闹钟", "提醒我", "定时",
    "导航", "带我去", "播放", "暂停", "下一首", "上一首",
    "现在几点", "现在多少点", "今天几号", "天气", "附近",
    "几点", "几号",
    NULL
};

// 1.8.59：统一路由决策（只判定、不执行）。原来「谁答」的判断分散在三处：
//   SBShortcutTry 抢快捷指令 / SBRouteNativeQuery 放原生查询 / SBRouteNative 放原生操作，
//   SBCore 里三段 if 各自打 IRX，出问题只能靠时间顺序猜。现在收敛到一个入口：
//   返回 1=快捷指令 2=原生查询 3=原生操作 0=AI，why 带命中理由，scName 带快捷指令名。
#define SB_ROUTE_AI          0
#define SB_ROUTE_SHORTCUT    1
#define SB_ROUTE_NATIVE_QUERY 2
#define SB_ROUTE_NATIVE      3

// 前向声明：比三个判据先定义
BOOL SBRouteNative(id text);
BOOL SBRouteNativeQuery(id text);
const char *SBLastRouteWhy(void);
const char *SBShortcutMatchName(const char *s);

int SBRoutePlan(id text, char *why, int whySz, char *scName, int scSz) {
    if (why && whySz > 0) why[0] = 0;
    if (scName && scSz > 0) scName[0] = 0;
    if (!text) return SB_ROUTE_AI;

    const char *s = (const char *)SBMsgC(text, "UTF8String");
    if (!s || !*s) return SB_ROUTE_AI;

    // ① 快捷指令（精确名 / 触发词 + 名单），命中就本地跑，不经 AI
    // 1.8.104：复制 / 粘贴 / 剪切是系统自带能力，必须先放行给原生，
    // 否则名单里只要有名字带「复制」「剪贴板」的快捷指令，一撞上就把指令跑起来了
    // （实测用户说「复制到剪切板」「粘贴」直接呼出快捷指令）。
    {
        static const char *kClip[] = { "复制", "粘贴", "剪切", "拷贝", "剪贴板", NULL };
        static const char *kClipQ[] = { "怎么", "为什么", "如何", "是什么", NULL };
        int hitClip = 0, askHow = 0;
        for (int i = 0; kClip[i]; i++) if (strstr(s, kClip[i])) { hitClip = 1; break; }
        if (hitClip) {
            for (int i = 0; kClipQ[i]; i++) if (strstr(s, kClipQ[i])) { askHow = 1; break; }
            if (!askHow) {
                SBLog("ROUTE native clip <%.24s>", s);
                if (why) snprintf(why, (size_t)whySz, "clip-native");
                SBCoolClear();
                return SB_ROUTE_NATIVE;
            }
        }
    }
    const char *sc = SBShortcutMatchName(s);
    if (sc && sc[0]) {
        if (scName) snprintf(scName, (size_t)scSz, "%s", sc);
        if (why) snprintf(why, (size_t)whySz, "shortcut");
        return SB_ROUTE_SHORTCUT;
    }

    // ② 原生查询（时间/通知/天气/日程/设备/通信/系统/计算，且不含开放提问词）
    if (SBRouteNativeQuery(text)) {
        if (why) snprintf(why, (size_t)whySz, "query:%s", SBLastRouteWhy());
        return SB_ROUTE_NATIVE_QUERY;
    }

    // ③ 原生操作（句首动作词 / 系统对象 / App名+动词）
    if (SBRouteNative(text)) {
        if (why) snprintf(why, (size_t)whySz, "%s", SBLastRouteWhy());
        return SB_ROUTE_NATIVE;
    }

    return SB_ROUTE_AI;
}

// 请求序号：让一行日志能串起「识别 → 路由 → 网络 → 执行 → 回答」
static unsigned long g_sbRouteSeq = 0;
unsigned long SBRouteNextSeq(void) { return ++g_sbRouteSeq; }

// 1.6.98：裸「打开 / 关闭」不再一票交系统。原来"打开"两个字就能把整句交给原生，
// 「打开通知」「打开微信的搜索」这类系统不认的说法一律变成一次静默 —— 用户眼里就是"没反应"。
// 现在只有在点明了开什么时才放行：句中含已安装 App 名（交给下面的 ②）或含系统对象。
static const char *kOpenVerb[] = { "打开", "关掉", "关闭", "开启", NULL };
static const char *kSysObj[] = {
    "设置", "控制中心", "通知中心", "蓝牙", "飞行模式", "勿扰", "专注模式",
    "个人热点", "无线局域网", "无线网络", "wi-fi", "wifi", "手电筒", "蜂窝",
    "数据流量", "低电量模式", "深色模式", "屏幕亮度", NULL
};

// 判定的理由：留给上层打一行 IRX 日志，出问题时能直接看出命中的是哪张表的哪一条
static char g_sbWhy[96];
static void sbWhySet(const char *w) {
    if (!w) { g_sbWhy[0] = 0; return; }
    snprintf(g_sbWhy, sizeof g_sbWhy, "%s", w);
}
const char *SBLastRouteWhy(void) { return g_sbWhy; }

// 动作动词：只收两字及以上的，单字（发/查/搜）误伤太多，不入表。
static const char *kVerb[] = {
    "发送", "发给", "发一条", "发个", "发送给", "发消息", "发短信", "发邮件",
    "打电话", "拨号", "拨打", "视频通话", "语音通话",
    "打开", "关闭", "播放", "暂停", "搜索", "分享", "转账", "付款", "支付",
    "扫码", "叫车", "打车", "导航", "定位", "截图", "下载", "安装", "卸载",
    "点赞", "关注", "评论", "回复", "删除", "预约", "充值", "缴费", "记录",
    NULL
};

#define SB_MAXAPP 220
static char *g_apps[SB_MAXAPP];
static char *g_appIds[SB_MAXAPP];
static int g_appCount = -1;   // -1 未枚举，0 枚举失败
static void sbLoadApps(void);

// 1.6.7：AI 下发 {"action":"app","name":"微信"} 时要能真打开，
// 所以枚举时把 bundleIdentifier 一并缓存。
static int sbOpenAppImpl(const char *bundleId) {
    void *h = dlopen("/System/Library/PrivateFrameworks/MobileCoreServices.framework/MobileCoreServices", RTLD_NOW);
    if (!h) h = dlopen("/System/Library/Frameworks/MobileCoreServices.framework/MobileCoreServices", RTLD_NOW);
    Class wc = objc_getClass("LSApplicationWorkspace");
    if (!wc) { SBLogSync("APP open: no workspace"); return 0; }
    id ws = SBMsgC((id)wc, "defaultWorkspace");
    if (!ws) return 0;
    BOOL ok = ((BOOL (*)(id, SEL, id))objc_msgSend)(ws,
        sel_registerName("openApplicationWithBundleID:"), SBStr(bundleId));
    SBLogSync("APP open %s ok=%d", bundleId, ok ? 1 : 0);
    return ok ? 1 : 0;
}

// 1.6.69：按 bundleId 直接打开。LSApplicationWorkspace 是唯一稳定入口，
// 名字匹配（localizedName）实测对「微信」miss，不能依赖。
BOOL SBOpenAppID(const char *bundleId) {
    if (!bundleId || !*bundleId) return NO;
    SBLogSync("APP open id %s", bundleId);
    return sbOpenAppImpl(bundleId);
}

BOOL SBOpenAppNamed(const char *name) {
    if (!name || !*name) return NO;
    sbLoadApps();
    for (int i = 0; i < g_appCount; i++) {
        if (!strcmp(g_apps[i], name) && g_appIds[i]) return sbOpenAppImpl(g_appIds[i]);
    }
    // 名字不完全一致时按包含关系兜底（“微信” → “微信”）
    const char *best = NULL;
    size_t bestLen = 0;
    for (int i = 0; i < g_appCount; i++) {
        size_t n = strlen(g_apps[i]);
        if (n > bestLen && strstr(name, g_apps[i])) { best = g_apps[i]; bestLen = n; }
    }
    if (best) {
        for (int i = 0; i < g_appCount; i++) if (!strcmp(g_apps[i], best)) return sbOpenAppImpl(g_appIds[i]);
    }
    SBLogSync("APP open miss %s", name);
    return NO;
}

BOOL SBOpenURLString(const char *url) {
    if (!url || !*url) return NO;
    // 1.6.8：模型给的地址里可能带中文（实测 apps.apple.com 链接里含「红果短剧」），
    // 未编码直接交给 NSURL 会在主线程上卡死。这里先把非 ASCII / 空格 / 引号做百分号编码。
    char enc[1024];
    size_t used = 0;
    for (size_t i = 0; url[i] && used + 4 < sizeof(enc); i++) {
        unsigned char c = (unsigned char)url[i];
        if (c <= 0x20 || c >= 0x7F || c == '"') {
            enc[used++] = '%';
            enc[used++] = (char)('0' + ((c >> 4) & 0xF));
            enc[used++] = (char)('0' + (c & 0xF));
        } else {
            enc[used++] = (char)c;
        }
    }
    enc[used] = 0;
    if (strncmp(enc, "http://", 7) != 0 && strncmp(enc, "https://", 8) != 0) {
        SBLogSync("URL skip scheme");
        return NO;
    }
    void *h = dlopen("/System/Library/PrivateFrameworks/MobileCoreServices.framework/MobileCoreServices", RTLD_NOW);
    if (!h) h = dlopen("/System/Library/Frameworks/MobileCoreServices.framework/MobileCoreServices", RTLD_NOW);
    Class wc = objc_getClass("LSApplicationWorkspace");
    id ws = wc ? SBMsgC((id)wc, "defaultWorkspace") : nil;
    Class urlCls = objc_getClass("NSURL");
    id u = urlCls ? ((id (*)(id, SEL, id))objc_msgSend)((id)urlCls,
        sel_registerName("URLWithString:"), SBStr(enc)) : nil;
    if (!ws || !u) { SBLogSync("URL open miss"); return NO; }
    Class dictCls = objc_getClass("NSDictionary");
    id opts = dictCls ? SBMsgC((id)dictCls, "dictionary") : nil;
    SBLogSync("URL open begin len=%lu", (unsigned long)used);
    BOOL ok = ((BOOL (*)(id, SEL, id, id))objc_msgSend)(ws,
        sel_registerName("openURL:withOptions:"), u, opts);
    SBLogSync("URL open ok=%d", ok ? 1 : 0);
    return ok ? YES : NO;
}

// 1.6.70：按任意 scheme 打开（weixin:// 这类自定义 scheme）。
// 与 SBOpenURLString 的区别只有一处：不强制 http/https。
// 实测 LSApplicationWorkspace 的 openApplicationWithBundleID 对微信返回 ok=0，
// scheme 这条路历史上验证过能通（打开 apps.apple.com 成功）。
BOOL SBOpenSchemeURL(const char *url) {
    if (!url || !*url) return NO;
    dlopen("/System/Library/PrivateFrameworks/MobileCoreServices.framework/MobileCoreServices", RTLD_NOW);
    Class wc = objc_getClass("LSApplicationWorkspace");
    id ws = wc ? SBMsgC((id)wc, "defaultWorkspace") : nil;
    Class urlCls = objc_getClass("NSURL");
    id u = urlCls ? ((id (*)(id, SEL, id))objc_msgSend)((id)urlCls,
        sel_registerName("URLWithString:"), SBStr(url)) : nil;
    if (!ws || !u) { SBLogSync("SCHEME miss %s", url); return NO; }
    Class dictCls = objc_getClass("NSDictionary");
    id opts = dictCls ? SBMsgC((id)dictCls, "dictionary") : nil;
    BOOL ok = ((BOOL (*)(id, SEL, id, id))objc_msgSend)(ws,
        sel_registerName("openURL:withOptions:"), u, opts);
    SBLogSync("SCHEME open %s ok=%d", url, ok ? 1 : 0);
    return ok ? YES : NO;
}

static void sbLoadApps(void) {
    if (g_appCount >= 0) return;
    g_appCount = 0;
    void *h = dlopen("/System/Library/PrivateFrameworks/MobileCoreServices.framework/MobileCoreServices",
                     RTLD_NOW);
    if (!h) h = dlopen("/System/Library/Frameworks/MobileCoreServices.framework/MobileCoreServices", RTLD_NOW);
    Class wc = objc_getClass("LSApplicationWorkspace");
    if (!wc) { SBLogSync("ROUTE apps: no LSApplicationWorkspace"); return; }
    id ws = SBMsgC((id)wc, "defaultWorkspace");
    if (!ws) { SBLogSync("ROUTE apps: no workspace"); return; }
    id apps = nil;
    if (SBHasSelC(ws, "allInstalledApplications")) apps = SBMsgC(ws, "allInstalledApplications");
    if (!apps && SBHasSelC(ws, "allApplications")) apps = SBMsgC(ws, "allApplications");
    if (!apps) { SBLogSync("ROUTE apps: none"); return; }

    id arr = apps;
    NSUInteger n = [arr count];
    SBLogSync("ROUTE apps: count=%lu", (unsigned long)n);
    for (NSUInteger i = 0; i < n && g_appCount < SB_MAXAPP; i++) {
        id px = [arr objectAtIndex:i];
        id nm = nil;
        if (SBHasSelC(px, "localizedName")) nm = SBMsgC(px, "localizedName");
        if (!nm) continue;
        const char *s = (const char *)SBMsgC(nm, "UTF8String");
        if (!s || strlen(s) < 2) continue;
        // 去重
        int dup = 0;
        for (int k = 0; k < g_appCount; k++) {
            if (!strcmp(g_apps[k], s)) { dup = 1; break; }
        }
        if (dup) continue;
        char *cp = strdup(s);
        id bid = SBHasSelC(px, "bundleIdentifier") ? SBMsgC(px, "bundleIdentifier") : nil;
        const char *bi = bid ? (const char *)SBMsgC(bid, "UTF8String") : NULL;
        char *cpId = bi ? strdup(bi) : NULL;
        if (cp) {
            g_apps[g_appCount] = cp;
            g_appIds[g_appCount] = cpId;
            g_appCount++;
        } 
    }
    SBLogSync("ROUTE apps: kept=%d", g_appCount);
}

static int sbCiAt(const char *s, const char *p) {
    size_t n = strlen(p);
    for (size_t i = 0; i < n; i++) {
        char a = s[i], b = p[i];
        if (a >= 'A' && a <= 'Z') a = (char)(a - 'A' + 'a');
        if (b >= 'A' && b <= 'Z') b = (char)(b - 'A' + 'a');
        if (a != b) return 0;
    }
    return 1;
}

static const char *sbSkipWs(const char *s) {
    while (*s == ' ' || *s == '\t' || *s == '\n' || *s == '\r' || *s == ',') s++;
    while ((unsigned char)s[0] == 0xEF && (unsigned char)s[1] == 0xBC && (unsigned char)s[2] == 0x8C) s += 3;
    return s;
}

// 语音识别结果会把唤醒词一起带回来（实测：`嘿Siri运行更换微信 `，中间没有空格），
// 这里按固定长度剥掉「嘿」+「Siri」，绝不能用“跳到空格”的写法——中文紧跟在 Siri 后面，
// 那样会把整句话一起吞掉（1.6.1 的 bug，导致语音唤醒时全部滑到原生分支）。
const char *SBStripWake(const char *s) {
    if (!s) return s;
    s = sbSkipWs(s);
    if (strncmp(s, "嘿", strlen("嘿")) == 0) {
        s += strlen("嘿");
    } else if (strncmp(s, "你好", strlen("你好")) == 0) {
        s += strlen("你好");
    } else if (sbCiAt(s, "hi")) {
        s += 2;
    } else if (sbCiAt(s, "hey")) {
        s += 3;
    }
    s = sbSkipWs(s);
    if (sbCiAt(s, "siri")) s += 4;
    s = sbSkipWs(s);
    return s;
}

BOOL SBRouteNative(id text) {
    if (!text) return YES;
    const char *s = (const char *)SBMsgC(text, "UTF8String");
    if (!s || !*s) return YES;
    s = SBStripWake(s);
    if (!*s) return YES;
    sbWhySet(NULL);

    for (int i = 0; kNative[i]; i++) {
        const char *p = kNative[i];
        size_t n = strlen(p);
        if (strncmp(s, p, n) == 0) {
            SBLog("ROUTE native %s", p);
            sbWhySet(p);
            return YES;
        }
    }

    // 1.8.86：给谁发消息/发微信/发短信 —— 整句放行给系统原生。
    // 实测「打开微信给臭屁果媳妇发消息」被判 ai，绕云端 1.7 秒后我们自己拆
    // open → tap → type 去拼，而系统 Siri 原生就会连着做。这类社交发送只要
    // 认出发送动词 + 指向人，就交给系统，别抢。排除带「怎么/帮我写」的（那是在问方法）。
    static const char *kMsgVerb[] = { "发消息", "发微信", "发短信", "发个消息", "发个微信",
                                      "发条消息", "发条微信", "发送给", "发消息给", NULL };
    static const char *kMsgTo[] = { "给", "跟", "和", "告诉", "转告", NULL };
    {
        int hasVerb = 0, hasTo = 0;
        for (int i = 0; kMsgVerb[i]; i++) if (strstr(s, kMsgVerb[i])) { hasVerb = 1; break; }
        if (hasVerb && !strstr(s, "怎么") && !strstr(s, "帮我写") && !strstr(s, "草稿")) {
            for (int i = 0; kMsgTo[i]; i++) if (strstr(s, kMsgTo[i])) { hasTo = 1; break; }
            if (hasTo) {
                SBLog("ROUTE native msg-send");
                sbWhySet("msg-send");
                return YES;
            }
        }
    }

    // 裸「打开 / 关闭」：只说动词不点对象，不进原生
    for (int ov = 0; kOpenVerb[ov]; ov++) {
        size_t on = strlen(kOpenVerb[ov]);
        if (strncmp(s, kOpenVerb[ov], on) != 0) continue;
        for (int i = 0; kSysObj[i]; i++) {
            if (strstr(s + on, kSysObj[i]) || strstr(s, kSysObj[i])) {
                SBLog("ROUTE native open-sysobj %s", kSysObj[i]);
                sbWhySet(kSysObj[i]);
                return YES;
            }
        }
        // 没点明对象：交给下面 ② 的「App 名 + 动词」判据，判不出就进 AI
        break;
    }

    // ② App 名 + 动作动词
    sbLoadApps();
    // 1.8.104：正在某个 App 里做接续任务时，句中出现别的 App 名不再判 native。
    // 实测「搜索和平精英」被判成 app:和平精英+搜索 → 交系统 → SAUIAppPunchOut → 跳 App Store。
    // 这里只有明确以「打开/用/拿」开头，才允许 native 接管。
    int contBusy = SBActAppName()[0] ? 1 : 0;
    int hasOpenVerb = 0;
    for (int ov = 0; kOpenVerb[ov]; ov++) {
        size_t on = strlen(kOpenVerb[ov]);
        if (!strncmp(s, kOpenVerb[ov], on)) { hasOpenVerb = 1; break; }
    }
    if (g_appCount > 0) {
        for (int a = 0; a < g_appCount; a++) {
            const char *nm = g_apps[a];
            if (!strstr(s, nm)) continue;
            if (contBusy && !hasOpenVerb) {
                SBLog("ROUTE skip native app %s (continuation)", nm);
                break;
            }
            for (int v = 0; kVerb[v]; v++) {
                if (strstr(s, kVerb[v])) {
                    SBLog("ROUTE app %s verb %s", nm, kVerb[v]);
                    char b[96];
                    snprintf(b, sizeof b, "app:%s+%s", nm, kVerb[v]);
                    sbWhySet(b);
                    return YES;
                }
            }
            // 句首「用X」也算操作：用微信… / 用支付宝…
            if (strncmp(s, "用", strlen("用")) == 0 || strncmp(s, "拿", strlen("拿")) == 0) {
                SBLog("ROUTE app %s 用", nm);
                char b[96];
                snprintf(b, sizeof b, "app:%s+用", nm);
                sbWhySet(b);
                return YES;
            }
            break;
        }
    }
    return NO;
}

// 1.6.21：原生能力白名单 —— 系统自己能答的纯查询（时间、天气、日程、设备状态…），
// 不接管、不请求 AI，整句放行让 Siri 用真实数据作答。
// 原则是「宁可漏判给 AI，也不要把开放问题丢给系统变成网页搜索」，所以：
//   ① 必须命中某类关键词；② 出现开放提问特征（为什么/怎么/是什么/介绍/写/翻译…）一律排除。
static const char *kQTime[]  = { "几点", "几号", "星期几", "周几", "什么日子", "日期", "今天几", NULL };
// 1.6.98：通知是系统自己的一个完整域（设备上有 SiriNotificationsIntents + Notifications.siriUIBundle），
// 但我们原来的四张表里"通知"一个字都没有，所以「看通知/读通知」必然整句滑进 AI，
// AI 没有执行能力只能生成一段话 —— 这就是"看起来在搪塞"的来源。现在显式归到通知域。
static const char *kQNotify[] = { "通知", "未读", "消息提示", "新消息", "通知中心", "播报通知", NULL };
static const char *kQWeather[] = { "天气", "气温", "多少度", "下雨", "下雪", "带伞", "空气质量", "雾霾", "风力", NULL };
static const char *kQAgenda[] = { "日程", "安排", "待办", "提醒我", "闹钟", "计时器", "倒计时", "会议", "课表", NULL };
static const char *kQDevice[] = { "电量", "电池", "充电", "存储", "内存", "剩余空间", "信号", "网络", NULL };
static const char *kQComm[]   = { "打电话给", "拨给", "发短信给", "发消息给", "发微信给", "发个消息", NULL };
static const char *kQSys[]    = { "导航", "播放", "暂停", "音量", "亮度", "静音", "勿扰", "专注模式", NULL };
static const char *kQCalc[]   = { "等于多少", "换算", "折合", "乘以", "除以", "加上", "减去", NULL };

// 开放问题特征：出现任何一个都不交原生
static const char *kOpen[] = {
    "为什么", "怎么", "如何", "是什么", "什么区别", "区别", "原理", "介绍", "讲讲", "说说",
    "写", "帮我写", "翻译", "解释", "评价", "推荐", "建议", "怎么办", "好不好",
    NULL
};

static int sbHitAny(const char *s, const char **tab) {
    for (int i = 0; tab[i]; i++) if (strstr(s, tab[i])) return 1;
    return 0;
}

BOOL SBRouteNativeQuery(id text) {
    if (!text) return NO;
    const char *s = (const char *)SBMsgC(text, "UTF8String");
    if (!s || !*s) return NO;
    s = SBStripWake(s);
    if (!*s) return NO;
    if (strlen(s) > 40) return NO;          // 长句多半是开放问题
    sbWhySet(NULL);

    if (sbHitAny(s, kOpen)) return NO;

    const char *why = NULL;
    if (sbHitAny(s, kQNotify)) why = "notify";
    else if (sbHitAny(s, kQTime)) why = "time";
    else if (sbHitAny(s, kQWeather)) why = "weather";
    else if (sbHitAny(s, kQAgenda)) why = "agenda";
    else if (sbHitAny(s, kQDevice)) why = "device";
    else if (sbHitAny(s, kQComm)) why = "comm";
    else if (sbHitAny(s, kQSys)) why = "sys";
    else if (sbHitAny(s, kQCalc)) why = "calc";
    if (!why) return NO;

    SBLog("ROUTE query %s", why);
    sbWhySet(why);
    return YES;
}

// ===== 1.8.81 本地快速分流（白名单，只判定不执行）=====
// 目的：把「打开某 App / 点某按钮 / 回桌面」这类无歧义指令在规则层就认出来，
// 不让它们进模型。实测 FunctionGemma 会拒「购买/发送」这类词，所以这里走白名单：
// 认不出的句子一律不命中，交给下游（云端），而不是靠模型自己判断该不该做。
// 注意方向：这里是「能做才放行」，不是「像危险才拦」，所以专有名词越离谱越安全。

static const char *kQuickSens[] = {
    "支付", "付款", "购买", "下单", "确认订单", "转账", "红包",
    "发送", "发送给", "删除", "退款", "充值", "缴费", "还款", NULL
};

// 去尾部空白与语气词（「看一眼」「一下」「吧」）。语音识别每句都带尾空格，
// 1.8.81 实测 quick(tap|确定 ) 带着空格传给执行层，会匹配不到控件。
static void sbQuickTrimTail(char *s) {
    size_t n = strlen(s);
    while (n > 0 && (s[n-1] == ' ' || s[n-1] == '\t' || s[n-1] == '\n' || s[n-1] == '\r')) s[--n] = 0;
    static const char *kTail[] = { "看一眼", "看一下", "一下吧", "一下", "看看", "看下", "吧", NULL };
    for (int i = 0; kTail[i]; i++) {
        size_t m = strlen(kTail[i]);
        if (n >= m && strcmp(s + n - m, kTail[i]) == 0) { n -= m; s[n] = 0; break; }
    }
    while (n > 0 && (s[n-1] == ' ' || s[n-1] == '\t')) s[--n] = 0;
}

BOOL SBQuickSensitive(const char *s) {
    if (!s) return NO;
    for (int i = 0; kQuickSens[i]; i++) if (strstr(s, kQuickSens[i])) return YES;
    return NO;
}

// 返回 1=命中白名单（act/arg 有值），0=未命中。
// act: "open" / "tap" / "home" / "swipe"
int SBQuickClassify(const char *raw, char *act, int actSz, char *arg, int argSz) {
    if (act && actSz > 0) act[0] = 0;
    if (arg && argSz > 0) arg[0] = 0;
    if (!raw || !*raw) return 0;
    const char *s = SBStripWake(raw);
    if (!s || !*s) return 0;
    size_t n = strlen(s);
    if (n > 48) return 0;                 // 长句不可信，交云端（16 个中文字以内）

    // ① 回桌面
    if (strstr(s, "桌面") || strstr(s, "主屏") || strstr(s, "主屏幕") ||
        !strcmp(s, "退出") || !strcmp(s, "退出去")) {
        if (n <= 12) { if (act) snprintf(act, actSz, "home"); return 1; }
    }

    // ② 打开 X —— 只判句式，不查 App 名表。
    // 1.8.82：localizedName 对「微信」返回的不是中文名（1.6.69 已记录），
    // 拿表去匹配等于把微信这类主力 App 全排除；而执行层的 axBundleForName
    // 能把「微信」正确映射到 com.tencent.xin。名字原样交下去即可。
    static const char *kOpenV[] = { "打开", "启动", "进入", "开启", NULL };
    static const char *kSkipObj[] = { "通知", "控制中心", "蓝牙", "飞行模式", "设置",
                                      "无线", "wifi", "wi-fi", "蜂窝", "热点",
                                      "勿扰", "手电筒", "亮度", "音量", NULL };
    for (int i = 0; kOpenV[i]; i++) {
        size_t m = strlen(kOpenV[i]);
        if (strncmp(s, kOpenV[i], m) != 0) continue;
        char rest[64];
        snprintf(rest, sizeof rest, "%s", s + m);
        sbQuickTrimTail(rest);
        size_t rn = strlen(rest);
        if (rn == 0 || rn > 24) break;
        if (SBQuickSensitive(rest) || strstr(rest, "的")) break;
        int asciiOnly = 1;
        for (size_t k = 0; k < rn; k++) if ((unsigned char)rest[k] >= 0x80) { asciiOnly = 0; break; }
        if (asciiOnly ? (rn < 2) : (rn < 6)) break;   // 中文至少两个字
        int skip = 0;
        for (int k = 0; kSkipObj[k]; k++) if (strstr(rest, kSkipObj[k])) { skip = 1; break; }
        if (skip) break;
        if (act) snprintf(act, actSz, "open");
        if (arg) snprintf(arg, argSz, "%s", rest);
        return 1;
    }

    // ③ 点 X —— 无法核对目标是否存在，只用长度与敏感词设防
    static const char *kTapV[] = { "点击", "点一下", "点开", "按一下", "戳一下", NULL };
    for (int i = 0; kTapV[i]; i++) {
        size_t m = strlen(kTapV[i]);
        if (strncmp(s, kTapV[i], m) != 0) continue;
        char rest[64];
        snprintf(rest, sizeof rest, "%s", s + m);
        sbQuickTrimTail(rest);
        if (!*rest || strlen(rest) > 12) break;
        if (SBQuickSensitive(rest) || strstr(rest, "的")) break;
        if (act) snprintf(act, actSz, "tap");
        if (arg) snprintf(arg, argSz, "%s", rest);
        return 1;
    }

    // ④ 滑动
    if (strstr(s, "往上划") || strstr(s, "往下划") || strstr(s, "上翻") ||
        strstr(s, "下翻") || strstr(s, "翻页")) {
        if (act) snprintf(act, actSz, "swipe");
        if (arg) snprintf(arg, argSz, "%s", strstr(s, "上") ? "up" : "down");
        return 1;
    }
    return 0;
}
