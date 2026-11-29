#import "SiriBridge.h"
#include <string.h>
#include <stdlib.h>
#include <unistd.h>
#include <dlfcn.h>
#include <sys/time.h>

//  观察层：1.4.5 起回到“纯观察”，全部转发、不再压任何东西。
//  1.4.2 的三条 hold（丢原生 ACE / 按住超时 / 按住窗口消失）已撤：实测会把 Siri
//  按死在既无事件也不结束的静止态。selftest 已证明本机 AFConnection 上
//  没有 pushResponseWithText: / preSynthTTSWithText:（put=0 pst=0），
//  所以“吞原生回答”不能靠那两条，必须先看原生与自造的时序。

static IMP g_obsCmd = NULL;
static IMP g_obsTimeout = NULL;
static IMP g_obsDisappear = NULL;
static IMP g_obsDidDisappear = NULL;
static IMP g_obsWillAppear = NULL;    // 1.8.70
static IMP g_obsDidAppear = NULL;     // 1.8.70
static IMP g_obsReqEnd = NULL;

static void *g_heldReply = NULL;
static int g_holdGen = 0;   // 1.6.8：区分轮次，防止上一轮的定时器把这一轮的存根提前放行
static void *(*p_blockCopy)(const void *) = NULL;
static void *(*g_heldRelease)(const void *) = NULL;
static int g_swallow = 0;
static volatile int g_siriVis = 0;   // 1.8.48：Siri 面板是否还在屏幕上

int SBSiriVisible(void) { return g_siriVis; }

// 1.6.25：冷却窗。AI 答案提交后，系统可能晚几百毫秒才下发它自己的 SAUIAddViews
// （实测第 2 轮：AI 答案 84766ms，系统 SAUIAddViews 84977ms），这段时间必须继续吞。
static struct timeval g_coolTv;

void SBCoolStart(double secs) {
    gettimeofday(&g_coolTv, NULL);
    long us = (long)(secs * 1000000.0);
    g_coolTv.tv_sec += us / 1000000L;
    g_coolTv.tv_usec += us % 1000000L;
    if (g_coolTv.tv_usec >= 1000000L) { g_coolTv.tv_sec += 1; g_coolTv.tv_usec -= 1000000L; }
    SBLogSync("COOL start %.1fs", secs);
}

BOOL SBCooling(void) {
    if (g_coolTv.tv_sec == 0 && g_coolTv.tv_usec == 0) return NO;
    struct timeval now;
    gettimeofday(&now, NULL);
    if (now.tv_sec < g_coolTv.tv_sec) return YES;
    if (now.tv_sec == g_coolTv.tv_sec && now.tv_usec < g_coolTv.tv_usec) return YES;
    return NO;
}

// 快捷指令分支要用：原生这条 AddViews 到底来没来（来了说明已被我们吞下，
// 此时才安全地提交自己的答案，否则可能和稍后到达的原生回答撞车）。
int SBShimSwallowCount(void) { return g_swallow; }

// 1.5.4 结账：AI 的 AddViews 提交成功后，用存下的原生 reply 收掉这一轮。
void SBFlushHeldReply(void) {
    void *r = g_heldReply;
    g_heldReply = NULL;
    g_holdGen++;   // 作废所有在途的定时器
    if (!r) { SBLogSync("OBS held reply none"); return; }
    SBLogSync("OBS held reply flush");
    if (!g_heldRelease) g_heldRelease = (void *(*)(const void *))dlsym(RTLD_DEFAULT, "_Block_release");
    dispatch_async(dispatch_get_main_queue(), ^{
        ((void (^)(id, id))r)(nil, nil);
        if (g_heldRelease) ((void (*)(const void *))g_heldRelease)(r);
        SBLogSync("OBS held reply done");
    });
}

// _requestDidEnd 是「本轮请求结束」的收尾点，void、无回执，按住它不会悬挂任何东西。
static void sbObsReqEnd(id self, SEL _cmd) {
    if (SBAIPending()) { SBLogSync("OBS hold reqEnd"); return; }
    SBLogSync("OBS reqEnd");
    if (g_obsReqEnd) ((void (*)(id, SEL))g_obsReqEnd)(self, _cmd);
}

