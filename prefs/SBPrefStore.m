//
//  SBPrefStore.m
//

#import "SBPrefStore.h"
#include <sys/socket.h>
#include <sys/un.h>
#include <sys/stat.h>
#include <unistd.h>
#include <errno.h>
#include <string.h>
#include <time.h>

#define SBP_HOME        "/var/mobile/Library/SiriBridge"
#define SBP_SOCK_NAME   "sbd.sock"
#define SBP_CONF_NAME   "sb.conf"
#define SBP_JOBS_NAME   "jobs.json"

NSString *SBPHome(void) { return @SBP_HOME; }
NSString *SBPConfPath(void) { return [@SBP_HOME stringByAppendingPathComponent:@SBP_CONF_NAME]; }
NSString *SBPJobsPath(void) { return [@SBP_HOME stringByAppendingPathComponent:@SBP_JOBS_NAME]; }

static NSError *SBErr(NSString *msg) {
    return [NSError errorWithDomain:@"SiriBridgePrefs"
                               code:1
                           userInfo:@{NSLocalizedDescriptionKey: (msg ?: @"未知错误")}];
}

// ============ daemon socket ============

static BOOL SBWriteAll(int fd, const char *buf, size_t len) {
    size_t off = 0;
    while (off < len) {
        ssize_t n = write(fd, buf + off, len - off);
        if (n > 0) { off += (size_t)n; continue; }
        if (n < 0 && errno == EINTR) continue;
        return NO;
    }
    return YES;
}

NSDictionary *SBSBDRequest(NSDictionary *req, NSError **err) {
    if (![req isKindOfClass:[NSDictionary class]]) {
        if (err) *err = SBErr(@"请求格式不对");
        return nil;
    }
    NSData *payload = [NSJSONSerialization dataWithJSONObject:req options:0 error:nil];
    if (!payload) {
        if (err) *err = SBErr(@"请求无法序列化");
        return nil;
    }

    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) {
        if (err) *err = SBErr([NSString stringWithFormat:@"socket() 失败 errno=%d", errno]);
        return nil;
    }

    // 本地 unix socket 正常是毫秒级，2 秒没反应就是 daemon 卡住或没起
    struct timeval tv = {2, 0};
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof tv);

    struct sockaddr_un addr;
    memset(&addr, 0, sizeof addr);
    addr.sun_family = AF_UNIX;
    snprintf(addr.sun_path, sizeof addr.sun_path, "%s/%s", SBP_HOME, SBP_SOCK_NAME);

    if (connect(fd, (struct sockaddr *)&addr, sizeof addr) != 0) {
        close(fd);
        if (err) *err = SBErr(@"连不上 sbd（socket 不存在或 daemon 没起）");
        return nil;
    }

    NSMutableData *line = [payload mutableCopy];
    [line appendBytes:"\n" length:1];
    if (!SBWriteAll(fd, line.bytes, line.length)) {
        close(fd);
        if (err) *err = SBErr(@"写 socket 失败");
        return nil;
    }

    // 按行读：daemon 每条请求只回一行 JSON
    NSMutableData *acc = [NSMutableData data];
    char buf[4096];
    NSDictionary *result = nil;
    for (;;) {
        ssize_t n = read(fd, buf, sizeof buf);
        if (n > 0) {
            [acc appendBytes:buf length:(NSUInteger)n];
            NSRange nl = [acc rangeOfData:[NSData dataWithBytes:"\n" length:1]
                                   options:0
                                     range:NSMakeRange(0, acc.length)];
            if (nl.location != NSNotFound) {
                NSData *one = [acc subdataWithRange:NSMakeRange(0, nl.location)];
                id obj = [NSJSONSerialization JSONObjectWithData:one options:0 error:nil];
                if ([obj isKindOfClass:[NSDictionary class]]) result = obj;
                break;
            }
            if (acc.length > 256 * 1024) break;     // 防御：别被异常应答拖死
            continue;
        }
        if (n < 0 && errno == EINTR) continue;
        // n == 0（对端关闭）或超时
        if (acc.length) {
            id obj = [NSJSONSerialization JSONObjectWithData:acc options:0 error:nil];
            if ([obj isKindOfClass:[NSDictionary class]]) result = obj;
        }
        break;
    }
    close(fd);

    if (!result && err) *err = SBErr(@"daemon 没有回 JSON（可能超时）");
    return result;
}

