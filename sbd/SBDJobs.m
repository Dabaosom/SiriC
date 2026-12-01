//
//  SBDJobs.m —— 自动化任务中心：jobs.json 解析、定时计算、触发落记录
//

#import "SBDJobs.h"
#include <time.h>
#include <unistd.h>
#include <pthread.h>
#include <stdio.h>
#include <string.h>
#include <stdarg.h>
#include <errno.h>
#include <pthread/qos.h>

static NSRecursiveLock *gLock = nil;
static NSMutableArray *gDefs = nil;         // 定义（jobs.json 原样）
static NSMutableDictionary *gState = nil;   // id -> {runs,lastAt,nextAt,lastStatus}
static char gHome[256] = "/var/mobile/Library/SiriBridge";
static volatile int gStarted = 0;

static void jobsInit(void) {
    if (gLock) return;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        gLock = [NSRecursiveLock new];
        gDefs = [NSMutableArray array];
        gState = [NSMutableDictionary dictionary];
    });
}

static NSString *homeStr(void) { return [NSString stringWithUTF8String:gHome]; }
static NSString *jobsPath(void)  { return [homeStr() stringByAppendingPathComponent:@"jobs.json"]; }
static NSString *statePath(void) { return [homeStr() stringByAppendingPathComponent:@"jobs.state.json"]; }
static NSString *runPath(void)   { return [homeStr() stringByAppendingPathComponent:@"jobs.run.log"]; }

// ---------- 文件读写 ----------

static void writeJson(id obj, NSString *path) {
    if (!obj) return;
    NSData *d = [NSJSONSerialization dataWithJSONObject:obj
                                                options:(NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys)
                                                  error:nil];
    if (!d) return;
    [d writeToFile:path atomically:YES];
}

static void appendRun(NSString *jid, NSString *why, time_t at) {
    FILE *f = fopen(runPath().UTF8String, "a");
    if (!f) { SBDJobsLog("JOB runlog fail %s errno=%d", runPath().UTF8String, errno); return; }
    struct tm tm;
    localtime_r(&at, &tm);
    char ts[32];
    strftime(ts, sizeof ts, "%Y-%m-%d %H:%M:%S", &tm);
    fprintf(f, "%s id=%s why=%s\n", ts, jid.UTF8String, why.UTF8String);
    fclose(f);
}

// ---------- 定时计算 ----------

// 约定 1=周一 ... 7=周日
static int isoWeekday(struct tm *tm) { return tm->tm_wday == 0 ? 7 : tm->tm_wday; }

static time_t nextDaily(NSDictionary *trig, time_t from) {
    NSString *at = trig[@"at"];
    if (![at isKindOfClass:[NSString class]]) at = @"08:00";
    NSArray *hm = [at componentsSeparatedByString:@":"];
    int hh = hm.count > 0 ? [hm[0] intValue] : 8;
    int mm = hm.count > 1 ? [hm[1] intValue] : 0;
    if (hh < 0) hh = 0; if (hh > 23) hh = 23;
    if (mm < 0) mm = 0; if (mm > 59) mm = 59;

    NSArray *days = [trig[@"days"] isKindOfClass:[NSArray class]] ? trig[@"days"] : nil;

    for (int d = 0; d <= 8; d++) {
        time_t base = from + (time_t)d * 86400;
        struct tm tm;
        localtime_r(&base, &tm);
        tm.tm_hour = hh;
        tm.tm_min = mm;
        tm.tm_sec = 0;
        tm.tm_isdst = -1;
        time_t cand = mktime(&tm);
        if (cand <= from + 2) continue;      // 今天这个点已经过了
        if (days.count) {
            int want = isoWeekday(&tm);
            BOOL ok = NO;
            for (id v in days) if ([v intValue] == want) { ok = YES; break; }
            if (!ok) continue;
        }
        return cand;
    }
    return from + 86400;
}