// 1.5.0 只读探针：读 reply block 的类型签名 + 命令的 dialogPhase。
// 只读，不吞、不调用 reply、不碰原实现。
static const char *(*p_blockSig)(const void *) = NULL;
static int g_sigDone = 0;
static int g_phaseDone = 0;

static void sbProbeReply(id cmd, id reply) {
    if (!g_sigDone) {
        g_sigDone = 1;
        if (!p_blockSig) p_blockSig = (const char *(*)(const void *))dlsym(RTLD_DEFAULT, "_Block_signature");
        const char *sig = (p_blockSig && reply) ? p_blockSig((const void *)reply) : NULL;
        SBLogSync("SIG reply sig=%s", sig ? sig : "(none)");
    }
}

// 只抓 SAUIAddViews 自己的 dialogPhase / aceId（其它命令没有 dialogPhase，抓了也是 nil）
static void sbProbeAddViews(id cmd) {
    if (g_phaseDone || !cmd) return;
    const char *cn = class_getName(object_getClass(cmd));
    if (!cn || strcmp(cn, "SAUIAddViews")) return;
    g_phaseDone = 1;

    id phase = SBHasSelC(cmd, "dialogPhase") ? SBMsgC(cmd, "dialogPhase") : nil;
    const char *ph = "(nil)";
    if (phase && SBHasSelC(phase, "UTF8String")) {
        const char *s = (const char *)SBMsgC(phase, "UTF8String");
        if (s) ph = s;
    }
    id ace = SBHasSelC(cmd, "aceId") ? SBMsgC(cmd, "aceId") : nil;
    const char *ac = (ace && SBHasSelC(ace, "UTF8String")) ? (const char *)SBMsgC(ace, "UTF8String") : "(nil)";
    SBLogSync("SIG addviews phase=%s", ph);
    SBLogSync("SIG addviews ace=%s", ac ? ac : "(nil)");
}

static void sbObsCmd(id self, SEL _cmd, id cmd, id reply) {
    const char *cn = cmd ? class_getName(object_getClass(cmd)) : "(nil)";
    g_siriVis = 1;
    sbProbeReply(cmd, reply);
    sbProbeAddViews(cmd);

    // AI 在途时：原生最终回答/合成一律不进原实现。
    // 1.5.4：SAUIAddViews 的 reply 不再当场回，改为存起来延后结账 —— 实测「吞+立刻回执」
    // 会让 UI 认为本轮已了结，0.3 秒后 viewWillDisappear；回执挂住则这一轮一直算在途。
    // reply 签名实测 v24@?0@8@16 = void(^)(id, id)，回 (nil, nil) 与参数顺序无关。
    BOOL pend = SBAIPending();
    BOOL cool = SBCooling();
    if ((pend || cool) && cn &&
        (!strcmp(cn, "SAUIAddViews") || !strcmp(cn, "SAPreSynthesizeTTS"))) {
        // 1.6.25：冷却期（AI 答案已经提交过）到的原生命令，吞掉并立刻结账。
        // 这时不能再按 pending 那套「存起来延后回执」——答案已经上屏，按住只会让窗口多挂几秒。
        if (!pend) {
            SBLogSync("OBS cool swallow %s", cn);
            if (reply) ((void (^)(id, id))reply)(nil, nil);
            return;
        }
        SBLogSync("OBS swallow %s", cn);
        if (!strcmp(cn, "SAUIAddViews")) g_swallow++;
        if (reply && !strcmp(cn, "SAUIAddViews")) {
            // 只留最后一条（多相位时以后的为准），旧的直接放行结掉，避免堆积悬挂。
            if (g_heldReply) {
                SBLogSync("OBS held reply replace");
                ((void (^)(id, id))g_heldReply)(nil, nil);
                if (g_heldRelease) ((void (*)(const void *))g_heldRelease)(g_heldReply);
                g_heldReply = NULL;
            }
            if (!p_blockCopy) p_blockCopy = (void *(*)(const void *))dlsym(RTLD_DEFAULT, "_Block_copy");
            g_heldReply = p_blockCopy ? p_blockCopy(reply) : (void *)reply;
            int gen = ++g_holdGen;
            SBLogSync("OBS held reply save copy=%d gen=%d", p_blockCopy ? 1 : 0, gen);
            // 1.5.5 兜底：AI 迟迟不回来（或失败路径没走到）时，12 秒后自己放行回执。
            // 1.6.8：定时器必须带轮次，否则上一轮的 timer 会提前放行这一轮的回执。
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(12 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                if (g_holdGen != gen) {
                    SBLogSync("OBS timeout stale gen=%d now=%d", gen, g_holdGen);
                    return;
                }
                if (g_heldReply) {
                    SBLogSync("OBS held reply timeout");
                    SBFlushHeldReply();
                }
            });
        } else if (reply) {
            ((void (^)(id, id))reply)(nil, nil);
            SBLogSync("OBS swallow reply done");
        }
        return;
    }

    SBLogSync("OBS cmd %s pend=%d cool=%d", cn, SBAIPending() ? 1 : 0, SBCooling() ? 1 : 0);
    if (g_obsCmd) ((void (*)(id, SEL, id, id))g_obsCmd)(self, _cmd, cmd, reply);
}

