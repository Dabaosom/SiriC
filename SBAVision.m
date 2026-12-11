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
#import <math.h>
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

// ============ 12-11 14:0x：颜色通道 ============
// 起因：文字告诉不了「它是不是一个按钮」。聊天页里「都算数。」和「提交订单」长得一样，
// 前者是正文，后者是红底白字。所以 OCR 除了认字，还要回三件事：
//   ① 每条文字四周的**底色**（跳过文字本体采环形像素，文字笔画不会污染背景色）；
//   ② 底色是否**均匀**（uni 高 = 一整块纯色，像按钮/标签；低 = 照片或渐变）；
//   ③ 饱和度 + 是否偏红（红底就是主按钮）。
// 另外整屏扫一遍**红色连通块**，直接把「发起拼单 / 提交订单」这种大色块当候选按钮报上来，
// 不依赖它上面写了什么字 —— 换淘宝、美团一样能用。
typedef struct { int w, h; unsigned char *px; } AVGrid;

static void avGridFree(AVGrid *g) { if (g && g->px) { free(g->px); g->px = NULL; } g->w = g->h = 0; }

// 把 CGImage 缩到 targetW 宽的 RGBA 小图，行 0 = 屏幕顶部
static int avGridMake(CGImageRef cg, int targetW, AVGrid *g) {
    if (!cg || !g) return 0;
    g->px = NULL; g->w = g->h = 0;
    size_t iw = CGImageGetWidth(cg), ih = CGImageGetHeight(cg);
    if (!iw || !ih) return 0;
    int w = targetW;
    int h = (int)((double)ih * (double)w / (double)iw);
    if (w < 8 || h < 8) return 0;
    unsigned char *px = (unsigned char *)calloc((size_t)w * (size_t)h * 4, 1);
    if (!px) return 0;
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(px, (size_t)w, (size_t)h, 8, (size_t)w * 4,
                                             cs, kCGImageAlphaNoneSkipLast | kCGBitmapByteOrder32Big);
    CGColorSpaceRelease(cs);
    if (!ctx) { free(px); return 0; }
    // 翻转 y：CGBitmapContext 原点在左下，翻过来之后 row0 才是屏幕顶部
    CGContextTranslateCTM(ctx, 0, (CGFloat)h);
    CGContextScaleCTM(ctx, 1, -1);
    CGContextDrawImage(ctx, CGRectMake(0, 0, (CGFloat)w, (CGFloat)h), cg);
    CGContextRelease(ctx);
    g->w = w; g->h = h; g->px = px;
    return 1;
}

// 在框外一圈采底色（框内是文字笔画，采进去会把白底拉成灰）
static void avRingColor(AVGrid *g, double bx0, double by0, double bx1, double by1,
                        int *rr, int *gg, int *bb, int *sat, int *uni) {
    *rr = 255; *gg = 255; *bb = 255; *sat = 0; *uni = 100;
    if (!g || !g->px) return;
    int x0 = (int)bx0, y0 = (int)by0, x1 = (int)bx1, y1 = (int)by1;
    if (x1 <= x0) x1 = x0 + 1;
    if (y1 <= y0) y1 = y0 + 1;
    int pad = 2;
    int ax0 = x0 - pad, ay0 = y0 - pad, ax1 = x1 + pad, ay1 = y1 + pad;
    if (ax0 < 0) ax0 = 0;
    if (ay0 < 0) ay0 = 0;
    if (ax1 > g->w) ax1 = g->w;
    if (ay1 > g->h) ay1 = g->h;
    if (ax1 <= ax0 || ay1 <= ay0) return;
    double sr = 0, sg = 0, sb = 0, s2 = 0;
    long n = 0;
    for (int y = ay0; y < ay1; y++) {
        const unsigned char *row = g->px + (size_t)y * (size_t)g->w * 4;
        for (int x = ax0; x < ax1; x++) {
            if (x >= x0 && x < x1 && y >= y0 && y < y1) continue;   // 跳过文字本体
            const unsigned char *p = row + (size_t)x * 4;
            double lum = 0.299 * p[0] + 0.587 * p[1] + 0.114 * p[2];
            sr += p[0]; sg += p[1]; sb += p[2]; s2 += lum * lum;
            n++;
        }
    }
    if (n <= 0) return;
    double mr = sr / n, mg = sg / n, mb = sb / n;
    double ml = 0.299 * mr + 0.587 * mg + 0.114 * mb;
    double var = s2 / n - ml * ml;
    if (var < 0) var = 0;
    double sd = sqrt(var);
    *rr = (int)(mr + 0.5); *gg = (int)(mg + 0.5); *bb = (int)(mb + 0.5);
    double mx = mr > mg ? mr : mg; if (mb > mx) mx = mb;
    double mn = mr < mg ? mr : mg; if (mb < mn) mn = mb;
    *sat = mx <= 0 ? 0 : (int)((mx - mn) * 100.0 / mx);
    int u = 100 - (int)(sd * 2.2);
    if (u < 0) u = 0;
    if (u > 100) u = 100;
    *uni = u;
}

