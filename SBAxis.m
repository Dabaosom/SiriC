// SBAxis.m — 1.7.5
// 观察层第二块：AX 语义查询（跨进程"看控件"，不注入目标 App）。
//
// 依据《读屏+触摸+App内操作_实现方案》§2.3 与 ios-mcp 逆向结论，走私有三件套：
//   _AXSApplicationAccessibilitySetEnabled(YES)   激活 AX 运行时
//   _AXUIElementCreateAppElementWithPid(pid)      建目标进程的元素（公开的
//                                                AXUIElementCreateApplication 在
//                                                SpringBoard 里拿不到东西，这是此前
//                                                "三根全 null" 的真因）
//   __AXSetRequestingClient(2) / _AXOverrideRequestingClientType(2)  伪装请求方
// 另加 _AXAddAssociatedPid(自身,目标) 双向关联 + AXUIElementSetMessagingTimeout(0.25)
// 防卡死。命中走公开的 AXUIElementCopyElementAtPosition（app 元素有效后它才工作）。
//
// 命令通道：SB_HOME_DIR/ax.cmd
//   state                只回状态（符号是否齐、AXS 是否启用、前台 pid）
//   front                回前台 App（pid / bundleId）
//   at X Y               点查：该坐标下的元素 role/label/value/frame
//   tapat X Y            点查 → 真实 tap（SBTouch）→ 400ms 后再点查，前后对比写回
//   attr X Y NAME        点查并读一个属性（NAME 为 AXLabel/AXValue/AXRole…）
// 结果：SB_HOME_DIR/ax_out.json + 日志一行 AX ...（UTF-8 文本按 C 字符串写，不用 @"…"）

#import "SiriBridge.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>
#include <dlfcn.h>
#include <pthread.h>
#include <sys/time.h>
#import <CoreFoundation/CoreFoundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <objc/runtime.h>
#include <mach-o/dyld.h>
#include <sys/sysctl.h>
#include <dispatch/dispatch.h>
#include <errno.h>
#include <mach/mach_time.h>
#include <semaphore.h>

#define AX_CMD_FILE  SB_HOME_DIR "/ax.cmd"
// RootHide 的 SpringBoard 对 /var/mobile/Library 一律 ENOENT（实测 errno=2），
// 命令通道与所有结果 JSON 一律走日志所在容器目录 —— 那里已被证明可读写。
#define AX_DIR_FB    "/var/mobile/Documents/SiriBridge/io"
#define AX_CMD_FALLBACK AX_DIR_FB "/ax.cmd"
#define AX_OUT_FILE  AX_DIR_FB "/ax_out.json"
#define AX_OCR_FILE  AX_DIR_FB "/ax_ocr.json"
#define AX_SEE_FILE  AX_DIR_FB "/ax_see.json"
#define AX_PANEL_FILE AX_DIR_FB "/ax_panel.json"
#define AX_TRACE_FILE AX_DIR_FB "/ax_trace.log"
#define AX_HIT_FILE  AX_DIR_FB "/ax_hit.json"
#define AX_ACT_FILE  AX_DIR_FB "/ax_act.json"
#define AX_LAUNCH_FILE AX_DIR_FB "/ax_launch.json"
#define AX_WHERE_FILE  SB_HOME_DIR "/ax_where.json"
#define AX_FLOW_CMD    SB_HOME_DIR "/flow.cmd"
#define AX_FLOW_FILE   SB_HOME_DIR "/ax_flow.json"
#define AX_QUERY_FILE  SB_HOME_DIR "/ax_query.json"
#define AX_OBJC_FILE   SB_HOME_DIR "/ax_objc.json"
#define AX_APPS_FILE   SB_HOME_DIR "/ax_apps.json"
#define AX_MARK_FILE SB_HOME_DIR "/ax_boot.txt"

typedef const struct __AXUIElement *AXEl;

typedef AXEl (*AXCreateAppPidFn)(int pid);
typedef int  (*AXCopyAttrFn)(AXEl, CFStringRef, CFTypeRef *);
// 1.8.120：iOS 上 AXUIElementCopyElementAtPosition 的 ABI 与 macOS 不同 ——
// 出参在第二个位置（x1），浮点坐标走 d0/d1；按 macOS 的 (app,x,y,&out) 传会拿到 -25215。
typedef int  (*AXHitTestFn)(AXEl, AXEl *, float, float);
typedef int  (*AXHitTestCtxFn)(AXEl, unsigned, AXEl *, int, float, float);
typedef int  (*AXHitTestDispFn)(AXEl, unsigned, AXEl *, int, float, float);
typedef void (*AXPrimeDisplayFn)(void);
typedef void (*AXVOConfirmFn)(int);
typedef int  (*AXVOConfirmedFn)(void);
typedef int  (*AXIsAssocFn)(int);
typedef int  (*AXSetTimeoutFn)(AXEl, float);
typedef int  (*AXPerformActionFn)(AXEl, CFStringRef);
typedef int  (*AXAddAssocFn)(int, int, int);
typedef void (*AXSetClientFn)(int);
typedef void (*AXOverrideClientTypeFn)(int);
typedef void (*AXSetEnabledFn)(int);
typedef int  (*AXEnabledFn)(void);
typedef int  (*AXFrontPidFn)(void);
typedef int  (*AXValueGetValueFn)(CFTypeRef, int, void *);
typedef AXEl (*AXSysCreateFn)(void);
typedef int  (*AXGetPidFn)(AXEl, int *);
typedef int  (*AXCopyNamesFn)(AXEl, CFArrayRef *);
typedef int  (*AXSetAttrFn)(AXEl, CFStringRef, CFTypeRef);

static AXCreateAppPidFn        g_axCreateApp = NULL;
static AXCopyAttrFn            g_axCopyAttr = NULL;
static AXHitTestFn             g_axHitTest = NULL;
static AXSetTimeoutFn          g_axTimeout = NULL;
static AXPerformActionFn       g_axAction = NULL;
static AXAddAssocFn            g_axAddAssoc = NULL;
static AXSetClientFn           g_axSetClient = NULL;
static AXOverrideClientTypeFn  g_axOverrideType = NULL;
static AXSetEnabledFn          g_axSetEnabled = NULL;
static AXEnabledFn             g_axEnabled = NULL;
static AXFrontPidFn            g_axFrontPid = NULL;
static AXValueGetValueFn       g_axValueGet = NULL;
static AXSysCreateFn           g_axSysCreate = NULL;
static AXGetPidFn              g_axGetPid = NULL;
static AXCopyNamesFn           g_axCopyNames = NULL;
static AXSetAttrFn             g_axSetAttr = NULL;   // 1.8.102：往输入框写文字
static AXHitTestCtxFn          g_axHitCtx = NULL;
static AXHitTestDispFn         g_axHitDisp = NULL;
static AXPrimeDisplayFn        g_axPrimeDisp = NULL;   // _AXDevicePrimeDisplayManager
static AXVOConfirmFn           g_axVOConfirm = NULL;   // _AXSVoiceOverTouchSetUsageConfirmed
static AXVOConfirmedFn         g_axVOConfirmed = NULL; // _AXSVoiceOverTouchUsageConfirmed
static AXIsAssocFn             g_axIsAssoc = NULL;     // _AXIsPidAssociated
static id                      g_axUIClient = nil;     // AXUIClient(VoiceOver)
static id                      g_axUIDelegate = nil;
static int                     g_axPrimed = 0;         // 已 prime + 已注册 AX 服务
static void                   *g_axHandle = NULL;
static int                     g_axTargetPid = 0;   // ap 命令手工指定目标进程
static int                     g_axSkipFrontCheck = 0;  // actf 强制跳过"是否在屏幕上"的预检

static int g_axResolved = 0;
static int g_axActive = 0;      // AXS 已启用
static int g_axClientSet = 0;
static int g_axQueries = 0;
static int g_axHits = 0;
static int g_axFails = 0;
static pthread_t g_axThread;
static int g_axThreadUp = 0;

// ------------------------------------------------------------------ 工具

static CFStringRef axStr(const char *s) {
    if (!s) return NULL;
    return CFStringCreateWithCString(NULL, s, kCFStringEncodingUTF8);
}

static void axMarker(const char *tag) {
    FILE *f = fopen(AX_MARK_FILE, "a");
    if (!f) return;
    struct timeval tv;
    gettimeofday(&tv, NULL);
    fprintf(f, "%ld %s\n", (long)tv.tv_sec, tag);
    fflush(f);
    fclose(f);
}

static long axNowMs(void) {
    struct timeval tv;
    gettimeofday(&tv, NULL);
    return tv.tv_sec * 1000L + tv.tv_usec / 1000L;
}

// CFString → C 缓冲（UTF-8）
static int axCFStrTo(char *dst, size_t cap, CFStringRef s) {
    if (!dst || cap == 0) return 0;
    dst[0] = 0;
    if (!s) return 0;
    if (CFGetTypeID(s) != CFStringGetTypeID()) {
        return 0;
    }
    return CFStringGetCString(s, dst, (CFIndex)cap, kCFStringEncodingUTF8) ? 1 : 0;
}

// 任意 CFType → 可读文本（字符串/数字/布尔）
static int axAnyTo(char *dst, size_t cap, CFTypeRef v) {
    if (!dst || cap == 0) return 0;
    dst[0] = 0;
    if (!v) return 0;

    CFTypeID t = CFGetTypeID(v);
    if (t == CFStringGetTypeID()) return axCFStrTo(dst, cap, (CFStringRef)v);
    if (t == CFNumberGetTypeID()) {
        double d = 0;
        if (CFNumberGetValue((CFNumberRef)v, kCFNumberDoubleType, &d)) {
            snprintf(dst, cap, "%g", d);
            return 1;
        }
        return 0;
    }
    if (t == CFBooleanGetTypeID()) {
        snprintf(dst, cap, "%d", CFBooleanGetValue((CFBooleanRef)v) ? 1 : 0);
        return 1;
    }
    if (t == CFArrayGetTypeID()) {
        snprintf(dst, cap, "[array %ld]", (long)CFArrayGetCount((CFArrayRef)v));
        return 1;
    }
    return 0;
}

// JSON 字符串转义
static void axEsc(char *dst, size_t cap, const char *src) {
    if (!dst || cap == 0) return;
    size_t j = 0;
    if (!src) { dst[0] = 0; return; }
    for (size_t i = 0; src[i] && j + 2 < cap; i++) {
        unsigned char c = (unsigned char)src[i];
        if (c == '"' || c == '\\') { dst[j++] = '\\'; dst[j++] = (char)c; }
        else if (c == '\n') { dst[j++] = '\\'; dst[j++] = 'n'; }
        else if (c == '\r') { dst[j++] = '\\'; dst[j++] = 'r'; }
        else if (c == '\t') { dst[j++] = '\\'; dst[j++] = 't'; }
        else if (c < 0x20) { dst[j++] = ' '; }
        else { dst[j++] = (char)c; }
    }
    dst[j] = 0;
}

// ------------------------------------------------------------------ 符号

static void *axDlopenAny(const char **cands, int n) {
    for (int i = 0; i < n; i++) {
        void *h = dlopen(cands[i], RTLD_LAZY);
        if (h) return h;
    }
    return NULL;
}

// 跨已加载镜像找符号：iOS 17 上 AXFrontBoardFocusedAppPID 只在 SpringBoardUI/AXFrontBoardUtils 这类导出表里
static void *axDlsymAcrossImages(const char *sym, char *hitName, size_t cap) {
    int cnt = _dyld_image_count();
    for (int i = 0; i < cnt; i++) {
        const char *path = _dyld_get_image_name(i);
        if (!path) continue;
        const char *base = strrchr(path, '/');
        base = base ? base + 1 : path;
        if (!strstr(base, "SpringBoard") && !strstr(base, "AX") && !strstr(base, "Accessibility"))
            continue;
        void *h = dlopen(path, RTLD_LAZY);
        if (!h) continue;
        void *p = dlsym(h, sym);
        if (p) {
            if (hitName && cap) {
                size_t n = strlen(base);
                if (n >= cap) n = cap - 1;
                memcpy(hitName, base, n);
                hitName[n] = 0;
            }
            return p;
        }
    }
    return NULL;
}

static int axResolve(void) {
    if (g_axResolved) return 1;
    g_axResolved = 1;

    const char *cands[8] = {
        "/System/Library/PrivateFrameworks/AXRuntime.framework/AXRuntime",
        "/System/Library/PrivateFrameworks/Accessibility.framework/Accessibility",
        "/System/Library/PrivateFrameworks/AccessibilityUtilities.framework/AccessibilityUtilities",
        "/System/Library/PrivateFrameworks/AccessibilitySharedSupport.framework/AccessibilitySharedSupport",
        "/System/Library/PrivateFrameworks/AccessibilityUI.framework/AccessibilityUI",
        "/usr/lib/libAccessibility.dylib",
        "/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices",
        "/System/Library/Frameworks/HIServices.framework/HIServices"
    };

    void *h = axDlopenAny(cands, 8);
    g_axHandle = h;

    // 公共符号优先 RTLD_DEFAULT（若 SpringBoard 已加载 HIServices）
    g_axCopyAttr    = (AXCopyAttrFn)dlsym(RTLD_DEFAULT, "AXUIElementCopyAttributeValue");
    g_axHitTest     = (AXHitTestFn)dlsym(RTLD_DEFAULT, "AXUIElementCopyElementAtPosition");
    g_axTimeout     = (AXSetTimeoutFn)dlsym(RTLD_DEFAULT, "AXUIElementSetMessagingTimeout");
    g_axAction      = (AXPerformActionFn)dlsym(RTLD_DEFAULT, "AXUIElementPerformAction");
    g_axSetEnabled  = (AXSetEnabledFn)dlsym(RTLD_DEFAULT, "_AXSApplicationAccessibilitySetEnabled");
    g_axEnabled     = (AXEnabledFn)dlsym(RTLD_DEFAULT, "_AXSApplicationAccessibilityEnabled");

    if (h && !g_axCopyAttr)    g_axCopyAttr = (AXCopyAttrFn)dlsym(h, "AXUIElementCopyAttributeValue");
    if (h && !g_axHitTest)    g_axHitTest = (AXHitTestFn)dlsym(h, "AXUIElementCopyElementAtPosition");
    if (h && !g_axTimeout)    g_axTimeout = (AXSetTimeoutFn)dlsym(h, "AXUIElementSetMessagingTimeout");
    if (h && !g_axSetEnabled) g_axSetEnabled = (AXSetEnabledFn)dlsym(h, "_AXSApplicationAccessibilitySetEnabled");
    if (h && !g_axEnabled)    g_axEnabled = (AXEnabledFn)dlsym(h, "_AXSApplicationAccessibilityEnabled");

    const char *privateSyms[5] = { 0 };
    privateSyms[0] = "_AXUIElementCreateAppElementWithPid";
    privateSyms[1] = "__AXSetRequestingClient";
    privateSyms[2] = "_AXOverrideRequestingClientType";
    privateSyms[3] = "_AXAddAssociatedPid";
    privateSyms[4] = "AXFrontBoardFocusedAppPID";

    void *priv = h;
    if (!priv) priv = RTLD_DEFAULT;
    g_axCreateApp    = (AXCreateAppPidFn)dlsym(priv, privateSyms[0]);
    g_axSetClient    = (AXSetClientFn)dlsym(priv, privateSyms[1]);
    g_axOverrideType = (AXOverrideClientTypeFn)dlsym(priv, privateSyms[2]);
    g_axAddAssoc     = (AXAddAssocFn)dlsym(priv, privateSyms[3]);
    g_axFrontPid     = (AXFrontPidFn)dlsym(priv, privateSyms[4]);
    if (!g_axFrontPid) {
        char nm[64] = { 0 };
        void *p = axDlsymAcrossImages("AXFrontBoardFocusedAppPID", nm, sizeof nm);
        if (p) { g_axFrontPid = (AXFrontPidFn)p; SBLogSync("AX frontPid src=%s", nm); }
    }
    if (!g_axCreateApp) {
        char nm[64] = { 0 };
        void *p = axDlsymAcrossImages("_AXUIElementCreateAppElementWithPid", nm, sizeof nm);
        if (p) { g_axCreateApp = (AXCreateAppPidFn)p; SBLogSync("AX createApp src=%s", nm); }
    }

    g_axValueGet = (AXValueGetValueFn)dlsym(RTLD_DEFAULT, "AXValueGetValue");    if (!g_axValueGet && h) g_axValueGet = (AXValueGetValueFn)dlsym(h, "AXValueGetValue");

    g_axSysCreate = (AXSysCreateFn)dlsym(RTLD_DEFAULT, "AXUIElementCreateSystemWide");
    if (!g_axSysCreate && h) g_axSysCreate = (AXSysCreateFn)dlsym(h, "AXUIElementCreateSystemWide");
    g_axGetPid = (AXGetPidFn)dlsym(RTLD_DEFAULT, "AXUIElementGetPid");
    if (!g_axGetPid && h) g_axGetPid = (AXGetPidFn)dlsym(h, "AXUIElementGetPid");
    g_axCopyNames = (AXCopyNamesFn)dlsym(RTLD_DEFAULT, "AXUIElementCopyAttributeNames");
    if (!g_axCopyNames && h) g_axCopyNames = (AXCopyNamesFn)dlsym(h, "AXUIElementCopyAttributeNames");
    // 1.8.102：写值（搜索框填词）。公开 API，AXUIElementSetAttributeValue。
    g_axSetAttr = (AXSetAttrFn)dlsym(RTLD_DEFAULT, "AXUIElementSetAttributeValue");
    if (!g_axSetAttr && h) g_axSetAttr = (AXSetAttrFn)dlsym(h, "AXUIElementSetAttributeValue");

    // 1.8.120：ios-mcp 用到的补充符号
    g_axHitCtx = (AXHitTestCtxFn)dlsym(RTLD_DEFAULT, "AXUIElementCopyElementUsingContextIdAtPosition");
    if (!g_axHitCtx && h) g_axHitCtx = (AXHitTestCtxFn)dlsym(h, "AXUIElementCopyElementUsingContextIdAtPosition");
    g_axHitDisp = (AXHitTestDispFn)dlsym(RTLD_DEFAULT, "AXUIElementCopyElementUsingDisplayIdAtPosition");
    if (!g_axHitDisp && h) g_axHitDisp = (AXHitTestDispFn)dlsym(h, "AXUIElementCopyElementUsingDisplayIdAtPosition");
    g_axPrimeDisp = (AXPrimeDisplayFn)dlsym(RTLD_DEFAULT, "_AXDevicePrimeDisplayManager");
    if (!g_axPrimeDisp) {
        void *p = axDlsymAcrossImages("_AXDevicePrimeDisplayManager", NULL, 0);
        if (p) g_axPrimeDisp = (AXPrimeDisplayFn)p;
    }
    g_axVOConfirm = (AXVOConfirmFn)dlsym(RTLD_DEFAULT, "_AXSVoiceOverTouchSetUsageConfirmed");
    if (!g_axVOConfirm) g_axVOConfirm = (AXVOConfirmFn)dlsym(RTLD_DEFAULT, "__AXSVoiceOverTouchSetUsageConfirmed");
    if (!g_axVOConfirm && h) g_axVOConfirm = (AXVOConfirmFn)dlsym(h, "_AXSVoiceOverTouchSetUsageConfirmed");
    g_axVOConfirmed = (AXVOConfirmedFn)dlsym(RTLD_DEFAULT, "_AXSVoiceOverTouchUsageConfirmed");
    if (!g_axVOConfirmed) g_axVOConfirmed = (AXVOConfirmedFn)dlsym(RTLD_DEFAULT, "__AXSVoiceOverTouchUsageConfirmed");
    if (!g_axVOConfirmed && h) g_axVOConfirmed = (AXVOConfirmedFn)dlsym(h, "_AXSVoiceOverTouchUsageConfirmed");
    g_axIsAssoc = (AXIsAssocFn)dlsym(RTLD_DEFAULT, "_AXIsPidAssociated");
    if (!g_axIsAssoc && h) g_axIsAssoc = (AXIsAssocFn)dlsym(h, "_AXIsPidAssociated");

    SBLogSync("AX sym create=%d copy=%d hit=%d timeout=%d setEn=%d en=%d client=%d over=%d assoc=%d front=%d h=%d",
              g_axCreateApp ? 1 : 0, g_axCopyAttr ? 1 : 0, g_axHitTest ? 1 : 0,
              g_axTimeout ? 1 : 0, g_axSetEnabled ? 1 : 0, g_axEnabled ? 1 : 0,
              g_axSetClient ? 1 : 0, g_axOverrideType ? 1 : 0, g_axAddAssoc ? 1 : 0,
              g_axFrontPid ? 1 : 0, h ? 1 : 0);
    SBLogSync("AX sym2 hitctx=%d hitdisp=%d prime=%d vo=%d voset=%d isassoc=%d",
              g_axHitCtx ? 1 : 0, g_axHitDisp ? 1 : 0, g_axPrimeDisp ? 1 : 0,
              g_axVOConfirmed ? 1 : 0, g_axVOConfirm ? 1 : 0, g_axIsAssoc ? 1 : 0);
    return 1;
}

// ------------------------------------------------------------------ 激活 AX 服务（1.8.120）
// 只设 _AXSApplicationAccessibilitySetEnabled(YES) 不够：AXRuntime 的服务没起来，
// 后续所有跨进程调用都返回私有错误码。ios-mcp 的做法是：
//   1) _AXDevicePrimeDisplayManager()
//   2) _AXSApplicationAccessibilitySetEnabled(YES) + _AXSVoiceOverTouchSetUsageConfirmed(YES)
//   3) dlopen AccessibilityUI.framework，建 AXUIClient(VOTAXUIClientIdentifier / VoiceOver)，
//      挂 delegate，再发 25{register} / 8{} / 7{enabled:0} 三条异步消息
// RootHide 下 ObjC 字面量 fixup 不生效，全部走 objc_getClass + SBStr/SBDict2。

static void axVOWillActivate(id self, SEL _cmd, id client, id msg) {
    (void)self; (void)_cmd; (void)client;
    SBLogSync("AXUI init cls=%s", msg ? object_getClassName(msg) : "-");
}

static id axVOProcessMessage(id self, SEL _cmd, id client, id msg, id ident, id *err) {
    (void)self; (void)_cmd; (void)client; (void)msg; (void)ident;
    if (err) *err = nil;
    return nil;
}

static Class axVODelegateClass(void) {
    static Class cls = Nil;
    if (cls) return cls;
    Class base = objc_getClass("NSObject");
    if (!base) return Nil;
    cls = objc_allocateClassPair(base, "SBAXVoiceOverDelegate", 0);
    if (!cls) return Nil;
    class_addMethod(cls,
        sel_registerName("userInterfaceClient:willActivateUserInterfaceServiceWithInitializationMessage:"),
        (IMP)axVOWillActivate, "v@:@@");
    class_addMethod(cls,
        sel_registerName("userInterfaceClient:processMessageFromServer:withIdentifier:error:"),
        (IMP)axVOProcessMessage, "@@:@@@^@");
    objc_registerClassPair(cls);
    return cls;
}

static id axNumBool(int b) {
    static Class c;
    if (!c) c = objc_getClass("NSNumber");
    return ((id (*)(id, SEL, BOOL))objc_msgSend)((id)c, sel_registerName("numberWithBool:"), b ? YES : NO);
}

static void axSendMsg(id client, id msg, unsigned ident) {
    if (!client || !msg) return;
    SEL s = sel_registerName("sendAsynchronousMessage:withIdentifier:targetAccessQueue:completion:");
    if (![client respondsToSelector:s]) { SBLogSync("AXUI no-send"); return; }
    ((void (*)(id, SEL, id, unsigned, id, id))objc_msgSend)(client, s, msg, ident, nil, nil);
}

// 主线程执行
static void axPrimeAndBootstrap(void) {
    axResolve();

    int enBefore = g_axEnabled ? (g_axEnabled() ? 1 : 0) : -1;
    int voBefore = g_axVOConfirmed ? (g_axVOConfirmed() ? 1 : 0) : -1;
    if (g_axPrimeDisp) g_axPrimeDisp();
    if (g_axSetEnabled) g_axSetEnabled(1);
    if (g_axVOConfirm) g_axVOConfirm(1);
    int enAfter = g_axEnabled ? (g_axEnabled() ? 1 : 0) : -1;
    int voAfter = g_axVOConfirmed ? (g_axVOConfirmed() ? 1 : 0) : -1;
    SBLogSync("AX prime en=%d->%d vo=%d->%d prime=%d", enBefore, enAfter, voBefore, voAfter, g_axPrimeDisp ? 1 : 0);

    static void *uiHandle = NULL;
    if (!uiHandle) {
        uiHandle = dlopen("/System/Library/PrivateFrameworks/AccessibilityUI.framework/AccessibilityUI",
                          RTLD_NOW | RTLD_GLOBAL);
    }
    Class cc = objc_getClass("AXUIClient");
    if (!cc) { SBLogSync("AXUI class nil h=%d", uiHandle ? 1 : 0); return; }

    Class dc = axVODelegateClass();
    if (!g_axUIDelegate && dc)
        g_axUIDelegate = ((id (*)(id, SEL))objc_msgSend)((id)dc, sel_registerName("new"));
    if (!g_axUIClient) {
        id alloc = ((id (*)(id, SEL))objc_msgSend)((id)cc, sel_registerName("alloc"));
        g_axUIClient = ((id (*)(id, SEL, id, id))objc_msgSend)(alloc,
            sel_registerName("initWithIdentifier:serviceBundleName:"),
            SBStr("VOTAXUIClientIdentifier"), SBStr("VoiceOver"));
        SBLogSync("AXUI client=%p", g_axUIClient);
    }
    if (!g_axUIClient) return;
    if (g_axUIDelegate) {
        SEL sd = sel_registerName("setDelegate:");
        if ([g_axUIClient respondsToSelector:sd])
            ((void (*)(id, SEL, id))objc_msgSend)(g_axUIClient, sd, g_axUIDelegate);
    }
    axSendMsg(g_axUIClient, SBDict2(axNumBool(1), SBStr("register"), nil, nil), 25);
    axSendMsg(g_axUIClient, SBDict2(nil, nil, nil, nil), 8);
    axSendMsg(g_axUIClient, SBDict2(axNumBool(0), SBStr("enabled"), nil, nil), 7);
    SBLogSync("AXUI registered");

    g_axPrimed = 1;
}

static void axPrimeAsync(void) {
    if (g_axPrimed) return;
    dispatch_async(dispatch_get_main_queue(), ^{ axPrimeAndBootstrap(); });
}

// 激活运行时 + 设请求方
static void axActivate(void) {
    axResolve();
    if (g_axSetClient) g_axSetClient(2);        // 1.8.120：每次进入都重设请求方
    if (!g_axPrimed) axPrimeAsync();
    if (g_axClientSet) return;

    if (g_axSetEnabled) {
        g_axSetEnabled(1);
    }
    int en = -1;
    if (g_axEnabled) en = g_axEnabled() ? 1 : 0;
    g_axActive = (en == 1) ? 1 : (g_axSetEnabled ? 1 : 0);

    if (g_axOverrideType) g_axOverrideType(2);
    if (g_axSetClient) g_axSetClient(2);
    g_axClientSet = 1;

    SBLogSync("AX activate set=%d enabled=%d override=%d client=%d",
              g_axSetEnabled ? 1 : 0, en, g_axOverrideType ? 1 : 0, g_axSetClient ? 1 : 0);
}

// 前向声明（axFrontApp 里要用 axAttrValue，函数定义在后面）
static CFTypeRef axAttrValue(AXEl el, const char *name);

// ------------------------------------------------------------------ 前台 App

typedef struct {
    int pid;
    char bundle[128];
} AXFront;

// 1.8.121：SBApplication 不响应 "pid"，必须先探测再发消息
static char g_frontBundle[160];

static int axPidOfAppObject(id obj) {
    if (!obj) return 0;
    const char *sels[5] = {"pid", "processIdentifier", "_pid", "processId", NULL};
    for (int i = 0; sels[i]; i++) {
        SEL s = sel_registerName(sels[i]);
        if (![obj respondsToSelector:s]) continue;
        int p = 0;
        @try { p = ((int (*)(id, SEL))objc_msgSend)(obj, s); }
        @catch (NSException *e) { (void)e; p = 0; }
        if (p > 0) return p;
    }
    // SBApplication → processState → pid（iOS 17 上 pid 就在这层）
    const char *wrap[3] = {"processState", "_processState", "sbProcessState"};
    for (int i = 0; i < 3; i++) {
        SEL ws = sel_registerName(wrap[i]);
        if (![obj respondsToSelector:ws]) continue;
        id st = NULL;
        @try { st = ((id (*)(id, SEL))objc_msgSend)(obj, ws); }
        @catch (NSException *e) { (void)e; st = NULL; }
        if (!st) continue;
        int p = axPidOfAppObject(st);
        if (p > 0) return p;
    }
    return 0;
}

// 诊断：列出对象（含父类）里方法名含子串的选择子
static void axLogSelSub(id obj, const char *sub) {
    if (!obj || !sub) return;
    Class cls = object_getClass(obj);
    for (int depth = 0; cls && depth < 5; depth++, cls = class_getSuperclass(cls)) {
        unsigned int n = 0;
        Method *ms = class_copyMethodList(cls, &n);
        for (unsigned int i = 0; i < n; i++) {
            const char *sn = sel_getName(method_getName(ms[i]));
            if (sn && strstr(sn, sub)) SBLogSync("AXSEL %s.%s", class_getName(cls), sn);
        }
        if (ms) free(ms);
    }
}

// 1.8.123：三条前台路径按实测结果重排
//   - AXFrontBoardFocusedAppPID：iOS 17 上调用链里有未解析 stub，实测 brk #0x1 直接 SIGTRAP → 安全模式，永久弃用
//   - 系统级 AXFocusedApplication：实测 `sw` 命令 4 秒不返回，会卡死调用线程，永久弃用
//   - _accessibilityFrontMostApplication：可用，但它返回 SBApplication，先取 bundleIdentifier，
//     再用 sysctl 进程表把 bundle/进程名换成 pid（axPidByQuery 已验证可用）
static int axPidByQuery(const char *q, char *commOut, size_t cap);

