//
//  SBStage.m — 在 SpringBoard 内把一个 App 放进 Dynamic Stage
//
//  1.8.50：修正 1.8.49 的崩溃。1.8.49 在 sbUiThread（后台线程）里直接调舞台工厂，
//  工厂内部会走 UIViewController loadView → UINib → UIView initWithCoder，
//  CoreAnimation 的「主线程事务」断言直接 abort(CA_ABORT_ON_NON_MAIN_THREAD_TRANSACTION_PUSH)，
//  SpringBoard 连续崩 21 次进安全模式。
//  现在：解析（名字/bundle/管理器/工厂选择子）留在后台，真正「建窗口 + setOpen」整段搬主线程，
//  走 CFRunLoopPerformBlock(CFRunLoopGetMain, defaultMode) + CFRunLoopWakeUp（不用 dispatch 主队列，
//  那条路在本进程里实测不执行），后台用条件变量等最多 3 秒，超时就放弃、不碰 UI。
//
//  纯 C + 运行时：本 dylib 禁用 @"…" 常量（RootHide 下 fixup 失效会 SIGBUS）。
//

#import "SiriBridge.h"
#import <objc/runtime.h>
#import <objc/message.h>
#include <string.h>
#include <stdio.h>
#include <pthread.h>
#include <time.h>
#include <CoreGraphics/CGGeometry.h>
#include <CoreFoundation/CFRunLoop.h>

#define DS_MGR_CLASS "DS_IIIlIIllllIlllIlllllIlIIIIlIIl"
#define DS_WIN_CLASS "DS_lIllllIllIIlIIlIIllllIIIIIlllI"

static const char *sbStageErrText(id obj);
static int sbStageIsView(id obj);

// 窗口类真正的构造器：第一个参数是 CGRect，第二个是 @（应用标识）
// 逆向编码 (@56 @0:8{CGRect}16@48)；按编码嗅探，不写死选择子名
static SEL sbStageWindowCtorSel(void) {
    Class c = objc_getClass(DS_WIN_CLASS);
    if (!c) return NULL;
    unsigned n = 0;
    Method *ms = class_copyMethodList(c, &n);
    SEL found = NULL;
    for (unsigned i = 0; i < n; i++) {
        const char *nm = sel_getName(method_getName(ms[i]));
        const char *enc = method_getTypeEncoding(ms[i]);
        if (!nm || !enc) continue;
        if (enc[0] != '@') continue;
        // 真实编码形如 @56@0:8{CGRect={CGPoint=dd}{CGSize=dd}}16@48
        // 判据：含 "{CGRect="，且矩形结束后紧跟 "}16@"（即 CGRect 在前、@ 在后）
        if (!strstr(enc, "{CGRect=")) continue;
        if (!strstr(enc, "}16@")) continue;
        int cols = 0;
        for (const char *p = nm; *p; p++) if (*p == ':') cols++;
        if (cols != 2) continue;
        found = method_getName(ms[i]);
        break;
    }
    free(ms);
    return found;
}

// 主线程里按 (CGRect, id) 顺序调用一个构造器（alloc + 该选择子）
static id sbStageInvokeCtor(id target, SEL sel, CGRect frame, id arg, int *why) {
    Class sigCls = objc_getClass("NSMethodSignature");
    Class invCls = objc_getClass("NSInvocation");
    if (!sigCls || !invCls) { *why = 10; return nil; }
    id sig = ((id (*)(id, SEL, SEL))objc_msgSend)(target, sel_registerName("methodSignatureForSelector:"), sel);
    if (!sig) { *why = 11; return nil; }
    id inv = ((id (*)(id, SEL, id))objc_msgSend)((id)invCls,
                                                 sel_registerName("invocationWithMethodSignature:"), sig);
    if (!inv) { *why = 12; return nil; }
    ((void (*)(id, SEL, id))objc_msgSend)(inv, sel_registerName("setTarget:"), target);
    ((void (*)(id, SEL, SEL))objc_msgSend)(inv, sel_registerName("setSelector:"), sel);
    CGRect r = frame;
    id a = arg;
    ((void (*)(id, SEL, void *, long))objc_msgSend)(inv, sel_registerName("setArgument:atIndex:"), (void *)&r, 2);
    ((void (*)(id, SEL, void *, long))objc_msgSend)(inv, sel_registerName("setArgument:atIndex:"), (void *)&a, 3);
    @try {
        ((void (*)(id, SEL))objc_msgSend)(inv, sel_registerName("invoke"));
    } @catch (NSException *e) {
        SBLogSync("STAGE ctor threw %s", sbStageErrText(e));
        *why = 13;
        return nil;
    }
    id ret = nil;
    ((void (*)(id, SEL, void *))objc_msgSend)(inv, sel_registerName("getReturnValue:"), (void *)&ret);
    return ret;
}

