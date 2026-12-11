//  SBAgent.m —— Phase 2：Agent Manager（Agent 循环）
//  唯一职责：把「用户一句话」变成「模型+工具」的多轮循环，直到模型给出最终自然语言。
//    用户 → 模型 → tool_calls → Runtime 执行 → 真实结果回灌 → 模型 → ...
//  它不判断"这句话该干什么"，也不解析中文；那些全交给模型。

#import "SiriBridge.h"
#include <string.h>
#include <stdio.h>
#include <stdlib.h>
#include <pthread.h>
#include <time.h>
#include <unistd.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <sys/time.h>
#include <stdarg.h>

// 1.8.146：30 -> 50。实测「点一杯奶茶」在美团首页找入口就烧掉 20 步，
// 下单流程本身还要 12 步以上，30 步必然走到一半断掉。50 步按每步 2 秒算约 100 秒。
#define SB_AG_MAX_STEPS 50

// 1.8.147：工具交互只保留最近几轮。messages 之前只增不减，每轮都把前面
// 所有工具结果（含 ocr_screen 几千字节文字）整包重发，单步消耗从几千涨到 8000，
// 一个 25 步的任务烧掉 36 万 token。窗口化后单步稳定在 4000 token 左右。
#define SB_AG_WIN 2
#define SB_AG_MSG_CAP   81920
#define SB_AG_BODY_CAP  98304
#define SB_AG_RESP_CAP  65536
#define SB_AG_CALL_MAX  4

// 2026-12-02：工具线程栈。默认 512KB 在 OCR 首次加载 CoreML 模型时会溢出
// （SIGBUS / KERN_PROTECTION_FAILURE 撞栈保护页）。这里只是虚拟地址预留，
// 物理页按需提交，对内存和耗电没有实际影响。
#define SB_AG_THREAD_STACK (8 * 1024 * 1024)

typedef struct { char *text; id conn; } SBAgJob;

static void agAppend(char *dst, int cap, const char *piece) {
    if (!dst || !piece) return;
    size_t L = strlen(dst), P = strlen(piece);
    if (L + P >= (size_t)cap - 1) {
        // 30 步的上下文是有限窗口（文档第 368 行：「应该采用有限上下文窗口」）。
        // 装不下就丢后面的，绝不能写越界；但要留一声 —— 模型少了历史还浑然不知，
        // 表现就是凭空重复同一个动作，比崩溃更难查。
        static int warned = 0;
        if (!warned) { warned = 1; SBLogSync("AGENT ctx full at %d/%d", (int)L, cap); }
        return;
    }
    memcpy(dst + L, piece, P + 1);
}

static void agEscape(const char *in, char *out, int sz) {
    if (!out || sz <= 0) return;
    int u = 0;
    for (const char *p = in; p && *p && u < sz - 8; ) {
        unsigned char c = (unsigned char)*p;
        if (c < 0x80) {
            if (c == '"' || c == '\\') { out[u++] = '\\'; out[u++] = (char)c; }
            else if (c == '\n') { out[u++] = '\\'; out[u++] = 'n'; }
            else if (c == '\r') { }
            else if (c == '\t') { out[u++] = ' '; }
            else out[u++] = (char)c;
            p++;
            continue;
        }
        // 2026-12-01：多字节 UTF-8 必须整段合法才放行。
        // OCR 按字节缓冲截断会把汉字切成半个，"运动星球全新升�" 里的替换符就是这么来的；
        // 半个字符进了 JSON body，方舟判 InvalidParameter 拒掉整个请求
        // （14:47:56 AD resp bytes=196，朋友圈那条），而插件当时还回了「做完了。」。
        int need;
        if ((c & 0xE0) == 0xC0) need = 1;
        else if ((c & 0xF0) == 0xE0) need = 2;
        else if ((c & 0xF8) == 0xF0) need = 3;
        else need = -1;
        int legal = (need >= 0);
        if (legal) {
            for (int k = 1; k <= need; k++) {
                unsigned char c2 = (unsigned char)p[k];
                if (!c2 || (c2 & 0xC0) != 0x80) { legal = 0; break; }
            }
        }
        if (legal) {
            for (int k = 0; k <= need; k++) out[u++] = p[k];
            p += need + 1;
        } else {
            out[u++] = '?';   // 非法序列用 ? 顶掉，绝不让它进 JSON
            p++;
        }
    }
    out[u] = 0;
}

