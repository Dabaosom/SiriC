//
//  SBDJobs.m —— 自动化任务中心：jobs.json 解析、定时计算、触发落记录
//

#import "SBDJobs.h"
#include <time.h>
#include <unistd.h>
#include <sys/stat.h>
#include <pthread.h>
#include <stdio.h>
#include <string.h>
#include <stdarg.h>
#include <errno.h>
#include <pthread/qos.h>
#include <dlfcn.h>
#import <objc/runtime.h>
#import <objc/message.h>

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
    chmod(path.UTF8String, 0644);      // 让 mobile / 界面侧都读得到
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
    // 0.5.0：事件型任务没有「下一次」，0 表示不参与定时
    if ([type isEqualToString:@"event"]) return 0;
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

// 0.5.0：事件型任务的判定，tick 与 fire 都要用
static int isEventJob(NSDictionary *job) {
    NSDictionary *trig = [job[@"trigger"] isKindOfClass:[NSDictionary class]] ? job[@"trigger"] : nil;
    return [trig[@"type"] isEqualToString:@"event"];
}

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

// ---------- 动作执行 ----------
//
//  Phase B 的最小执行面：jobs.json 里可以带 action，daemon 直接做，不经过模型。
//  这样「30 秒后打开微信」这种验证不依赖 Agent 循环是否已迁进来。
//    {"type":"open_app","bundle":"com.tencent.xin"}
//    {"type":"url","url":"prefs:root=WIFI"}
//
//  LSApplicationWorkspace 走 dlopen + objc_msgSend 动态取，避免为它加 link 依赖。
static void *lswHandle(void) {
    static void *h = NULL;
    static int tried = 0;
    if (tried) return h;
    tried = 1;
    const char *paths[] = {
        "/System/Library/Frameworks/MobileCoreServices.framework/MobileCoreServices",
        "/System/Library/PrivateFrameworks/MobileCoreServices.framework/MobileCoreServices",
        "/System/Library/Frameworks/CoreServices.framework/CoreServices",
        NULL
    };
    for (int i = 0; paths[i]; i++) {
        h = dlopen(paths[i], RTLD_LAZY);
        if (h) { SBDJobsLog("ACT dlopen %s ok", paths[i]); return h; }
    }
    SBDJobsLog("ACT dlopen all fail");
    return NULL;
}

static id lsWorkspace(void) {
    lswHandle();
    Class cls = objc_getClass("LSApplicationWorkspace");
    if (!cls) { SBDJobsLog("ACT no LSApplicationWorkspace"); return nil; }
    SEL sel = sel_registerName("defaultWorkspace");
    if (![cls respondsToSelector:sel]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)((id)cls, sel);
}

static int actOpenApp(NSString *bundle) {
    if (bundle.length == 0) return 0;
    id ws = lsWorkspace();
    if (!ws) return 0;
    SEL sel = sel_registerName("openApplicationWithBundleID:");
    if (![ws respondsToSelector:sel]) return 0;
    BOOL ok = ((BOOL (*)(id, SEL, id))objc_msgSend)(ws, sel, bundle);
    SBDJobsLog("ACT open_app %s -> %d", bundle.UTF8String, ok ? 1 : 0);
    return ok ? 1 : 0;
}

static int actOpenURL(NSString *url) {
    if (url.length == 0) return 0;
    id ws = lsWorkspace();
    NSURL *u = [NSURL URLWithString:url];
    if (!ws || !u) return 0;
    SEL sel = sel_registerName("openURL:withOptions:");
    if ([ws respondsToSelector:sel]) {
        BOOL ok = ((BOOL (*)(id, SEL, id, id))objc_msgSend)(ws, sel, u, @{});
        SBDJobsLog("ACT open_url %s -> %d", url.UTF8String, ok ? 1 : 0);
        return ok ? 1 : 0;
    }
    return 0;
}

// 返回 2 = executor 暂时不在（可等一会重试）/ 1 成功 / 0 失败 / -1 没配 action
static int runAction(NSDictionary *job);

