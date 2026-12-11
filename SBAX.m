// SBAX.m — 1.7.6
// 用 AXUIElement（辅助功能通道）做跨进程"看控件 / 点控件"。
// 本轮按 witchan/ios-mcp 的实测实现补齐七处：
//   1. AccessibilityUI.framework + AXUIClient(VoiceOver) 注册，真正把 AX 服务叫起来
//   2. _AXDevicePrimeDisplayManager() / _AXSApplicationAccessibilitySetEnabled() / _AXSVoiceOverTouchSetUsageConfirmed()
//   3. __AXSetRequestingClient(2) 每次查询前都调，不是只在 BOOT 调一次
//   4. _AXAddAssociatedPid 双向 + displayType 1/0 两轮
//   5. AXUIElementCopyElementAtPosition 的 iOS ABI：出参在第二个位置（x1），浮点在 d0/d1
//   6. 属性名走 XCTest 私有命名空间 kAXXCAttribute*，缺失时回退 AXChildren/AXFrame 等
//   7. 前台 App 走 AXFrontBoardUtils 的 AXFrontBoardFocusedAppPID，回退 SpringBoard._accessibilityFrontMostApplication
//
// 注意：本 dylib 在 RootHide 下 ObjC 字面量（@"…"/@[]/@{}）fixup 不生效，
//       全部改用 objc_getClass + SBStr/SBArr1/SBDict2 + sel_registerName。

#import "SiriBridge.h"
#import <sys/sysctl.h>
#import <dlfcn.h>
#import <pthread.h>
#import <string.h>
#import <errno.h>
#import <unistd.h>
#import <UIKit/UIKit.h>

typedef CFTypeRef AXEl;
typedef int AXErr;

// ---------------- 句柄与符号 ----------------
static void *g_libAX = NULL;      // Accessibility.framework / libAccessibility.dylib
static void *g_libUtil = NULL;    // AccessibilityUtilities.framework
static void *g_libAXUI = NULL;    // AccessibilityUI.framework
static void *g_libFB = NULL;      // AXFrontBoardUtils.framework

static AXEl (*FApp)(int);
static AXEl (*FAppPriv)(int);
static AXEl (*FSysWide)(void);
static AXErr (*FCopy)(AXEl, CFStringRef, CFTypeRef *);
static AXErr (*FCopyMulti)(AXEl, CFArrayRef, uint64_t, CFArrayRef *);
static AXErr (*FAct)(AXEl, CFStringRef);
static AXErr (*FAt)(AXEl, AXEl *, float, float);            // iOS ABI
static AXErr (*FAtCtx)(AXEl, unsigned, AXEl *, int, float, float);
static AXErr (*FAtDisp)(AXEl, unsigned, AXEl *, int, float, float);
static AXErr (*FTimeout)(AXEl, float);
static AXErr (*FGetPid)(AXEl, int *);
static void (*FAssoc)(int, int, int);
static bool (*FIsAssoc)(int);
static bool (*FIsAssocDT)(int, int);
static void (*FSetClient)(unsigned);
static BOOL (*FAXEnabled)(void);
static void (*FAXSet)(BOOL);
static BOOL (*FVOConfirmed)(void);
static void (*FVOConfirm)(BOOL);
static void (*FPrimeDisplay)(void);
static int (*FFBFrontPid)(void);
static bool (*FValueGet)(CFTypeRef, int, void *);
static CFTypeID (*FValueTypeID)(void);

static int g_axState = 0;         // 0 未探测 / 1 可用 / -1 不可用
static int g_axPrimed = 0;        // 1 = 已 prime + 已注册 AXUIClient

// ---------------- 属性名 ----------------
static CFStringRef gKChildren;
static CFStringRef gKChildrenPlain;
static CFStringRef gKLabel;
static CFStringRef gKValue;
static CFStringRef gKIdent;
static CFStringRef gKFrame;
static CFStringRef gKTraits;
static CFStringRef gKVisible;
static CFStringRef gKRole;
static CFStringRef gKTitle;
static CFStringRef gKCtxId;

static CFStringRef AXK(const char *c) {
    return CFStringCreateWithCString(NULL, c, kCFStringEncodingUTF8);
}

// 先找 XCTest 的 kAXXC* 全局变量，找不到用字面量兜底
static CFStringRef AXNamed(void *h, const char *sym, const char *lit) {
    if (h) {
        CFStringRef *p = (CFStringRef *)dlsym(h, sym);
        if (p && *p) return (CFStringRef)CFRetain(*p);
    }
    return AXK(lit);
}

static void AXLoadNames(void) {
    if (gKChildren) return;
    void *h = g_libAX ? g_libAX : RTLD_DEFAULT;
    gKChildren      = AXNamed(h, "kAXXCAttributeChildren", "AXChildren");
    gKChildrenPlain = AXK("AXChildren");
    gKLabel         = AXNamed(h, "kAXXCAttributeLabel", "AXLabel");
    gKValue         = AXNamed(h, "kAXXCAttributeValue", "AXValue");
    gKIdent         = AXNamed(h, "kAXXCAttributeIdentifier", "AXIdentifier");
    gKFrame         = AXNamed(h, "kAXXCAttributeFrame", "AXFrame");
    gKTraits        = AXNamed(h, "kAXXCAttributeTraits", "AXTraits");
    gKVisible       = AXNamed(h, "kAXXCAttributeIsVisible", "AXIsVisible");
    gKRole          = AXNamed(h, "kAXXCAttributeElementType", "AXRole");
    gKTitle         = AXNamed(h, "kAXXCAttributeTitle", "AXTitle");
    gKCtxId         = AXNamed(h, "kAXXCAttributeWindowContextId", "AXWindowContextId");
}

