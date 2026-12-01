//  SBTask.m —— Phase 2：任务状态机
//  Agent 任务状态 与 Siri 会话状态 严格分开：
//    这里只管「任务走到哪一步」，不管「Siri 有没有把话说完」。
//  Siri 的展示/朗读/会话生命周期仍由 SBObserve / SBSubmit / SBAce 负责。

#import "SiriBridge.h"
#include <string.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>
#include <pthread.h>

const char *SBAgStateName(int st) {
    switch (st) {
        case SB_AG_IDLE:                return "IDLE";
        case SB_AG_RECEIVED:            return "RECEIVED";
        case SB_AG_THINKING:            return "THINKING";
        case SB_AG_PLANNING:            return "PLANNING";
        case SB_AG_WAITING_TOOL:        return "WAITING_TOOL";
        case SB_AG_EXECUTING:           return "EXECUTING";
        case SB_AG_ANALYZING:           return "ANALYZING";
        case SB_AG_WAITING_CONFIRMATION:return "WAITING_CONFIRMATION";
        case SB_AG_COMPLETED:           return "COMPLETED";
        case SB_AG_FAILED:              return "FAILED";
        case SB_AG_CANCELLED:           return "CANCELLED";
        default:                        return "?";
    }
}

#define SB_AG_TASK_MAX 8

typedef struct {
    int id;
    int state;
    time_t at;
    char text[160];
} SBAgTaskRec;

static SBAgTaskRec g_agT[SB_AG_TASK_MAX];
static int g_agSeq = 0;
static int g_agN = 0;

int SBAgTaskNew(const char *userText) {
    int id = ++g_agSeq;
    int slot = (g_agN < SB_AG_TASK_MAX) ? g_agN++ : (id % SB_AG_TASK_MAX);
    SBAgTaskRec *r = &g_agT[slot];
    r->id = id;
    r->state = SB_AG_RECEIVED;
    r->at = time(NULL);
    snprintf(r->text, sizeof r->text, "%s", userText ? userText : "");
    SBLogSync("TASK #%d RECEIVED <%s>", id, r->text);
    return id;
}

void SBAgTaskSet(int id, int st, const char *note) {
    for (int i = 0; i < g_agN; i++) {
        if (g_agT[i].id != id) continue;
        g_agT[i].state = st;
        SBLogSync("TASK #%d %s%s%s", id, SBAgStateName(st),
                  (note && *note) ? " | " : "", (note && *note) ? note : "");
        return;
    }
    SBLogSync("TASK #%d -> %s（未登记）", id, SBAgStateName(st));
}

int SBAgTaskGet(int id) {
    for (int i = 0; i < g_agN; i++) if (g_agT[i].id == id) return g_agT[i].state;
    return SB_AG_IDLE;
}

// 当前是否有任务在跑（SiriBridge 层用来判断要不要保持会话）
int SBAgBusy(void) {
    for (int i = 0; i < g_agN; i++) {
        int s = g_agT[i].state;
        if (s != SB_AG_COMPLETED && s != SB_AG_FAILED && s != SB_AG_CANCELLED) return 1;
    }
    return 0;
}

// ============ 1.8.144：token 额度闸 ============
// 为什么要有这一层：方舟的免费额度是按模型各 50 万，用尽后服务端在 HTTP 200 里
// 回一个 AccountOverdueError，post 的 rc 照样是 0，这一轮请求已经计费、无法撤回。
// 所以必须在请求发出前就拦住，而不是等它回错误再处理。
//
// 记账口径：服务端返回的 usage.total_tokens（输入+输出），和计费口径一致。
// 计数按模型名分开存：模型名一变就归零，换模型换额度不需要改代码。

static char g_qModel[64];
static long long g_qUsed = -1;          // -1 = 还没从文件读过
static pthread_mutex_t g_qLock = PTHREAD_MUTEX_INITIALIZER;

static long long qTokensFromResp(const char *resp) {
    if (!resp || !*resp) return 0;
    const char *u = strstr(resp, "\"usage\"");
    if (!u) return 0;
    const char *p = strstr(u, "\"total_tokens\"");
    if (!p) return 0;
    p = strchr(p, ':');
    if (!p) return 0;
    p++;
    while (*p == ' ' || *p == '\t') p++;
    if (*p < '0' || *p > '9') return 0;
    return atoll(p);
}

static void qLoadLocked(void) {
    if (g_qUsed >= 0) return;
    g_qUsed = 0;
    g_qModel[0] = 0;
    FILE *f = fopen(SB_QUOTA_PATH, "r");
    if (!f) return;
    char line[160];
    while (fgets(line, sizeof line, f)) {
        if (!strncmp(line, "model=", 6)) {
            char *v = line + 6;
            size_t n = strlen(v);
            while (n && (v[n - 1] == '\n' || v[n - 1] == '\r')) v[--n] = 0;
            snprintf(g_qModel, sizeof g_qModel, "%s", v);
        } else if (!strncmp(line, "tokens=", 7)) {
            g_qUsed = atoll(line + 7);
        }
    }
    fclose(f);
    SBLogSync("QUOTA load model=%s used=%lld", g_qModel, g_qUsed);
}

static void qSaveLocked(void) {
    FILE *f = fopen(SB_QUOTA_PATH, "w");
    if (!f) { SBLogSync("QUOTA save failed"); return; }
    fprintf(f, "model=%s\ntokens=%lld\n", g_qModel, g_qUsed);
    fclose(f);
}

// 模型名变了 = 换了一份独立额度，计数归零
static void qSyncLocked(void) {
    const char *m = SBAdModel();
    if (!m) m = "";
    if (!strcmp(g_qModel, m)) return;
    SBLogSync("QUOTA model switch <%s> -> <%s>, reset", g_qModel, m);
    snprintf(g_qModel, sizeof g_qModel, "%s", m);
    g_qUsed = 0;
    qSaveLocked();
}

long long SBQuotaUsed(void) {
    pthread_mutex_lock(&g_qLock);
    qLoadLocked();
    qSyncLocked();
    long long v = g_qUsed;
    pthread_mutex_unlock(&g_qLock);
    return v;
}

int SBQuotaBlocked(void) {
    pthread_mutex_lock(&g_qLock);
    qLoadLocked();
    qSyncLocked();
    int b = (g_qUsed >= SB_QUOTA_LIMIT) ? 1 : 0;
    long long v = g_qUsed;
    pthread_mutex_unlock(&g_qLock);
    if (b) SBLogSync("QUOTA blocked used=%lld limit=%lld", v, (long long)SB_QUOTA_LIMIT);
    return b;
}

long long SBQuotaAdd(const char *respJson) {
    long long add = qTokensFromResp(respJson);
    pthread_mutex_lock(&g_qLock);
    qLoadLocked();
    qSyncLocked();
    if (add > 0) {
        g_qUsed += add;
        qSaveLocked();
    }
    long long v = g_qUsed;
    pthread_mutex_unlock(&g_qLock);
    return v;
}