// 图片块：电商卡片的标题/价格大量是**画在商品图上**的，OCR 拿不到字，
// 于是整张卡在文字层里是空的（14:07 实测 blk4/5/6 全是 tap=0、price 空）。
// 这里按「有纹理 + 不是文字」扫出照片区域，交给上层当卡片的骨架。
static int avPicScan(AVGrid *g, double ptPerPx,
                     const double *tb, int tbN, char *out, int outSz) {
    if (!out || outSz < 64) return 0;
    out[0] = 0;
    if (!g || !g->px) return 0;
    int cell = 6;
    int cw = g->w / cell, ch = g->h / cell;
    if (cw < 8 || ch < 8) return 0;
    unsigned char *mask = (unsigned char *)calloc((size_t)cw * (size_t)ch, 1);
    int *stack = (int *)calloc((size_t)cw * (size_t)ch, sizeof(int));
    if (!mask || !stack) { free(mask); free(stack); return 0; }
    for (int cy = 0; cy < ch; cy++) {
        for (int cx = 0; cx < cw; cx++) {
            double px = cx * cell + cell * 0.5, py = cy * cell + cell * 0.5;
            int isText = 0;
            for (int k = 0; k < tbN; k++) {
                if (px >= tb[k * 4] - 1 && px <= tb[k * 4 + 2] + 1 &&
                    py >= tb[k * 4 + 1] - 1 && py <= tb[k * 4 + 3] + 1) { isText = 1; break; }
            }
            if (isText) continue;
            // 纹理：4x4 采样点的亮度极差。纯色 0~10，照片/贴图 60+
            int lo = 255, hi = 0;
            for (int sy = 0; sy < 4; sy++) {
                for (int sx = 0; sx < 4; sx++) {
                    int x = cx * cell + sx * cell / 4, y = cy * cell + sy * cell / 4;
                    if (x >= g->w || y >= g->h) continue;
                    const unsigned char *p = g->px + ((size_t)y * (size_t)g->w + (size_t)x) * 4;
                    int lum = (int)(0.299 * p[0] + 0.587 * p[1] + 0.114 * p[2]);
                    if (lum < lo) lo = lum;
                    if (lum > hi) hi = lum;
                }
            }
            if (hi - lo >= 45) mask[(size_t)cy * cw + cx] = 1;
        }
    }
    typedef struct { int x0, y0, x1, y1; long cnt; } AVPicCand;
    AVPicCand cand[16];
    int nc = 0;
    for (int cy = 0; cy < ch && nc < 16; cy++) {
        for (int cx = 0; cx < cw && nc < 16; cx++) {
            size_t idx = (size_t)cy * cw + cx;
            if (mask[idx] != 1) continue;
            int sp = 0;
            stack[sp++] = (int)idx;
            mask[idx] = 2;
            int x0 = cx, x1 = cx, y0 = cy, y1 = cy; long cnt = 0;
            while (sp > 0) {
                int cur = stack[--sp];
                int ux = cur % cw, uy = cur / cw;
                cnt++;
                if (ux < x0) x0 = ux;
                if (ux > x1) x1 = ux;
                if (uy < y0) y0 = uy;
                if (uy > y1) y1 = uy;
                for (int d = 0; d < 4; d++) {
                    int nx = ux + (d == 0 ? -1 : (d == 1 ? 1 : 0));
                    int ny = uy + (d == 2 ? -1 : (d == 3 ? 1 : 0));
                    if (nx < 0 || ny < 0 || nx >= cw || ny >= ch) continue;
                    size_t ni = (size_t)ny * cw + nx;
                    if (mask[ni] != 1) continue;
                    mask[ni] = 2;
                    stack[sp++] = ni;
                }
            }
            double wpt = (x1 - x0 + 1) * (double)cell * ptPerPx;
            double hpt = (y1 - y0 + 1) * (double)cell * ptPerPx;
            if (wpt < 60.0 || hpt < 50.0) continue;
            double area = wpt * hpt;
            if (area < 6000.0) continue;
            // 密度：连通块占外框的比例。文字段外框大但点少，会被这条挡掉
            double dens = (double)cnt / (double)((x1 - x0 + 1) * (y1 - y0 + 1));
            if (dens < 0.55) continue;
            cand[nc].x0 = x0; cand[nc].y0 = y0; cand[nc].x1 = x1; cand[nc].y1 = y1;
            cand[nc].cnt = (long)area; nc++;
        }
    }
    for (int i = 1; i < nc; i++) {
        for (int j = i - 1; j >= 0 && cand[j].cnt < cand[j + 1].cnt; j--) {
            AVPicCand t = cand[j]; cand[j] = cand[j + 1]; cand[j + 1] = t;
        }
    }
    int used = 0, emitted = 0;
    for (int i = 0; i < nc && emitted < 8 && used < outSz - 120; i++) {
        double x0pt = cand[i].x0 * (double)cell * ptPerPx;
        double y0pt = cand[i].y0 * (double)cell * ptPerPx;
        double wpt = (cand[i].x1 - cand[i].x0 + 1) * (double)cell * ptPerPx;
        double hpt = (cand[i].y1 - cand[i].y0 + 1) * (double)cell * ptPerPx;
        used += snprintf(out + used, (size_t)(outSz - used),
            "%s{\"x\":%.0f,\"y\":%.0f,\"w\":%.0f,\"h\":%.0f}",
            emitted ? "," : "", x0pt, y0pt, wpt, hpt);
        emitted++;
    }
    free(mask);
    free(stack);
    return emitted;
}

