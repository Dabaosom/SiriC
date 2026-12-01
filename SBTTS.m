//  SBTTS.m —— 1.8.152：Siri 语音链路探针
//
//  背景：iOS 17 的 Siri 回复语音是服务端音频，客户端不收 SAPreSynthesizeTTS，
//  所以「改写 AddViews 让它念」这条路走不通（1.8.148~1.8.151 实测）。
//  下一步只能自己合成音频再播。本文件先只回答一个问题：
//  SpringBoard 进程里 AVSpeechSynthesizer 到底能不能离线合成出 PCM。
//
//  只读探针：不播放、不改系统状态，合成结果只统计帧数写日志。

#import "SiriBridge.h"
#import <objc/message.h>
#import <dlfcn.h>
#import <stdlib.h>
#import <string.h>

static int g_ttsDone = 0;

void SBTTSTest(void) {
    if (g_ttsDone) return;
    g_ttsDone = 1;

    void *p_send = dlsym(RTLD_DEFAULT, "objc_msgSend");
    if (!p_send) { SBLogSync("TTSP no msgSend"); return; }

    // 1. 框架：iOS 13 起 AVSpeechSynthesizer 在 AVFAudio 里
    void *h = dlopen("/System/Library/Frameworks/AVFAudio.framework/AVFAudio", RTLD_LAZY | RTLD_GLOBAL);
    if (!h) h = dlopen("/System/Library/Frameworks/AVFoundation.framework/AVFoundation", RTLD_LAZY | RTLD_GLOBAL);
    SBLogSync("TTSP fw=%d", h ? 1 : 0);

    Class syn = objc_getClass("AVSpeechSynthesizer");
    Class utt = objc_getClass("AVSpeechUtterance");
    Class voi = objc_getClass("AVSpeechSynthesisVoice");
    SBLogSync("TTSP cls syn=%d utt=%d voi=%d", syn ? 1 : 0, utt ? 1 : 0, voi ? 1 : 0);
    if (!syn || !utt) return;

    // 2. 中文语音资源在不在
    id zh = nil;
    if (voi && SBHasSelC((id)voi, "voiceWithLanguage:")) {
        zh = ((id (*)(id, SEL, id))p_send)((id)voi, sel_registerName("voiceWithLanguage:"), SBStr("zh-CN"));
    }
    SBLogSync("TTSP zh=%d", zh ? 1 : 0);

    // 3. 造一句utterance
    id u = ((id (*)(id, SEL, id))p_send)((id)utt, sel_registerName("speechUtteranceWithString:"), SBStr("测试一下"));
    if (!u) { SBLogSync("TTSP utt nil"); return; }
    if (zh) SBSetC(u, "setVoice:", zh);

    id s = SBNewC("AVSpeechSynthesizer");
    if (!s) { SBLogSync("TTSP syn nil"); return; }

    // 4. 离线合成：writeUtterance:toBufferCallback:（iOS 13+）
    if (!SBHasSelC(s, "writeUtterance:toBufferCallback:")) {
        SBLogSync("TTSP no write sel");
        return;
    }
    __block long frames = 0;
    __block int nbuf = 0;
    SBLogSync("TTSP write start");
    ((void (*)(id, SEL, id, id))p_send)(s, sel_registerName("writeUtterance:toBufferCallback:"), u, ^(id buf) {
        if (!buf) {
            SBLogSync("TTSP write end bufs=%d frames=%ld", nbuf, frames);
            return;
        }
        nbuf++;
        unsigned long fl = ((unsigned long (*)(id, SEL))p_send)(buf, sel_registerName("frameLength"));
        frames += (long)fl;
    });
}
