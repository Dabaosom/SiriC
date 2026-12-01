//  SBTTS.m —— 1.8.153：Siri 语音链路探针（二）
//
//  1.8.152 结论：AVFAudio 可加载，AVSpeechSynthesizer / Utterance / Voice 三个类都在，
//  中文语音 zh=1。但 writeUtterance:toBufferCallback: 只打了 start，一次回调都没回来
//  —— 可能是 block 在 RootHide 下没被正确 copy，也可能合成被拒。
//
//  这一版换成不需要 block 的测法：speakUtterance: + 延时读 isSpeaking。
//  isSpeaking=1 说明引擎接单并真的在跑合成（有没有声音是后一步）；
//  isSpeaking 一直是 0 说明任务被丢弃。

#import "SiriBridge.h"
#import <objc/message.h>
#import <dlfcn.h>
#import <stdlib.h>
#import <string.h>

static int g_ttsDone = 0;
static void *g_ttsSend = NULL;
static id g_ttsSyn = nil;
static id g_saySyn = nil;      // 1.8.155：正式播报用的复用实例
static int g_audioUp = 0;      // 1.8.155：音频会话是否已激活（一次即可，不要反复 deactivate）

// 1.8.155：激活音频会话。1.8.153/154 的结论 —— 合成正常但完全静音，
// 唯一差别就是这一步；setCategory:Playback + setActive:YES 之后立刻出声。
static void sbTTSAudioUp(void) {
    if (g_audioUp) return;
    void *p_send = g_ttsSend ? g_ttsSend : dlsym(RTLD_DEFAULT, "objc_msgSend");
    if (!p_send) return;
    g_ttsSend = p_send;
    Class asc = objc_getClass("AVAudioSession");
    if (!asc) { SBLogSync("SAYP no session cls"); return; }
    id inst = ((id (*)(id, SEL))p_send)((id)asc, sel_registerName("sharedInstance"));
    if (!inst) { SBLogSync("SAYP no session inst"); return; }
    id err = nil;
    ((BOOL (*)(id, SEL, id, id *))p_send)(inst, sel_registerName("setCategory:error:"),
                                          SBStr("AVAudioSessionCategoryPlayback"), &err);
    err = nil;
    BOOL ok = ((BOOL (*)(id, SEL, BOOL, id *))p_send)(inst, sel_registerName("setActive:error:"), YES, &err);
    g_audioUp = ok ? 1 : 0;
    SBLogSync("SAYP session active=%d", (int)ok);
}

// 1.8.156：音色优选。默认 voiceWithLanguage:@"zh-CN" 拿到的是 compact 版，
// 16k 码率、听着发闷发尖，这就是「难听」的来源。这里遍历全表挑质量最高的：
// premium > enhanced > compact，并且必须 zh-CN。
static id g_bestVoice = nil;
static int g_voiceScanned = 0;

static const char *sbUTF8(id s) {
    if (!s) return NULL;
    void *p = g_ttsSend ? g_ttsSend : dlsym(RTLD_DEFAULT, "objc_msgSend");
    if (!p) return NULL;
    return ((const char *(*)(id, SEL))p)(s, sel_registerName("UTF8String"));
}

static id sbPickZhVoice(void) {
    if (g_voiceScanned) return g_bestVoice;
    g_voiceScanned = 1;
    void *p = g_ttsSend ? g_ttsSend : dlsym(RTLD_DEFAULT, "objc_msgSend");
    if (!p) return nil;
    g_ttsSend = p;
    Class voi = objc_getClass("AVSpeechSynthesisVoice");
    if (!voi || !SBHasSelC((id)voi, "speechVoices")) return nil;
    id all = ((id (*)(id, SEL))p)((id)voi, sel_registerName("speechVoices"));
    if (!all) { SBLogSync("SAYP v list nil"); return nil; }
    unsigned long n = ((unsigned long (*)(id, SEL))p)(all, sel_registerName("count"));
    int best = -999;
    id bv = nil;
    for (unsigned long i = 0; i < n; i++) {
        id v = ((id (*)(id, SEL, unsigned long))p)(all, sel_registerName("objectAtIndex:"), i);
        if (!v) continue;
        const char *lang = sbUTF8(((id (*)(id, SEL))p)(v, sel_registerName("language")));
        const char *idf  = sbUTF8(((id (*)(id, SEL))p)(v, sel_registerName("identifier")));
        const char *nm   = sbUTF8(((id (*)(id, SEL))p)(v, sel_registerName("name")));
        if (!lang || strncmp(lang, "zh", 2) != 0) continue;
        int sc = 0;
        if (strstr(lang, "zh-CN")) sc += 10;
        if (idf) {
            if (strstr(idf, "premium")) sc += 40;
            else if (strstr(idf, "enhanced")) sc += 25;
            else if (strstr(idf, "super-compact")) sc += 2;
            else if (strstr(idf, "compact")) sc += 5;
        }
        SBLogSync("SAYP v %s | %s | %s sc=%d", lang, idf ? idf : "-", nm ? nm : "-", sc);
        if (sc > best) { best = sc; bv = v; }
    }
    if (bv) {
        g_bestVoice = SBMsgC(bv, "retain");
        SBLogSync("SAYP v pick %s", sbUTF8(SBMsgC(g_bestVoice, "identifier")));
    } else {
        SBLogSync("SAYP v pick none");
    }
    return g_bestVoice;
}

