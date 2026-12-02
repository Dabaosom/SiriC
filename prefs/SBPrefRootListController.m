//
//  SBPrefRootListController.m —— 设置主页（纯 UIKit 表格，不依赖 Preferences 私有 cell）
//
//  1.0.6 的三处改动，都是从实机「点进去打不开」倒推的：
//    1) 不再继承 PSListController、不再用 PSSpecifier —— cell 类型是纯数字枚举，
//       值传错就会取到不匹配的 cell 类。现在用 UITableView 自己画，行为完全可控。
//    2) 数据读取（socket + 读文件）放到后台队列，主线程只刷表格。
//       原来在 viewDidLoad 里同步连 sbd.sock，daemon 不在时主线程被按住几秒，
//       Preferences 会被看门狗判卡死。
//    3) 界面先画出来再填数据：一进页面就能看到「读取中…」，如果一直停在那儿，
//       说明是 daemon 的问题而不是 bundle 的问题，一眼能分清。
//

#import "SBPrefRootListController.h"
#import "SBPrefTrace.h"
#import "SBPrefStore.h"
#import "SBInterfaceController.h"
#import "SBTasksListController.h"
#import "SBPrefStyle.h"
#include <unistd.h>

// 每行左侧的彩色圆角图标（视觉稿里的 tile）。
// 按标题映射，新增行时在这里补一条即可。
static UIImage *SBIconForRow(NSString *title) {
    static NSDictionary *map = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        map = @{
            @"守护进程": @[@(SBTileGreen), @"gearshape"],
            @"自动化任务": @[@(SBTilePurple), @"list.bullet"],
            @"接入点": @[@(SBTileGreen), @"globe"],
            @"模型": @[@(SBTileGreen), @"bolt.fill"],
            @"密钥": @[@(SBTileGray), @"key.fill"],
            @"max_tokens": @[@(SBTileGray), @"slider.horizontal.3"],
            @"修改接口配置": @[@(SBTileBlue), @"globe"],
            @"任务收尾单独播报": @[@(SBTileOrange), @"speaker.wave.2"],
            @"测试接口连通性": @[@(SBTileGreen), @"play.fill"],
            @"重载任务定义": @[@(SBTileBlue), @"arrow.clockwise"],
            @"复制诊断信息": @[@(SBTileGray), @"doc.on.doc"],
            @"主包版本": @[@(SBTileGray), @"info.circle"],
            @"数据目录": @[@(SBTileGray), @"folder"],
            @"重启 SpringBoard": @[@(SBTileRed), @"power"],
        };
    });
    if (![title isKindOfClass:[NSString class]]) return nil;
    NSArray *v = map[title];
    if (!v && [title hasPrefix:@"自动化任务（"]) v = @[@(SBTilePurple), @"list.bullet"];
    if (!v) return nil;
    return SBTileImage((SBTileColor)[v[0] integerValue], v[1]);
}

// 统一弹窗：优先挂在当前控制器上，拿不到再退回 rootViewController
static void SBPrefAlert(NSString *title, NSString *msg, UIViewController *from) {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIViewController *top = from;
        if (!top) top = [UIApplication sharedApplication].keyWindow.rootViewController;
        while (top.presentedViewController) top = top.presentedViewController;
        if (!top) return;
        UIAlertController *ac = [UIAlertController alertControllerWithTitle:title
                                                                   message:msg
                                                            preferredStyle:UIAlertControllerStyleAlert];
        [ac addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
        [top presentViewController:ac animated:YES completion:nil];
    });
}

static NSDictionary *SBRow(NSString *kind, NSString *title, NSString *value, NSString *act) {
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    d[@"kind"] = kind;
    d[@"title"] = title ?: @"";
    if (value) d[@"value"] = value;
    if (act) d[@"act"] = act;
    return d;
}

static NSDictionary *SBSection(NSString *title, NSString *footer, NSArray *rows) {
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    if (title) d[@"title"] = title;
    if (footer) d[@"footer"] = footer;
    d[@"rows"] = rows ?: @[];
    return d;
}