// 把两个类的全部方法落到 ds_info.txt：1.8.49 那次拿到的工厂其实返回 UIImage，
// 需要按真实方法表挑入口，不能再猜。
static void sbStageDumpOnce(void) {
    static int done = 0;
    if (done) return;
    done = 1;
    FILE *f = fopen(SB_HOME_DIR "/ds_info.txt", "w");
    if (!f) return;
    const char *names[2] = { DS_MGR_CLASS, DS_WIN_CLASS };
    for (int k = 0; k < 2; k++) {
        Class c = objc_getClass(names[k]);
        fprintf(f, "[%s] %s\n", names[k], c ? "found" : "MISSING");
        if (!c) continue;
        unsigned n = 0;
        Method *ms = class_copyMethodList(c, &n);
        fprintf(f, "  instance %u\n", n);
        for (unsigned i = 0; i < n && i < 400; i++)
            fprintf(f, "  -%s  %s\n", sel_getName(method_getName(ms[i])), method_getTypeEncoding(ms[i]));
        free(ms);
        unsigned cn = 0;
        Method *cms = class_copyMethodList(object_getClass(c), &cn);
        fprintf(f, "  class %u\n", cn);
        for (unsigned i = 0; i < cn && i < 200; i++)
            fprintf(f, "  +%s  %s\n", sel_getName(method_getName(cms[i])), method_getTypeEncoding(cms[i]));
        free(cms);
    }
    Class wc = objc_getClass(DS_WIN_CLASS);
    if (wc) {
        SEL ctor = sbStageWindowCtorSel();
        fprintf(f, "[ctor] %s\n", ctor ? sel_getName(ctor) : "none");
    }
    fclose(f);
    SBLogSync("STAGE dump wrote ds_info.txt");
}

// 舞台窗口要留住，否则可能被释放（按 MRC 语义，静态持有）
static id g_stageWin = nil;

// 取异常里的一句话原因（全部运行时消息，不写 ObjC 语法）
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

// bundle id → 应用对象（管理器可能只吃 SBApplication；取不到返回 nil，后面退回字符串）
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

// 管理器上那些返回对象的方法里，可能有「舞台容器视图」。
// 1.8.52 实测：窗口建出来了（ctor 命中、setOpen=1、container=1），但 containerView=(nil)、
// 因此看不见；微信反而被构造器一路拉起来了。这一步只做只读探针 + 若找到 UIView 就挂上去。
static const char *g_sbMgrProbe[] = {
    "DS_IIlIllIIlIlllIIlllIIIIIIllIllI",   // 已验证：返回 NSArray（舞台里的 App 列表）
    "DS_IlIIllllIIlIIlIlIllIIIIllIlIll",   // 已验证：nil
    "DS_IIIIIIllIIllIlIlIlIlIlIllllllI",   // 已验证：对象
    "DS_llllIIlIIIlIllIlIIIIIlIIlIIlII",   // 已验证：字典
    "DS_lIIlIIIllIIlIIIIIIIlIIIlIlIlIl",   // 已验证：对象
    "DS_IIIlIlIlIIlllIIlIIIlIIIlIIllII",   // 已验证：数组
    "DS_lIlllIlIIllIlIlIIllIlIIllIlllI",   // 已验证：数组
    // 注意：DS_IllIIIIIIlIIlIIlIlllIIIIIIlIII 在 1.8.54 实测把 SpringBoard 打死，已剔除，勿加回
};