// ---------------- 符号解析 ----------------
static void *AXDlFirst(const char **paths) {
    for (int i = 0; paths[i]; i++) {
        void *h = dlopen(paths[i], RTLD_NOW | RTLD_GLOBAL);
        if (h) { SBLog("AX dl ok %s", paths[i]); return h; }
        SBLog("AX dl fail %s", paths[i]);
    }
    return NULL;
}

static int SBAXReady(void) {
    if (g_axState) return g_axState > 0;
    g_axState = -1;

    static const char *axPaths[] = {
        "/System/Library/Frameworks/Accessibility.framework/Accessibility",
        "/usr/lib/libAccessibility.dylib",
        "/System/Library/PrivateFrameworks/AXRuntime.framework/AXRuntime",
        NULL
    };
    static const char *utilPaths[] = {
        "/System/Library/PrivateFrameworks/AccessibilityUtilities.framework/AccessibilityUtilities",
        NULL
    };
    g_libAX = AXDlFirst(axPaths);
    g_libUtil = AXDlFirst(utilPaths);

    void *h = g_libAX ? g_libAX : RTLD_DEFAULT;
    void *hu = g_libUtil ? g_libUtil : RTLD_DEFAULT;

    FApp   = (AXEl (*)(int))dlsym(h, "AXUIElementCreateApplication");
    FAppPriv = (AXEl (*)(int))dlsym(h, "_AXUIElementCreateAppElementWithPid");
    FSysWide = (AXEl (*)(void))dlsym(h, "AXUIElementCreateSystemWide");
    FCopy  = (AXErr (*)(AXEl, CFStringRef, CFTypeRef *))dlsym(h, "AXUIElementCopyAttributeValue");
    FCopyMulti = (AXErr (*)(AXEl, CFArrayRef, uint64_t, CFArrayRef *))dlsym(h, "AXUIElementCopyMultipleAttributeValues");
    FAct   = (AXErr (*)(AXEl, CFStringRef))dlsym(h, "AXUIElementPerformAction");
    FAt    = (AXErr (*)(AXEl, AXEl *, float, float))dlsym(h, "AXUIElementCopyElementAtPosition");
    FAtCtx = (AXErr (*)(AXEl, unsigned, AXEl *, int, float, float))dlsym(h, "AXUIElementCopyElementUsingContextIdAtPosition");
    FAtDisp= (AXErr (*)(AXEl, unsigned, AXEl *, int, float, float))dlsym(h, "AXUIElementCopyElementUsingDisplayIdAtPosition");
    FTimeout = (AXErr (*)(AXEl, float))dlsym(h, "AXUIElementSetMessagingTimeout");
    FGetPid = (AXErr (*)(AXEl, int *))dlsym(h, "AXUIElementGetPid");
    FAssoc  = (void (*)(int, int, int))dlsym(h, "_AXAddAssociatedPid");
    FIsAssoc= (bool (*)(int))dlsym(h, "_AXIsPidAssociated");
    FIsAssocDT = (bool (*)(int, int))dlsym(h, "_AXIsPidAssociatedWithDisplayType");
    FSetClient = (void (*)(unsigned))dlsym(h, "__AXSetRequestingClient");
    FAXEnabled = (BOOL (*)(void))dlsym(h, "_AXSApplicationAccessibilityEnabled");
    if (!FAXEnabled) FAXEnabled = (BOOL (*)(void))dlsym(h, "__AXSApplicationAccessibilityEnabled");
    FAXSet = (void (*)(BOOL))dlsym(h, "_AXSApplicationAccessibilitySetEnabled");
    if (!FAXSet) FAXSet = (void (*)(BOOL))dlsym(h, "__AXSApplicationAccessibilitySetEnabled");
    FVOConfirmed = (BOOL (*)(void))dlsym(h, "_AXSVoiceOverTouchUsageConfirmed");
    if (!FVOConfirmed) FVOConfirmed = (BOOL (*)(void))dlsym(h, "__AXSVoiceOverTouchUsageConfirmed");
    FVOConfirm = (void (*)(BOOL))dlsym(h, "_AXSVoiceOverTouchSetUsageConfirmed");
    if (!FVOConfirm) FVOConfirm = (void (*)(BOOL))dlsym(h, "__AXSVoiceOverTouchSetUsageConfirmed");
    FPrimeDisplay = (void (*)(void))dlsym(hu, "_AXDevicePrimeDisplayManager");
    FValueGet = (bool (*)(CFTypeRef, int, void *))dlsym(RTLD_DEFAULT, "AXValueGetValue");
    if (!FValueGet) FValueGet = (bool (*)(CFTypeRef, int, void *))dlsym(h, "AXValueGetValue");
    FValueTypeID = (CFTypeID (*)(void))dlsym(RTLD_DEFAULT, "AXValueGetTypeID");

    // 前台 App pid（AXFrontBoardUtils）
    g_libFB = dlopen("/System/Library/PrivateFrameworks/AXFrontBoardUtils.framework/AXFrontBoardUtils",
                     RTLD_NOW | RTLD_GLOBAL);
    if (g_libFB) FFBFrontPid = (int (*)(void))dlsym(g_libFB, "AXFrontBoardFocusedAppPID");

    AXLoadNames();

    SBLog("AX sym create=%d priv=%d sys=%d copy=%d multi=%d at=%d atctx=%d atdisp=%d timeout=%d",
          !!FApp, !!FAppPriv, !!FSysWide, !!FCopy, !!FCopyMulti, !!FAt, !!FAtCtx, !!FAtDisp, !!FTimeout);
    SBLog("AX sym assoc=%d isassoc=%d setclient=%d axen=%d axset=%d vo=%d voset=%d prime=%d fbpid=%d valget=%d",
          !!FAssoc, !!FIsAssoc, !!FSetClient, !!FAXEnabled, !!FAXSet, !!FVOConfirmed, !!FVOConfirm,
          !!FPrimeDisplay, !!FFBFrontPid, !!FValueGet);

    if (!FCopy || (!FApp && !FAppPriv)) { SBLog("AX miss core"); return 0; }
    g_axState = 1;
    return 1;
}