static int axFrontAppRaw(AXFront *out) {
    if (!out) return -1;
    out->pid = 0;
    out->bundle[0] = 0;

    axActivate();

    // 0) 手工指定（ap 命令），调试与定向查询用
    if (g_axTargetPid > 0) {
        out->pid = g_axTargetPid;
        return 0;
    }

    // 1) SpringBoard 私有：_accessibilityFrontMostApplication → bundle → pid
    Class sbCls = objc_getClass("SpringBoard");
    if (sbCls) {
        id sb = NULL;
        @try { sb = ((id (*)(id, SEL))objc_msgSend)((id)sbCls, sel_registerName("sharedApplication")); }
        @catch (NSException *e) { (void)e; sb = NULL; }
        SEL fmSel = sel_registerName("_accessibilityFrontMostApplication");
        if (sb && [sb respondsToSelector:fmSel]) {
            id fm = NULL;
            @try { fm = ((id (*)(id, SEL))objc_msgSend)(sb, fmSel); }
            @catch (NSException *e) { (void)e; fm = NULL; }
            if (fm) {
                SEL bsel = sel_registerName("bundleIdentifier");
                id bid = NULL;
                if ([fm respondsToSelector:bsel]) {
                    @try { bid = ((id (*)(id, SEL))objc_msgSend)(fm, bsel); }
                    @catch (NSException *e) { (void)e; bid = NULL; }
                }
                if (bid && CFGetTypeID((CFTypeRef)bid) == CFStringGetTypeID())
                    axCFStrTo(out->bundle, sizeof(out->bundle), (CFStringRef)bid);

                int pid = axPidOfAppObject(fm);
                if (pid <= 0 && out->bundle[0]) pid = axPidByQuery(out->bundle, NULL, 0);
                if (pid > 0) {
                    out->pid = pid;
                    SBLogSync("AX front via sbapp pid=%d cls=%s bundle=%s",
                              pid, object_getClassName(fm), out->bundle);
                    return 0;
                }
                SBLogSync("AX front sbapp 有对象但拿不到 pid cls=%s bundle=%s",
                          object_getClassName(fm), out->bundle);
                axLogSelSub(fm, "pid");
                axLogSelSub(fm, "rocess");
                axLogSelSub(fm, "State");
            }
        }
    }

    // 2) 事件流里记录的前台 bundle（见 axSetupFrontNotifications）
    if (g_frontBundle[0]) {
        int pid = axPidByQuery(g_frontBundle, NULL, 0);
        if (pid > 0) {
            out->pid = pid;
            snprintf(out->bundle, sizeof(out->bundle), "%s", g_frontBundle);
            SBLogSync("AX front via eventbundle pid=%d bundle=%s", pid, out->bundle);
            return 0;
        }
    }

    return -1;
}

// 1.8.122：前台解析可能卡死在 AX IPC 里（systemwide 查询），一旦卡住整条 ax 线程
// 就永久挂起，命令文件也不会被消费。放到独立线程 + 1.2s 看门狗，卡了直接放弃。
static pthread_mutex_t g_axFrontMu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t  g_axFrontCv = PTHREAD_COND_INITIALIZER;
static int             g_axFrontDone = 0;

static void *axFrontWorker(void *arg) {
    AXFront *o = (AXFront *)arg;
    axFrontAppRaw(o);
    pthread_mutex_lock(&g_axFrontMu);
    g_axFrontDone = 1;
    pthread_cond_signal(&g_axFrontCv);
    pthread_mutex_unlock(&g_axFrontMu);
    return NULL;
}

static int axFrontApp(AXFront *out) {
    AXFront *tmp = (AXFront *)calloc(1, sizeof(AXFront));
    if (!tmp) return -1;

    pthread_mutex_lock(&g_axFrontMu);
    g_axFrontDone = 0;
    pthread_mutex_unlock(&g_axFrontMu);

    pthread_t t;
    if (pthread_create(&t, NULL, axFrontWorker, tmp) != 0) { free(tmp); return -1; }
    pthread_detach(t);

    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);
    ts.tv_sec += 1;
    ts.tv_nsec += 200 * 1000000L;
    if (ts.tv_nsec >= 1000000000L) { ts.tv_sec += 1; ts.tv_nsec -= 1000000000L; }

    pthread_mutex_lock(&g_axFrontMu);
    int timedout = 0;
    while (!g_axFrontDone) {
        if (pthread_cond_timedwait(&g_axFrontCv, &g_axFrontMu, &ts) != 0) { timedout = 1; break; }
    }
    pthread_mutex_unlock(&g_axFrontMu);

    if (timedout || !g_axFrontDone) {
        SBLogSync("AX front TIMEOUT（IPC 卡死，已放弃本次解析）");
        return -1;   // tmp 故意不释放：worker 可能还在写
    }
    memcpy(out, tmp, sizeof(AXFront));
    free(tmp);
    if (out->pid > 0) return 0;

    // 1.8.139：停在桌面时 _accessibilityFrontMostApplication 返回 nil（没有前台 App），
    // 但桌面本身就是 SpringBoard 自己的界面，用自身 pid 兜底，命令才不会整条失效。
    out->pid = (int)getpid();
    snprintf(out->bundle, sizeof(out->bundle), "com.apple.springboard");
    SBLogSync("AX front fallback self pid=%d", out->pid);
    return 0;
}

// ------------------------------------------------------------------ 建元素 + 查询

static AXEl axAppElement(int pid) {
    axActivate();
    if (pid <= 0) return NULL;
    if (g_axSetClient) g_axSetClient(2);        // 1.8.120：建元素前重设请求方

    // 建元素前先把默认消息超时压下来（系统级元素上设，影响后续 IPC 等待）
    if (g_axSysCreate && g_axTimeout) {
        AXEl sw = NULL;
        @try { sw = g_axSysCreate(); } @catch (NSException *e) { (void)e; sw = NULL; }
        if (sw) { g_axTimeout(sw, 0.3f); CFRelease(sw); }
    }

    AXEl el = NULL;
    if (g_axCreateApp) {
        el = g_axCreateApp(pid);
    }
    if (!el) {
        AXCreateAppPidFn pub = (AXCreateAppPidFn)dlsym(RTLD_DEFAULT, "AXUIElementCreateApplication");
        if (pub) el = pub(pid);
    }
    if (!el) return NULL;

    // 1.8.120：双向 + displayType 1/0 两轮（ios-mcp 的做法），先查已有再补
    if (g_axAddAssoc) {
        int local = (int)getpid();
        int ra = g_axIsAssoc ? (g_axIsAssoc(pid) ? 1 : 0) : -1;
        int la = g_axIsAssoc ? (g_axIsAssoc(local) ? 1 : 0) : -1;
        if (ra != 1) g_axAddAssoc(local, pid, 1);
        if (la != 1) g_axAddAssoc(pid, local, 1);
        if (ra != 1) g_axAddAssoc(local, pid, 0);
        if (la != 1) g_axAddAssoc(pid, local, 0);
        int ra2 = g_axIsAssoc ? (g_axIsAssoc(pid) ? 1 : 0) : -1;
        int la2 = g_axIsAssoc ? (g_axIsAssoc(local) ? 1 : 0) : -1;
        SBLogSync("AX assoc self→%d=%d→%d %d→self=%d→%d", pid, ra, ra2, pid, la, la2);
    }
    if (g_axTimeout) g_axTimeout(el, 0.25f);
    return el;
}

static CFTypeRef axAttrValue(AXEl el, const char *name) {
    if (!el || !name || !g_axCopyAttr) return NULL;
    CFStringRef k = axStr(name);
    if (!k) return NULL;
    CFTypeRef v = NULL;
    g_axCopyAttr(el, k, &v);
    CFRelease(k);
    return v;
}

typedef struct {
    int ok;
    char role[64];
    char subrole[64];
    char label[256];
    char value[256];
    char title[256];
    char ident[256];
    double x, y, w, h;
    int hasFrame;
    int enabled;
} AXElInfo;

static int axValueGet(CFTypeRef v, int want, void *out) {
    // want: 1=CGPoint 2=CGSize 3=CGRect（对应 kAXValueCGPointType/CGSize/CGRect）
    if (!v || !g_axValueGet) return 0;
    return g_axValueGet(v, want, out) ? 1 : 0;
}

static int axRectGet(CFTypeRef v, CGRect *out) { return axValueGet(v, 3, out); }
static int axPointGet(CFTypeRef v, CGPoint *out) { return axValueGet(v, 1, out); }

static CFTypeRef axCopy(AXEl el, CFStringRef key) {
    if (!el || !key || !g_axCopyAttr) return NULL;
    CFTypeRef v = NULL;
    g_axCopyAttr(el, key, &v);
    return v;
}

// kAXXCAttribute* 是 CFStringRef* 形态的符号；值可能是数字字符串（要转成数值 key），也可能是属性名
static CFStringRef axKeyFromSymbol(const char *symName, int *isNumeric) {
    if (!g_axResolved) axResolve();
    if (isNumeric) *isNumeric = 0;

    CFStringRef *p = NULL;
    if (g_axHandle) p = (CFStringRef *)dlsym(g_axHandle, symName);
    if (!p) p = (CFStringRef *)dlsym(RTLD_DEFAULT, symName);
    if (!p || !*p) return NULL;

    CFStringRef s = *p;
    if (CFGetTypeID(s) != CFStringGetTypeID()) return NULL;
    int num = CFStringGetIntValue(s);
    if (num > 0) {
        if (isNumeric) *isNumeric = 1;
        return (CFStringRef)(uintptr_t)num;
    }
    return s;
}

static void axInfoOf(AXEl el, AXElInfo *info) {
    if (!info) return;
    memset(info, 0, sizeof(*info));
    info->enabled = -1;
    if (!el) return;

    // 1.8.126：这套私有 AX 只认数字 ID（属性名一律返回 -25212 不支持）。
    // 实测映射：2009=文本/label，2077=角色名（如"群组"），2041=traits 串，3015=子元素数组
    const int labelIds[3] = { 2009, 2001, 2006 };
    for (int i = 0; i < 3 && !info->label[0]; i++) {
        CFTypeRef v = axCopy(el, (CFStringRef)(uintptr_t)labelIds[i]);
        if (v) { axAnyTo(info->label, sizeof(info->label), v); CFRelease(v); }
    }

    const int roleIds[2] = { 2077, 2000 };
    for (int i = 0; i < 2 && !info->role[0]; i++) {
        CFTypeRef v = axCopy(el, (CFStringRef)(uintptr_t)roleIds[i]);
        if (v) { axAnyTo(info->role, sizeof(info->role), v); CFRelease(v); }
    }

    CFTypeRef tr = axCopy(el, (CFStringRef)(uintptr_t)2041);
    if (tr) { axAnyTo(info->value, sizeof(info->value), tr); CFRelease(tr); }

    CFTypeRef ch = axCopy(el, (CFStringRef)(uintptr_t)3015);
    if (ch) {
        if (CFGetTypeID(ch) == CFArrayGetTypeID())
            snprintf(info->title, sizeof(info->title), "kids=%ld", (long)CFArrayGetCount((CFArrayRef)ch));
        CFRelease(ch);
    }

    info->ok = (info->role[0] || info->label[0]) ? 1 : 0;
}

// 1.8.138：命中测试会在切换 App / 页面跳转后整体失效，统一返回 -25202（关联掉了）。
// 这里做一次自愈：重解析前台 → 重建 app 元素（内部会补双向关联）→ 重试。
static AXFront g_lastFront;
static int g_healTried = 0;

static AXEl axHealApp(void) {
    axActivate();
    AXFront f = { 0, "" };
    if (axFrontApp(&f) != 0 || f.pid <= 0) {
        SBLogSync("AX heal no-front");
        return NULL;
    }
    g_lastFront = f;
    AXEl a = axAppElement(f.pid);
    SBLogSync("AX heal pid=%d bundle=%s app=%p", f.pid, f.bundle, a);
    return a;
}

// 点查：app 元素的坐标是"屏幕点、左上原点"，与 SBTouch 同一套
static AXEl axHitAt(AXEl app, double x, double y) {
    if (!app) return NULL;
    if (g_axSetClient) g_axSetClient(2);
    AXEl out = NULL;
    int rc = -9999;
    if (g_axHitTest) {
        @try { rc = g_axHitTest(app, &out, (float)x, (float)y); }
        @catch (NSException *e) { (void)e; out = NULL; }
    }
    // 1.8.120：兜底走 displayId 变体
    if (!out && g_axHitDisp) {
        unsigned disp = 0;
        Class dc = objc_getClass("CADisplay");
        if (dc) {
            id d = ((id (*)(id, SEL))objc_msgSend)((id)dc, sel_registerName("mainDisplay"));
            SEL dis = sel_registerName("displayId");
            if (d && [d respondsToSelector:dis])
                disp = ((unsigned (*)(id, SEL))objc_msgSend)(d, dis);
        }
        if (disp) {
            int rc2 = g_axHitDisp(app, disp, &out, 0, (float)x, (float)y);
            SBLogSync("AX hitdisp d=%u rc=%d el=%p", disp, rc2, out);
        }
    }
    // 1.8.138：失败即自愈重试一次（每次连续失败只自愈一次，避免拖慢整屏扫描）
    if (!out && !g_healTried) {
        g_healTried = 1;
        AXEl a2 = axHealApp();
        if (a2 && g_axHitTest) {
            AXEl out2 = NULL;
            int rc3 = -9999;
            @try { rc3 = g_axHitTest(a2, &out2, (float)x, (float)y); }
            @catch (NSException *e) { (void)e; out2 = NULL; }
            if (out2) {
                SBLogSync("AX hit healed rc=%d el=%p at %.0f,%.0f", rc3, out2, x, y);
                out = out2;
            } else {
                SBLogSync("AX hit heal-fail rc=%d at %.0f,%.0f", rc3, x, y);
            }
        }
    }
    SBLogSync("AX hit %.0f,%.0f rc=%d el=%p", x, y, rc, out);
    if (out) g_healTried = 0;
    return out;
}

// ------------------------------------------------------------------ 输出

static void axWriteJSON(const char *mode, double qx, double qy, const AXFront *fr,
                        const AXElInfo *a, const AXElInfo *b) {
    char jRole[80], jLabel[300], jVal[300], jIdent[300], jTitle[300];
    char jRole2[80], jLabel2[300], jVal2[300], jIdent2[300];
    axEsc(jRole, sizeof(jRole), a ? a->role : "");
    axEsc(jLabel, sizeof(jLabel), a ? a->label : "");
    axEsc(jVal, sizeof(jVal), a ? a->value : "");
    axEsc(jIdent, sizeof(jIdent), a ? a->ident : "");
    axEsc(jTitle, sizeof(jTitle), a ? a->title : "");
    axEsc(jRole2, sizeof(jRole2), b ? b->role : "");
    axEsc(jLabel2, sizeof(jLabel2), b ? b->label : "");
    axEsc(jVal2, sizeof(jVal2), b ? b->value : "");
    axEsc(jIdent2, sizeof(jIdent2), b ? b->ident : "");

    FILE *f = fopen(AX_OUT_FILE, "w");
    if (!f) return;

    fprintf(f, "{\"ok\":%d,\"mode\":\"%s\",\"point\":[%.1f,%.1f],\"pid\":%d,\"bundle\":\"%s\",",
            (a && a->ok) ? 1 : 0, mode ? mode : "?", qx, qy,
            fr ? fr->pid : 0, fr ? fr->bundle : "");

    if (a) {
        fprintf(f, "\"element\":{\"role\":\"%s\",\"label\":\"%s\",\"value\":\"%s\",\"identifier\":\"%s\",\"title\":\"%s\",\"enabled\":%d",
                jRole, jLabel, jVal, jIdent, jTitle, a->enabled);
        if (a->hasFrame) fprintf(f, ",\"frame\":[%.1f,%.1f,%.1f,%.1f]", a->x, a->y, a->w, a->h);
        fprintf(f, "},");
    } else {
        fprintf(f, "\"element\":null,");
    }

    if (b) {
        fprintf(f, "\"after\":{\"role\":\"%s\",\"label\":\"%s\",\"value\":\"%s\",\"identifier\":\"%s\"",
                jRole2, jLabel2, jVal2, jIdent2);
        if (b->hasFrame) fprintf(f, ",\"frame\":[%.1f,%.1f,%.1f,%.1f]", b->x, b->y, b->w, b->h);
        fprintf(f, "},");
    }

    fprintf(f, "\"queries\":%d,\"hits\":%d,\"fails\":%d}\n", g_axQueries, g_axHits, g_axFails);
    fflush(f);
    fclose(f);
}

static int axDoQuery(double x, double y, const char *mode, int doTap, AXElInfo *outBefore, AXElInfo *outAfter) {
    AXFront fr = { 0, "" };
    int hasFront = axFrontApp(&fr);

    AXEl app = NULL;
    if (hasFront == 0) app = axAppElement(fr.pid);
    if (!app) {
        g_axFails++;
        SBLogSync("AX query FAIL no-app pid=%d", fr.pid);
        return -1;
    }

    long t0 = axNowMs();
    AXEl hit = axHitAt(app, x, y);
    g_axQueries++;
    if (hit) g_axHits++;

    AXElInfo info;
    axInfoOf(hit, &info);

    SBLogSync("AX at %.0f,%.0f pid=%d bundle=%s -> role=%s label=%s value=%s ident=%s frame=%d(%g,%g,%g,%g) ms=%ld",
              x, y, fr.pid, fr.bundle,
              info.role, info.label, info.value, info.ident,
              info.hasFrame, info.x, info.y, info.w, info.h, axNowMs() - t0);

    if (outBefore) *outBefore = info;

    if (doTap) {
        int rc = SBTouchTap(x, y);
        SBLogSync("AX tap %.0f,%.0f rc=%d", x, y, rc);
        usleep(400000);

        AXEl hit2 = axHitAt(app, x, y);
        AXElInfo info2;
        axInfoOf(hit2, &info2);
        SBLogSync("AX after %.0f,%.0f -> role=%s label=%s value=%s ident=%s",
                  x, y, info2.role, info2.label, info2.value, info2.ident);
        if (outAfter) *outAfter = info2;
    }

    axWriteJSON(mode, x, y, &fr, &info, doTap ? outAfter : NULL);
    return hit ? 0 : -2;
}

// ------------------------------------------------------------------ 命令

// 诊断：每个符号到底在哪个 dylib 里（dladdr）+ SpringBoard 侧类/方法探测
static void axDlProbe(void) {
    const char *syms[16] = {
        "_AXUIElementCreateAppElementWithPid", "__AXSetRequestingClient",
        "_AXOverrideRequestingClientType", "_AXAddAssociatedPid",
        "AXValueGetValue", "AXUIElementCopyAttributeValue",
        "AXUIElementCopyAttributeNames", "AXUIElementCopyElementAtPosition",
        "_AXSApplicationAccessibilitySetEnabled", "_AXSApplicationAccessibilityEnabled",
        "AXUIElementCreateSystemWide", "AXUIElementGetPid",
        "AXUIElementPerformAction", "AXUIElementSetMessagingTimeout",
        "AXUIElementCopyApplicationAndContextAtPosition", "_AXUIElementCopyApplicationAndContextAtPosition"
    };
    for (int i = 0; i < 16; i++) {
        void *p = dlsym(RTLD_DEFAULT, syms[i]);
        if (!p && g_axHandle) p = dlsym(g_axHandle, syms[i]);
        if (!p) { SBLogSync("AXP sym %s MISS", syms[i]); continue; }
        Dl_info di;
        memset(&di, 0, sizeof(di));
        if (dladdr(p, &di) && di.dli_fname) {
            SBLogSync("AXP sym %s -> %s", syms[i], di.dli_fname);
        } else {
            SBLogSync("AXP sym %s -> (addr only)", syms[i]);
        }
    }

    const char *classes[4] = { "SBApplicationController", "SBUIController", "SpringBoard", "SBWorkspace" };
    const char *sels[8] = { "sharedInstance", "applications", "allApplications",
                            "frontmostApplication", "_frontMostApplication", "_accessibilityFrontMostApplication",
                            "applicationWithBundleIdentifier:", "mainWorkspace" };
    for (int c = 0; c < 4; c++) {
        Class cls = objc_getClass(classes[c]);
        if (!cls) { SBLogSync("AXP cls %s MISS", classes[c]); continue; }
        for (int s = 0; s < 8; s++) {
            SEL sel = sel_registerName(sels[s]);
            BOOL hasInst = ((BOOL (*)(id, SEL, SEL))objc_msgSend)((id)cls, sel_registerName("instancesRespondToSelector:"), sel);
            BOOL hasCls  = ((BOOL (*)(id, SEL, SEL))objc_msgSend)(object_getClass((id)cls), sel_registerName("instancesRespondToSelector:"), sel);
            if (hasInst || hasCls) SBLogSync("AXP sel %s %s inst=%d cls=%d", classes[c], sels[s], hasInst ? 1 : 0, hasCls ? 1 : 0);
        }
    }
}

// 诊断：元素支持哪些属性名（空 = 没有权限或元素无效）
static void axNamesAt(int hasPoint, double x, double y) {
    axActivate();
    AXFront fr = { 0, "" };
    axFrontApp(&fr);
    AXEl app = fr.pid > 0 ? axAppElement(fr.pid) : NULL;
    if (!app) { SBLogSync("AXN no-app"); return; }

    if (!g_axCopyNames) { SBLogSync("AXN no-sym"); return; }

    AXEl target = app;
    AXEl hit = hasPoint ? axHitAt(app, x, y) : NULL;
    if (hit) target = hit;

    CFArrayRef names = NULL;
    int rc = g_axCopyNames(target, &names);
    long n = names ? (long)CFArrayGetCount(names) : -1;
    SBLogSync("AXN rc=%d n=%ld target=%s pid=%d", rc, n, hit ? "hit" : "app", fr.pid);

    if (names) {
        for (long i = 0; i < n && i < 30; i++) {
            CFStringRef s = (CFStringRef)CFArrayGetValueAtIndex(names, i);
            char b[96];
            axCFStrTo(b, sizeof(b), s);
            SBLogSync("AXN name %ld = %s", i, b);
        }
        CFRelease(names);
    }
}

// 诊断：逐个属性名试读（看哪些 rc=0 有值）
static void axAttrsAt(int hasPoint, double x, double y) {
    axActivate();
    AXFront fr = { 0, "" };
    axFrontApp(&fr);
    AXEl app = fr.pid > 0 ? axAppElement(fr.pid) : NULL;
    if (!app) { SBLogSync("AXT no-app"); return; }

    AXEl target = app;
    AXEl hit = hasPoint ? axHitAt(app, x, y) : NULL;
    if (hit) target = hit;
    SBLogSync("AXT target=%s pid=%d copy=%d", hit ? "hit" : "app", fr.pid, g_axCopyAttr ? 1 : 0);

    const char *names[18] = {
        "AXRole", "AXSubrole", "AXLabel", "AXValue", "AXTitle", "AXIdentifier",
        "AXEnabled", "AXFrame", "AXPosition", "AXSize", "AXChildren",
        "AXChildrenInNavigationOrder", "AXWindow", "AXVisible", "AXTraits",
        "AXRoleDescription", "AXElementBusy", "AXFocusedUIElement"
    };
    for (int i = 0; i < 18; i++) {
        CFStringRef k = axStr(names[i]);
        CFTypeRef v = NULL;
        int rc = g_axCopyAttr ? g_axCopyAttr(target, k, &v) : -999;
        if (k) CFRelease(k);
        char b[160];
        b[0] = 0;
        if (v) {
            CFTypeID t = CFGetTypeID(v);
            if (t == CFStringGetTypeID()) axCFStrTo(b, sizeof(b), (CFStringRef)v);
            else if (t == CFArrayGetTypeID()) snprintf(b, sizeof(b), "[array %ld]", (long)CFArrayGetCount((CFArrayRef)v));
            else if (t == CFNumberGetTypeID()) axAnyTo(b, sizeof(b), v);
            else if (t == CFBooleanGetTypeID()) axAnyTo(b, sizeof(b), v);
            else snprintf(b, sizeof(b), "<type %lu>", (unsigned long)t);
            CFRelease(v);
        }
        SBLogSync("AXT %s rc=%d val=%s", names[i], rc, b);
    }
}

// 诊断：数值属性 ID（ios-mcp 的做法：整数直接当 CFStringRef 用）
static void axNumericProbe(void) {
    axActivate();
    AXFront fr = { 0, "" };
    axFrontApp(&fr);
    AXEl app = fr.pid > 0 ? axAppElement(fr.pid) : NULL;
    if (!app) { SBLogSync("AXN2 no-app"); return; }

    int ids[10] = { 3015, 3022, 3025, 3029, 3031, 3032, 3001, 3002, 3003, 3004 };
    for (int i = 0; i < 10; i++) {
        CFTypeRef v = NULL;
        int rc = g_axCopyAttr ? g_axCopyAttr(app, (CFStringRef)(uintptr_t)ids[i], &v) : -999;
        char b[160];
        b[0] = 0;
        if (v) {
            CFTypeID t = CFGetTypeID(v);
            if (t == CFStringGetTypeID()) axCFStrTo(b, sizeof(b), (CFStringRef)v);
            else if (t == CFArrayGetTypeID()) snprintf(b, sizeof(b), "[array %ld]", (long)CFArrayGetCount((CFArrayRef)v));
            else snprintf(b, sizeof(b), "<type %lu>", (unsigned long)t);
            CFRelease(v);
        }
        SBLogSync("AXN2 id=%d rc=%d val=%s", ids[i], rc, b);
    }
}

// 诊断：系统级元素 → 聚焦 App / 聚焦元素
static void axSystemWide(void) {
    axActivate();
    if (!g_axSysCreate) { SBLogSync("AXW no-sym"); return; }
    AXEl sw = NULL;
    @try { sw = g_axSysCreate(); } @catch (NSException *e) { (void)e; }
    if (!sw) { SBLogSync("AXW systemwide null"); return; }

    const char *attrs[2] = { "AXFocusedApplication", "AXFocusedUIElement" };
    for (int i = 0; i < 2; i++) {
        CFStringRef k = axStr(attrs[i]);
        CFTypeRef v = NULL;
        int rc = g_axCopyAttr ? g_axCopyAttr(sw, k, &v) : -999;
        if (k) CFRelease(k);
        if (!v) { SBLogSync("AXW %s rc=%d null", attrs[i], rc); continue; }
        int pid = 0;
        @try { if (g_axGetPid) g_axGetPid((AXEl)v, &pid); } @catch (NSException *e) { (void)e; }
        CFStringRef k2 = axStr("AXRole");
        CFTypeRef v2 = NULL;
        int rc2 = g_axCopyAttr ? g_axCopyAttr((AXEl)v, k2, &v2) : -999;
        char b[96];
        axAnyTo(b, sizeof(b), v2);
        if (v2) CFRelease(v2);
        if (k2) CFRelease(k2);
        SBLogSync("AXW %s rc=%d pid=%d roleRc=%d role=%s", attrs[i], rc, pid, rc2, b);
        CFRelease(v);
    }
    CFRelease(sw);
}

// 诊断：kAXXCAttribute* 符号里的真实属性键（是名字还是数字 ID）
static CFStringRef axKeyFromSymbol(const char *symName, int *isNumeric);

static void axSymProbe(void) {
    const char *names[10] = {
        "kAXXCAttributeLabel", "kAXXCAttributeValue", "kAXXCAttributeElementType",
        "kAXXCAttributeFrame", "kAXXCAttributeVisibleFrame", "kAXXCAttributeIdentifier",
        "kAXXCAttributeTraits", "kAXXCAttributeIsVisible", "kAXXCAttributeIsUserInteractionEnabled",
        "kAXXCAttributeChildren"
    };
    for (int i = 0; i < 10; i++) {
        int num = 0;
        CFStringRef k = axKeyFromSymbol(names[i], &num);
        char b[96];
        b[0] = 0;
        if (k) axCFStrTo(b, sizeof(b), k);
        SBLogSync("AXS %s numeric=%d key=%s", names[i], num, b);
    }
}

// 文案：2001 是 label；为空时回落 2006（value/placeholder，如搜索框的"搜索"）
// 1.8.120：kAXXCAttribute* 符号兜底。符号值可能是数字（那走 3015/2001 那套 ID），
// 只有确实是属性名时才当 CFString key 用。
static CFStringRef axXCAttrKey(const char *sym, const char *plain) {
    static char cachedSym[8][48];
    static CFStringRef cachedVal[8];
    static int cachedN = 0;

    for (int i = 0; i < cachedN; i++)
        if (strcmp(cachedSym[i], sym) == 0) return cachedVal[i];
    if (cachedN >= 8) return NULL;

    CFStringRef out = NULL;
    CFStringRef *p = (CFStringRef *)dlsym(RTLD_DEFAULT, sym);
    if (!p && g_axHandle) p = (CFStringRef *)dlsym(g_axHandle, sym);
    if (p && *p && CFGetTypeID(*p) == CFStringGetTypeID()) {
        int numeric = CFStringGetIntValue(*p) > 0;
        if (!numeric) out = (CFStringRef)CFRetain(*p);
    }
    if (!out) out = axStr(plain);
    if (out) {
        strncpy(cachedSym[cachedN], sym, sizeof(cachedSym[0]) - 1);
        cachedSym[cachedN][sizeof(cachedSym[0]) - 1] = 0;
        cachedVal[cachedN] = out;
        cachedN++;
    }
    return out;
}

// 子元素数组：先试数字 ID（现有实测路径），再试 kAXXCAttributeChildren / AXChildren
static CFTypeRef axCopyChildrenAny(AXEl el) {
    if (!el || !g_axCopyAttr) return NULL;
    const int ids[2] = {3015, 3022};
    for (int i = 0; i < 2; i++) {
        CFTypeRef v = NULL;
        g_axCopyAttr(el, (CFStringRef)(uintptr_t)ids[i], &v);
        if (v && CFGetTypeID(v) == CFArrayGetTypeID()) {
            if (CFArrayGetCount((CFArrayRef)v) > 0) return v;
        }
        if (v) CFRelease(v);
    }
    const char *syms[2] = {"kAXXCAttributeChildren", NULL};
    const char *plain[2] = {"AXChildren", NULL};
    for (int i = 0; i < 2; i++) {
        CFStringRef k = i == 0 ? axXCAttrKey(syms[0], plain[0]) : axStr(plain[0]);
        if (!k) continue;
        CFTypeRef v = NULL;
        g_axCopyAttr(el, k, &v);
        CFRelease(k);
        if (v && CFGetTypeID(v) == CFArrayGetTypeID() && CFArrayGetCount((CFArrayRef)v) > 0) return v;
        if (v) CFRelease(v);
    }
    return NULL;
}

static void axLabelOf(AXEl el, char *out, size_t cap) {
    if (!out || cap == 0) return;
    out[0] = 0;
    // 1.8.133：2009 是"容器范围播报"（第1行至第14行），不是元素名。
    // 真名在 2001，2071 是标题，2085 是"名字, 状态"的完整播报。
    const int ids[4] = { 2001, 2071, 2085, 2009 };
    for (int i = 0; i < 4 && !out[0]; i++) {
        CFTypeRef v = axCopy(el, (CFStringRef)(uintptr_t)ids[i]);
        if (v) { axAnyTo(out, cap, v); CFRelease(v); }
    }
    if (out[0] && (!strncmp(out, "第", 3) && strstr(out, "共"))) out[0] = 0;
    if (out[0] && strstr(out, "(null)")) out[0] = 0;
}

// 1.8.124：命中已经成功（rc=0 拿到元素），但属性读取还是空的。
// 这条命令把常用属性键逐个试一遍，看名字风格和数字 ID 风格哪一套在这个系统上有效。
static void axKeysAt(int hasPoint, double x, double y) {
    axActivate();
    AXFront fr = { 0, "" };
    axFrontApp(&fr);
    AXEl app = fr.pid > 0 ? axAppElement(fr.pid) : NULL;
    if (!app) { SBLogSync("AXK no-app pid=%d", fr.pid); return; }

    AXEl target = app;
    AXEl hit = hasPoint ? axHitAt(app, x, y) : NULL;
    if (hit) target = hit;
    int tpid = 0;
    if (g_axGetPid) @try { g_axGetPid(target, &tpid); } @catch (NSException *e) { (void)e; }
    SBLogSync("AXK target=%s tpid=%d appPid=%d", hit ? "hit" : "app", tpid, fr.pid);

    const char *names[14] = {
        "AXRole", "AXSubrole", "AXRoleDescription", "AXLabel", "AXValue", "AXTitle",
        "AXIdentifier", "AXFrame", "AXTraits", "AXIsVisible", "AXElementType",
        "AXChildren", "AXDescription", "AXValueType"
    };
    for (int i = 0; i < 14; i++) {
        CFStringRef k = axStr(names[i]);
        if (!k) continue;
        CFTypeRef v = NULL;
        int rc = g_axCopyAttr ? g_axCopyAttr(target, k, &v) : -999;
        CFRelease(k);
        char b[110];
        b[0] = 0;
        if (v) { axAnyTo(b, sizeof(b), v); CFRelease(v); }
        SBLogSync("AXK name %s rc=%d v=%s", names[i], rc, b[0] ? b : "(nil)");
    }

    const int ids[9] = { 2001, 2006, 2007, 2021, 2041, 2057, 3011, 3015, 3022 };
    for (int i = 0; i < 9; i++) {
        CFTypeRef v = NULL;
        int rc = g_axCopyAttr ? g_axCopyAttr(target, (CFStringRef)(uintptr_t)ids[i], &v) : -999;
        char b[110];
        b[0] = 0;
        if (v) { axAnyTo(b, sizeof(b), v); CFRelease(v); }
        SBLogSync("AXK id %d rc=%d v=%s", ids[i], rc, b[0] ? b : "(nil)");
    }
}

