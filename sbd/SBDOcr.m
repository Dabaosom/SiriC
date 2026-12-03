//
//  SBDOcr.m —— 本地 Vision OCR 在 daemon 侧的执行体（sbd 0.5.5 / 主包 1.8.190）
//
//  为什么搬出 SpringBoard：
//    1. Vision → Espresso → ANE 的调用链极深，SpringBoard 那次崩在 ___chkstk_darwin，
//       就是栈不够导致的栈溢出；桌面进程一崩整个系统进安全模式。
//    2. 首次加载模型的内存峰值一两百 MB，SpringBoard 有 jetsam 上限，daemon 宽松得多。
//    3. daemon 常驻，模型可以复用，省掉每次呼出 Siri 后首次 OCR 的 1~3 秒冷启动。
//
//  与 SBAVision.m 的差异（算法完全一致，只是宿主换了）：
//    1. 没有 SiriBridge.h 那套辅助宏，SBStr / SBArr1 / SBLogSync 在这里本地化；
//    2. 读图改用 ImageIO —— daemon 里没有常驻 UIKit，也不该为了一张 JPEG 把 UIKit 拉起来；
//    3. 跑在 8MB 栈的独立线程里，由调用方 join；
//    4. Vision 仍然 dlopen，加载失败只让本次 OCR 降级，绝不让 daemon 起不来。
//
//  调用契约保持不变：传 JPEG 路径 + 屏幕点尺寸，回一段 JSON。
//  返回 1 = 有结果（items 可能为空数组），0 = 失败（json 里带 error 码）。
//

#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <ImageIO/ImageIO.h>
#import <objc/message.h>
#import <dlfcn.h>
#import <pthread.h>
#import <stdio.h>
#import <string.h>
#import <stdlib.h>

// SBDMain.m 里的 sbdLog 是 static，这里走它转出来的一层
extern void SBDOcrLog(const char *fmt, ...);

#define OCR_MAX_HARD 80
#define OCR_STACK_SZ (8 * 1024 * 1024)

static int g_ocrState = 0;   // 0=未尝试 1=可用 -1=不可用

int SBDOcrState(void) { return g_ocrState; }

// SBStr 的本地等价
static id ocrStr(const char *s) {
    return s ? [NSString stringWithUTF8String:s] : nil;
}

// SBArr1 的本地等价
static id ocrArr1(id o) {
    return o ? [NSArray arrayWithObject:o] : [NSArray array];
}

static void ocrRel(id o) {
    if (!o) return;
    ((void (*)(id, SEL))objc_msgSend)(o, sel_registerName("release"));
}