// 从 p 指向的引号开始读一个 JSON 字符串，返回其后位置
static const char *agReadStr(const char *p, char *out, int sz) {
    if (!p || *p != '"') { if (out && sz) out[0] = 0; return p; }
    p++;
    int u = 0;
    while (*p && *p != '"') {
        if (*p == '\\' && p[1]) {
            p++;
            char c = *p;
            if (c == 'n') c = '\n';
            else if (c == 'r') c = ' ';
            else if (c == 't') c = ' ';
            if (u < sz - 1) out[u++] = c;
            p++;
            continue;
        }
        if (u < sz - 1) out[u++] = *p;
        p++;
    }
    if (*p == '"') p++;
    if (out && sz > 0) out[u < sz ? u : sz - 1] = 0;
    return p;
}

// 2026-12-11：args 可能是转义字符串，也可能直接是 JSON 对象，两种都要能读。
// agReadStr 只认引号开头，遇到 '{' 直接返回空 —— 工具拿到空参数就「说已完成但没点」。
// 这里按花括号配平把整个对象原样读出来，SBRunTool 要的正是这段 JSON 文本。
static const char *agReadObj(const char *p, char *out, int sz) {
    if (!p || *p != '{') { if (out && sz) out[0] = 0; return p; }
    int depth = 0, u = 0;
    while (*p) {
        if (*p == '"') {                       // 字符串整体跳过，避免里面的 {} 干扰配平
            if (u < sz - 1) out[u++] = *p++;
            while (*p && *p != '"') {
                if (*p == '\\' && p[1]) { if (u < sz - 1) out[u++] = *p++; }
                if (*p && u < sz - 1) out[u++] = *p++;
            }
            if (*p == '"') { if (u < sz - 1) out[u++] = *p++; }
            continue;
        }
        if (*p == '{') {
            depth++;
        } else if (*p == '}') {
            depth--;
            if (u < sz - 1) out[u++] = *p++;
            if (depth == 0) break;
            continue;
        }
        if (u < sz - 1) out[u++] = *p++;
    }
    if (out && sz > 0) out[u < sz ? u : sz - 1] = 0;
    return p;
}

// 解析 SBAdParse 的输出：{"content":"..","calls":[{"id":..,"name":..,"args":..}]}
static int agScan(const char *parsed, char *content, int cSz,
                  char ids[][96], char names[][48], char args[][1024], int max) {
    if (content && cSz > 0) content[0] = 0;
    if (!parsed) return 0;
    const char *cc = strstr(parsed, "{\"content\":");
    if (cc) agReadStr(cc + 11, content, cSz);

    int n = 0;
    const char *cp = strstr(parsed, "\"calls\":[");
    if (!cp) return 0;
    cp += 9;
    while (*cp && *cp != ']' && n < max) {
        const char *q = strstr(cp, "\"id\":");
        if (!q) break;
        const char *q2 = strstr(q, "\"name\":");
        if (!q2) break;
        const char *q3 = strstr(q2, "\"args\":");
        if (!q3) break;
        agReadStr(q + 5, ids[n], 96);
        agReadStr(q2 + 7, names[n], 48);
        // args 可能是转义字符串（云端）也可能是 JSON 对象（本地），两种都要能读
        if (q3[7] == '{') cp = agReadObj(q3 + 7, args[n], 1024);
        else              cp = agReadStr(q3 + 7, args[n], 1024);
        SBLogSync("AGENT call#%d %s args=%s", n, names[n], args[n]);
        n++;
    }
    return n;
}