// 1.8.129：递归走 3015 子节点树 —— 命中列表只能拿到容器（播报"第1行至第14行"），
// 真正的条目名只有在子节点上。顺带把每个节点的 frame 候选键试一遍。
static int g_treeNodes = 0;

static CFTypeRef axCopyKids(AXEl el, int *which) {
    const int ids[2] = { 3015, 3022 };
    for (int i = 0; i < 2; i++) {
        CFTypeRef v = axCopy(el, (CFStringRef)(uintptr_t)ids[i]);
        if (v && CFGetTypeID(v) == CFArrayGetTypeID() && CFArrayGetCount((CFArrayRef)v) > 0) {
            if (which) *which = ids[i];
            return v;
        }
        if (v) CFRelease(v);
    }
    return NULL;
}

static void axTreeWalk(AXEl el, int depth, int maxDepth, const char *path, int *count, FILE *jf) {
    if (!el || depth > maxDepth || *count >= 140) return;

    char lbl[200];
    axLabelOf(el, lbl, sizeof(lbl));
    char tr[80];
    tr[0] = 0;
    CFTypeRef tv = axCopy(el, (CFStringRef)(uintptr_t)2041);
    if (tv) { axAnyTo(tr, sizeof(tr), tv); CFRelease(tv); }

    int which = 0;
    CFTypeRef kids = axCopyKids(el, &which);
    long n = kids ? (long)CFArrayGetCount((CFArrayRef)kids) : 0;

    if (lbl[0] || n > 0) {
        SBLogSync("AXT d=%d p=%s kids=%ld '%s' t=%s", depth, path, n, lbl, tr);
        (*count)++;
        if (jf) {
            char jl[300];
            axEsc(jl, sizeof(jl), lbl);
            fprintf(jf, "%s{\"d\":%d,\"path\":\"%s\",\"label\":\"%s\",\"kids\":%ld}",
                    *count > 1 ? "," : "", depth, path, jl, n);
        }
    }

    if (kids) {
        for (long i = 0; i < n && *count < 140; i++) {
            AXEl kid = (AXEl)CFArrayGetValueAtIndex((CFArrayRef)kids, i);
            if (!kid) continue;
            char kp[160];
            snprintf(kp, sizeof(kp), "%s.%ld", path, i);
            axTreeWalk(kid, depth + 1, maxDepth, kp, count, jf);
        }
        CFRelease(kids);
    }
}

static void axTree(int maxDepth) {
    if (maxDepth < 1) maxDepth = 1;
    if (maxDepth > 6) maxDepth = 6;
    axActivate();
    AXFront fr = { 0, "" };
    if (axFrontApp(&fr) != 0) { SBLogSync("AXT no-front"); return; }
    AXEl app = axAppElement(fr.pid);
    if (!app) { SBLogSync("AXT no-app pid=%d", fr.pid); return; }

    FILE *jf = fopen(AX_OUT_FILE, "w");
    if (jf) fprintf(jf, "{\"ok\":1,\"mode\":\"tree\",\"pid\":%d,\"bundle\":\"%s\",\"nodes\":[",
                    fr.pid, fr.bundle);

    int count = 0;
    SBLogSync("AXT start depth=%d pid=%d bundle=%s", maxDepth, fr.pid, fr.bundle);
    axTreeWalk(app, 0, maxDepth, "0", &count, jf);
    if (jf) { fprintf(jf, "],\"count\":%d}\n", count); fflush(jf); fclose(jf); }
    SBLogSync("AXT done nodes=%d", count);
}

// 1.8.129：frame 到底在哪个键 / 有没有 GetFrame 之类符号
static void axFrameProbe(void) {
    const char *syms[8] = {
        "AXUIElementGetFrame", "_AXUIElementGetFrame", "AXUIElementCopyFrame",
        "_AXUIElementCopyFrame", "AXUIElementGetBounds", "_AXUIElementGetBounds",
        "AXUIElementCopyFrameValue", "_AXUIElementCopyScreenFrame"
    };
    for (int i = 0; i < 8; i++) {
        void *p = dlsym(RTLD_DEFAULT, syms[i]);
        if (!p && g_axHandle) p = dlsym(g_axHandle, syms[i]);
        SBLogSync("AXFP sym %s %s", syms[i], p ? "FOUND" : "MISS");
    }

    axActivate();
    AXFront fr = { 0, "" };
    if (axFrontApp(&fr) != 0) { SBLogSync("AXFP no-front"); return; }
    AXEl app = axAppElement(fr.pid);
    if (!app) { SBLogSync("AXFP no-app"); return; }
    AXEl el = axHitAt(app, 215, 466);
    if (!el) { SBLogSync("AXFP no-el"); return; }

    const int ids[10] = { 2003, 2005, 2007, 2027, 2028, 2050, 2057, 2062, 2063, 2064 };
    for (int i = 0; i < 10; i++) {
        CFTypeRef v = axCopy(el, (CFStringRef)(uintptr_t)ids[i]);
        if (!v) { SBLogSync("AXFP id=%d nil", ids[i]); continue; }
        CFTypeID t = CFGetTypeID(v);
        char b[96];
        b[0] = 0;
        axAnyTo(b, sizeof(b), v);
        CGRect r = CGRectZero;
        int got = axRectGet(v, &r);
        SBLogSync("AXFP id=%d type=%lu rect=%d(%g,%g,%g,%g) v=%s",
                  ids[i], (unsigned long)t, got, r.origin.x, r.origin.y, r.size.width, r.size.height, b);
        CFRelease(v);
    }
}

static int axFrameOf(AXEl el, CGRect *out);

// 1.8.132：行元素上到底哪个 ID 是"行名"。横扫 1990..2130，只打非空字符串。
static void axStrScan(double x, double y) {
    axActivate();
    AXFront fr = { 0, "" };
    if (axFrontApp(&fr) != 0) { SBLogSync("AXS no-front"); return; }
    AXEl app = axAppElement(fr.pid);
    if (!app) { SBLogSync("AXS no-app"); return; }
    AXEl el = axHitAt(app, x, y);
    if (!el) { SBLogSync("AXS no-el"); return; }
    CGRect r = CGRectZero;
    axFrameOf(el, &r);
    SBLogSync("AXS hit %.0f,%.0f,%.0f,%.0f", r.origin.x, r.origin.y, r.size.width, r.size.height);

    for (int i = 1990; i <= 2130; i++) {
        CFTypeRef v = axCopy(el, (CFStringRef)(uintptr_t)i);
        if (!v) continue;
        CFTypeID t = CFGetTypeID(v);
        char b[220];
        b[0] = 0;
        axAnyTo(b, sizeof(b), v);
        int isStr = (t == CFStringGetTypeID());
        if (isStr || (b[0] && strcmp(b, "0"))) SBLogSync("AXS %d type=%lu '%s'", i, (unsigned long)t, b);
        CFRelease(v);
    }
    SBLogSync("AXS done");
}


// 1.8.131：子树到底能不能走。命中一行后，先把 3000..3060 里所有返回数组的键列出来，
// 再对 3015 / 3022 的每个子节点打 label+frame —— 有不同 frame 就说明子树是真的。
static void axKidsProbe(double x, double y) {
    axActivate();
    AXFront fr = { 0, "" };
    if (axFrontApp(&fr) != 0) { SBLogSync("AXK2 no-front"); return; }
    AXEl app = axAppElement(fr.pid);
    if (!app) { SBLogSync("AXK2 no-app"); return; }
    AXEl el = axHitAt(app, x, y);
    if (!el) { SBLogSync("AXK2 no-el"); return; }

    CGRect pr = CGRectZero;
    int hp = axFrameOf(el, &pr);
    char pl[200];
    axLabelOf(el, pl, sizeof(pl));
    SBLogSync("AXK2 hit r=%d %.0f,%.0f,%.0f,%.0f '%s'", hp, pr.origin.x, pr.origin.y,
              pr.size.width, pr.size.height, pl);

    for (int i = 3000; i <= 3060; i++) {
        CFTypeRef v = axCopy(el, (CFStringRef)(uintptr_t)i);
        if (!v) continue;
        CFTypeID t = CFGetTypeID(v);
        if (t == CFArrayGetTypeID()) {
            long n = (long)CFArrayGetCount((CFArrayRef)v);
            SBLogSync("AXK2 arr id=%d count=%ld", i, n);
            for (long k = 0; k < n && k < 6; k++) {
                AXEl kid = (AXEl)CFArrayGetValueAtIndex((CFArrayRef)v, k);
                if (!kid) continue;
                CGRect kr = CGRectZero;
                int hk = axFrameOf(kid, &kr);
                char kl[160];
                axLabelOf(kid, kl, sizeof(kl));
                SBLogSync("AXK2  id=%d[%ld] r=%d %.0f,%.0f,%.0f,%.0f '%s'", i, k, hk,
                          kr.origin.x, kr.origin.y, kr.size.width, kr.size.height, kl);
            }
        } else {
            char b[80];
            b[0] = 0;
            axAnyTo(b, sizeof(b), v);
            SBLogSync("AXK2 oth id=%d type=%lu v=%s", i, (unsigned long)t, b);
        }
        CFRelease(v);
    }
    SBLogSync("AXK2 done");
}

// 1.8.130：元素 frame 真实可拿。2057 与 2003 都是 AXValue(kAXValueTypeCGRect, typeid 209)，
// axRectGet 能把 (x,y,w,h) 解出来。命中点 (215,466) 返回 (20,438,390,44)，正是设置页某一行。
static int axFrameOf(AXEl el, CGRect *out) {
    if (!el || !out) return 0;
    const int ids[3] = { 2057, 2003, 2005 };
    for (int i = 0; i < 3; i++) {
        CFTypeRef v = axCopy(el, (CFStringRef)(uintptr_t)ids[i]);
        if (!v) continue;
        CGRect r = CGRectZero;
        int ok = axRectGet(v, &r);
        CFRelease(v);
        if (ok && r.size.width > 0.5 && r.size.height > 0.5) { *out = r; return 1; }
    }
    return 0;
}

// 1.8.130：屏幕语义扫描。纵向逐行命中，每次拿到"元素 frame + 文案"，
// 按 frame 去重 —— 这就是 位置→文案 的真实模型，替代写死坐标。
static void axRowScan(double step) {
    if (step < 8) step = 8;
    if (step > 60) step = 60;
    axActivate();
    AXFront fr = { 0, "" };
    if (axFrontApp(&fr) != 0) { SBLogSync("AXR no-front"); return; }
    AXEl app = axAppElement(fr.pid);
    if (!app) { SBLogSync("AXR no-app pid=%d", fr.pid); return; }

    double W = 390, H = 844;
    Class sc = objc_getClass("UIScreen");
    if (sc) {
        id s = ((id (*)(id, SEL))objc_msgSend)((id)sc, sel_registerName("mainScreen"));
        SEL bnd = sel_registerName("bounds");
        if (s && [s respondsToSelector:bnd]) {
            CGRect b = ((CGRect (*)(id, SEL))objc_msgSend)(s, bnd);
            if (b.size.width > 10) { W = b.size.width; H = b.size.height; }
        }
    }
    double x = W * 0.5;

    FILE *jf = fopen(AX_OUT_FILE, "w");
    if (jf) fprintf(jf, "{\"ok\":1,\"mode\":\"rows\",\"pid\":%d,\"items\":[", fr.pid);

    char seen[80][48];
    int nseen = 0, nout = 0;
    SBLogSync("AXR start x=%.0f H=%.0f step=%.0f", x, H, step);
    for (double y = 60; y < H - 40; y += step) {
        AXEl el = axHitAt(app, x, y);
        if (!el) continue;
        char lbl[200];
        axLabelOf(el, lbl, sizeof(lbl));
        CGRect r = CGRectZero;
        int has = axFrameOf(el, &r);
        char key[48];
        if (has) snprintf(key, sizeof(key), "%.0f_%.0f_%.0f_%.0f", r.origin.x, r.origin.y, r.size.width, r.size.height);
        else snprintf(key, sizeof(key), "nofr_%.0f", y);
        int dup = 0;
        for (int i = 0; i < nseen; i++) if (!strcmp(seen[i], key)) { dup = 1; break; }
        if (dup) continue;
        if (nseen < 80) snprintf(seen[nseen++], sizeof(seen[nseen]), "%s", key);
        if (!lbl[0] && !has) continue;
        nout++;
        SBLogSync("AXR y=%.0f r=%.0f,%.0f,%.0f,%.0f '%s'",
                  y, r.origin.x, r.origin.y, r.size.width, r.size.height, lbl);
        if (jf) {
            char jl[300];
            axEsc(jl, sizeof(jl), lbl);
            fprintf(jf, "%s{\"y\":%.0f,\"rect\":[%.1f,%.1f,%.1f,%.1f],\"label\":\"%s\"}",
                    nout > 1 ? "," : "", y, r.origin.x, r.origin.y, r.size.width, r.size.height, jl);
        }
    }
    if (jf) { fprintf(jf, "],\"count\":%d}\n", nout); fflush(jf); fclose(jf); }
    SBLogSync("AXR done items=%d", nout);
}

// 1.8.135：通用屏幕模型。中线单列会漏掉横向并排的元素（图标行、双列商品、底栏 tab），
// 改成多列采样，按 frame 去重后按 (y, x) 排序 —— 这就是"屏幕上有哪些东西、在哪"。
typedef struct { double x, y, w, h; char label[200]; } AXItem;

static AXEl axTargetApp(int *outPid, char *bundleOut, size_t bcap);

static void axSemScan(double step) {
    if (step < 10) step = 10;
    if (step > 40) step = 40;
    axActivate();
    int tpid = 0;
    char tb[160] = { 0 };
    AXEl app = axTargetApp(&tpid, tb, sizeof(tb));
    if (!app) { SBLogSync("AXM no-app"); return; }

    double W = 390, H = 844;
    Class sc = objc_getClass("UIScreen");
    if (sc) {
        id s = ((id (*)(id, SEL))objc_msgSend)((id)sc, sel_registerName("mainScreen"));
        SEL bnd = sel_registerName("bounds");
        if (s && [s respondsToSelector:bnd]) {
            CGRect b = ((CGRect (*)(id, SEL))objc_msgSend)(s, bnd);
            if (b.size.width > 10) { W = b.size.width; H = b.size.height; }
        }
    }

    static AXItem items[140];
    int n = 0;
    double cols[5];
    cols[0] = W * 0.07; cols[1] = W * 0.27; cols[2] = W * 0.5; cols[3] = W * 0.73; cols[4] = W * 0.93;

    SBLogSync("AXM start W=%.0f H=%.0f step=%.0f", W, H, step);
    for (int c = 0; c < 5; c++) {
        for (double y = 55; y < H - 30; y += step) {
            AXEl el = axHitAt(app, cols[c], y);
            if (!el) continue;
            char lbl[200];
            axLabelOf(el, lbl, sizeof(lbl));
            if (!lbl[0]) continue;
            CGRect r = CGRectZero;
            if (!axFrameOf(el, &r)) continue;
            if (r.size.width < 2 || r.size.height < 2) continue;

            int dup = 0;
            for (int i = 0; i < n; i++) {
                if (fabs(items[i].x - r.origin.x) < 1.5 && fabs(items[i].y - r.origin.y) < 1.5 &&
                    fabs(items[i].w - r.size.width) < 1.5 && fabs(items[i].h - r.size.height) < 1.5) { dup = 1; break; }
            }
            if (dup) continue;
            if (n >= 140) break;
            items[n].x = r.origin.x; items[n].y = r.origin.y;
            items[n].w = r.size.width; items[n].h = r.size.height;
            snprintf(items[n].label, sizeof(items[n].label), "%s", lbl);
            n++;
        }
    }

    // 按 y 再 x 排序，读起来跟屏幕顺序一致
    for (int i = 1; i < n; i++) {
        AXItem k = items[i];
        int j = i - 1;
        while (j >= 0 && (items[j].y > k.y + 4 || (fabs(items[j].y - k.y) <= 4 && items[j].x > k.x))) {
            items[j + 1] = items[j];
            j--;
        }
        items[j + 1] = k;
    }

    FILE *jf = fopen(AX_OUT_FILE, "w");
    if (jf) fprintf(jf, "{\"ok\":1,\"mode\":\"sem\",\"pid\":%d,\"bundle\":\"%s\",\"w\":%.0f,\"h\":%.0f,\"items\":[",
                    tpid, tb, W, H);
    int out = 0;
    for (int i = 0; i < n; i++) {
        SBLogSync("AXM %.0f,%.0f,%.0f,%.0f '%s'", items[i].x, items[i].y, items[i].w, items[i].h, items[i].label);
        out++;
        if (jf) {
            char jl[300];
            axEsc(jl, sizeof(jl), items[i].label);
            fprintf(jf, "%s{\"rect\":[%.1f,%.1f,%.1f,%.1f],\"label\":\"%s\"}",
                    out > 1 ? "," : "", items[i].x, items[i].y, items[i].w, items[i].h, jl);
        }
    }
    if (jf) { fprintf(jf, "],\"count\":%d}\n", out); fflush(jf); fclose(jf); }
    SBLogSync("AXM done items=%d", out);
}

// 1.8.139：前台解析在桌面/系统界面下会返回 nil，不能把整条链路绑死在"前台"上。
// 优先用 openapp 记录下来的目标 pid，拿不到再回落到前台解析。
static AXEl axTargetApp(int *outPid, char *bundleOut, size_t bcap) {
    if (g_axTargetPid > 0) {
        AXEl a = axAppElement(g_axTargetPid);
        if (a) {
            if (outPid) *outPid = g_axTargetPid;
            if (bundleOut && bcap) snprintf(bundleOut, bcap, "target:%d", g_axTargetPid);
            return a;
        }
    }
    AXFront fr = { 0, "" };
    if (axFrontApp(&fr) != 0) return NULL;
    AXEl a = axAppElement(fr.pid);
    if (a) {
        if (outPid) *outPid = fr.pid;
        if (bundleOut && bcap) snprintf(bundleOut, bcap, "%s", fr.bundle);
    }
    return a;
}

// 1.8.136：把"多列采样 + frame 去重"抽出来，供 sem 与按文案查找共用。
static int axCollectItems(AXItem *items, int cap, double step, double *outW, double *outH) {
    if (step < 10) step = 10;
    if (step > 40) step = 40;
    axActivate();
    int tpid = 0;
    AXEl app = axTargetApp(&tpid, NULL, 0);
    if (!app) { SBLogSync("AXC no-app"); return 0; }

    double W = 390, H = 844;
    Class sc = objc_getClass("UIScreen");
    if (sc) {
        id s = ((id (*)(id, SEL))objc_msgSend)((id)sc, sel_registerName("mainScreen"));
        SEL bnd = sel_registerName("bounds");
        if (s && [s respondsToSelector:bnd]) {
            CGRect b = ((CGRect (*)(id, SEL))objc_msgSend)(s, bnd);
            if (b.size.width > 10) { W = b.size.width; H = b.size.height; }
        }
    }
    if (outW) *outW = W;
    if (outH) *outH = H;

    int n = 0;
    double cols[5];
    cols[0] = W * 0.07; cols[1] = W * 0.27; cols[2] = W * 0.5; cols[3] = W * 0.73; cols[4] = W * 0.93;

    for (int c = 0; c < 5 && n < cap; c++) {
        for (double y = 55; y < H - 30 && n < cap; y += step) {
            AXEl el = axHitAt(app, cols[c], y);
            if (!el) continue;
            char lbl[200];
            axLabelOf(el, lbl, sizeof(lbl));
            if (!lbl[0]) continue;
            CGRect r = CGRectZero;
            if (!axFrameOf(el, &r)) continue;
            if (r.size.width < 2 || r.size.height < 2) continue;

            int dup = 0;
            for (int i = 0; i < n; i++) {
                if (fabs(items[i].x - r.origin.x) < 1.5 && fabs(items[i].y - r.origin.y) < 1.5 &&
                    fabs(items[i].w - r.size.width) < 1.5 && fabs(items[i].h - r.size.height) < 1.5) { dup = 1; break; }
            }
            if (dup) continue;
            items[n].x = r.origin.x; items[n].y = r.origin.y;
            items[n].w = r.size.width; items[n].h = r.size.height;
            snprintf(items[n].label, sizeof(items[n].label), "%s", lbl);
            n++;
        }
    }
    return n;
}

// 1.8.125：数字 ID 才是这套私有 AX 的真实属性键（名字风格全返回 -25212 不支持）。
// 这条命令暴力扫一段 ID，只打印 rc==0 且拿到值的，用来把映射表定下来。
static void axIdScan(int hasPoint, double x, double y, int from, int to) {
    axActivate();
    AXFront fr = { 0, "" };
    axFrontApp(&fr);
    AXEl app = fr.pid > 0 ? axAppElement(fr.pid) : NULL;
    if (!app) { SBLogSync("AXI no-app"); return; }
    AXEl target = app;
    AXEl hit = hasPoint ? axHitAt(app, x, y) : NULL;
    if (hit) target = hit;

    SBLogSync("AXI scan %d..%d target=%s", from, to, hit ? "hit" : "app");
    for (int i = from; i <= to; i++) {
        CFTypeRef v = NULL;
        int rc = g_axCopyAttr ? g_axCopyAttr(target, (CFStringRef)(uintptr_t)i, &v) : -999;
        if (rc != 0 || !v) { if (v) CFRelease(v); continue; }
        char b[120];
        b[0] = 0;
        axAnyTo(b, sizeof(b), v);
        CFTypeID t = CFGetTypeID(v);
        SBLogSync("AXI %d type=%lu v=%s", i, (unsigned long)t, b);
        CFRelease(v);
    }
    SBLogSync("AXI scan done");
}

// 1.8.128：整屏"哪里是什么"。
// 元素自己的 frame 拿不到（2057/2007 返回 nil），但命中测试可用，于是把屏幕打成网格，
// 逐格问"这一点上是什么"，得到 坐标 → 文案 的映射。这就是通用规则需要的东西。
static void axGridScan(int cols, int rows, const char *q, int doTap) {
    if (cols < 2) cols = 2;
    if (cols > 12) cols = 12;
    if (rows < 2) rows = 2;
    if (rows > 24) rows = 24;

    axActivate();
    AXFront fr = { 0, "" };
    if (axFrontApp(&fr) != 0) { SBLogSync("AXG no-front"); return; }
    AXEl app = axAppElement(fr.pid);
    if (!app) { SBLogSync("AXG no-app pid=%d", fr.pid); return; }

    SBLogSync("AXG start %dx%d pid=%d bundle=%s q=%s", cols, rows, fr.pid, fr.bundle, q ? q : "-");

    FILE *jf = fopen(AX_OUT_FILE, "w");
    if (jf) fprintf(jf, "{\"ok\":1,\"mode\":\"grid\",\"pid\":%d,\"bundle\":\"%s\",\"cells\":[",
                    fr.pid, fr.bundle);

    int total = 0, hits = 0, taps = 0;
    for (int r = 0; r < rows; r++) {
        for (int c = 0; c < cols; c++) {
            double x = (c + 0.5) * 430.0 / cols;
            double y = (r + 0.5) * 932.0 / rows;

            AXEl el = axHitAt(app, x, y);
            if (!el) continue;
            char lbl[200];
            axLabelOf(el, lbl, sizeof(lbl));
            if (!lbl[0]) continue;
            hits++;

            char tr[96];
            tr[0] = 0;
            CFTypeRef tv = axCopy(el, (CFStringRef)(uintptr_t)2041);
            if (tv) { axAnyTo(tr, sizeof(tr), tv); CFRelease(tv); }

            SBLogSync("AXG %.0f,%.0f '%s' t=%s", x, y, lbl, tr);

            if (jf) {
                char jl[300];
                axEsc(jl, sizeof(jl), lbl);
                fprintf(jf, "%s{\"x\":%.0f,\"y\":%.0f,\"label\":\"%s\"}",
                        total ? "," : "", x, y, jl);
            }
            total++;

            if (doTap && q && q[0] && strstr(lbl, q)) {
                int rc = SBTouchTap(x, y);
                SBLogSync("AXG TAP '%.60s' at %.0f,%.0f rc=%d", lbl, x, y, rc);
                taps++;
                if (taps >= 1) goto done;
            }
        }
    }
done:
    if (jf) { fprintf(jf, "],\"count\":%d}\n", total); fflush(jf); fclose(jf); }
    SBLogSync("AXG done cells=%d hits=%d taps=%d", cols * rows, hits, taps);
}

// 树：元素文案 2001(+2006 回落)、几何 2057/2007、traits 2041；同时写 ax_out.json
static void axDumpTree(void) {
    axActivate();
    AXFront fr = { 0, "" };
    axFrontApp(&fr);
    AXEl app = fr.pid > 0 ? axAppElement(fr.pid) : NULL;
    if (!app) { SBLogSync("AXD no-app"); return; }

    FILE *jf = fopen(AX_OUT_FILE, "w");
    if (jf) {
        fprintf(jf, "{\"ok\":1,\"mode\":\"dump\",\"pid\":%d,\"bundle\":\"%s\",\"elements\":[",
                fr.pid, fr.bundle);
    }

    int total = 0;
    for (int pass = 0; pass < 3; pass++) {
        if (pass == 2 && total > 0) break;          // 1.8.120：前两遍有结果就不走符号兜底
        int id = pass == 0 ? 3015 : (pass == 1 ? 3022 : -1);
        CFTypeRef arr = NULL;
        int rc = -999;
        if (pass == 2) {
            arr = axCopyChildrenAny(app);
            rc = arr ? 0 : -1;
        } else if (g_axCopyAttr) {
            rc = g_axCopyAttr(app, (CFStringRef)(uintptr_t)id, &arr);
        }
        long n = (arr && CFGetTypeID(arr) == CFArrayGetTypeID()) ? (long)CFArrayGetCount((CFArrayRef)arr) : -1;
        SBLogSync("AXD pass=%d id=%d rc=%d n=%ld", pass, id, rc, n);
        if (n <= 0) { if (arr) CFRelease(arr); continue; }

        for (long i = 0; i < n && i < 40; i++) {
            AXEl el = (AXEl)CFArrayGetValueAtIndex((CFArrayRef)arr, i);
            if (!el) continue;

            char lbl[200]; axLabelOf(el, lbl, sizeof(lbl));
            char tr[96]; tr[0] = 0;
            CFTypeRef tv = axCopy(el, (CFStringRef)(uintptr_t)2041);
            if (tv) { axAnyTo(tr, sizeof(tr), tv); CFRelease(tv); }

            CGRect rc2 = CGRectZero;
            CFTypeRef frv = axCopy(el, (CFStringRef)(uintptr_t)2057);
            if (frv) { axRectGet(frv, &rc2); CFRelease(frv); }
            CGPoint ctr = CGPointZero;
            CFTypeRef cp = axCopy(el, (CFStringRef)(uintptr_t)2007);
            if (cp) { axPointGet(cp, &ctr); CFRelease(cp); }

            // 1.8.127：元素只有几十个，全部打出来 —— 这就是"屏幕内容地图"
            if (lbl[0] || total < 60) {
                SBLogSync("AXL p=%d i=%ld label='%s' traits='%s'",
                          pass, i, lbl, tr);
            }

            if (jf) {
                char jl[300], jt[120];
                axEsc(jl, sizeof(jl), lbl);
                axEsc(jt, sizeof(jt), tr);
                fprintf(jf, "%s{\"i\":%ld,\"p\":%d,\"label\":\"%s\",\"traits\":\"%s\",\"frame\":[%.1f,%.1f,%.1f,%.1f],\"center\":[%.1f,%.1f]}",
                        total ? "," : "", i, pass, jl, jt,
                        rc2.origin.x, rc2.origin.y, rc2.size.width, rc2.size.height, ctr.x, ctr.y);
            }
            total++;
        }
        CFRelease(arr);
    }
    if (jf) {
        fprintf(jf, "],\"count\":%d}\n", total);
        fflush(jf);
        fclose(jf);
    }
    SBLogSync("AXD done total=%d", total);
}

// 滚动读整页：每屏 dump 一次，然后向上滑一屏，最多 8 屏
static void axScrollDump(int pages) {
    if (pages < 1) pages = 1;
    if (pages > 8) pages = 8;
    axActivate();
    AXFront fr = { 0, "" };
    axFrontApp(&fr);
    AXEl app = fr.pid > 0 ? axAppElement(fr.pid) : NULL;
    if (!app) { SBLogSync("AXS no-app"); return; }

    FILE *jf = fopen(AX_OUT_FILE, "w");
    if (jf) fprintf(jf, "{\"ok\":1,\"mode\":\"scrolldump\",\"pid\":%d,\"bundle\":\"%s\",\"elements\":[",
                    fr.pid, fr.bundle);

    int total = 0;
    for (int pg = 0; pg < pages; pg++) {
        for (int pass = 0; pass < 2; pass++) {
            int id = pass == 0 ? 3015 : 3022;
            CFTypeRef arr = axCopy(app, (CFStringRef)(uintptr_t)id);
            long n = (arr && CFGetTypeID(arr) == CFArrayGetTypeID()) ? (long)CFArrayGetCount((CFArrayRef)arr) : -1;
            if (n <= 0 || !arr) { if (arr) CFRelease(arr); continue; }

            for (long i = 0; i < n && i < 40; i++) {
                AXEl el = (AXEl)CFArrayGetValueAtIndex((CFArrayRef)arr, i);
                if (!el) continue;
                char lbl[200]; axLabelOf(el, lbl, sizeof(lbl));
                char tr[96]; tr[0] = 0;
                CFTypeRef tv = axCopy(el, (CFStringRef)(uintptr_t)2041);
                if (tv) { axAnyTo(tr, sizeof(tr), tv); CFRelease(tv); }
                CGRect r2 = CGRectZero;
                CFTypeRef frv = axCopy(el, (CFStringRef)(uintptr_t)2057);
                if (frv) { axRectGet(frv, &r2); CFRelease(frv); }
                CGPoint c2 = CGPointZero;
                CFTypeRef cp = axCopy(el, (CFStringRef)(uintptr_t)2007);
                if (cp) { axPointGet(cp, &c2); CFRelease(cp); }

                SBLogSync("AXS s=%d p=%d i=%ld label='%s' frame=%g,%g,%g,%g center=%g,%g",
                          pg, pass, i, lbl, r2.origin.x, r2.origin.y, r2.size.width, r2.size.height, c2.x, c2.y);

                if (jf) {
                    char jl[300], jt[120];
                    axEsc(jl, sizeof(jl), lbl);
                    axEsc(jt, sizeof(jt), tr);
                    fprintf(jf, "%s{\"s\":%d,\"p\":%d,\"i\":%ld,\"label\":\"%s\",\"traits\":\"%s\",\"frame\":[%.1f,%.1f,%.1f,%.1f],\"center\":[%.1f,%.1f]}",
                            total ? "," : "", pg, pass, i, jl, jt,
                            r2.origin.x, r2.origin.y, r2.size.width, r2.size.height, c2.x, c2.y);
                }
                total++;
            }
            CFRelease(arr);
        }
        if (pg + 1 < pages) {
            int r = SBTouchSwipe(215, 780, 215, 320, 320);
            SBLogSync("AXS swipe s=%d r=%d", pg, r);
            usleep(900000);
        }
    }
    if (jf) { fprintf(jf, "],\"count\":%d}\n", total); fflush(jf); fclose(jf); }
    SBLogSync("AXS done pages=%d total=%d", pages, total);
}