static int avIsRed(const unsigned char *p) {
    // 14:12 的教训：Siri 弹出会把整屏压暗，page 从 #FCFCFC 掉到 #7B7B7B，
    // 原来 r>110 的绝对阈值在主按钮偏暗时会漏。改成只比"红得明不明显"。
    int r = p[0], gg = p[1], b = p[2];
    return (r > 70 && r - gg > 32 && r - b > 32 && gg < 160);
}

// 全屏找红色连通块 → 主按钮候选（红底按钮就是电商 App 的「买」）
// 输出到 out：{"x":..,"y":..,"w":..,"h":..,"area":..,"rgb":"#RRGGBB"} 数组（不带方括号）
static int avRedScan(AVGrid *g, double ptPerPx, char *out, int outSz) {
    if (!out || outSz < 64) return 0;
    out[0] = 0;
    if (!g || !g->px) return 0;
    int cell = 4;
    int cw = g->w / cell, ch = g->h / cell;
    if (cw < 8 || ch < 8) return 0;
    unsigned char *mask = (unsigned char *)calloc((size_t)cw * (size_t)ch, 1);
    int *stack = (int *)calloc((size_t)cw * (size_t)ch, sizeof(int));
    if (!mask || !stack) { free(mask); free(stack); return 0; }
    for (int cy = 0; cy < ch; cy++) {
        for (int cx = 0; cx < cw; cx++) {
            int sx = cx * cell + cell / 2, sy = cy * cell + cell / 2;
            const unsigned char *p = g->px + ((size_t)sy * (size_t)g->w + (size_t)sx) * 4;
            if (avIsRed(p)) mask[(size_t)cy * cw + cx] = 1;
        }
    }
    // 收集所有够大的块，再按面积排序取前 6
    typedef struct { int x0, y0, x1, y1; long cnt; } AVRedCand;
    AVRedCand cand[24];
    int nc = 0;
    for (int cy = 0; cy < ch && nc < 24; cy++) {
        for (int cx = 0; cx < cw && nc < 24; cx++) {
            size_t idx = (size_t)cy * cw + cx;
            if (!mask[idx] || mask[idx] == 2) continue;
            int sp = 0;
            stack[sp++] = (int)idx;
            mask[idx] = 2;
            int x0 = cx, x1 = cx, y0 = cy, y1 = cy; long cnt = 0;
            while (sp > 0) {
                int cur = stack[--sp];
                int ux = cur % cw, uy = cur / cw;
                cnt++;
                if (ux < x0) x0 = ux;
                if (ux > x1) x1 = ux;
                if (uy < y0) y0 = uy;
                if (uy > y1) y1 = uy;
                for (int d = 0; d < 4; d++) {
                    int nx = ux + (d == 0 ? -1 : (d == 1 ? 1 : 0));
                    int ny = uy + (d == 2 ? -1 : (d == 3 ? 1 : 0));
                    if (nx < 0 || ny < 0 || nx >= cw || ny >= ch) continue;
                    size_t ni = (size_t)ny * cw + nx;
                    if (mask[ni] != 1) continue;
                    mask[ni] = 2;
                    stack[sp++] = ni;
                }
            }
            double wpt = (x1 - x0 + 1) * (double)cell * ptPerPx;
            double hpt = (y1 - y0 + 1) * (double)cell * ptPerPx;
            double apt = wpt * hpt;
            if (apt < 2000.0 || wpt < 90.0 || hpt < 26.0) continue;
            if (wpt / (hpt > 1 ? hpt : 1) > 9.0) continue;      // 细长条不算按钮
            // 14:16 的教训：整片红色商品图/促销横幅也被当成按钮了（420x300、200x140）。
            // 真按钮是"实心矩形"：填满外框，而且不会太厚。
            if (hpt > 80.0 || wpt > 430.0) continue;
            double fill = (double)cnt / (double)((x1 - x0 + 1) * (y1 - y0 + 1));
            if (fill < 0.72) continue;
            cand[nc].x0 = x0; cand[nc].y0 = y0; cand[nc].x1 = x1; cand[nc].y1 = y1;
            cand[nc].cnt = cnt; nc++;
        }
    }
    // 面积降序
    for (int i = 1; i < nc; i++) {
        for (int j = i - 1; j >= 0 && cand[j].cnt < cand[j + 1].cnt; j--) {
            AVRedCand t = cand[j]; cand[j] = cand[j + 1]; cand[j + 1] = t;
        }
    }
    int used = 0, emitted = 0;
    for (int i = 0; i < nc && emitted < 6 && used < outSz - 120; i++) {
        double x0pt = cand[i].x0 * (double)cell * ptPerPx;
        double y0pt = cand[i].y0 * (double)cell * ptPerPx;
        double wpt = (cand[i].x1 - cand[i].x0 + 1) * (double)cell * ptPerPx;
        double hpt = (cand[i].y1 - cand[i].y0 + 1) * (double)cell * ptPerPx;
        used += snprintf(out + used, (size_t)(outSz - used),
            "%s{\"x\":%.0f,\"y\":%.0f,\"w\":%.0f,\"h\":%.0f,\"kind\":\"red\"}",
            emitted ? "," : "", x0pt + wpt * 0.5, y0pt + hpt * 0.5, wpt, hpt);
        emitted++;
    }
    free(mask);
    free(stack);
    return emitted;
}