// ---------------- AXUIClient 委托（运行时建类，避免字面量与类 fixup） ----------------
static id g_axClient = nil;
static id g_axDelegate = nil;

static void SBAXVOOnInit(id self, SEL _cmd, id client, id msg) {
    (void)self; (void)_cmd; (void)client;
    const char *cls = msg ? object_getClassName(msg) : "-";
    SBLog("AXUI init msg=%s", cls);
}

static id SBAXVOOnProc(id self, SEL _cmd, id client, id msg, id ident, id *err) {
    (void)self; (void)_cmd; (void)client; (void)msg; (void)ident;
    if (err) *err = nil;
    return nil;
}

static Class SBAXDelegateClass(void) {
    static Class cls = Nil;
    if (cls) return cls;
    Class base = objc_getClass("NSObject");
    if (!base) return Nil;
    cls = objc_allocateClassPair(base, "SBAXVoiceOverDelegate", 0);
    if (!cls) return Nil;
    class_addMethod(cls,
        sel_registerName("userInterfaceClient:willActivateUserInterfaceServiceWithInitializationMessage:"),
        (IMP)SBAXVOOnInit, "v@:@@");
    class_addMethod(cls,
        sel_registerName("userInterfaceClient:processMessageFromServer:withIdentifier:error:"),
        (IMP)SBAXVOOnProc, "@@:@@@^@");
    objc_registerClassPair(cls);
    return cls;
}

static id SBAXNumBool(BOOL b) {
    static Class c;
    if (!c) c = objc_getClass("NSNumber");
    return ((id (*)(id, SEL, BOOL))objc_msgSend)((id)c, sel_registerName("numberWithBool:"), b);
}

static void SBAXSend(id client, id msg, unsigned ident) {
    if (!client || !msg) return;
    SEL s = sel_registerName("sendAsynchronousMessage:withIdentifier:targetAccessQueue:completion:");
    if (![client respondsToSelector:s]) { SBLog("AXUI no send selector"); return; }
    ((void (*)(id, SEL, id, unsigned, id, id))objc_msgSend)(client, s, msg, ident, nil, nil);
    SBLog("AXUI sent id=%u", ident);
}