static time_t computeNext(NSDictionary *job, time_t from, time_t prev) {
    NSDictionary *trig = [job[@"trigger"] isKindOfClass:[NSDictionary class]] ? job[@"trigger"] : nil;
    NSString *type = trig[@"type"];
    if ([type isEqualToString:@"interval"]) {
        int every = [trig[@"every"] intValue];
        if (every < 30) every = 30;
        // 0.2.1：以「上一次计划的时刻」为基准往后推，而不是以「实际触发的时刻」。
        // iOS 会在锁屏/后台对定时器做 coalescing，迟到几十秒是常态；若用 now 起算，
        // 每次迟到都会被累加进下一次计划（实测 60 秒的任务漂成 83 秒一次）。
        long long base = (prev > 0) ? (long long)prev : (long long)from;
        long long nxt = base + every;
        while (nxt <= (long long)from) nxt += every;   // 错过整轮就对齐到下一个在未来时刻
        return (time_t)nxt;
    }
    // 默认按 daily 处理（type 缺失也走这里，配置写错时至少不会完全不跑）
    return nextDaily(trig ?: @{}, from);
}

// ---------- 状态 ----------

static NSMutableDictionary *stateFor(NSString *jid) {
    NSMutableDictionary *st = gState[jid];
    if (![st isKindOfClass:[NSMutableDictionary class]]) {
        st = [NSMutableDictionary dictionary];
        gState[jid] = st;
    }
    return st;
}

static void saveState(void) {
    writeJson(@{ @"ver": @1, @"at": @((long long)time(NULL)), @"state": gState }, statePath());
}

// ---------- 核心 ----------

static void fireJob(NSMutableDictionary *job, NSString *why) {
    NSString *jid = job[@"id"];
    if (![jid isKindOfClass:[NSString class]] || jid.length == 0) return;

    time_t now = time(NULL);
    NSMutableDictionary *st = stateFor(jid);
    long long prevNext = [st[@"nextAt"] longLongValue];
    int runs = [st[@"runs"] intValue] + 1;
    st[@"runs"] = @(runs);
    st[@"lastAt"] = @((long long)now);
    st[@"lastStatus"] = @"fired";
    st[@"lastWhy"] = why ?: @"-";
    st[@"nextAt"] = @((long long)computeNext(job, now, (time_t)prevNext));
    saveState();
    appendRun(jid, why ?: @"-", now);

    SBDJobsLog("JOB fire id=%s why=%s runs=%d next=%lld",
               jid.UTF8String, (why ?: @"-").UTF8String, runs,
               (long long)[st[@"nextAt"] longLongValue]);
}

// 每秒调用一次：补齐 nextAt，到点就触发
static void tick(time_t now) {
    if (gState == nil || gDefs.count == 0) return;

    for (NSMutableDictionary *job in gDefs) {
        if (![job[@"enabled"] boolValue]) continue;
        NSString *jid = job[@"id"];
        if (![jid isKindOfClass:[NSString class]] || jid.length == 0) continue;

        NSMutableDictionary *st = stateFor(jid);
        long long nextAt = [st[@"nextAt"] longLongValue];
        if (nextAt <= 0) {
            // 首次见到这个任务（或刚启用）：算下一次，不立刻补跑
            long long n = (long long)computeNext(job, now, 0);
            st[@"nextAt"] = @(n);
            st[@"lastStatus"] = @"armed";
            saveState();
            SBDJobsLog("JOB arm id=%s next=%lld", jid.UTF8String, n);
            continue;
        }
        if ((long long)now >= nextAt) {
            fireJob(job, @"timer");
        }
    }
}

static void *jobsThread(void *arg) {
    (void)arg;
    // 0.2.1：iOS 在锁屏/后台会合并低优先级线程的睡眠，60 秒的间隔实测被拖到 83 秒。
    // 提到 user-initiated 并把单次睡眠切成 0.5 秒，尽量把合并带来的延迟压小。
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INITIATED, 0);
    for (;;) {
        usleep(500000);
        @autoreleasepool {
            [gLock lock];
            tick(time(NULL));
            [gLock unlock];
        }
    }
    return NULL;
}

// ---------- 对外 ----------

void SBDJobsSetHome(const char *home) {
    if (!home || !*home) return;
    strncpy(gHome, home, sizeof(gHome) - 1);
    gHome[sizeof(gHome) - 1] = 0;
}

