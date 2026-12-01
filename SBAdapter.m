//  SBAdapter.m —— Phase 2：Model Adapter
//  Agent 只面向这一层，不关心当前用的是云端还是本地模型。
//  本层只做两件事：把「消息 + 工具」变成 OpenAI 兼容请求；把响应的 tool_calls 解析出来。
//  网络实现独立于 SBNet，避免和既有流式状态机互相污染。

#import "SiriBridge.h"
#include <string.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/time.h>

#define SB_AD_CONF_PATH   SB_HOME_DIR "/sb.conf"
#define SB_AD_CONF_ROOTFS "/rootfs/private/var/mobile/Library/SiriBridge/sb.conf"
#define SB_AD_CONF_OLD    "/var/mobile/Documents/aiassist/sb.conf"

static char g_adUrl[256]  = "https://ark.cn-beijing.volces.com/api/v3/chat/completions";
static char g_adKey[256]  = "";
static char g_adModel[64] = "deepseek-v4-1-flash-economy-261017";
static long long g_adMaxTok = 500;
static long long g_adConfAt = 0;

static long long adNowSec(void) {
    struct timeval tv;
    gettimeofday(&tv, NULL);
    return (long long)tv.tv_sec;
}

static void adLoadConf(void) {
    long long now = adNowSec();
    if (g_adConfAt && now - g_adConfAt < 10) return;
    g_adConfAt = now;
    const char *paths[3] = { SB_AD_CONF_PATH, SB_AD_CONF_ROOTFS, SB_AD_CONF_OLD };
    for (int i = 0; i < 3; i++) {
        FILE *f = fopen(paths[i], "r");
        if (!f) continue;
        char line[512];
        while (fgets(line, sizeof line, f)) {
            char *eq = strchr(line, '=');
            if (!eq) continue;
            *eq = 0;
            char *k = line;
            while (*k == ' ' || *k == '\t') k++;
            char *v = eq + 1;
            while (*v == ' ' || *v == '\t') v++;
            char *e = v + strlen(v);
            while (e > v && (e[-1] == '\n' || e[-1] == '\r' || e[-1] == ' ')) *--e = 0;
            if (!strcmp(k, "url")) snprintf(g_adUrl, sizeof g_adUrl, "%s", v);
            else if (!strcmp(k, "key")) snprintf(g_adKey, sizeof g_adKey, "%s", v);
            else if (!strcmp(k, "model")) snprintf(g_adModel, sizeof g_adModel, "%s", v);
            else if (!strcmp(k, "max_tokens")) g_adMaxTok = atoll(v);
        }
        fclose(f);
        SBLogSync("AD cfg %s model=%s max=%lld", paths[i], g_adModel, g_adMaxTok);
        break;
    }
}

// IO 状态
static id g_adSession = nil;
static id g_adDelegate = nil;
static id g_adData = nil;
static dispatch_semaphore_t g_adSem = NULL;
static int g_adDone = 0;
static int g_adHttpBad = 0;

static void adRecv(id self, SEL _cmd, id session, id task, id data) {
    if (!data) return;
    if (!g_adData) {
        Class c = objc_getClass("NSMutableData");
        g_adData = ((id (*)(id, SEL))objc_msgSend)((id)c, sel_registerName("data"));
        if (g_adData) g_adData = ((id (*)(id, SEL))objc_msgSend)(g_adData, sel_registerName("retain"));
    }
    if (g_adData) ((void (*)(id, SEL, id))objc_msgSend)(g_adData, sel_registerName("appendData:"), data);
}

static void adComplete(id self, SEL _cmd, id session, id task, id err) {
    if (err) g_adHttpBad = 1;
    g_adDone = 1;
    if (g_adSem) dispatch_semaphore_signal(g_adSem);
}

