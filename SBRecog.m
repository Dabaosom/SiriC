#import "SiriBridge.h"
#include <string.h>
#include <stdio.h>

//  L1：先调原实现，再取文本。
//  SASSpeechRecognized 上有 af_bestTextInterpretation；其 recognition 指向 SASRecognition，
//  那里才有 phrases→interpretations→tokens→text（逆向 0x1af20，空格拼接）。

static SBTextFn g_textFn = NULL;
static IMP g_origRec = NULL;
static IMP g_origDel = NULL;
static id  g_lastRec = nil;     // 1.8.107：最近一次识别对象（SBOnText 里取多候选用）

void SBSetTextFunc(SBTextFn fn) { g_textFn = fn; }

static id sbGet(id obj, const char *sel) {
    if (!obj) return nil;
    if (!SBHasSelC(obj, sel)) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(obj, sel_registerName(sel));
}

static unsigned long sbCount(id arr) {
    if (!SBClassIs(arr, "NSArray")) return 0;
    return ((unsigned long (*)(id, SEL))objc_msgSend)(arr, sel_registerName("count"));
}

static id sbAt(id arr, unsigned long i) {
    return ((id (*)(id, SEL, unsigned long))objc_msgSend)(arr, sel_registerName("objectAtIndex:"), i);
}

// SASRecognition → phrases → interpretations → tokens → text，空格拼接
static id SBTextFromRecognition(id rec) {
    if (!rec) return nil;
    id phrases = sbGet(rec, "phrases");
    unsigned long np = sbCount(phrases);
    if (!np) return nil;

    Class msCls = objc_getClass("NSMutableString");
    id out = ((id (*)(id, SEL))objc_msgSend)((id)msCls, sel_registerName("string"));
    BOOL first = YES;

    for (unsigned long i = 0; i < np; i++) {
        id phrase = sbAt(phrases, i);
        id interps = sbGet(phrase, "interpretations");
        unsigned long ni = sbCount(interps);
        for (unsigned long j = 0; j < ni; j++) {
            id interp = sbAt(interps, j);
            id tokens = sbGet(interp, "tokens");
            unsigned long nt = sbCount(tokens);
            for (unsigned long k = 0; k < nt; k++) {
                id tok = sbAt(tokens, k);
                id s = sbGet(tok, "text");
                const char *cs = s ? (const char *)SBMsgC(s, "UTF8String") : NULL;
                if (!cs || !*cs) continue;
                if (!first) ((void (*)(id, SEL, id))objc_msgSend)(
                    out, sel_registerName("appendString:"), SBStr(" "));
                ((void (*)(id, SEL, id))objc_msgSend)(
                    out, sel_registerName("appendString:"), s);
                first = NO;
            }
        }
    }
    if (first) return nil;
    return out;
}

static id SBTextFrom(id recognized) {
    if (!recognized) return nil;

    SBLog("S3 try best");
    id best = sbGet(recognized, "af_bestTextInterpretation");
    SBLog("S3 best=%p", (void *)best);
    if (SBClassIs(best, "NSString")) {
        const char *b = (const char *)SBMsgC(best, "UTF8String");
        if (b && *b) return best;
    }

    SBLog("S3 try recognition");
    id rec = sbGet(recognized, "recognition");
    SBLog("S3 rec=%p", (void *)rec);
    id t = SBTextFromRecognition(rec);
    SBLog("S3 chain=%p", (void *)t);
    return t;
}

static void sbRec(id self, SEL _cmd, id recognition) {
    if (g_origRec) ((void (*)(id, SEL, id))g_origRec)(self, _cmd, recognition);
    SBSetLastRecognized(recognition);
#if SB_STAGE >= 2
    Class cls = object_getClass(recognition);
    SBLog("R2 cls=%s", cls ? class_getName(cls) : "(nil)");
    id t = SBTextFrom(recognition);
    if (t && g_textFn) {
        const char *cs = (const char *)SBMsgC(t, "UTF8String");
        SBLog("R2 text len=%lu", cs ? (unsigned long)strlen(cs) : 0UL);
#if SB_STAGE >= 4 && SB_PROBE_SUBMIT
        // 探针（已验证通过，默认关闭）：识别回调内直接提交一条 ACE
        SBLogSync("PROBE in-callback submit");
        id cmd = SBAceAddViews(t);
        SBLogSync("PROBE ace=%p", (void *)cmd);
        if (cmd) SBSubmitAce(cmd, self);
        SBLogSync("PROBE returned");
#endif
        if (cs && *cs) g_textFn(t, self);
    }
#else
    SBLog("RECOG hit recog=%p conn=%p", (void *)recognition, (void *)self);
#endif
}