// 返回 1 = 有结果（json 已填 items，可能为空数组），0 = 失败（json 里带 error 码）
// ============ 12-11 14:3x：Siri 压暗补偿 ============
// 实测三帧：page #E5E1E1（面板没挡）→ #7B7B7B → #838383（面板挡着）。
// 压暗是「整幅乘一个系数 + 混黑」，属于线性变换，可逆：
//   先估出画面基准亮度 base，再整幅乘 240/base，红块/白底/纹理极差这些
//   绝对阈值就重新有意义（不必再为压暗放宽阈值，放宽只会越放越糊）。
// 估计窗口只取画面上方 74%：Siri 自己的面板在底部，它没被压暗，会污染估计。
static double avDimGain(CGImageRef cg) {
    if (!cg) return 1.0;
    AVGrid t;
    memset(&t, 0, sizeof t);
    if (!avGridMake(cg, 160, &t)) return 1.0;
    int yEnd = (int)(t.h * 0.74);
    if (yEnd < 16) yEnd = t.h;
    int hist[256];
    memset(hist, 0, sizeof hist);
    long n = 0;
    for (int y = 0; y < yEnd; y++) {
        const unsigned char *row = t.px + (size_t)y * (size_t)t.w * 4;
        for (int x = 0; x < t.w; x++) {
            const unsigned char *p = row + (size_t)x * 4;
            int lum = (int)(0.299 * p[0] + 0.587 * p[1] + 0.114 * p[2]);
            hist[lum & 255]++;
            n++;
        }
    }
    avGridFree(&t);
    if (n < 64) return 1.0;
    // 95 分位（从亮端往下数 5%）：电商页面的大片白底/浅底落在这一段
    long need = (long)(n * 0.05);
    if (need < 1) need = 1;
    long acc = 0;
    int base = 0;
    for (int v = 255; v >= 0; v--) {
        acc += hist[v];
        if (acc >= need) { base = v; break; }
    }
    double g = 1.0;
    if (base > 30 && base < 216) {
        g = 240.0 / (double)base;
        if (g < 1.0) g = 1.0;
        if (g > 2.6) g = 2.6;
    }
    SBLogSync("AV gain siri=%d base=%d gain=%.2f", SBSiriVisible(), base, g);
    return g;
}

// 14:3x 的教训：CGBitmapContextCreateImage 出来的图像与位图缓冲是「写时复制」共享，
// 建完图立刻 free(px) 会让 Vision 读到被复用的脏内存 —— 14:29/14:34 两轮识别结果
// 全成了「苛承！资我內胡小广十领」这种错字，红色大色块却还对，就是这个原因。
// 改成用 CGDataProviderCreateWithData 托管这块内存，图像活多久它就活多久。
static void avFreePx(void *info, const void *data, size_t size) {
    (void)info; (void)size;
    free((void *)data);
}

// 把整幅按 gain 线性拉回，返回新的 CGImage（调用方负责 CGImageRelease）。
// 失败返回 NULL，调用方继续用原图，不影响主流程。
static CGImageRef avApplyGain(CGImageRef cg, double gain) {
    if (!cg || gain <= 1.02) return NULL;
    size_t w = CGImageGetWidth(cg), h = CGImageGetHeight(cg);
    if (!w || !h) return NULL;
    if (w > 4000 || h > 8000) return NULL;              // 防御：异常大图不做
    unsigned char *px = (unsigned char *)calloc(w * h * 4, 1);
    if (!px) return NULL;
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(px, w, h, 8, w * 4, cs,
                                             kCGImageAlphaNoneSkipLast | kCGBitmapByteOrder32Big);
    CGColorSpaceRelease(cs);
    if (!ctx) { free(px); return NULL; }
    CGContextTranslateCTM(ctx, 0, (CGFloat)h);
    CGContextScaleCTM(ctx, 1, -1);
    CGContextDrawImage(ctx, CGRectMake(0, 0, (CGFloat)w, (CGFloat)h), cg);
    unsigned char lut[256];
    for (int i = 0; i < 256; i++) {
        int v = (int)(i * gain + 0.5);
        lut[i] = (unsigned char)(v > 255 ? 255 : v);
    }
    size_t cnt = w * h;
    for (size_t i = 0; i < cnt; i++) {
        unsigned char *p = px + i * 4;
        p[0] = lut[p[0]];
        p[1] = lut[p[1]];
        p[2] = lut[p[2]];
    }
    CGContextRelease(ctx);   // 只是用完上下文，px 仍归我们管
    // 不再用 CGBitmapContextCreateImage（它与缓冲写时复制共享，缓冲一放就烂），
    // 改成自己建 provider：内存交给 CG 托管，图像释放时回调里 free。
    CGColorSpaceRef cs2 = CGColorSpaceCreateDeviceRGB();
    CGDataProviderRef prov = CGDataProviderCreateWithData(NULL, px, w * h * 4, avFreePx);
    CGImageRef out = NULL;
    if (cs2 && prov) {
        out = CGImageCreate(w, h, 8, 32, w * 4, cs2,
                            kCGImageAlphaNoneSkipLast | kCGBitmapByteOrder32Big,
                            prov, NULL, false, kCGRenderingIntentDefault);
    }
    if (prov) CGDataProviderRelease(prov);
    if (cs2) CGColorSpaceRelease(cs2);
    if (!out) free(px);
    return out;
}


