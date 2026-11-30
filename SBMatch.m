// SBMatch.m —— 1.8.105：中文同音 / 近音 / 序数 / 口语填充 的统一匹配层
//
// 背景：Siri 的 ASR 对短词极不稳（上滑→上华/上画、晚上好、下滑→下华…），
// 云端模型给的 tap 文案也常带「第一个」这种序数，美团等自绘页面 label 又带括号。
// 这里把「两句话是不是同一个意思」收敛成一个函数，所有模块共用：
//   SBFuzzyContains  文本里含不含目标（同音算命中，容忍若干字错）
//   SBFuzzyScore     两串相似度 0..100（给候选打分排序）
//   SBStripOrdinal   剥「第一个 / 第二条 / 第3个」，返回序号与实体词
//   SBStripFill      去「请 / 帮我 / 一下 / 那个 / 吧」等口语壳
// 拼音数据来自 py_table.inc（gen_py.py 生成，GB2312 6763 字，无声调）。

#import <Foundation/Foundation.h>
#include <string.h>
#include <stdlib.h>
#include <stdio.h>
#include <ctype.h>
#include "py_table.inc"

typedef struct { uint32_t cp; int py; } SBU;

// 二分查拼音组编号，0 = 表里没有
static int sbPyOf(uint32_t cp) {
    int lo = 0, hi = (int)SB_PY_TAB_N - 1;
    while (lo <= hi) {
        int mid = (lo + hi) >> 1;
        if (kPyTab[mid].cp == cp) return kPyTab[mid].py;
        if (kPyTab[mid].cp < cp) lo = mid + 1;
        else hi = mid - 1;
    }
    return 0;
}

// UTF-8 -> 码位数组（非汉字/非表内字的 py=0，靠码位本身比较）
static int sbDecode(const char *s, SBU *out, int cap) {
    if (!s) return 0;
    const unsigned char *p = (const unsigned char *)s;
    int n = 0;
    while (*p && n < cap) {
        uint32_t cp = 0;
        if (*p < 0x80) { cp = *p; p++; }
        else if ((*p & 0xE0) == 0xC0 && p[1]) { cp = ((p[0] & 0x1F) << 6) | (p[1] & 0x3F); p += 2; }
        else if ((*p & 0xF0) == 0xE0 && p[1] && p[2]) {
            cp = ((p[0] & 0x0F) << 12) | ((p[1] & 0x3F) << 6) | (p[2] & 0x3F); p += 3;
        } else if ((*p & 0xF8) == 0xF0 && p[1] && p[2] && p[3]) {
            cp = ((p[0] & 0x07) << 18) | ((p[1] & 0x3F) << 12) | ((p[2] & 0x3F) << 6) | (p[3] & 0x3F); p += 4;
        } else { p++; continue; }
        out[n].cp = cp;
        out[n].py = sbPyOf(cp);
        n++;
    }
    return n;
}

// 单字比较代价：完全相同 0；同音（同拼音组）0；否则 1
static inline int sbCost(const SBU *a, const SBU *b) {
    if (a->cp == b->cp) return 0;
    if (a->py > 0 && b->py > 0 && a->py == b->py) return 0;
    return 1;
}

// 编辑距离，超过 cap 直接返回 cap+1（省时间）
static int sbDist(const SBU *a, int na, const SBU *b, int nb, int cap) {
    if (na <= 0 || nb <= 0) return (na > nb ? na : nb);
    if (na - nb > cap || nb - na > cap) return cap + 1;
    int prev[256], cur[256];
    if (nb + 1 > 256) return cap + 1;
    for (int j = 0; j <= nb; j++) prev[j] = j;
    for (int i = 1; i <= na; i++) {
        cur[0] = i;
        int rowMin = cur[0];
        for (int j = 1; j <= nb; j++) {
            int sub = prev[j - 1] + sbCost(&a[i - 1], &b[j - 1]);
            int del = prev[j] + 1;
            int ins = cur[j - 1] + 1;
            int v = sub < del ? sub : del;
            if (ins < v) v = ins;
            cur[j] = v;
            if (v < rowMin) rowMin = v;
        }
        if (rowMin > cap) return cap + 1;
        memcpy(prev, cur, sizeof(int) * (size_t)(nb + 1));
    }
    return prev[nb];
}

// 容错预算：2 字以内只认同音（错一个字就换意思了），越长的句子越松
static int sbTol(int n) {
    if (n <= 2) return 0;
    if (n <= 4) return 1;
    if (n <= 7) return 2;
    return 3;
}

int SBFuzzyContains(const char *text, const char *kw) {
    if (!text || !kw || !kw[0]) return 0;
    if (strstr(text, kw)) return 1;          // 精确快路径
    SBU a[192], b[96];
    int na = sbDecode(text, a, 192);
    int nb = sbDecode(kw, b, 96);
    if (na <= 0 || nb <= 0 || nb > na) return 0;
    int tol = sbTol(nb);
    for (int i = 0; i + nb <= na; i++) {
        int d = sbDist(a + i, nb, b, nb, tol);
        if (d <= tol) return 1;
    }
    return 0;
}