static void sbObsTimeout(id self, SEL _cmd, id reason) {
    if (reason && SBHasSelC(reason, "UTF8String")) {
        const char *s = (const char *)SBMsgC(reason, "UTF8String");
        if (s) SBLogSync("OBS timeout %s", s);
    } else {
        SBLogSync("OBS timeout (nonstr)");
    }
    if (g_obsTimeout) ((void (*)(id, SEL, id))g_obsTimeout)(self, _cmd, reason);
}

// 1.8.70：面板出现时就把控制器存下来。
// 1.8.69 只在"拦住消失"那一支里存 g_siriVC，可这一次面板根本没走 viewWillDisappear，
// 于是 g_siriVC 一直是 nil，UI siri window hidden=0，窗口没被隐藏，触摸全打在面板上。
static id g_siriVC = nil;   // 1.8.69：最近一次出现的 Siri 界面控制器

static void sbObsWillAppear(id self, SEL _cmd, BOOL animated) {
    g_siriVC = self;
    g_siriVis = 1;
    SBLogSync("OBS viewWillAppear %d", (int)animated);
    if (g_obsWillAppear) ((void (*)(id, SEL, BOOL))g_obsWillAppear)(self, _cmd, animated);
}

static void sbObsDidAppear(id self, SEL _cmd, BOOL animated) {
    g_siriVC = self;
    g_siriVis = 1;
    SBLogSync("OBS viewDidAppear %d", (int)animated);
    if (g_obsDidAppear) ((void (*)(id, SEL, BOOL))g_obsDidAppear)(self, _cmd, animated);
}

static void sbObsDisappear(id self, SEL _cmd, BOOL animated) {
    // 1.8.64：keep_siri 真正接上。任务还在跑（等模型 / 动屏幕 / 交答案）时，
    // Siri 自己收面板会让回灌答案无处上屏，直接按住不让收；任务结束就正常放行。
    // 1.8.69：面板不收了会挡住 App，所以动作期间由 SBCore 调 SBSiriPresentHide 把窗口隐藏。
    int st = SBTaskStateNow();
    if (SBNetKeepSiri() && (SBAIPending() || st != 0)) {
        SBLogSync("OBS disappear suppressed keep=1 pend=%d state=%d", SBAIPending() ? 1 : 0, st);
        g_siriVis = 1;
        g_siriVC = self;
        return;
    }
    SBLogSync("OBS viewWillDisappear %d pend=%d", (int)animated, SBAIPending() ? 1 : 0);
    g_siriVis = 0;
    g_siriVC = nil;
    SBTurnOnScreen(NO);   // 1.6.19 窗口已收，不再接受“停”式打断
    if (g_obsDisappear) ((void (*)(id, SEL, BOOL))g_obsDisappear)(self, _cmd, animated);
}

static void sbObsDidDisappear(id self, SEL _cmd, BOOL animated) {
    SBLogSync("OBS viewDidDisappear %d", (int)animated);
    g_siriVis = 0;
    if (g_obsDidDisappear) ((void (*)(id, SEL, BOOL))g_obsDidDisappear)(self, _cmd, animated);
}

static void sbObsHook(Class cls, const char *sel, IMP rep, IMP *orig, const char *tag) {
    if (!cls) { SBLogSync("OBS %s noclass", tag); return; }
    Method m = class_getInstanceMethod(cls, sel_registerName(sel));
    if (!m) { SBLogSync("OBS %s nomethod", tag); return; }
    *orig = method_getImplementation(m);
    method_setImplementation(m, rep);
    SBLogSync("OBS %s ok", tag);
}