// 最近一次的 OCR 条目（pt 坐标），给统一屏幕模型用
static AVItem g_avItems[120];
static int g_avCount = 0;

int SBAVisionLastItems(AVItem *out, int cap) {
    if (!out || cap <= 0) return 0;
    int n = g_avCount < cap ? g_avCount : cap;
    for (int i = 0; i < n; i++) out[i] = g_avItems[i];
    return n;
}

// 12-11：截图方向不能靠猜。avUprightImage 按 UIImage.imageOrientation 拍平；
// 若正向仍认不准（平均置信度低），avRotate180 翻一遍再比。
static CGImageRef avRotate180(CGImageRef src) {
    if (!src) return NULL;
    size_t w = CGImageGetWidth(src), h = CGImageGetHeight(src);
    if (!w || !h) return NULL;
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(NULL, w, h, 8, 0, cs,
                        kCGImageAlphaNoneSkipLast | kCGBitmapByteOrder32Big);
    CGColorSpaceRelease(cs);
    if (!ctx) return NULL;
    CGContextTranslateCTM(ctx, (CGFloat)w, (CGFloat)h);
    CGContextRotateCTM(ctx, (CGFloat)M_PI);
    CGContextDrawImage(ctx, CGRectMake(0, 0, (CGFloat)w, (CGFloat)h), src);
    CGImageRef out = CGBitmapContextCreateImage(ctx);
    CGContextRelease(ctx);
    return out;
}

static CGImageRef avUprightImage(id img) {
    if (!img) return NULL;
    @try {
        long orient = ((long (*)(id, SEL))objc_msgSend)(img, sel_registerName("imageOrientation"));
        CGSize sz = ((CGSize (*)(id, SEL))objc_msgSend)(img, sel_registerName("size"));
        SBLogSync("AV img orient=%ld size=%.0fx%.0f", orient, sz.width, sz.height);
        if (orient == 0) return NULL;
        if (sz.width < 2 || sz.height < 2) return NULL;
        void (*bgn)(CGSize, BOOL, double) = (void (*)(CGSize, BOOL, double))
                        dlsym(RTLD_DEFAULT, "UIGraphicsBeginImageContextWithOptions");
        id (*get)(void) = (id (*)(void))dlsym(RTLD_DEFAULT, "UIGraphicsGetImageFromCurrentImageContext");
        void (*end)(void) = (void (*)(void))dlsym(RTLD_DEFAULT, "UIGraphicsEndImageContext");
        if (!bgn || !get || !end) return NULL;
        bgn(sz, NO, 1.0);
        ((void (*)(id, SEL, CGRect))objc_msgSend)(img, sel_registerName("drawInRect:"),
                        CGRectMake(0, 0, sz.width, sz.height));
        id out = get();
        end();
        if (!out) return NULL;
        CGImageRef c = ((CGImageRef (*)(id, SEL))objc_msgSend)(out, sel_registerName("CGImage"));
        if (c) CGImageRetain(c);
        return c;
    } @catch (id e) {
        SBLogSync("AV upright threw");
        return NULL;
    }
}