// 两串整体相似度 0..100（用于候选排序：快捷指令名 / App 名 / label）
int SBFuzzyScore(const char *a, const char *b) {
    if (!a || !b || !a[0] || !b[0]) return 0;
    if (!strcmp(a, b)) return 100;
    SBU x[192], y[192];
    int nx = sbDecode(a, x, 192), ny = sbDecode(b, y, 192);
    if (!nx || !ny) return 0;
    int tol = sbTol(nx < ny ? nx : ny) + 2;
    // 长串里滑窗找短串（label 一般比关键词长）
    const SBU *L = x, *S = y;
    int nL = nx, nS = ny;
    if (ny > nx) { L = y; S = x; nL = ny; nS = nx; }
    int best;
    if (nL == nS) {
        best = sbDist(L, nL, S, nS, tol + 3);
    } else {
        best = tol + 4;
        for (int i = 0; i + nS <= nL; i++) {
            int d = sbDist(L + i, nS, S, nS, best > 1 ? best - 1 : 0);
            if (d < best) best = d;
        }
    }
    if (best > nS) return 0;
    int score = 100 - best * 100 / (nS > 0 ? nS : 1);
    if (score < 0) score = 0;
    return score;
}

// 剥序数：「第一个粮贸街店」-> ord=0, out="粮贸街店"
// 支持 第一/第1/1/头一/最后 个|条|家|项|张|页；无实体词时 out 为空，由调用方取首项
int SBStripOrdinal(const char *s, char *out, int sz) {
    if (out && sz > 0) out[0] = 0;
    if (!s) return -1;
    const char *p = s;
    while (*p == ' ' || *p == '\t') p++;
    int ord = -1;
    const char *after = NULL;

    struct { const char *w; int v; } K[] = {
        { "第一个", 0 }, { "第一条", 0 }, { "第一家", 0 }, { "第一项", 0 }, { "头一个", 0 },
        { "第二个", 1 }, { "第二条", 1 }, { "第二家", 1 },
        { "第三个", 2 }, { "第三条", 2 }, { "第三家", 2 },
        { "第四个", 3 }, { "第四个", 3 },
        { "最后一个", -2 }, { "最后一条", -2 }, { "最后一个店", -2 },
    };
    for (unsigned i = 0; i < sizeof K / sizeof K[0]; i++) {
        size_t L = strlen(K[i].w);
        if (!strncmp(p, K[i].w, L)) { ord = K[i].v; after = p + L; break; }
    }
    // 「第N个 / 第N条」
    if (ord == -1 && !strncmp(p, "第", 3)) {
        const char *q = p + 3;
        if (*q >= '1' && *q <= '9') {
            ord = *q - '1';
            q++;
            if (*q && strchr("个条家项目张页", (int)(unsigned char)*q)) q += (unsigned char)*q > 0x7F ? 3 : 1;
            after = q;
        }
    }
    // 纯数字开头「1 粮贸街店」
    if (ord == -1 && *p >= '1' && *p <= '9') {
        const char *q = p + 1;
        if (*q == ' ' || *q == 0) { ord = *p - '1'; after = q; }
    }
    if (ord == -1) {
        if (out && sz > 0) snprintf(out, (size_t)sz, "%s", s);
        return -1;
    }
    if (!after) after = p;
    while (*after == ' ' || *after == '\t') after++;
    if (out && sz > 0) snprintf(out, (size_t)sz, "%s", after);
    return ord;
}

// ===== 1.8.107：音素级意图对齐 =====
// 不再枚举「往上滑 / 上滑 / 上华 / 晚上滑」，只问两个问题：
//   这句话里有没有「动作音」？有没有「方向音」？
// 同音字天然共享拼音组，所以 ASR 错成哪个字都无所谓 —— 这是结构匹配，不是补丁。

static int sbPyGrp(const char *name) {
    if (!name || !*name) return 0;
    for (int i = 0; i < SB_PY_N; i++) if (!strcmp(kPyStr[i], name)) return i + 1;
    return 0;
}

// 文本里是否有读作 pyName 的字（返回汉字序号，没有 -1）
int SBFindPyPos(const char *text, const char *pyName) {
    if (!text || !pyName) return -1;
    int g = sbPyGrp(pyName);
    if (!g) return -1;
    SBU a[192];
    int n = sbDecode(text, a, 192);
    for (int i = 0; i < n; i++) if (a[i].py == g) return i;
    return -1;
}

int SBHasPy(const char *text, const char *pyName) {
    return SBFindPyPos(text, pyName) >= 0;
}

// 文本里有多少个汉字（判断"短口令"用）
int SBHanCount(const char *text) {
    if (!text) return 0;
    SBU a[192];
    return sbDecode(text, a, 192);
}