// ===== Phase 6：会话上下文 =====
// 文档第 368 行要求「有限上下文窗口，任务结束后合理清理临时数据」。
// 只在内存里留最近 4 轮，且 5 分钟前的自动失效——否则用户隔一天说「再试一次」，
// 模型会把昨天的任务当成上下文。
// 起因：实测「如果刚才没打开成功，再试一次」，上一轮明明是进 Wi-Fi，它却去开了微信。
// 每轮都从零开始，「刚才」这个词没有任何东西可指，只能瞎猜。
#define SB_AG_HIST_MAX 4
#define SB_AG_HIST_TTL 300

typedef struct { char q[256]; char a[512]; long long at; } SBAgHist;

static SBAgHist g_hist[SB_AG_HIST_MAX];
static int g_histCnt = 0;
static pthread_mutex_t g_histLock = PTHREAD_MUTEX_INITIALIZER;

static void agHistPush(const char *q, const char *a) {
    if (!q || !q[0] || !a) return;
    pthread_mutex_lock(&g_histLock);
    SBAgHist *h = &g_hist[g_histCnt % SB_AG_HIST_MAX];
    snprintf(h->q, sizeof h->q, "%s", q);
    snprintf(h->a, sizeof h->a, "%s", a);
    h->at = (long long)time(NULL);
    g_histCnt++;
    pthread_mutex_unlock(&g_histLock);
}

// 按时间正序拼成 user/assistant 对，接在 system 后面
static void agHistAppendJSON(char *dst, int cap) {
    char buf[4600];
    int u = 0;
    buf[0] = 0;
    long long now = (long long)time(NULL);
    pthread_mutex_lock(&g_histLock);
    int n = g_histCnt < SB_AG_HIST_MAX ? g_histCnt : SB_AG_HIST_MAX;
    int start = g_histCnt - n;
    for (int i = 0; i < n; i++) {
        SBAgHist *h = &g_hist[(start + i) % SB_AG_HIST_MAX];
        if (now - h->at > SB_AG_HIST_TTL || !h->q[0]) continue;
        if (u > (int)sizeof buf - 1200) break;
        char qe[320], ae[700], tmp[1100];
        agEscape(h->q, qe, (int)sizeof qe);
        agEscape(h->a, ae, (int)sizeof ae);
        u += snprintf(buf + u, sizeof buf - u,
                      ",{\"role\":\"user\",\"content\":\"（上一轮）%s\"}", qe);
        u += snprintf(buf + u, sizeof buf - u,
                      ",{\"role\":\"assistant\",\"content\":\"（上一轮）%s\"}", ae);
    }
    pthread_mutex_unlock(&g_histLock);
    if (buf[0]) agAppend(dst, cap, buf);
}

static const char *kAgSys =
    "你是 iOS 上的语音执行助手。必须优先调用已注册的工具来完成用户指令，绝不能凭空编造执行结果。"
    "每次回复最多只调用一个工具，必须等这个工具的真实结果返回后，再决定下一步该调什么，"
    "禁止在一次回复里同时发起多个工具调用。"
    "任务完成就用一句简短中文口语回复（不超过30字）；还需要动作就继续调用工具。"
    "涉及支付、发送消息、删除等不可逆操作前必须先向用户确认。"
    "要买某个东西、找某个商品或店铺，第一件事就是 search_in_app 搜关键词，它直接跳到搜索结果页，一个字都不用打；"
    "不要为了找入口去首页点分类标签、来回翻页或者点「团购」「外卖」这类 banner，那会白花十几步。"
    "只有它返回 NO_DEEPLINK（那个 App 没有深链）才改成手动输入。"
    "手动输入的顺序：截图看输入框在哪 → tap 它聚焦 → 再截一张（聚焦后输入框位置会变）→ "
    "set_clipboard 把文字放进剪贴板 → 在最新位置上 long_press 唤出菜单 → 截图后 ocr_screen 找到「粘贴」→ tap 它。"
    "每一步的坐标都必须来自最新那张截图，不能沿用上一步的坐标。"
    "ocr_screen 每次都会自己截一张新图，所以不要先调 screenshot 再调它，直接调 ocr_screen 就行；"
    "只有真的想看一眼画面时才单独用 screenshot。"
    "system 之后可能跟着以（上一轮）开头的历史消息，那是刚才真发生过的对话；"
    "用户说「刚才」「再试一次」「成功了没」这类话时，先看历史判断上一轮到底成没成，再决定要不要重做；"
    "不要凭空猜一个 App 就动手。"
    "回复是要被语音朗读的，不要用星号、井号、代码块之类的 markdown 记号。";