// 1.8.157：音色试听。把设备上所有中文音色挨个念同一句，用户听完挑一个。
// AVSpeechSynthesizer 对同一个实例的多次 speakUtterance 会自然排队，不用手工延时。
void SBTTSSample(void) {
    void *p = g_ttsSend ? g_ttsSend : dlsym(RTLD_DEFAULT, "objc_msgSend");
    if (!p) { SBLogSync("SAYP sample no msgSend"); return; }
    g_ttsSend = p;
    void *h = dlopen("/System/Library/Frameworks/AVFAudio.framework/AVFAudio", RTLD_LAZY | RTLD_GLOBAL);
    if (!h) dlopen("/System/Library/Frameworks/AVFoundation.framework/AVFoundation", RTLD_LAZY | RTLD_GLOBAL);

    Class utt = objc_getClass("AVSpeechUtterance");
    Class voi = objc_getClass("AVSpeechSynthesisVoice");
    if (!utt || !voi) { SBLogSync("SAYP sample no cls"); return; }

    sbTTSAudioUp();
    if (!g_saySyn) g_saySyn = SBMsgC(SBNewC("AVSpeechSynthesizer"), "retain");
    if (!g_saySyn) { SBLogSync("SAYP sample no synth"); return; }
    ((void (*)(id, SEL, long))p)(g_saySyn, sel_registerName("stopSpeakingAtBoundary:"), 0L);

    id all = ((id (*)(id, SEL))p)((id)voi, sel_registerName("speechVoices"));
    if (!all) { SBLogSync("SAYP sample list nil"); return; }
    unsigned long n = ((unsigned long (*)(id, SEL))p)(all, sel_registerName("count"));

    id list[48]; int sc[48]; int cnt = 0;
    for (unsigned long i = 0; i < n && cnt < 48; i++) {
        id v = ((id (*)(id, SEL, unsigned long))p)(all, sel_registerName("objectAtIndex:"), i);
        if (!v) continue;
        const char *lang = sbUTF8(((id (*)(id, SEL))p)(v, sel_registerName("language")));
        const char *idf  = sbUTF8(((id (*)(id, SEL))p)(v, sel_registerName("identifier")));
        if (!lang || strncmp(lang, "zh", 2) != 0) continue;
        int s = 0;
        if (strstr(lang, "zh-CN")) s += 10;
        if (idf) {
            if (strstr(idf, "premium")) s += 40;
            else if (strstr(idf, "enhanced")) s += 25;
            else if (strstr(idf, "super-compact")) s += 2;
            else if (strstr(idf, "compact")) s += 5;
        }
        list[cnt] = v; sc[cnt] = s; cnt++;
    }
    // 高分在前
    for (int a = 0; a < cnt; a++) {
        for (int b = a + 1; b < cnt; b++) {
            if (sc[b] > sc[a]) {
                int ts = sc[a]; sc[a] = sc[b]; sc[b] = ts;
                id tv = list[a]; list[a] = list[b]; list[b] = tv;
            }
        }
    }
    int max = cnt > 8 ? 8 : cnt;
    SBLogSync("SAYP sample cnt=%d play=%d", cnt, max);
    for (int i = 0; i < max; i++) {
        const char *nm = sbUTF8(((id (*)(id, SEL))p)(list[i], sel_registerName("name")));
        char buf[320];
        snprintf(buf, sizeof(buf), "第%d种，%s。今天天气不错，我来帮你处理这件事。", i + 1, nm ? nm : "声音");
        id u = ((id (*)(id, SEL, id))p)((id)utt, sel_registerName("speechUtteranceWithString:"), SBStr(buf));
        if (!u) continue;
        SBSetC(u, "setVoice:", list[i]);
        ((void (*)(id, SEL, float))p)(u, sel_registerName("setVolume:"), 1.0f);
        ((void (*)(id, SEL, float))p)(u, sel_registerName("setRate:"), 0.53f);
        ((void (*)(id, SEL, id))p)(g_saySyn, sel_registerName("speakUtterance:"), u);
        SBMsgC(u, "release");
        SBLogSync("SAYP sample %d %s sc=%d", i + 1, nm ? nm : "-", sc[i]);
    }
}