// 「舞台里的 App 列表」条数（只读；这个 getter 已验证安全）
static int sbStageCountApps(id mgr) {
    if (!mgr) return -1;
    SEL s = sel_registerName("DS_IIlIllIIlIlllIIlllIIIIIIllIllI");
    if (!class_getInstanceMethod(object_getClass(mgr), s)) return -1;
    id arr = nil;
    @try { arr = ((id (*)(id, SEL))objc_msgSend)(mgr, s); } @catch (NSException *e) { return -1; }
    if (!arr) return -1;
    if (!class_getInstanceMethod(object_getClass(arr), sel_registerName("count"))) return -1;
    return (int)((unsigned long (*)(id, SEL))objc_msgSend)(arr, sel_registerName("count"));
}

// 管理器上两个「void + 一个对象参数」的方法，最可能是「加入/移出舞台」
static const char *g_sbMgrAddSel[] = {
    "DS_llllIIlIIllIlllIIlIIlIlIIlIllI:",
    "DS_lIlIlllIlllIllIIlIlIlIIIIllllI:",
};

// 依次试；只要列表条数增加就算成功。返回 1=成功 0=都没变化 -1=不可用
static int sbStageAddViaManager(id mgr, const char *bundle) {
    if (!mgr || !bundle || !bundle[0]) return -1;
    int before = sbStageCountApps(mgr);
    SBLogSync("STAGE add before count=%d", before);
    for (unsigned i = 0; i < sizeof(g_sbMgrAddSel) / sizeof(g_sbMgrAddSel[0]); i++) {
        SEL s = sel_registerName(g_sbMgrAddSel[i]);
        if (!class_getInstanceMethod(object_getClass(mgr), s)) {
            SBLogSync("STAGE add %s missing", g_sbMgrAddSel[i]);
            continue;
        }
        @try {
            ((void (*)(id, SEL, id))objc_msgSend)(mgr, s, SBStr(bundle));
            SBLogSync("STAGE add %s called -> count=%d", g_sbMgrAddSel[i], sbStageCountApps(mgr));
        } @catch (NSException *e) {
            SBLogSync("STAGE add %s threw %s", g_sbMgrAddSel[i], sbStageErrText(e));
        }
        int now = sbStageCountApps(mgr);
        if (before >= 0 && now > before) return 1;
    }
    return 0;
}

static id sbStageProbeManager(id mgr) {
    if (!mgr) return nil;
    Class cls = object_getClass(mgr);
    id best = nil;
    for (unsigned i = 0; i < sizeof(g_sbMgrProbe) / sizeof(g_sbMgrProbe[0]); i++) {
        SEL s = sel_registerName(g_sbMgrProbe[i]);
        if (!class_getInstanceMethod(cls, s)) continue;
        id v = nil;
        @try {
            v = ((id (*)(id, SEL))objc_msgSend)(mgr, s);
        } @catch (NSException *e) {
            SBLogSync("STAGE probe %s threw %s", g_sbMgrProbe[i], sbStageErrText(e));
            continue;
        }
        if (!v) { SBLogSync("STAGE probe %s -> (nil)", g_sbMgrProbe[i]); continue; }

        // 1.8.54：不再按类名猜，直接判它是不是 UIView；不是就看它有没有 view 属性
        int isV = sbStageIsView(v);
        SBLogSync("STAGE probe %s -> %s isView=%d sup=%s", g_sbMgrProbe[i],
                  class_getName(object_getClass(v)), isV,
                  class_getSuperclass(object_getClass(v)) ? class_getName(class_getSuperclass(object_getClass(v))) : "-");
        if (isV && !best) best = v;
        if (!isV) {
            SEL sView = sel_registerName("view");
            if (class_getInstanceMethod(object_getClass(v), sView)) {
                id vv = nil;
                @try { vv = ((id (*)(id, SEL))objc_msgSend)(v, sView); } @catch (NSException *e) { vv = nil; }
                SBLogSync("STAGE probe %s.view -> %s isView=%d", g_sbMgrProbe[i],
                          vv ? class_getName(object_getClass(vv)) : "(nil)", sbStageIsView(vv));
                if (vv && sbStageIsView(vv) && !best) best = vv;
            }
        }
    }
    return best;
}

