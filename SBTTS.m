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

    id zh = nil;
    if (voi && SBHasSelC((id)voi, "voiceWithLanguage:")) {
        zh = ((id (*)(id, SEL, id))p_send)((id)voi, sel_registerName("voiceWithLanguage:"), SBStr("zh-CN"));
    }
    SBLogSync("TTSP zh=%d", zh ? 1 : 0);

    id u = ((id (*)(id, SEL, id))p_send)((id)utt, sel_registerName("speechUtteranceWithString:"), SBStr("测试一下"));
    if (!u) { SBLogSync("TTSP utt nil"); return; }
    if (zh) SBSetC(u, "setVoice:", zh);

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
