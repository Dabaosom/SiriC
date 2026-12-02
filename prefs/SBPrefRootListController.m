//
//  SBPrefRootListController.m —— 设置主页
//
//  信息层级与预览稿一致：状态 / 接口 / 语音 / 自动化 / 诊断 / 关于。
//  页面里所有取值都是现场读的（daemon socket + sb.conf），没有缓存值，
//  所以 daemon 重启、改完配置回来，数字都是新的。
//

#import "SBPrefRootListController.h"
#import "SBPrefStore.h"
#import "SBInterfaceController.h"
#import "SBTasksListController.h"
#include <unistd.h>

static void SBAlert(NSString *title, NSString *msg) {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIAlertController *ac = [UIAlertController alertControllerWithTitle:title
                                                                   message:msg
                                                            preferredStyle:UIAlertControllerStyleAlert];
        [ac addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
        UIViewController *top = [UIApplication sharedApplication].keyWindow.rootViewController;
        while (top.presentedViewController) top = top.presentedViewController;
        [top presentViewController:ac animated:YES completion:nil];
    });
}

@implementation SBPrefRootListController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"SiriBridge";
    [self sbReload];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self sbReload];        // 从子页回来，版本/任务数可能已经变了
}

- (void)sbReload {
    [self setSpecifiers:[self sbBuildSpecifiers]];
    [self reloadSpecifiers];
}

// 所有「值行」共用一个 getter，值放在 specifier 的 sbValue 属性里，
// 这样不必为每一项写一个 getX: 方法。
- (id)sbValueFor:(PSSpecifier *)spec {
    id v = [spec propertyForKey:@"sbValue"];
    return v ?: @"";
}

- (PSSpecifier *)sbGroup:(NSString *)title footer:(NSString *)footer {
    PSSpecifier *g = [PSSpecifier groupSpecifierWithName:title];
    if (footer.length) [g setProperty:footer forKey:@"footerText"];
    return g;
}

- (PSSpecifier *)sbValueRow:(NSString *)label value:(NSString *)value {
    PSSpecifier *s = [PSSpecifier preferenceSpecifierNamed:label
                                                    target:self
                                                       set:nil
                                                       get:@selector(sbValueFor:)
                                                    detail:nil
                                                      cell:SB_CELL_TYPE(SBCellValue)
                                                      edit:nil];
    [s setProperty:(value ?: @"—") forKey:@"sbValue"];
    return s;
}

- (PSSpecifier *)sbButton:(NSString *)label action:(NSString *)act {
    PSSpecifier *s = [PSSpecifier preferenceSpecifierNamed:label
                                                    target:self
                                                       set:nil
                                                       get:nil
                                                    detail:nil
                                                      cell:SB_CELL_TYPE(SBCellButton)
                                                      edit:nil];
    [s setProperty:act forKey:@"sbAct"];
    [s setButtonAction:@selector(sbButtonTap:)];
    return s;
}

