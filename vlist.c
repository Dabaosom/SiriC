// vlist.c —— 在 SSH 里列全部音色（identifier / name / language），不进 SpringBoard
// 编译: clang -arch arm64e -mios-version-min=15.0 -O2 -o vlist vlist.c \
//        -framework Foundation -isysroot ./sdk17 -F./sdk17/System/Library/Frameworks
#include <objc/runtime.h>
#include <objc/message.h>
#include <dlfcn.h>
#include <stdio.h>

static const char *u8(id s) {
    if (!s) return "-";
    const char *r = ((const char *(*)(id, SEL))objc_msgSend)(s, sel_registerName("UTF8String"));
    return r ? r : "-";
}

int main(void) {
    dlopen("/System/Library/Frameworks/AVFAudio.framework/AVFAudio", RTLD_LAZY);
    Class voi = objc_getClass("AVSpeechSynthesisVoice");
    if (!voi) { printf("NO_CLASS\n"); return 1; }
    id all = ((id (*)(id, SEL))objc_msgSend)((id)voi, sel_registerName("speechVoices"));
    if (!all) { printf("NO_LIST\n"); return 1; }
    unsigned long n = ((unsigned long (*)(id, SEL))objc_msgSend)(all, sel_registerName("count"));
    printf("TOTAL %lu\n", n);
    for (unsigned long i = 0; i < n; i++) {
        id v = ((id (*)(id, SEL, unsigned long))objc_msgSend)(all, sel_registerName("objectAtIndex:"), i);
        if (!v) continue;
        printf("%s\t%s\t%s\n",
               u8(((id (*)(id, SEL))objc_msgSend)(v, sel_registerName("identifier"))),
               u8(((id (*)(id, SEL))objc_msgSend)(v, sel_registerName("name"))),
               u8(((id (*)(id, SEL))objc_msgSend)(v, sel_registerName("language"))));
        fflush(stdout);
    }
    return 0;
}