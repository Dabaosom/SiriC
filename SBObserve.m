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

// 1.8.85：这一轮交给系统原生处理（开 App / 回桌面）时必须清掉冷却，
// 否则上一轮 AI 答案留下的冷却窗会把系统这条原生回答一起吞掉 —— 用户眼里就是「没声音」。
void SBCoolClear(void) {
    g_coolTv.tv_sec = 0;
    g_coolTv.tv_usec = 0;
}

// 快捷指令分支要用：原生这条 AddViews 到底来没来（来了说明已被我们吞下，
// 此时才安全地提交自己的答案，否则可能和稍后到达的原生回答撞车）。
int SBShimSwallowCount(void) { return g_swallow; }

// 1.8.94：入站改写用的扣件。
// 出站塞 AddViews 只能上屏、不出声 —— assistantd 不把客户端自造的命令当「回答」去朗读。
// 真正既显示又念的是系统自己那条入站 SAUIAddViews。所以 AI 在途时把它连 reply 一起扣住，
// 等答案回来改写内容，再原样交给原实现：走原生渲染 + 原生 TTS，声音自然有。
static id g_holdCmd = nil;     // 被扣住的原生 SAUIAddViews
static id g_holdConn = nil;    // 它所属的 AFConnection
static SEL g_holdSel;
static int g_holdFired = 0;    // 本轮是否已经用改写路径放过

// 1.5.4 结账：AI 的 AddViews 提交成功后，用存下的原生 reply 收掉这一轮。
void SBFlushHeldReply(void) {
    void *r = g_heldReply;
    g_heldReply = NULL;
    g_holdGen++;   // 作废所有在途的定时器
    id cmd = g_holdCmd;
    id conn = g_holdConn;
    g_holdCmd = nil;
    g_holdConn = nil;
    if (cmd) {
        if (!g_holdSel) g_holdSel = sel_registerName("_handleCommand:reply:");
        // 没走到改写就结账 —— 别把原生回答连命令一起吞掉，原样放行让系统自己念。
        SBLogSync("OBS flush pass native");
        dispatch_async(dispatch_get_main_queue(), ^{
            if (g_obsCmd) ((void (*)(id, SEL, id, id))g_obsCmd)(conn, g_holdSel, cmd, r);
            else if (r) ((void (^)(id, id))r)(nil, nil);
            SBMsgC(cmd, "release");
            SBMsgC(conn, "release");
            if (r && g_heldRelease) ((void (*)(const void *))g_heldRelease)(r);
            SBLogSync("OBS flush pass done");
        });
        return;
    }
    if (!r) { SBLogSync("OBS held reply none"); return; }
    SBLogSync("OBS held reply flush");
    if (!g_heldRelease) g_heldRelease = (void *(*)(const void *))dlsym(RTLD_DEFAULT, "_Block_release");
    dispatch_async(dispatch_get_main_queue(), ^{
        ((void (^)(id, id))r)(nil, nil);
        if (g_heldRelease) ((void (*)(const void *))g_heldRelease)(r);
        SBLogSync("OBS held reply done");
    });
}