- (NSMutableArray *)sbBuildSpecifiers {
    NSMutableArray *out = [NSMutableArray array];
    NSDictionary *conf = SBConfLoad();

    BOOL daemonUp = SBHasDaemon();
    NSString *daemonVer = daemonUp ? SBDaemonVersion() : nil;
    NSError *jerr = nil;
    NSArray *jobs = daemonUp ? SBJobsFetch(&jerr) : nil;
    NSUInteger enabled = 0;
    for (NSDictionary *j in jobs) if ([j[@"enabled"] boolValue]) enabled++;

    // ---- 状态 ----
    NSString *daemonText;
    if (daemonUp) {
        daemonText = daemonVer ? [NSString stringWithFormat:@"运行中 · v%@", daemonVer] : @"运行中";
    } else {
        daemonText = @"未运行（sbd 没起）";
    }
    NSString *jobsText = jobs ? [NSString stringWithFormat:@"%lu 个 · %lu 个启用",
                                 (unsigned long)jobs.count, (unsigned long)enabled]
                              : @"读不到（daemon 未连上）";
    [out addObject:[self sbGroup:@"状态" footer:
        @"sbd 是独立的常驻进程，SpringBoard 只负责把动作下发过去；它没起时任务不会触发，"
        @"但 Siri 接管本身不受影响。"]];
    [out addObject:[self sbValueRow:@"守护进程" value:daemonText]];
    [out addObject:[self sbValueRow:@"自动化任务" value:jobsText]];

    // ---- 接口 ----
    NSString *url = conf[@"url"] ?: @"";
    NSString *host = url;
    NSRange scheme = [host rangeOfString:@"://"];
    if (scheme.location != NSNotFound) host = [host substringFromIndex:scheme.location + 3];
    NSRange slash = [host rangeOfString:@"/"];
    if (slash.location != NSNotFound) host = [host substringToIndex:slash.location];
    NSString *key = conf[@"key"] ?: @"";
    NSString *keyText = key.length > 8
        ? [NSString stringWithFormat:@"••••••%@", [key substringFromIndex:key.length - 4]]
        : (key.length ? @"已填写" : @"未填写");

    [out addObject:[self sbGroup:@"AI 接口"
                         footer:@"改完写回 sb.conf，tweak 每 10 秒重读一次，不用重启 SpringBoard。"]];
    [out addObject:[self sbValueRow:@"接入点" value:(host.length ? host : @"未配置")]];
    [out addObject:[self sbValueRow:@"模型" value:(conf[@"model"] ?: @"未配置")]];
    [out addObject:[self sbValueRow:@"密钥" value:keyText]];
    [out addObject:[self sbValueRow:@"max_tokens" value:(conf[@"max_tokens"] ?: @"—")]];
    [out addObject:[self sbButton:@"修改接口配置…" action:@"interface"]];

    // ---- 语音 ----
    NSString *speak = conf[@"speak_fresh"];
    BOOL speakOn = speak ? ([speak intValue] != 0) : YES;   // 缺省值跟着 1.8.153 的行为走
    PSSpecifier *speakCell = [PSSpecifier preferenceSpecifierNamed:@"任务收尾单独播报"
                                                            target:self
                                                               set:@selector(sbSetSpeakFresh:specifier:)
                                                               get:@selector(sbGetSpeakFresh:)
                                                            detail:nil
                                                              cell:SB_CELL_TYPE(SBCellSwitch)
                                                              edit:nil];
    [speakCell setProperty:@(speakOn) forKey:@"sbOn"];
    [out addObject:[self sbGroup:@"语音"
                         footer:@"关掉后任务完成只上屏、不另起一轮播报（对应 sb.conf 的 speak_fresh=0）。"
                                @"音色由 1.8.156 起的自动优选决定，这里不做人工指定。"]];
    [out addObject:speakCell];

    // ---- 自动化 ----
    NSString *taskLabel = jobs
        ? [NSString stringWithFormat:@"自动化任务（%lu）", (unsigned long)jobs.count]
        : @"自动化任务";
    [out addObject:[self sbGroup:@"自动化"
                         footer:@"任务增删改由 daemon 落盘（jobs.json），界面不直接改文件，"
                                @"避免定时线程读到写了一半的内容。"]];
    [out addObject:[self sbButton:taskLabel action:@"tasks"]];

    // ---- 诊断 ----
    [out addObject:[self sbGroup:@"诊断" footer:nil]];
    [out addObject:[self sbButton:@"测试接口连通性" action:@"ping_ai"]];
    [out addObject:[self sbButton:@"重载任务定义" action:@"reload_jobs"]];
    [out addObject:[self sbButton:@"复制诊断信息" action:@"diag"]];

    // ---- 关于 ----
    NSString *pkg = SBPackageVersion() ?: @"—";
    [out addObject:[self sbGroup:@"关于" footer:@"设置界面本身不带逻辑，所有状态都来自 sb.conf 与 sbd。"]];
    [out addObject:[self sbValueRow:@"主包版本" value:pkg]];
    [out addObject:[self sbValueRow:@"守护进程" value:(daemonVer ?: @"—")]];
    [out addObject:[self sbValueRow:@"数据目录" value:SBPHome()]];
    if (daemonUp) [out addObject:[self sbButton:@"重启 SpringBoard" action:@"respring"]];

    return out;
}

// ---------- 开关 ----------

- (id)sbGetSpeakFresh:(PSSpecifier *)spec {
    NSDictionary *conf = SBConfLoad();
    NSString *v = conf[@"speak_fresh"];
    return @(v ? ([v intValue] != 0) : YES);
}

- (void)sbSetSpeakFresh:(id)value specifier:(PSSpecifier *)spec {
    NSMutableDictionary *conf = SBConfLoad();
    conf[@"speak_fresh"] = [value boolValue] ? @"1" : @"0";
    NSError *err = nil;
    if (!SBConfSave(conf, &err)) SBAlert(@"保存失败", err.localizedDescription);
}

// ---------- 按钮 ----------