static int runAction(NSDictionary *job) {
    NSDictionary *act = [job[@"action"] isKindOfClass:[NSDictionary class]] ? job[@"action"] : nil;
    if (!act) return -1;
    NSString *type = act[@"type"];
    if ([type isEqualToString:@"open_app"])  return actOpenApp(act[@"bundle"]);
    if ([type isEqualToString:@"url"])       return actOpenURL(act[@"url"]);

    // 运行快捷指令：走系统的 shortcuts:// 协议，不需要 SpringBoard 参与。
    // 名称必须和「快捷指令」App 里的完全一致，这里只做 URL 编码。
    if ([type isEqualToString:@"shortcut"]) {
        NSString *nm = act[@"name"];
        if (![nm isKindOfClass:[NSString class]] || nm.length == 0) {
            SBDJobsLog("ACT shortcut: empty name");
            return 0;
        }
        NSString *esc = [nm stringByAddingPercentEncodingWithAllowedCharacters:
                         [NSCharacterSet URLQueryAllowedCharacterSet]];
        NSString *u = [NSString stringWithFormat:@"shortcuts://run-shortcut?name=%@", esc];
        SBDJobsLog("ACT shortcut %s", u.UTF8String);
        return actOpenURL(u);
    }

    // 多步：按顺序执行 steps 里的动作，全部成功才算成功。
    // 中途 2（executor 不在）就整体返回 2，交给上层按原逻辑延后重试。
    if ([type isEqualToString:@"steps"]) {
        NSArray *steps = act[@"steps"];
        if (![steps isKindOfClass:[NSArray class]] || steps.count == 0) {
            SBDJobsLog("ACT steps: empty");
            return 0;
        }
        NSUInteger i = 0;
        for (id one in steps) {
            i++;
            if (![one isKindOfClass:[NSDictionary class]]) continue;
            NSDictionary *wrap = @{ @"action": one };
            int rc = runAction(wrap);
            SBDJobsLog("ACT step %lu -> %d", (unsigned long)i, rc);
            if (rc != 1) return rc;
        }
        return 1;
    }

    if (!SBDExecReady()) {
        // SpringBoard 还没连上（刚重启/刚装包）：先别算失败，让上层延后重试
        SBDJobsLog("ACT wait: no executor");
        return 2;
    }
    // Phase C：把剩下的字段原样交给 SpringBoard 的 SBUiExec
    //   {"type":"ui","do":"打开设置，点蓝牙"}              一句话意图
    //   {"type":"ui","verb":"tap","text":"设置"}           具体动作
    //   {"type":"ui","verb":"flow","steps":["open 设置","act 设置 无线局域网"]}
    //   {"type":"prompt","text":"帮我看看今天天气"}         交给 Agent 自己理解（走 do）
    if ([type isEqualToString:@"prompt"] || [type isEqualToString:@"ai"]) {
        NSString *text = act[@"text"] ?: job[@"prompt"];
        if (![text isKindOfClass:[NSString class]] || text.length == 0) {
            SBDJobsLog("ACT prompt empty");
            return 0;
        }
        NSMutableDictionary *h = [NSMutableDictionary dictionary];
        h[@"do"] = text;
        if ([act[@"app"] isKindOfClass:[NSString class]]) h[@"app"] = act[@"app"];
        NSData *jd = [NSJSONSerialization dataWithJSONObject:h options:0 error:NULL];
        NSString *js = [[NSString alloc] initWithData:jd encoding:NSUTF8StringEncoding];
        static char pout[8192];
        pout[0] = 0;
        int rc = SBDExec(js.UTF8String, pout, (int)sizeof pout, 90000);
        SBDJobsLog("ACT prompt rc=%d out=%.600s", rc, pout);
        if (rc == -2) return 2;
        return (rc >= 0) ? 1 : 0;
    }
    if ([type isEqualToString:@"ui"] || [type isEqualToString:@"act"]) {
        NSMutableDictionary *h = [act mutableCopy];
        [h removeObjectForKey:@"type"];
        NSData *jd = [NSJSONSerialization dataWithJSONObject:h options:0 error:NULL];
        if (!jd) { SBDJobsLog("ACT ui bad params"); return 0; }
        NSString *js = [[NSString alloc] initWithData:jd encoding:NSUTF8StringEncoding];
        static char out[8192];
        out[0] = 0;
        int rc = SBDExec(js.UTF8String, out, (int)sizeof out, 60000);
        SBDJobsLog("ACT ui rc=%d out=%.600s", rc, out);
        if (rc == -2) return 2;
        return (rc >= 0) ? 1 : 0;
    }
    SBDJobsLog("ACT unknown type %s", (type ?: @"-").UTF8String);
    return 0;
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
    st[@"lastWhy"] = why ?: @"-";
    st[@"nextAt"] = @((long long)computeNext(job, now, (time_t)prevNext));

    // 有 action 就直接做；没配 action 的留给 Phase C 的 Agent 执行 prompt
    int act = runAction(job);
    // 0.5.0：事件型任务不走 tick，置 nextAt=now+15 只会永远等不到，直接如实记 no-executor
    if (act == 2 && !isEventJob(job) && [st[@"retry"] intValue] < 6) {
        // executor 还没连上：本次不算真跑，15 秒后再来，最多 6 次（约 90 秒）
        int rt = [st[@"retry"] intValue] + 1;
        st[@"retry"] = @(rt);
        st[@"runs"] = @(runs - 1);
        st[@"lastAt"] = @((long long)now);
        st[@"nextAt"] = @((long long)now + 15);
        st[@"lastStatus"] = @"wait-executor";
        st[@"lastAct"] = @2;
        saveState();
        SBDJobsLog("JOB retry id=%s rt=%d next=+15s", jid.UTF8String, rt);
        return;
    }
    st[@"retry"] = @0;
    if (act == 1) {
        st[@"lastStatus"] = @"ok";
    } else if (act == 0) {
        st[@"lastStatus"] = @"act-fail";
    } else if (act == 2) {
        st[@"lastStatus"] = @"no-executor";
    } else {
        st[@"lastStatus"] = @"fired";
    }
    st[@"lastAct"] = @(act);
    saveState();
    appendRun(jid, why ?: @"-", now);

    SBDJobsLog("JOB fire id=%s why=%s runs=%d act=%d next=%lld",
               jid.UTF8String, (why ?: @"-").UTF8String, runs, act,
               (long long)[st[@"nextAt"] longLongValue]);
}