// 1.8.94：把扣住的原生 SAUIAddViews 改成我们的答案再放行。
// 成功返回 1（调用方不再走出站提交）；没扣到命令返回 0（回落老路径）。
int SBObsRewriteHeld(id text, id speak) {
    id cmd = g_holdCmd;
    id conn = g_holdConn;
    void *r = g_heldReply;
    g_holdCmd = nil;
    g_holdConn = nil;
    g_heldReply = NULL;
    g_holdGen++;
    if (!cmd || !text) {
        // 扣件不在：把资源还回去，交给调用方走出站
        if (cmd) {
            SBLogSync("OBS rewrite no-text pass");
            dispatch_async(dispatch_get_main_queue(), ^{
                if (g_obsCmd) ((void (*)(id, SEL, id, id))g_obsCmd)(conn, g_holdSel, cmd, r);
                else if (r) ((void (^)(id, id))r)(nil, nil);
                SBMsgC(cmd, "release");
                SBMsgC(conn, "release");
                if (r && g_heldRelease) ((void (*)(const void *))g_heldRelease)(r);
            });
        }
        return 0;
    }
    if (!g_heldRelease) g_heldRelease = (void *(*)(const void *))dlsym(RTLD_DEFAULT, "_Block_release");
    if (!g_obsCmd) { SBLogSync("OBS rewrite no-orig"); return 0; }
    if (!g_holdSel) g_holdSel = sel_registerName("_handleCommand:reply:");

    // 换掉内容：气泡文本、朗读文本、视图数组三者一起换，缺一个都会出现「字是新声是旧」。
    id view = SBNewC("SAUIAssistantUtteranceView");
    if (view) {
        SBSetC(view, "setText:", text);
        // 2026-12-11：这里必须为 nil。之前写的是 speak ? speak : text，
        // 于是系统放行后按 speakableText 再念一遍，本地 SBTTSSpeak 也念一遍，
        // 同一句话响两遍（用户听到的「两个声音」就是这么来的）。
        // _setShouldSpeak:NO 在这台 iOS 17 上拦不住朗读，只有文本为空才真不念。
        SBSetC(view, "setSpeakableText:", nil);
        SBLogSync("OBS rewrite speak=nil");
        if (!SBSetC(cmd, "setViews:", SBArr1(view))) SBLogSync("OBS rewrite setViews fail");
        SBMsgC(view, "release");
    } else {
        SBLogSync("OBS rewrite view nil");
    }
    SBSetC(cmd, "setDialogPhase:", SBStr("Completion"));
    // 1.8.199：这里从 YES 改成 NO。
    // 历史：1.8.151 为了让「改写后的原生那条」念出声，把 shouldSpeak 扳成 YES；
    // 但 sbSayRun 第一步已经用 AVSpeech（SBTTSSpeak）念过一遍，两处一起响 = 双声，
    // 且内容相同（都是我们的文本），用户听到的就是「一样的两遍」。
    // 现在统一口径：声音只由 SBTTSSpeak 出，原生这条只上屏。
    if (conn && SBHasSelC(conn, "_setShouldSpeak:")) {
        static void *p_send2 = NULL;
        if (!p_send2) p_send2 = dlsym(RTLD_DEFAULT, "objc_msgSend");
        if (p_send2) {
            ((void (*)(id, SEL, BOOL))p_send2)(conn, sel_registerName("_setShouldSpeak:"), NO);
            SBLogSync("OBS rewrite shouldSpeak=NO");
        }
    }
    if (conn && SBHasSelC(conn, "_tellDelegateShouldSpeakChanged:")) {
        static void *p_send3 = NULL;
        if (!p_send3) p_send3 = dlsym(RTLD_DEFAULT, "objc_msgSend");
        if (p_send3) ((void (*)(id, SEL, BOOL))p_send3)(conn, sel_registerName("_tellDelegateShouldSpeakChanged:"), NO);
    }
    g_holdFired = 1;
    SBLogSync("OBS rewrite held ok");

    dispatch_async(dispatch_get_main_queue(), ^{
        ((void (*)(id, SEL, id, id))g_obsCmd)(conn, g_holdSel, cmd, r);
        SBMsgC(cmd, "release");
        SBMsgC(conn, "release");
        if (r && g_heldRelease) ((void (*)(const void *))g_heldRelease)(r);
        SBLogSync("OBS rewrite pass done");
    });
    return 1;
}

int SBObsHeldAlive(void) {
    return g_holdCmd ? 1 : 0;
}