static id SBConnectionFromIvars(id obj) {
    unsigned int n = 0;
    Ivar *ivars = class_copyIvarList(object_getClass(obj), &n);
    id found = nil;
    for (unsigned i = 0; i < n && !found; i++) {
        id v = object_getIvar(obj, ivars[i]);
        if (v && strcmp(class_getName(object_getClass(v)), "AFConnection") == 0) found = v;
    }
    free(ivars);
    return found;
}

static void sbDel(id self, SEL _cmd, id recognition) {
    if (g_origDel) ((void (*)(id, SEL, id))g_origDel)(self, _cmd, recognition);
    SBSetLastRecognized(recognition);
#if SB_STAGE >= 2
    id t = SBTextFrom(recognition);
    if (t && g_textFn) g_textFn(t, SBConnectionFromIvars(self));
#else
    SBLog("RECOG del hit recog=%p del=%p", (void *)recognition, (void *)self);
#endif
}

// ===== 1.8.107：多候选 =====
// 系统 ASR 一般给多条候选（同一句被听成几个版本），以前只取 best 一条，
// best 一错就整句判错。这里把 best + 每个 interpretation 都收成一条候选。
void SBSetLastRecognized(id recognized) { g_lastRec = recognized; }

static int sbPushCand(char out[][192], int n, int max, const char *s) {
    if (!s || !*s || n >= max) return n;
    for (int i = 0; i < n; i++) if (!strcmp(out[i], s)) return n;
    snprintf(out[n], 192, "%s", s);
    return n + 1;
}

static int sbCandFromInterp(id interp, char *buf, int sz) {
    if (!interp) return 0;
    id tokens = sbGet(interp, "tokens");
    unsigned long nt = sbCount(tokens);
    int used = 0;
    for (unsigned long k = 0; k < nt && used < sz - 2; k++) {
        id tok = sbAt(tokens, k);
        id s = sbGet(tok, "text");
        const char *cs = s ? (const char *)SBMsgC(s, "UTF8String") : NULL;
        if (!cs || !*cs) continue;
        used += snprintf(buf + used, (size_t)(sz - used), "%s%s", used ? " " : "", cs);
    }
    return used;
}

int SBLastCandidateTexts(char out[][192], int max) {
    if (!out || max <= 0) return 0;
    int n = 0;
    id rec = g_lastRec;
    if (!rec) return 0;

    id best = sbGet(rec, "af_bestTextInterpretation");
    if (SBClassIs(best, "NSString")) {
        n = sbPushCand(out, n, max, (const char *)SBMsgC(best, "UTF8String"));
    }

    id rc = sbGet(rec, "recognition");
    id phrases = sbGet(rc, "phrases");
    unsigned long np = sbCount(phrases);
    for (unsigned long i = 0; i < np && n < max; i++) {
        id phrase = sbAt(phrases, i);
        id interps = sbGet(phrase, "interpretations");
        unsigned long ni = sbCount(interps);
        for (unsigned long j = 0; j < ni && n < max; j++) {
            char buf[192];
            if (sbCandFromInterp(sbAt(interps, j), buf, (int)sizeof buf) > 0) {
                n = sbPushCand(out, n, max, buf);
            }
        }
    }
    SBLog("CAND n=%d", n);
    return n;
}

// ===== 1.8.107：文本请求入口（打字 / Type-to-Siri）=====
// 只读扫描：把 AFConnection / SiriUISiriSession 上所有「疑似文本入口」的方法名打出来，
// 不做 swizzle。拿到真实名字后再精确挂，避免盲挂导致 SpringBoard 崩。
static int sbInterestingSel(const char *sn) {
    static const char *K[] = {
        "Text", "text", "SpeechRecogni", "Recognition", "startRequest", "StartRequest",
        "sendCommand", "SendCommand", "RequestWithInfo", "RequestWithOptions", NULL
    };
    for (int i = 0; K[i]; i++) {
        if (strstr(sn, K[i])) {
            // 排除明显无关的（observe value 之类）
            if (strstr(sn, "observeValueForKeyPath")) return 0;
            return 1;
        }
    }
    return 0;
}

// ===== 1.8.107：文本请求接管 =====
// 设备实测 AFConnection 上的真实入口（type=v24@0:8@16）：
//   startRequestWithText:            ← Type-to-Siri 打字请求走这条
//   startRequestWithInfo:            / startRequestWithAceCommand:
// 以前只挂语音识别回调，打字和部分短句根本不经过那里，插件看不到。
// 现在挂 startRequestWithText:：先抽文本，本地手势能处理就吞掉（不让系统去猜联系人），
// 处理不了再原样放行给系统，行为不变。
static IMP g_origTxT = NULL;