// 1.8.137：按文案找元素。走多列采集（底栏 tab、双列商品都能覆盖），
// 匹配优先级：完全相等 > 以它开头 > 包含；同级别取面积最小的那个（最具体）。
static int axFindLabel(const char *needle, int doTap) {
    if (!needle || !*needle) { SBLogSync("AXF empty"); return 0; }
    static AXItem its[140];
    int n = axCollectItems(its, 140, 18, NULL, NULL);
    if (n <= 0) { SBLogSync("AXF no-items"); return 0; }

    int best = -1, bestScore = 0, hits = 0;
    for (int i = 0; i < n; i++) {
        if (!strstr(its[i].label, needle)) continue;
        hits++;
        int score = 0;
        if (!strcmp(its[i].label, needle)) score = 3;
        else if (!strncmp(its[i].label, needle, strlen(needle))) score = 2;
        else score = 1;
        double area = its[i].w * its[i].h;
        double bestArea = best >= 0 ? its[best].w * its[best].h : 0;
        if (best < 0 || score > bestScore || (score == bestScore && area < bestArea)) {
            best = i;
            bestScore = score;
        }
    }
    if (best < 0) { SBLogSync("AXF miss '%s' scanned=%d", needle, n); return 0; }

    double tx = its[best].x + its[best].w * 0.5;
    double ty = its[best].y + its[best].h * 0.5;
    SBLogSync("AXF hit '%s' s=%d r=%.0f,%.0f,%.0f,%.0f tap=%.0f,%.0f (of %d)",
              its[best].label, bestScore, its[best].x, its[best].y, its[best].w, its[best].h, tx, ty, hits);
    if (doTap) {
        int rr = SBTouchTap(tx, ty);
        SBLogSync("AXF tap r=%d", rr);
    }
    SBLogSync("AXF done hits=%d tapped=%d", hits, doTap ? 1 : 0);
    return hits;
}

// 扫描数值属性 ID：在某一个可见元素上逐个试读，只记录 rc==0 的
static void axScanIds(int idx, int lo, int hi) {
    axActivate();
    AXFront fr = { 0, "" };
    axFrontApp(&fr);
    AXEl app = fr.pid > 0 ? axAppElement(fr.pid) : NULL;
    if (!app) { SBLogSync("AXC no-app"); return; }

    CFTypeRef arr = axCopy(app, (CFStringRef)(uintptr_t)3015);
    long n = (arr && CFGetTypeID(arr) == CFArrayGetTypeID()) ? (long)CFArrayGetCount((CFArrayRef)arr) : -1;
    if (n <= 0) { if (arr) CFRelease(arr); SBLogSync("AXC no-array n=%ld", n); return; }
    if (idx < 0 || idx >= n) idx = 0;

    AXEl el = (AXEl)CFArrayGetValueAtIndex((CFArrayRef)arr, idx);
    SBLogSync("AXC scan idx=%d of %ld range=%d..%d", idx, n, lo, hi);

    int found = 0;
    for (int id = lo; id <= hi; id++) {
        CFTypeRef v = axCopy(el, (CFStringRef)(uintptr_t)id);
        if (!v) continue;
        CFTypeID t = CFGetTypeID(v);
        char b[120];
        b[0] = 0;
        if (t == CFStringGetTypeID()) { axCFStrTo(b, sizeof(b), (CFStringRef)v); }
        else if (t == CFArrayGetTypeID()) snprintf(b, sizeof(b), "[array %ld]", (long)CFArrayGetCount((CFArrayRef)v));
        else if (t == CFNumberGetTypeID() || t == CFBooleanGetTypeID()) axAnyTo(b, sizeof(b), v);
        else if (t == CFDictionaryGetTypeID()) snprintf(b, sizeof(b), "[dict %ld]", (long)CFDictionaryGetCount((CFDictionaryRef)v));
        else if (g_axValueGet) {
            CGRect r; if (axRectGet(v, &r)) snprintf(b, sizeof(b), "rect %g,%g,%g,%g", r.origin.x, r.origin.y, r.size.width, r.size.height);
            else { CGPoint p; if (axPointGet(v, &p)) snprintf(b, sizeof(b), "pt %g,%g", p.x, p.y); else snprintf(b, sizeof(b), "<type %lu>", (unsigned long)t); }
        } else snprintf(b, sizeof(b), "<type %lu>", (unsigned long)t);

        if (b[0]) { SBLogSync("AXC id=%d %s", id, b); found++; }
        CFRelease(v);
    }
    CFRelease(arr);
    SBLogSync("AXC done found=%d", found);
}

// 诊断：符号键本身长什么样（地址/类型/长度/内容），以及拿它在元素上试读的 rc
static void axKeysProbe(int idx) {
    axActivate();
    AXFront fr = { 0, "" };
    axFrontApp(&fr);
    AXEl app = fr.pid > 0 ? axAppElement(fr.pid) : NULL;
    if (!app) { SBLogSync("AXK no-app"); return; }

    CFTypeRef arr = axCopy(app, (CFStringRef)(uintptr_t)3015);
    long n = (arr && CFGetTypeID(arr) == CFArrayGetTypeID()) ? (long)CFArrayGetCount((CFArrayRef)arr) : -1;
    if (n <= 0) { if (arr) CFRelease(arr); SBLogSync("AXK no-array"); return; }
    if (idx < 0 || idx >= n) idx = 0;
    AXEl el = (AXEl)CFArrayGetValueAtIndex((CFArrayRef)arr, idx);
    SBLogSync("AXK idx=%d of %ld", idx, n);

    const char *syms[10] = {
        "kAXXCAttributeLabel", "kAXXCAttributeValue", "kAXXCAttributeElementType",
        "kAXXCAttributeFrame", "kAXXCAttributeVisibleFrame", "kAXXCAttributeIdentifier",
        "kAXXCAttributeTraits", "kAXXCAttributeIsVisible", "kAXXCAttributeIsUserInteractionEnabled",
        "kAXXCAttributeChildren"
    };
    for (int i = 0; i < 10; i++) {
        void *raw = g_axHandle ? dlsym(g_axHandle, syms[i]) : NULL;
        if (!raw) raw = dlsym(RTLD_DEFAULT, syms[i]);
        if (!raw) { SBLogSync("AXK %s MISS", syms[i]); continue; }

        CFStringRef s = *(CFStringRef *)raw;
        char b[96]; b[0] = 0;
        unsigned long tid = 0;
        long len = -1;
        if (s) {
            tid = (unsigned long)CFGetTypeID(s);
            if (tid == (unsigned long)CFStringGetTypeID()) {
                len = (long)CFStringGetLength(s);
                axCFStrTo(b, sizeof(b), s);
            } else {
                snprintf(b, sizeof(b), "<not-string>");
            }
        }
        int rc = -999;
        CFTypeRef v = NULL;
        if (s && g_axCopyAttr) rc = g_axCopyAttr(el, s, &v);
        if (v) CFRelease(v);
        SBLogSync("AXK %s slot=%p str=%p type=%lu len=%ld rc=%d val='%s'", syms[i], raw, s, tid, len, rc, b);
    }
    CFRelease(arr);
}

// 诊断：枚举类方法名里含 needle 的（找前台的入口）
static void axListSelectors(Class cls, const char *tag, const char *needle) {
    if (!cls) { SBLogSync("AXQ cls %s MISS", tag); return; }
    unsigned int cnt = 0;
    Method *ms = class_copyMethodList(cls, &cnt);
    if (!ms) { SBLogSync("AXQ cls %s no-methods", tag); return; }
    int shown = 0;
    for (unsigned int i = 0; i < cnt && shown < 12; i++) {
        const char *n = sel_getName(method_getName(ms[i]));
        if (needle && *needle && !strstr(n, needle)) continue;
        SBLogSync("AXQ %s -%s", tag, n);
        shown++;
    }
    free(ms);
}

static void axFrontProbe(void) {
    const char *classes[8] = {
        "SBApplicationController", "SBApplication", "SBWorkspace", "SBMainWorkspace",
        "SBWorkspaceApplicationSceneHandle", "SBSceneManager", "SBUIController", "SBAppSwitcherController"
    };
    const char *needles[2] = { "front", "active" };
    for (int c = 0; c < 8; c++) {
        Class cls = objc_getClass(classes[c]);
        if (!cls) { SBLogSync("AXQ class %s MISS", classes[c]); continue; }
        for (int n = 0; n < 2; n++) axListSelectors(cls, classes[c], needles[n]);
    }

    // SBApplicationController 的实例方法名与 allApplications 结果
    Class ctrl = objc_getClass("SBApplicationController");
    if (ctrl) {
        id inst = ((id (*)(id, SEL))objc_msgSend)((id)ctrl, sel_registerName("sharedInstance"));
        if (inst) {
            axListSelectors(object_getClass(inst), "SBApplicationController(inst)", "front");
            id all = NULL;
            BOOL canAll = ((BOOL (*)(id, SEL, SEL))objc_msgSend)(inst, sel_registerName("respondsToSelector:"), sel_registerName("allApplications"));
            if (canAll) {
                all = ((id (*)(id, SEL))objc_msgSend)(inst, sel_registerName("allApplications"));
                SBLogSync("AXQ allApplications -> %s", all ? "obj" : "nil");
            } else {
                SBLogSync("AXQ allApplications not-responded");
            }
        } else {
            SBLogSync("AXQ SBApplicationController sharedInstance nil");
        }
    }

    // 逐个 App 问 isFrontmost
    Class appCls = objc_getClass("SBApplication");
    if (appCls) axListSelectors(appCls, "SBApplication", "isFront");
    SBLogSync("AXQ probe done");
}

// 用 SBApplicationController 的 allApplications + isFrontmost 找前台
static int axFrontViaApps(AXFront *out) {
    Class ctl = objc_getClass("SBApplicationController");
    if (!ctl) { SBLogSync("AXR no SBApplicationController"); return 0; }
    id inst = ((id (*)(id, SEL))objc_msgSend)((id)ctl, sel_registerName("sharedInstance"));
    if (!inst) { SBLogSync("AXR sharedInstance nil"); return 0; }

    BOOL canAll = ((BOOL (*)(id, SEL, SEL))objc_msgSend)(inst, sel_registerName("respondsToSelector:"), sel_registerName("allApplications"));
    if (!canAll) { SBLogSync("AXR no allApplications"); return 0; }
    id all = ((id (*)(id, SEL))objc_msgSend)(inst, sel_registerName("allApplications"));
    if (!all) { SBLogSync("AXR allApplications nil"); return 0; }

    unsigned long cnt = ((unsigned long (*)(id, SEL))objc_msgSend)(all, sel_registerName("count"));
    SBLogSync("AXR apps count=%lu", (unsigned long)cnt);

    int found = 0;
    for (unsigned long i = 0; i < cnt && i < 60; i++) {
        id app = ((id (*)(id, SEL, unsigned long))objc_msgSend)(all, sel_registerName("objectAtIndex:"), i);
        if (!app) continue;
        id bundle = ((id (*)(id, SEL))objc_msgSend)(app, sel_registerName("bundleIdentifier"));
        char b[128]; b[0] = 0;
        if (bundle) {
            CFStringRef s = (__bridge CFStringRef)bundle;
            axCFStrTo(b, sizeof(b), s);
        }
        int isFront = 0;
        if (((BOOL (*)(id, SEL, SEL))objc_msgSend)(app, sel_registerName("respondsToSelector:"), sel_registerName("isFrontmost")))
            isFront = ((BOOL (*)(id, SEL))objc_msgSend)(app, sel_registerName("isFrontmost")) ? 1 : 0;

        int pid = -1;
        if (((BOOL (*)(id, SEL, SEL))objc_msgSend)(app, sel_registerName("respondsToSelector:"), sel_registerName("pid")))
            pid = (int)((pid_t (*)(id, SEL))objc_msgSend)(app, sel_registerName("pid"));

        if (isFront) {
            SBLogSync("AXR FRONT bundle=%s pid=%d", b, pid);
            if (pid > 0) {
                out->pid = pid;
                snprintf(out->bundle, sizeof(out->bundle), "%s", b);
                found = 1;
            }
        }
    }
    if (!found) SBLogSync("AXR no front flag");
    return found;
}

static void axFrontProbe2(void) {
    AXFront fr = { 0, "" };
    int r = axFrontViaApps(&fr);
    SBLogSync("AXR result=%d pid=%d bundle=%s", r, fr.pid, fr.bundle);
}

// 每个 App 的 processState / sceneState，找非 0 的（前台候选）
static void axAppStates(void) {
    Class ctl = objc_getClass("SBApplicationController");
    id inst = ctl ? ((id (*)(id, SEL))objc_msgSend)((id)ctl, sel_registerName("sharedInstance")) : nil;
    if (!inst) { SBLogSync("AXP2 no controller"); return; }
    id all = ((id (*)(id, SEL))objc_msgSend)(inst, sel_registerName("allApplications"));
    if (!all) { SBLogSync("AXP2 allApplications nil"); return; }
    unsigned long cnt = ((unsigned long (*)(id, SEL))objc_msgSend)(all, sel_registerName("count"));
    SBLogSync("AXP2 count=%lu", cnt);

    int shown = 0;
    for (unsigned long i = 0; i < cnt && shown < 20; i++) {
        id app = ((id (*)(id, SEL, unsigned long))objc_msgSend)(all, sel_registerName("objectAtIndex:"), i);
        if (!app) continue;
        id bundle = ((id (*)(id, SEL))objc_msgSend)(app, sel_registerName("bundleIdentifier"));
        char b[128]; b[0] = 0;
        if (bundle) axCFStrTo(b, sizeof(b), (__bridge CFStringRef)bundle);

        int ps = -999, ss = -999, fm = -999;
        BOOL hasPS = ((BOOL (*)(id, SEL, SEL))objc_msgSend)(app, sel_registerName("respondsToSelector:"), sel_registerName("processState"));
        if (hasPS) ps = (int)((long (*)(id, SEL))objc_msgSend)(app, sel_registerName("processState"));
        BOOL hasSS = ((BOOL (*)(id, SEL, SEL))objc_msgSend)(app, sel_registerName("respondsToSelector:"), sel_registerName("sceneState"));
        if (hasSS) ss = (int)((long (*)(id, SEL))objc_msgSend)(app, sel_registerName("sceneState"));
        BOOL hasFM = ((BOOL (*)(id, SEL, SEL))objc_msgSend)(app, sel_registerName("respondsToSelector:"), sel_registerName("isFrontmost"));
        if (hasFM) fm = ((BOOL (*)(id, SEL))objc_msgSend)(app, sel_registerName("isFrontmost")) ? 1 : 0;

        if (ps > 0 || ss > 0 || fm > 0) {
            SBLogSync("AXP2 %s ps=%d ss=%d front=%d hasPS=%d hasSS=%d", b, ps, ss, fm, hasPS ? 1 : 0, hasSS ? 1 : 0);
            shown++;
        }
    }
    // 顺便打 SBApplication 上前台相关选择器是否存在
    Class appCls = objc_getClass("SBApplication");
    if (appCls) {
        const char *sels[6] = { "isFrontmost", "frontmost", "isFrontMostApp", "processState", "sceneState", "displayItem" };
        for (int k = 0; k < 6; k++) {
            SEL sel = sel_registerName(sels[k]);
            SBLogSync("AXP2 sel %s inst=%d", sels[k],
                      ((BOOL (*)(id, SEL, SEL))objc_msgSend)((id)appCls, sel_registerName("instancesRespondToSelector:"), sel) ? 1 : 0);
        }
    }
    SBLogSync("AXP2 done shown=%d", shown);
}

// 实测法：逐个跑着的 App 建元素读 3015，有元素的那个就是真前台
static void axFrontScan(void) {
    Class ctl = objc_getClass("SBApplicationController");
    id inst = ctl ? ((id (*)(id, SEL))objc_msgSend)((id)ctl, sel_registerName("sharedInstance")) : nil;
    if (!inst) { SBLogSync("AXF2 no controller"); return; }
    id all = ((id (*)(id, SEL))objc_msgSend)(inst, sel_registerName("allApplications"));
    if (!all) { SBLogSync("AXF2 allApplications nil"); return; }
    unsigned long cnt = ((unsigned long (*)(id, SEL))objc_msgSend)(all, sel_registerName("count"));
    SBLogSync("AXF2 count=%lu", cnt);

    int tried = 0, found = 0;
    for (unsigned long i = 0; i < cnt && !found; i++) {
        id app = ((id (*)(id, SEL, unsigned long))objc_msgSend)(all, sel_registerName("objectAtIndex:"), i);
        if (!app) continue;
        BOOL hasPid = ((BOOL (*)(id, SEL, SEL))objc_msgSend)(app, sel_registerName("respondsToSelector:"), sel_registerName("pid"));
        if (!hasPid) continue;
        int pid = (int)((pid_t (*)(id, SEL))objc_msgSend)(app, sel_registerName("pid"));
        if (pid <= 0) continue;

        id bundle = ((id (*)(id, SEL))objc_msgSend)(app, sel_registerName("bundleIdentifier"));
        char b[128]; b[0] = 0;
        if (bundle) axCFStrTo(b, sizeof(b), (__bridge CFStringRef)bundle);

        tried++;
        AXEl el = axAppElement(pid);
        if (!el) continue;
        CFTypeRef arr = axCopy(el, (CFStringRef)(uintptr_t)3015);
        long n = (arr && CFGetTypeID(arr) == CFArrayGetTypeID()) ? (long)CFArrayGetCount((CFArrayRef)arr) : -1;
        if (arr) CFRelease(arr);
        if (n > 0) {
            SBLogSync("AXF2 FRONT bundle=%s pid=%d n=%ld tried=%d", b, pid, n, tried);
            g_axTargetPid = pid;
            found = 1;
        }
    }
    SBLogSync("AXF2 done found=%d tried=%d", found, tried);
}

// 只回元素数量，供外部逐个 pid 试探前台
static void axCountProbe(void) {
    AXFront fr = { 0, "" };
    int hasFront = axFrontApp(&fr);
    AXEl app = fr.pid > 0 ? axAppElement(fr.pid) : NULL;
    if (!app) { SBLogSync("AXC2 no-app pid=%d", fr.pid); return; }
    CFTypeRef a1 = axCopy(app, (CFStringRef)(uintptr_t)3015);
    CFTypeRef a2 = axCopy(app, (CFStringRef)(uintptr_t)3022);
    long n1 = (a1 && CFGetTypeID(a1) == CFArrayGetTypeID()) ? (long)CFArrayGetCount((CFArrayRef)a1) : -1;
    long n2 = (a2 && CFGetTypeID(a2) == CFArrayGetTypeID()) ? (long)CFArrayGetCount((CFArrayRef)a2) : -1;
    SBLogSync("AXC2 pid=%d front=%d n3015=%ld n3022=%ld", fr.pid, hasFront, n1, n2);
    if (a1) CFRelease(a1);
    if (a2) CFRelease(a2);
}

// ---------- 前台判定：事件流（不查状态） ----------
// g_frontBundle 已在文件前部声明（axFrontAppRaw 要用）
static int  g_frontPid;

static void axNoteBundle(id note, const char *why) {
    if (!note) return;
    id obj = NULL;
    @try { obj = ((id (*)(id, SEL))objc_msgSend)(note, sel_registerName("object")); }
    @catch (NSException *e) { (void)e; obj = NULL; }
    if (!obj) { SBLogSync("AXN3 %s no-object", why); return; }
    SEL bsel = sel_registerName("bundleIdentifier");
    if (![obj respondsToSelector:bsel]) { SBLogSync("AXN3 %s no-bidsel cls=%s", why, object_getClassName(obj)); return; }
    id bundle = NULL;
    @try { bundle = ((id (*)(id, SEL))objc_msgSend)(obj, bsel); }
    @catch (NSException *e) { (void)e; bundle = NULL; }
    if (!bundle) { SBLogSync("AXN3 %s no-bundle", why); return; }
    if (CFGetTypeID((CFTypeRef)bundle) != CFStringGetTypeID()) { SBLogSync("AXN3 %s not-string", why); return; }
    char b[160]; b[0] = 0;
    axCFStrTo(b, sizeof(b), (__bridge CFStringRef)bundle);
    snprintf(g_frontBundle, sizeof(g_frontBundle), "%s", b);
    SBLogSync("AXN3 %s bundle=%s", why, g_frontBundle);
}

static void axNoteClear(const char *why) {
    g_frontBundle[0] = 0;
    SBLogSync("AXN3 %s -> cleared", why);
}

static void axObsActive(id self, SEL _cmd, id note) {
    (void)self; (void)_cmd;
    axNoteBundle(note, "active");
}
static void axObsResign(id self, SEL _cmd, id note) {
    (void)self; (void)_cmd; (void)note;
    axNoteClear("resign");
}
static void axObsBg(id self, SEL _cmd, id note) {
    (void)self; (void)_cmd; (void)note;
    axNoteClear("background");
}

// 1.8.184：这里原来用三块 ObjC block 交给 addObserverForName:usingBlock:，
// RootHide + arm64e 下 block 常量的 isa 没有修复，第一跳就是 SIGSEGV
// （日志：AX boot enter 之后 1 秒 pc=far=x16，AXN3 一行都没打）。
// 改成运行时建类 + target-action，一个 block 都不出现。
static void axSetupFrontNotifications(void) {
    static int done = 0;
    if (done) return;
    done = 1;

    Class ncc = objc_getClass("NSNotificationCenter");
    if (!ncc) { SBLogSync("AXN3 no NSNotificationCenter"); return; }
    id center = ((id (*)(id, SEL))objc_msgSend)((id)ncc, sel_registerName("defaultCenter"));
    if (!center) { SBLogSync("AXN3 defaultCenter nil"); return; }

    Class base = objc_getClass("NSObject");
    if (!base) { SBLogSync("AXN3 no NSObject"); return; }
    Class cls = objc_allocateClassPair(base, "SBAXFrontObserver", 0);
    if (!cls) { SBLogSync("AXN3 alloc fail"); return; }
    class_addMethod(cls, sel_registerName("sbActive:"), (IMP)axObsActive, "v@:@");
    class_addMethod(cls, sel_registerName("sbResign:"), (IMP)axObsResign, "v@:@");
    class_addMethod(cls, sel_registerName("sbBg:"),     (IMP)axObsBg,     "v@:@");
    objc_registerClassPair(cls);

    id inst = ((id (*)(id, SEL))objc_msgSend)((id)cls, sel_registerName("new"));
    if (!inst) { SBLogSync("AXN3 no instance"); return; }

    struct { const char *name; const char *sel; } regs[3] = {
        { "SBApplicationDidBecomeActiveNotification",   "sbActive:" },
        { "SBApplicationWillResignActiveNotification",  "sbResign:" },
        { "SBApplicationDidEnterBackgroundNotification","sbBg:" },
    };
    for (int i = 0; i < 3; i++) {
        id nm = SBStr(regs[i].name);
        if (!nm) continue;
        ((void (*)(id, SEL, id, SEL, id, id))objc_msgSend)(center,
            sel_registerName("addObserver:selector:name:object:"),
            inst, sel_registerName(regs[i].sel), nm, nil);
        SBLogSync("AXN3 observer %s -> ok", regs[i].name);
    }
}

// ---------- 属性矩阵：OK / EMPTY / ERR(code) ----------
static void axMatrixOne(AXEl el, const char *tag, CFStringRef key, const char *kname) {
    CFTypeRef v = NULL;
    int rc = (el && key && g_axCopyAttr) ? g_axCopyAttr(el, key, &v) : -999;
    char b[200]; b[0] = 0;
    const char *state = "ERR";
    if (rc == 0) {
        if (!v) state = "EMPTY";
        else {
            CFTypeID t = CFGetTypeID(v);
            if (t == CFStringGetTypeID()) {
                long len = (long)CFStringGetLength((CFStringRef)v);
                axCFStrTo(b, sizeof(b), (CFStringRef)v);
                state = len > 0 ? "OK" : "EMPTY";
            } else if (t == CFArrayGetTypeID()) {
                snprintf(b, sizeof(b), "[array %ld]", (long)CFArrayGetCount((CFArrayRef)v));
                state = "OK";
            } else if (t == CFNumberGetTypeID() || t == CFBooleanGetTypeID()) {
                axAnyTo(b, sizeof(b), v);
                state = "OK";
            } else {
                snprintf(b, sizeof(b), "<type %lu>", (unsigned long)t);
                state = "OK";
            }
            CFRelease(v);
        }
    }
    SBLogSync("AXM %s %s state=%s rc=%d val='%s'", tag, kname, state, rc, b);
}

static void axMatrix(int pid) {
    axActivate();
    if (pid <= 0) { AXFront fr = { 0, "" }; axFrontApp(&fr); pid = fr.pid; }
    AXEl app = pid > 0 ? axAppElement(pid) : NULL;
    if (!app) { SBLogSync("AXM no-app pid=%d", pid); return; }
    SBLogSync("AXM pid=%d front-name=%s", pid, g_frontBundle);

    const char *names[4] = { "AXRole", "AXLabel", "AXValue", "AXFrontmost" };
    for (int i = 0; i < 4; i++) axMatrixOne(app, "app", (__bridge CFStringRef)SBStr(names[i]), names[i]);
    axMatrixOne(app, "app", (CFStringRef)(uintptr_t)2001, "id2001");
    axMatrixOne(app, "app", (CFStringRef)(uintptr_t)2006, "id2006");

    CFTypeRef arr = axCopy(app, (CFStringRef)(uintptr_t)3015);
    long n = (arr && CFGetTypeID(arr) == CFArrayGetTypeID()) ? (long)CFArrayGetCount((CFArrayRef)arr) : -1;
    SBLogSync("AXM visible n=%ld", n);
    if (n > 0) {
        AXEl el = (AXEl)CFArrayGetValueAtIndex((CFArrayRef)arr, 1 < n ? 1 : 0);
        for (int i = 0; i < 4; i++) axMatrixOne(el, "el", (__bridge CFStringRef)SBStr(names[i]), names[i]);
        axMatrixOne(el, "el", (CFStringRef)(uintptr_t)2001, "id2001");
        axMatrixOne(el, "el", (CFStringRef)(uintptr_t)2006, "id2006");
    }
    if (arr) CFRelease(arr);
    SBLogSync("AXM done pid=%d", pid);
}

static void axSymScan(void) {
    const char *want[6] = {
        "__AXSetRequestingClient",
        "_AXOverrideRequestingClientType",
        "_AXUIElementCreateAppElementWithPid",
        "_AXAddAssociatedPid",
        "AXFrontBoardFocusedAppPID",
        "AXUIElementCopyAttributeNames"
    };
    int cnt = _dyld_image_count();
    SBLogSync("SYMX images=%d", cnt);
    int probed = 0, hits = 0;
    for (int i = 0; i < cnt; i++) {
        const char *path = _dyld_get_image_name(i);
        if (!path) continue;
        const char *base = strrchr(path, '/');
        base = base ? base + 1 : path;
        if (!strstr(base, "Accessibility") && !strstr(base, "AX") &&
            !strstr(base, "UIKitCore") && !strstr(base, "BackBoard") &&
            !strstr(base, "SpringBoard") && !strstr(base, "Accessibility"))
            continue;
        probed++;
        SBLogSync("SYMX img %s", base);
        void *h = dlopen(path, RTLD_LAZY);
        if (!h) { SBLogSync("SYMX dlopen fail %s", base); continue; }
        for (int k = 0; k < 6; k++) {
            void *p = dlsym(h, want[k]);
            if (p) { hits++; SBLogSync("SYMX HIT %s -> %s addr=%p", want[k], base, p); }
        }
    }
    SBLogSync("SYMX done probed=%d hits=%d", probed, hits);
}

static int axCaseEq(const char *a, const char *b) {
    if (!a || !b) return 0;
    while (*a && *b) {
        char ca = *a, cb = *b;
        if (ca >= 'A' && ca <= 'Z') ca += 32;
        if (cb >= 'A' && cb <= 'Z') cb += 32;
        if (ca != cb) return 0;
        a++; b++;
    }
    return (*a == 0 && *b == 0);
}

static int axCaseContains(const char *hay, const char *needle) {
    if (!hay || !needle || !needle[0]) return 0;
    size_t n = strlen(needle);
    for (const char *p = hay; *p; p++) {
        size_t i = 0;
        while (i < n && p[i]) {
            char ca = p[i], cb = needle[i];
            if (ca >= 'A' && ca <= 'Z') ca += 32;
            if (cb >= 'A' && cb <= 'Z') cb += 32;
            if (ca != cb) break;
            i++;
        }
        if (i == n) return 1;
    }
    return 0;
}

// 按进程名 / bundle 末段 / 中文别名反查 pid（只读内核进程表，不碰 AX）
static void axPidOf(const char *q) {
    if (!q || !q[0]) { SBLogSync("AXP pidof empty"); return; }

    // 常见中文名 → 进程名（后续可扩表）
    static const char *al[][2] = {
        { "设置", "Preferences" }, { "天气", "Weather" }, { "电话", "MobilePhone" },
        { "信息", "MobileSMS" }, { "相册", "MobileSlideShow" }, { "时钟", "MobileTimer" },
        { "相机", "Camera" }, { "日历", "MobileCal" }, { "备忘录", "MobileNotes" },
        { "地图", "Maps" }, { "邮件", "MobileMail" }, { "音乐", "Music" },
        { "微信", "WeChat" }, { "抖音", "Aweme" }, { "Safari", "MobileSafari" }
    };
    const char *want = q;
    for (size_t i = 0; i < sizeof(al) / sizeof(al[0]); i++) {
        if (!strcmp(q, al[i][1 - 1])) { want = al[i][1]; break; }
    }
    // bundle id 取最后一段：com.apple.Preferences → Preferences
    if (strchr(want, '.')) {
        const char *dot = strrchr(want, '.');
        if (dot && dot[1]) want = dot + 1;
    }

    int mib[4] = { CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0 };
    size_t sz = 0;
    if (sysctl(mib, 4, NULL, &sz, NULL, 0) != 0 || sz == 0) {
        SBLogSync("AXP pidof sysctl-size fail q=%s", want);
        return;
    }
    sz += 4096;
    char *buf = (char *)malloc(sz);
    if (!buf) return;
    if (sysctl(mib, 4, buf, &sz, NULL, 0) != 0) {
        SBLogSync("AXP pidof sysctl fail q=%s", want);
        free(buf);
        return;
    }

    int n = (int)(sz / sizeof(struct kinfo_proc));
    int hits = 0;
    struct kinfo_proc *kp = (struct kinfo_proc *)buf;
    for (int i = 0; i < n; i++) {
        const char *comm = kp[i].kp_proc.p_comm;
        if (!comm || !comm[0]) continue;
        if (!axCaseEq(comm, want) && !axCaseContains(comm, want)) continue;
        SBLogSync("AXP hit pid=%d comm=%s", kp[i].kp_proc.p_pid, comm);
        hits++;
        if (hits >= 6) break;
    }
    SBLogSync("AXP pidof q=%s n=%d hits=%d", want, n, hits);
    free(buf);
}