// _requestDidEnd 是「本轮请求结束」的收尾点，void、无回执，按住它不会悬挂任何东西。
static void sbObsReqEnd(id self, SEL _cmd) {
    if (SBAIPending()) { SBLogSync("OBS hold reqEnd"); return; }
    if (SBListenKeepActive()) { SBLogSync("OBS reqEnd held by listen keep"); return; }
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

// 1.8.158：扣住的原生回答续期。AI 还在跑就再等一轮，不再到点就放行。
static void sbHoldTick(int gen, int n) {
    if (g_holdGen != gen) { SBLogSync("OBS tick stale gen=%d now=%d", gen, g_holdGen); return; }
    if (!g_heldReply) return;
    if (SBAIPending() && n < 40) {
        SBLogSync("OBS tick keep n=%d", n);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(12 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ sbHoldTick(gen, n + 1); });
        return;
    }
    SBLogSync("OBS held reply timeout");
    SBFlushHeldReply();
}

// 2026-12-11：从入站命令里捞可朗读文本（SAUIAssistantUtteranceView.speakableText 等）。
// 用于「原生一律不发声、改由本地 Yue 念」的统一出声策略。
static void *p_obsSend = NULL;
static const char *sbObsAceText(id cmd, char *buf, int sz) {
    buf[0] = 0;
    if (!cmd || !SBHasSelC(cmd, "views")) return buf;
    id views = SBMsgC(cmd, "views");
    if (!views || !SBHasSelC(views, "count")) return buf;
    if (!p_obsSend) p_obsSend = dlsym(RTLD_DEFAULT, "objc_msgSend");
    if (!p_obsSend) return buf;
    unsigned long n = ((unsigned long (*)(id, SEL))p_obsSend)(views, sel_registerName("count"));
    if (n > 4) n = 4;
    for (unsigned long i = 0; i < n; i++) {
        id v = ((id (*)(id, SEL, unsigned long))p_obsSend)(views, sel_registerName("objectAtIndex:"), i);
        if (!v) continue;
        static const char *sels[] = { "speakableText", "speechText", "text", NULL };
        for (int k = 0; sels[k]; k++) {
            if (!SBHasSelC(v, sels[k])) continue;
            id s = ((id (*)(id, SEL))p_obsSend)(v, sel_registerName(sels[k]));
            if (!s || !SBHasSelC(s, "UTF8String")) continue;
            const char *u = (const char *)((const char *(*)(id, SEL))p_obsSend)(s, sel_registerName("UTF8String"));
            if (!u || !*u) continue;
            int len = (int)strlen(u);
            if (len > sz - 1) len = sz - 1;
            memcpy(buf, u, (size_t)len);
            buf[len] = 0;
            return buf;
        }
    }
    return buf;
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
        if (!strcmp(cn, "SAUIAddViews")) {
            g_swallow++;
            // 1.8.94：连命令一起扣住，等 AI 答案回来改写再放行。
            if (g_holdCmd) SBMsgC(g_holdCmd, "release");
            g_holdCmd = SBMsgC(cmd, "retain");
            if (g_holdConn) SBMsgC(g_holdConn, "release");
            g_holdConn = SBMsgC(self, "retain");
            g_holdSel = _cmd;
            SBLogSync("OBS hold cmd=%p", (void *)g_holdCmd);
        }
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
            // 1.8.148：fresh 播报 —— 待播文本已在手，扣住即改写放行。
            // 这一条走的是原实现的原生渲染 + 原生 TTS，所以会真的念出来。
            const char *ft = SBSpeakFreshText();
            if (ft && *ft) {
                SBLogSync("OBS fresh hit len=%lu", (unsigned long)strlen(ft));
                id t2 = SBStr(ft);
                SBSpeakFreshClear();
                if (t2 && SBObsRewriteHeld(t2, t2)) {
                    SBLogSync("OBS fresh rewrite ok");
                    return;
                }
                SBLogSync("OBS fresh rewrite fail");
            }
            // 1.5.5 兜底：AI 迟迟不回来（或失败路径没走到）时，12 秒后自己放行回执。
            // 1.6.8：定时器必须带轮次，否则上一轮的 timer 会提前放行这一轮的回执。
            // 1.8.158：AI 还在跑（长任务 30~60 秒很常见）就不能放行 —— SBFlushHeldReply
            // 会把原生回答原样交给系统念出来，用户就听到「原生 + 本地」两个声音。
            // 改成 pending 期间每 12 秒续期一次，最多续 40 次（8 分钟）兜底。
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(12 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{ sbHoldTick(gen, 1); });
        } else if (reply) {
            ((void (^)(id, id))reply)(nil, nil);
            SBLogSync("OBS swallow reply done");
        }
        return;
    }

    // 2026-12-11：统一出声。唤醒应答（「嗯」「在呢」）、短确认、系统卡片这些
    // 入站 SAUIAddViews 仍走原生 TTS，音色不受控。这里一律关掉原生朗读，
    // 把它的文本用本地 Yue 念一遍 —— 全机只留一个声音。
    if (cn && !strcmp(cn, "SAUIAddViews")) {
        char tbuf[1024];
        sbObsAceText(cmd, tbuf, sizeof(tbuf));
        id ph = SBHasSelC(cmd, "dialogPhase") ? SBMsgC(cmd, "dialogPhase") : nil;
        const char *phs = (ph && SBHasSelC(ph, "UTF8String"))
            ? (const char *)SBMsgC(ph, "UTF8String") : "-";
        SBLogSync("OBS say mute phase=%s text=%s", phs ? phs : "-", tbuf[0] ? tbuf : "(none)");
        if (!p_obsSend) p_obsSend = dlsym(RTLD_DEFAULT, "objc_msgSend");
        if (p_obsSend && SBHasSelC(self, "_setShouldSpeak:")) {
            ((void (*)(id, SEL, BOOL))p_obsSend)(self, sel_registerName("_setShouldSpeak:"), NO);
        }
        if (p_obsSend && SBHasSelC(self, "_tellDelegateShouldSpeakChanged:")) {
            ((void (*)(id, SEL, BOOL))p_obsSend)(self, sel_registerName("_tellDelegateShouldSpeakChanged:"), NO);
        }
        if (tbuf[0]) SBTTSSpeak(tbuf);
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
    if (SBListenKeepActive()) { SBLogSync("OBS timeout held by listen keep"); return; }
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
    // 1.8.76：面板一出现就报一下结果仓里还有几条没展示，为下一步"回放"提供依据
    SBLogSync("RES on panel appear pend=%d", SBResultPending());
    if (g_obsDidAppear) ((void (*)(id, SEL, BOOL))g_obsDidAppear)(self, _cmd, animated);
}