@interface SBPrefRootListController ()
@property (nonatomic, strong) NSArray *sections;
@property (nonatomic, strong) NSDictionary *snap;
// PreferenceLoader 仍按 PSViewController 的协议调这几个 setter，
// 需要一个地方把值存下来（界面不用它们，纯粹为了不崩）
@property (nonatomic, weak) UIViewController *psRootController;
@property (nonatomic, weak) UIViewController *psParentController;
@property (nonatomic, strong) id psSpecifier;
@end

@implementation SBPrefRootListController

#pragma mark - PreferenceLoader 兼容层
// 为什么要有这一段：入口 plist 里声明的是 isController + detail，PreferenceLoader
// 实例化之后会按 PSViewController 的协议继续调 setRootController: / setParentController: /
// setSpecifier:。我们的类继承的是 UITableViewController，这些方法不存在，
// 第一次调用就是 unrecognized selector -> abort，表现是点进去闪退。
// 1.0.11 的崩溃栈末尾就是 -[SBPrefRootListController setRootController:]。
// 这里只做存取，界面一律不用它们。

- (void)setRootController:(id)rc { self.psRootController = rc; }
- (id)rootController { return self.psRootController; }

- (void)setParentController:(id)pc { self.psParentController = pc; }
- (id)parentController { return self.psParentController; }

- (void)setSpecifier:(id)spec { self.psSpecifier = spec; }
- (id)specifier { return self.psSpecifier; }

// PSViewController 上还有几个 PL 会顺手调一下的，给个空实现更保险
- (instancetype)initForContentSize:(CGSize)size { return [self init]; }
- (void)setPreferenceValue:(id)value specifier:(id)spec {}
- (id)readPreferenceValue:(id)spec { return nil; }
- (void)reloadSpecifiers {}

- (instancetype)init {
    // PL 用 [[cls alloc] init] 实例化，父类默认是 plain，这里改成分组样式
    SBTrace("controller init");
    self = [super initWithStyle:UITableViewStyleGrouped];
    SBTrace("controller init done self=%p", self);
    return self;
}

- (void)viewDidLoad {
    SBTrace("viewDidLoad enter");
    [super viewDidLoad];
    SBTrace("viewDidLoad after super tv=%p", self.tableView);
    self.title = @"SiriBridge";
    self.tableView.tableFooterView = [[UIView alloc] init];

    // 先摆一屏占位：只要这行能看见，就说明 bundle 与控制器都活着
    self.sections = @[SBSection(nil,
        @"正在向 sbd 取状态。如果一直停在这一行，就是 daemon 没起或 socket 连不上，"
        @"跟设置界面本身无关。",
        @[SBRow(@"value", @"读取中…", nil, nil)])];
    [self.tableView reloadData];
    SBTrace("viewDidLoad after reloadData count=%lu", (unsigned long)self.sections.count);

    [self sbRefresh];
    SBTrace("viewDidLoad exit");
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self sbRefresh];      // 从子页回来，版本/任务数可能已经变了
}

#pragma mark - 取数据

- (void)sbRefresh {
    SBTrace("sbRefresh start");
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        SBTrace("bg enter");
        NSMutableDictionary *snap = [NSMutableDictionary dictionary];
        @try {
            snap[@"conf"] = SBConfLoad() ?: @{};
            SBTrace("bg conf ok");
            snap[@"pkg"] = SBPackageVersion() ?: @"—";
            SBTrace("bg pkg ok");

            BOOL up = SBHasDaemon();
            snap[@"daemonUp"] = @(up);
            SBTrace("bg ping up=%d", (int)up);
            if (up) {
                NSString *ver = SBDaemonVersion();
                if (ver) snap[@"daemonVer"] = ver;
                NSError *err = nil;
                NSArray *jobs = SBJobsFetch(&err);
                if (jobs) snap[@"jobs"] = jobs;
                else snap[@"jobsErr"] = err.localizedDescription ?: @"读取任务失败";
                SBTrace("bg jobs n=%lu", (unsigned long)jobs.count);
            }
        } @catch (NSException *e) {
            snap[@"fatal"] = [NSString stringWithFormat:@"%@: %@", e.name, e.reason ?: @""];
            SBTrace("bg caught %s", e.reason.UTF8String ?: "?");
        }

        dispatch_async(dispatch_get_main_queue(), ^{
            SBTrace("ui apply enter");
            self.snap = snap;
            @try {
                self.sections = [self sbBuildSections:snap];
                SBTrace("ui build ok n=%lu", (unsigned long)self.sections.count);
            } @catch (NSException *e) {
                self.sections = @[SBSection(@"界面构建失败",
                    [NSString stringWithFormat:@"%@\n%@\n把这段发给我。", e.name, e.reason ?: @""],
                    @[])];
                SBTrace("ui build caught %s", e.reason.UTF8String ?: "?");
            }
            [self.tableView reloadData];
            SBTrace("ui apply done");
        });
    });
}