static const char *sbArgText(id arg, char *buf, int sz) {
    if (!arg) return NULL;
    if (SBClassIs(arg, "NSString")) {
        const char *cs = (const char *)SBMsgC(arg, "UTF8String");
        if (cs && *cs) { snprintf(buf, (size_t)sz, "%s", cs); return buf; }
    }
    static const char *kSel[] = { "text", "speechText", "correctedText", "utterance", NULL };
    for (int i = 0; kSel[i]; i++) {
        if (!SBHasSelC(arg, kSel[i])) continue;
        id v = ((id (*)(id, SEL))objc_msgSend)(arg, sel_registerName(kSel[i]));
        if (SBClassIs(v, "NSString")) {
            const char *cs = (const char *)SBMsgC(v, "UTF8String");
            if (cs && *cs) { snprintf(buf, (size_t)sz, "%s", cs); return buf; }
        }
    }
    return NULL;
}

static void sbTxT(id self, SEL _cmd, id arg) {
    char buf[512];
    const char *cs = sbArgText(arg, buf, (int)sizeof buf);
    if (cs && *cs) {
        SBLogSync("TXTI <%s>", cs);
        char pyb[192];
        SBPySeq(cs, pyb, (int)sizeof pyb);
        SBLogSync("TXTI py=<%s>", pyb);
        if (SBLocalGestureTry(cs)) {
            SBAbandonTurn("txt gest");     // 吞掉原生请求，面板要自己收，否则滑动会打在面板上
            SBLogSync("TXTI gest handled -> native suppressed");
            return;                       // 不让系统把「往上滑」当找人
        }
        if (SBForceAIWanted(cs)) {
            SBLogSync("TXTI force-ai -> route to cloud");
            SBSetLastRecognized(nil);
            if (g_textFn) { g_textFn(SBStr(cs), self); return; }
        }
    }
    if (g_origTxT) ((void (*)(id, SEL, id))g_origTxT)(self, _cmd, arg);
}

void SBInstallTextRequestHooks(void) {
    static const char *kCls[] = {
        "AFConnection", "SiriUISiriSession", "AFConnectionClientServiceDelegate",
        "SASSpeechRecognized", NULL
    };
    for (int i = 0; kCls[i]; i++) {
        Class c = objc_getClass(kCls[i]);
        if (!c) { SBLog("ENTRY cls=%s missing", kCls[i]); continue; }
        unsigned int n = 0;
        Method *ms = class_copyMethodList(c, &n);
        if (!ms) continue;
        for (unsigned int j = 0; j < n; j++) {
            const char *sn = sel_getName(method_getName(ms[j]));
            if (!sbInterestingSel(sn)) continue;
            SBLog("ENTRY cls=%s sel=%s type=%s", kCls[i], sn,
                  method_getTypeEncoding(ms[j]) ? method_getTypeEncoding(ms[j]) : "?");
        }
        free(ms);
    }
    // 真正挂上打字入口（只挂这一条，其它只记录名字，确认后再逐条接）
    {
        Class ac = objc_getClass("AFConnection");
        if (ac) {
            Method m = class_getInstanceMethod(ac, sel_registerName("startRequestWithText:"));
            if (m) {
                g_origTxT = method_getImplementation(m);
                method_setImplementation(m, (IMP)sbTxT);
                SBLogSync("HOOK txt=startRequestWithText:");
            } else {
                SBLogSync("HOOK txt missing");
            }
        } else {
            SBLogSync("HOOK txt no AFConnection");
        }
    }
    SBLog("ENTRY scan done");
}

BOOL SBInstallRecognitionHook(Class connClass, Class delClass) {
    if (connClass) {
        Method m = class_getInstanceMethod(connClass,
                     sel_registerName("_tellSpeechDelegateSpeechRecognized:"));
        if (m) {
            g_origRec = method_getImplementation(m);
            method_setImplementation(m, (IMP)sbRec);
            SBLog("HOOK recog=AFConnection");
            return YES;
        }
        SBLog("HOOK recog missing on AFConnection");
    }
    if (delClass) {
        Method m = class_getInstanceMethod(delClass, sel_registerName("speechRecognized:"));
        if (m) {
            g_origDel = method_getImplementation(m);
            method_setImplementation(m, (IMP)sbDel);
            SBLog("HOOK recog=Delegate");
            return YES;
        }
    }
    return NO;
}
