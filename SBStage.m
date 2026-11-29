//
//  SBStage.m — 在 SpringBoard 内把一个 App 放进 Dynamic Stage
//  纯 C + 运行时：本 dylib 禁用 @"…" 常量（RootHide 下 fixup 失效会 SIGBUS）。
//  依据 DSStageAPI.m 的逆向结论，但改用 NSMethodSignature/NSInvocation 调用，
//  避免「工厂方法签名不是 (id, SEL, id, CGRect)」时直接把 SpringBoard 打挂。
//

#import "SiriBridge.h"
#import <objc/runtime.h>
#import <objc/message.h>
#include <string.h>
#include <stdio.h>
#include <CoreGraphics/CGGeometry.h>

#define DS_MGR_CLASS "DS_IIIlIIllllIlllIlllllIlIIIIlIIl"

// 舞台窗口要留住，否则 ARC/MRC 下可能被释放（本文件按 MRC 语义，静态持有）
static id g_stageWin = nil;

// 取异常里的一句话原因（不写 ObjC 语法，全部运行时消息）
static const char *sbStageErrText(id obj) {
    if (!obj) return "(nil)";
    id reason = ((id (*)(id, SEL))objc_msgSend)(obj, sel_registerName("reason"));
    if (!reason) return "(no-reason)";
    const char *s = (const char *)((const char *(*)(id, SEL))objc_msgSend)(reason, sel_registerName("UTF8String"));
    return s ? s : "(no-text)";
}

// 在管理器实例方法里按「返回对象 + withFrame: + CGRect」嗅探工厂选择子
static SEL sbStageFactorySel(void) {
    Class c = objc_getClass(DS_MGR_CLASS);
    if (!c) return NULL;
    unsigned n = 0;
    Method *ms = class_copyMethodList(c, &n);
    SEL found = NULL;
    for (unsigned i = 0; i < n; i++) {
        const char *nm = sel_getName(method_getName(ms[i]));
        const char *enc = method_getTypeEncoding(ms[i]);
        if (!nm || !enc) continue;
        if (!strstr(nm, "withFrame:")) continue;
        if (enc[0] != '@') continue;
        if (!strstr(enc, "{CGRect")) continue;
        // 只接受恰好两段参数（…:withFrame:），否则参数下标对不上
        int cols = 0;
        for (const char *p = nm; *p; p++) if (*p == ':') cols++;
        if (cols != 2) continue;
        found = method_getName(ms[i]);
        break;
    }
    free(ms);
    return found;
}

static id sbStageShared(void) {
    Class c = objc_getClass(DS_MGR_CLASS);
    if (!c) return nil;
    SEL s = sel_registerName("sharedInstance");
    if (!class_getClassMethod(c, s)) return nil;
    return ((id (*)(id, SEL))objc_msgSend)((id)c, s);
}

// bundle id → 应用对象（管理器可能只吃 SBApplication；取不到就返回 nil，后面退回字符串）
static id sbStageAppObj(const char *bid) {
    if (!bid || !bid[0]) return nil;
    SEL sh = sel_registerName("sharedInstance");
    SEL awb = sel_registerName("applicationWithBundleIdentifier:");

    Class ctl = objc_getClass("SBApplicationController");
    if (ctl && class_getClassMethod(ctl, sh) && class_getInstanceMethod(ctl, awb)) {
        id inst = ((id (*)(id, SEL))objc_msgSend)((id)ctl, sh);
        if (inst) {
            id app = ((id (*)(id, SEL, id))objc_msgSend)(inst, awb, SBStr(bid));
            if (app) return app;
        }
    }

    Class lsw = objc_getClass("LSApplicationWorkspace");
    SEL dw = sel_registerName("defaultWorkspace");
    SEL api = sel_registerName("applicationProxyForIdentifier:");
    if (lsw && class_getClassMethod(lsw, dw) && class_getInstanceMethod(lsw, api)) {
        id ws = ((id (*)(id, SEL))objc_msgSend)((id)lsw, dw);
        if (ws) return ((id (*)(id, SEL, id))objc_msgSend)(ws, api, SBStr(bid));
    }
    return nil;
}

static CGRect sbStageScreenRect(void) {
    Class u = objc_getClass("UIScreen");
    SEL mainS = sel_registerName("mainScreen");
    SEL bounds = sel_registerName("bounds");
    if (u && class_getClassMethod(u, mainS) && class_getInstanceMethod(u, bounds)) {
        id scr = ((id (*)(id, SEL))objc_msgSend)((id)u, mainS);
        if (scr) return ((CGRect (*)(id, SEL))objc_msgSend)(scr, bounds);
    }
    CGRect r;
    r.origin.x = 0; r.origin.y = 0; r.size.width = 430; r.size.height = 932;
    return r;
}