BOOL SBHasDaemon(void) {
    NSDictionary *r = SBSBDRequest(@{@"op": @"ping"}, NULL);
    return [r[@"op"] isEqual:@"pong"];
}

NSString *SBDaemonVersion(void) {
    NSDictionary *r = SBSBDRequest(@{@"op": @"ping"}, NULL);
    id v = r[@"ver"];
    return [v isKindOfClass:[NSString class]] ? v : nil;
}

// ============ 任务 ============

NSArray *SBJobsFetch(NSError **err) {
    NSDictionary *r = SBSBDRequest(@{@"op": @"jobs"}, err);
    if (!r) return nil;
    id jobs = r[@"jobs"];
    if (![jobs isKindOfClass:[NSArray class]]) {
        if (err) *err = SBErr(@"daemon 回来的 jobs 不是数组");
        return nil;
    }
    return jobs;
}

// daemon 的增删改都会把最新 jobs 一起回来，这里只判 rc
static BOOL SBSBDOK(NSDictionary *req, NSString *opName, NSError **err) {
    NSDictionary *r = SBSBDRequest(req, err);
    if (!r) return NO;
    if (![r[@"op"] isEqual:opName]) {
        if (err) *err = SBErr([NSString stringWithFormat:@"应答不是 %@：%@", opName, r[@"msg"] ?: r[@"op"]]);
        return NO;
    }
    if ([r[@"rc"] intValue] <= 0) {
        if (err) *err = SBErr(@"daemon 拒绝了这次改动（rc=0）");
        return NO;
    }
    return YES;
}

BOOL SBJobPut(NSDictionary *job, NSError **err) {
    if (![job isKindOfClass:[NSDictionary class]]) {
        if (err) *err = SBErr(@"任务内容为空");
        return NO;
    }
    return SBSBDOK(@{@"op": @"jobput", @"job": job}, @"jobput", err);
}

BOOL SBJobDel(NSString *jobId, NSError **err) {
    if (!jobId.length) { if (err) *err = SBErr(@"缺任务 id"); return NO; }
    return SBSBDOK(@{@"op": @"jobdel", @"id": jobId}, @"jobdel", err);
}

BOOL SBJobSetEnabled(NSString *jobId, BOOL on, NSError **err) {
    if (!jobId.length) { if (err) *err = SBErr(@"缺任务 id"); return NO; }
    NSString *op = on ? @"jobon" : @"joboff";
    return SBSBDOK(@{@"op": op, @"id": jobId}, op, err);
}

BOOL SBJobFire(NSString *jobId, NSError **err) {
    if (!jobId.length) { if (err) *err = SBErr(@"缺任务 id"); return NO; }
    // jobfire 对「任务已停用」也回 rc=0，这里单独给出更准确的话
    NSDictionary *r = SBSBDRequest(@{@"op": @"jobfire", @"id": jobId}, err);
    if (!r) return NO;
    if ([r[@"rc"] intValue] <= 0) {
        if (err) *err = SBErr(@"没触发：任务已停用，或 daemon 里没有这个 id");
        return NO;
    }
    return YES;
}

BOOL SBJobsReload(NSError **err) {
    NSDictionary *r = SBSBDRequest(@{@"op": @"jobreload"}, err);
    if (!r) return NO;
    if ([r[@"op"] isEqual:@"jobreload"]) return YES;
    if (err) *err = SBErr(@"daemon 重载失败");
    return NO;
}

// ============ sb.conf ============

// 已知键：界面只碰这几个，其余行原样保留
static NSArray *SBConfKnownKeys(void) {
    return @[@"url", @"key", @"model", @"max_tokens", @"speak_fresh"];
}