// 1.8.72：撤掉隐藏窗口（会把 Siri 主线程卡死）。改成抓住 SiriPresentationViewController，
// 为"动作跑完后重新把面板拉起来"做准备——先只做捕获与就绪日志，不调用呈现。
static id g_presentVC = nil;
static IMP g_obsPvcDidLoad = NULL;
static IMP g_obsPvcPresent = NULL;
static IMP g_obsPvcState = NULL;
static volatile long g_pvcStateNow = -1;   // 1.8.75：最近一次 setPresentationState: 的状态值，仅观测

static int g_reviveN = 0;      // 1.8.211：保活期内重开音频会话的次数
static time_t g_reviveAt = 0;

static void sbObsPvcState(id self, SEL _cmd, long state) {
    g_presentVC = self;
    // 1.8.210：保活期间不许进 4(dismissing)/5(dismissed)。
    // 19:43:27 实测：状态改回 2 之后界面确实不走，但 ASR 音频会话在激活后第 8 秒自己停了，
    // 麦克风不听了 —— 所以光拦 UI 没用，必须连着把会话重开。
    // 1.8.211：拦 4/5 的同时，200ms 后补一次 SBSiriActivate，把录音通道重新打开；
    // 保活期内最多补 8 次（约 25 秒），不会无限循环。
    if ((state == 4 || state == 5) && SBListenKeepActive()) {
        g_pvcStateNow = 2;
        time_t now = time(NULL);
        if (now - g_reviveAt > 30) { g_reviveN = 0; g_reviveAt = now; }
        // 1.8.212：只补 1 次。上一版补 8 次，面板被连续拉起 8 遍，看着就是「一直重复起来」。
        int rev = (g_reviveN < 1) ? ++g_reviveN : 0;
        SBLogSync("OBS pvc state=%ld held -> 2 revive=%d", state, rev);
        if (g_obsPvcState) ((void (*)(id, SEL, long))g_obsPvcState)(self, _cmd, 2);
        if (rev) {
            // 1.8.217：正在播报时绝不激活。20:15:02 播报才起 0.8 秒，revive 就把 Siri 拉起来，
            // 音频会话被抢，听起来就是「先出现监听、然后才开始念」。播报期间只拦状态，
            // 激活留给播报结束后那条线程。
            if (SBTTSSpeaking()) {
                SBLogSync("LISTEN revive skipped: still speaking");
            } else {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.2 * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{
                    if (SBListenKeepActive() && !SBTTSSpeaking()) {
                        SBLogSync("LISTEN revive #%d", rev);
                        SBSiriActivate();
                    }
                });
            }
        }
        return;
    }
    g_pvcStateNow = state;
    SBLogSync("OBS pvc state=%ld", state);
    if (g_obsPvcState) ((void (*)(id, SEL, long))g_obsPvcState)(self, _cmd, state);
}