// JSON 字符串转义（UTF-8 原样保留，只处理会破坏 JSON 的字节）
// 多字节序列必须整段放行或整段丢弃：半个汉字落进 JSON 会让服务端判 InvalidParameter。
static void ocrEsc(const char *s, char *o, int sz) {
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

// 真正的 OCR 主体。必须在调用方提供的线程里跑（SpringBoard 侧 8MB 栈线程 / 这里 likewise）
static int ocrRun(const char *jpgPath, int ptW, int ptH, int maxItems, char *json, int jsonSz) {
    if (!json || jsonSz < 128) return 0;
    json[0] = 0;
    if (maxItems <= 0 || maxItems > OCR_MAX_HARD) maxItems = 40;
    if (ptW <= 0) ptW = 430;
    if (ptH <= 0) ptH = 932;

    if (!jpgPath || !jpgPath[0]) {
        snprintf(json, jsonSz, "{\"count\":0,\"items\":[],\"error\":\"NO_IMAGE\"}");
        return 0;
    }

    @autoreleasepool {
        // ---- 1. 懒加载 Vision（只尝试一次，失败永久降级）----
        if (g_ocrState == 0) {
            void *h = dlopen("/System/Library/Frameworks/Vision.framework/Vision",
                             RTLD_LAZY | RTLD_GLOBAL);
            if (!h) {
                const char *e = dlerror();
                SBDOcrLog("OCR dlopen fail %s", e ? e : "?");
                g_ocrState = -1;
            } else if (!objc_getClass("VNImageRequestHandler") ||
                       !objc_getClass("VNRecognizeTextRequest")) {
                SBDOcrLog("OCR classes missing");
                g_ocrState = -1;
            } else {
                g_ocrState = 1;
                SBDOcrLog("OCR vision ready");
            }
        }
        if (g_ocrState != 1) {
            snprintf(json, jsonSz, "{\"count\":0,\"items\":[],\"error\":\"VISION_UNAVAILABLE\"}");
            return 0;
        }

        // ---- 2. 读图：ImageIO 取壳子，再用 CGBitmapContext 纯 CPU 光栅化 ----
        // 踩坑 1：CGImageSourceCreateImageAtIndex 给的是惰性解码的壳子，直接喂 Vision
        //         能过 handler 初始化，但 perform 回来 0 条（画面上明明有字）。
        // 踩坑 2：改成 thumbnail + FromImageAlways 强制解码后，daemon 只打了
        //         "OCR vision ready" 就被干掉，launchctl 记 SIGKILL(-9)，既没有
        //         crash 报告也没有 JetsamEvent。怀疑这条路走了 IOSurface / 硬件解码。
        // 现在改成手工 Draw 到位图上下文：全程 CPU，不碰图形服务，也能保证像素真解出来。
        CGImageRef cg = NULL;
        CFURLRef url = (CFURLRef)[NSURL fileURLWithPath:ocrStr(jpgPath)];
        CGImageSourceRef src = url ? CGImageSourceCreateWithURL(url, NULL) : NULL;
        SBDOcrLog("OCR src=%p", (void *)src);
        if (src) {
            CGImageRef raw = CGImageSourceCreateImageAtIndex(src, 0, NULL);
            if (raw) {
                size_t iw = CGImageGetWidth(raw), ih = CGImageGetHeight(raw);
                SBDOcrLog("OCR raw %zux%zu", iw, ih);
                size_t side = iw > ih ? iw : ih;
                double sc = 1.0;
                if (side > (size_t)1200) sc = 1200.0 / (double)side;
                size_t tw = (size_t)((double)iw * sc), th = (size_t)((double)ih * sc);
                if (tw < 1) tw = 1;
                if (th < 1) th = 1;
                // 踩坑：Vision 内部会把图转成 420f 的 CVPixelBuffer，那个格式要求
                // 宽高都是偶数。1200 长边缩放后宽算出 553（奇数），perform 直接报
                // -6662 "Failed to create CVPixelBuffer Width = 554"。对齐到偶数。
                tw = (tw + 1) & ~(size_t)1;
                th = (th + 1) & ~(size_t)1;
                CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
                CGContextRef ctx = CGBitmapContextCreate(NULL, tw, th, 8, tw * 4, cs,
                                   kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
                SBDOcrLog("OCR ctx=%p %zux%zu", (void *)ctx, tw, th);
                if (ctx) {
                    CGContextDrawImage(ctx, CGRectMake(0, 0, (CGFloat)tw, (CGFloat)th), raw);
                    SBDOcrLog("OCR drawn");
                    cg = CGBitmapContextCreateImage(ctx);
                    SBDOcrLog("OCR cg=%p", (void *)cg);
                    CGContextRelease(ctx);
                }
                if (cs) CGColorSpaceRelease(cs);
                CGImageRelease(raw);
            } else {
                SBDOcrLog("OCR raw nil");
            }
            CFRelease(src);
        }
        if (!cg) {
            SBDOcrLog("OCR image load fail %s", jpgPath);
            snprintf(json, jsonSz, "{\"count\":0,\"items\":[],\"error\":\"IMAGE_LOAD_FAILED\"}");
            return 0;
        }
        SBDOcrLog("OCR image %zux%zu", CGImageGetWidth(cg), CGImageGetHeight(cg));

        // ---- 3. handler + request ----
        Class HC = objc_getClass("VNImageRequestHandler");
        Class RC = objc_getClass("VNRecognizeTextRequest");
        id emptyDict = ((id (*)(id, SEL))objc_msgSend)(objc_getClass("NSDictionary"),
                            sel_registerName("dictionary"));
        id handler = ((id (*)(id, SEL, CGImageRef, id))objc_msgSend)(
                        ((id (*)(id, SEL))objc_msgSend)((id)HC, sel_registerName("alloc")),
                        sel_registerName("initWithCGImage:options:"), cg, emptyDict);
        if (!handler) {
            CGImageRelease(cg);
            snprintf(json, jsonSz, "{\"count\":0,\"items\":[],\"error\":\"HANDLER_INIT_FAILED\"}");
            return 0;
        }
        SBDOcrLog("OCR handler=%p", (void *)handler);

        id req = ((id (*)(id, SEL))objc_msgSend)(
                    ((id (*)(id, SEL))objc_msgSend)((id)RC, sel_registerName("alloc")),
                    sel_registerName("init"));
        if (!req) {
            // handler 已经用完 cg，先放 handler 再减我们这一份引用，顺序不能反。
            ocrRel(handler);
            CGImageRelease(cg);
            snprintf(json, jsonSz, "{\"count\":0,\"items\":[],\"error\":\"REQUEST_INIT_FAILED\"}");
            return 0;
        }

        // 0 = accurate，1 = fast。
        // daemon 是 user/501 的 LaunchDaemon，per-process 内存限额比 App 紧得多：
        // accurate 的中文模型一加载就 JETSAM_REASON_MEMORY_PERPROCESSLIMIT，
        // 整个 sbd 被 -9 掉。fast 模型小一个量级，先保证不杀进程。
        ((void (*)(id, SEL, long))objc_msgSend)(req, sel_registerName("setRecognitionLevel:"), 1);
        ((void (*)(id, SEL, signed char))objc_msgSend)(req, sel_registerName("setUsesLanguageCorrection:"), 1);

        // 设置识别语言。
        // supportedRecognitionLanguagesAndReturnError: 是 **实例方法**，不是类方法。
        // 1.8.125 当成类方法调，语言一个没设上，Vision 用默认英文模型跑，中文全丢。
        BOOL langSet = NO;
        @try {
            id probeErr = nil;
            id sup = ((id (*)(id, SEL, id *))objc_msgSend)(req,
                        sel_registerName("supportedRecognitionLanguagesAndReturnError:"), &probeErr);
            BOOL hasZh = NO;
            if (sup) {
                unsigned long sn = ((unsigned long (*)(id, SEL))objc_msgSend)(sup, sel_registerName("count"));
                SBDOcrLog("OCR supported langs=%lu", (unsigned long)sn);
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
                            sel_registerName("arrayWithObjects:"), ocrStr("zh-Hans"), ocrStr("en-US"), (id)0);
                if (arr) {
                    ((void (*)(id, SEL, id))objc_msgSend)(req, sel_registerName("setRecognitionLanguages:"), arr);
                    langSet = YES;
                    SBDOcrLog("OCR lang zh-Hans set");
                }
            } else {
                SBDOcrLog("OCR no zh in supported list");
            }
        } @catch (id e) {
            SBDOcrLog("OCR lang probe threw");
        }
        if (!langSet) {
            @try {
                id arr = ((id (*)(id, SEL, id, ...))objc_msgSend)(objc_getClass("NSArray"),
                            sel_registerName("arrayWithObjects:"), ocrStr("zh-Hans"), ocrStr("en-US"), (id)0);
                if (arr) {
                    ((void (*)(id, SEL, id))objc_msgSend)(req, sel_registerName("setRecognitionLanguages:"), arr);
                    SBDOcrLog("OCR lang force zh-Hans");
                }
            } @catch (id e) {
                SBDOcrLog("OCR lang force threw");
            }
        }

        // ---- 4. 同步执行（performRequests:error: 是同步的）----
        SBDOcrLog("OCR perform begin");
        id nserr = nil;
        @try {
            ((void (*)(id, SEL, id, id *))objc_msgSend)(handler,
                sel_registerName("performRequests:error:"), ocrArr1(req), &nserr);
        } @catch (id e) {
            SBDOcrLog("OCR perform threw");
        }
        if (nserr) {
            const char *ed = ((const char *(*)(id, SEL))objc_msgSend)(
                                ((id (*)(id, SEL))objc_msgSend)(nserr, sel_registerName("description")),
                                sel_registerName("UTF8String"));
            SBDOcrLog("OCR perform err %s", ed ? ed : "?");
        }

        id results = ((id (*)(id, SEL))objc_msgSend)(req, sel_registerName("results"));
        unsigned long total = results
            ? ((unsigned long (*)(id, SEL))objc_msgSend)(results, sel_registerName("count")) : 0;

        // 0 条且带错误：是失败，不是「画面上没字」，必须如实报错
        if (total == 0 && nserr) {
            SBDOcrLog("OCR failed with error, 0 results");
            snprintf(json, jsonSz, "{\"count\":0,\"items\":[],\"error\":\"OCR_FAILED_WITH_ERROR\"}");
            ocrRel(req);
            ocrRel(handler);
            CGImageRelease(cg);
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
            ocrEsc(cs, esc, (int)sizeof esc);
            used += snprintf(json + used, (size_t)(jsonSz - used),
                "%s{\"text\":\"%s\",\"conf\":%.2f,\"x\":%.0f,\"y\":%.0f,\"w\":%.0f,\"h\":%.0f}",
                emitted ? "," : "", esc, conf, cx, cy,
                bb.size.width * (double)ptW, bb.size.height * (double)ptH);
            emitted++;
        }
        used += snprintf(json + used, (size_t)(jsonSz - used), "],\"emitted\":%d}", emitted);

        SBDOcrLog("OCR total=%lu emitted=%d", (unsigned long)total, emitted);
        ocrRel(req);
        ocrRel(handler);
        CGImageRelease(cg);
        return 1;
    }
}

// ---- 线程包装：8MB 栈 ----
typedef struct {
    const char *path;
    int w, h, max, sz;
    char *out;
    int ok;
} ocr_job;

static void *ocrThreadFn(void *p) {
    ocr_job *j = (ocr_job *)p;
    @autoreleasepool {
        j->ok = ocrRun(j->path, j->w, j->h, j->max, j->out, j->sz);
    }
    return NULL;
}

// 供 SBDMain.m 的 ocr op 调用。同步返回，json 已填好。
int SBDOcrRun(const char *jpgPath, int ptW, int ptH, int maxItems, char *json, int jsonSz) {
    if (!json || jsonSz < 128) return 0;
    json[0] = 0;
    if (!jpgPath || !jpgPath[0]) {
        snprintf(json, jsonSz, "{\"count\":0,\"items\":[],\"error\":\"NO_IMAGE\"}");
        return 0;
    }

    ocr_job j;
    memset(&j, 0, sizeof j);
    j.path = jpgPath;
    j.w = ptW; j.h = ptH; j.max = maxItems;
    j.out = json; j.sz = jsonSz;

    pthread_attr_t attr;
    pthread_attr_init(&attr);
    pthread_attr_setstacksize(&attr, OCR_STACK_SZ);
    pthread_t th;
    int rc = pthread_create(&th, &attr, ocrThreadFn, &j);
    pthread_attr_destroy(&attr);
    if (rc != 0) {
        SBDOcrLog("OCR thread create fail rc=%d", rc);
        snprintf(json, jsonSz, "{\"count\":0,\"items\":[],\"error\":\"OCR_THREAD_FAILED\"}");
        return 0;
    }
    pthread_join(th, NULL);
    return j.ok;
}