- (NSArray *)sbBuildSections:(NSDictionary *)snap {
    NSMutableArray *out = [NSMutableArray array];
    NSDictionary *conf = snap[@"conf"] ?: @{};
    NSString *fatal = snap[@"fatal"];

    BOOL daemonUp = [snap[@"daemonUp"] boolValue];
    NSString *daemonVer = snap[@"daemonVer"];
    NSArray *jobs = snap[@"jobs"];
    NSUInteger enabled = 0;
    for (NSDictionary *j in jobs) if ([j[@"enabled"] boolValue]) enabled++;

    if (fatal.length) [out addObject:SBSection(@"初始化异常", fatal, @[])];

    // 状态
    NSString *daemonText = daemonUp
        ? (daemonVer ? [NSString stringWithFormat:@"运行中 · v%@", daemonVer] : @"运行中")
        : @"未运行";
    NSString *jobsText = jobs
        ? [NSString stringWithFormat:@"%lu 个 · %lu 个启用", (unsigned long)jobs.count, (unsigned long)enabled]
        : (snap[@"jobsErr"] ?: @"未读取");
    [out addObject:SBSection(@"状态",
        @"sbd 是独立的常驻进程，SpringBoard 只负责把动作下发过去；它没起时任务不会触发，"
        @"但 Siri 接管本身不受影响。",
        @[SBRow(@"value", @"守护进程", daemonText, nil),
          SBRow(@"value", @"自动化任务", jobsText, nil)])];

    // 接口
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

    [out addObject:SBSection(@"AI 接口",
        @"改完写回 sb.conf，tweak 每 10 秒重读一次，不用重启 SpringBoard。",
        @[SBRow(@"value", @"接入点", (host.length ? host : @"未配置"), nil),
          SBRow(@"value", @"模型", (conf[@"model"] ?: @"未配置"), nil),
          SBRow(@"value", @"密钥", keyText, nil),
          SBRow(@"value", @"max_tokens", (conf[@"max_tokens"] ?: @"—"), nil),
          SBRow(@"nav", @"修改接口配置", nil, @"interface")])];

    // 语音
    NSMutableDictionary *sw = [SBRow(@"switch", @"任务收尾单独播报", nil, @"speak_fresh") mutableCopy];
    NSString *sf = conf[@"speak_fresh"];
    sw[@"on"] = @(sf ? ([sf intValue] != 0) : YES);
    [out addObject:SBSection(@"语音",
        @"关掉后任务完成只上屏、不另起一轮播报（对应 sb.conf 的 speak_fresh=0）。"
        @"音色由 1.8.156 起的自动优选决定，这里不做人工指定。",
        @[sw])];

    // 自动化
    NSString *taskLabel = jobs
        ? [NSString stringWithFormat:@"自动化任务（%lu）", (unsigned long)jobs.count]
        : @"自动化任务";
    [out addObject:SBSection(@"自动化",
        @"任务增删改由 daemon 落盘（jobs.json），界面不直接改文件，避免定时线程读到写了一半的内容。",
        @[SBRow(@"nav", taskLabel, nil, @"tasks")])];

    // 诊断
    [out addObject:SBSection(@"诊断", nil,
        @[SBRow(@"action", @"测试接口连通性", nil, @"ping_ai"),
          SBRow(@"action", @"重载任务定义", nil, @"reload_jobs"),
          SBRow(@"action", @"复制诊断信息", nil, @"diag")])];

    // 关于
    NSMutableArray *about = [NSMutableArray array];
    [about addObject:SBRow(@"value", @"主包版本", (snap[@"pkg"] ?: @"—"), nil)];
    [about addObject:SBRow(@"value", @"守护进程", (daemonVer ?: @"—"), nil)];
    [about addObject:SBRow(@"value", @"数据目录", SBPHome(), nil)];
    if (daemonUp) [about addObject:SBRow(@"action", @"重启 SpringBoard", nil, @"respring")];
    [out addObject:SBSection(@"关于", @"设置界面本身不带逻辑，所有状态都来自 sb.conf 与 sbd。", about)];

    return out;
}