static void sbObsPvcDidLoad(id self, SEL _cmd) {
    g_presentVC = self;
    SBLogSync("OBS pvc didLoad cls=%s", object_getClassName(self));
    if (g_obsPvcDidLoad) ((void (*)(id, SEL))g_obsPvcDidLoad)(self, _cmd);
}

// 1.8.100：系统真实唤醒时传进来的两个对象，retain 存一份当模板。
// 1.8.99 实测：opts 是 SiriPresentationOptions{rotationStyle=2,requestSource=8}，
// req 是 SASRequestOptions{requestSource=SASRequestSourceVoice}。
// 重开面板直接复用它们，不自己 alloc/init 造 —— 枚举值全对，还省得猜。
static id g_lastPpvOpts = nil;
static id g_lastReqOpts = nil;

static void sbObsObjBrief(const char *tag, id o) {
    if (!o) { SBLogSync("OBS %s nil", tag); return; }
    const char *cn = object_getClassName(o);
    id d = nil;
    if ([o respondsToSelector:@selector(description)]) d = [o description];
    char buf[300];
    buf[0] = 0;
    if (d && [d isKindOfClass:[NSString class]]) {
        const char *ds = [d UTF8String];
        snprintf(buf, sizeof buf, "%.240s", ds ? ds : "");
    }
    SBLogSync("OBS %s cls=%s desc=%s", tag, cn ? cn : "?", buf);
}

static void sbObsPvcPresent(id self, SEL _cmd, id opts, id req) {
    g_presentVC = self;
    SBLogSync("OBS pvc present opts=%d req=%d", opts ? 1 : 0, req ? 1 : 0);
    sbObsObjBrief("pvc opts", opts);
    sbObsObjBrief("pvc req", req);
    if (opts && opts != g_lastPpvOpts) { [g_lastPpvOpts release]; g_lastPpvOpts = [opts retain]; }
    if (req && req != g_lastReqOpts) { [g_lastReqOpts release]; g_lastReqOpts = [req retain]; }
    if (g_obsPvcPresent) ((void (*)(id, SEL, id, id))g_obsPvcPresent)(self, _cmd, opts, req);
}

int SBSiriPVCReady(void) { return g_presentVC ? 1 : 0; }

// 1.8.75：只读。返回最近一次 setPresentationState: 的值（-1 表示还没被调过）。
// 用途：区分"面板真的走了"和"面板在退场中或只是窗口没消失"，只打日志，不参与判断。
long SBSiriPVCStateNow(void) { return g_pvcStateNow; }

static void sbObsDisappear(id self, SEL _cmd, BOOL animated) {
    if (SBListenKeepActive()) { SBLogSync("OBS disappear held by listen keep"); return; }
    SBLogSync("OBS viewWillDisappear %d pend=%d", (int)animated, SBAIPending() ? 1 : 0);
    g_siriVis = 0;
    g_siriVC = nil;
    SBTurnOnScreen(NO);   // 1.6.19 窗口已收，不再接受“停”式打断
    if (g_obsDisappear) ((void (*)(id, SEL, BOOL))g_obsDisappear)(self, _cmd, animated);
}