static const char *kAgWeek[] = { "日", "一", "二", "三", "四", "五", "六" };

static void *agThread(void *p) {
    SBAgJob *j = (SBAgJob *)p;
    if (!j) return NULL;
    int taskId = SBAgTaskNew(j->text);

    // 1.8.145：抢屏幕控制权。之前这里没有任何互斥——SBAgentStart 每次无条件起线程，
    // 用户在任务执行中再说一句就会多出一个 Agent，两边同时 tap/swipe，日志各报 dispatched，
    // 界面却按到达顺序变两次。现在拿不到令牌就明确回绝，不再偷偷并行。
    if (!SBGateAcquire(SB_OWNER_AGENT, taskId, 12000)) {
        const char *busy = "我手头还有个任务没做完，等它结束你再说一次。";
        SBLogSync("AGENT gate busy task=%d", taskId);
        SBAgTaskSet(taskId, SB_AG_CANCELLED, "gate busy");
        agHistPush(j->text, busy);
        if (j->conn) SBSayAsyncGen(busy, j->conn, SBGenNow());
        else SBLogSync("AGENT no conn, drop reply");
        if (j->conn) SBMsgC(j->conn, "release");
        free(j->text);
        free(j);
        return NULL;
    }

    SBAgTaskSet(taskId, SB_AG_THINKING, "");

    // 1.8.147：前缀（system + 会话历史 + 本轮问题）固定不变，
    // 工具交互另存环形窗口，每步只拼最近 SB_AG_WIN 轮。
    char prefix[SB_AG_MSG_CAP];
    prefix[0] = 0;
    {
        char sysBuf[4096], sysEsc[4600], usrEsc[1024], tmp[6000];
        {
            time_t tt = time(NULL);
            struct tm tmv;
            localtime_r(&tt, &tmv);
            char tb[220];
            snprintf(tb, sizeof tb,
                     "现在是 %d年%d月%d日 星期%s %02d:%02d，这是设备当前真实时间。"
                     "凡是问日期、几号、星期几、现在几点，一律以它为准，绝对不要凭记忆或猜测。",
                     tmv.tm_year + 1900, tmv.tm_mon + 1, tmv.tm_mday,
                     kAgWeek[tmv.tm_wday % 7], tmv.tm_hour, tmv.tm_min);
            snprintf(sysBuf, sizeof sysBuf, "%s%s", kAgSys, tb);
        }
        agEscape(sysBuf, sysEsc, (int)sizeof sysEsc);
        agEscape(j->text, usrEsc, (int)sizeof usrEsc);
        snprintf(tmp, sizeof tmp, "{\"role\":\"system\",\"content\":\"%s\"}", sysEsc);
        agAppend(prefix, (int)sizeof prefix, tmp);
        agHistAppendJSON(prefix, (int)sizeof prefix);   // Phase 6：把最近几轮接在 system 后面
        snprintf(tmp, sizeof tmp, ",{\"role\":\"user\",\"content\":\"%s\"}", usrEsc);
        agAppend(prefix, (int)sizeof prefix, tmp);
    }
    char elems[SB_AG_MSG_CAP];
    char *rounds[SB_AG_WIN] = { 0 };
    int rPos = 0, rN = 0;

    // 0.5.0：13 个工具、描述全是中文（UTF-8 三字节），8192 已经贴边
    char tools[16384];
    SBRegToolsJSON(tools, (int)sizeof tools);

    char finalText[1024];
    finalText[0] = 0;
    int ok = 0;
    const char *failWhy = NULL;
    int overdue = 0;

    for (int step = 0; step < SB_AG_MAX_STEPS; step++) {
        // 1.8.144：额度硬闸。到上限就不发请求了——方舟用尽额度后仍会在 HTTP 200
        // 里回 AccountOverdueError，那一次请求是真扣费的，不能靠「等它报错」来止损。
        if (SBQuotaBlocked()) {
            SBAgTaskSet(taskId, SB_AG_FAILED, "quota exhausted");
            snprintf(finalText, sizeof finalText,
                     "这个模型的免费额度已经用完（50万 token），换个模型或充值后再试。");
            break;
        }
        // 每步重建：prefix + 最近 SB_AG_WIN 轮工具交互
        snprintf(elems, sizeof elems, "%s", prefix);
        for (int k = 0; k < rN; k++) {
            int idx = (rPos - rN + k + SB_AG_WIN * 2) % SB_AG_WIN;
            if (rounds[idx]) agAppend(elems, (int)sizeof elems, rounds[idx]);
        }
        size_t roundBase = strlen(elems);

        char body[SB_AG_BODY_CAP];
        snprintf(body, sizeof body,
            "{\"model\":\"%s\",\"messages\":[%s],\"tools\":%s,\"tool_choice\":\"auto\","
            "\"parallel_tool_calls\":false,\"max_tokens\":%lld}",
            SBAdModel(), elems, tools, SBAdMaxTok());

        char resp[SB_AG_RESP_CAP];
        char parsed[16384];
        parsed[0] = 0;
        int rc = 0;

        rc = SBAdPostRaw(body, 25.0, resp, (int)sizeof resp);
        if (rc != 0) {
            SBLogSync("AGENT post fail rc=%d step=%d", rc, step);
            SBAgTaskSet(taskId, SB_AG_FAILED, "model unreachable");
            snprintf(finalText, sizeof finalText, "连不上模型，稍后再试。");
            break;
        }

        SBAdParse(resp, parsed, (int)sizeof parsed);

        // 1.8.144：这一轮已经发出去并计费了，不管内容处理成什么样都要先记账
        SBLogSync("QUOTA used=%lld/%lld",
                  SBQuotaAdd(resp), (long long)SB_QUOTA_LIMIT);

        char content[1600];
        char ids[SB_AG_CALL_MAX][96], names[SB_AG_CALL_MAX][48], args[SB_AG_CALL_MAX][1024];
        // 只取第一个调用：Phase 4 要求「根据上一次结果决定下一次调用」，
        // 一次执行多个等于让模型提前把后面几步也猜完，结果驱动就不成立了。
        int nc = agScan(parsed, content, (int)sizeof content, ids, names, args, 1);
        // 2026-12-01：方舟欠费是 HTTP 200 里包一个 AccountOverdueError，post rc 照样是 0。
        // 单独认出来，否则用户只会听到笼统的「请求出错」，反复重试也只是重复同一句。
        if (strstr(resp, "AccountOverdueError")) overdue = 1;

        if (nc <= 0) {
            if (content[0]) {
                // 没有工具调用、但有内容 = 模型认为任务结束并给出了结论
                snprintf(finalText, sizeof finalText, "%s", content);
                ok = 1;
                SBAgTaskSet(taskId, SB_AG_COMPLETED, finalText);
                break;
            }
            // 2026-12-01：既没有工具调用、也没有任何 content，说明这一轮根本没拿到有效输出
            // （方舟的 InvalidParameter 是包在 HTTP 200 里回来的，post rc 也是 0）。
            // 旧代码在这里补一句「做完了。」并置 ok=1，属于文档第 479 行禁止的伪造成功。
            // 现在如实记失败，交给下面的收尾块再问一次，问不到就照实报。
            if (overdue) {
                SBLogSync("AGENT empty turn step=%d account overdue", step);
                failWhy = "overdue";
                SBAgTaskSet(taskId, SB_AG_FAILED, "account overdue");
                break;
            }
            SBLogSync("AGENT empty turn step=%d", step);
            failWhy = "empty turn";
            SBAgTaskSet(taskId, SB_AG_FAILED, "empty turn");
            break;
        }

        // 把 assistant 的 tool_calls 原样写回消息历史
        {
            char aesc[SB_AG_MSG_CAP / 2];
            int u = 0;
            for (int i = 0; i < nc && u < (int)sizeof aesc - 1600; i++) {
                char sargs[1600];
                agEscape(args[i], sargs, (int)sizeof sargs);
                u += snprintf(aesc + u, sizeof aesc - u,
                    "%s{\"id\":\"%s\",\"type\":\"function\",\"function\":{\"name\":\"%s\",\"arguments\":\"%s\"}}",
                    i ? "," : "", ids[i], names[i], sargs);
            }
            char tmp[SB_AG_MSG_CAP];
            snprintf(tmp, sizeof tmp, ",{\"role\":\"assistant\",\"content\":\"\",\"tool_calls\":[%s]}", aesc);
            agAppend(elems, (int)sizeof elems, tmp);
        }

        // 逐个执行，真实结果回灌
        for (int i = 0; i < nc; i++) {
            SBAgTaskSet(taskId, SB_AG_EXECUTING, names[i]);
            // 0.5.0：任务列表类工具（job_list）返回的是数组，2048 装不下会被截成坏 JSON
            char result[3072];
            SBRunTool(names[i], args[i], taskId, result, (int)sizeof result);
            SBLogSync("AGENT tool %s -> %s", names[i], result);

            char resc[4096], tmp[4800];
            agEscape(result, resc, (int)sizeof resc);
            snprintf(tmp, sizeof tmp, ",{\"role\":\"tool\",\"tool_call_id\":\"%s\",\"content\":\"%s\"}", ids[i], resc);
            agAppend(elems, (int)sizeof elems, tmp);
        }

        // 1.8.147：把本轮（assistant tool_calls + tool 结果）存进环形窗口，
        // 最旧的一轮被覆盖。模型仍然能看到上一步的真实结果，但看不到十几步之前的长文本。
        {
            const char *seg = elems + roundBase;
            if (*seg) {
                free(rounds[rPos]);
                rounds[rPos] = strdup(seg);
                rPos = (rPos + 1) % SB_AG_WIN;
                if (rN < SB_AG_WIN) rN++;
                SBLogSync("AGENT win=%d msgLen=%d", rN, (int)strlen(elems));
            }
        }
    }

    // 2026-12-01：预算用尽也要交最终回复。
    // 文档第 235 行要求「任务已经完成，生成最终回复」，第 245 行要求「将最终结果交给 Siri Bridge」，
    // 第 410 行又要求「必须设置最大重试次数」—— 三条合起来的意思是：步数上限可以有，
    // 但不能因为撞到上限就当没做完。之前 16 步一到就报「这个任务我没走通」，
    // 可界面明明已经变对了（搜索框填好、结果已出），等于用本地预算否定了已经发生的事实。
    // 这里补一次收尾调用：不带 tools、tool_choice=none，让 AI 基于已有历史说最后一句话。
    // 说什么由它自己判断，执行层不替它编。
    if (!ok && !finalText[0] && !overdue && !SBQuotaBlocked()) {
        char body[SB_AG_BODY_CAP];
        snprintf(body, sizeof body,
            "{\"model\":\"%s\",\"messages\":[%s],\"tools\":%s,\"tool_choice\":\"none\",\"max_tokens\":%lld}",
            SBAdModel(), elems, tools, SBAdMaxTok());
        char resp[SB_AG_RESP_CAP];
        if (SBAdPostRaw(body, 25.0, resp, (int)sizeof resp) == 0) {
            SBQuotaAdd(resp);   // 1.8.144：收尾调用同样计费，必须记账
            char parsed[16384], content[1600];
            char w1[SB_AG_CALL_MAX][96], w2[SB_AG_CALL_MAX][48], w3[SB_AG_CALL_MAX][1024];
            SBAdParse(resp, parsed, (int)sizeof parsed);
            agScan(parsed, content, (int)sizeof content, w1, w2, w3, 0);
            if (content[0]) {
                snprintf(finalText, sizeof finalText, "%s", content);
                ok = 1;
                SBLogSync("AGENT wrap-up <%s>", finalText);
            }
        }
    }

    if (!ok && !finalText[0]) {
        SBAgTaskSet(taskId, SB_AG_FAILED, failWhy ? failWhy : "max steps");
        if (failWhy && !strcmp(failWhy, "overdue"))
            snprintf(finalText, sizeof finalText, "模型账号欠费了，得先去充个值才能继续。");
        else if (failWhy && !strcmp(failWhy, "empty turn"))
            snprintf(finalText, sizeof finalText, "刚才没拿到结果，可能是请求出错了，要不要再试一次？");
        else
            snprintf(finalText, sizeof finalText, "这个任务我没走通。");
        SBLogSync("AGENT fail why=%s", failWhy ? failWhy : "max steps");
    }

    SBLogSync("AGENT final <%s>", finalText);
    agHistPush(j->text, finalText);   // Phase 6：记下这一轮，下一轮「再试一次」才有东西可指
    if (finalText[0]) {
        if (j->conn) SBSayAsyncGen(finalText, j->conn, SBGenNow());
        else { SBLogSync("AGENT no conn, drop reply"); SBAISetPending(NO); }
    } else {
        SBAISetPending(NO);   // 1.8.158：没有答案也要放开闸门，否则后面全被 busy drop
    }

    for (int k = 0; k < SB_AG_WIN; k++) free(rounds[k]);
    SBGateRelease(SB_OWNER_AGENT, taskId);   // 1.8.145：交还控制权，排在 conn release 之前
    if (j->conn) SBMsgC(j->conn, "release");
    free(j->text);
    free(j);
    return NULL;
}