// 必须在主线程调用
static void SBAXPrimeAndBootstrap(void) {
    if (!SBAXReady()) return;

    BOOL enBefore = FAXEnabled ? FAXEnabled() : NO;
    BOOL voBefore = FVOConfirmed ? FVOConfirmed() : NO;
    if (FPrimeDisplay) FPrimeDisplay();
    if (FAXSet) FAXSet(YES);
    if (FVOConfirm) FVOConfirm(YES);
    BOOL enAfter = FAXEnabled ? FAXEnabled() : NO;
    BOOL voAfter = FVOConfirmed ? FVOConfirmed() : NO;
    SBLog("AX prime axEn %d->%d vo %d->%d prime=%d", enBefore, enAfter, voBefore, voAfter, !!FPrimeDisplay);

    if (!g_libAXUI) {
        g_libAXUI = dlopen("/System/Library/PrivateFrameworks/AccessibilityUI.framework/AccessibilityUI",
                           RTLD_NOW | RTLD_GLOBAL);
        SBLog("AX dl AccessibilityUI h=%p", g_libAXUI);
    }
    Class cc = objc_getClass("AXUIClient");
    if (!cc) { SBLog("AXUI class nil"); return; }

    Class dc = SBAXDelegateClass();
    if (!g_axDelegate && dc) {
        g_axDelegate = ((id (*)(id, SEL))objc_msgSend)((id)dc, sel_registerName("new"));
        SBLog("AXUI delegate=%p", g_axDelegate);
    }
    if (!g_axClient) {
        id alloc = ((id (*)(id, SEL))objc_msgSend)((id)cc, sel_registerName("alloc"));
        id s1 = SBStr("VOTAXUIClientIdentifier");
        id s2 = SBStr("VoiceOver");
        g_axClient = ((id (*)(id, SEL, id, id))objc_msgSend)(alloc,
            sel_registerName("initWithIdentifier:serviceBundleName:"), s1, s2);
        SBLog("AXUI client=%p", g_axClient);
    }
    if (!g_axClient) return;
    if (g_axDelegate) {
        SEL sd = sel_registerName("setDelegate:");
        if ([g_axClient respondsToSelector:sd])
            ((void (*)(id, SEL, id))objc_msgSend)(g_axClient, sd, g_axDelegate);
    }

    SBAXSend(g_axClient, SBDict2(SBAXNumBool(YES), SBStr("register"), nil, nil), 25);
    SBAXSend(g_axClient, SBDict2(nil, nil, nil, nil), 8);
    SBAXSend(g_axClient, SBDict2(SBAXNumBool(NO), SBStr("enabled"), nil, nil), 7);

    g_axPrimed = 1;

    Class sb = objc_getClass("SpringBoard");
    if (sb) {
        SEL sh = sel_registerName("sharedApplication");
        id app = [((id)sb) respondsToSelector:sh]
            ? ((id (*)(id, SEL))objc_msgSend)((id)sb, sh) : nil;
        SEL fm = sel_registerName("_accessibilityFrontMostApplication");
        if (app && [app respondsToSelector:fm]) {
            id front = ((id (*)(id, SEL))objc_msgSend)(app, fm);
            SBLog("AX front obj=%p cls=%s", front, front ? object_getClassName(front) : "-");
        } else {
            SBLog("AX front sel missing app=%p", app);
        }
    }
}

static void SBAXPrimeAsync(const char *why) {
    if (g_axPrimed) return;
    SBLog("AX prime req %s", why ? why : "-");
    dispatch_async(dispatch_get_main_queue(), ^{
        SBAXPrimeAndBootstrap();
    });
}

// ---------------- 请求方伪装 + 进程关联 ----------------
static void AXPrepClient(int remotePid) {
    if (FSetClient) FSetClient(2);          // 每次查询前都要重设
    if (!FAssoc || remotePid <= 0) return;
    int local = (int)getpid();
    bool ra = FIsAssoc ? FIsAssoc(remotePid) : false;
    bool la = FIsAssoc ? FIsAssoc(local) : false;
    bool ra1 = FIsAssocDT ? FIsAssocDT(remotePid, 1) : ra;
    bool la1 = FIsAssocDT ? FIsAssocDT(local, 1) : la;
    if (!ra1) FAssoc(local, remotePid, 1);
    if (!la1) FAssoc(remotePid, local, 1);
    if (!ra)  FAssoc(local, remotePid, 0);
    if (!la)  FAssoc(remotePid, local, 0);
    bool ra2 = FIsAssoc ? FIsAssoc(remotePid) : false;
    bool la2 = FIsAssoc ? FIsAssoc(local) : false;
    SBLog("AX assoc self=%d->%d remote=%d->%d", local, (int)la2, remotePid, (int)ra2);
}

// ---------------- 基础取值 ----------------
static CFStringRef AXAttrStr(AXEl e, CFStringRef key) {
    if (!key) return NULL;
    CFTypeRef v = NULL;
    AXErr r = FCopy(e, key, &v);
    if (r != 0 || !v) return NULL;
    if (CFGetTypeID(v) != CFStringGetTypeID()) { CFRelease(v); return NULL; }
    return (CFStringRef)v;
}

static void AXTo(char *dst, size_t cap, CFStringRef s) {
    dst[0] = 0;
    if (!s) return;
    CFStringGetCString(s, dst, cap, kCFStringEncodingUTF8);
}

static int AXFrameOf(AXEl e, CGRect *out) {
    if (!e || !gKFrame || !FValueGet) return 0;
    CFTypeRef v = NULL;
    if (FCopy(e, gKFrame, &v) != 0 || !v) return 0;
    int ok = 0;
    if (FValueTypeID && CFGetTypeID(v) == FValueTypeID()) {
        CGRect r;
        memset(&r, 0, sizeof r);
        if (FValueGet(v, 3 /*kAXValueTypeCGRect*/, &r)) { *out = r; ok = 1; }
    }
    CFRelease(v);
    return ok;
}

static void AXTraitsTo(AXEl e, char *dst, size_t cap) {
    dst[0] = 0;
    if (!e || !gKTraits) return;
    CFTypeRef v = NULL;
    if (FCopy(e, gKTraits, &v) != 0 || !v) return;
    size_t u = 0;
    if (CFGetTypeID(v) == CFArrayGetTypeID()) {
        CFArrayRef a = (CFArrayRef)v;
        CFIndex n = CFArrayGetCount(a);
        for (CFIndex i = 0; i < n && i < 6; i++) {
            CFTypeRef it = CFArrayGetValueAtIndex(a, i);
            if (!it || CFGetTypeID(it) != CFStringGetTypeID()) continue;
            char b[32] = {0};
            CFStringGetCString((CFStringRef)it, b, sizeof b, kCFStringEncodingUTF8);
            int k = snprintf(dst + u, cap > u ? cap - u : 0, "%s%s", u ? "," : "", b);
            if (k > 0) u += (size_t)k;
        }
    } else if (CFGetTypeID(v) == CFStringGetTypeID()) {
        CFStringGetCString((CFStringRef)v, dst, cap, kCFStringEncodingUTF8);
    }
    CFRelease(v);
}