- (void)sbButtonTap:(PSSpecifier *)spec {
    NSString *act = [spec propertyForKey:@"sbAct"];

    if ([act isEqualToString:@"interface"]) {
        SBInterfaceController *vc = [[SBInterfaceController alloc] init];
        [self.navigationController pushViewController:vc animated:YES];
        return;
    }
    if ([act isEqualToString:@"tasks"]) {
        SBTasksListController *vc = [[SBTasksListController alloc] init];
        [self.navigationController pushViewController:vc animated:YES];
        return;
    }
    if ([act isEqualToString:@"ping_ai"])  { [self sbTestInterface];   return; }
    if ([act isEqualToString:@"reload_jobs"]) {
        NSError *err = nil;
        if (SBJobsReload(&err)) {
            SBAlert(@"已重载", @"daemon 重新读了 jobs.json。");
        } else {
            SBAlert(@"重载失败", err.localizedDescription);
        }
        [self sbReload];
        return;
    }
    if ([act isEqualToString:@"diag"])     { [self sbCopyDiagnostics]; return; }
    if ([act isEqualToString:@"respring"]) { [self sbRespring];        return; }
}

// 真发一次最小请求：能区分「连不上」「密钥错」「模型名错」，比只做 TCP 探测有用
- (void)sbTestInterface {
    NSDictionary *conf = SBConfLoad();
    NSString *urlStr = conf[@"url"], *key = conf[@"key"], *model = conf[@"model"];
    if (!urlStr.length || !model.length) {
        SBAlert(@"配置不全", @"url 或 model 是空的，先在「修改接口配置」里填上。");
        return;
    }

    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:urlStr]];
    req.HTTPMethod = @"POST";
    req.timeoutInterval = 15;
    [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    if (key.length) [req setValue:[@"Bearer " stringByAppendingString:key] forHTTPHeaderField:@"Authorization"];
    NSDictionary *body = @{@"model": model,
                           @"max_tokens": @1,
                           @"messages": @[@{@"role": @"user", @"content": @"ping"}]};
    req.HTTPBody = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];

    NSDate *t0 = [NSDate date];
    [[[NSURLSession sharedSession] dataTaskWithRequest:req
                                     completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        double ms = [[NSDate date] timeIntervalSinceDate:t0] * 1000.0;
        if (err) {
            SBAlert(@"连不上", [NSString stringWithFormat:@"%@（%.0f ms）", err.localizedDescription, ms]);
            return;
        }
        NSInteger code = [(NSHTTPURLResponse *)resp statusCode];
        NSString *snippet = data.length ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : @"";
        if (snippet.length > 300) snippet = [snippet substringToIndex:300];
        if (code == 200) {
            SBAlert(@"正常", [NSString stringWithFormat:@"HTTP 200 · %.0f ms", ms]);
        } else {
            SBAlert([NSString stringWithFormat:@"HTTP %ld", (long)code], snippet ?: @"没有返回内容");
        }
    }] resume];
}

- (void)sbCopyDiagnostics {
    NSDictionary *conf = SBConfLoad();
    NSMutableString *s = [NSMutableString string];
    [s appendFormat:@"SiriBridge %@\n", SBPackageVersion() ?: @"?"];
    [s appendFormat:@"daemon %@\n", SBDaemonVersion() ?: @"未运行"];

    NSError *err = nil;
    NSArray *jobs = SBJobsFetch(&err);
    [s appendFormat:@"jobs %lu%@\n", (unsigned long)jobs.count, jobs ? @"" : @"（读失败）"];
    [s appendFormat:@"home %@\n", SBPHome()];
    [s appendFormat:@"model %@\n", conf[@"model"] ?: @"-"];
    [s appendFormat:@"url %@\n", conf[@"url"] ?: @"-"];
    NSString *diagKey = conf[@"key"];
    [s appendFormat:@"key %@\n", (diagKey.length ? @"已设置" : @"未设置")];

    [UIPasteboard generalPasteboard].string = s;
    SBAlert(@"已复制", @"诊断摘要已放进剪贴板，直接粘给我就行。");
}

- (void)sbRespring {
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"重启 SpringBoard"
                                                               message:@"会把当前所有 App 退到后台，几秒后回到桌面。"
                                                        preferredStyle:UIAlertControllerStyleAlert];
    [ac addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [ac addAction:[UIAlertAction actionWithTitle:@"重启" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) {
        // RootHide / rootless / rootful 三个位置都试，命中哪个用哪个
        NSArray *paths = @[@"/var/jb/usr/bin/sbreload", @"/usr/bin/sbreload", @"/usr/bin/killall"];
        for (NSString *p in paths) {
            if (![[NSFileManager defaultManager] isExecutableFileAtPath:p]) continue;
            pid_t pid = fork();
            if (pid == 0) {
                if ([p hasSuffix:@"killall"]) {
                    execl(p.UTF8String, "killall", "-9", "SpringBoard", (char *)NULL);
                } else {
                    execl(p.UTF8String, "sbreload", (char *)NULL);
                }
                _exit(1);
            }
            break;
        }
    }]];
    [self presentViewController:ac animated:YES completion:nil];
}

@end