// 把文本转成空格分隔的拼音串（只想在日志里看清 ASR 到底听成了什么）
int SBPySeq(const char *text, char *out, int sz) {
    if (out && sz > 0) out[0] = 0;
    if (!text || !out || sz <= 4) return 0;
    SBU a[192];
    int n = sbDecode(text, a, 192);
    int used = 0;
    for (int i = 0; i < n && used < sz - 2; i++) {
        if (a[i].py > 0 && a[i].py <= SB_PY_N) {
            used += snprintf(out + used, (size_t)(sz - used), "%s%s",
                             used ? " " : "", kPyStr[a[i].py - 1]);
        } else if (a[i].cp < 0x80) {
            used += snprintf(out + used, (size_t)(sz - used), "%s%c",
                             used ? " " : "", (char)a[i].cp);
        }
    }
    return used;
}

// 按音素序列匹配句首：pySeq 形如 "yong ai"（空格分隔每个音）。
// 返回匹配到的字数（0=不匹配）。ASCII 单词只比首字母 —— ASR 把 "AI" 听成 "AR/A/爱" 都能接住。
int SBPyPrefixLen(const char *text, const char *pySeq) {
    if (!text || !pySeq || !*pySeq) return 0;
    SBU a[96];
    int n = sbDecode(text, a, 96);
    if (!n) return 0;
    char tmp[96];
    snprintf(tmp, sizeof tmp, "%s", pySeq);
    const char *w[8];
    int nw = 0;
    char *save = NULL;
    for (char *t = strtok_r(tmp, " ", &save); t && nw < 8; t = strtok_r(NULL, " ", &save)) w[nw++] = t;
    if (!nw || nw > n) return 0;
    for (int i = 0; i < nw; i++) {
        const char *word = w[i];
        if (strlen(word) == 1 && (unsigned char)word[0] < 0x80) {
            uint32_t lo = (uint32_t)tolower((unsigned char)word[0]);
            uint32_t up = (uint32_t)toupper((unsigned char)word[0]);
            if (a[i].cp != lo && a[i].cp != up) return 0;
        } else {
            int g = sbPyGrp(word);
            if (!g || a[i].py != g) return 0;
        }
    }
    return nw;
}

// 剥掉句首音素前缀（"用AI执行…" / "用AR执行…" / "用爱执行…"），返回剥掉的字数
int SBPyPrefixStrip(const char *text, const char *pySeq, char *out, int sz) {
    if (out && sz > 0) out[0] = 0;
    int k = SBPyPrefixLen(text, pySeq);
    if (k <= 0) return 0;
    const unsigned char *p = (const unsigned char *)text;
    int skipped = 0;
    while (*p && skipped < k) {
        if (*p < 0x80) p++;
        else if ((*p & 0xE0) == 0xC0 && p[1]) p += 2;
        else if ((*p & 0xF0) == 0xE0 && p[1] && p[2]) p += 3;
        else if ((*p & 0xF8) == 0xF0 && p[1] && p[2] && p[3]) p += 4;
        else p++;
        skipped++;
    }
    // 「用AR」里剩下的 R 这类尾巴
    while (*p && (unsigned char)*p < 0x80 && isalpha(*p)) p++;
    while (*p == ' ' || *p == '\t') p++;
    if (p[0] == 0xEF && p[1] == 0xBC && p[2] == 0x8C) p += 3;   // ，
    if (*p == ',' || *p == ':') p++;
    while (*p == ' ' || *p == '\t') p++;
    // 「用AI 执行 X」「用AI 来 X」：动作壳一起去掉
    static const char *kShell[] = { "执行", "来执行", "来", "帮我执行", "帮我", NULL };
    for (int i = 0; kShell[i]; i++) {
        size_t L = strlen(kShell[i]);
        if (!strncmp((const char *)p, kShell[i], L) && p[L]) {
            p += L;
            while (*p == ' ' || *p == '\t') p++;
            break;
        }
    }
    snprintf(out, (size_t)sz, "%s", (const char *)p);
    return k;
}

// 去口语外壳（不动中间内容，只削头尾），便于和 label 对齐
void SBStripFill(const char *s, char *out, int sz) {
    if (!out || sz <= 0) return;
    out[0] = 0;
    if (!s) return;
    static const char *pre[] = { "帮我", "请帮我", "请", "麻烦", "给我", "替我", "然后", "接着", "再", "就" };
    static const char *suf[] = { "一下吧", "一下", "吧", "呢", "啊", "呀", "呗", "好吗", "可以吗", "谢谢" };
    char buf[256];
    snprintf(buf, sizeof buf, "%s", s);
    int changed = 1;
    while (changed) {
        changed = 0;
        char *b = buf;
        while (*b == ' ' || *b == '\t') b++;
        for (unsigned i = 0; i < sizeof pre / sizeof pre[0]; i++) {
            size_t L = strlen(pre[i]);
            if (!strncmp(b, pre[i], L) && b[L]) { b += L; changed = 1; break; }
        }
        if (b != buf) memmove(buf, b, strlen(b) + 1);
        size_t L2 = strlen(buf);
        for (unsigned i = 0; i < sizeof suf / sizeof suf[0]; i++) {
            size_t L = strlen(suf[i]);
            if (L2 >= L && !strcmp(buf + L2 - L, suf[i]) && L2 > L) {
                buf[L2 - L] = 0; changed = 1; break;
            }
        }
    }
    snprintf(out, (size_t)sz, "%s", buf);
}