static void sbObsDidDisappear(id self, SEL _cmd, BOOL animated) {
    if (SBListenKeepActive()) { SBLogSync("OBS didDisappear held by listen keep"); return; }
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
    // 1.8.73：viewDidLoad 是 UIViewController 的继承方法，直接换 IMP 会把"所有" VC 的
    // viewDidLoad 都劫持掉（1.8.72 日志里 SBHLibraryCategoryIconViewController 也在打），
    // 撤掉，只留 SiriPresentationViewController 自己独有的两个入口。
    Class pvc = objc_getClass("SiriPresentationViewController");
    sbObsHook(pvc, "presentationRequestedWithPresentationOptions:requestOptions:",
              (IMP)sbObsPvcPresent, &g_obsPvcPresent, "pvcPresent");
    sbObsHook(pvc, "setPresentationState:", (IMP)sbObsPvcState, &g_obsPvcState, "pvcState");
}

// 1.8.69：动作期间隐藏 / 恢复 Siri 面板窗口（不动会话，只动窗口可见性）
// 1.8.74：动作跑完后如果 Siri 面板已经收了，就用抓到的 SiriPresentationViewController
// 重新请求一次呈现。只在主 run loop 上调，避免又踩 UIKit 主线程断言。
int SBSiriReopenPanel(void) {
    if (!g_presentVC) return 0;
    id vc = g_presentVC;
    SBLogSync("OBS reopen request cap=%d", (g_lastPpvOpts && g_lastReqOpts) ? 1 : 0);
    CFRunLoopPerformBlock(CFRunLoopGetMain(), kCFRunLoopCommonModes, ^{
        id opts = g_lastPpvOpts;
        id req = g_lastReqOpts;
        if (!opts || !req) {
            // 兜底：没抓到系统模板时，按 1.8.99 抓到的真实值造一份
            // （rotationStyle=2 MatchContextOrientation，requestSource=8）
            SBLogSync("OBS reopen nocap fallback");
            Class optCls = objc_getClass("SiriPresentationOptions");
            if (optCls) {
                id o2 = ((id (*)(id, SEL))objc_msgSend)(
                    ((id (*)(id, SEL))objc_msgSend)((id)optCls, sel_registerName("alloc")),
                    sel_registerName("init"));
                if (o2 && SBHasSelC(o2, "initWithWakeScreen:hideOtherWindowsDuringAppearance:rotationStyle:requestSource:")) {
                    o2 = ((id (*)(id, SEL, BOOL, BOOL, long, long))objc_msgSend)(
                        o2, sel_registerName("initWithWakeScreen:hideOtherWindowsDuringAppearance:rotationStyle:requestSource:"),
                        YES, NO, 2L, 8L);
                }
                opts = o2;
            }
        }
        BOOL ok = vc ? [(id)vc respondsToSelector:sel_registerName("presentationRequestedWithPresentationOptions:requestOptions:")] : NO;
        SBLogSync("OBS reopen call opts=%d req=%d ok=%d", opts ? 1 : 0, req ? 1 : 0, ok ? 1 : 0);
        if (vc && ok) {
            ((void (*)(id, SEL, id, id))objc_msgSend)(vc,
                sel_registerName("presentationRequestedWithPresentationOptions:requestOptions:"), opts, req);
        }
    });
    CFRunLoopWakeUp(CFRunLoopGetMain());
    return 1;
}

// 1.8.72：1.8.69~1.8.71 的"隐藏 SBAssistantWindow"已验证会把 Siri 主线程卡死
// （SpringBoard 先后被 SIGTRAP/-9 杀掉），整段撤掉。这里只保留状态查询，不碰任何视图。
int SBSiriPresentVisibleState(void) { return g_siriVis; }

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