// 名字 → pid（精确优先；返回 0 表示未知，调用方不得猜）
static int axPidByQuery(const char *q, char *commOut, size_t cap) {
    if (!q || !q[0]) return 0;
    static const char *al[][2] = {
        { "设置", "Preferences" }, { "天气", "Weather" }, { "电话", "MobilePhone" },
        { "信息", "MobileSMS" }, { "相册", "MobileSlideShow" }, { "时钟", "MobileTimer" },
        { "相机", "Camera" }, { "日历", "MobileCal" }, { "备忘录", "MobileNotes" },
        { "地图", "Maps" }, { "邮件", "MobileMail" }, { "音乐", "Music" },
        { "微信", "WeChat" }, { "抖音", "Aweme" }, { "Safari", "MobileSafari" },
        // 1.8.105：常用三方 App 的进程名（p_comm），原来是空表，导致 findq 美团 直接 no-pid
        { "美团", "imeituan" }, { "美团外卖", "imeituan" }, { "淘宝", "Taobao" },
        { "天猫", "Taobao" }, { "拼多多", "pinduoduo" }, { "小红书", "xhs" },
        { "微博", "weibo" }, { "知乎", "zhihu" }, { "哔哩哔哩", "BiliUniverse" },
        { "B站", "BiliUniverse" }, { "高德", "amap" }, { "高德地图", "amap" },
        { "饿了么", "eleme" }, { "大众点评", "dianping" }, { "京东", "JD" },
        { "闲鱼", "Xianyu" }, { "支付宝", "Alipay" }, { "QQ", "QQ" },
        { "钉钉", "DingTalk" }, { "飞书", "Feishu" }, { "网易云音乐", "NeteaseCloudMusic" },
        { "腾讯视频", "TencentVideo" }, { "爱奇艺", "iQIYI" }, { "优酷", "YouKu" },
        { "快手", "Kwai" }, { "今日头条", "News" }, { "百度", "Baidu" },
    };
    const char *want = q;
    for (size_t i = 0; i < sizeof(al) / sizeof(al[0]); i++) {
        if (!strcmp(q, al[i][0])) { want = al[i][1]; break; }
    }
    // 1.8.105：表里没有的中文名，用已装应用反查 bundle（美团、盒马、山姆…都能落到进程名）
    if (want == q) {
        char bun[160] = { 0 };
        if (SBAxisBundleForName(q, bun, sizeof bun) && bun[0]) {
            const char *dot = strrchr(bun, '.');
            want = (dot && dot[1]) ? dot + 1 : bun;
        }
    }
    if (strchr(want, '.')) {
        const char *dot = strrchr(want, '.');
        if (dot && dot[1]) want = dot + 1;
    }

    int mib[4] = { CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0 };
    size_t sz = 0;
    if (sysctl(mib, 4, NULL, &sz, NULL, 0) != 0 || sz == 0) return 0;
    sz += 4096;
    char *buf = (char *)malloc(sz);
    if (!buf) return 0;
    if (sysctl(mib, 4, buf, &sz, NULL, 0) != 0) { free(buf); return 0; }

    int n = (int)(sz / sizeof(struct kinfo_proc));
    int best = 0, bestScore = 0;
    char bestComm[64] = { 0 };
    struct kinfo_proc *kp = (struct kinfo_proc *)buf;
    for (int i = 0; i < n; i++) {
        const char *comm = kp[i].kp_proc.p_comm;
        if (!comm || !comm[0]) continue;
        int score = 0;
        if (axCaseEq(comm, want)) score = 2;
        else if (axCaseContains(comm, want)) score = 1;
        if (score > bestScore) {
            bestScore = score;
            best = kp[i].kp_proc.p_pid;
            snprintf(bestComm, sizeof(bestComm), "%s", comm);
        }
    }
    free(buf);
    if (commOut && cap) snprintf(commOut, cap, "%s", bestComm);
    return best;
}

// ------------------------------------------------------------------ 坐标命中 → pid（frontchain 第一级）
// 不依赖任何“谁是前台”的查询：给屏幕点，让 AX 返回该点元素，再取元素的 pid
static void axHitPid(float x, float y) {
    char lab[160] = { 0 };
    int pid = 0;
    axActivate();
    if (!g_axSysCreate) { SBLogSync("AXH no sysCreate"); return; }
    if (!g_axHitTest)    { SBLogSync("AXH no hitTest"); return; }

    AXEl sw = NULL;
    @try { sw = g_axSysCreate(); } @catch (NSException *e) { (void)e; sw = NULL; }
    if (!sw) { SBLogSync("AXH syswide nil"); return; }
    if (g_axTimeout) g_axTimeout(sw, 0.5f);

    AXEl el = NULL;
    int rc = -999;
    @try { rc = g_axHitTest(sw, &el, x, y); }
    @catch (NSException *e) { (void)e; rc = -999; }
    SBLogSync("AXH hit xy=%.0f,%.0f rc=%d el=%p", x, y, rc, el);

    if (rc == 0 && el) {
        if (g_axGetPid) {
            @try { g_axGetPid(el, &pid); } @catch (NSException *e) { (void)e; pid = 0; }
        }
        // 命中到自己 = 主屏/SpringBoard 自身。绝不能对自身元素读属性（会自锁），只取 pid
        if (pid == (int)getpid()) {
            SBLogSync("AXH home xy=%.0f,%.0f pid=%d (self, skip attr read)", x, y, pid);
        } else if (g_axCopyAttr) {
            CFTypeRef v = axCopy(el, (CFStringRef)(uintptr_t)2001);
            if (!v) v = axCopy(el, (CFStringRef)(uintptr_t)2006);
            if (v) {
                if (CFGetTypeID(v) == CFStringGetTypeID()) axCFStrTo(lab, sizeof(lab), (CFStringRef)v);
                CFRelease(v);
            }
        }
        SBLogSync("AXH pid=%d label='%s'", pid, lab);
        CFRelease(el);
    } else if (el) {
        CFRelease(el);
    }
    CFRelease(sw);

    // 供上层机器读取：命中结果落盘（失败也要落，带明确 rc）
    FILE *f = fopen(AX_HIT_FILE, "w");
    if (f) {
        fprintf(f, "{\"ok\":%d,\"mode\":\"hit\",\"x\":%.1f,\"y\":%.1f,\"rc\":%d,\"pid\":%d,\"state\":\"%s\",\"label\":",
                (rc == 0 ? 1 : 0), x, y, rc, pid,
                (rc == 0 && pid > 0) ? (pid == (int)getpid() ? "home" : "app") : "unresolved");
        fputs("\"", f);
        for (const char *p = lab; *p; p++) {
            if (*p == '"' || *p == '\\') { fputc('\\', f); fputc(*p, f); }
            else if (*p == '\n') { fputs("\\n", f); }
            else if ((unsigned char)*p >= 0x20) fputc(*p, f);
        }
        fputs("\"}\n", f);
        fclose(f);
    }
}

// ------------------------------------------------------------------ act：名字/pid + 文案 → 点击 → 验证
// 严格四态：no-pid / no-element / not-found / multiple / ok + changed
static int axOnScreenPid(int rcOut[3]);

// 1.8.102：往当前 App 的输入框里写文字（搜索框填词）。只负责"填进去"，
// 由 SBExec 的 search 动词决定填完要不要再点搜索。选目标：role 含 TextField/SearchField。
static void axSetText(const char *target, const char *text) {
    char comm[64] = { 0 };
    int pid = 0;
    int byPid = 1;
    for (const char *p = target; *p; p++) if (*p < '0' || *p > '9') { byPid = 0; break; }
    if (byPid) pid = atoi(target);
    else pid = axPidByQuery(target, comm, sizeof(comm));

    SBLogSync("SETTEXT start target=%s pid=%d text='%.40s' setattr=%d",
              target, pid, text ? text : "", g_axSetAttr ? 1 : 0);
    if (pid <= 0 || !text || !*text || !g_axSetAttr) {
        FILE *f = fopen(AX_ACT_FILE, "w");
        if (f) {
            fprintf(f, "{\"ok\":0,\"reason\":\"%s\",\"pid\":%d}\n",
                    pid <= 0 ? "no-pid" : "no-setattr", pid);
            fclose(f);
        }
        return;
    }

    axActivate();
    if (g_axSkipFrontCheck == 0) {
        int rcs[3];
        int onp = axOnScreenPid(rcs);
        if (onp != pid) {
            SBLogSync("SETTEXT fail not-front pid=%d onscreen=%d", pid, onp);
            FILE *f = fopen(AX_ACT_FILE, "w");
            if (f) { fprintf(f, "{\"ok\":0,\"reason\":\"not-front\",\"pid\":%d}\n", pid); fclose(f); }
            return;
        }
    }

    g_axTargetPid = pid;
    AXEl app = axAppElement(pid);
    if (!app) {
        SBLogSync("SETTEXT fail no-element pid=%d", pid);
        FILE *f = fopen(AX_ACT_FILE, "w");
        if (f) { fprintf(f, "{\"ok\":0,\"reason\":\"no-element\",\"pid\":%d}\n", pid); fclose(f); }
        return;
    }

    CFStringRef key = axStr("AXValue");
    CFStringRef val = axStr(text);
    int fields = 0, done = 0, rcLast = -999;
    CFTypeRef arr = axCopy(app, (CFStringRef)(uintptr_t)3015);
    long n = (arr && CFGetTypeID(arr) == CFArrayGetTypeID()) ? (long)CFArrayGetCount((CFArrayRef)arr) : -1;
    for (long i = 0; i < n && !done; i++) {
        AXEl el = (AXEl)CFArrayGetValueAtIndex((CFArrayRef)arr, i);
        if (!el) continue;
        AXElInfo info;
        axInfoOf(el, &info);
        if (!strstr(info.role, "TextField") && !strstr(info.role, "SearchField")) continue;
        if (!info.hasFrame || info.h <= 1) continue;
        fields++;
        rcLast = g_axSetAttr(el, key, val);
        SBLogSync("SETTEXT field#%d role=%s ident=%.40s at=%g,%g rc=%d",
                  fields, info.role, info.ident, info.x, info.y, rcLast);
        if (rcLast == 0) done = 1;
    }
    if (arr) CFRelease(arr);
    if (key) CFRelease(key);
    if (val) CFRelease(val);

    SBLogSync("SETTEXT done ok=%d fields=%d rc=%d", done, fields, rcLast);
    FILE *f = fopen(AX_ACT_FILE, "w");
    if (f) {
        fprintf(f, "{\"ok\":%d,\"reason\":\"%s\",\"pid\":%d,\"fields\":%d,\"rc\":%d}\n",
                done ? 1 : 0,
                done ? "set" : (fields ? "set-failed" : "no-field"),
                pid, fields, rcLast);
        fclose(f);
    }
}

// 1.8.129：往「当前焦点元素」直接写文字，给 input_text 工具用。
//
// 和 axSetText 的关键区别（那两条路都实测崩过，必须绕开）：
//   - 不枚举 children（axCopy(app, 3015) 那种遍历 = 1.8.114 拖死 SpringBoard 的元凶）
//   - 不查前台 pid（axFrontApp → _accessibilityFrontMostApplication = 1.8.119 卡死的元凶）
// 只做三步：AXUIElementCreateSystemWide → AXFocusedUIElement → AXUIElementSetAttributeValue。
// 只取一个元素、只改一个属性，不平移树。整个函数跑在 ax 线程，绝不在 Agent 线程调。
static void axTypeIntoFocus(const char *text) {
    axResolve();
    if (!text || !*text) {
        SBLogSync("TYPE usage: typefocus <文字>");
        return;
    }
    if (!g_axSysCreate || !g_axCopyAttr || !g_axSetAttr) {
        SBLogSync("TYPE fail no-sym sw=%d copy=%d set=%d",
                  g_axSysCreate ? 1 : 0, g_axCopyAttr ? 1 : 0, g_axSetAttr ? 1 : 0);
        FILE *f0 = fopen(AX_ACT_FILE, "w");
        if (f0) { fprintf(f0, "{\"ok\":0,\"reason\":\"no-sym\"}\n"); fclose(f0); }
        return;
    }

    AXEl sw = g_axSysCreate();
    if (!sw) {
        SBLogSync("TYPE fail no-systemwide");
        FILE *f0 = fopen(AX_ACT_FILE, "w");
        if (f0) { fprintf(f0, "{\"ok\":0,\"reason\":\"no-systemwide\"}\n"); fclose(f0); }
        return;
    }

    CFStringRef kFocus = axStr("AXFocusedUIElement");
    CFTypeRef focused = NULL;
    int rc = -999;
    @try { rc = g_axCopyAttr(sw, kFocus, &focused); } @catch (NSException *e) { (void)e; rc = -997; }
    if (kFocus) CFRelease(kFocus);
    CFRelease(sw);

    if (rc != 0 || !focused) {
        SBLogSync("TYPE fail no-focus rc=%d", rc);
        FILE *f0 = fopen(AX_ACT_FILE, "w");
        if (f0) { fprintf(f0, "{\"ok\":0,\"reason\":\"no-focus\",\"rc\":%d}\n", rc); fclose(f0); }
        return;
    }

    char role[80] = { 0 };
    int fpid = 0;
    if (g_axGetPid) {
        @try { g_axGetPid((AXEl)focused, &fpid); } @catch (NSException *e) { (void)e; fpid = 0; }
    }

    CFStringRef kRole = axStr("AXRole");
    CFTypeRef roleV = NULL;
    @try { g_axCopyAttr((AXEl)focused, kRole, &roleV); } @catch (NSException *e) { (void)e; }
    if (kRole) CFRelease(kRole);
    if (roleV && CFGetTypeID(roleV) == CFStringGetTypeID()) {
        CFStringGetCString((CFStringRef)roleV, role, (CFIndex)sizeof role, kCFStringEncodingUTF8);
    }
    if (roleV) CFRelease(roleV);

    int ok = 0;
    int wrc = -999;
    if (strstr(role, "TextField") || strstr(role, "SearchField") || strstr(role, "TextView")) {
        CFStringRef kVal = axStr("AXValue");
        CFStringRef val = axStr(text);
        @try { wrc = g_axSetAttr((AXEl)focused, kVal, (CFTypeRef)val); } @catch (NSException *e) { (void)e; wrc = -997; }
        if (kVal) CFRelease(kVal);
        if (val) CFRelease(val);
        ok = (wrc == 0);
    } else {
        SBLogSync("TYPE skip role=%s", role[0] ? role : "?");
    }
    CFRelease(focused);

    SBLogSync("TYPE done ok=%d role=%s pid=%d rc=%d", ok, role[0] ? role : "?", fpid, wrc);
    FILE *f = fopen(AX_ACT_FILE, "w");
    if (f) {
        fprintf(f, "{\"ok\":%d,\"reason\":\"%s\",\"pid\":%d,\"role\":\"%s\",\"rc\":%d}\n",
                ok, ok ? "typed" : (role[0] ? "bad-role" : "no-role"), fpid, role, wrc);
        fclose(f);
    }
}

static void axAct(const char *target, const char *label) {
    char comm[64] = { 0 };
    int pid = 0;
    int byPid = 1;
    for (const char *p = target; *p; p++) if (*p < '0' || *p > '9') { byPid = 0; break; }
    if (byPid) pid = atoi(target);
    else pid = axPidByQuery(target, comm, sizeof(comm));

    SBLogSync("ACT start target=%s label='%s' pid=%d comm=%s", target, label, pid, comm);
    if (pid <= 0) {
        SBLogSync("ACT fail reason=no-pid target=%s", target);
        FILE *f = fopen(AX_ACT_FILE, "w");
        if (f) { fprintf(f, "{\"ok\":0,\"reason\":\"no-pid\",\"target\":\"%s\"}\n", target); fclose(f); }
        return;
    }

    axActivate();

    // 前置：这个 App 是不是真的在屏幕上。不在屏幕上点下去只会白点，且"没反应"无法与"点错"区分。
    if (g_axSkipFrontCheck == 0) {
        int rcs[3];
        int onp = axOnScreenPid(rcs);
        if (onp != pid) {
            SBLogSync("ACT fail reason=not-front pid=%d onscreen=%d rc=%d,%d,%d", pid, onp, rcs[0], rcs[1], rcs[2]);
            FILE *ff = fopen(AX_ACT_FILE, "w");
            if (ff) {
                fprintf(ff, "{\"ok\":0,\"reason\":\"not-front\",\"pid\":%d,\"onscreen\":%d,\"home\":%d}\n",
                        pid, onp, onp ? 0 : 1);
                fclose(ff);
            }
            return;
        }
    }

    g_axTargetPid = pid;
    AXEl app = axAppElement(pid);
    if (!app) {
        SBLogSync("ACT fail reason=no-element pid=%d", pid);
        FILE *f = fopen(AX_ACT_FILE, "w");
        if (f) { fprintf(f, "{\"ok\":0,\"reason\":\"no-element\",\"pid\":%d}\n", pid); fclose(f); }
        return;
    }

    int n0 = 0, h0 = 0, matches = 0, extra = 0;
    CGPoint first = CGPointZero;
    CGPoint others[4]; memset(others, 0, sizeof(others));

    CFTypeRef arr = axCopy(app, (CFStringRef)(uintptr_t)3015);
    long n = (arr && CFGetTypeID(arr) == CFArrayGetTypeID()) ? (long)CFArrayGetCount((CFArrayRef)arr) : -1;
    for (long i = 0; i < n; i++) {
        AXEl el = (AXEl)CFArrayGetValueAtIndex((CFArrayRef)arr, i);
        if (!el) continue;
        char lbl[200]; axLabelOf(el, lbl, sizeof(lbl));
        n0++; h0 += (int)strlen(lbl);
        if (!lbl[0] || !label || !label[0]) continue;
        if (!strstr(lbl, label)) continue;

        CGPoint ctr = CGPointZero;
        CFTypeRef cp = axCopy(el, (CFStringRef)(uintptr_t)2007);
        if (cp) { axPointGet(cp, &ctr); CFRelease(cp); }
        matches++;
        if (matches == 1) first = ctr;
        else if (extra < 4) { others[extra++] = ctr; }
    }
    if (arr) CFRelease(arr);

    if (matches == 0) {
        // 区分“界面里没这个词”和“这个 App 根本没有活跃树”，两者可处置方式不同
        const char *reason = (n0 > 0) ? "not-found" : "no-tree";
        SBLogSync("ACT fail reason=%s pid=%d n=%d label='%s'", reason, pid, n0, label);
        FILE *f = fopen(AX_ACT_FILE, "w");
        if (f) { fprintf(f, "{\"ok\":0,\"reason\":\"%s\",\"pid\":%d,\"count\":%d}\n", reason, pid, n0); fclose(f); }
        return;
    }
    if (matches > 1) {
        SBLogSync("ACT fail reason=multiple pid=%d label='%s' matches=%d", pid, label, matches);
        for (int i = 0; i < extra; i++)
            SBLogSync("ACT candidate center=%g,%g", others[i].x, others[i].y);
        FILE *f = fopen(AX_ACT_FILE, "w");
        if (f) {
            fprintf(f, "{\"ok\":0,\"reason\":\"multiple\",\"pid\":%d,\"matches\":%d,\"cands\":[", pid, matches);
            fprintf(f, "[%.1f,%.1f]", first.x, first.y);
            for (int i = 0; i < extra; i++) fprintf(f, ",[%.1f,%.1f]", others[i].x, others[i].y);
            fprintf(f, "]}\n");
            fclose(f);
        }
        return;
    }

    int tap = SBTouchTap(first.x, first.y);
    SBLogSync("ACT tap pid=%d label='%s' at=%g,%g rc=%d", pid, label, first.x, first.y, tap);
    usleep(1200000);

    int n1 = 0, h1 = 0;
    CFTypeRef arr2 = axCopy(app, (CFStringRef)(uintptr_t)3015);
    long n2 = (arr2 && CFGetTypeID(arr2) == CFArrayGetTypeID()) ? (long)CFArrayGetCount((CFArrayRef)arr2) : -1;
    for (long i = 0; i < n2; i++) {
        AXEl el = (AXEl)CFArrayGetValueAtIndex((CFArrayRef)arr2, i);
        if (!el) continue;
        char lbl[200]; axLabelOf(el, lbl, sizeof(lbl));
        n1++; h1 += (int)strlen(lbl);
    }
    if (arr2) CFRelease(arr2);

    int changed = (n0 != n1 || h0 != h1) ? 1 : 0;
    SBLogSync("ACT result pid=%d label='%s' tap=%d changed=%d before=%d/%d after=%d/%d",
              pid, label, tap, changed, n0, h0, n1, h1);

    FILE *f = fopen(AX_ACT_FILE, "w");
    if (f) {
        fprintf(f, "{\"ok\":%d,\"reason\":\"%s\",\"pid\":%d,\"label\":", changed ? 1 : 0, changed ? "confirmed" : "unconfirmed", pid);
        fputs("\"", f);
        for (const char *p = label; *p; p++) {
            if (*p == '"' || *p == '\\') { fputc('\\', f); fputc(*p, f); }
            else if ((unsigned char)*p >= 0x20) fputc(*p, f);
        }
        fputs("\"", f);
        fprintf(f, ",\"x\":%.1f,\"y\":%.1f,\"tap\":%d,\"before\":{\"n\":%d},\"after\":{\"n\":%d}}\n",
                first.x, first.y, tap, n0, n1);
        fclose(f);
    }
}

// ------------------------------------------------------------------ 阶段4：元素定位 DSL
// spec 用 & 串条件，全部满足才命中：label=子串 / traits=子串 / idx=N / region=x1,y1,x2,y2
// 例：label=无线&region=0,300,430,500　　traits=button&idx=2
typedef struct {
    char label[96]; int hasLabel;
    char traits[48]; int hasTraits;
    int idx;
    int hasRegion; float rx1, ry1, rx2, ry2;
    int pick;   // 0=默认(多条即报 multiple) 1=area(取面积最大) 2=first 3=last
    int hasSel, selIdx;   // 1.8.105：显式指定第 N 个命中（「第二个」用这个）
    int hasClick;         // 1.8.105：只要屏幕中部可点区域内的元素（「点第一个结果」用这个）
} AxQ;

typedef struct {
    int n0, h0, count;
    int idx[12];
    char lbl[12][120];
    char tr[12][64];
    CGRect fr[12];
    CGPoint ct[12];
} AxQRes;

static int axQParse(const char *spec, AxQ *q) {
    memset(q, 0, sizeof(*q));
    q->idx = -1;
    char buf[220];
    snprintf(buf, sizeof(buf), "%s", spec);

    char *p = buf;
    while (p && *p) {
        char *amp = strchr(p, '&');
        if (amp) *amp = 0;
        char *eq = strchr(p, '=');
        if (!eq) return 0;
        *eq = 0;
        char *k = p, *v = eq + 1;
        if (!strncmp(k, "label", 5)) { snprintf(q->label, sizeof(q->label), "%s", v); q->hasLabel = 1; }
        else if (!strncmp(k, "traits", 6)) { snprintf(q->traits, sizeof(q->traits), "%s", v); q->hasTraits = 1; }
        else if (!strncmp(k, "idx", 3)) q->idx = atoi(v);
        else if (!strncmp(k, "region", 6)) {
            q->hasRegion = 1;
            sscanf(v, "%f,%f,%f,%f", &q->rx1, &q->ry1, &q->rx2, &q->ry2);
        } else if (!strncmp(k, "pick", 4)) {
            if (!strcmp(v, "area")) q->pick = 1;
            else if (!strcmp(v, "first")) q->pick = 2;
            else if (!strcmp(v, "last")) q->pick = 3;
            else return 0;
        } else if (!strncmp(k, "sel", 3)) {
            q->hasSel = 1;
            q->selIdx = atoi(v);
        } else if (!strncmp(k, "clickable", 9)) {
            q->hasClick = 1;
        } else return 0;
        p = amp ? amp + 1 : NULL;
    }
    return 1;
}

static int axQMatch(const AxQ *q, int i, const char *lbl, const char *tr, CGPoint c) {
    // 1.8.105：文案匹配走 SBFuzzyContains —— 精确子串优先，失败再按同音/近音近似
    // （ASR 把「芝士奶盖四季春」听成「芝士奶盖四计春」也要能对上）
    if (q->hasLabel && !axCaseContains(lbl, q->label) && !SBFuzzyContains(lbl, q->label)) return 0;
    if (q->hasTraits && !axCaseContains(tr, q->traits)) return 0;
    if (q->idx >= 0 && i != q->idx) return 0;
    if (q->hasRegion && !(c.x >= q->rx1 && c.x <= q->rx2 && c.y >= q->ry1 && c.y <= q->ry2)) return 0;
    // 1.8.105：「点第一个结果」这类没有明确文案的指令，只要落在内容区中部的元素
    // （避开状态栏导航栏、避开底部 Siri/手势条），自上而下第一个就是用户看到的第一个
    if (q->hasClick && !(c.x > 12 && c.x < 418 && c.y > 110 && c.y < 830)) return 0;
    return 1;
}

static int axQCollect(AXEl app, const AxQ *q, AxQRes *r) {
    memset(r, 0, sizeof(*r));
    CFTypeRef arr = axCopy(app, (CFStringRef)(uintptr_t)3015);
    long n = (arr && CFGetTypeID(arr) == CFArrayGetTypeID()) ? (long)CFArrayGetCount((CFArrayRef)arr) : -1;

    for (long i = 0; i < n; i++) {
        AXEl el = (AXEl)CFArrayGetValueAtIndex((CFArrayRef)arr, i);
        if (!el) continue;
        // 1.8.105：子元素也压超时，失效元素立刻失败，不各等 6 秒
        if (g_axTimeout) g_axTimeout(el, 0.4f);
        char lbl[120]; axLabelOf(el, lbl, sizeof(lbl));
        r->n0++; r->h0 += (int)strlen(lbl);

        char tr[64] = { 0 };
        if (q->hasTraits) {
            CFTypeRef tv = axCopy(el, (CFStringRef)(uintptr_t)2041);
            if (tv) { axAnyTo(tr, sizeof(tr), tv); CFRelease(tv); }
        }
        CGPoint ct = CGPointZero;
        CFTypeRef cp = axCopy(el, (CFStringRef)(uintptr_t)2007);
        if (cp) { axPointGet(cp, &ct); CFRelease(cp); }

        if (!axQMatch(q, (int)i, lbl, tr, ct)) continue;
        if (r->count >= 12) continue;

        int k = r->count++;
        r->idx[k] = (int)i;
        snprintf(r->lbl[k], sizeof(r->lbl[k]), "%s", lbl);
        snprintf(r->tr[k], sizeof(r->tr[k]), "%s", tr);
        r->ct[k] = ct;
        CFTypeRef frv = axCopy(el, (CFStringRef)(uintptr_t)2057);
        if (frv) { axRectGet(frv, &r->fr[k]); CFRelease(frv); }
    }
    if (arr) CFRelease(arr);
    return r->count;
}

static int axQTargetPid(const char *target, char *comm, size_t cap) {
    int byPid = 1;
    for (const char *p = target; *p; p++) if (*p < '0' || *p > '9') { byPid = 0; break; }
    return byPid ? atoi(target) : axPidByQuery(target, comm, cap);
}

static void axQWriteItems(FILE *f, const AxQRes *r, int upto) {
    for (int k = 0; k < upto && k < r->count; k++) {
        char jl[300], jt[120];
        axEsc(jl, sizeof(jl), r->lbl[k]);
        axEsc(jt, sizeof(jt), r->tr[k]);
        fprintf(f, "%s{\"i\":%d,\"label\":\"%s\",\"traits\":\"%s\",\"frame\":[%.1f,%.1f,%.1f,%.1f],\"center\":[%.1f,%.1f]}",
                k ? "," : "", r->idx[k], jl, jt,
                r->fr[k].origin.x, r->fr[k].origin.y, r->fr[k].size.width, r->fr[k].size.height,
                r->ct[k].x, r->ct[k].y);
    }
}