// 调试通道：SB_HOME_DIR/agent.cmd 里写一句话，插件自己跑一次 Agent。
// 用途：不需要对着 Siri 说话也能验证「模型 → 工具 → 回灌 → 收尾」整条链路。
static void *agCmdThread(void *p) {
    (void)p;
    const char *path = SB_HOME_DIR "/agent.cmd";
    for (;;) {
        if (access(path, F_OK) == 0) {
            char buf[512];
            buf[0] = 0;
            FILE *f = fopen(path, "r");
            if (f) {
                size_t n = fread(buf, 1, sizeof buf - 1, f);
                buf[n] = 0;
                fclose(f);
                char *e = buf + strlen(buf);
                while (e > buf && (e[-1] == '\n' || e[-1] == '\r' || e[-1] == ' ')) *--e = 0;
            }
            unlink(path);
            if (buf[0]) {
                // 独立测试通道：`tool:名字 {参数}` 直接调 Runtime，不经过模型。
                // Phase 5 要求「每迁移一个模块都必须独立测试」，靠这条把工具层和 Agent 层分开验证。
                if (!strncmp(buf, "tool:", 5)) {
                    char tname[48] = { 0 }, targs[512] = { 0 };
                    const char *r = buf + 5;
                    while (*r == ' ') r++;
                    int ti = 0;
                    while (*r && *r != ' ' && ti < 47) tname[ti++] = *r++;
                    while (*r == ' ') r++;
                    snprintf(targs, sizeof targs, "%s", r);
                    char tres[2048];
                    tres[0] = 0;
                    SBLogSync("AGTOOL <%s> args=<%s>", tname, targs);
                    // 1.8.145：调试通道也走令牌，否则它和 Agent 会同时点屏幕
                    if (SBGateAcquire(SB_OWNER_AGENT, 999, 5000)) {
                        SBRunTool(tname, targs, 999, tres, (int)sizeof tres);
                        SBGateRelease(SB_OWNER_AGENT, 999);
                    } else {
                        snprintf(tres, sizeof tres,
                                 "{\"status\":\"failed\",\"error\":{\"code\":\"GATE_BUSY\"}}");
                    }
                    SBLogSync("AGTOOL result %s", tres);
                } else {
                    SBLogSync("AGCMD <%s>", buf);
                    SBAgentStart(buf, nil);
                }
            }
        }
        usleep(1000000);   // 1.8.111：500ms -> 1s，少一次常驻唤醒
    }
    return NULL;
}