static id adMakeDelegate(void) {
    Class base = objc_getClass("NSObject");
    if (!base) return nil;
    Class cls = objc_allocateClassPair(base, "SBAdDelegate0", 0);
    if (!cls) {
        cls = objc_getClass("SBAdDelegate0");
        if (!cls) return nil;
    } else {
        class_addMethod(cls, sel_registerName("URLSession:dataTask:didReceiveData:"),
                        (IMP)adRecv, "v@:@@@");
        class_addMethod(cls, sel_registerName("URLSession:task:didCompleteWithError:"),
                        (IMP)adComplete, "v@:@@@");
        objc_registerClassPair(cls);
    }
    id o = ((id (*)(id, SEL))objc_msgSend)((id)cls, sel_registerName("alloc"));
    return ((id (*)(id, SEL))objc_msgSend)(o, sel_registerName("init"));
}

// 同步发一次原始 JSON 请求，返回响应体（C 字符串）。0=成功
int SBAdPostRaw(const char *bodyJson, double timeoutSec, char *out, int outSz) {
    if (out && outSz > 0) out[0] = 0;
    if (!bodyJson || !*bodyJson) return -1;
    adLoadConf();

    Class urlCls = objc_getClass("NSURL");
    Class reqCls = objc_getClass("NSMutableURLRequest");
    Class strCls = objc_getClass("NSString");
    Class sessCls = objc_getClass("NSURLSession");
    Class cfgCls = objc_getClass("NSURLSessionConfiguration");
    if (!urlCls || !reqCls || !strCls || !sessCls || !cfgCls) { SBLogSync("AD missing classes"); return -2; }

    id url = ((id (*)(id, SEL, id))objc_msgSend)((id)urlCls, sel_registerName("URLWithString:"), SBStr(g_adUrl));
    if (!url) { SBLogSync("AD bad url %s", g_adUrl); return -3; }
    id req = ((id (*)(id, SEL, id))objc_msgSend)((id)reqCls, sel_registerName("requestWithURL:"), url);
    if (!req) return -4;
    ((void (*)(id, SEL, id))objc_msgSend)(req, sel_registerName("setHTTPMethod:"), SBStr("POST"));
    ((void (*)(id, SEL, double))objc_msgSend)(req, sel_registerName("setTimeoutInterval:"), timeoutSec > 0 ? timeoutSec : 20.0);
    ((void (*)(id, SEL, id, id))objc_msgSend)(req, sel_registerName("setValue:forHTTPHeaderField:"),
        SBStr("application/json"), SBStr("Content-Type"));
    char hdr[300];
    snprintf(hdr, sizeof hdr, "Bearer %s", g_adKey);
    ((void (*)(id, SEL, id, id))objc_msgSend)(req, sel_registerName("setValue:forHTTPHeaderField:"),
        SBStr(hdr), SBStr("Authorization"));

    id ns = ((id (*)(id, SEL, const char *))objc_msgSend)((id)strCls, sel_registerName("stringWithUTF8String:"), bodyJson);
    id data = ((id (*)(id, SEL, unsigned long))objc_msgSend)(ns, sel_registerName("dataUsingEncoding:"), (unsigned long)4);
    if (data) ((void (*)(id, SEL, id))objc_msgSend)(req, sel_registerName("setHTTPBody:"), data);

    if (!g_adSession) {
        g_adDelegate = adMakeDelegate();
        if (!g_adDelegate) { SBLogSync("AD no delegate"); return -5; }
        g_adDelegate = ((id (*)(id, SEL))objc_msgSend)(g_adDelegate, sel_registerName("retain"));
        id cfg = ((id (*)(id, SEL))objc_msgSend)((id)cfgCls, sel_registerName("defaultSessionConfiguration"));
        g_adSession = ((id (*)(id, SEL, id, id, id))objc_msgSend)((id)sessCls,
            sel_registerName("sessionWithConfiguration:delegate:delegateQueue:"), cfg, g_adDelegate, nil);
        if (!g_adSession) { SBLogSync("AD no session"); return -6; }
        g_adSession = ((id (*)(id, SEL))objc_msgSend)(g_adSession, sel_registerName("retain"));
    }

    if (g_adData) { ((void (*)(id, SEL))objc_msgSend)(g_adData, sel_registerName("release")); g_adData = nil; }
    g_adDone = 0;
    g_adHttpBad = 0;
    if (!g_adSem) g_adSem = dispatch_semaphore_create(0);

    id task = ((id (*)(id, SEL, id))objc_msgSend)(g_adSession, sel_registerName("dataTaskWithRequest:"), req);
    if (!task) return -7;
    ((void (*)(id, SEL))objc_msgSend)(task, sel_registerName("resume"));

    long long ms = (long long)((timeoutSec > 0 ? timeoutSec : 20.0) * 1000.0);
    dispatch_time_t dt = dispatch_time(DISPATCH_TIME_NOW, ms * NSEC_PER_MSEC);
    dispatch_semaphore_wait(g_adSem, dt);

    if (!g_adDone) {
        ((void (*)(id, SEL))objc_msgSend)(task, sel_registerName("cancel"));
        SBLogSync("AD timeout");
        return -8;
    }
    if (!g_adData) { SBLogSync("AD no data err=%d", g_adHttpBad); return -9; }

    unsigned long n = ((unsigned long (*)(id, SEL))objc_msgSend)(g_adData, sel_registerName("length"));
    const char *b = (const char *)((const void *(*)(id, SEL))objc_msgSend)(g_adData, sel_registerName("bytes"));
    if (!b || !n) return -10;
    int copy = (int)(n < (unsigned long)(outSz - 1) ? n : (unsigned long)(outSz - 1));
    memcpy(out, b, (size_t)copy);
    out[copy] = 0;
    SBLogSync("AD resp bytes=%lu", n);
    return 0;
}