// doTap=0：只查（findq）；doTap=1：唯一命中就点并自证（tapq）
static void axQuery(const char *target, const char *spec, int doTap) {
    AxQ q;
    const char *path = doTap ? AX_ACT_FILE : AX_QUERY_FILE;
    const char *mode = doTap ? "tapq" : "findq";

    if (!axQParse(spec, &q)) {
        SBLogSync("FQ fail reason=bad-spec '%s'", spec);
        FILE *f = fopen(path, "w");
        if (f) { fprintf(f, "{\"ok\":0,\"mode\":\"%s\",\"reason\":\"bad-spec\",\"spec\":\"%s\"}\n", mode, spec); fclose(f); }
        return;
    }

    char comm[64] = { 0 };
    // 1.8.119：target 一律走「纯数字 pid」或 axPidByQuery（sysctl 进程枚举 + p_comm 匹配）。
    // 不要在这里调 axFrontApp —— 它在设置这类 App 前台时会走 _accessibilityFrontMostApplication
    // 拖死 SpringBoard（1.8.119 实测：主屏 axFrontApp 失败快路径 425ms 返回，设置前台直接卡死）。
    int pid = axQTargetPid(target, comm, sizeof(comm));
    SBLogSync("FQ start mode=%s target=%s pid=%d spec='%s'", mode, target, pid, spec);
    if (pid <= 0) {
        SBLogSync("FQ fail reason=no-pid target=%s", target);
        FILE *f = fopen(path, "w");
        if (f) { fprintf(f, "{\"ok\":0,\"mode\":\"%s\",\"reason\":\"no-pid\",\"target\":\"%s\"}\n", mode, target); fclose(f); }
        return;
    }

    // 1.8.105：Siri 面板还在屏幕上时点击会打在面板上（实测 UI siri hidden=0 就往下走），
    // 点之前先等它收，最多 2.5 秒；超时记一笔但仍然点（交给上层判断）。
    if (doTap && SBSiriVisible()) {
        int w = 0;
        for (; w < 25 && SBSiriVisible(); w++) usleep(100000);
        SBLogSync("FQ wait panel gone=%d after=%dms", SBSiriVisible() ? 0 : 1, w * 100);
    }

    axActivate();
    AXEl app = axAppElement(pid);
    if (!app) {
        SBLogSync("FQ fail reason=no-element pid=%d", pid);
        FILE *f = fopen(path, "w");
        if (f) { fprintf(f, "{\"ok\":0,\"mode\":\"%s\",\"reason\":\"no-element\",\"pid\":%d}\n", mode, pid); fclose(f); }
        return;
    }

    // 1.8.105：tap 前先确认目标 App 真在前台。
    // 后台 App 的元素全部失效，逐个查询会各等 6 秒（41 个元素 = 4 分钟），
    // 这就是「点第一个没反应、随后整机卡住」的真因。前置判掉，一行日志就返回。
    if (doTap && !g_axSkipFrontCheck) {
        int rcs0[3] = { 0, 0, 0 };
        int onp = axOnScreenPid(rcs0);
        if (onp != pid) {
            SBLogSync("FQ fail reason=not-front pid=%d onscreen=%d rc=%d,%d,%d",
                      pid, onp, rcs0[0], rcs0[1], rcs0[2]);
            FILE *f = fopen(AX_ACT_FILE, "w");
            if (f) { fprintf(f, "{\"ok\":0,\"mode\":\"tapq\",\"reason\":\"not-front\",\"pid\":%d,\"onscreen\":%d,\"spec\":\"%s\"}\n", pid, onp, spec); fclose(f); }
            CFRelease(app);
            return;
        }
    }

    AxQRes r;
    axQCollect(app, &q, &r);
    SBLogSync("FQ collect pid=%d n=%d h=%d hits=%d", pid, r.n0, r.h0, r.count);
    for (int k = 0; k < r.count; k++)
        SBLogSync("FQ hit i=%d label='%s' traits='%s' center=%g,%g", r.idx[k], r.lbl[k], r.tr[k], r.ct[k].x, r.ct[k].y);

    if (!doTap) {
        FILE *f = fopen(AX_QUERY_FILE, "w");
        if (f) {
            fprintf(f, "{\"ok\":1,\"mode\":\"findq\",\"pid\":%d,\"spec\":\"%s\",\"total\":%d,\"count\":%d,\"items\":[",
                    pid, spec, r.n0, r.count);
            axQWriteItems(f, &r, r.count);
            fprintf(f, "]}\n");
            fclose(f);
        }
        CFRelease(app);
        return;
    }

    // tapq
    const char *reason = NULL;
    if (r.count == 0) reason = (r.n0 > 0) ? "not-found" : "no-tree";

    int rcs[3];
    if (!reason && !g_axSkipFrontCheck) {
        int onp = axOnScreenPid(rcs);
        if (onp != pid) reason = "not-front";
    }

    // 选点：sel=N 指定命中序号；pick=area 取 frame 面积最大，first/last 取首末，未指定则多条即 multiple（不猜）
    int sel = 0;
    if (!reason && r.count > 1 && q.hasSel) {
        sel = q.selIdx;
        if (sel < 0) sel = 0;
        if (sel >= r.count) sel = r.count - 1;
        SBLogSync("FQ pick sel=%d of %d label='%s'", sel, r.count, r.lbl[sel]);
    } else if (!reason && r.count > 1 && q.pick) {
        if (q.pick == 1) {
            float best = -1;
            for (int k = 0; k < r.count; k++) {
                float a = r.fr[k].size.width * r.fr[k].size.height;
                if (a > best) { best = a; sel = k; }
            }
        } else if (q.pick == 3) {
            sel = r.count - 1;
        }
        SBLogSync("FQ pick mode=%d sel=%d label='%s'", q.pick, sel, r.lbl[sel]);
    }
    if (!reason && r.count > 1 && !q.pick && !q.hasSel) reason = "multiple";

    if (reason) {
        SBLogSync("FQ fail reason=%s pid=%d spec='%s' hits=%d", reason, pid, spec, r.count);
        FILE *f = fopen(AX_ACT_FILE, "w");
        if (f) {
            fprintf(f, "{\"ok\":0,\"mode\":\"tapq\",\"reason\":\"%s\",\"pid\":%d,\"spec\":\"%s\",\"count\":%d,\"items\":[",
                    reason, pid, spec, r.count);
            axQWriteItems(f, &r, r.count);
            fprintf(f, "]}\n");
            fclose(f);
        }
        CFRelease(app);
        return;
    }

    CGPoint pt = r.ct[sel];
    // 1.8.105：优先走无障碍 AXPress（发给目标 App 自己处理），物理点击会被 Siri 面板挡住；
    // AXPress 不成功（元素不支持）再退回物理点。
    int axrc = -1;
    if (g_axAction) {
        CFTypeRef arrT = axCopy(app, (CFStringRef)(uintptr_t)3015);
        if (arrT && CFGetTypeID(arrT) == CFArrayGetTypeID() &&
            r.idx[sel] >= 0 && r.idx[sel] < CFArrayGetCount((CFArrayRef)arrT)) {
            AXEl hit = (AXEl)CFArrayGetValueAtIndex((CFArrayRef)arrT, r.idx[sel]);
            if (hit) axrc = g_axAction(hit, CFSTR("AXPress"));
        }
        if (arrT) CFRelease(arrT);
    }
    if (axrc == 0) {
        SBLogSync("FQ tap via AXPress pid=%d spec='%s' sel=%d at=%g,%g", pid, spec, sel, pt.x, pt.y);
    }
    int tap = (axrc == 0) ? 0 : SBTouchTap(pt.x, pt.y);
    SBLogSync("FQ tap pid=%d spec='%s' sel=%d at=%g,%g rc=%d ax=%d", pid, spec, sel, pt.x, pt.y, tap, axrc);
    usleep(1200000);

    int n1 = 0, h1 = 0;
    CFTypeRef arr2 = axCopy(app, (CFStringRef)(uintptr_t)3015);
    long n2 = (arr2 && CFGetTypeID(arr2) == CFArrayGetTypeID()) ? (long)CFArrayGetCount((CFArrayRef)arr2) : -1;
    for (long i = 0; i < n2; i++) {
        AXEl el = (AXEl)CFArrayGetValueAtIndex((CFArrayRef)arr2, i);
        if (!el) continue;
        char lbl[200]; axLabelOf(el, lbl, sizeof(lbl));
        n1++; h1 += (int)strlen(lbl);
    }
    if (arr2) CFRelease(arr2);

    int changed = (r.n0 != n1 || r.h0 != h1) ? 1 : 0;
    SBLogSync("FQ result pid=%d spec='%s' tap=%d changed=%d before=%d/%d after=%d/%d",
              pid, spec, tap, changed, r.n0, r.h0, n1, h1);

    FILE *f = fopen(AX_ACT_FILE, "w");
    if (f) {
        char js[240];
        axEsc(js, sizeof(js), spec);
        fprintf(f, "{\"ok\":%d,\"mode\":\"tapq\",\"reason\":\"%s\",\"pid\":%d,\"spec\":\"%s\",\"tap\":%d,\"x\":%.1f,\"y\":%.1f,\"before\":{\"n\":%d,\"h\":%d},\"after\":{\"n\":%d,\"h\":%d},\"items\":[",
                changed ? 1 : 0, changed ? "confirmed" : "unconfirmed", pid, js, tap, pt.x, pt.y, r.n0, r.h0, n1, h1);
        axQWriteItems(f, &r, sel + 1);
        fprintf(f, "]}\n");
        fclose(f);
    }
    CFRelease(app);
}

// ------------------------------------------------------------------ openapp：启动 + 5 秒确认（判据用“有没有界面树”，不用“是不是前台”）
static int axBundleForName(const char *q, char *out, size_t cap, const char **nameOut) {
    static const char *al[][3] = {
        { "设置", "Preferences", "com.apple.Preferences" },
        { "天气", "Weather", "com.apple.weather" },
        { "电话", "MobilePhone", "com.apple.mobilephone" },
        { "信息", "MobileSMS", "com.apple.MobileSMS" },
        { "相册", "MobileSlideShow", "com.apple.mobileslideshow" },
        { "时钟", "MobileTimer", "com.apple.mobiletimer" },
        { "相机", "Camera", "com.apple.camera" },
        { "日历", "MobileCal", "com.apple.mobilecal" },
        { "备忘录", "MobileNotes", "com.apple.mobilenotes" },
        { "地图", "Maps", "com.apple.Maps" },
        { "邮件", "MobileMail", "com.apple.mobilemail" },
        { "音乐", "Music", "com.apple.Music" },
        { "微信", "WeChat", "com.tencent.xin" },
        { "抖音", "Aweme", "com.ss.iphone.ugc.Aweme" },
        { "Safari", "MobileSafari", "com.apple.mobilesafari" }
    };
    for (size_t i = 0; i < sizeof(al) / sizeof(al[0]); i++) {
        if (!strcmp(q, al[i][0]) || !strcmp(q, al[i][2])) {
            snprintf(out, cap, "%s", al[i][2]);
            if (nameOut) *nameOut = al[i][1];
            return 1;
        }
    }
    if (strchr(q, '.')) { snprintf(out, cap, "%s", q); if (nameOut) *nameOut = NULL; return 1; }
    snprintf(out, cap, "%s", q);
    if (nameOut) *nameOut = q;
    return 0;
}

// 1.8.48：按中文名在「已装应用」里查 bundle。
// 以前 axBundleForName 只有 15 个硬编码入口，美团/红果这类名字会被当成 bundle 直接丢给系统，
// 结果就是 accepted=0、连打开都做不到。
static int axBundleFromInstalled(const char *q, char *out, size_t cap) {
    if (!q || !*q) return 0;
    Class lsw = objc_getClass("LSApplicationWorkspace");
    id ws = lsw ? ((id (*)(id, SEL))objc_msgSend)((id)lsw, sel_registerName("defaultWorkspace")) : nil;
    if (!ws) return 0;
    id list = nil;
    @try {
        if (((BOOL (*)(id, SEL, SEL))objc_msgSend)(ws, sel_registerName("respondsToSelector:"),
                                                   sel_registerName("allInstalledApplications"))) {
            list = ((id (*)(id, SEL))objc_msgSend)(ws, sel_registerName("allInstalledApplications"));
        }
    } @catch (NSException *e) { (void)e; list = nil; }
    if (!list) return 0;

    unsigned long n = ((unsigned long (*)(id, SEL))objc_msgSend)(list, sel_registerName("count"));
    for (unsigned long i = 0; i < n && i < 400; i++) {
        id app = ((id (*)(id, SEL, unsigned long))objc_msgSend)(list, sel_registerName("objectAtIndex:"), i);
        if (!app) continue;
        id bid = ((id (*)(id, SEL))objc_msgSend)(app, sel_registerName("bundleIdentifier"));
        char b[128];
        axCFStrTo(b, sizeof(b), (CFStringRef)bid);
        if (!b[0]) continue;

        char nm[128];
        nm[0] = 0;
        const char *nameSels[] = { "localizedName", "displayName", "itemName", NULL };
        for (int k = 0; nameSels[k] && !nm[0]; k++) {
            if (((BOOL (*)(id, SEL, SEL))objc_msgSend)(app, sel_registerName("respondsToSelector:"),
                                                       sel_registerName(nameSels[k]))) {
                id dn = ((id (*)(id, SEL))objc_msgSend)(app, sel_registerName(nameSels[k]));
                axCFStrTo(nm, sizeof(nm), (CFStringRef)dn);
            }
        }
        if (nm[0] && (!strcmp(nm, q) || !strcmp(b, q))) {
            snprintf(out, cap, "%s", b);
            SBLogSync("OPEN resolve name=%s bundle=%s", q, b);
            return 1;
        }
    }
    return 0;
}

// 1.8.49：把「名字 → bundle」的解析对外暴露，给执行层（含舞台）复用
int SBAxisBundleForName(const char *q, char *out, int cap) {
    if (!q || !*q || cap <= 0) return 0;
    char b[160];
    const char *nm = NULL;
    if (axBundleForName(q, b, sizeof b, &nm)) { snprintf(out, (size_t)cap, "%s", b); return 1; }
    if (q && !strchr(q, '.') && axBundleFromInstalled(q, out, (size_t)cap)) return 1;
    if (strchr(q, '.')) { snprintf(out, (size_t)cap, "%s", q); return 1; }
    return 0;
}

static void axOpenApp(const char *target) {
    char bundle[160] = { 0 };
    const char *procName = target;
    int known = axBundleForName(target, bundle, sizeof(bundle), &procName);
    if (!known && target && !strchr(target, '.')) {
        // 不在白名单里就按名字在已装应用里查 bundle（美团、红果这类靠这条）
        if (axBundleFromInstalled(target, bundle, sizeof bundle)) { known = 1; procName = target; }
    }
    if (!procName) procName = target;
    if (!known && !bundle[0]) snprintf(bundle, sizeof bundle, "%s", target);

    SBLogSync("OPEN start target=%s bundle=%s proc=%s", target, bundle, procName);

    Class lsw = objc_getClass("LSApplicationWorkspace");
    if (!lsw) { SBLogSync("OPEN fail reason=no-api"); return; }
    id ws = ((id (*)(id, SEL))objc_msgSend)((id)lsw, sel_registerName("defaultWorkspace"));
    if (!ws || !((BOOL (*)(id, SEL, SEL))objc_msgSend)(ws, sel_registerName("respondsToSelector:"),
                                                      sel_registerName("openApplicationWithBundleID:"))) {
        SBLogSync("OPEN fail reason=no-api (defaultWorkspace=%p)", ws);
        return;
    }

    id bid = SBStr(bundle);
    BOOL accepted = ((BOOL (*)(id, SEL, id))objc_msgSend)(ws, sel_registerName("openApplicationWithBundleID:"), bid);
    SBLogSync("OPEN request bundle=%s accepted=%d", bundle, accepted ? 1 : 0);

    FILE *f = fopen(AX_LAUNCH_FILE, "w");
    if (!accepted) {
        SBLogSync("OPEN fail reason=launch-rejected bundle=%s", bundle);
        if (f) { fprintf(f, "{\"ok\":0,\"reason\":\"launch-rejected\",\"bundle\":\"%s\"}\n", bundle); fclose(f); }
        return;
    }

    // 5 秒硬限：每秒判一次“这个 App 有没有界面树”（不判前台）
    int pid = 0, n = 0;
    int confirmed = 0;
    for (int i = 1; i <= 5; i++) {
        usleep(1000000);
        pid = axPidByQuery(procName, NULL, 0);
        if (pid <= 0) continue;
        AXEl app = axAppElement(pid);
        if (!app) continue;
        CFTypeRef arr = axCopy(app, (CFStringRef)(uintptr_t)3015);
        long cn = (arr && CFGetTypeID(arr) == CFArrayGetTypeID()) ? (long)CFArrayGetCount((CFArrayRef)arr) : -1;
        if (arr) CFRelease(arr);
        n = (int)cn;
        SBLogSync("OPEN poll t=%ds pid=%d n=%d", i, pid, n);
        if (cn > 0) { confirmed = 1; g_axTargetPid = pid; break; }
    }

    if (confirmed) {
        SBLogSync("OPEN result bundle=%s pid=%d state=launched-confirmed n=%d", bundle, pid, n);
        if (f) { fprintf(f, "{\"ok\":1,\"reason\":\"launched-confirmed\",\"bundle\":\"%s\",\"pid\":%d,\"count\":%d}\n", bundle, pid, n); fclose(f); }
    } else {
        SBLogSync("OPEN result bundle=%s pid=%d state=launched-unconfirmed n=%d", bundle, pid, n);
        if (f) { fprintf(f, "{\"ok\":0,\"reason\":\"launched-unconfirmed\",\"bundle\":\"%s\",\"pid\":%d,\"count\":%d}\n", bundle, pid, n); fclose(f); }
    }
}

// 三点命中探测：返回"现在屏幕上是哪个 App 的 pid"，0 表示主屏。rcOut 保留三次探测的 rc 供上层复核。
static int axHitProbePid(float x, float y, int *outPid);
static int axOnScreenPid(int rcOut[3]) {
    static const float pts[][2] = { { 215, 466 }, { 215, 720 }, { 215, 240 } };
    int np = (int)(sizeof(pts) / sizeof(pts[0]));
    int selfPid = (int)getpid();

    for (int i = 0; i < 3; i++) rcOut[i] = -999;

    for (int i = 0; i < np; i++) {
        int pid = 0;
        rcOut[i] = axHitProbePid(pts[i][0], pts[i][1], &pid);
        SBLogSync("WHR probe %.0f,%.0f rc=%d pid=%d", pts[i][0], pts[i][1], rcOut[i], pid);
        if (rcOut[i] == 0 && pid > 0 && pid != selfPid) return pid;
    }
    return 0;
}

// ------------------------------------------------------------------ whereami：只回答“现在有没有 App 在屏幕上”
// 一条真机事实：后台 App 的进程活着时，3015 依然有元素（设置退后台 n=13），
// 所以“有树”不能当作前台证据。可靠信号是 hit-test：App 在前时命中它的元素（rc=0 + pid），
// 主屏时所有点都 rc=-25204。故本命令用多点击中探测，全部落空才判 home。
static int axHitProbePid(float x, float y, int *outPid) {
    *outPid = 0;
    if (!g_axSysCreate || !g_axHitTest) return -1000;
    AXEl sw = NULL;
    @try { sw = g_axSysCreate(); } @catch (NSException *e) { (void)e; sw = NULL; }
    if (!sw) return -1001;
    if (g_axTimeout) g_axTimeout(sw, 0.4f);

    AXEl el = NULL;
    int rc = -999;
    @try { rc = g_axHitTest(sw, &el, x, y); } @catch (NSException *e) { (void)e; rc = -999; }
    if (rc == 0 && el) {
        int pid = 0;
        if (g_axGetPid) { @try { g_axGetPid(el, &pid); } @catch (NSException *e) { (void)e; pid = 0; } }
        *outPid = pid;
        CFRelease(el);
    } else if (el) {
        CFRelease(el);
    }
    CFRelease(sw);
    return rc;
}

static void axWhereAmI(void) {
    static const char *cands[] = { "设置", "天气", "电话", "信息", "相册", "时钟", "相机",
                                   "日历", "备忘录", "地图", "邮件", "音乐", "微信", "抖音", "Safari" };

    int rcOut[3];
    int pidHit = axOnScreenPid(rcOut);

    char appName[40] = { 0 };
    if (pidHit) {
        for (size_t i = 0; i < sizeof(cands) / sizeof(cands[0]); i++) {
            if (axPidByQuery(cands[i], NULL, 0) == pidHit) { snprintf(appName, sizeof(appName), "%s", cands[i]); break; }
        }
    }

    const char *state = pidHit ? "app" : "home";
    SBLogSync("WHR result state=%s pid=%d app=%s rc=%d,%d,%d", state, pidHit, appName, rcOut[0], rcOut[1], rcOut[2]);

    FILE *f = fopen(AX_WHERE_FILE, "w");
    if (f) {
        fprintf(f, "{\"ok\":1,\"mode\":\"whereami\",\"state\":\"%s\",\"pid\":%d,\"app\":\"%s\",\"rc\":[%d,%d,%d]}\n",
                state, pidHit, appName, rcOut[0], rcOut[1], rcOut[2]);
        fclose(f);
    }
}

// ------------------------------------------------------------------ flow：一条命令跑多步（open→where→act→shot）
// 语义：按行顺序执行，**任一步失败即停**，后续不再执行；结果汇总进 ax_flow.json。
static int axJsonStrOf(const char *path, const char *key, char *out, size_t cap) {
    out[0] = 0;
    FILE *f = fopen(path, "r");
    if (!f) return 0;
    char buf[1024];
    size_t n = fread(buf, 1, sizeof(buf) - 1, f);
    buf[n] = 0;
    fclose(f);
    char pat[48];
    snprintf(pat, sizeof(pat), "\"%s\":\"", key);
    char *p = strstr(buf, pat);
    if (!p) return 0;
    p += strlen(pat);
    size_t i = 0;
    while (*p && *p != '"' && i + 1 < cap) out[i++] = *p++;
    out[i] = 0;
    return 1;
}

static int axJsonIntOf(const char *path, const char *key) {
    FILE *f = fopen(path, "r");
    if (!f) return -1;
    char buf[1024];
    size_t n = fread(buf, 1, sizeof(buf) - 1, f);
    buf[n] = 0;
    fclose(f);
    char pat[48];
    snprintf(pat, sizeof(pat), "\"%s\":", key);
    char *p = strstr(buf, pat);
    if (!p) return -1;
    return atoi(p + strlen(pat));
}

static void axGoHome2(void);   // 定义在后，flow 步骤 home 要用

static void axFlow(void) {
    FILE *cf = fopen(AX_FLOW_CMD, "r");
    if (!cf) { SBLogSync("FLOW no-cmd %s", AX_FLOW_CMD); return; }

    FILE *of = fopen(AX_FLOW_FILE, "w");
    if (of) fputs("{\"steps\":[", of);

    char line[256];
    int i = 0, failed = 0, first = 1;

    while (i < 10 && fgets(line, sizeof(line), cf)) {
        char *s = line;
        while (*s == ' ' || *s == '\t') s++;
        size_t L = strlen(s);
        while (L && (s[L - 1] == '\n' || s[L - 1] == '\r' || s[L - 1] == ' ' || s[L - 1] == '\t')) s[--L] = 0;
        if (!*s || *s == '#') continue;
        i++;

        char reason[64] = { 0 };
        int pid = -1, ok = 1;

        if (!strcmp(s, "where")) {
            axWhereAmI();
            axJsonStrOf(AX_WHERE_FILE, "state", reason, sizeof(reason));
            pid = axJsonIntOf(AX_WHERE_FILE, "pid");
        } else if (!strcmp(s, "shot")) {
            int rc = SBScreenShotNow(0, 0, 0);
            snprintf(reason, sizeof(reason), "shot-rc%d", rc);
            ok = (rc == 0);
        } else if (!strncmp(s, "swipe ", 6)) {
            double sx1 = 0, sy1 = 0, sx2 = 0, sy2 = 0; int sms = 500;
            int n2 = sscanf(s + 6, "%lf %lf %lf %lf %d", &sx1, &sy1, &sx2, &sy2, &sms);
            if (n2 < 4) { ok = 0; snprintf(reason, sizeof(reason), "bad-swipe"); }
            else {
                int rc = SBTouchSwipe(sx1, sy1, sx2, sy2, sms > 0 ? sms : 500);
                snprintf(reason, sizeof(reason), "swipe-rc%d", rc);
                ok = (rc == 0);
                usleep(1200000);   // 等惯性停住，否则下一次触摸会被吃掉
            }
        } else if (!strcmp(s, "back")) {
            int rc = SBTouchSwipe(4, 480, 380, 480, 500);
            snprintf(reason, sizeof(reason), "back-rc%d", rc);
            ok = (rc == 0);
            usleep(700000);
        } else if (!strncmp(s, "tap ", 4)) {
            double tx = 0, ty = 0;
            if (sscanf(s + 4, "%lf %lf", &tx, &ty) != 2) { ok = 0; snprintf(reason, sizeof(reason), "bad-tap"); }
            else {
                int rc = SBTouchTap(tx, ty);
                snprintf(reason, sizeof(reason), "tap-rc%d", rc);
                ok = (rc == 0);
                usleep(400000);
            }
        } else if (!strcmp(s, "home")) {
            axGoHome2();
            usleep(900000);
            axWhereAmI();
            axJsonStrOf(AX_WHERE_FILE, "state", reason, sizeof(reason));
            ok = !strcmp(reason, "home");
        } else if (!strncmp(s, "sleep ", 6)) {
            int ms = atoi(s + 6);
            if (ms > 0 && ms <= 5000) usleep(ms * 1000);
            snprintf(reason, sizeof(reason), "slept");
        } else if (!strncmp(s, "open ", 5)) {
            axOpenApp(s + 5);
            axJsonStrOf(AX_LAUNCH_FILE, "reason", reason, sizeof(reason));
            pid = axJsonIntOf(AX_LAUNCH_FILE, "pid");
            ok = !strcmp(reason, "launched-confirmed");
            if (ok) {
                // 树起来了不等于到前台，再补一次屏幕上确认
                int rcs[3];
                int onp = axOnScreenPid(rcs);
                if (onp != pid) { ok = 0; snprintf(reason, sizeof(reason), "not-front"); }
            }
        } else if (!strncmp(s, "act ", 4)) {
            char tgt[64] = { 0 };
            int ti = 0;
            const char *r = s + 4;
            while (*r == ' ') r++;
            while (*r && *r != ' ' && ti < 63) tgt[ti++] = *r++;
            while (*r == ' ') r++;
            if (!tgt[0] || !*r) {
                ok = 0;
                snprintf(reason, sizeof(reason), "bad-act");
            } else {
                axAct(tgt, r);
                axJsonStrOf(AX_ACT_FILE, "reason", reason, sizeof(reason));
                pid = axJsonIntOf(AX_ACT_FILE, "pid");
                ok = !strcmp(reason, "confirmed");
            }
        } else {
            ok = 0;
            snprintf(reason, sizeof(reason), "bad-cmd");
        }

        SBLogSync("FLOW step %d cmd='%s' ok=%d reason=%s pid=%d", i, s, ok, reason, pid);
        if (of) {
            if (!first) fputs(",", of);
            first = 0;
            fprintf(of, "{\"i\":%d,\"cmd\":\"%s\",\"ok\":%d,\"reason\":\"%s\",\"pid\":%d}", i, s, ok, reason, pid);
        }
        if (!ok) { failed = 1; break; }
    }
    fclose(cf);

    if (of) {
        fprintf(of, "],\"ok\":%d,\"failed\":%d}\n", failed ? 0 : 1, failed);
        fclose(of);
    }
    SBLogSync("FLOW done ok=%d steps=%d", failed ? 0 : 1, i);
}

static void axListApps(void) {
    Class ctl = objc_getClass("SBApplicationController");
    if (!ctl) { SBLogSync("AX apps: no SBApplicationController"); return; }
    id inst = ((id (*)(id, SEL))objc_msgSend)((id)ctl, sel_registerName("sharedInstance"));
    if (!inst) { SBLogSync("AX apps: no sharedInstance"); return; }

    id list = NULL;
    @try {
        list = ((id (*)(id, SEL))objc_msgSend)(inst, sel_registerName("applications"));
        if (list && ((BOOL (*)(id, SEL, SEL))objc_msgSend)(list, sel_registerName("respondsToSelector:"), sel_registerName("allObjects"))) {
            list = ((id (*)(id, SEL))objc_msgSend)(list, sel_registerName("allObjects"));
        }
    } @catch (NSException *e) { (void)e; list = NULL; }

    if (!list) {
        // 1.8.37：SBApplicationController 在 SpringBoard 里常常拿不到 applications，
        // 退回 LSApplicationWorkspace（openapp 走的就是它，可用性已经验证过）
        Class lsw = objc_getClass("LSApplicationWorkspace");
        id ws = lsw ? ((id (*)(id, SEL))objc_msgSend)((id)lsw, sel_registerName("defaultWorkspace")) : nil;
        if (ws) {
            @try {
                if (((BOOL (*)(id, SEL, SEL))objc_msgSend)(ws, sel_registerName("respondsToSelector:"),
                                                           sel_registerName("allInstalledApplications"))) {
                    list = ((id (*)(id, SEL))objc_msgSend)(ws, sel_registerName("allInstalledApplications"));
                }
            } @catch (NSException *e) { (void)e; list = NULL; }
            SBLogSync("AX apps fallback lsw list=%d", list ? 1 : 0);
        }
    }
    if (!list) { SBLogSync("AX apps: list nil"); return; }

    unsigned long n = ((unsigned long (*)(id, SEL))objc_msgSend)(list, sel_registerName("count"));
    SBLogSync("AX apps n=%lu", n);

    // 落盘成 ax_apps.json，供 Siri 侧「打开任意 App」时按名字对 bundle
    FILE *f = fopen(AX_APPS_FILE, "w");
    if (f) fprintf(f, "{\"ok\":1,\"count\":%lu,\"apps\":[", n);

    int wrote = 0;
    for (unsigned long i = 0; i < n && i < 120; i++) {
        id app = ((id (*)(id, SEL, unsigned long))objc_msgSend)(list, sel_registerName("objectAtIndex:"), i);
        if (!app) continue;
        id bid = ((id (*)(id, SEL))objc_msgSend)(app, sel_registerName("bundleIdentifier"));
        char b[128];
        axCFStrTo(b, sizeof(b), (CFStringRef)bid);
        if (!b[0]) continue;

        char nm[128];
        nm[0] = 0;
        const char *nameSels[] = { "localizedName", "displayName", "itemName", NULL };
        for (int k = 0; nameSels[k] && !nm[0]; k++) {
            if (((BOOL (*)(id, SEL, SEL))objc_msgSend)(app, sel_registerName("respondsToSelector:"),
                                                       sel_registerName(nameSels[k]))) {
                id dn = ((id (*)(id, SEL))objc_msgSend)(app, sel_registerName(nameSels[k]));
                axCFStrTo(nm, sizeof(nm), (CFStringRef)dn);
            }
        }
        if (f) {
            char je[200], jn[200];
            axEsc(je, sizeof(je), b);
            axEsc(jn, sizeof(jn), nm);
            fprintf(f, "%s{\"name\":\"%s\",\"bundle\":\"%s\"}", wrote ? "," : "", jn, je);
            wrote++;
        }
    }
    if (f) { fprintf(f, "]}\n"); fflush(f); fclose(f); }
    SBLogSync("AX apps wrote=%d", wrote);
}

static void axState(void) {
    AXFront fr = { 0, "" };
    axFrontApp(&fr);
    SBLogSync("AX state active=%d client=%d queries=%d hits=%d fails=%d front=%d/%s thread=%d",
              g_axActive, g_axClientSet, g_axQueries, g_axHits, g_axFails,
              fr.pid, fr.bundle, g_axThreadUp);
    SBLogSync("AX state2 primed=%d uiClient=%p delegate=%p prime=%d vo=%d/%d hitctx=%d hitdisp=%d",
              g_axPrimed, g_axUIClient, g_axUIDelegate, g_axPrimeDisp ? 1 : 0,
              g_axVOConfirmed ? (g_axVOConfirmed() ? 1 : 0) : -1,
              g_axVOConfirm ? 1 : 0, g_axHitCtx ? 1 : 0, g_axHitDisp ? 1 : 0);
}

// objcs：只读枚举 objc 运行时（类名/选择子子串），用于在 dyld 缓存里找候选接口
static void axObjcScan(const char *clsSub, const char *selSub) {
    int n = objc_getClassList(NULL, 0);
    if (n <= 0) { SBLogSync("OC n=0"); return; }
    Class *list = (Class *)malloc(sizeof(Class) * (size_t)n);
    if (!list) { SBLogSync("OC malloc fail"); return; }
    n = objc_getClassList(list, n);

    FILE *f = fopen(AX_OBJC_FILE, "w");
    int outCls = 0;
    if (f) fprintf(f, "{\"mode\":\"objcs\",\"cls\":\"%s\",\"sel\":\"%s\",\"items\":[", clsSub, selSub);
    for (int i = 0; i < n && outCls < 24; i++) {
        const char *cn = class_getName(list[i]);
        if (!cn || cn[0] == '_') continue;
        if (!axCaseContains(cn, clsSub)) continue;
        unsigned mc = 0;
        Method *ms = class_copyMethodList(list[i], &mc);
        int wrote = 0;
        if (f) fprintf(f, "%s{\"cls\":\"%s\",\"sels\":[", outCls ? "," : "", cn);
        for (unsigned j = 0; j < mc && wrote < 16; j++) {
            const char *sn = sel_getName(method_getName(ms[j]));
            if (!sn) continue;
            if (selSub[0] && !axCaseContains(sn, selSub)) continue;
            if (f) fprintf(f, "%s\"%s\"", wrote ? "," : "", sn);
            wrote++;
        }
        if (ms) free(ms);
        // 类方法在元类里，单独扫一遍（+ 前缀）
        unsigned mcm = 0;
        Method *msm = class_copyMethodList(object_getClass((id)list[i]), &mcm);
        for (unsigned j = 0; j < mcm && wrote < 24; j++) {
            const char *sn = sel_getName(method_getName(msm[j]));
            if (!sn) continue;
            if (selSub[0] && !axCaseContains(sn, selSub)) continue;
            if (f) fprintf(f, "%s\"+%s\"", wrote ? "," : "", sn);
            wrote++;
        }
        if (msm) free(msm);
        if (f) fprintf(f, "]}");
        outCls++;
    }
    if (f) { fprintf(f, "],\"classes\":%d}", outCls); fclose(f); }
    free(list);
    SBLogSync("OC scan cls=%s sel=%s classes=%d", clsSub, selSub, outCls);
}

