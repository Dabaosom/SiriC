//  SBTask.m —— Phase 2：任务状态机
//  Agent 任务状态 与 Siri 会话状态 严格分开：
//    这里只管「任务走到哪一步」，不管「Siri 有没有把话说完」。
//  Siri 的展示/朗读/会话生命周期仍由 SBObserve / SBSubmit / SBAce 负责。

#import "SiriBridge.h"
#include <string.h>
#include <stdio.h>
#include <time.h>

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