// 对象是不是 UIView（按类名向上找，避免直接引 UIKit 常量）
static int sbStageIsView(id obj) {
    if (!obj) return 0;
    Class c = object_getClass(obj);
    for (int d = 0; c && d < 8; d++) {
        if (strcmp(class_getName(c), "UIView") == 0) return 1;
        c = class_getSuperclass(c);
    }
    return 0;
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

// 用 NSInvocation 调工厂：参数类型不匹配也不会炸进程（必须在主线程调用）
static id sbStageCreate(id mgr, SEL fac, id arg, CGRect frame, int *why) {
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

// ---------------- 主线程作业 ----------------

typedef struct SBStageJob {
    id mgr;
    SEL fac;
    SEL ctor;        // 窗口类构造器（首选）
    Class winCls;
    id argObj;
    char bundle[160];
    CGRect frame;
    id win;
    int used;        // 1=窗口构造器 2=管理器工厂
    int why;
    int rc;          // 0 成功；其它见 SBStageOpen
    int hasOpen, hasVis, hasHid, hasCont;
    int done;
    int abandoned;   // 后台已超时放弃：主线程别再写字段
    pthread_mutex_t mu;
    pthread_cond_t cv;
} SBStageJob;

// 必须在主线程跑：建窗口 + 打开
static void sbStageJobMain(SBStageJob *job) {
    int why = 0;

    // 1.8.55 首选：直接走管理器的「加进舞台」方法，让系统自己建/挂窗口。
    // 1.8.54 实测手动造窗口虽然成功，但 containerView 永远 nil、scene 永远 nil，看不见。
    if (sbStageAddViaManager(job->mgr, job->bundle) == 1) {
        job->used = 3;
        job->rc = 0;
        return;
    }

    // 首选：窗口类自己的 initWithFrame:…:（参数顺序 CGRect, @），不走管理器工厂
    if (job->winCls && job->ctor) {
        id inst = ((id (*)(id, SEL))objc_msgSend)((id)job->winCls, sel_registerName("alloc"));
        if (inst) {
            job->win = sbStageInvokeCtor(inst, job->ctor, job->frame, SBStr(job->bundle), &why);
            SBLogSync("STAGE main ctor(bundle) -> %s why=%d cls=%s",
                      job->win ? "ok" : "nil", why,
                      job->win ? class_getName(object_getClass(job->win)) : "-");
            if (!job->win) {
                why = 0;
                job->win = sbStageInvokeCtor(inst, job->ctor, job->frame, job->argObj, &why);
                SBLogSync("STAGE main ctor(appobj) -> %s why=%d",
                          job->win ? "ok" : "nil", why);
            }
            if (job->win) job->used = 1;
        }
    }

    // 兜底：管理器工厂（1.8.49 实测这条返回的是 UIImage，不是窗口）
    if (!job->win) {
        why = 0;
        if (job->argObj) {
            job->win = sbStageCreate(job->mgr, job->fac, job->argObj, job->frame, &why);
            if (job->win) job->used = 2;
            SBLogSync("STAGE main factory(appobj) -> %s why=%d cls=%s",
                      job->win ? "ok" : "nil", why,
                      job->win ? class_getName(object_getClass(job->win)) : "-");
        }
        if (!job->win) {
            why = 0;
            job->win = sbStageCreate(job->mgr, job->fac, SBStr(job->bundle), job->frame, &why);
            if (job->win) job->used = 2;
            SBLogSync("STAGE main factory(bundle) -> %s why=%d cls=%s",
                      job->win ? "ok" : "nil", why,
                      job->win ? class_getName(object_getClass(job->win)) : "-");
        }
    }
    if (!job->win) { job->why = why; job->rc = 4; return; }

    id win = job->win;
    job->hasOpen = class_getInstanceMethod(object_getClass(win), sel_registerName("setOpen:")) != NULL;
    job->hasVis  = class_getInstanceMethod(object_getClass(win), sel_registerName("setVisible:")) != NULL;
    job->hasHid  = class_getInstanceMethod(object_getClass(win), sel_registerName("setHidden:")) != NULL;
    job->hasCont = class_getInstanceMethod(object_getClass(win), sel_registerName("containerView")) != NULL;
    SBLogSync("STAGE main win=%s setOpen=%d setVisible=%d setHidden=%d container=%d",
              class_getName(object_getClass(win)), job->hasOpen, job->hasVis, job->hasHid, job->hasCont);

    // 能力位之外，再看它内部到底有没有容器/场景/应用对象（缺哪个就打哪个）
    {
        SEL sCont = sel_registerName("containerView");
        SEL sScene = sel_registerName("scene");
        SEL sApp = sel_registerName("application");
        if (job->hasCont && class_getInstanceMethod(object_getClass(win), sCont)) {
            id cv = ((id (*)(id, SEL))objc_msgSend)(win, sCont);
            SBLogSync("STAGE main containerView=%s", cv ? class_getName(object_getClass(cv)) : "(nil)");
        }
        if (class_getInstanceMethod(object_getClass(win), sScene)) {
            id sc = ((id (*)(id, SEL))objc_msgSend)(win, sScene);
            SBLogSync("STAGE main scene=%s", sc ? class_getName(object_getClass(sc)) : "(nil)");
        }
        if (class_getInstanceMethod(object_getClass(win), sApp)) {
            id ap = ((id (*)(id, SEL))objc_msgSend)(win, sApp);
            SBLogSync("STAGE main application=%s", ap ? class_getName(object_getClass(ap)) : "(nil)");
        }
    }

    // 1.8.53：探管理器里的容器视图，若有就挂成窗口的 containerView，并加为子视图
    if (job->hasCont) {
        id cont = sbStageProbeManager(job->mgr);
        SBLogSync("STAGE main container candidate=%s view=%d",
                  cont ? class_getName(object_getClass(cont)) : "(nil)", sbStageIsView(cont));
        if (cont && sbStageIsView(cont)) {
            SEL sSet = sel_registerName("setContainerView:");
            SEL sAdd = sel_registerName("addSubview:");
            if (class_getInstanceMethod(object_getClass(win), sSet)) {
                @try {
                    ((void (*)(id, SEL, id))objc_msgSend)(win, sSet, cont);
                    SBLogSync("STAGE main setContainerView ok");
                } @catch (NSException *e) {
                    SBLogSync("STAGE main setContainerView threw %s", sbStageErrText(e));
                }
            }
            if (sbStageIsView(win) && class_getInstanceMethod(object_getClass(cont), sAdd)) {
                @try {
                    ((void (*)(id, SEL, id))objc_msgSend)(cont, sAdd, win);
                    SBLogSync("STAGE main addSubview ok");
                } @catch (NSException *e) {
                    SBLogSync("STAGE main addSubview threw %s", sbStageErrText(e));
                }
            }
        }
    }

    if (!job->hasOpen) { job->rc = 5; return; }
    @try {
        ((void (*)(id, SEL, BOOL))objc_msgSend)(win, sel_registerName("setOpen:"), YES);
        if (job->hasVis) ((void (*)(id, SEL, BOOL))objc_msgSend)(win, sel_registerName("setVisible:"), YES);
        if (job->hasHid) ((void (*)(id, SEL, BOOL))objc_msgSend)(win, sel_registerName("setHidden:"), NO);
    } @catch (NSException *e) {
        SBLogSync("STAGE main setOpen threw %s", sbStageErrText(e));
        job->rc = 6;
        return;
    }
    job->rc = 0;
}

// 后台把作业丢给主线程，最多等 timeoutMs
static int sbStageJobSchedule(SBStageJob *job, int timeoutMs) {
    if (pthread_main_np()) {           // 已经在主线程：直接干
        sbStageJobMain(job);
        job->done = 1;
        return job->rc;
    }
    CFRunLoopRef rl = CFRunLoopGetMain();
    if (!rl) { job->rc = 9; return 9; }
    CFRunLoopPerformBlock(rl, kCFRunLoopDefaultMode, ^{
        if (job->abandoned) return;    // 后台已经超时，不碰 UI
        sbStageJobMain(job);
        pthread_mutex_lock(&job->mu);
        job->done = 1;
        pthread_cond_signal(&job->cv);
        pthread_mutex_unlock(&job->mu);
    });
    CFRunLoopWakeUp(rl);

    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);
    ts.tv_sec += timeoutMs / 1000;
    ts.tv_nsec += (long)(timeoutMs % 1000) * 1000000L;
    if (ts.tv_nsec >= 1000000000L) { ts.tv_sec += 1; ts.tv_nsec -= 1000000000L; }

    pthread_mutex_lock(&job->mu);
    int got = 0;
    while (!job->done) {
        if (pthread_cond_timedwait(&job->cv, &job->mu, &ts) != 0) break;
        got = job->done;
    }
    got = job->done;
    if (!got) job->abandoned = 1;
    pthread_mutex_unlock(&job->mu);
    if (!got) { job->rc = 9; return 9; }
    return job->rc;
}

// 0=成功；其余为错误码，detail 里带可读原因
int SBStageOpen(const char *appName, char *detail, int dsz) {
    if (detail && dsz > 0) detail[0] = 0;
    if (!appName || !appName[0]) { if (detail) snprintf(detail, (size_t)dsz, "no-name"); return 1; }
    sbStageDumpOnce();   // 第一次调用就把两个类的方法表落盘，便于按真实入口挑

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
    Class winCls = objc_getClass(DS_WIN_CLASS);
    SEL ctor = sbStageWindowCtorSel();

    SBStageJob *job = (SBStageJob *)calloc(1, sizeof(SBStageJob));
    if (!job) { if (detail) snprintf(detail, (size_t)dsz, "no-mem"); return 9; }
    pthread_mutex_init(&job->mu, NULL);
    pthread_cond_init(&job->cv, NULL);
    job->mgr = mgr;
    job->fac = fac;
    job->winCls = winCls;
    job->ctor = ctor;
    job->frame = sbStageScreenRect();
    job->argObj = sbStageAppObj(bundle);
    snprintf(job->bundle, sizeof job->bundle, "%s", bundle);

    SBLogSync("STAGE start app=%s bundle=%s ctor=%s factory=%s main=%d",
              appName, bundle, ctor ? sel_getName(ctor) : "-", sel_getName(fac),
              pthread_main_np() ? 1 : 0);

    int rc = sbStageJobSchedule(job, 3000);
    if (rc == 0) g_stageWin = job->win;

    if (rc == 0) {
        if (detail) snprintf(detail, (size_t)dsz, "win=%s mode=%d open=1 visible=%d",
                             class_getName(object_getClass(job->win)), job->used, job->hasVis);
        SBLogSync("STAGE ok app=%s bundle=%s mode=%d", appName, bundle, job->used);
    } else {
        SBLogSync("STAGE fail rc=%d app=%s bundle=%s why=%d", rc, appName, bundle, job->why);
        if (detail) {
            if (rc == 9) snprintf(detail, (size_t)dsz, "main-timeout (主线程 3 秒没接活)");
            else if (rc == 4) snprintf(detail, (size_t)dsz, "factory-nil why=%d", job->why);
            else if (rc == 5) snprintf(detail, (size_t)dsz, "no-setOpen win=%s",
                                      job->win ? class_getName(object_getClass(job->win)) : "(nil)");
            else if (rc == 6) snprintf(detail, (size_t)dsz, "setOpen-threw");
            else snprintf(detail, (size_t)dsz, "rc=%d", rc);
        }
    }

    // 超时被放弃的作业不释放：主线程稍后还会读它（只判断 abandoned 后直接返回）
    if (!job->abandoned) {
        pthread_mutex_destroy(&job->mu);
        pthread_cond_destroy(&job->cv);
        free(job);
    }
    return rc;
}

int SBStageAvailable(void) {
    Class c = objc_getClass(DS_MGR_CLASS);
    if (!c) return 0;
    if (!sbStageShared()) return 0;
    return sbStageFactorySel() != NULL ? 1 : 0;
}