NSMutableDictionary *SBConfLoad(void) {
    NSMutableDictionary *kv = [NSMutableDictionary dictionary];
    NSString *text = [NSString stringWithContentsOfFile:SBPConfPath()
                                               encoding:NSUTF8StringEncoding
                                                  error:NULL];
    if (!text) return kv;
    for (NSString *line in [text componentsSeparatedByString:@"\n"]) {
        NSString *t = [line stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (!t.length || [t hasPrefix:@"#"]) continue;
        NSRange eq = [t rangeOfString:@"="];
        if (eq.location == NSNotFound) continue;
        NSString *k = [[t substringToIndex:eq.location] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        NSString *v = [[t substringFromIndex:eq.location + 1] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        if (k.length) kv[k] = v;
    }
    return kv;
}

BOOL SBConfSave(NSDictionary *kv, NSError **err) {
    if (![kv isKindOfClass:[NSDictionary class]]) {
        if (err) *err = SBErr(@"配置为空");
        return NO;
    }
    NSString *path = SBPConfPath();
    NSString *old = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:NULL];
    if (!old) old = @"# 火山方舟（OpenAI 兼容），改完 10 秒内自动生效，不用重装\n";

    NSMutableArray *out = [NSMutableArray array];
    NSMutableSet *written = [NSMutableSet set];
    for (NSString *line in [old componentsSeparatedByString:@"\n"]) {
        NSString *t = [line stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        BOOL handled = NO;
        if (t.length && ![t hasPrefix:@"#"]) {
            NSRange eq = [t rangeOfString:@"="];
            if (eq.location != NSNotFound) {
                NSString *k = [[t substringToIndex:eq.location] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
                id nv = kv[k];
                if (nv && [SBConfKnownKeys() containsObject:k]) {
                    [out addObject:[NSString stringWithFormat:@"%@=%@", k, nv]];
                    [written addObject:k];
                    handled = YES;
                }
            }
        }
        if (!handled) [out addObject:line];
    }

    // 文件里没有但界面里有的键，补在末尾
    for (NSString *k in SBConfKnownKeys()) {
        id v = kv[k];
        if (!v || [written containsObject:k]) continue;
        [out addObject:[NSString stringWithFormat:@"%@=%@", k, v]];
    }

    NSString *text = [[out componentsJoinedByString:@"\n"] stringByTrimmingCharactersInSet:
                      [NSCharacterSet newlineCharacterSet]];
    text = [text stringByAppendingString:@"\n"];

    NSError *werr = nil;
    BOOL ok = [text writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:&werr];
    if (!ok) {
        if (err) *err = werr ?: SBErr(@"写 sb.conf 失败（Preferences 可能没有这个目录的写权限）");
        return NO;
    }
    chmod(path.UTF8String, 0644);
    return YES;
}

// ============ 展示 ============

static NSString *SBEventSummaryText(NSDictionary *trig) {
    NSString *n = [trig[@"name"] isKindOfClass:[NSString class]] ? trig[@"name"] : @"";
    NSString *app = [trig[@"app"] isKindOfClass:[NSString class]] ? trig[@"app"] : @"";
    int level = [trig[@"level"] intValue];
    if (level <= 0) level = 20;

    static NSDictionary *map = nil;
    if (!map) map = @{
        @"unlock": @"解锁", @"lock": @"锁屏",
        @"screen_on": @"屏幕点亮", @"screen_off": @"屏幕熄灭",
        @"wifi_on": @"Wi-Fi 打开", @"wifi": @"Wi-Fi 打开", @"wifi_off": @"Wi-Fi 关闭",
        @"bt_on": @"蓝牙打开", @"bt_off": @"蓝牙关闭",
        @"charging": @"开始充电", @"unplug": @"断开充电",
        @"lowpower_on": @"低电量模式开启", @"lowpower_off": @"低电量模式关闭",
        @"headphone_in": @"耳机插入", @"headphone_out": @"耳机拔出",
        @"silent_on": @"静音开关打开", @"silent_off": @"静音开关关闭",
        @"app_enter": @"进入前台", @"app_leave": @"离开前台",
        @"notif": @"收到通知",
    };
    NSString *base = map[n] ?: (n.length ? n : @"事件");

    if ([n isEqualToString:@"battery_low"])
        return [NSString stringWithFormat:@"电量低于 %d%%", level];
    if ([n isEqualToString:@"notif"])
        return app.length ? [NSString stringWithFormat:@"收到 %@ 的通知", app] : @"收到任意通知";
    if ([n isEqualToString:@"app_enter"] || [n isEqualToString:@"app_leave"])
        return app.length ? [NSString stringWithFormat:@"%@ %@", app, base] : base;
    return base;
}

NSString *SBTriggerSummary(NSDictionary *job) {
    NSDictionary *trig = [job[@"trigger"] isKindOfClass:[NSDictionary class]] ? job[@"trigger"] : @{};
    NSString *type = [trig[@"type"] isKindOfClass:[NSString class]] ? trig[@"type"] : @"daily";

    if ([type isEqualToString:@"event"]) return SBEventSummaryText(trig);

    if ([type isEqualToString:@"interval"]) {
        int every = [trig[@"every"] intValue];
        if (every < 30) every = 30;
        if (every % 3600 == 0)  return [NSString stringWithFormat:@"每 %d 小时", every / 3600];
        if (every % 60 == 0)    return [NSString stringWithFormat:@"每 %d 分钟", every / 60];
        return [NSString stringWithFormat:@"每 %d 秒", every];
    }

    NSString *at = [trig[@"at"] isKindOfClass:[NSString class]] ? trig[@"at"] : @"08:00";
    NSArray *days = [trig[@"days"] isKindOfClass:[NSArray class]] ? trig[@"days"] : nil;
    NSString *dayText = nil;
    if (days.count == 0) {
        dayText = @"每天";
    } else {
        NSMutableArray *names = [NSMutableArray array];
        NSArray *cn = @[@"", @"一", @"二", @"三", @"四", @"五", @"六", @"日"];
        NSArray *sorted = [days sortedArrayUsingComparator:^NSComparisonResult(id a, id b) {
            return [a intValue] < [b intValue] ? NSOrderedAscending : NSOrderedDescending;
        }];
        for (id d in sorted) {
            int w = [d intValue];
            if (w >= 1 && w <= 7) [names addObject:cn[(NSUInteger)w]];
        }
        dayText = names.count ? [NSString stringWithFormat:@"周%@", [names componentsJoinedByString:@"、"]]
                               : @"每天";
    }
    return [NSString stringWithFormat:@"%@ %@", dayText, at];
}

NSString *SBStatusText(NSString *status) {
    if (![status isKindOfClass:[NSString class]] || !status.length) return @"未运行";
    if ([status isEqualToString:@"ok"]) return @"成功";
    if ([status isEqualToString:@"act-fail"]) return @"动作失败";
    if ([status isEqualToString:@"no-executor"]) return @"没有执行端";
    if ([status isEqualToString:@"wait-executor"]) return @"等 SpringBoard 连上";
    if ([status isEqualToString:@"armed"]) return @"已就绪";
    if ([status isEqualToString:@"fired"]) return @"已触发";
    if ([status isEqualToString:@"idle"]) return @"未运行";
    return status;
}

NSString *SBTimeText(long long epoch) {
    if (epoch <= 0) return @"—";
    time_t t = (time_t)epoch;
    struct tm tm;
    localtime_r(&t, &tm);
    char hm[16];
    strftime(hm, sizeof hm, "%H:%M", &tm);

    time_t now = time(NULL);
    struct tm tnow;
    localtime_r(&now, &tnow);
    int sameDay = (tm.tm_year == tnow.tm_year && tm.tm_yday == tnow.tm_yday);
    time_t tomorrow = now + 86400;
    struct tm tmr;
    localtime_r(&tomorrow, &tmr);
    int isTomorrow = (tm.tm_year == tmr.tm_year && tm.tm_yday == tmr.tm_yday);

    if (sameDay) return [NSString stringWithFormat:@"今天 %s", hm];
    if (isTomorrow) return [NSString stringWithFormat:@"明天 %s", hm];

    char md[24];
    strftime(md, sizeof md, "%m-%d %H:%M", &tm);
    return [NSString stringWithUTF8String:md];
}

NSString *SBHumanBytes(unsigned long long n) {
    if (n < 1024) return [NSString stringWithFormat:@"%llu B", n];
    if (n < 1024 * 1024) return [NSString stringWithFormat:@"%.1f KB", n / 1024.0];
    return [NSString stringWithFormat:@"%.1f MB", n / (1024.0 * 1024.0)];
}

NSString *SBPackageVersion(void) {
    // RootHide / rootless / rootful 三套路径都试一遍
    NSArray *paths = @[@"/var/lib/dpkg/status",
                       @"/var/jb/var/lib/dpkg/status",
                       @"/Library/dpkg/status"];
    for (NSString *p in paths) {
        NSString *text = [NSString stringWithContentsOfFile:p encoding:NSUTF8StringEncoding error:NULL];
        if (!text.length) continue;
        for (NSString *block in [text componentsSeparatedByString:@"\n\n"]) {
            if (![block containsString:@"Package: com.doubao.siribridge"]) continue;
            for (NSString *line in [block componentsSeparatedByString:@"\n"]) {
                if ([line hasPrefix:@"Version:"]) {
                    return [[line substringFromIndex:8] stringByTrimmingCharactersInSet:
                            [NSCharacterSet whitespaceCharacterSet]];
                }
            }
        }
    }
    return nil;
}