int SBAVisionOCR(const char *jpgPath, int ptW, int ptH, int maxItems, char *json, int jsonSz) {
    g_avCount = 0;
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
        CGImageRef upright = avUprightImage(img);
        if (upright) { cg = upright; SBLogSync("AV upright applied"); }

        // ---- 2.5 压暗补偿：面板挡着时整屏被乘暗，先拉回来再交给 Vision ----
        // 顺序很关键：必须在建 handler 之前换图，否则 Vision 吃的还是暗图。
        CGImageRef norm = NULL;
        {
            double g0 = avDimGain(cg);
            if (g0 > 1.05) {
                norm = avApplyGain(cg, g0);
                if (norm) {
                    SBLogSync("AV norm gain=%.2f apply=1", g0);
                    cg = norm;
                } else {
                    SBLogSync("AV norm gain=%.2f apply=0 fallback", g0);
                }
            }
        }

        // ---- 3/4. handler + 两次尝试（正向 / 180°），谁准用谁 ----
        // 截图方向不能猜：中文一旦被倒着认，平均置信度会明显掉，所以翻一遍再比。
        Class HC = objc_getClass("VNImageRequestHandler");
        Class RC = objc_getClass("VNRecognizeTextRequest");
        id emptyDict = ((id (*)(id, SEL))objc_msgSend)(objc_getClass("NSDictionary"),
                            sel_registerName("dictionary"));

        id req = ((id (*)(id, SEL))objc_msgSend)(
                    ((id (*)(id, SEL))objc_msgSend)((id)RC, sel_registerName("alloc")),
                    sel_registerName("init"));
        if (!req) {
            snprintf(json, jsonSz, "{\"count\":0,\"items\":[],\"error\":\"REQUEST_INIT_FAILED\"}");
            if (upright) CGImageRelease(upright);
            if (norm) CGImageRelease(norm);
            return 0;
        }

        // 0 = accurate，1 = fast。accurate 慢一些但中文准得多。
        ((void (*)(id, SEL, long))objc_msgSend)(req, sel_registerName("setRecognitionLevel:"), 0);
        ((void (*)(id, SEL, signed char))objc_msgSend)(req, sel_registerName("setUsesLanguageCorrection:"), 1);

        // 语言必须是实例方法上设置；探测失败就强制中英，不能静默退回英文。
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
                    const char *ls = o ? ((const char *(*)(id, SEL))objc_msgSend)(o,
                                        sel_registerName("UTF8String")) : NULL;
                    if (ls && !strncmp(ls, "zh", 2)) { hasZh = YES; }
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

        id results = nil;
        id h0 = nil, h1 = nil;   // handler 必须活到读完 observation，否则访问结果会崩
        CGImageRef usedCg = cg;
        CGImageRef rot = NULL;
        double bestAvg = -1.0;
        int hadErr = 0;

        for (int pass = 0; pass < 2; pass++) {
            if (pass == 1) {
                if (bestAvg >= 0.55) break;      // 正向已经够准，不必再翻
                rot = avRotate180(cg);
                if (!rot) break;
            }
            CGImageRef cand = (pass == 1) ? rot : cg;

            id handler = ((id (*)(id, SEL, CGImageRef, id))objc_msgSend)(
                            ((id (*)(id, SEL))objc_msgSend)((id)HC, sel_registerName("alloc")),
                            sel_registerName("initWithCGImage:options:"), cand, emptyDict);
            if (!handler) { SBLogSync("AV handler nil pass=%d", pass); continue; }

            id nserr = nil;
            @try {
                ((void (*)(id, SEL, id, id *))objc_msgSend)(handler,
                    sel_registerName("performRequests:error:"), SBArr1(req), &nserr);
            } @catch (id e) {
                SBLogSync("AV perform threw pass=%d", pass);
            }
            if (nserr) hadErr = 1;

            id res = ((id (*)(id, SEL))objc_msgSend)(req, sel_registerName("results"));
            unsigned long rn = res ? ((unsigned long (*)(id, SEL))objc_msgSend)(res, sel_registerName("count")) : 0;
            double sum = 0;
            unsigned long cnt = 0;
            for (unsigned long i = 0; i < rn; i++) {
                id ob = ((id (*)(id, SEL, unsigned long))objc_msgSend)(res, sel_registerName("objectAtIndex:"), i);
                if (!ob) continue;
                id cd = ((id (*)(id, SEL, unsigned long))objc_msgSend)(ob, sel_registerName("topCandidates:"), 1);
                if (!cd) continue;
                if (((unsigned long (*)(id, SEL))objc_msgSend)(cd, sel_registerName("count")) == 0) continue;
                id c00 = ((id (*)(id, SEL, unsigned long))objc_msgSend)(cd, sel_registerName("objectAtIndex:"), 0);
                if (!c00) continue;
                sum += ((float (*)(id, SEL))objc_msgSend)(c00, sel_registerName("confidence"));
                cnt++;
            }
            double avg = cnt ? sum / (double)cnt : 0;
            SBLogSync("AV pass=%d n=%lu avg=%.2f", pass, rn, avg);

            if (rn > 0 && avg > bestAvg) {
                bestAvg = avg;
                results = res;
                usedCg = cand;
            }
            if (pass == 0) h0 = handler; else h1 = handler;
        }

        cg = usedCg;
        SBLogSync("AV best avg=%.2f rot=%d", bestAvg, (usedCg == rot && rot) ? 1 : 0);

        unsigned long total = results
            ? ((unsigned long (*)(id, SEL))objc_msgSend)(results, sel_registerName("count")) : 0;

        if (total == 0 && hadErr) {
            SBLogSync("AV ocr failed with error, 0 results");
            snprintf(json, jsonSz, "{\"count\":0,\"items\":[],\"error\":\"OCR_FAILED_WITH_ERROR\"}");
            avRel(req);
            avRel(h1);
            avRel(h0);
            if (rot) CGImageRelease(rot);
            if (upright) CGImageRelease(upright);
            if (norm) CGImageRelease(norm);
            return 0;
        }

        // ---- 5. 转成屏幕点坐标（boundingBox 归一化、原点左下）----
        // 12-11 14:0x：顺手把小图渲出来，给每条文字采底色 + 扫红块。
        // 172 宽 ≈ 屏幕 1/2.5，够判"是不是一整块纯色"，又不至于拖慢 OCR。
        AVGrid grid;
        int haveGrid = avGridMake(cg, 172, &grid);
        double ptPerPx = grid.w > 0 ? (double)ptW / (double)grid.w : 2.5;

        int used = 0;
        used += snprintf(json + used, (size_t)(jsonSz - used),
                         "{\"count\":%lu,\"width\":%d,\"height\":%d,\"items\":[",
                         (unsigned long)total, ptW, ptH);
        int emitted = 0;
        // 去重表：同一句话被识别两遍（大小框各一次）是常态，重复报会把清单撑爆
        static char seenTxt[96][96];
        static double seenX[96], seenY[96];
        int seenN = 0;
        // 文字框（小图坐标），给图片块扫描当"这里不是图"的排除区
        double tb[96 * 4];
        int tbN = 0;
        for (unsigned long i = 0; i < total && emitted < maxItems && used < jsonSz - 620; i++) {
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

            // 置信度太低的（「或X」「-H」这类碎片）直接丢，别让它变成可点项
            if (conf < 0.25f) continue;
            // 同文本 + 8pt 内重复 → 跳过
            int dup = 0;
            for (int k = 0; k < seenN; k++) {
                if (strcmp(seenTxt[k], cs) != 0) continue;
                double dx = seenX[k] - cx, dy = seenY[k] - cy;
                if (dx < 0) dx = -dx;
                if (dy < 0) dy = -dy;
                if (dx < 10 && dy < 10) { dup = 1; break; }
            }
            if (dup) continue;
            if (seenN < 96) {
                snprintf(seenTxt[seenN], sizeof seenTxt[0], "%s", cs);
                seenX[seenN] = cx; seenY[seenN] = cy; seenN++;
            }

            int cr = 255, cg2 = 255, cb = 255, csat = 0, cuni = 100;
            if (haveGrid) {
                double gx0 = bb.origin.x * grid.w;
                double gx1 = (bb.origin.x + bb.size.width) * grid.w;
                double gy0 = (1.0 - bb.origin.y - bb.size.height) * grid.h;
                double gy1 = (1.0 - bb.origin.y) * grid.h;
                avRingColor(&grid, gx0, gy0, gx1, gy1, &cr, &cg2, &cb, &csat, &cuni);
                if (tbN < 96) {
                    tb[tbN * 4] = gx0; tb[tbN * 4 + 1] = gy0;
                    tb[tbN * 4 + 2] = gx1; tb[tbN * 4 + 3] = gy1; tbN++;
                }
            }
            int cred = (cr > 70 && cr - cg2 > 32 && cr - cb > 32) ? 1 : 0;

            if (g_avCount < 120) {
                AVItem *d = &g_avItems[g_avCount++];
                d->x = cx; d->y = cy;
                d->w = bb.size.width * (double)ptW;
                d->h = bb.size.height * (double)ptH;
                d->conf = conf;
                snprintf(d->text, sizeof d->text, "%s", cs);
            }

            char esc[420];
            avEsc(cs, esc, (int)sizeof esc);
            used += snprintf(json + used, (size_t)(jsonSz - used),
                "%s{\"text\":\"%s\",\"conf\":%.2f,\"x\":%.0f,\"y\":%.0f,\"w\":%.0f,\"h\":%.0f,"
                "\"bg\":\"#%02X%02X%02X\",\"sat\":%d,\"uni\":%d,\"red\":%d}",
                emitted ? "," : "", esc, conf, cx, cy,
                bb.size.width * (double)ptW, bb.size.height * (double)ptH,
                cr & 255, cg2 & 255, cb & 255, csat, cuni, cred);
            emitted++;
        }
        used += snprintf(json + used, (size_t)(jsonSz - used), "],\"emitted\":%d", emitted);

        // 红块（主按钮候选）单独一个数组：不带 text 键，不会被 sbPddSplit 当文字读走
        char red[640];
        int nr = haveGrid ? avRedScan(&grid, ptPerPx, red, (int)sizeof red) : 0;
        used += snprintf(json + used, (size_t)(jsonSz - used), ",\"blocks\":[%s]", nr ? red : "");
        // 图片块：文字层为空的地方靠它兜底
        char pics[780];
        int np = haveGrid ? avPicScan(&grid, ptPerPx, tb, tbN, pics, (int)sizeof pics) : 0;
        used += snprintf(json + used, (size_t)(jsonSz - used), ",\"pics\":[%s]", np ? pics : "");
        used += snprintf(json + used, (size_t)(jsonSz - used), "}");

        avGridFree(&grid);
        SBLogSync("AV ocr total=%lu emitted=%d red=%d pics=%d grid=%d",
                  (unsigned long)total, emitted, nr, np, haveGrid);
        avRel(req);
        avRel(h1);
        avRel(h0);
        if (rot) CGImageRelease(rot);
        if (upright) CGImageRelease(upright);
        if (norm) CGImageRelease(norm);
        return 1;
    }
}