static CFArrayRef AXCopyChildren(AXEl e) {
    if (!e) return NULL;
    CFTypeRef v = NULL;
    if (gKChildren && FCopy(e, gKChildren, &v) == 0 && v && CFGetTypeID(v) == CFArrayGetTypeID())
        return (CFArrayRef)v;
    if (v) { CFRelease(v); v = NULL; }
    if (gKChildrenPlain && FCopy(e, gKChildrenPlain, &v) == 0 && v && CFGetTypeID(v) == CFArrayGetTypeID())
        return (CFArrayRef)v;
    if (v) { CFRelease(v); v = NULL; }
    return NULL;
}

// ---------------- 输出缓冲 ----------------
typedef struct { char *b; size_t cap; size_t u; } Buf;
static void BApp(Buf *o, const char *fmt, ...) {
    if (o->u + 400 >= o->cap) return;
    va_list ap;
    va_start(ap, fmt);
    int n = vsnprintf(o->b + o->u, o->cap - o->u - 1, fmt, ap);
    va_end(ap);
    if (n > 0) o->u += (size_t)n;
}

// ---------------- 前台 App ----------------
static int SBAXFrontPid(void) {
    if (FFBFrontPid) {
        int p = FFBFrontPid();
        if (p > 0) return p;
    }
    Class sb = objc_getClass("SpringBoard");
    if (!sb) return -1;
    SEL sh = sel_registerName("sharedApplication");
    id app = [((id)sb) respondsToSelector:sh] ? ((id (*)(id, SEL))objc_msgSend)((id)sb, sh) : nil;
    if (!app) return -1;
    SEL fm = sel_registerName("_accessibilityFrontMostApplication");
    if (![app respondsToSelector:fm]) return -1;
    id front = ((id (*)(id, SEL))objc_msgSend)(app, fm);
    if (!front) return -1;
    SEL ps = sel_registerName("pid");
    if ([front respondsToSelector:ps]) return ((int (*)(id, SEL))objc_msgSend)(front, ps);
    return -1;
}

// 按进程名找 pid（sysctl 全表，无需私有类）
static int SBPidOf(const char *nm) {
    int mib[4] = {CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0};
    size_t sz = 0;
    if (sysctl(mib, 4, NULL, &sz, NULL, 0) != 0) return -1;
    struct kinfo_proc *kp = malloc(sz);
    if (!kp) return -1;
    if (sysctl(mib, 4, kp, &sz, NULL, 0) != 0) { free(kp); return -1; }
    int n = (int)(sz / sizeof(struct kinfo_proc)), r = -1;
    size_t ln = strlen(nm);
    for (int i = 0; i < n; i++) {
        const char *c = kp[i].kp_proc.p_comm;
        if (!c || !*c) continue;
        if (strncasecmp(c, nm, ln) == 0) { r = kp[i].kp_proc.p_pid; break; }
    }
    free(kp);
    return r;
}

// ---------------- 建元素 ----------------
static AXEl AXAppElement(int pid) {
    AXEl e = NULL;
    if (FApp) e = FApp(pid);
    if (!e && FAppPriv) e = FAppPriv(pid);
    if (e && FTimeout) FTimeout(e, 0.6f);
    return e;
}

// ---------------- 遍历 ----------------
static int g_walkBudget;
static int g_hit;

static void AXWalk(AXEl e, int depth, const char *kw, int press, Buf *o) {
    if (!e || depth > 6 || g_walkBudget <= 0) return;
    g_walkBudget--;

    CFStringRef l = AXAttrStr(e, gKLabel);
    CFStringRef v = AXAttrStr(e, gKValue);
    CFStringRef id = AXAttrStr(e, gKIdent);
    CFStringRef t = AXAttrStr(e, gKTitle);
    char ls[120] = {0}, vs[120] = {0}, ids[80] = {0}, ts[120] = {0}, tr[80] = {0};
    AXTo(ls, sizeof ls, l);
    AXTo(vs, sizeof vs, v);
    AXTo(ids, sizeof ids, id);
    AXTo(ts, sizeof ts, t);
    AXTraitsTo(e, tr, sizeof tr);

    CGRect fr; memset(&fr, 0, sizeof fr);
    int hasFr = AXFrameOf(e, &fr);

    int match = 0;
    if (kw && *kw) {
        if ((ls[0] && strstr(ls, kw)) || (vs[0] && strstr(vs, kw)) || (ids[0] && strstr(ids, kw)) ||
            (ts[0] && strstr(ts, kw))) match = 1;
    }

    BApp(o, "%*s[%d] l=%s v=%s id=%s t=%s tr=%s f=%s%.0f,%.0f,%.0f,%.0f%s\n",
         depth * 2, "", depth,
         ls[0] ? ls : "-", vs[0] ? vs : "-", ids[0] ? ids : "-", ts[0] ? ts : "-",
         tr[0] ? tr : "-", hasFr ? "" : "?",
         hasFr ? fr.origin.x : 0, hasFr ? fr.origin.y : 0,
         hasFr ? fr.size.width : 0, hasFr ? fr.size.height : 0,
         match ? "  <<HIT" : "");

    if (match) {
        g_hit++;
        if (press && FAct) {
            CFStringRef pk = AXK("AXPress");
            AXErr er = FAct(e, pk);
            CFRelease(pk);
            BApp(o, "%*sPRESS rc=%d\n", depth * 2 + 2, "", er);
        }
    }

    if (l) CFRelease(l);
    if (v) CFRelease(v);
    if (id) CFRelease(id);
    if (t) CFRelease(t);

    CFArrayRef kids = AXCopyChildren(e);
    if (kids) {
        CFIndex n = CFArrayGetCount(kids);
        for (CFIndex i = 0; i < n && g_walkBudget > 0; i++) {
            AXEl c = (AXEl)CFArrayGetValueAtIndex(kids, i);
            if (c) AXWalk(c, depth + 1, kw, press, o);
        }
        CFRelease(kids);
    }
}