// home：在 SpringBoard 进程内直接触发"回主屏"，绕开底部手势（注入触摸被前台 App 滚动视图吃掉）
static void axGoHome(void) {
    Class c = objc_getClass("SBMainSwitcherControllerCoordinator");
    id inst = nil;
    if (c) {
        if ([(id)c respondsToSelector:@selector(sharedInstance)])
            inst = [(id)c performSelector:@selector(sharedInstance)];
        else if ([(id)c respondsToSelector:@selector(sharedInstanceIfExists)])
            inst = [(id)c performSelector:@selector(sharedInstanceIfExists)];
    }
    int has = (inst && [inst respondsToSelector:@selector(handleHomeButtonPress)]);
    SBLogSync("HOME coord cls=%p inst=%p handle=%d", c, inst, has);
    if (has) {
        [inst performSelectorOnMainThread:@selector(handleHomeButtonPress) withObject:nil waitUntilDone:NO];
        SBLogSync("HOME press dispatched to main");
        return;
    }
    Class u = objc_getClass("SBUIController");
    id ui = nil;
    if (u) {
        if ([(id)u respondsToSelector:@selector(sharedInstance)])
            ui = [(id)u performSelector:@selector(sharedInstance)];
        else if ([(id)u respondsToSelector:@selector(sharedInstanceIfExists)])
            ui = [(id)u performSelector:@selector(sharedInstanceIfExists)];
    }
    int has2 = (ui && [ui respondsToSelector:@selector(handleHomeButtonSinglePressUpForWindowScene:)]);
    SBLogSync("HOME ui cls=%p inst=%p singleUp=%d", u, ui, has2);
    if (has2) {
        id scene = nil;
        @try {
            id appCls = (id)objc_getClass("UIApplication");
            id app = [appCls performSelector:@selector(sharedApplication)];
            if (app && [app respondsToSelector:@selector(_mainWindowScene)])
                scene = [app performSelector:@selector(_mainWindowScene)];
        } @catch (id e) { scene = nil; }
        if (scene) {
            [ui performSelectorOnMainThread:@selector(handleHomeButtonSinglePressUpForWindowScene:) withObject:scene waitUntilDone:NO];
            SBLogSync("HOME singleUp dispatched scene=%p", scene);
            return;
        }
        SBLogSync("HOME no windowScene");
    }
}

// home2：走 SBUIController 的 handleHomeButtonSinglePressUpForWindowScene:
static void axGoHome2(void) {
    Class u = objc_getClass("SBUIController");
    id ui = nil;
    if (u) {
        if ([(id)u respondsToSelector:@selector(sharedInstance)])
            ui = [(id)u performSelector:@selector(sharedInstance)];
        else if ([(id)u respondsToSelector:@selector(sharedInstanceIfExists)])
            ui = [(id)u performSelector:@selector(sharedInstanceIfExists)];
    }
    if (!ui) { SBLogSync("HOME2 no SBUIController"); return; }
    id scene = nil;
    @try {
        id app = [(id)objc_getClass("UIApplication") performSelector:@selector(sharedApplication)];
        if (app && [app respondsToSelector:@selector(_mainWindowScene)])
            scene = [app performSelector:@selector(_mainWindowScene)];
        if (!scene) {
            id wins = [app performSelector:@selector(windows)];
            if (wins && [wins count] > 0) {
                id w = [wins objectAtIndex:0];
                if ([w respondsToSelector:@selector(windowScene)])
                    scene = [w performSelector:@selector(windowScene)];
            }
        }
    } @catch (id e) { scene = nil; }
    int has = [ui respondsToSelector:@selector(handleHomeButtonSinglePressUpForWindowScene:)];
    SBLogSync("HOME2 ui=%p scene=%p singleUp=%d", ui, scene, has);
    if (has && scene) {
        [ui performSelectorOnMainThread:@selector(handleHomeButtonSinglePressUpForWindowScene:)
                              withObject:scene waitUntilDone:NO];
        SBLogSync("HOME2 dispatched");
    }
}

// 1.8.140：设备自己"看"屏幕 —— 截图 + 本地 Vision OCR，全程不上云（agent=0）。
// AX 会给出视觉上看不到的坐标（视频页的 tab 栏、被弹窗遮住的元素），必须有一路"眼见为实"。
static void axOcrNow(void) {
    double W = 430, H = 932;
    Class sc = objc_getClass("UIScreen");
    if (sc) {
        id s = ((id (*)(id, SEL))objc_msgSend)((id)sc, sel_registerName("mainScreen"));
        SEL bnd = sel_registerName("bounds");
        if (s && [s respondsToSelector:bnd]) {
            CGRect b = ((CGRect (*)(id, SEL))objc_msgSend)(s, bnd);
            if (b.size.width > 10) { W = b.size.width; H = b.size.height; }
        }
    }
    int rc = SBScreenShotNow(0, 0, 0);
    SBLogSync("AXOCR shot rc=%d pt=%.0fx%.0f", rc, W, H);
    if (rc != 0) return;

    static char jb[96000];
    jb[0] = 0;
    int ok = SBAVisionOCR(AX_DIR_FB "/shot.jpg", (int)W, (int)H, 160, jb, (int)sizeof(jb));
    FILE *f = fopen(AX_OCR_FILE, "w");
    if (f) { fputs(jb, f); fclose(f); }
    SBLogSync("AXOCR done ok=%d len=%d", ok, (int)strlen(jb));
}


// ==================== 统一屏幕模型：AX ∩ OCR 交叉校验 ====================
// 规则在这里写死，不再散落到各个命令里：
//   both     两边都看到  → 视觉可见、可点；点 OCR 中心，但必须落在 AX 框内，否则退回 AX 框中心
//   stale    只有 AX、且该框位置 OCR 有别的字 → AX 报的是旧状态/被遮住的元素，vis=0，禁止点
//   axAlone  只有 AX、且该框位置 OCR 完全没有字 → 图标/图片按钮本来就没字，vis=1，可点，点 AX 框中心
//   ocrOnly  只有 OCR → AX 读不到（自绘控件、弹层、视频层），vis=1，可点，点 OCR 中心
// 配对判据：IoU≥0.20 且 文本相似≥0.50 ；或 文本相似≥0.90 且 中心距离<50pt
// ========================================================================

typedef struct {
    char t[128];
    char ot[96];             // 这个位置 OCR 读到的原文（含 AX 时另存，t 里可能是 AX 的长标题）
    double rx, ry, rw, rh;   // 元素框
    double tx, ty;           // 点哪里
    int src;                 // 1=AX 2=OCR 3=both
    int vis, tap;
    char why[16];
} UNode;

static UNode g_unodes[220];
static int  g_unodeN  = 0;
static int  g_uAxN = 0, g_uOcrN = 0, g_uBothN = 0, g_uAOnlyN = 0, g_uOOnlyN = 0, g_uStaleN = 0;

// 归一化按 UTF-8 码点走：全角→半角、去标点与空白、ASCII 小写。
// （早先按字节减 0xFEE0 是错的，全角「＋」消不掉，会让相似度卡在阈值下面。）
static int uPunct(unsigned cp) {
    if (cp < 0x80) {
        return strchr(":;,.!?()[]{}\"'/\\|-—_~`@#$%^&*+=", (int)cp) != NULL;
    }
    if (cp >= 0xFF01 && cp <= 0xFF5E) return 1;   // 全角标点整段丢弃（含＋（）【】等）
    if (cp == 0x3000 || cp == 0x3001 || cp == 0x3002 || cp == 0x00B7 || cp == 0x2022) return 1;
    if (cp == 0x2014 || cp == 0x2018 || cp == 0x2019 || cp == 0x201C || cp == 0x201D) return 1;
    if (cp == 0x2026 || cp == 0x3010 || cp == 0x3011 || cp == 0x300A || cp == 0x300B) return 1;
    if (cp == 0x300C || cp == 0x300D || cp == 0x3008 || cp == 0x3009 || cp == 0xFFE5) return 1;
    return 0;
}

static void uNorm(const char *in, char *out, int outSz) {
    int j = 0;
    if (!in) { out[0] = 0; return; }
    const unsigned char *p = (const unsigned char *)in;
    while (*p && j < outSz - 5) {
        unsigned cp = *p;
        int len = 1;
        if (cp >= 0xF0) { cp &= 0x07; len = 4; }
        else if (cp >= 0xE0) { cp &= 0x0F; len = 3; }
        else if (cp >= 0xC0) { cp &= 0x1F; len = 2; }
        for (int k = 1; k < len; k++) {
            if (!p[k]) { len = k; break; }
            cp = (cp << 6) | (p[k] & 0x3F);
        }
        p += len;

        if (cp == ' ' || cp == '\t' || cp == '\n' || cp == '\r') continue;
        if (cp >= 0xFF01 && cp <= 0xFF5E) cp -= 0xFEE0;   // 全角 ASCII → 半角
        if (uPunct(cp)) continue;
        if (cp >= 'A' && cp <= 'Z') cp += 32;

        if (cp < 0x80) { out[j++] = (char)cp; }
        else if (cp < 0x800) { out[j++] = (char)(0xC0 | (cp >> 6)); out[j++] = (char)(0x80 | (cp & 0x3F)); }
        else if (cp < 0x10000) {
            out[j++] = (char)(0xE0 | (cp >> 12));
            out[j++] = (char)(0x80 | ((cp >> 6) & 0x3F));
            out[j++] = (char)(0x80 | (cp & 0x3F));
        } else {
            out[j++] = (char)(0xF0 | (cp >> 18));
            out[j++] = (char)(0x80 | ((cp >> 12) & 0x3F));
            out[j++] = (char)(0x80 | ((cp >> 6) & 0x3F));
            out[j++] = (char)(0x80 | (cp & 0x3F));
        }
    }
    out[j] = 0;
}

static double uSim(const char *a0, const char *b0) {
    char a[200], b[200];
    uNorm(a0, a, sizeof a);
    uNorm(b0, b, sizeof b);
    int la = (int)strlen(a), lb = (int)strlen(b);
    if (!la || !lb) return 0;
    if (!strcmp(a, b)) return 1.0;
    if (strstr(a, b) || strstr(b, a)) return 0.8;
    // 「12.12 新店开业…」这类：价格角标拼在标题前，整串包含不成立但主体是同一个。
    // 去掉数字再比一次包含关系，命中给 0.75。
    {
        char a2[200], b2[200];
        int i2 = 0, j2 = 0;
        for (int i = 0; a[i] && i2 < 199; i++) if (a[i] < '0' || a[i] > '9') a2[i2++] = a[i];
        a2[i2] = 0;
        for (int i = 0; b[i] && j2 < 199; i++) if (b[i] < '0' || b[i] > '9') b2[j2++] = b[i];
        b2[j2] = 0;
        if (i2 >= 2 && j2 >= 2 && (strstr(a2, b2) || strstr(b2, a2))) return 0.75;
    }
    int cnt[256];
    memset(cnt, 0, sizeof cnt);
    for (int i = 0; i < la; i++) cnt[(unsigned char)a[i]]++;
    int hit = 0;
    for (int i = 0; i < lb; i++) {
        unsigned char ch = (unsigned char)b[i];
        if (cnt[ch] > 0) { cnt[ch]--; hit++; }
    }
    int mx = la > lb ? la : lb;
    return mx ? 0.55 * (double)hit / (double)mx : 0;
}

static double uIoU(double ax, double ay, double aw, double ah,
                   double bx, double by, double bw, double bh) {
    double x0 = ax > bx ? ax : bx, y0 = ay > by ? ay : by;
    double x1 = (ax + aw) < (bx + bw) ? (ax + aw) : (bx + bw);
    double y1 = (ay + ah) < (by + bh) ? (ay + ah) : (by + bh);
    if (x1 <= x0 || y1 <= y0) return 0;
    double inter = (x1 - x0) * (y1 - y0);
    double uni = aw * ah + bw * bh - inter;
    return uni > 0 ? inter / uni : 0;
}

// 交集占 a 自己的面积比：判断"这块地方其实盖着别的字"
static double uCover(double ax, double ay, double aw, double ah,
                     double bx, double by, double bw, double bh) {
    double x0 = ax > bx ? ax : bx, y0 = ay > by ? ay : by;
    double x1 = (ax + aw) < (bx + bw) ? (ax + aw) : (bx + bw);
    double y1 = (ay + ah) < (by + bh) ? (ay + ah) : (by + bh);
    if (x1 <= x0 || y1 <= y0) return 0;
    double area = aw * ah;
    if (area <= 0) return 0;
    return ((x1 - x0) * (y1 - y0)) / area;
}

// ---- 帧身份：每次判定都必须绑在"某一帧"上，否则你根本不知道看的是哪张 ----
// 以前只看文件内容，结果拉到的是上一次留下的旧图还当成现在（OCR 乱码那次就是这么误判的）。
// 现在截图后立刻把 (seq, mtime, size) 记下来，任何下游读数前先核对文件是不是还是这一帧。
static long g_frameSeq = 0;
static unsigned long long g_lastSig = 0;    // 最近一次建模用的那一帧的像素指纹

// 页面模型缓存：像素指纹一样就直接复用，省掉 OCR + 十几秒的 AX 扫描
static UNode g_cacheNodes[220];
static int  g_cacheN = 0;
static unsigned long long g_cacheSig = 0;
static long long g_cacheMs = 0;
static int  g_cacheOK = 0;
static int  g_cacheAx = 0, g_cacheOcr = 0, g_cacheBoth = 0, g_cacheAOnly = 0, g_cacheOOnly = 0, g_cacheStale = 0;
static long long g_frameMs = 0;      // 该帧文件 mtime（毫秒）
static long g_frameSize = 0;
static char g_frameTs[32] = "-";
static int g_frameOK = 0;

static long long axFileMs(const char *path, long *outSize) {
    struct stat st;
    if (stat(path, &st) != 0) { if (outSize) *outSize = -1; return -1; }
    if (outSize) *outSize = (long)st.st_size;
    return (long long)st.st_mtimespec.tv_sec * 1000LL + (long long)st.st_mtimespec.tv_nsec / 1000000LL;
}

static int axGrabFrame(void) {
    g_frameOK = 0;
    if (SBScreenShotNow(0, 0, 0) != 0) { SBLogSync("AXFRAME shot fail"); return 0; }
    long size = -1;
    long long ms = axFileMs(AX_DIR_FB "/shot.jpg", &size);
    if (ms < 0 || size <= 0) { SBLogSync("AXFRAME stat fail"); return 0; }
    g_frameSeq++;
    g_frameMs = ms;
    g_frameSize = size;
    time_t tt = (time_t)(ms / 1000);
    struct tm tmv;
    localtime_r(&tt, &tmv);
    snprintf(g_frameTs, sizeof g_frameTs, "%02d:%02d:%02d.%03d",
             tmv.tm_hour, tmv.tm_min, tmv.tm_sec, (int)(ms % 1000));
    g_frameOK = 1;
    return 1;
}

// 核对：文件还是不是我登记的那一帧（被别的命令重写/没写成都会判 0）
static int axFrameStillMine(void) {
    if (!g_frameOK) return 0;
    long size = -1;
    long long ms = axFileMs(AX_DIR_FB "/shot.jpg", &size);
    if (ms != g_frameMs || size != g_frameSize) return 0;
    return 1;
}

static long long axFrameAgeMs(void) {
    struct timeval tv;
    gettimeofday(&tv, NULL);
    long long now = (long long)tv.tv_sec * 1000LL + tv.tv_usec / 1000;
    if (g_frameMs <= 0) return -1;
    return now - g_frameMs;
}

// 动作追踪：一行一条，出问题直接看 ax_trace.log，不用翻几千行日志
static void axTrace(const char *line) {
    FILE *f = fopen(AX_TRACE_FILE, "a");
    if (!f) return;
    fputs(line, f);
    fputc('\n', f);
    fclose(f);
}

// 建模型：一次截图 + 一次 OCR + 一次 AX 采样，三份数据配成一张表
static void uBuild(double *outW, double *outH) {
    g_unodeN = 0;
    g_uAxN = g_uOcrN = g_uBothN = g_uAOnlyN = g_uOOnlyN = g_uStaleN = 0;

    double W = 430, H = 932;
    Class sc = objc_getClass("UIScreen");
    if (sc) {
        id s = ((id (*)(id, SEL))objc_msgSend)((id)sc, sel_registerName("mainScreen"));
        SEL bnd = sel_registerName("bounds");
        if (s && [s respondsToSelector:bnd]) {
            CGRect b = ((CGRect (*)(id, SEL))objc_msgSend)(s, bnd);
            if (b.size.width > 10) { W = b.size.width; H = b.size.height; }
        }
    }
    if (outW) *outW = W;
    if (outH) *outH = H;

    // 视觉真值：先登记这一帧的身份，再让 OCR 读它
    static char jb[96000];
    jb[0] = 0;
    if (axGrabFrame()) {
        SBAVisionOCR(AX_DIR_FB "/shot.jpg", (int)W, (int)H, 160, jb, (int)sizeof(jb));
    }
    int fresh0 = axFrameStillMine();

    // 页面没变（像素指纹一致）就不重扫：这一步把重复动作从 15s 降到 0.1s
    unsigned long long sig = SBAVisionSig(AX_DIR_FB "/shot.jpg");
    long long nowMs = axNowMs();
    if (g_cacheOK && sig && sig == g_cacheSig && (nowMs - g_cacheMs) < 30000 && axFrameStillMine()) {
        memcpy(g_unodes, g_cacheNodes, sizeof(UNode) * (size_t)g_cacheN);
        g_unodeN = g_cacheN;
        g_uAxN = g_cacheAx; g_uOcrN = g_cacheOcr; g_uBothN = g_cacheBoth;
        g_uAOnlyN = g_cacheAOnly; g_uOOnlyN = g_cacheOOnly; g_uStaleN = g_cacheStale;
        g_lastSig = sig;
        SBLogSync("AXSEE cache-hit sig=%08llx age=%lldms nodes=%d ax=%d ocr=%d",
                  sig, nowMs - g_cacheMs, g_cacheN, g_cacheAx, g_cacheOcr);
        return;
    }
    static AVItem oc[120];
    int no = SBAVisionLastItems(oc, 120);

    // 像素指纹对动画/时钟太敏感，整页往往"看起来变了"其实没变。
    // 用 OCR 当判据：同一批字、位置差得不多，就认为还是那一页，AX 那 15s 不重扫。
    if (g_cacheOK && (nowMs - g_cacheMs) < 30000) {
        int tot = 0, hit = 0;
        double shift = 0;
        for (int k = 0; k < g_cacheN; k++) {
            UNode *c = &g_cacheNodes[k];
            if (!(c->src & 2)) continue;   // 只拿有 OCR 文本的节点当锚
            tot++;
            int bi = -1;
            double bs = 0;
            const char *anchor = c->ot[0] ? c->ot : c->t;   // both 节点的 t 是 AX 长标题，比不得
            for (int i = 0; i < no; i++) {
                double s2 = uSim(anchor, oc[i].text);
                if (s2 < 0.85) continue;
                double dx = c->tx - oc[i].x, dy = c->ty - oc[i].y;
                if (dx * dx + dy * dy > 625) continue;   // 25pt 内才算同一个字
                if (s2 > bs) { bs = s2; bi = i; }
            }
            if (bi >= 0) {
                hit++;
                double dx = c->tx - oc[bi].x, dy = c->ty - oc[bi].y;
                shift += (dx < 0 ? -dx : dx) + (dy < 0 ? -dy : dy);
            }
        }
        double ratio = tot > 0 ? (double)hit / (double)tot : 0;
        double avgShift = hit > 0 ? shift / (double)hit : 1e9;
        if (tot >= 6 && ratio >= 0.80 && avgShift <= 10.0) {
            memcpy(g_unodes, g_cacheNodes, sizeof(UNode) * (size_t)g_cacheN);
            g_unodeN = g_cacheN;
            g_uAxN = g_cacheAx; g_uOcrN = g_cacheOcr; g_uBothN = g_cacheBoth;
            g_uAOnlyN = g_cacheAOnly; g_uOOnlyN = g_cacheOOnly; g_uStaleN = g_cacheStale;
            g_lastSig = sig;
            SBLogSync("AXSEE reuse=ocr sig=%08llx age=%lldms keep=%d/%d shift=%.1f nodes=%d ax=%d ocr=%d",
                      sig, nowMs - g_cacheMs, hit, tot, avgShift, g_cacheN, g_cacheAx, g_cacheOcr);
            return;
        }
        SBLogSync("AXSEE reuse-miss sig=%08llx age=%lldms keep=%d/%d shift=%.1f",
                  sig, nowMs - g_cacheMs, hit, tot, avgShift);
    }

    // 语义
    static AXItem ax[140];
    int na = axCollectItems(ax, 140, 18, NULL, NULL);
    g_uAxN = na;
    g_uOcrN = no;

    int fresh1 = axFrameStillMine();
    SBLogSync("AXFRAME seq=%ld ts=%s fresh=%d/%d age=%lldms ocr=%d ax=%d",
              g_frameSeq, g_frameTs, fresh0, fresh1, axFrameAgeMs(), no, na);

    int usedOCR[120];
    memset(usedOCR, 0, sizeof usedOCR);

    for (int i = 0; i < na && g_unodeN < 220; i++) {
        double ax0 = ax[i].x, ay0 = ax[i].y, aw = ax[i].w, ah = ax[i].h;
        int best = -1;
        double bestScore = 0, bestIou = 0, bestSim = 0;

        for (int k = 0; k < no; k++) {
            if (usedOCR[k]) continue;
            double iou = uIoU(ax0, ay0, aw, ah, oc[k].x - oc[k].w * 0.5, oc[k].y - oc[k].h * 0.5,
                              oc[k].w, oc[k].h);
            double sim = uSim(ax[i].label, oc[k].text);
            double dx = (ax0 + aw * 0.5) - oc[k].x, dy = (ay0 + ah * 0.5) - oc[k].y;
            double dist = sqrt(dx * dx + dy * dy);
            int okA = (iou >= 0.20 && sim >= 0.50);
            int okB = (sim >= 0.90 && dist < 50);
            if (!okA && !okB) continue;
            double score = sim * 2.0 + iou + 1.0;
            if (score > bestScore) { bestScore = score; best = k; bestIou = iou; bestSim = sim; }
        }

        UNode *n = &g_unodes[g_unodeN];
        memset(n, 0, sizeof *n);
        snprintf(n->t, sizeof n->t, "%s", ax[i].label);
        n->rx = ax0; n->ry = ay0; n->rw = aw; n->rh = ah;

        if (best >= 0) {
            usedOCR[best] = 1;
            double ox = oc[best].x - oc[best].w * 0.5, oy = oc[best].y - oc[best].h * 0.5;
            n->src = 3;
            n->vis = 1;
            n->tap = 1;
            snprintf(n->ot, sizeof n->ot, "%s", oc[best].text);
            snprintf(n->why, sizeof n->why, "both");
            n->tx = oc[best].x;
            n->ty = oc[best].y;
            if (n->tx < ax0 || n->tx > ax0 + aw || n->ty < ay0 || n->ty > ay0 + ah) {
                n->tx = ax0 + aw * 0.5;
                n->ty = ay0 + ah * 0.5;
                snprintf(n->why, sizeof n->why, "bothShift");
            }
            g_uBothN++;
        } else {
            // 只有 AX：这块位置上 OCR 有没有别的字？
            // 注意三种情况要分开：
            //   cov≥0.15 且 文字对得上（sim≥0.45）→ partial：AX 是长标题、OCR 只读到其中一行，东西是可见的
            //   cov≥0.15 且 文字对不上          → stale  ：屏幕上这里是别的内容，AX 报的是旧状态
            //   cov<0.15 或 只盖到 1 个字符的符号 → axAlone：图标按钮本来就没字
            double cov = 0, covSim = 0;
            char ocTxt[96];
            ocTxt[0] = 0;
            for (int k = 0; k < no; k++) {
                char nz[200];
                uNorm(oc[k].text, nz, sizeof nz);
                if (strlen(nz) < 2) continue;        // 「◎」「＋」这类符号不算"有字"
                double c = uCover(ax0, ay0, aw, ah, oc[k].x - oc[k].w * 0.5, oc[k].y - oc[k].h * 0.5,
                                  oc[k].w, oc[k].h);
                // 只认"这块位置被别的文字占住了"：OCR 框中心要落在 AX 框内，且 OCR 框大半在 AX 框里
                int inside = (oc[k].x >= ax0 && oc[k].x <= ax0 + aw && oc[k].y >= ay0 && oc[k].y <= ay0 + ah);
                double back = uCover(oc[k].x - oc[k].w * 0.5, oc[k].y - oc[k].h * 0.5, oc[k].w, oc[k].h,
                                     ax0, ay0, aw, ah);
                if (!inside || back < 0.60) continue;
                if (c < 0.15) continue;
                double sm = uSim(ax[i].label, oc[k].text);
                if (c > cov) { cov = c; covSim = sm; snprintf(ocTxt, sizeof ocTxt, "%s", oc[k].text); }
                if (sm >= 0.45) { covSim = sm; }
            }
            n->tx = ax0 + aw * 0.5;
            n->ty = ay0 + ah * 0.5;
            if (cov >= 0.50 && covSim < 0.45) {
                n->src = 1; n->vis = 0; n->tap = 0;
                snprintf(n->why, sizeof n->why, "stale");
                g_uStaleN++;
                SBLogSync("AXSEEstale '%s' @%.0f,%.0f vs ocr '%s' cov=%.2f sim=%.2f", ax[i].label, ax0, ay0, ocTxt, cov, covSim);
            } else if (cov >= 0.15) {
                n->src = 1; n->vis = 1; n->tap = 1;
                snprintf(n->why, sizeof n->why, "partial");
                g_uAOnlyN++;
            } else {
                n->src = 1; n->vis = 1; n->tap = 1;
                snprintf(n->why, sizeof n->why, "axAlone");
                g_uAOnlyN++;
            }
        }
        g_unodeN++;
    }

    for (int k = 0; k < no && g_unodeN < 220; k++) {
        if (usedOCR[k]) continue;
        if (oc[k].conf < 0.30f) continue;     // 没配对的低置信碎片不要，免得变成野节点
        char nz2[200];
        uNorm(oc[k].text, nz2, sizeof nz2);
        if (strlen(nz2) < 2) continue;       // 单个符号不单独立节点
        UNode *n = &g_unodes[g_unodeN];
        memset(n, 0, sizeof *n);
        snprintf(n->t, sizeof n->t, "%s", oc[k].text);
        snprintf(n->ot, sizeof n->ot, "%s", oc[k].text);
        n->rx = oc[k].x - oc[k].w * 0.5;
        n->ry = oc[k].y - oc[k].h * 0.5;
        n->rw = oc[k].w;
        n->rh = oc[k].h;
        n->tx = oc[k].x;
        n->ty = oc[k].y;
        n->src = 2; n->vis = 1; n->tap = 1;
        snprintf(n->why, sizeof n->why, "ocrOnly");
        g_uOOnlyN++;
        g_unodeN++;
    }

    // 存一份给下一次用（只在帧仍然有效时）
    g_lastSig = sig;
    if (axFrameStillMine()) {
        memcpy(g_cacheNodes, g_unodes, sizeof(UNode) * (size_t)g_unodeN);
        g_cacheN = g_unodeN;
        g_cacheSig = sig;
        g_cacheMs = axNowMs();
        g_cacheAx = g_uAxN; g_cacheOcr = g_uOcrN; g_cacheBoth = g_uBothN;
        g_cacheAOnly = g_uAOnlyN; g_cacheOOnly = g_uOOnlyN; g_cacheStale = g_uStaleN;
        g_cacheOK = 1;
    } else {
        g_cacheOK = 0;
    }
}

static void uEsc(const char *s, char *o, int sz) {
    int j = 0;
    if (!s) { o[0] = 0; return; }
    for (const unsigned char *p = (const unsigned char *)s; *p && j < sz - 8; p++) {
        if (*p == 0x22 || *p == 0x5C) o[j++] = 0x5C;
        if (*p < 0x20) { o[j++] = 0x20; continue; }
        o[j++] = (char)*p;
    }
    o[j] = 0;
}

static int uGrade(const char *want, const char *have) {
    char a[200], b[200];
    uNorm(want, a, sizeof a);
    uNorm(have, b, sizeof b);
    if (!a[0] || !b[0]) return 0;
    if (!strcmp(a, b)) return 3;
    if (!strncmp(b, a, strlen(a))) return 2;
    if (strstr(b, a)) return 1;
    return 0;
}


static void axSee(void) {
    double W = 430, H = 932;
    uBuild(&W, &H);

    static char buf[96000];
    int used = 0;
    used += snprintf(buf + used, sizeof buf - used,
        "{\"ok\":1,\"seq\":%ld,\"ts\":\"%s\",\"ageMs\":%lld,\"fresh\":%d,\"sig\":\"%08llx\","
        "\"w\":%.0f,\"h\":%.0f,\"ax\":%d,\"ocr\":%d,\"both\":%d,\"aOnly\":%d,\"oOnly\":%d,\"stale\":%d,\"nodes\":[",
        g_frameSeq, g_frameTs, axFrameAgeMs(), axFrameStillMine(), g_lastSig,
        W, H, g_uAxN, g_uOcrN, g_uBothN, g_uAOnlyN, g_uOOnlyN, g_uStaleN);
    char esc[260];
    for (int i = 0; i < g_unodeN; i++) {
        UNode *n = &g_unodes[i];
        esc[0] = 0;
        uEsc(n->t, esc, (int)sizeof esc);
        used += snprintf(buf + used, sizeof buf - used,
            "%s{\"t\":\"%s\",\"r\":[%.0f,%.0f,%.0f,%.0f],\"tap\":[%.0f,%.0f],"
            "\"src\":%d,\"vis\":%d,\"can\":%d,\"why\":\"%s\"}",
            i ? "," : "", esc, n->rx, n->ry, n->rw, n->rh, n->tx, n->ty,
            n->src, n->vis, n->tap, n->why);
    }
    used += snprintf(buf + used, sizeof buf - used, "]}");

    FILE *f = fopen(AX_SEE_FILE, "w");
    if (f) { fputs(buf, f); fclose(f); }
    SBLogSync("AXSEE ax=%d ocr=%d both=%d aOnly=%d oOnly=%d stale=%d nodes=%d",
              g_uAxN, g_uOcrN, g_uBothN, g_uAOnlyN, g_uOOnlyN, g_uStaleN, g_unodeN);
}


// ---- 快路径：OCR 定位 + 单点 AX 校验，不做全屏采样 ----
// 常规"点某个文案"不需要整页模型：OCR 给坐标（约 1s），
// 再在那一点做一次 AX 命中（约 50ms）确认框得住、拿到元素真框，然后点。
// 只有快路径找不到目标时才退回 uBuild 的全量模型。
static void uScreenSize(double *W, double *H) {
    double w = 430, h = 932;
    Class sc = objc_getClass("UIScreen");
    if (sc) {
        id s2 = ((id (*)(id, SEL))objc_msgSend)((id)sc, sel_registerName("mainScreen"));
        SEL bnd = sel_registerName("bounds");
        if (s2 && [s2 respondsToSelector:bnd]) {
            CGRect b = ((CGRect (*)(id, SEL))objc_msgSend)(s2, bnd);
            if (b.size.width > 10) { w = b.size.width; h = b.size.height; }
        }
    }
    if (W) *W = w;
    if (H) *H = h;
}