int SBDJobsReload(void) {
    jobsInit();
    [gLock lock];

    NSData *d = [NSData dataWithContentsOfFile:jobsPath()];
    if (!d) {
        // 首次运行：写一份示例，全部 enabled=false，不会自己乱跑
        NSDictionary *seed = @{
            @"ver": @1,
            @"jobs": @[
                @{ @"id": @"demo_daily", @"name": @"每日示例", @"enabled": @NO,
                   @"trigger": @{ @"type": @"daily", @"at": @"08:00" },
                   @"prompt": @"播报今天的天气" },
                @{ @"id": @"demo_loop", @"name": @"循环示例", @"enabled": @NO,
                   @"trigger": @{ @"type": @"interval", @"every": @3600 },
                   @"prompt": @"检查一次设备状态" },
            ]
        };
        writeJson(seed, jobsPath());
        d = [NSData dataWithContentsOfFile:jobsPath()];
        SBDJobsLog("JOB seed %s", jobsPath().UTF8String);
    }

    NSMutableArray *defs = [NSMutableArray array];
    if (d) {
        id obj = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
        if ([obj isKindOfClass:[NSDictionary class]] && [obj[@"jobs"] isKindOfClass:[NSArray class]]) {
            for (id j in obj[@"jobs"]) {
                if ([j isKindOfClass:[NSDictionary class]]) [defs addObject:[j mutableCopy]];
            }
        } else {
            SBDJobsLog("JOB parse fail %s", jobsPath().UTF8String);
        }
    }
    gDefs = defs;

    // 载入运行态
    NSData *sd = [NSData dataWithContentsOfFile:statePath()];
    if (sd) {
        id so = [NSJSONSerialization JSONObjectWithData:sd options:0 error:nil];
        if ([so isKindOfClass:[NSDictionary class]] && [so[@"state"] isKindOfClass:[NSDictionary class]]) {
            gState = [so[@"state"] mutableCopy];
        }
    }
    if (!gState) gState = [NSMutableDictionary dictionary];

    // 清掉已删除任务的状态
    NSMutableSet *live = [NSMutableSet set];
    for (NSDictionary *j in gDefs) if (j[@"id"]) [live addObject:j[@"id"]];
    for (NSString *k in [gState.allKeys copy]) if (![live containsObject:k]) [gState removeObjectForKey:k];

    [gLock unlock];

    SBDJobsLog("JOB loaded %lu jobs from %s", (unsigned long)gDefs.count, jobsPath().UTF8String);
    return (int)gDefs.count;
}

void SBDJobsStart(void) {
    jobsInit();
    SBDJobsReload();
    if (__sync_bool_compare_and_swap(&gStarted, 0, 1)) {
        pthread_t th;
        if (pthread_create(&th, NULL, jobsThread, NULL) == 0) pthread_detach(th);
        else { gStarted = 0; SBDJobsLog("JOB thread fail"); }
    }
}

NSArray *SBDJobsList(void) {
    jobsInit();
    [gLock lock];
    NSMutableArray *out = [NSMutableArray arrayWithCapacity:gDefs.count];
    for (NSDictionary *j in gDefs) {
        NSString *jid = j[@"id"] ?: @"";
        NSDictionary *st = gState[jid] ?: @{};
        [out addObject:@{
            @"id": jid,
            @"name": j[@"name"] ?: @"",
            @"enabled": @([j[@"enabled"] boolValue]),
            @"trigger": j[@"trigger"] ?: @{},
            @"prompt": j[@"prompt"] ?: @"",
            @"runs": st[@"runs"] ?: @0,
            @"lastAt": st[@"lastAt"] ?: @0,
            @"nextAt": st[@"nextAt"] ?: @0,
            @"lastStatus": st[@"lastStatus"] ?: @"idle",
        }];
    }
    [gLock unlock];
    return out;
}

int SBDJobsFire(NSString *jobId, NSString *why) {
    jobsInit();
    if (![jobId isKindOfClass:[NSString class]] || jobId.length == 0) return 0;

    [gLock lock];
    int ok = 0;
    for (NSMutableDictionary *j in gDefs) {
        if ([j[@"id"] isEqual:jobId]) {
            if ([j[@"enabled"] boolValue]) {
                fireJob(j, why ?: @"manual");
                ok = 1;
            } else {
                SBDJobsLog("JOB skip id=%s (disabled)", jobId.UTF8String);
            }
            break;
        }
    }
    [gLock unlock];
    return ok;
}
