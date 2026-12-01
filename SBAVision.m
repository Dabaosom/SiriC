//  SBAVision.m —— Phase 5：视觉定位（本地 Vision OCR）
//
//  文档 Phase 5 清单里的「视觉定位」一项。
//  UI 树（dump）在本环境 1.8.114~1.8.117 四次拖死 SpringBoard，已放弃；
//  findq 只能按 label 子串匹配，第三方 App（美团等）大量元素没有 label，
//  所以需要一条「看画面认字」的兜底路径 —— 就是这里。
//
//  约束（对齐第十章 / 第十一章）：
//   1. 纯本地、零网络、零新增权限，不进 RootHide 隐藏路径；
//   2. Vision.framework 走运行时 dlopen，加载失败只让本工具回报 VISION_UNAVAILABLE，
//      绝不让整个 dylib 因链接依赖失败而不加载；
//   3. 全程不碰 AX、不跨进程，跑在 Agent 后台线程，无定时器线程亲和性风险；
//   4. 无 block 字面量、无 @"" @[] @{} 字面量（RootHide 注入后 fixup 不生效），
//      只用 objc_getClass + SBStr/SBArr1。
//   5. 识别不到就返回空数组，绝不编造元素。

#import "SiriBridge.h"
#import <objc/message.h>
#import <CoreGraphics/CoreGraphics.h>
#import <dlfcn.h>
#import <stdio.h>
#import <string.h>
#import <stdlib.h>

#define AV_MAX_HARD 80

static int g_avState = 0;   // 0=未尝试 1=可用 -1=不可用

int SBAVisionState(void) { return g_avState; }

static void avRel(id o) {
    if (!o) return;
    ((void (*)(id, SEL))objc_msgSend)(o, sel_registerName("release"));
}

// JSON 字符串转义（UTF-8 原样保留，只处理会破坏 JSON 的字节）
static void avEsc(const char *s, char *o, int sz) {
    int j = 0;
    if (!o || sz <= 1) return;
    for (int i = 0; s && s[i] && j < sz - 8; ) {
        unsigned char c = (unsigned char)s[i];
        if (c < 0x80) {
            if (c == '"' || c == '\\') { o[j++] = '\\'; o[j++] = (char)c; }
            else if (c == '\n') { o[j++] = '\\'; o[j++] = 'n'; }
            else if (c == '\r') { o[j++] = '\\'; o[j++] = 'r'; }
            else if (c == '\t') { o[j++] = '\\'; o[j++] = 't'; }
            else if (c < 0x20)  { o[j++] = ' '; }
            else o[j++] = (char)c;
            i++;
            continue;
        }
        // 2026-12-01：420 字节的 esc 缓冲按字节累加，会正好停在三字节汉字中间，
        // 半个字符落进 ocr.json，再被拼进请求 body，方舟判 InvalidParameter 整轮拒掉
        // （"运动星球全新升�" 就是这么来的）。这里只放行完整合法的多字节序列。
        int need;
        if ((c & 0xE0) == 0xC0) need = 1;
        else if ((c & 0xF0) == 0xE0) need = 2;
        else if ((c & 0xF8) == 0xF0) need = 3;
        else need = -1;
        int legal = (need >= 0) && (j + need < sz - 8);
        if (legal) {
            for (int k = 1; k <= need; k++) {
                unsigned char c2 = (unsigned char)s[i + k];
                if (!c2 || (c2 & 0xC0) != 0x80) { legal = 0; break; }
            }
        }
        if (legal) {
            for (int k = 0; k <= need; k++) o[j++] = s[i + k];
            i += need + 1;
        } else {
            i++;   // 非法或放不下的残字直接丢，不写进 JSON
        }
    }
    o[j] = 0;
}