void SBObserveInstall(void) {
    Class conn = objc_getClass("AFConnection");
    sbObsHook(conn, "_handleCommand:reply:", (IMP)sbObsCmd, &g_obsCmd, "cmd");
    sbObsHook(conn, "_invokeRequestTimeoutForReason:", (IMP)sbObsTimeout, &g_obsTimeout, "timeout");
    sbObsHook(conn, "_requestDidEnd", (IMP)sbObsReqEnd, &g_obsReqEnd, "reqEnd");
    Method mre = class_getInstanceMethod(conn, sel_registerName("_requestDidEnd"));
    if (mre) SBLogSync("OBS reqEnd enc=%s", method_getTypeEncoding(mre));
    Class ui = objc_getClass("AFUISiriViewController");
    sbObsHook(ui, "viewWillDisappear:", (IMP)sbObsDisappear, &g_obsDisappear, "disappear");
    sbObsHook(ui, "viewDidDisappear:", (IMP)sbObsDidDisappear, &g_obsDidDisappear, "diddisappear");
    sbObsHook(ui, "viewWillAppear:", (IMP)sbObsWillAppear, &g_obsWillAppear, "willappear");
    sbObsHook(ui, "viewDidAppear:", (IMP)sbObsDidAppear, &g_obsDidAppear, "didappear");
}

// 1.8.69：动作期间隐藏 / 恢复 Siri 面板窗口（不动会话，只动窗口可见性）
// 1.8.71：UIKit 不能在后台线程碰。1.8.70 直接在工作线程里读 vc.view / setHidden:，
// 结果 SpringBoard 被 SIGTRAP 打死（launchctl 显示 -5），日志只留到 TASK 开始那几行。
// 这里统一切回主 run loop（SpringBoard 里 dispatch_async(main) 不执行，用 CFRunLoopPerformBlock）。
static void sbMainPerform(void (^blk)(void)) {
    CFRunLoopPerformBlock(CFRunLoopGetMain(), kCFRunLoopCommonModes, blk);
    CFRunLoopWakeUp(CFRunLoopGetMain());
}

int SBSiriPresentHide(void) {
    if (!g_siriVC) return 0;
    id vc = g_siriVC;
    sbMainPerform(^{
        id view = SBMsgC(vc, "view");
        id win = view ? SBMsgC(view, "window") : nil;
        if (!win) return;
        SBLogSync("OBS window hide cls=%s lvl=%.0f", object_getClassName(win),
                  ((double (*)(id, SEL))objc_msgSend)(win, sel_registerName("windowLevel")));
        ((void (*)(id, SEL, BOOL))objc_msgSend)(win, sel_registerName("setHidden:"), YES);
    });
    return 1;
}

int SBSiriPresentShow(void) {
    if (!g_siriVC) return 0;
    id vc = g_siriVC;
    sbMainPerform(^{
        id view = SBMsgC(vc, "view");
        id win = view ? SBMsgC(view, "window") : nil;
        if (!win) return;
        ((void (*)(id, SEL, BOOL))objc_msgSend)(win, sel_registerName("setHidden:"), NO);
    });
    return 1;
}

// ---- 只读 selftest：把 AFConnection 的完整方法表摊开 ----
//  不新增任何方法、不改 IMP、不碰 delegate。
void SBSelfTestDump(const char *tag) {
    Class c = objc_getClass("AFConnection");
    SBLogSync("ST[%s] proc=%s pid=%d cls=%p", tag, getprogname(), (int)getpid(), (void *)c);
    if (!c) { SBLogSync("ST[%s] cls nil", tag); return; }

    unsigned int n = 0;
    Method *ms = class_copyMethodList(c, &n);
    SBLogSync("ST[%s] count=%u", tag, n);

    for (unsigned i = 0; i < n; i++) {
        const char *nm = sel_getName(method_getName(ms[i]));
        if (!nm) continue;
        SBLog("ST[%s] #%u %s", tag, i, nm);
    }
    free(ms);

    Method p = class_getInstanceMethod(c, sel_registerName("pushResponseWithText:"));
    Method q = class_getInstanceMethod(c, sel_registerName("preSynthTTSWithText:"));
    SBLogSync("ST[%s] put=%d pst=%d", tag, p ? 1 : 0, q ? 1 : 0);
}