static void AXDump(int pid, const char *kw, int press, Buf *o) {
    if (pid <= 0) { BApp(o, "pid invalid\n"); return; }
    AXPrepClient(pid);
    AXEl app = AXAppElement(pid);
    if (!app) { BApp(o, "app element null pid=%d\n", pid); return; }

    CFArrayRef kids = AXCopyChildren(app);
    CFIndex n = kids ? CFArrayGetCount(kids) : 0;
    BApp(o, "app=%p kids=%ld\n", app, (long)n);

    g_walkBudget = 400;
    g_hit = 0;
    if (kids) {
        for (CFIndex i = 0; i < n && g_walkBudget > 0; i++) {
            AXEl c = (AXEl)CFArrayGetValueAtIndex(kids, i);
            if (c) AXWalk(c, 0, kw, press, o);
        }
        CFRelease(kids);
    } else {
        AXWalk(app, 0, kw, press, o);
    }
    BApp(o, "done hit=%d budget=%d primed=%d\n", g_hit, g_walkBudget, g_axPrimed);
    CFRelease(app);
}

// ---------------- 命中测试 ----------------
static unsigned AXMainDisplayID(void) {
    Class c = objc_getClass("CADisplay");
    if (!c) return 0;
    SEL md = sel_registerName("mainDisplay");
    id d = [((id)c) respondsToSelector:md] ? ((id (*)(id, SEL))objc_msgSend)((id)c, md) : nil;
    if (!d) return 0;
    SEL dis = sel_registerName("displayId");
    if (![d respondsToSelector:dis]) return 0;
    return ((unsigned (*)(id, SEL))objc_msgSend)(d, dis);
}

static void AXDescribe(AXEl el, Buf *o, const char *tag) {
    if (!el) { BApp(o, "%s el=nil\n", tag); return; }
    CFStringRef l = AXAttrStr(el, gKLabel);
    CFStringRef v = AXAttrStr(el, gKValue);
    CFStringRef id = AXAttrStr(el, gKIdent);
    char ls[120] = {0}, vs[120] = {0}, ids[80] = {0}, tr[80] = {0};
    AXTo(ls, sizeof ls, l);
    AXTo(vs, sizeof vs, v);
    AXTo(ids, sizeof ids, id);
    AXTraitsTo(el, tr, sizeof tr);
    CGRect fr; memset(&fr, 0, sizeof fr);
    int hasFr = AXFrameOf(el, &fr);
    int p = -1;
    if (FGetPid) FGetPid(el, &p);
    BApp(o, "%s el=%p pid=%d l=%s v=%s id=%s tr=%s f=%s%.0f,%.0f,%.0f,%.0f\n",
         tag, el, p, ls[0] ? ls : "-", vs[0] ? vs : "-", ids[0] ? ids : "-", tr[0] ? tr : "-",
         hasFr ? "" : "?", hasFr ? fr.origin.x : 0, hasFr ? fr.origin.y : 0,
         hasFr ? fr.size.width : 0, hasFr ? fr.size.height : 0);
    if (l) CFRelease(l);
    if (v) CFRelease(v);
    if (id) CFRelease(id);
}