// ================= 弹窗/浮层显式识别（只读，不改 OCR 现有逻辑）=================
// 原理：把截图缩到 48x104 灰度，取四周边缘的平均亮度当"背景底色"，
// 然后找"中间一整块明显比四周亮"的矩形。三个条件同时成立才算：
//   ① 矩形面积 ≥ 全屏 12%   ② 宽 ≥ 40%、高 ≥ 30%
//   ③ 矩形内部比外部亮 ≥ 14 灰阶（弹窗把背景压暗，卡片自己没被压）
// 好处：不依赖文案、不依赖 AX，视频层/自绘弹层也能抓到。
int SBAVisionPanel(const char *jpgPath, int *ox, int *oy, int *ow, int *oh,
                   int *inLum, int *outLum) {
    if (ox) *ox = 0;
    if (oy) *oy = 0;
    if (ow) *ow = 0;
    if (oh) *oh = 0;
    if (inLum) *inLum = 0;
    if (outLum) *outLum = 0;
    if (!jpgPath) return 0;

    Class UIImageC = objc_getClass("UIImage");
    if (!UIImageC) return 0;
    id img = ((id (*)(id, SEL, id))objc_msgSend)((id)UIImageC,
                sel_registerName("imageWithContentsOfFile:"), SBStr(jpgPath));
    if (!img) return 0;
    CGImageRef cg = ((CGImageRef (*)(id, SEL))objc_msgSend)(img, sel_registerName("CGImage"));
    if (!cg) return 0;
    CGImageRef up = avUprightImage(img);
    if (up) cg = up;

    const size_t SW = 48, SH = 104;
    static unsigned char buf[48 * 104 * 4];
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(buf, SW, SH, 8, SW * 4, cs,
                        kCGImageAlphaNoneSkipFirst | kCGBitmapByteOrder32Little);
    CGColorSpaceRelease(cs);
    if (!ctx) { if (up) CGImageRelease(up); return 0; }
    CGContextSetInterpolationQuality(ctx, 2);
    CGContextDrawImage(ctx, CGRectMake(0, 0, (CGFloat)SW, (CGFloat)SH), cg);
    CGContextRelease(ctx);
    if (up) CGImageRelease(up);

    int lum[48 * 104];
    for (int j = 0; j < (int)SH; j++) {
        for (int i = 0; i < (int)SW; i++) {
            unsigned char *p4 = buf + (j * SW + i) * 4;
            lum[j * SW + i] = (p4[0] + p4[1] + p4[2]) / 3;
        }
    }

    // 边缘底色
    long esum = 0; int ecnt = 0;
    for (int j = 0; j < (int)SH; j++) {
        for (int i = 0; i < (int)SW; i++) {
            if (i < 2 || i >= (int)SW - 2 || j < 3 || j >= (int)SH - 3) {
                esum += lum[j * SW + i]; ecnt++;
            }
        }
    }
    int edge = ecnt ? (int)(esum / ecnt) : 0;
    int thr = edge + 16;

    int x0 = 999, y0 = 999, x1 = -1, y1 = -1;
    for (int j = 3; j < (int)SH - 3; j++) {
        for (int i = 2; i < (int)SW - 2; i++) {
            if (lum[j * SW + i] < thr) continue;
            if (i < x0) x0 = i;
            if (i > x1) x1 = i;
            if (j < y0) y0 = j;
            if (j > y1) y1 = j;
        }
    }
    if (x1 <= x0 || y1 <= y0) return 0;

    int bw = x1 - x0 + 1, bh = y1 - y0 + 1;
    if (bw < (int)(SW * 0.40) || bh < (int)(SH * 0.30)) return 0;
    if ((double)bw * bh < 0.12 * (double)(SW * SH)) return 0;

    long isum = 0; int icnt = 0, osum = 0, ocnt = 0;
    for (int j = 0; j < (int)SH; j++) {
        for (int i = 0; i < (int)SW; i++) {
            if (i >= x0 && i <= x1 && j >= y0 && j <= y1) { isum += lum[j * SW + i]; icnt++; }
            else { osum += lum[j * SW + i]; ocnt++; }
        }
    }
    int inAvg = icnt ? (int)(isum / icnt) : 0;
    int outAvg = ocnt ? (int)(osum / ocnt) : 0;
    if (inLum) *inLum = inAvg;
    if (outLum) *outLum = outAvg;
    if (inAvg - outAvg < 14) return 0;

    // 采样坐标 j 是从下往上（CGContext 原点在左下），转成屏幕 pt 的左上原点
    double sx = 430.0 / (double)SW, sy = 932.0 / (double)SH;
    if (ox) *ox = (int)(x0 * sx);
    if (oy) *oy = (int)(((double)SH - 1 - y1) * sy);
    if (ow) *ow = (int)(bw * sx);
    if (oh) *oh = (int)(bh * sy);
    return 1;
}