void SBAgentCmdBoot(void) {
    pthread_t th;
    // 命令通道同样会跑 SBRunTool，其中 OCR 首次加载 CoreML 模型要吃深栈，
    // 默认 512KB 会在 dispatch_mach_send_and_wait_for_reply 处撞栈保护页（SIGBUS）。
    pthread_attr_t attr;
    pthread_attr_init(&attr);
    pthread_attr_setstacksize(&attr, SB_AG_THREAD_STACK);
    int rc = pthread_create(&th, &attr, agCmdThread, NULL);
    pthread_attr_destroy(&attr);
    if (rc == 0) pthread_detach(th);
    SBLogSync("AGENT cmd channel up");
}

int SBAgentStart(const char *userText, id conn) {
    if (!userText || !*userText) return 0;
    if (!SBRegCount()) SBRegBoot();
    if (!SBAdReady()) { SBLogSync("AGENT no key in sb.conf"); return 0; }
    // 带「嘿Siri」唤醒词会让模型多绕一步，先剥掉
    const char *body = SBStripWake(userText);
    if (!body || !*body) body = userText;
    SBAgJob *j = calloc(1, sizeof(SBAgJob));
    if (!j) return 0;
    j->text = strdup(body);
    // 关键：后台线程要活 2~3 秒，conn 必须自己持有一份，否则 Siri 会话一结束就是悬垂指针
    j->conn = conn ? SBMsgC(conn, "retain") : nil;
    if (!j->text) { free(j); return 0; }
    pthread_t th;
    // agThread 里是工具循环，OCR 会走 Vision → CoreML → ANE。
    // 默认 512KB 栈在首次编译模型时不够用，必须显式给大栈。
    pthread_attr_t attr;
    pthread_attr_init(&attr);
    pthread_attr_setstacksize(&attr, SB_AG_THREAD_STACK);
    int rc = pthread_create(&th, &attr, agThread, j);
    pthread_attr_destroy(&attr);
    if (rc != 0) {
        if (j->conn) SBMsgC(j->conn, "release");
        free(j->text); free(j); return 0;
    }
    pthread_detach(th);
    SBLogSync("AGENT start <%s>", body);
    return 1;
}

// 开关：sb.conf 里 agent=1 才走新链路
int SBAgentEnabled(void) {
    static int cached = -1;
    static long long at = 0;
    long long now = (long long)time(NULL);
    if (cached >= 0 && now - at < 10) return cached;
    at = now;
    cached = 0;
    const char *paths[3] = {
        SB_HOME_DIR "/sb.conf",
        "/rootfs/private/var/mobile/Library/SiriBridge/sb.conf",
        "/var/mobile/Documents/aiassist/sb.conf"
    };
    for (int i = 0; i < 3; i++) {
        FILE *f = fopen(paths[i], "r");
        if (!f) continue;
        char line[256];
        while (fgets(line, sizeof line, f)) {
            if (!strncmp(line, "agent=", 6)) { cached = atoi(line + 6); break; }
        }
        fclose(f);
        break;
    }
    SBLogSync("AGENT flag=%d", cached);
    return cached;
}