// 返回 1 = 有结果（json 已填 items，可能为空数组），0 = 失败（json 里带 error 码）
int SBAVisionOCR(const char *jpgPath, int ptW, int ptH, int maxItems, char *json, int jsonSz) {
    if (!json || jsonSz < 128) return 0;
    json[0] = 0;
    if (maxItems <= 0 || maxItems > AV_MAX_HARD) maxItems = 40;
    if (ptW <= 0) ptW = 430;
    if (ptH <= 0) ptH = 932;

    if (!jpgPath || !jpgPath[0]) {
        snprintf(json, jsonSz, "{\"count\":0,\"items\":[],\"error\":\"NO_IMAGE\"}");
        return 0;
    }

    @autoreleasepool {
        // ---- 1. 懒加载 Vision（只尝试一次，失败永久降级）----
        if (g_avState == 0) {
            void *h = dlopen("/System/Library/Frameworks/Vision.framework/Vision", RTLD_LAZY | RTLD_GLOBAL);
            if (!h) {
                const char *e = dlerror();
                SBLogSync("AV dlopen fail %s", e ? e : "?");
                g_avState = -1;
            } else if (!objc_getClass("VNImageRequestHandler") || !objc_getClass("VNRecognizeTextRequest")) {
                SBLogSync("AV classes missing");
                g_avState = -1;
            } else {
                g_avState = 1;
                SBLogSync("AV vision ready");
            }
        }
        if (g_avState != 1) {
            snprintf(json, jsonSz, "{\"count\":0,\"items\":[],\"error\":\"VISION_UNAVAILABLE\"}");
            return 0;
        }

        // ---- 2. 读图（UIImage 已在 SpringBoard 里，不走 ImageIO dlsym）----
        Class UIImageC = objc_getClass("UIImage");
        id img = nil;
        if (UIImageC) {
            img = ((id (*)(id, SEL, id))objc_msgSend)((id)UIImageC,
                    sel_registerName("imageWithContentsOfFile:"), SBStr(jpgPath));
        }
        CGImageRef cg = NULL;
        if (img) {
            cg = ((CGImageRef (*)(id, SEL))objc_msgSend)(img, sel_registerName("CGImage"));
        }
        if (!cg) {
            SBLogSync("AV image load fail %s", jpgPath);
            snprintf(json, jsonSz, "{\"count\":0,\"items\":[],\"error\":\"IMAGE_LOAD_FAILED\"}");
            return 0;
        }

        // ---- 3. handler + request ----
        Class HC = objc_getClass("VNImageRequestHandler");
        Class RC = objc_getClass("VNRecognizeTextRequest");
        id emptyDict = ((id (*)(id, SEL))objc_msgSend)(objc_getClass("NSDictionary"),
                            sel_registerName("dictionary"));
        id handler = ((id (*)(id, SEL, CGImageRef, id))objc_msgSend)(
                        ((id (*)(id, SEL))objc_msgSend)((id)HC, sel_registerName("alloc")),
                        sel_registerName("initWithCGImage:options:"), cg, emptyDict);
        if (!handler) {
            snprintf(json, jsonSz, "{\"count\":0,\"items\":[],\"error\":\"HANDLER_INIT_FAILED\"}");
            return 0;
        }

        id req = ((id (*)(id, SEL))objc_msgSend)(
                    ((id (*)(id, SEL))objc_msgSend)((id)RC, sel_registerName("alloc")),
                    sel_registerName("init"));
        if (!req) {
            avRel(handler);
            snprintf(json, jsonSz, "{\"count\":0,\"items\":[],\"error\":\"REQUEST_INIT_FAILED\"}");
            return 0;
        }

        // 0 = accurate，1 = fast。accurate 慢一些但中文准得多。
        ((void (*)(id, SEL, long))objc_msgSend)(req, sel_registerName("setRecognitionLevel:"), 0);
        ((void (*)(id, SEL, signed char))objc_msgSend)(req, sel_registerName("setUsesLanguageCorrection:"), 1);

        // 设置识别语言。
        // 注意：supportedRecognitionLanguagesAndReturnError: 是 VNRecognizeTextRequest 的
        // **实例方法**，不是类方法。1.8.125 当成类方法调，直接 unrecognized selector，
        // 语言一个没设上，Vision 用默认英文模型跑，中文全丢。
        // 这里改成对 req 调用；探测失败则直接强制设置中英（宁可让 perform 抛异常走 catch，
        // 也不能静默退回英文 —— 那样等于中文能力等于没有）。
        BOOL langSet = NO;
        @try {
            id probeErr = nil;
            id sup = ((id (*)(id, SEL, id *))objc_msgSend)(req,
                        sel_registerName("supportedRecognitionLanguagesAndReturnError:"), &probeErr);
            BOOL hasZh = NO;
            if (sup) {
                unsigned long sn = ((unsigned long (*)(id, SEL))objc_msgSend)(sup, sel_registerName("count"));
                SBLogSync("AV supported langs=%lu", (unsigned long)sn);
                for (unsigned long i = 0; i < sn; i++) {
                    id o = ((id (*)(id, SEL, unsigned long))objc_msgSend)(sup,
                                sel_registerName("objectAtIndex:"), i);
                    const char *s = o ? ((const char *(*)(id, SEL))objc_msgSend)(o,
                                        sel_registerName("UTF8String")) : NULL;
                    if (s && !strncmp(s, "zh", 2)) { hasZh = YES; }
                }
            }
            if (hasZh) {
                id arr = ((id (*)(id, SEL, id, ...))objc_msgSend)(objc_getClass("NSArray"),
                            sel_registerName("arrayWithObjects:"), SBStr("zh-Hans"), SBStr("en-US"), (id)0);
                if (arr) {
                    ((void (*)(id, SEL, id))objc_msgSend)(req, sel_registerName("setRecognitionLanguages:"), arr);
                    langSet = YES;
                    SBLogSync("AV lang zh-Hans set");
                }
            } else {
                SBLogSync("AV no zh in supported list");
            }
        } @catch (id e) {
            SBLogSync("AV lang probe threw");
        }
        if (!langSet) {
            @try {
                id arr = ((id (*)(id, SEL, id, ...))objc_msgSend)(objc_getClass("NSArray"),
                            sel_registerName("arrayWithObjects:"), SBStr("zh-Hans"), SBStr("en-US"), (id)0);
                if (arr) {
                    ((void (*)(id, SEL, id))objc_msgSend)(req, sel_registerName("setRecognitionLanguages:"), arr);
                    SBLogSync("AV lang force zh-Hans");
                }
            } @catch (id e) {
                SBLogSync("AV lang force threw");
            }
        }

        // ---- 4. 同步执行（performRequests:error: 是同步的，不需要 completion block）----
        id nserr = nil;
        @try {
            ((void (*)(id, SEL, id, id *))objc_msgSend)(handler,
                sel_registerName("performRequests:error:"), SBArr1(req), &nserr);
        } @catch (id e) {
            SBLogSync("AV perform threw");
        }
        if (nserr) {
            const char *ed = ((const char *(*)(id, SEL))objc_msgSend)(
                                ((id (*)(id, SEL))objc_msgSend)(nserr, sel_registerName("description")),
                                sel_registerName("UTF8String"));
            SBLogSync("AV perform err %s", ed ? ed : "?");
        }

        id results = ((id (*)(id, SEL))objc_msgSend)(req, sel_registerName("results"));
        unsigned long total = results
            ? ((unsigned long (*)(id, SEL))objc_msgSend)(results, sel_registerName("count")) : 0;

        // 0 条且带错误：是失败，不是「画面上没字」，必须如实报错，不能返回空数组装成功
        if (total == 0 && nserr) {
            SBLogSync("AV ocr failed with error, 0 results");
            snprintf(json, jsonSz, "{\"count\":0,\"items\":[],\"error\":\"OCR_FAILED_WITH_ERROR\"}");
            avRel(req);
            avRel(handler);
            return 0;
        }

        // ---- 5. 转成屏幕点坐标（boundingBox 归一化、原点左下）----
        int used = 0;
        used += snprintf(json + used, (size_t)(jsonSz - used),
                         "{\"count\":%lu,\"width\":%d,\"height\":%d,\"items\":[",
                         (unsigned long)total, ptW, ptH);
        int emitted = 0;
        for (unsigned long i = 0; i < total && emitted < maxItems && used < jsonSz - 500; i++) {
            id obs = ((id (*)(id, SEL, unsigned long))objc_msgSend)(results,
                        sel_registerName("objectAtIndex:"), i);
            if (!obs) continue;
            CGRect bb = ((CGRect (*)(id, SEL))objc_msgSend)(obs, sel_registerName("boundingBox"));
            id cands = ((id (*)(id, SEL, unsigned long))objc_msgSend)(obs,
                            sel_registerName("topCandidates:"), 1);
            if (!cands) continue;
            if (((unsigned long (*)(id, SEL))objc_msgSend)(cands, sel_registerName("count")) == 0) continue;
            id c0 = ((id (*)(id, SEL, unsigned long))objc_msgSend)(cands,
                        sel_registerName("objectAtIndex:"), 0);
            if (!c0) continue;
            id str = ((id (*)(id, SEL))objc_msgSend)(c0, sel_registerName("string"));
            const char *cs = str ? ((const char *(*)(id, SEL))objc_msgSend)(str,
                                    sel_registerName("UTF8String")) : NULL;
            if (!cs || !*cs) continue;
            float conf = ((float (*)(id, SEL))objc_msgSend)(c0, sel_registerName("confidence"));

            double cx = (bb.origin.x + bb.size.width  * 0.5) * (double)ptW;
            double cy = (1.0 - bb.origin.y - bb.size.height * 0.5) * (double)ptH;
            char esc[420];
            avEsc(cs, esc, (int)sizeof esc);
            used += snprintf(json + used, (size_t)(jsonSz - used),
                "%s{\"text\":\"%s\",\"conf\":%.2f,\"x\":%.0f,\"y\":%.0f,\"w\":%.0f,\"h\":%.0f}",
                emitted ? "," : "", esc, conf, cx, cy,
                bb.size.width * (double)ptW, bb.size.height * (double)ptH);
            emitted++;
        }
        used += snprintf(json + used, (size_t)(jsonSz - used), "],\"emitted\":%d}", emitted);

        SBLogSync("AV ocr total=%lu emitted=%d", (unsigned long)total, emitted);
        avRel(req);
        avRel(handler);
        return 1;
    }
}