// 页面指纹：把截图缩到 48x104 灰度做 FNV-1a 64 位 hash。
// 目的不是"识别页面"，而是"这一帧和上一帧是不是同一个画面"，用来判断要不要重扫。
// 成本 <10ms，比 OCR 便宜两个数量级。
unsigned long long SBAVisionSig(const char *jpgPath) {
    if (!jpgPath) return 0;
    Class UIImageC = objc_getClass("UIImage");
    if (!UIImageC) return 0;
    id img = ((id (*)(id, SEL, id))objc_msgSend)((id)UIImageC,
                sel_registerName("imageWithContentsOfFile:"), SBStr(jpgPath));
    if (!img) return 0;
    CGImageRef cg = ((CGImageRef (*)(id, SEL))objc_msgSend)(img, sel_registerName("CGImage"));
    if (!cg) return 0;
    CGImageRef up = avUprightImage(img);
    if (up) cg = up;

    const size_t SW = 48, SH = 104;
    static unsigned char buf[48 * 104 * 4];
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(buf, SW, SH, 8, SW * 4, cs,
                        kCGImageAlphaNoneSkipFirst | kCGBitmapByteOrder32Little);
    CGColorSpaceRelease(cs);
    if (!ctx) { if (up) CGImageRelease(up); return 0; }
    CGContextSetInterpolationQuality(ctx, 2);
    CGContextDrawImage(ctx, CGRectMake(0, 0, (CGFloat)SW, (CGFloat)SH), cg);
    CGContextRelease(ctx);
    if (up) CGImageRelease(up);

    unsigned long long h = 1469598103934665603ULL;
    for (size_t i = 0; i < SW * SH; i++) {
        unsigned char *p4 = buf + i * 4;
        int g = (p4[0] + p4[1] + p4[2]) / 3;
        h ^= (unsigned long long)(g & 0xFF);
        h *= 1099511628211ULL;
    }
    return h;
}