static void AXAtRun(float x, float y, int press, Buf *o) {
    if (!SBAXReady()) { BApp(o, "AX not ready\n"); return; }
    int pid = SBAXFrontPid();
    BApp(o, "front pid=%d\n", pid);
    if (pid <= 0) return;
    AXPrepClient(pid);

    AXEl app = AXAppElement(pid);
    if (!app) { BApp(o, "app element null\n"); return; }

    AXEl hit = NULL;
    AXErr r = -9999;
    if (FAt) {
        r = FAt(app, &hit, x, y);            // iOS ABI：出参第二、浮点 d0/d1
        BApp(o, "at(%.0f,%.0f) rc=%d hit=%p\n", x, y, r, hit);
    }
    if (!hit && FAtDisp) {
        unsigned d = AXMainDisplayID();
        if (d) {
            r = FAtDisp(app, d, &hit, 0, x, y);
            BApp(o, "atDisp d=%u rc=%d hit=%p\n", d, r, hit);
        }
    }
    if (!hit && FAtCtx) {
        CFTypeRef cv = NULL;
        unsigned cid = 0;
        if (gKCtxId && FCopy(app, gKCtxId, &cv) == 0 && cv) {
            if (CFGetTypeID(cv) == CFNumberGetTypeID())
                CFNumberGetValue((CFNumberRef)cv, kCFNumberSInt32Type, &cid);
            CFRelease(cv);
        }
        if (cid) {
            r = FAtCtx(app, cid, &hit, 0, x, y);
            BApp(o, "atCtx cid=%u rc=%d hit=%p\n", cid, r, hit);
        } else {
            BApp(o, "atCtx no contextId\n");
        }
    }

    if (hit) {
        AXDescribe(hit, o, "hit");
        if (press && FAct) {
            CFStringRef pk = AXK("AXPress");
            AXErr er = FAct(hit, pk);
            CFRelease(pk);
            BApp(o, "press rc=%d\n", er);
        }
        CFRelease(hit);
    } else {
        // 兜底：走 ObjC AXElement（老路线）
        Class c1 = objc_getClass("AXElement");
        SEL s = sel_registerName("elementAtCoordinate:withVisualPadding:");
        if (c1 && [((id)c1) respondsToSelector:s]) {
            CGPoint pt; pt.x = x; pt.y = y;
            id el = ((id (*)(id, SEL, CGPoint, char))objc_msgSend)((id)c1, s, pt, (char)0);
            BApp(o, "objc AXElement -> %p\n", el);
            if (el) {
                SEL psel = sel_registerName("performAction:");
                if (press && [el respondsToSelector:psel])
                    ((id (*)(id, SEL, id))objc_msgSend)(el, psel, SBStr("AXPress"));
                SEL fsel = sel_registerName("frame");
                if ([el respondsToSelector:fsel]) {
                    CGRect fr = ((CGRect (*)(id, SEL))objc_msgSend)(el, fsel);
                    BApp(o, "objc frame=%.0f,%.0f,%.0f,%.0f\n", fr.origin.x, fr.origin.y, fr.size.width, fr.size.height);
                }
            }
        } else {
            BApp(o, "no hit, no objc fallback\n");
        }
    }
    CFRelease(app);
}

// ---------------- 状态 ----------------
static void AXStat(Buf *o) {
    BApp(o, "state=%d primed=%d\n", g_axState, g_axPrimed);
    BApp(o, "libAX=%p libUtil=%p libAXUI=%p libFB=%p\n", g_libAX, g_libUtil, g_libAXUI, g_libFB);
    BApp(o, "sym app=%d priv=%d copy=%d at=%d atctx=%d atdisp=%d multi=%d\n",
         !!FApp, !!FAppPriv, !!FCopy, !!FAt, !!FAtCtx, !!FAtDisp, !!FCopyMulti);
    BApp(o, "sym assoc=%d setclient=%d axset=%d vo=%d prime=%d fbpid=%d valget=%d\n",
         !!FAssoc, !!FSetClient, !!FAXSet, !!FVOConfirm, !!FPrimeDisplay, !!FFBFrontPid, !!FValueGet);
    BApp(o, "axEnabled=%d voConfirmed=%d\n",
         FAXEnabled ? (int)FAXEnabled() : -1, FVOConfirmed ? (int)FVOConfirmed() : -1);
    BApp(o, "frontPid=%d client=%p delegate=%p\n", SBAXFrontPid(), g_axClient, g_axDelegate);
    BApp(o, "names children=%p label=%p frame=%p traits=%p\n", gKChildren, gKLabel, gKFrame, gKTraits);
}

// ---------------- 诊断（保留原有） ----------------
#import <objc/runtime.h>
#import <objc/message.h>

static int axHas(id el, SEL s);
static int clsHas(Class c, SEL s);

static void AXProbe(Buf *o) {
    static const char *nm[] = {
        "AXUIElementCreateApplication",
        "_AXUIElementCreateAppElementWithPid",
        "AXUIElementCreateSystemWide",
        "AXUIElementCopyAttributeValue",
        "AXUIElementCopyMultipleAttributeValues",
        "AXUIElementCopyElementAtPosition",
        "AXUIElementCopyElementUsingContextIdAtPosition",
        "AXUIElementPerformAction",
        "_AXAddAssociatedPid",
        "__AXSetRequestingClient",
        "_AXSApplicationAccessibilitySetEnabled",
        "_AXSVoiceOverTouchSetUsageConfirmed",
        "_AXDevicePrimeDisplayManager",
        "AXFrontBoardFocusedAppPID",
        NULL
    };
    void *hs[5] = {g_libAX, g_libUtil, g_libFB, RTLD_DEFAULT, NULL};
    for (int i = 0; nm[i]; i++) {
        BApp(o, "%s:", nm[i]);
        for (int j = 0; j < 4; j++) BApp(o, " [%d]=%p", j, hs[j] ? dlsym(hs[j], nm[i]) : NULL);
        BApp(o, "\n");
    }
    const char *cls[] = {"AXUIClient", "AXElement", "AXUIElement", "AXApplication", NULL};
    for (int i = 0; cls[i]; i++) {
        Class c = objc_getClass(cls[i]);
        BApp(o, "class %s=%p\n", cls[i], c);
        if (!c) continue;
        unsigned n = 0;
        Method *mf = class_copyMethodList(c, &n);
        BApp(o, "  -m %u:", n);
        for (unsigned k = 0; k < n && k < 16; k++) BApp(o, " %s", sel_getName(method_getName(mf[k])));
        BApp(o, "\n");
        free(mf);
    }
}