// 1.8.155：正式播报入口。念 AI 的回复，不依赖 Siri 面板、不另起请求。
void SBTTSSpeak(const char *text) {
    if (!text || !*text) return;
    void *p_send = g_ttsSend ? g_ttsSend : dlsym(RTLD_DEFAULT, "objc_msgSend");
    if (!p_send) { SBLogSync("SAYP no msgSend"); return; }
    g_ttsSend = p_send;

    void *h = dlopen("/System/Library/Frameworks/AVFAudio.framework/AVFAudio", RTLD_LAZY | RTLD_GLOBAL);
    if (!h) dlopen("/System/Library/Frameworks/AVFoundation.framework/AVFoundation", RTLD_LAZY | RTLD_GLOBAL);

    Class utt = objc_getClass("AVSpeechUtterance");
    Class voi = objc_getClass("AVSpeechSynthesisVoice");
    if (!utt) { SBLogSync("SAYP no utterance cls"); return; }

    sbTTSAudioUp();

    if (!g_saySyn) {
        g_saySyn = SBMsgC(SBNewC("AVSpeechSynthesizer"), "retain");
        if (!g_saySyn) { SBLogSync("SAYP no synth"); return; }
    }
    // 新的一句来了，先把上一句掐掉，避免叠在一起
    if (SBHasSelC(g_saySyn, "stopSpeakingAtBoundary:")) {
        ((void (*)(id, SEL, long))p_send)(g_saySyn, sel_registerName("stopSpeakingAtBoundary:"), 0L);
    }

    id u = ((id (*)(id, SEL, id))p_send)((id)utt, sel_registerName("speechUtteranceWithString:"), SBStr(text));
    if (!u) { SBLogSync("SAYP utterance nil"); return; }
    id v = sbPickZhVoice();
    if (v) {
        SBSetC(u, "setVoice:", v);
    } else if (voi && SBHasSelC((id)voi, "voiceWithLanguage:")) {
        id zh = ((id (*)(id, SEL, id))p_send)((id)voi, sel_registerName("voiceWithLanguage:"), SBStr("zh-CN"));
        if (zh) SBSetC(u, "setVoice:", zh);
    }
    ((void (*)(id, SEL, float))p_send)(u, sel_registerName("setVolume:"), 1.0f);
    // 默认 0.5 对中文偏慢、拖音明显，0.52~0.54 更接近人说话
    ((void (*)(id, SEL, float))p_send)(u, sel_registerName("setRate:"), 0.53f);
    ((void (*)(id, SEL, float))p_send)(u, sel_registerName("setPitchMultiplier:"), 1.0f);

    SBLogSync("SAYP speak len=%lu", (unsigned long)strlen(text));
    ((void (*)(id, SEL, id))p_send)(g_saySyn, sel_registerName("speakUtterance:"), u);
    SBMsgC(u, "release");
}

// 1.8.155：任务被新指令打断时，把还没念完的那句停掉。
void SBTTSSpeakStop(void) {
    if (!g_saySyn) return;
    void *p_send = g_ttsSend ? g_ttsSend : dlsym(RTLD_DEFAULT, "objc_msgSend");
    if (!p_send) return;
    if (SBHasSelC(g_saySyn, "stopSpeakingAtBoundary:")) {
        ((void (*)(id, SEL, long))p_send)(g_saySyn, sel_registerName("stopSpeakingAtBoundary:"), 0L);
        SBLogSync("SAYP stop");
    }
}