static int axTapFast(const char *want) {
    long long t0 = axNowMs();
    double W = 430, H = 932;
    uScreenSize(&W, &H);

    if (!axGrabFrame()) { SBLogSync("AXTF shot fail"); return 0; }
    static char jb[96000];
    jb[0] = 0;
    SBAVisionOCR(AX_DIR_FB "/shot.jpg", (int)W, (int)H, 160, jb, (int)sizeof(jb));
    if (!axFrameStillMine()) { SBLogSync("AXTF frame overwritten, abort"); return 0; }

    static AVItem oc[120];
    int no = SBAVisionLastItems(oc, 120);
    if (no <= 0) { SBLogSync("AXTF no-ocr"); return 0; }

    int best = -1, grade = 0;
    double area = 1e12;
    for (int i = 0; i < no; i++) {
        if (oc[i].conf < 0.25f) continue;
        int g = uGrade(want, oc[i].text);
        if (g <= 0) continue;
        double a = oc[i].w * oc[i].h;
        if (g > grade || (g == grade && a < area)) { best = i; grade = g; area = a; }
    }
    if (best < 0) { SBLogSync("AXTF miss '%s' (ocr n=%d)", want, no); return 0; }

    double tx = oc[best].x, ty = oc[best].y;
    double rx = oc[best].x - oc[best].w * 0.5, ry = oc[best].y - oc[best].h * 0.5;
    double rw = oc[best].w, rh = oc[best].h;

    // 单点 AX 校验：命中且框得住，就改用元素真框中心（更稳）；否则用 OCR 坐标
    int axOk = 0;
    char lbl[200];
    lbl[0] = 0;
    @try {
        int pid = 0;
        AXEl app = axTargetApp(&pid, NULL, 0);
        if (app) {
            AXEl el = axHitAt(app, tx, ty);
            if (el) {
                CGRect r = CGRectZero;
                if (axFrameOf(el, &r) && r.size.width > 2 && r.size.height > 2) {
                    axLabelOf(el, lbl, sizeof lbl);
                    if (tx >= r.origin.x - 2 && tx <= r.origin.x + r.size.width + 2 &&
                        ty >= r.origin.y - 2 && ty <= r.origin.y + r.size.height + 2) {
                        axOk = 1;
                        rx = r.origin.x; ry = r.origin.y; rw = r.size.width; rh = r.size.height;
                        tx = r.origin.x + r.size.width * 0.5;
                        ty = r.origin.y + r.size.height * 0.5;
                    }
                }
            }
        }
    } @catch (id e) {
        SBLogSync("AXTF hit threw");
    }

    unsigned long long fp0 = SBAVisionSig(AX_DIR_FB "/shot.jpg");
    char tsPre[32];
    snprintf(tsPre, sizeof tsPre, "%s", g_frameTs);

    int rc = SBTouchTap(tx, ty);
    usleep(700000);

    // 后置断言：重抓一帧比指纹，指纹没变说明这一下没生效
    unsigned long long fp1 = fp0;
    int changed = 0;
    if (axGrabFrame()) {
        fp1 = SBAVisionSig(AX_DIR_FB "/shot.jpg");
        changed = (fp1 != fp0) ? 1 : 0;
    }
    long long cost = axNowMs() - t0;

    SBLogSync("AXTF hit '%s' s=%d ax=%d lbl='%s' r=%.0f,%.0f,%.0f,%.0f tap=%.0f,%.0f rc=%d fp=%08llx->%08llx chg=%d cost=%lldms",
              oc[best].text, grade, axOk, lbl, rx, ry, rw, rh, tx, ty, rc, fp0, fp1, changed, cost);

    char line[512];
    snprintf(line, sizeof line,
        "%s tap2 '%s' fast=1 s=%d ax=%d r=%.0f,%.0f,%.0f,%.0f tap=%.0f,%.0f rc=%d fp=%08llx->%08llx chg=%d cost=%lldms",
        tsPre, want, grade, axOk, rx, ry, rw, rh, tx, ty, rc, fp0, fp1, changed, cost);
    axTrace(line);
    return 1;
}

static void axTap2(const char *want) {
    if (!want || !*want) { SBLogSync("AXT2 usage: tap2 <文本>"); return; }

    // 先走快路径（OCR + 单点校验）；找不到目标才退回全量模型
    if (axTapFast(want)) return;
    SBLogSync("AXT2 fast miss -> 全量模型");

    double W = 430, H = 932;
    uBuild(&W, &H);

    if (!axFrameStillMine()) {
        SBLogSync("AXT2 abort: 帧已被覆盖 seq=%ld ts=%s（重跑一次）", g_frameSeq, g_frameTs);
        return;
    }
    if (axFrameAgeMs() > 8000) {
        SBLogSync("AXT2 abort: 帧太旧 age=%lldms ts=%s（重跑一次）", axFrameAgeMs(), g_frameTs);
        return;
    }

    int best = -1, grade = 0;
    double area = 1e12;
    for (int i = 0; i < g_unodeN; i++) {
        UNode *n = &g_unodes[i];
        if (!n->vis || !n->tap) continue;
        int g = uGrade(want, n->t);
        if (g <= 0) continue;
        double a = n->rw * n->rh;
        if (g > grade || (g == grade && a < area)) { best = i; grade = g; area = a; }
    }
    if (best < 0) {
        SBLogSync("AXT2 miss '%s' (可见可点里没匹配；先看 ax_see.json)", want);
        return;
    }
    UNode *n = &g_unodes[best];
    int rc = SBTouchTap(n->tx, n->ty);
    SBLogSync("AXT2 hit '%s' s=%d src=%d why=%s r=%.0f,%.0f,%.0f,%.0f tap=%.0f,%.0f rc=%d",
              n->t, grade, n->src, n->why, n->rx, n->ry, n->rw, n->rh, n->tx, n->ty, rc);
    {
        char line[512];
        snprintf(line, sizeof line,
            "%s tap2 '%s' fast=0 s=%d src=%d why=%s r=%.0f,%.0f,%.0f,%.0f tap=%.0f,%.0f rc=%d fp=%08llx",
            g_frameTs, want, grade, n->src, n->why, n->rx, n->ry, n->rw, n->rh, n->tx, n->ty, rc, g_lastSig);
        axTrace(line);
    }
}


// ==================== 弹窗/浮层显式识别（附加能力，不动上面的判定）====================
// 两路证据合并，任一成立即判有面板：
//   ① 像素：中间一大块比四周亮 → 卡片式弹窗（"每日签到"这种）
//   ② 结构：中心区域出现 ≥3 个 ocrOnly 节点、凑成宽≥50%屏、面积≥10%屏的一团
//            → AX 对这块完全失明，典型是全屏浮层/视频层盖住
// 输出 ax_panel.json：present / sig / r / in / out / close / auto
static void axPanel(void) {
    double W = 430, H = 932;
    uBuild(&W, &H);                       // 顺带把 shot.jpg / OCR / AX 都准备好

    int px = 0, py = 0, pw = 0, ph = 0, inl = 0, outl = 0;
    int card = SBAVisionPanel(AX_DIR_FB "/shot.jpg", &px, &py, &pw, &ph, &inl, &outl);

    // 结构信号：ocrOnly 在中心聚成一团
    double cx0 = 1e9, cy0 = 1e9, cx1 = -1e9, cy1 = -1e9;
    int cnt = 0;
    for (int i = 0; i < g_unodeN; i++) {
        UNode *nd = &g_unodes[i];
        if (nd->src != 2) continue;
        if (nd->ty < 90 || nd->ty > H - 40) continue;
        cnt++;
        if (nd->rx < cx0) cx0 = nd->rx;
        if (nd->ry < cy0) cy0 = nd->ry;
        if (nd->rx + nd->rw > cx1) cx1 = nd->rx + nd->rw;
        if (nd->ry + nd->rh > cy1) cy1 = nd->ry + nd->rh;
    }
    // 结构信号要更严：面板必须"悬在中间"、四周留边，
    // 而且这块地方 AX 基本读不到东西（这才是浮层遮挡，不是普通页面内容）。
    int blind = 0;
    if (cnt >= 4 && cx1 > cx0) {
        double bw = cx1 - cx0, bh = cy1 - cy0;
        int marginOK = (cx0 >= 15 && cx1 <= W - 15 && cy0 >= 40 && cy1 <= H - 30);
        double area = bw * bh;
        int axInside = 0;
        for (int i = 0; i < g_unodeN; i++) {
            UNode *nd = &g_unodes[i];
            if (nd->src == 2) continue;
            if (nd->tx >= cx0 && nd->tx <= cx1 && nd->ty >= cy0 && nd->ty <= cy1) axInside++;
        }
        if (marginOK && axInside <= 2 && bw >= 0.45 * W && area >= 0.08 * W * H && area <= 0.65 * W * H) blind = 1;
        SBLogSync("AXPANEL blind-cand n=%d ax=%d margin=%d r=%.0f,%.0f,%.0f,%.0f",
                  cnt, axInside, marginOK, cx0, cy0, bw, bh);
    }

    int present = (card || blind) ? 1 : 0;
    double rx = 0, ry = 0, rw = 0, rh = 0;
    const char *sig = "none";
    if (card) { sig = blind ? "both" : "card"; rx = px; ry = py; rw = pw; rh = ph; }
    else if (blind) { sig = "blind"; rx = cx0; ry = cy0; rw = cx1 - cx0; rh = cy1 - cy0; }

    // 关闭按钮候选：面板右上角附近、文字长度 ≤3 的节点（× / 关闭 / 跳过 / 我知道了）
    double clx = 0, cly = 0;
    int autoPos = 1;
    if (present) {
        double tx = rx + rw, ty = ry;
        double bestD = 1e9;
        int bestRank = 9;
        for (int i = 0; i < g_unodeN; i++) {
            UNode *nd = &g_unodes[i];
            char nz[200];
            uNorm(nd->t, nz, sizeof nz);
            size_t ln = strlen(nz);
            if (ln < 1 || ln > 24) continue;
            double dx = nd->tx - tx, dy = nd->ty - ty;
            double d = sqrt(dx * dx + dy * dy);
            if (d > 90) continue;
            // 先认文案：关闭/跳过/知道了/取消/x，其次才按"离右上角最近"
            int rank = 2;
            if (strstr(nd->t, "关闭") || strstr(nd->t, "跳过") || strstr(nd->t, "知道了") ||
                strstr(nd->t, "取消") || strstr(nd->t, "不了") || strstr(nd->t, "忽略")) rank = 0;
            else if (ln <= 2) rank = 1;
            if (rank < bestRank || (rank == bestRank && d < bestD)) {
                bestRank = rank; bestD = d; clx = nd->tx; cly = nd->ty; autoPos = 0;
            }
        }
        if (autoPos) { clx = rx + rw - 14; cly = ry + 8; }
    }

    static char buf[4096];
    snprintf(buf, sizeof buf,
        "{\"ok\":1,\"seq\":%ld,\"ts\":\"%s\",\"ageMs\":%lld,\"fresh\":%d,"
        "\"present\":%d,\"sig\":\"%s\",\"r\":[%.0f,%.0f,%.0f,%.0f],"
        "\"in\":%d,\"out\":%d,\"card\":%d,\"blind\":%d,\"oOnly\":%d,"
        "\"close\":[%.0f,%.0f],\"auto\":%d}",
        g_frameSeq, g_frameTs, axFrameAgeMs(), axFrameStillMine(),
        present, sig, rx, ry, rw, rh, inl, outl, card, blind, cnt, clx, cly, autoPos);
    FILE *f = fopen(AX_PANEL_FILE, "w");
    if (f) { fputs(buf, f); fclose(f); }
    SBLogSync("AXPANEL seq=%ld ts=%s age=%lldms present=%d sig=%s r=%.0f,%.0f,%.0f,%.0f in=%d out=%d close=%.0f,%.0f auto=%d",
              g_frameSeq, g_frameTs, axFrameAgeMs(), present, sig, rx, ry, rw, rh,
              inl, outl, clx, cly, autoPos);
}

static int axHandleLine(char *line) {
    char *op = line;
    while (*op == ' ' || *op == '\t') op++;
    if (!*op) return 0;

    if (!strcmp(op, "state") || !strcmp(op, "info")) { axState(); return 1; }

    if (!strncmp(op, "tree", 4)) {
        int td = 3;
        sscanf(op + 4, "%d", &td);
        axTree(td);
        return 1;
    }

    if (!strncmp(op, "kids", 4)) {
        double kx = 0, ky = 0;
        if (sscanf(op + 4, "%lf %lf", &kx, &ky) == 2) axKidsProbe(kx, ky);
        else SBLogSync("AXK2 usage: kids X Y");
        return 1;
    }

    if (!strncmp(op, "swipe", 5)) {
        double x1 = 0, y1 = 0, x2 = 0, y2 = 0, ms = 300;
        int n = sscanf(op + 5, "%lf %lf %lf %lf %lf", &x1, &y1, &x2, &y2, &ms);
        if (n < 4) { SBLogSync("AXSW usage: swipe x1 y1 x2 y2 [ms]"); return 1; }
        int r = SBTouchSwipe(x1, y1, x2, y2, (int)ms);
        SBLogSync("AXSW %.0f,%.0f -> %.0f,%.0f ms=%.0f rc=%d", x1, y1, x2, y2, ms, r);
        return 1;
    }

    if (!strncmp(op, "strs", 4)) {
        double sx = 0, sy = 0;
        if (sscanf(op + 4, "%lf %lf", &sx, &sy) == 2) axStrScan(sx, sy);
        return 1;
    }

    if (!strncmp(op, "see", 3)) { axSee(); return 1; }

    if (!strncmp(op, "panel", 5)) { axPanel(); return 1; }

    if (!strncmp(op, "tap2", 4)) {
        char w2[160];
        w2[0] = 0;
        sscanf(op + 4, " %159[^\n]", w2);
        axTap2(w2);
        return 1;
    }

    if (!strncmp(op, "ocr", 3)) { axOcrNow(); return 1; }

    if (!strncmp(op, "shot", 4)) {
        int rc = SBScreenShotNow(0, 0, 0);
        SBLogSync("AXSHOT rc=%d", rc);
        return 1;
    }

    if (!strncmp(op, "sem", 3)) {
        double st = 20;
        sscanf(op + 3, "%lf", &st);
        axSemScan(st);
        return 1;
    }

    if (!strncmp(op, "rows", 4)) {
        double st = 22;
        sscanf(op + 4, "%lf", &st);
        axRowScan(st);
        return 1;
    }

    if (!strcmp(op, "frames")) { axFrameProbe(); return 1; }

    if (!strncmp(op, "grid", 4)) {
        int gc = 4, gr = 8;
        sscanf(op + 4, "%d %d", &gc, &gr);
        axGridScan(gc, gr, NULL, 0);
        return 1;
    }

    if (!strncmp(op, "taptext ", 8)) {
        const char *q = op + 8;
        while (*q == ' ') q++;
        axFindLabel(q, 1);
        return 1;
    }

    if (!strncmp(op, "keys", 4)) {
        double kx = 215.0, ky = 466.0;
        sscanf(op + 4, "%lf %lf", &kx, &ky);
        axKeysAt(1, kx, ky);
        return 1;
    }

    if (!strncmp(op, "idscan", 6)) {
        int from = 1990, to = 2110;
        double sx = 215.0, sy = 466.0;
        sscanf(op + 6, "%lf %lf %d %d", &sx, &sy, &from, &to);
        if (from < 1) from = 1;
        if (to > 4000 || to < from) to = from + 120;
        axIdScan(1, sx, sy, from, to);
        return 1;
    }

    // 1.8.120：手动重新 prime + 注册 AX 服务（改完代码先跑这一条）
    if (!strcmp(op, "axboot")) {
        axResolve();
        g_axPrimed = 0;
        dispatch_async(dispatch_get_main_queue(), ^{ axPrimeAndBootstrap(); });
        SBLogSync("AX boot scheduled");
        return 1;
    }

    if (!strcmp(op, "home")) { axGoHome(); return 1; }
    if (!strcmp(op, "home2")) { axGoHome2(); return 1; }

    if (!strcmp(op, "apps")) { axListApps(); return 1; }

    // 1.8.36：无 Siri 也能验证执行层 —— ax.cmd 里跑 `ui {"verb":"…",…}`，结果进日志
    if (!strncmp(op, "ui ", 3)) {
        char uout[1400];
        SBUiExec(op + 3, uout, (int)sizeof uout);
        SBLogSync("UITEST %s", uout);
        return 1;
    }

    if (!strcmp(op, "probe")) { axDlProbe(); return 1; }

    if (!strcmp(op, "sw")) { SBLogSync("AXS sw disabled（systemwide 查询实测卡死调用线程）"); return 1; }
    if (!strcmp(op, "num")) { axNumericProbe(); return 1; }
    if (!strcmp(op, "sym")) { axSymProbe(); return 1; }
    if (!strcmp(op, "dump")) { axDumpTree(); return 1; }

    if (!strcmp(op, "frontname")) {
        SBLogSync("AXN3 front-nic=%s", g_frontBundle[0] ? g_frontBundle : "(none)");
        return 1;
    }

    if (!strncmp(op, "matrix", 6)) {
        SBLogSync("AXM disabled (hangs SpringBoard watchdog on iOS 17)");
        return 1;
    }

    if (!strcmp(op, "symx")) { axSymScan(); return 1; }

    if (!strncmp(op, "objcs", 5)) {
        char clsSub[64] = { 0 }, selSub[64] = { 0 };
        const char *r2 = op + 5;
        while (*r2 == ' ') r2++;
        int ti2 = 0;
        while (*r2 && *r2 != ' ' && ti2 < 63) clsSub[ti2++] = *r2++;
        while (*r2 == ' ') r2++;
        ti2 = 0;
        while (*r2 && *r2 != ' ' && ti2 < 63) selSub[ti2++] = *r2++;
        if (!clsSub[0]) { SBLogSync("OC usage: objcs <类名子串> [选择子子串]"); return 1; }
        axObjcScan(clsSub, selSub);
        return 1;
    }

    if (!strncmp(op, "openapp ", 8)) {
        const char *t = op + 8;
        while (*t == ' ') t++;
        if (*t) axOpenApp(t);
        else SBLogSync("OPEN usage: openapp <名字或bundle>");
        return 1;
    }

    if (!strncmp(op, "findq ", 6) || !strncmp(op, "tapq ", 5)) {
        int isTap = !strncmp(op, "tapq ", 5);
        char target[128] = { 0 };
        const char *rest = op + (isTap ? 5 : 6);
        while (*rest == ' ') rest++;
        int ti = 0;
        while (*rest && *rest != ' ' && ti < 127) target[ti++] = *rest++;
        while (*rest == ' ') rest++;
        if (target[0] && rest[0]) axQuery(target, rest, isTap);
        else SBLogSync("FQ usage: %s <app名或pid> label=子串[&traits=..][&region=x1,y1,x2,y2][&idx=N]", isTap ? "tapq" : "findq");
        return 1;
    }

    if (!strncmp(op, "typefocus ", 10)) {
        // 1.8.129：typefocus <文字>，往当前焦点元素写值（不遍历、不查前台）
        const char *rest = op + 10;
        while (*rest == ' ') rest++;
        if (*rest) axTypeIntoFocus(rest);
        else SBLogSync("TYPE usage: typefocus <文字>");
        return 1;
    }

    if (!strncmp(op, "settext ", 8)) {
        // 1.8.102：settext <app名或pid> <要填的文字>
        char target[128] = { 0 };
        const char *rest = op + 8;
        while (*rest == ' ') rest++;
        int ti = 0;
        while (*rest && *rest != ' ' && ti < 127) target[ti++] = *rest++;
        while (*rest == ' ') rest++;
        if (target[0] && rest[0]) axSetText(target, rest);
        else SBLogSync("SETTEXT usage: settext <app名或pid> <文字>");
        return 1;
    }

    if (!strncmp(op, "actf ", 5)) {
        char target[128] = { 0 };
        const char *rest = op + 5;
        while (*rest == ' ') rest++;
        int ti = 0;
        while (*rest && *rest != ' ' && ti < 127) target[ti++] = *rest++;
        while (*rest == ' ') rest++;
        if (target[0] && rest[0]) {
            g_axSkipFrontCheck = 1;
            SBLogSync("ACT force: 跳过屏幕预检 target=%s", target);
            axAct(target, rest);
            g_axSkipFrontCheck = 0;
        } else {
            SBLogSync("ACT usage: actf <app名或pid> <文案>");
        }
        return 1;
    }

    if (!strncmp(op, "act ", 4)) {
        char target[128] = { 0 };
        const char *rest = op + 4;
        while (*rest == ' ') rest++;
        int ti = 0;
        while (*rest && *rest != ' ' && ti < 127) target[ti++] = *rest++;
        while (*rest == ' ') rest++;
        if (target[0] && rest[0]) axAct(target, rest);
        else SBLogSync("ACT usage: act <app名或pid> <文案>");
        return 1;
    }

    if (!strncmp(op, "hitpid", 6)) {
        float hx = 215.0f, hy = 466.0f;
        sscanf(op + 6, "%f %f", &hx, &hy);
        axHitPid(hx, hy);
        return 1;
    }

    if (!strcmp(op, "whereami") || !strcmp(op, "where")) { axWhereAmI(); return 1; }

    if (!strcmp(op, "flow")) { axFlow(); return 1; }

    if (!strncmp(op, "pidof", 5)) {
        const char *q = op + 5;
        while (*q == ' ') q++;
        axPidOf(q);
        return 1;
    }

    if (!strcmp(op, "count")) {
        SBLogSync("AXC2 disabled (blind pid scan blocks SpringBoard watchdog); use frontpid");
        return 1;
    }

    if (!strcmp(op, "frontpid")) {
        AXFront fr = { 0, "" };
        int rc = axFrontApp(&fr);
        SBLogSync("AXF frontpid rc=%d pid=%d bundle=%s", rc, fr.pid, fr.bundle[0] ? fr.bundle : "(unknown)");
        return 1;
    }

    if (!strcmp(op, "frontguess")) {
        // 屏幕中心命中：用“这个点上的元素属于谁”来替代所有前台判定
        axHitPid(215.0f, 466.0f);
        return 1;
    }

    if (!strcmp(op, "frontscan")) { SBLogSync("AXF2 frontscan disabled"); return 1; }

    if (!strcmp(op, "appstates")) { SBLogSync("AXF2 appstates disabled"); return 1; }

    if (!strcmp(op, "frontauto")) { SBLogSync("AXF2 frontauto disabled"); return 1; }

    if (!strcmp(op, "frontprobe")) { SBLogSync("AXF2 frontprobe disabled"); return 1; }

    if (!strncmp(op, "scrolldump", 10)) {
        int n = 3;
        sscanf(op + 10, "%d", &n);
        axScrollDump(n);
        return 1;
    }

    if (!strncmp(op, "find", 4)) {
        const char *p = op + 4; while (*p == ' ') p++;
        axFindLabel(p, 0);
        return 1;
    }

    if (!strncmp(op, "tapfind", 7)) {
        const char *p = op + 7; while (*p == ' ') p++;
        axFindLabel(p, 1);
        return 1;
    }

    if (!strncmp(op, "keys", 4)) {
        int idx = 1;
        sscanf(op + 4, "%d", &idx);
        axKeysProbe(idx);
        return 1;
    }

    if (!strncmp(op, "scan", 4)) {
        double a = 0, b = 0, c = 0;
        int cnt = sscanf(op + 4, "%lf %lf %lf", &a, &b, &c);
        int idx = (cnt >= 1) ? (int)a : 1;
        int lo = (cnt >= 3) ? (int)b : 2000;
        int hi = (cnt >= 3) ? (int)c : 2250;
        axScanIds(idx, lo, hi);
        return 1;
    }
    if (!strcmp(op, "attrs")) { axAttrsAt(0, 0, 0); return 1; }

    if (!strncmp(op, "attrsat", 7)) {
        double x = 0, y = 0;
        if (sscanf(op + 7, "%lf %lf", &x, &y) == 2) axAttrsAt(1, x, y);
        return 1;
    }

    if (!strcmp(op, "names")) { axNamesAt(0, 0, 0); return 1; }

    if (!strncmp(op, "namesat", 7)) {
        double x = 0, y = 0;
        if (sscanf(op + 7, "%lf %lf", &x, &y) == 2) axNamesAt(1, x, y);
        return 1;
    }

    if (!strncmp(op, "ap", 2)) {
        double p = 0;
        if (sscanf(op + 2, "%lf", &p) == 1 && p >= 0) {
            g_axTargetPid = (int)p;
            SBLogSync("AX target pid set %d", g_axTargetPid);
        }
        return 1;
    }

    if (!strcmp(op, "front")) {
        AXFront fr = { 0, "" };
        int rc = axFrontApp(&fr);
        SBLogSync("AX front rc=%d pid=%d bundle=%s", rc, fr.pid, fr.bundle[0] ? fr.bundle : "(unknown)");
        return 1;
    }

    if (!strncmp(op, "tapat", 5)) {
        double x = 0, y = 0;
        if (sscanf(op + 5, "%lf %lf", &x, &y) == 2) {
            AXElInfo a, b;
            axDoQuery(x, y, "tap", 1, &a, &b);
        }
        return 1;
    }

    if (!strncmp(op, "at", 2)) {
        double x = 0, y = 0;
        if (sscanf(op + 2, "%lf %lf", &x, &y) == 2) {
            AXElInfo a;
            axDoQuery(x, y, "at", 0, &a, NULL);
        }
        return 1;
    }

    return 0;
}

// 1.8.35：进程内同步执行一条 ax 命令（不走 ax.cmd 文件轮询）。
// Siri 侧执行层（SBExec.m）用它拿到即时结果；命令语义与命令文件完全一致。
int SBAxisExec(const char *cmd) {
    char buf[512];
    snprintf(buf, sizeof buf, "%s", cmd ? cmd : "");
    // 去掉尾部换行，axHandleLine 用 strcmp/strncmp 匹配
    char *p = buf + strlen(buf);
    while (p > buf && (p[-1] == '\n' || p[-1] == '\r')) *--p = 0;
    return axHandleLine(buf);
}

static void axPollOnce(void) {
    FILE *f = fopen(AX_CMD_FILE, "r");
    if (!f) return;

    char buf[256];
    int handled = 0;
    while (fgets(buf, sizeof(buf), f)) {
        char *p = strchr(buf, '\n');
        if (p) *p = 0;
        p = strchr(buf, '\r');
        if (p) *p = 0;
        char *s = buf;
        while (*s == ' ' || *s == '\t') s++;
        if (!*s) continue;
        axHandleLine(s);
        handled = 1;
        break;
    }
    fclose(f);
    if (handled) unlink(AX_CMD_FILE);
}

// 1.8.122：ax 线程实测会在某个 AX 调用里永久卡住（日志停在 state2 之后再无输出，
// ax.cmd 不再被消费）。改成：主线程轻量轮询 → 每条命令丢到独立线程执行，
// 单条命令卡死也不会拖死命令通道。
typedef struct { char *line; } AXCmdJob;
static volatile int g_axBusy = 0;

static void *axCmdJobThread(void *arg) {
    AXCmdJob *j = (AXCmdJob *)arg;
    SBLogSync("AX cmd start: %.40s", j->line);
    axHandleLine(j->line);
    SBLogSync("AX cmd done: %.40s", j->line);
    free(j->line);
    free(j);
    g_axBusy = 0;
    return NULL;
}

static void axPollOnceDetached(void) {
    static int tick = 0;
    static int fopenFail = 0;
    tick++;
    if (tick == 1) SBLogSync("AX poll first tick");
    if ((tick % 20) == 0) SBLogSync("AX poll tick=%d fopenFail=%d busy=%d", tick, fopenFail, g_axBusy);
    if (g_axBusy) return;

    const char *cand[2] = { AX_CMD_FILE, AX_CMD_FALLBACK };
    FILE *f = NULL;
    const char *used = NULL;
    for (int i = 0; i < 2 && !f; i++) {
        f = fopen(cand[i], "r");
        if (f) used = cand[i];
    }
    if (!f) {
        if (fopenFail == 0) SBLogSync("AX poll fopen FAIL errno=%d (%s) 两条路径都打不开", errno, strerror(errno));
        fopenFail++;
        return;
    }
    if (fopenFail != -1) { SBLogSync("AX poll fopen OK via %s", used); fopenFail = -1; }

    char buf[256];
    char *copy = NULL;
    while (fgets(buf, sizeof(buf), f)) {
        char *p = strchr(buf, '\n');
        if (p) *p = 0;
        p = strchr(buf, '\r');
        if (p) *p = 0;
        char *s = buf;
        while (*s == ' ' || *s == '\t') s++;
        if (!*s) continue;
        copy = strdup(s);
        break;
    }
    fclose(f);

    if (copy) {
        AXCmdJob *j = (AXCmdJob *)calloc(1, sizeof(AXCmdJob));
        if (!j) { free(copy); return; }
        j->line = copy;
        g_axBusy = 1;
        pthread_t t;
        if (pthread_create(&t, NULL, axCmdJobThread, j) == 0) pthread_detach(t);
        else { g_axBusy = 0; free(copy); free(j); return; }
    }
    if (unlink(used) != 0) { FILE *c = fopen(used, "w"); if (c) fclose(c); }
}

static dispatch_source_t g_axTimer;
static void axStartTimer(void) {
    if (g_axTimer) return;
    // 命令目录必须存在，否则整条通道静默失效。
    // RootHide 每次重新越狱都会换 .jbroot 名字，以前写死的 App 容器路径
    // 重启后会指到别处（日志"凭空消失"就是这么来的），所以固定到 /var/mobile/Documents 下。
    mkdir("/var/mobile/Documents", 0755);
    mkdir("/var/mobile/Documents/SiriBridge", 0755);
    mkdir("/var/mobile/Documents/SiriBridge/io", 0755);
    {
        struct stat st;
        int ok = (stat(AX_DIR_FB, &st) == 0 && S_ISDIR(st.st_mode)) ? 1 : 0;
        SBLogSync("AX dir=%s ready=%d", AX_DIR_FB, ok);
        if (!ok) { SBLogSync("AX dir missing -> 命令通道不启动"); return; }
    }
    g_axTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    if (!g_axTimer) { SBLogSync("AX timer create FAIL"); return; }
    dispatch_source_set_timer(g_axTimer, dispatch_time(DISPATCH_TIME_NOW, 500 * NSEC_PER_MSEC),
                              500 * NSEC_PER_MSEC, 200 * NSEC_PER_MSEC);
    dispatch_source_set_event_handler(g_axTimer, ^{
        axPollOnceDetached();
    });
    dispatch_resume(g_axTimer);
    SBLogSync("AX timer started");
}

static void *axThreadMain(void *arg) {
    (void)arg;
    axMarker("thread-enter");
    axResolve();

    int tick = 0;
    while (1) {
        tick++;
        pthread_testcancel();
        if ((tick % 10) == 0) axPollOnce();
        usleep(30000);
    }
    return NULL;
}

void SBAxisBoot(void) {    axMarker("boot-enter");
    SBLogSync("AX boot enter");
    if (g_axThreadUp) { SBLogSync("AX boot skip (already)"); return; }
    axSetupFrontNotifications();    if (pthread_create(&g_axThread, NULL, axThreadMain, NULL) != 0) {
        axMarker("thread-fail");
        SBLogSync("AX boot thread fail");
        return;
    }
    g_axThreadUp = 1;
    axStartTimer();
    axMarker("thread-spawned");
}

const char *SBAxisStatus(void) {
    static char s[220];
    snprintf(s, sizeof(s), "active=%d client=%d q=%d hit=%d fail=%d",
             g_axActive, g_axClientSet, g_axQueries, g_axHits, g_axFails);
    return s;
}