#pragma mark - 表格

- (NSDictionary *)sbRowAtIndexPath:(NSIndexPath *)ip {
    NSDictionary *sec = self.sections[ip.section];
    NSArray *rows = sec[@"rows"];
    if (ip.row >= (NSInteger)rows.count) return nil;
    return rows[ip.row];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tv {
    return self.sections.count;
}

- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)section {
    return [self.sections[section][@"rows"] count];
}

- (NSString *)tableView:(UITableView *)tv titleForHeaderInSection:(NSInteger)section {
    return self.sections[section][@"title"];
}

- (NSString *)tableView:(UITableView *)tv titleForFooterInSection:(NSInteger)section {
    return self.sections[section][@"footer"];
}

- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    static BOOL once = NO;
    if (!once) { once = YES; SBTrace("cellForRow first sec=%ld row=%ld", (long)ip.section, (long)ip.row); }
    NSDictionary *row = [self sbRowAtIndexPath:ip];
    NSString *kind = row[@"kind"];

    if ([kind isEqualToString:@"value"]) {
        static NSString *cid = @"value";
        UITableViewCell *cell = [tv dequeueReusableCellWithIdentifier:cid];
        if (!cell) {
            cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1 reuseIdentifier:cid];
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
            cell.detailTextLabel.textColor = [UIColor secondaryLabelColor];
            cell.detailTextLabel.adjustsFontSizeToFitWidth = YES;
            cell.detailTextLabel.minimumScaleFactor = 0.7;
        }
        cell.textLabel.text = row[@"title"];
        cell.detailTextLabel.text = row[@"value"] ?: @"—";
        cell.imageView.image = SBIconForRow(row[@"title"]);
        return cell;
    }

    static NSString *cid2 = @"basic";
    UITableViewCell *cell = [tv dequeueReusableCellWithIdentifier:cid2];
    if (!cell) cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:cid2];
    cell.accessoryView = nil;
    cell.accessoryType = UITableViewCellAccessoryNone;
    cell.textLabel.textColor = [UIColor labelColor];
    cell.textLabel.text = row[@"title"];
    cell.imageView.image = SBIconForRow(row[@"title"]);

    if ([kind isEqualToString:@"nav"]) {
        cell.textLabel.textColor = [UIColor labelColor];
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    } else if ([kind isEqualToString:@"action"]) {
        cell.textLabel.textColor = [UIColor systemBlueColor];
    } else if ([kind isEqualToString:@"switch"]) {
        UISwitch *sw = [[UISwitch alloc] init];
        sw.on = [row[@"on"] boolValue];
        sw.tag = ip.section * 1000 + ip.row;
        [sw addTarget:self action:@selector(sbSwitchChanged:) forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = sw;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
    }
    return cell;
}

- (NSIndexPath *)tableView:(UITableView *)tv willSelectRowAtIndexPath:(NSIndexPath *)ip {
    NSDictionary *row = [self sbRowAtIndexPath:ip];
    NSString *kind = row[@"kind"];
    if ([kind isEqualToString:@"nav"] || [kind isEqualToString:@"action"]) return ip;
    return nil;
}

- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [tv deselectRowAtIndexPath:ip animated:YES];
    NSDictionary *row = [self sbRowAtIndexPath:ip];
    [self sbHandleAction:row[@"act"]];
}

#pragma mark - 动作

- (void)sbSwitchChanged:(UISwitch *)sw {
    NSIndexPath *ip = [NSIndexPath indexPathForRow:(sw.tag % 1000) inSection:(sw.tag / 1000)];
    NSDictionary *row = [self sbRowAtIndexPath:ip];
    NSString *key = row[@"act"];
    if (!key.length) return;

    NSMutableDictionary *conf = SBConfLoad();
    conf[key] = sw.isOn ? @"1" : @"0";
    NSError *err = nil;
    if (!SBConfSave(conf, &err)) {
        SBPrefAlert(@"保存失败", err.localizedDescription ?: @"写 sb.conf 失败", self);
        sw.on = !sw.isOn;
    }
}

- (void)sbHandleAction:(NSString *)act {
    if (!act.length) return;

    if ([act isEqualToString:@"interface"]) {
        [self.navigationController pushViewController:[[SBInterfaceController alloc] init] animated:YES];
        return;
    }
    if ([act isEqualToString:@"tasks"]) {
        [self.navigationController pushViewController:[[SBTasksListController alloc] init] animated:YES];
        return;
    }
    if ([act isEqualToString:@"ping_ai"])  { [self sbTestInterface];   return; }
    if ([act isEqualToString:@"reload_jobs"]) {
        NSError *err = nil;
        if (SBJobsReload(&err)) SBPrefAlert(@"已重载", @"daemon 重新读了 jobs.json。", self);
        else SBPrefAlert(@"重载失败", err.localizedDescription ?: @"daemon 没响应", self);
        [self sbRefresh];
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
        SBPrefAlert(@"配置不全", @"url 或 model 是空的，先在「修改接口配置」里填上。", self);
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
    UIViewController *from = self;
    [[[NSURLSession sharedSession] dataTaskWithRequest:req
                                     completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        double ms = [[NSDate date] timeIntervalSinceDate:t0] * 1000.0;
        if (err) {
            SBPrefAlert(@"连不上", [NSString stringWithFormat:@"%@（%.0f ms）", err.localizedDescription, ms], from);
            return;
        }
        NSInteger code = [(NSHTTPURLResponse *)resp statusCode];
        NSString *snippet = data.length ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : @"";
        if (snippet.length > 300) snippet = [snippet substringToIndex:300];
        if (code == 200) {
            SBPrefAlert(@"正常", [NSString stringWithFormat:@"HTTP 200 · %.0f ms", ms], from);
        } else {
            SBPrefAlert([NSString stringWithFormat:@"HTTP %ld", (long)code], snippet ?: @"没有返回内容", from);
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
    NSString *keyState = [(conf[@"key"] ?: @"") length] ? @"已设置" : @"未设置";
    [s appendFormat:@"key %@\n", keyState];

    [UIPasteboard generalPasteboard].string = s;
    SBPrefAlert(@"已复制", @"诊断摘要已放进剪贴板，直接粘给我就行。", self);
}

- (void)sbRespring {
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"重启 SpringBoard"
                                                               message:@"会把当前所有 App 退到后台，几秒后回到桌面。"
                                                        preferredStyle:UIAlertControllerStyleAlert];
    [ac addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [ac addAction:[UIAlertAction actionWithTitle:@"重启" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) {
        NSArray *paths = @[@"/var/jb/usr/bin/sbreload", @"/usr/bin/sbreload", @"/usr/bin/killall"];
        for (NSString *p in paths) {
            if (![[NSFileManager defaultManager] isExecutableFileAtPath:p]) continue;
            pid_t pid = fork();
            if (pid == 0) {
                if ([p hasSuffix:@"killall"]) execl(p.UTF8String, "killall", "-9", "SpringBoard", (char *)NULL);
                else execl(p.UTF8String, "sbreload", (char *)NULL);
                _exit(1);
            }
            break;
        }
    }]];
    [self presentViewController:ac animated:YES completion:nil];
}

@end