// 每秒调用一次：补齐 nextAt，到点就触发
static void tick(time_t now) {
    if (gState == nil || gDefs.count == 0) return;

    for (NSMutableDictionary *job in gDefs) {
        if (![job[@"enabled"] boolValue]) continue;
        if (isEventJob(job)) continue;      // 0.5.0：事件型任务只由 SBDJobsEvent 触发
        NSString *jid = job[@"id"];
        if (![jid isKindOfClass:[NSString class]] || jid.length == 0) continue;

        NSMutableDictionary *st = stateFor(jid);
        int maxRuns = [job[@"maxRuns"] intValue];
        if (maxRuns > 0 && [st[@"runs"] intValue] >= maxRuns) continue;   // 跑够次数就停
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
            @"action": j[@"action"] ?: @{},
            @"maxRuns": j[@"maxRuns"] ?: @0,
            @"runs": st[@"runs"] ?: @0,
            @"lastAt": st[@"lastAt"] ?: @0,
            @"nextAt": st[@"nextAt"] ?: @0,
            @"lastStatus": st[@"lastStatus"] ?: @"idle",
            @"lastAct": st[@"lastAct"] ?: @(-2),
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

// ---------- 任务增删改：给任务中心界面 / 语音创建用 ----------
//
// 为什么由 daemon 写 jobs.json 而不是让界面直接改文件：
//   tick 线程每 0.5 秒读一遍内存里的 gDefs，外部改文件会有一瞬间读到半截的风险，
//   而且改完还得清运行态（nextAt / runs）。这里一把锁里改完、原子落盘、同步清态。

static void saveJobsFileLocked(void) {
    writeJson(@{ @"ver": @1, @"jobs": gDefs ?: @[] }, jobsPath());
}

int SBDJobsPut(NSDictionary *job) {
    if (![job isKindOfClass:[NSDictionary class]]) return 0;
    NSString *jid = job[@"id"];
    if (![jid isKindOfClass:[NSString class]] || jid.length == 0) return 0;

    jobsInit();
    int ret = 1;
    [gLock lock];
    NSMutableDictionary *norm = [job mutableCopy];
    if (norm[@"enabled"] == nil) norm[@"enabled"] = @1;

    int idx = -1;
    for (int i = 0; i < (int)gDefs.count; i++) {
        NSDictionary *d = gDefs[i];
        if ([d isKindOfClass:[NSDictionary class]] && [d[@"id"] isEqual:jid]) { idx = i; break; }
    }
    if (idx >= 0) { gDefs[idx] = norm; ret = 2; }
    else [gDefs addObject:norm];

    // 触发条件可能变了：运行态清零，让 tick 重新 arm
    NSMutableDictionary *st = stateFor(jid);
    [st removeObjectForKey:@"nextAt"];
    st[@"runs"] = @0;
    st[@"retry"] = @0;
    st[@"lastStatus"] = @"idle";
    saveState();
    saveJobsFileLocked();
    [gLock unlock];

    SBDJobsLog("JOB put id=%s ret=%d n=%d", jid.UTF8String, ret, (int)gDefs.count);
    return ret;
}

int SBDJobsDel(NSString *jid) {
    jobsInit();
    if (![jid isKindOfClass:[NSString class]] || jid.length == 0) return 0;
    int ret = 0;
    [gLock lock];
    for (int i = 0; i < (int)gDefs.count; i++) {
        NSDictionary *d = gDefs[i];
        if ([d isKindOfClass:[NSDictionary class]] && [d[@"id"] isEqual:jid]) {
            [gDefs removeObjectAtIndex:i];
            ret = 1;
            break;
        }
    }
    if (ret) {
        [gState removeObjectForKey:jid];
        saveState();
        saveJobsFileLocked();
    }
    [gLock unlock];
    if (ret) SBDJobsLog("JOB del id=%s", jid.UTF8String);
    return ret;
}

int SBDJobsSetEnabled(NSString *jid, int on) {
    jobsInit();
    if (![jid isKindOfClass:[NSString class]] || jid.length == 0) return 0;
    int ret = 0;
    [gLock lock];
    for (NSMutableDictionary *j in gDefs) {
        if ([j isKindOfClass:[NSDictionary class]] && [j[@"id"] isEqual:jid]) {
            j[@"enabled"] = on ? @1 : @0;
            NSMutableDictionary *st = stateFor(jid);
            if (on) {
                [st removeObjectForKey:@"nextAt"];   // 重新 arm，不补跑停用期间的
                st[@"retry"] = @0;
            } else {
                [st removeObjectForKey:@"nextAt"];
            }
            st[@"lastStatus"] = on ? @"armed" : @"disabled";
            saveState();
            saveJobsFileLocked();
            ret = 1;
            break;
        }
    }
    [gLock unlock];
    if (ret) SBDJobsLog("JOB %s id=%s", on ? "enable" : "disable", jid.UTF8String);
    return ret;
}

// jobs.json 原文（界面显示用，超长截断）
NSString *SBDJobsRaw(int maxLen) {
    jobsInit();
    NSString *s = [NSString stringWithContentsOfFile:jobsPath() encoding:NSUTF8StringEncoding error:NULL];
    if (!s) return @"";
    if (maxLen > 0 && (int)s.length > maxLen) return [s substringToIndex:(NSUInteger)maxLen];
    return s;
}

// ---------- 系统事件触发（0.5.0 / 1.8.180 扩展）----------
//
//  SpringBoard 侧 SBDEventsStart 统一采样后发 {"op":"event","name":"…","app":"…","pct":N}。
//  这里只做匹配：trigger.type=event 且 trigger.name 与事件同名、已启用、没跑够次数，就当作
//  一次正常触发（和手动 jobfire 同一条 fireJob 路径，状态、流水、重试口径完全一致）。
//
//  两类特殊：
//   · battery  只上报电量，不触发任务；由这里的 battery_low 做阈值「下落穿过」判断。
//   · app_enter / app_leave / notif  任务可以指定 trigger.app，留空表示任意 App。
int SBDJobsEvent2(const char *name, const char *app, int pct) {
    if (!name || !*name) return 0;
    jobsInit();
    NSString *ev = [NSString stringWithUTF8String:name];
    if (!ev) return 0;
    NSString *appStr = (app && *app) ? [NSString stringWithUTF8String:app] : nil;

    // 电量上报：不计为事件，只有「从高于阈值跌到不高于阈值」才触发 battery_low
    if ([ev isEqualToString:@"battery"]) {
        if (pct < 0) return 0;
        int fired = 0;
        [gLock lock];
        NSMutableDictionary *bs = stateFor(@"__battery");
        int last = bs[@"pct"] ? [bs[@"pct"] intValue] : -1;
        bs[@"pct"] = @(pct);
        if (last >= 0 && pct < last) {
            NSArray *snapshot = [gDefs copy];
            for (NSMutableDictionary *job in snapshot) {
                if (![job isKindOfClass:[NSDictionary class]]) continue;
                if (![job[@"enabled"] boolValue]) continue;
                if (!isEventJob(job)) continue;
                NSDictionary *trig = job[@"trigger"];
                NSString *want = trig[@"name"];
                if (![want isKindOfClass:[NSString class]] || ![want isEqualToString:@"battery_low"]) continue;
                int lv = trig[@"level"] ? [trig[@"level"] intValue] : 20;
                if (lv <= 0) lv = 20;
                if (!(last > lv && pct <= lv)) continue;

                NSString *jid = job[@"id"];
                if (![jid isKindOfClass:[NSString class]] || jid.length == 0) continue;
                NSMutableDictionary *st = stateFor(jid);
                int maxRuns = [job[@"maxRuns"] intValue];
                if (maxRuns > 0 && [st[@"runs"] intValue] >= maxRuns) continue;
                fireJob(job, @"battery_low");
                fired++;
            }
        }
        [gLock unlock];
        if (fired) SBDJobsLog("EVT battery pct=%d fired=%d", pct, fired);
        return fired;
    }

    int fired = 0;
    [gLock lock];
    // 用副本遍历：fireJob 里会改 gState，任务本身不会增删，但拿副本更稳
    NSArray *snapshot = [gDefs copy];
    for (NSMutableDictionary *job in snapshot) {
        if (![job isKindOfClass:[NSDictionary class]]) continue;
        if (![job[@"enabled"] boolValue]) continue;
        if (!isEventJob(job)) continue;

        NSDictionary *trig = job[@"trigger"];
        NSString *want = trig[@"name"];
        if (![want isKindOfClass:[NSString class]] || ![want isEqualToString:ev]) continue;

        // 指定了 App 的事件（进入/离开/通知）：bundle 必须对得上，留空就是任意
        NSString *wantApp = trig[@"app"];
        if ([wantApp isKindOfClass:[NSString class]] && wantApp.length > 0) {
            if (!appStr || ![appStr isEqualToString:wantApp]) continue;
        }

        NSString *jid = job[@"id"];
        if (![jid isKindOfClass:[NSString class]] || jid.length == 0) continue;

        // 事件任务也要认 maxRuns，否则「跑三次就停」对它失效
        NSMutableDictionary *st = stateFor(jid);
        int maxRuns = [job[@"maxRuns"] intValue];
        if (maxRuns > 0 && [st[@"runs"] intValue] >= maxRuns) {
            SBDJobsLog("EVT skip id=%s (maxRuns)", jid.UTF8String);
            continue;
        }
        fireJob(job, ev);
        fired++;
    }
    [gLock unlock];

    SBDJobsLog("EVT %s app=%s fired=%d", name, appStr ? appStr.UTF8String : "-", fired);
    return fired;
}

int SBDJobsEvent(const char *name) { return SBDJobsEvent2(name, NULL, -1); }