// ---- 解析 ----
static id adGet(id o, const char *sel) {
    if (!o || !SBHasSelC(o, sel)) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(o, sel_registerName(sel));
}
static id adGet1(id o, const char *sel, id a) {
    if (!o || !SBHasSelC(o, sel)) return nil;
    return ((id (*)(id, SEL, id))objc_msgSend)(o, sel_registerName(sel), a);
}

static void adEscape(const char *in, char *out, int sz) {
    if (!out || sz <= 0) return;
    int u = 0;
    for (const char *p = in; p && *p && u < sz - 8; p++) {
        unsigned char c = (unsigned char)*p;
        if (c == '"' || c == '\\') { out[u++] = '\\'; out[u++] = (char)c; }
        else if (c == '\n') { out[u++] = '\\'; out[u++] = 'n'; }
        else if (c == '\r') { out[u++] = '\\'; out[u++] = 'r'; }
        else if (c == '\t') { out[u++] = '\\'; out[u++] = 't'; }
        else if (c < 0x20) { }
        else out[u++] = (char)c;
    }
    out[u] = 0;
}

// 把响应解析成 {"content":"...","calls":[{"id":..,"name":..,"args":".."}]}
int SBAdParse(const char *respJson, char *out, int outSz) {
    if (out && outSz > 0) out[0] = 0;
    if (!respJson || !*respJson) return 0;
    Class dCls = objc_getClass("NSData");
    Class ser = objc_getClass("NSJSONSerialization");
    Class strCls = objc_getClass("NSString");
    if (!dCls || !ser || !strCls) return 0;

    id ns = ((id (*)(id, SEL, const char *))objc_msgSend)((id)strCls,
              sel_registerName("stringWithUTF8String:"), respJson);
    id data = ns ? ((id (*)(id, SEL, unsigned long))objc_msgSend)(ns, sel_registerName("dataUsingEncoding:"), (unsigned long)4) : nil;
    if (!data) return 0;

    id err = nil;
    id root = ((id (*)(id, SEL, id, unsigned long, id *))objc_msgSend)((id)ser,
                sel_registerName("JSONObjectWithData:options:error:"), data, 0UL, &err);
    if (!root) { SBLogSync("AD parse fail"); return 0; }

    id choices = adGet1(root, "objectForKey:", SBStr("choices"));
    if (!choices) {
        // 2026-12-01：把错误体打出来。之前只有一句 "no choices"，400 和空响应在日志里
        // 长得一模一样，排查一轮才发现是 tools[] 缓冲装不下被截断。以后 API 报什么，直接可见。
        char eb[320];
        size_t rl = strlen(respJson);
        int en = (int)(rl < sizeof eb - 1 ? rl : sizeof eb - 1);
        memcpy(eb, respJson, (size_t)en);
        eb[en] = 0;
        SBLogSync("AD no choices body=%s", eb);
        return 0;
    }
    unsigned long nc = ((unsigned long (*)(id, SEL))objc_msgSend)(choices, sel_registerName("count"));
    if (!nc) return 0;
    id ch0 = ((id (*)(id, SEL, unsigned long))objc_msgSend)(choices, sel_registerName("objectAtIndex:"), 0UL);
    id msg = adGet1(ch0, "objectForKey:", SBStr("message"));
    if (!msg) return 0;

    char content[1600];
    content[0] = 0;
    id c = adGet1(msg, "objectForKey:", SBStr("content"));
    if (SBClassIs(c, "NSString")) {
        const char *cs = (const char *)SBMsgC(c, "UTF8String");
        if (cs) snprintf(content, sizeof content, "%s", cs);
    }

    char esc[3200];
    adEscape(content, esc, (int)sizeof esc);
    int used = 0;
    used += snprintf(out + used, (size_t)(outSz - used), "{\"content\":\"%s\",\"calls\":[", esc);

    id calls = adGet1(msg, "objectForKey:", SBStr("tool_calls"));
    int ncall = 0;
    if (calls) {
        unsigned long n = ((unsigned long (*)(id, SEL))objc_msgSend)(calls, sel_registerName("count"));
        for (unsigned long i = 0; i < n && used < outSz - 16; i++) {
            id one = ((id (*)(id, SEL, unsigned long))objc_msgSend)(calls, sel_registerName("objectAtIndex:"), i);
            if (!one) continue;
            id cid = adGet1(one, "objectForKey:", SBStr("id"));
            id fn = adGet1(one, "objectForKey:", SBStr("function"));
            id nm = fn ? adGet1(fn, "objectForKey:", SBStr("name")) : nil;
            id ag = fn ? adGet1(fn, "objectForKey:", SBStr("arguments")) : nil;
            const char *csid = SBClassIs(cid, "NSString") ? (const char *)SBMsgC(cid, "UTF8String") : "";
            const char *csnm = SBClassIs(nm, "NSString") ? (const char *)SBMsgC(nm, "UTF8String") : "";
            const char *csag = SBClassIs(ag, "NSString") ? (const char *)SBMsgC(ag, "UTF8String") : "";
            char esid[128], esnm[128], esag[1600];
            adEscape(csid, esid, (int)sizeof esid);
            adEscape(csnm, esnm, (int)sizeof esnm);
            adEscape(csag, esag, (int)sizeof esag);
            used += snprintf(out + used, (size_t)(outSz - used),
                "%s{\"id\":\"%s\",\"name\":\"%s\",\"args\":\"%s\"}",
                ncall ? "," : "", esid, esnm, esag);
            ncall++;
        }
    }
    used += snprintf(out + used, (size_t)(outSz - used), "]}");
    SBLogSync("AD parsed calls=%d content=%lu", ncall, (unsigned long)strlen(content));
    return ncall;
}

const char *SBAdModel(void) { adLoadConf(); return g_adModel; }
long long SBAdMaxTok(void) { adLoadConf(); return g_adMaxTok; }
int SBAdReady(void) { adLoadConf(); return g_adKey[0] ? 1 : 0; }