void SBTTSTest(void) {
    if (g_ttsDone) return;
    g_ttsDone = 1;

    void *p_send = dlsym(RTLD_DEFAULT, "objc_msgSend");
    if (!p_send) { SBLogSync("TTSP no msgSend"); return; }
    g_ttsSend = p_send;

    void *h = dlopen("/System/Library/Frameworks/AVFAudio.framework/AVFAudio", RTLD_LAZY | RTLD_GLOBAL);
    if (!h) h = dlopen("/System/Library/Frameworks/AVFoundation.framework/AVFoundation", RTLD_LAZY | RTLD_GLOBAL);
    SBLogSync("TTSP fw=%d", h ? 1 : 0);

    Class syn = objc_getClass("AVSpeechSynthesizer");
    Class utt = objc_getClass("AVSpeechUtterance");
    Class voi = objc_getClass("AVSpeechSynthesisVoice");
    SBLogSync("TTSP cls syn=%d utt=%d voi=%d", syn ? 1 : 0, utt ? 1 : 0, voi ? 1 : 0);
    if (!syn || !utt) return;

    id zh = sbPickZhVoice();   // 1.8.156：启动探针也走优选音色，方便直接听差别
    if (!zh && voi && SBHasSelC((id)voi, "voiceWithLanguage:")) {
        zh = ((id (*)(id, SEL, id))p_send)((id)voi, sel_registerName("voiceWithLanguage:"), SBStr("zh-CN"));
    }
    SBLogSync("TTSP zh=%d", zh ? 1 : 0);

    id u = ((id (*)(id, SEL, id))p_send)((id)utt, sel_registerName("speechUtteranceWithString:"), SBStr("测试一下"));
    if (!u) { SBLogSync("TTSP utt nil"); return; }
    if (zh) SBSetC(u, "setVoice:", zh);
    // 1.8.154：音量拉满，排除 utterance 自身音量为 0
    ((void (*)(id, SEL, float))p_send)(u, sel_registerName("setVolume:"), 1.0f);
    ((void (*)(id, SEL, float))p_send)(u, sel_registerName("setRate:"), 0.53f);   // 1.8.159：与正式播报同速

    // 1.8.154：先把音频会话打开。1.8.153 已证明「合成在跑、正常收尾」，
    // 但一点声都没有 —— 典型的 session 没激活：引擎往一个没打开的通道里写。
    Class asc = objc_getClass("AVAudioSession");
    if (asc) {
        id inst = ((id (*)(id, SEL))p_send)((id)asc, sel_registerName("sharedInstance"));
        SBLogSync("TTSP as inst=%d", inst ? 1 : 0);
        if (inst) {
            id err = nil;
            BOOL c1 = ((BOOL (*)(id, SEL, id, id *))p_send)(inst, sel_registerName("setCategory:error:"),
                                                            SBStr("AVAudioSessionCategoryPlayback"), &err);
            SBLogSync("TTSP as category=%d", (int)c1);
            err = nil;
            BOOL c2 = ((BOOL (*)(id, SEL, BOOL, id *))p_send)(inst, sel_registerName("setActive:error:"), YES, &err);
            SBLogSync("TTSP as active=%d", (int)c2);
        }
    } else {
        SBLogSync("TTSP no AVAudioSession");
    }

    g_ttsSyn = SBMsgC(SBNewC("AVSpeechSynthesizer"), "retain");
    if (!g_ttsSyn) { SBLogSync("TTSP syn nil"); return; }
    if (!SBHasSelC(g_ttsSyn, "speakUtterance:")) { SBLogSync("TTSP no speak sel"); return; }

    SBLogSync("TTSP speak start");
    ((void (*)(id, SEL, id))p_send)(g_ttsSyn, sel_registerName("speakUtterance:"), u);

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        BOOL sp = g_ttsSyn ? ((BOOL (*)(id, SEL))g_ttsSend)(g_ttsSyn, sel_registerName("isSpeaking")) : NO;
        SBLogSync("TTSP speaking1=%d", (int)sp);
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(4 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        BOOL sp = g_ttsSyn ? ((BOOL (*)(id, SEL))g_ttsSend)(g_ttsSyn, sel_registerName("isSpeaking")) : NO;
        BOOL pa = g_ttsSyn ? ((BOOL (*)(id, SEL))g_ttsSend)(g_ttsSyn, sel_registerName("isPaused")) : NO;
        SBLogSync("TTSP speaking4=%d paused=%d", (int)sp, (int)pa);
    });
}