// 用 NSInvocation 调工厂：参数类型不匹配也不会炸进程
static id sbStageCreate(id mgr, SEL fac, id arg, CGRect frame, int *why) {
    *why = 0;
    Class sigCls = objc_getClass("NSMethodSignature");
    Class invCls = objc_getClass("NSInvocation");
    if (!sigCls || !invCls) { *why = 10; return nil; }
    SEL mss = sel_registerName("methodSignatureForSelector:");
    id sig = ((id (*)(id, SEL, SEL))objc_msgSend)(mgr, mss, fac);
    if (!sig) { *why = 11; return nil; }
    id inv = ((id (*)(id, SEL, id))objc_msgSend)((id)invCls,
                                                 sel_registerName("invocationWithMethodSignature:"), sig);
    if (!inv) { *why = 12; return nil; }
    ((void (*)(id, SEL, id))objc_msgSend)(inv, sel_registerName("setTarget:"), mgr);
    ((void (*)(id, SEL, SEL))objc_msgSend)(inv, sel_registerName("setSelector:"), fac);
    id a = arg;
    CGRect r = frame;
    ((void (*)(id, SEL, void *, long))objc_msgSend)(inv, sel_registerName("setArgument:atIndex:"), (void *)&a, 2);
    ((void (*)(id, SEL, void *, long))objc_msgSend)(inv, sel_registerName("setArgument:atIndex:"), (void *)&r, 3);
    @try {
        ((void (*)(id, SEL))objc_msgSend)(inv, sel_registerName("invoke"));
    } @catch (NSException *e) {
        SBLogSync("STAGE factory threw %s", sbStageErrText(e));
        *why = 13;
        return nil;
    }
    id ret = nil;
    ((void (*)(id, SEL, void *))objc_msgSend)(inv, sel_registerName("getReturnValue:"), (void *)&ret);
    return ret;
}

// 0=成功；其余为错误码，detail 里带可读原因
int SBStageOpen(const char *appName, char *detail, int dsz) {
    if (detail && dsz > 0) detail[0] = 0;
    if (!appName || !appName[0]) { if (detail) snprintf(detail, (size_t)dsz, "no-name"); return 1; }

    char bundle[160] = { 0 };
    if (!SBAxisBundleForName(appName, bundle, (int)sizeof bundle)) {
        if (detail) snprintf(detail, (size_t)dsz, "no-bundle name=%s", appName);
        return 1;
    }

    if (!objc_getClass(DS_MGR_CLASS)) {
        if (detail) snprintf(detail, (size_t)dsz, "no-stage (DynamicStage 未注入 SpringBoard)");
        SBLogSync("STAGE fail reason=no-class bundle=%s", bundle);
        return 2;
    }
    id mgr = sbStageShared();
    if (!mgr) {
        if (detail) snprintf(detail, (size_t)dsz, "no-sharedInstance");
        SBLogSync("STAGE fail reason=no-shared bundle=%s", bundle);
        return 2;
    }
    SEL fac = sbStageFactorySel();
    if (!fac) {
        if (detail) snprintf(detail, (size_t)dsz, "no-factory");
        SBLogSync("STAGE fail reason=no-factory bundle=%s", bundle);
        return 3;
    }
    SBLogSync("STAGE start app=%s bundle=%s factory=%s", appName, bundle, sel_getName(fac));

    CGRect frame = sbStageScreenRect();
    id argObj = sbStageAppObj(bundle);
    int why = 0, used = 0;   // used: 1=应用对象 2=bundle 字符串
    id win = nil;
    if (argObj) {
        win = sbStageCreate(mgr, fac, argObj, frame, &why);
        if (win) used = 1;
        SBLogSync("STAGE try appobj -> %s why=%d", win ? "ok" : "nil", why);
    }
    if (!win) {
        why = 0;
        win = sbStageCreate(mgr, fac, SBStr(bundle), frame, &why);
        if (win) used = 2;
        SBLogSync("STAGE try bundle -> %s why=%d", win ? "ok" : "nil", why);
    }
    if (!win) {
        if (detail) snprintf(detail, (size_t)dsz, "factory-nil why=%d mode=%d", why, argObj ? 1 : 0);
        SBLogSync("STAGE fail reason=factory-nil bundle=%s why=%d", bundle, why);
        return 4;
    }

    g_stageWin = win;

    // 能记的都记下来，方便下一轮按日志补展示逻辑
    int hasOpen  = class_getInstanceMethod(object_getClass(win), sel_registerName("setOpen:")) != NULL;
    int hasVis   = class_getInstanceMethod(object_getClass(win), sel_registerName("setVisible:")) != NULL;
    int hasHid   = class_getInstanceMethod(object_getClass(win), sel_registerName("setHidden:")) != NULL;
    int hasCont  = class_getInstanceMethod(object_getClass(win), sel_registerName("containerView")) != NULL;
    SBLogSync("STAGE win=%s setOpen=%d setVisible=%d setHidden=%d container=%d",
              class_getName(object_getClass(win)), hasOpen, hasVis, hasHid, hasCont);

    if (!hasOpen) {
        if (detail) snprintf(detail, (size_t)dsz, "no-setOpen win=%s", class_getName(object_getClass(win)));
        return 5;
    }
    @try {
        ((void (*)(id, SEL, BOOL))objc_msgSend)(win, sel_registerName("setOpen:"), YES);
        if (hasVis) ((void (*)(id, SEL, BOOL))objc_msgSend)(win, sel_registerName("setVisible:"), YES);
        if (hasHid) ((void (*)(id, SEL, BOOL))objc_msgSend)(win, sel_registerName("setHidden:"), NO);
    } @catch (NSException *e) {
        if (detail) snprintf(detail, (size_t)dsz, "setOpen-threw");
        SBLogSync("STAGE fail reason=setOpen-threw %s", sbStageErrText(e));
        return 5;
    }

    SBLogSync("STAGE ok app=%s bundle=%s mode=%d", appName, bundle, used);
    if (detail) snprintf(detail, (size_t)dsz, "win=%s mode=%d open=1 visible=%d",
                         class_getName(object_getClass(win)), used, hasVis);
    return 0;
}

int SBStageAvailable(void) {
    Class c = objc_getClass(DS_MGR_CLASS);
    if (!c) return 0;
    if (!sbStageShared()) return 0;
    return sbStageFactorySel() != NULL ? 1 : 0;
}