static int clsHas(Class c, SEL s) {
    if (!c) return 0;
    Class meta = object_getClass((id)c);
    return meta && class_respondsToSelector(meta, s);
}

static int axHas(id el, SEL s) {
    Class k = object_getClass(el);
    return k && class_respondsToSelector(k, s);
}

// ---------------- 命令 ----------------
static void SBAXRun(const char *line, Buf *o) {
    char a[64] = {0}, b[128] = {0}, c[128] = {0};
    sscanf(line, "%63s %127s %127s", a, b, c);

    if (strcmp(a, "axprobe") == 0) { SBAXReady(); AXProbe(o); return; }
    if (strcmp(a, "axstat") == 0) { SBAXReady(); AXStat(o); return; }
    if (strcmp(a, "axboot") == 0) {
        SBAXReady();
        dispatch_async(dispatch_get_main_queue(), ^{ SBAXPrimeAndBootstrap(); });
        BApp(o, "boot scheduled\n");
        return;
    }
    if (strcmp(a, "axfront") == 0) {
        int p = SBAXFrontPid();
        BApp(o, "frontPid=%d fbSym=%d\n", p, !!FFBFrontPid);
        return;
    }
    if (strcmp(a, "axtree") == 0) {
        int p = 0;
        if (b[0] && (b[0] >= '0' && b[0] <= '9')) p = atoi(b);
        else if (b[0]) p = SBPidOf(b);
        else p = SBAXFrontPid();
        SBAXPrimeAsync("axtree");
        AXDump(p, c[0] ? c : NULL, 0, o);
        return;
    }
    if (strcmp(a, "axat") == 0) { SBAXPrimeAsync("axat"); AXAtRun((float)atof(b), (float)atof(c), 0, o); return; }
    if (strcmp(a, "axpress") == 0) { SBAXPrimeAsync("axpress"); AXAtRun((float)atof(b), (float)atof(c), 1, o); return; }

    if (strcmp(a, "front") == 0) { BApp(o, "front=%s\n", SBHidFront()); return; }
    if (strcmp(a, "tapx") == 0) { SBHidTap(atof(b), atof(c)); BApp(o, "tap %.0f,%.0f see sb.log\n", atof(b), atof(c)); return; }
    if (strcmp(a, "hidprobe") == 0) { SBHidProbe(); BApp(o, "see sb.log\n"); return; }

    if (strcmp(a, "pid") == 0) { BApp(o, "pid(%s)=%d\n", b, SBPidOf(b)); return; }

    // 兼容老用法： ax <proc> [kw] / press <proc> <kw>
    if (strcmp(a, "ax") == 0 || strcmp(a, "press") == 0) {
        int p = SBPidOf(b);
        BApp(o, "target=%s pid=%d\n", b, p);
        SBAXPrimeAsync("axtree-legacy");
        AXDump(p, c[0] ? c : NULL, strcmp(a, "press") == 0, o);
        return;
    }

    BApp(o, "unknown cmd: %s\n", a);
}

// ---------------- 文件命令通道 ----------------
#define SB_CMD_PATH SB_HOME_DIR "/cmd.txt"
#define SB_OUT_PATH SB_HOME_DIR "/out.txt"

static void sbCmdOnce(void) {
    FILE *f = fopen(SB_CMD_PATH, "r");
    if (!f) return;
    char line[512] = {0};
    size_t n = fread(line, 1, sizeof line - 1, f);
    fclose(f);
    while (n && (line[n-1] == '\n' || line[n-1] == '\r' || line[n-1] == ' ' || line[n-1] == '\t')) line[--n] = 0;
    if (!n) { unlink(SB_CMD_PATH); return; }
    unlink(SB_CMD_PATH);

    SBLog("CMD %s", line);

    char *ob = malloc(32768);
    if (!ob) return;
    Buf o = { ob, 32768, 0 };
    ob[0] = 0;
    SBAXRun(line, &o);
    ob[o.u < 32768 ? o.u : 32767] = 0;

    char tmp[440];
    snprintf(tmp, sizeof tmp, "%s.tmp", SB_OUT_PATH);
    FILE *g = fopen(tmp, "w");
    if (g) { fwrite(ob, 1, strlen(ob), g); fclose(g); rename(tmp, SB_OUT_PATH); }
    else SBLog("CMD out write fail errno=%d", errno);
    free(ob);
}

static void *sbCmdThread(void *a) {
    (void)a;
    usleep(2500000);
    SBAXReady();
    dispatch_async(dispatch_get_main_queue(), ^{ SBAXPrimeAndBootstrap(); });   // 开机自举
    for (;;) {
        sbCmdOnce();
        usleep(1200000);
    }
    return NULL;
}

void SBAXCmdBoot(void) {
    pthread_t th;
    if (pthread_create(&th, NULL, sbCmdThread, NULL) == 0) pthread_detach(th);
    else SBLog("AX cmd thread fail");
}