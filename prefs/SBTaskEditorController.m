//
//  SBTaskEditorController.m —— 任务详情 / 编辑
//
//  表单结构对齐视觉稿：
//    名称 / 启用 / 触发（时间滚轮 + 重复，参考闹钟）/ 执行动作（分类）/ 操作
//
//  时间用 UIDatePicker 的 wheels 模式，就是 iOS 闹钟里那套滚轮；
//  重复用独立的星期多选页，对应闹钟的「重复」。
//
#import "SBTaskEditorController.h"
#import "SBPrefStore.h"
#import "SBPrefStyle.h"

#pragma mark - 事件与动作目录

// 事件名 -> 中文。和 SpringBoard 侧采样发出来的名字一一对应，改一侧就得改另一侧。
static NSString *SBEventTitle(NSString *n) {
    static NSDictionary *m = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        m = @{
            @"unlock": @"解锁设备",       @"lock": @"锁定设备",
            @"screen_on": @"屏幕点亮",    @"screen_off": @"屏幕熄灭",
            @"wifi_on": @"连上 Wi-Fi",    @"wifi_off": @"断开 Wi-Fi",
            @"bt_on": @"打开蓝牙",        @"bt_off": @"关闭蓝牙",
            @"charging": @"开始充电",     @"unplug": @"拔掉电源",
            @"battery_low": @"电量低于阈值",
            @"lowpower_on": @"开启低电量模式", @"lowpower_off": @"关闭低电量模式",
            @"headphone_in": @"插入耳机", @"headphone_out": @"拔出耳机",
            @"silent_on": @"静音开关打开", @"silent_off": @"静音开关关闭",
            @"app_enter": @"进入指定 App", @"app_leave": @"离开指定 App",
            @"notif": @"收到 App 通知",
            @"wifi": @"连上 Wi-Fi",       // 旧值兼容
        };
    });
    return m[n] ?: (n.length ? n : @"未选择");
}

// 事件分四组，界面里先选组再选事件，免得一个弹窗二十行
static NSArray *SBEventCatalog(void) {
    return @[
        @{ @"t": @"设备与电源", @"items": @[
            @{ @"n": @"charging", @"t": @"开始充电" },
            @{ @"n": @"unplug", @"t": @"拔掉电源" },
            @{ @"n": @"battery_low", @"t": @"电量低于…" },
            @{ @"n": @"lowpower_on", @"t": @"开启低电量模式" },
            @{ @"n": @"lowpower_off", @"t": @"关闭低电量模式" } ] },
        @{ @"t": @"屏幕与解锁", @"items": @[
            @{ @"n": @"unlock", @"t": @"解锁设备" },
            @{ @"n": @"lock", @"t": @"锁定设备" },
            @{ @"n": @"screen_on", @"t": @"屏幕点亮" },
            @{ @"n": @"screen_off", @"t": @"屏幕熄灭" } ] },
        @{ @"t": @"网络与声音", @"items": @[
            @{ @"n": @"wifi_on", @"t": @"连上 Wi-Fi" },
            @{ @"n": @"wifi_off", @"t": @"断开 Wi-Fi" },
            @{ @"n": @"bt_on", @"t": @"打开蓝牙" },
            @{ @"n": @"bt_off", @"t": @"关闭蓝牙" },
            @{ @"n": @"headphone_in", @"t": @"插入耳机" },
            @{ @"n": @"headphone_out", @"t": @"拔出耳机" },
            @{ @"n": @"silent_on", @"t": @"静音开关打开" },
            @{ @"n": @"silent_off", @"t": @"静音开关关闭" } ] },
        @{ @"t": @"App", @"items": @[
            @{ @"n": @"app_enter", @"t": @"进入指定 App" },
            @{ @"n": @"app_leave", @"t": @"离开指定 App" },
            @{ @"n": @"notif", @"t": @"收到 App 通知" } ] },
    ];
}

// 哪些事件需要 bundle、哪个需要阈值
static BOOL SBEventNeedsApp(NSString *n) {
    return [n isEqualToString:@"app_enter"] || [n isEqualToString:@"app_leave"] || [n isEqualToString:@"notif"];
}
static BOOL SBEventNeedsLevel(NSString *n) { return [n isEqualToString:@"battery_low"]; }

// 动作类型 -> 中文（界面动作已按 SBUiExec 的动词细分）
static NSDictionary *SBActionTitles(void) {
    static NSDictionary *m = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        m = @{
            @"prompt": @"AI 指令",
            @"open_app": @"打开 App",
            @"url": @"打开链接",
            @"shortcut": @"运行快捷指令",
            @"ui_do": @"界面 · 一句话",
            @"ui_tap": @"界面 · 点击文字",
            @"ui_tapxy": @"界面 · 点击坐标",
            @"ui_swipe": @"界面 · 滑动手势",
            @"ui_back": @"界面 · 返回",
            @"ui_home": @"界面 · 回主屏",
            @"ui_act": @"界面 · App 内点选",
            @"ui_search": @"界面 · 搜索",
            @"ui_flow": @"界面 · 多步流程",
            @"ui_run": @"界面 · 运行例程",
            @"ui_shot": @"界面 · 截图",
        };
    });
    return m;
}

static NSString *SBActionTitle(NSString *key) {
    return SBActionTitles()[key] ?: @"AI 指令";
}


#pragma mark - 星期多选页

@interface SBDaysPickController : UITableViewController
@property (nonatomic, strong) NSMutableArray *days;
@property (nonatomic, copy) void (^onDone)(NSArray *days);
@end

@implementation SBDaysPickController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"重复";
    if (!self.days) self.days = [NSMutableArray array];
    self.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone
                                                      target:self
                                                      action:@selector(sbDone)];
}

- (void)sbDone {
    if (self.onDone) self.onDone([self.days copy]);
    [self.navigationController popViewControllerAnimated:YES];
}

- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)section { return 7; }

- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    static NSString *cid = @"day";
    UITableViewCell *cell = [tv dequeueReusableCellWithIdentifier:cid];
    if (!cell) cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:cid];
    NSArray *names = @[@"周一", @"周二", @"周三", @"周四", @"周五", @"周六", @"周日"];
    cell.textLabel.text = names[ip.row];
    cell.accessoryType = [self.days containsObject:@(ip.row + 1)]
        ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
    return cell;
}

- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [tv deselectRowAtIndexPath:ip animated:YES];
    NSNumber *day = @(ip.row + 1);
    if ([self.days containsObject:day]) [self.days removeObject:day];
    else [self.days addObject:day];
    [tv reloadData];
}

@end

#pragma mark - 步骤列表编辑页

// 每行一步，原文形如 "open 设置" / "act 设置 无线局域网"
@interface SBStepsEditorController : UITableViewController
@property (nonatomic, strong) NSMutableArray *steps;
@property (nonatomic, strong) UIBarButtonItem *sortItem;
@property (nonatomic, copy) void (^onDone)(NSArray *steps);
@end

@implementation SBStepsEditorController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"步骤";
    if (!self.steps) self.steps = [NSMutableArray array];

    UIBarButtonItem *done = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone
                                                                         target:self
                                                                         action:@selector(sbDone)];
    self.sortItem = [[UIBarButtonItem alloc] initWithTitle:@"排序"
                                                    style:UIBarButtonItemStylePlain
                                                   target:self
                                                   action:@selector(sbToggleSort)];
    self.navigationItem.rightBarButtonItems = @[done, self.sortItem];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    // 点完成和侧滑返回都走这里，统一把最新步骤带回去
    if (self.isMovingFromParentViewController && self.onDone) {
        self.onDone([self.steps copy]);
    }
}

- (void)sbDone {
    [self.navigationController popViewControllerAnimated:YES];
}

- (void)sbToggleSort {
    BOOL on = !self.tableView.editing;
    [self.tableView setEditing:on animated:YES];
    self.sortItem.title = on ? @"完成" : @"排序";
}

#pragma mark 表格

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tv { return 2; }

- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)section {
    return section == 0 ? (NSInteger)self.steps.count : 1;
}

- (NSString *)tableView:(UITableView *)tv titleForHeaderInSection:(NSInteger)section {
    if (section == 0 && self.steps.count) return @"从上到下依次执行";
    return nil;
}

- (NSString *)tableView:(UITableView *)tv titleForFooterInSection:(NSInteger)section {
    if (section == 1) {
        return @"某一步失败就停，后面的不再执行。点某一行可以改原文，左滑删除，右上「排序」可以拖动调整顺序。";
    }
    return nil;
}

- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    if (ip.section == 1) {
        UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
        cell.textLabel.text = @"添加一步";
        cell.textLabel.textColor = [UIColor systemBlueColor];
        cell.imageView.image = [UIImage systemImageNamed:@"plus.circle.fill"];
        cell.imageView.tintColor = [UIColor systemBlueColor];
        return cell;
    }

    static NSString *cid = @"step";
    UITableViewCell *cell = [tv dequeueReusableCellWithIdentifier:cid];
    if (!cell) cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:cid];
    NSString *s = self.steps[ip.row];
    cell.textLabel.text = [NSString stringWithFormat:@"%ld. %@", (long)(ip.row + 1), s];
    cell.textLabel.font = [UIFont systemFontOfSize:15];
    cell.textLabel.numberOfLines = 2;
    cell.textLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    cell.showsReorderControl = YES;
    return cell;
}

- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [tv deselectRowAtIndexPath:ip animated:YES];
    if (ip.section == 1) { [self sbAddPick]; return; }
    [self sbEditStepAt:ip.row];
}

- (UITableViewCellEditingStyle)tableView:(UITableView *)tv editingStyleForRowAtIndexPath:(NSIndexPath *)ip {
    if (ip.section == 1) return UITableViewCellEditingStyleNone;
    return UITableViewCellEditingStyleDelete;
}

- (void)tableView:(UITableView *)tv commitEditingStyle:(UITableViewCellEditingStyle)style
                                            forRowAtIndexPath:(NSIndexPath *)ip {
    if (style != UITableViewCellEditingStyleDelete) return;
    [self.steps removeObjectAtIndex:ip.row];
    [tv deleteRowsAtIndexPaths:@[ip] withRowAnimation:UITableViewRowAnimationAutomatic];
}

- (BOOL)tableView:(UITableView *)tv canMoveRowAtIndexPath:(NSIndexPath *)ip {
    return ip.section == 0;
}

- (void)tableView:(UITableView *)tv moveRowAtIndexPath:(NSIndexPath *)from toIndexPath:(NSIndexPath *)to {
    NSString *s = self.steps[from.row];
    [self.steps removeObjectAtIndex:from.row];
    [self.steps insertObject:s atIndex:to.row];
    [tv reloadSections:[NSIndexSet indexSetWithIndex:0] withRowAnimation:UITableViewRowAnimationNone];
}

#pragma mark 增改

- (void)sbAddPick {
    __weak typeof(self) weakSelf = self;
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"添加一步"
                                                               message:@"选一个动作"
                                                        preferredStyle:UIAlertControllerStyleActionSheet];
    NSArray *items = @[
        @[@"open",  @"打开 App"],
        @[@"url",   @"打开链接"],
        @[@"tap",   @"点击屏幕上的文字"],
        @[@"act",   @"在某个 App 里点选"],
        @[@"input", @"在某个 App 里输入"],
        @[@"wait",  @"等待若干秒"],
        @[@"say",   @"播报一段话"],
        @[@"do",    @"交给 AI 执行"],
        @[@"raw",   @"手写一步"],
    ];
    for (NSArray *it in items) {
        NSString *kind = it[0];
        [ac addAction:[UIAlertAction actionWithTitle:it[1]
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *a) { [weakSelf sbAskStep:kind]; }]];
    }
    [ac addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    ac.popoverPresentationController.sourceView = self.view;
    ac.popoverPresentationController.sourceRect = CGRectMake(self.view.bounds.size.width / 2,
                                                             self.view.bounds.size.height / 2, 1, 1);
    [self presentViewController:ac animated:YES completion:nil];
}

- (void)sbAskStep:(NSString *)kind {
    NSString *title = nil, *hint = nil;
    NSInteger fields = 1;

    if ([kind isEqualToString:@"open"])       { title = @"打开哪个 App";     hint = @"bundle id，例如 com.tencent.xin"; }
    else if ([kind isEqualToString:@"url"])   { title = @"打开哪个链接";     hint = @"https://… 或 prefs:root=WIFI"; }
    else if ([kind isEqualToString:@"tap"])   { title = @"点击哪段文字";     hint = @"屏幕上出现这个词就点它"; }
    else if ([kind isEqualToString:@"act"])   { title = @"在哪个 App 点选";   hint = @"先填 bundle id，再填要找的文字"; fields = 2; }
    else if ([kind isEqualToString:@"input"]) { title = @"在哪输入什么";     hint = @"先填 bundle id，再填要输入的文字"; fields = 2; }
    else if ([kind isEqualToString:@"wait"])  { title = @"等多少秒";         hint = @"0–120，可以写小数"; }
    else if ([kind isEqualToString:@"say"])   { title = @"播报什么";         hint = @"会直接用系统语音念出来"; }
    else if ([kind isEqualToString:@"do"])    { title = @"让 AI 做什么";      hint = @"例如：打开设置点蓝牙"; }
    else                                      { title = @"手写一步";          hint = @"例如 open 设置 或 act 设置 无线局域网"; }

    UIAlertController *ac = [UIAlertController alertControllerWithTitle:title
                                                               message:hint
                                                        preferredStyle:UIAlertControllerStyleAlert];
    for (NSInteger i = 0; i < fields; i++) {
        NSInteger idx = i;
        [ac addTextFieldWithConfigurationHandler:^(UITextField *tf) {
            tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
            tf.autocorrectionType = UITextAutocorrectionTypeNo;
            if (fields == 2) tf.placeholder = (idx == 0) ? @"com.tencent.xin" : @"要找的文字";
        }];
    }

    __weak typeof(self) weakSelf = self;
    [ac addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [ac addAction:[UIAlertAction actionWithTitle:@"添加" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        NSCharacterSet *ws = [NSCharacterSet whitespaceAndNewlineCharacterSet];
        NSString *v1 = [ac.textFields[0].text stringByTrimmingCharactersInSet:ws] ?: @"";
        NSString *v2 = fields == 2 ? ([ac.textFields[1].text stringByTrimmingCharactersInSet:ws] ?: @"") : @"";
        NSString *line = [weakSelf sbComposeStep:kind arg1:v1 arg2:v2];
        if (!line.length) {
            [weakSelf sbWarn:@"这一步还不完整"];
            return;
        }
        [weakSelf.steps addObject:line];
        [weakSelf.tableView reloadSections:[NSIndexSet indexSetWithIndex:0]
                          withRowAnimation:UITableViewRowAnimationAutomatic];
    }]];
    [self presentViewController:ac animated:YES completion:nil];
}

- (NSString *)sbComposeStep:(NSString *)kind arg1:(NSString *)a1 arg2:(NSString *)a2 {
    if ([kind isEqualToString:@"open"])   return a1.length ? [@"open " stringByAppendingString:a1] : nil;
    if ([kind isEqualToString:@"url"])    return a1.length ? [@"url " stringByAppendingString:a1] : nil;
    if ([kind isEqualToString:@"tap"])    return a1.length ? [@"tap " stringByAppendingString:a1] : nil;
    if ([kind isEqualToString:@"act"])    return (a1.length && a2.length) ? [NSString stringWithFormat:@"act %@ %@", a1, a2] : nil;
    if ([kind isEqualToString:@"input"])  return (a1.length && a2.length) ? [NSString stringWithFormat:@"input %@ %@", a1, a2] : nil;
    if ([kind isEqualToString:@"wait"])   return a1.length ? [@"wait " stringByAppendingString:a1] : nil;
    if ([kind isEqualToString:@"say"])    return a1.length ? [@"say " stringByAppendingString:a1] : nil;
    if ([kind isEqualToString:@"do"])     return a1.length ? [@"do " stringByAppendingString:a1] : nil;
    if ([kind isEqualToString:@"raw"])    return a1.length ? a1 : nil;
    return nil;
}

- (void)sbEditStepAt:(NSInteger)row {
    if (row < 0 || row >= (NSInteger)self.steps.count) return;
    UIAlertController *ac = [UIAlertController
                            alertControllerWithTitle:[NSString stringWithFormat:@"第 %ld 步", (long)(row + 1)]
                                             message:@"直接改这一步的原文，清空就是删掉它"
                                      preferredStyle:UIAlertControllerStyleAlert];
    [ac addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.text = self.steps[row];
        tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
        tf.autocorrectionType = UITextAutocorrectionTypeNo;
    }];
    __weak typeof(self) weakSelf = self;
    [ac addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [ac addAction:[UIAlertAction actionWithTitle:@"保存" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        NSString *t = [ac.textFields.firstObject.text
                       stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (t.length) {
            weakSelf.steps[row] = t;
            [weakSelf.tableView reloadSections:[NSIndexSet indexSetWithIndex:0]
                              withRowAnimation:UITableViewRowAnimationNone];
        } else {
            [weakSelf.steps removeObjectAtIndex:row];
            [weakSelf.tableView reloadSections:[NSIndexSet indexSetWithIndex:0]
                              withRowAnimation:UITableViewRowAnimationAutomatic];
        }
    }]];
    [self presentViewController:ac animated:YES completion:nil];
}

- (void)sbWarn:(NSString *)msg {
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:msg
                                                               message:@"内容没填全。"
                                                        preferredStyle:UIAlertControllerStyleAlert];
    [ac addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:ac animated:YES completion:nil];
}

@end

#pragma mark - 任务编辑

@interface SBTaskEditorController () <UITextFieldDelegate>

@property (nonatomic, strong) NSMutableDictionary *job;
@property (nonatomic, strong) NSString *name;
@property (nonatomic, assign) BOOL enabled;

@property (nonatomic, assign) NSInteger triggerMode;   // 0 每天定时 / 1 固定间隔 / 2 系统事件
@property (nonatomic, strong) NSDate *timeDate;
@property (nonatomic, strong) NSMutableArray *days;    // 1=周一 … 7=周日，空=每天
@property (nonatomic, assign) NSInteger everyMinutes;
@property (nonatomic, strong) NSString *eventName;
@property (nonatomic, assign) NSInteger eventLevel;    // battery_low 的阈值，默认 20
@property (nonatomic, strong) NSString *eventApp;      // app_enter/leave/notif 的 bundle，空=任意

@property (nonatomic, strong) NSString *actionType;    // prompt / open_app / url / shortcut / ui_xxx
@property (nonatomic, strong) NSString *actionParam;
@property (nonatomic, strong) NSString *actionApp;     // 界面动作里可选的限定 App
@property (nonatomic, strong) NSMutableArray *flowSteps;   // ui_flow 的步骤原文

@property (nonatomic, strong) UITextField *nameField;
@property (nonatomic, strong) UIDatePicker *timePicker;

@end

@implementation SBTaskEditorController

- (instancetype)initWithJob:(NSDictionary *)job {
    self = [super initWithStyle:UITableViewStyleGrouped];
    if (self) {
        _job = [job mutableCopy] ?: [NSMutableDictionary dictionary];
        [self sbParse];
    }
    return self;
}

#pragma mark - 解析已有任务

- (void)sbParse {
    self.name = [self.job[@"name"] isKindOfClass:[NSString class]] ? self.job[@"name"] : @"";
    self.enabled = self.job[@"enabled"] ? [self.job[@"enabled"] boolValue] : YES;

    NSDictionary *t = [self.job[@"trigger"] isKindOfClass:[NSDictionary class]]
                    ? self.job[@"trigger"] : @{};
    NSString *tt = [t[@"type"] isKindOfClass:[NSString class]] ? t[@"type"] : @"daily";
    if ([tt isEqualToString:@"interval"]) self.triggerMode = 1;
    else if ([tt isEqualToString:@"event"]) self.triggerMode = 2;
    else self.triggerMode = 0;

    // 时间
    NSString *at = [t[@"at"] isKindOfClass:[NSString class]] ? t[@"at"] : @"08:30";
    NSArray *hm = [at componentsSeparatedByString:@":"];
    NSInteger hh = hm.count == 2 ? [hm[0] integerValue] : 8;
    NSInteger mm = hm.count == 2 ? [hm[1] integerValue] : 30;
    NSCalendar *cal = [NSCalendar currentCalendar];
    NSDateComponents *dc = [cal components:(NSCalendarUnitYear | NSCalendarUnitMonth | NSCalendarUnitDay)
                                  fromDate:[NSDate date]];
    dc.hour = hh; dc.minute = mm; dc.second = 0;
    self.timeDate = [cal dateFromComponents:dc] ?: [NSDate date];

    self.days = [NSMutableArray array];
    for (id d in t[@"days"]) if ([d isKindOfClass:[NSNumber class]]) [self.days addObject:d];

    self.everyMinutes = t[@"every"] ? MAX(1, [t[@"every"] integerValue] / 60) : 10;
    self.eventName = [t[@"name"] isKindOfClass:[NSString class]] ? t[@"name"] : @"unlock";
    self.eventLevel = t[@"level"] ? MAX(1, [t[@"level"] integerValue]) : 20;
    self.eventApp = [t[@"app"] isKindOfClass:[NSString class]] ? t[@"app"] : @"";

    // 动作
    NSDictionary *a = [self.job[@"action"] isKindOfClass:[NSDictionary class]] ? self.job[@"action"] : nil;
    NSString *at2 = a[@"type"];
    if ([at2 isEqualToString:@"open_app"])      { self.actionType = @"open_app"; self.actionParam = a[@"bundle"] ?: @""; }
    else if ([at2 isEqualToString:@"url"])      { self.actionType = @"url"; self.actionParam = a[@"url"] ?: @""; }
    else if ([at2 isEqualToString:@"shortcut"]) { self.actionType = @"shortcut"; self.actionParam = a[@"name"] ?: @""; }
    else if ([at2 isEqualToString:@"ui"] || [at2 isEqualToString:@"act"]) {
        NSString *v = [a[@"verb"] isKindOfClass:[NSString class]] ? a[@"verb"] : @"";
        if (!v.length) {
            self.actionType = @"ui_do";
            self.actionParam = a[@"do"] ?: @"";
        } else if ([v isEqualToString:@"tap"]) {
            self.actionType = @"ui_tap";
            self.actionParam = a[@"text"] ?: @"";
            self.actionApp = a[@"app"] ?: @"";
        } else if ([v isEqualToString:@"tapxy"]) {
            self.actionType = @"ui_tapxy";
            self.actionParam = [NSString stringWithFormat:@"%@,%@", a[@"x"] ?: @0, a[@"y"] ?: @0];
        } else if ([v isEqualToString:@"swipe"]) {
            self.actionType = @"ui_swipe";
            self.actionParam = [NSString stringWithFormat:@"%@,%@,%@,%@",
                                a[@"x"] ?: @0, a[@"y"] ?: @0, a[@"x2"] ?: @0, a[@"y2"] ?: @0];
        } else if ([v isEqualToString:@"act"] || [v isEqualToString:@"search"]) {
            self.actionType = [@"ui_" stringByAppendingString:v];
            self.actionApp = a[@"app"] ?: @"";
            self.actionParam = a[@"text"] ?: @"";
        } else if ([v isEqualToString:@"flow"]) {
            self.actionType = @"ui_flow";
            NSArray *st = [a[@"steps"] isKindOfClass:[NSArray class]] ? a[@"steps"] : @[];
            self.flowSteps = [st mutableCopy] ?: [NSMutableArray array];
            self.actionParam = [st componentsJoinedByString:@"\n"];
        } else if ([v isEqualToString:@"run"]) {
            self.actionType = @"ui_run";
            self.actionParam = a[@"name"] ?: @"";
        } else {
            self.actionType = [@"ui_" stringByAppendingString:v];   // back / home / shot
            self.actionParam = @"";
        }
    }
    else                                        { self.actionType = @"prompt"; self.actionParam = a[@"text"] ?: (self.job[@"prompt"] ?: @""); }

    if (!self.actionType) { self.actionType = @"open_app"; self.actionParam = @""; }
    if ([self.actionType isEqualToString:@"ui_flow"] && !self.flowSteps) self.flowSteps = [NSMutableArray array];
}

#pragma mark - 生命周期

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = self.job[@"id"] ? @"任务详情" : @"新建任务";
    self.tableView.keyboardDismissMode = UIScrollViewKeyboardDismissModeInteractive;
    self.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemSave
                                                      target:self
                                                      action:@selector(sbSave)];
}

#pragma mark - 行数

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tv { return 5; }

- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)section {
    if (section == 0) return 1;                       // 名称
    if (section == 1) return 1;                       // 启用
    if (section == 2) {                               // 触发
        if (self.triggerMode == 0) return 3 + 2;      // 3 个模式行 + 滚轮 + 重复
        if (self.triggerMode == 1) return 3 + 1;      // + 间隔
        return 3 + 1;                                 // + 事件
    }
    if (section == 3) {                               // 动作分类 + 参数 (+ 限定 App)
        if (![self sbActionNeedsParam]) return 1;
        return [self sbActionNeedsApp] ? 3 : 2;
    }
    return self.job[@"id"] ? 2 : 0;                   // 立即运行 / 删除
}

- (NSString *)tableView:(UITableView *)tv titleForHeaderInSection:(NSInteger)section {
    if (section == 0) return @"名称";
    if (section == 1) return @"状态";
    if (section == 2) return @"触发条件";
    if (section == 3) return @"执行动作";
    if (section == 4) return @"操作";
    return nil;
}

- (NSString *)tableView:(UITableView *)tv titleForFooterInSection:(NSInteger)section {
    if (section == 2) {
        return @"时间与重复跟系统闹钟一致：滚轮选时刻，「重复」里选周几，不选就是每天。"
               @"事件由 SpringBoard 统一采样；「收到 App 通知」不填 bundle 就是任意 App。";
    }
    if (section == 3) {
        if ([self.actionType isEqualToString:@"ui_flow"]) {
            return @"多步流程从上到下依次执行，某一步失败就停。点「步骤」进去可以添加、删除和拖动排序。";
        }
        return @"动作由 sbd 下发给 SpringBoard 执行；快捷指令走系统的 shortcuts:// 协议，"
               @"名称要和「快捷指令」App 里的完全一致。";
    }
    if (section == 4 && self.job[@"id"]) {
        return @"删除后任务会从 jobs.json 移除，无法恢复。";
    }
    return nil;
}

#pragma mark - 高度

- (CGFloat)tableView:(UITableView *)tv heightForRowAtIndexPath:(NSIndexPath *)ip {
    if (ip.section == 2 && self.triggerMode == 0 && ip.row == 3) return 216;   // 时间滚轮
    return 44;
}

#pragma mark - 单元格

- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    NSInteger sec = ip.section, row = ip.row;

    if (sec == 0) {
        UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        UITextField *tf = [[UITextField alloc] initWithFrame:CGRectMake(16, 0, tv.bounds.size.width - 32, 44)];
        tf.autoresizingMask = UIViewAutoresizingFlexibleWidth;
        tf.text = self.name;
        tf.placeholder = @"例如：到公司开空调";
        tf.font = [UIFont systemFontOfSize:16];
        tf.returnKeyType = UIReturnKeyDone;
        tf.delegate = self;
        [tf addTarget:self action:@selector(sbNameChanged:) forControlEvents:UIControlEventEditingChanged];
        [cell.contentView addSubview:tf];
        self.nameField = tf;
        return cell;
    }

    if (sec == 1) {
        UITableViewCell *cell = SBCardCell(@"启用这个任务", nil, nil,
                                           SBTileImage(SBTileBlue, @"bolt"), NO);
        UISwitch *sw = [[UISwitch alloc] init];
        sw.on = self.enabled;
        [sw addTarget:self action:@selector(sbEnabledChanged:) forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = sw;
        return cell;
    }

    if (sec == 2) {
        if (row < 3) {
            NSArray *titles = @[@"每天定时", @"固定间隔", @"系统事件"];
            NSArray *subs = @[@"到点执行一次", @"每隔一段时间执行", @"解锁 / 连接 Wi-Fi 时执行"];
            BOOL on = (row == self.triggerMode);
            UITableViewCell *cell = SBCardCell(titles[row], subs[row], nil, nil, NO);
            if (on) {
                cell.accessoryType = UITableViewCellAccessoryCheckmark;
            } else {
                cell.accessoryType = UITableViewCellAccessoryNone;
            }
            return cell;
        }

        if (self.triggerMode == 0 && row == 3) {
            UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
            UIDatePicker *dp = [[UIDatePicker alloc] initWithFrame:CGRectMake(0, 0, tv.bounds.size.width, 216)];
            dp.datePickerMode = UIDatePickerModeTime;
            dp.preferredDatePickerStyle = UIDatePickerStyleWheels;
            dp.minuteInterval = 1;
            dp.locale = [NSLocale localeWithLocaleIdentifier:@"zh_CN"];
            dp.date = self.timeDate;
            [dp addTarget:self action:@selector(sbTimeChanged:) forControlEvents:UIControlEventValueChanged];
            [cell.contentView addSubview:dp];
            self.timePicker = dp;
            return cell;
        }

        if (self.triggerMode == 0 && row == 4) {
            NSString *val = [self sbDaysText];
            return SBCardCell(@"重复", nil, val, SBTileImage(SBTileOrange, @"repeat"), YES);
        }

        if (self.triggerMode == 1) {
            NSString *val = [NSString stringWithFormat:@"每 %ld 分钟", (long)self.everyMinutes];
            return SBCardCell(@"间隔", @"最短 1 分钟", val, SBTileImage(SBTileTeal, @"clock.arrow.circlepath"), YES);
        }

        // 系统事件
        NSString *val = SBEventTitle(self.eventName);
        NSString *sym = @"bolt.fill";
        if ([self.eventName hasPrefix:@"wifi"]) sym = @"wifi";
        else if ([self.eventName hasPrefix:@"bt"]) sym = @"dot.radiowaves.left.and.right";
        else if ([self.eventName hasPrefix:@"lock"] || [self.eventName isEqualToString:@"unlock"]) sym = @"lock.open";
        else if ([self.eventName hasPrefix:@"screen"]) sym = @"display";
        else if ([self.eventName hasPrefix:@"charging"] || [self.eventName isEqualToString:@"unplug"]) sym = @"bolt.fill";
        else if ([self.eventName hasPrefix:@"battery"] || [self.eventName hasPrefix:@"lowpower"]) sym = @"battery.25";
        else if ([self.eventName hasPrefix:@"headphone"]) sym = @"headphones";
        else if ([self.eventName hasPrefix:@"silent"]) sym = @"bell.slash";
        else if ([self.eventName hasPrefix:@"app"]) sym = @"app.badge";
        else if ([self.eventName isEqualToString:@"notif"]) sym = @"bell.badge";
        NSString *sub = nil;
        if (SBEventNeedsLevel(self.eventName))
            sub = [NSString stringWithFormat:@"低于 %ld%%", (long)self.eventLevel];
        else if (SBEventNeedsApp(self.eventName))
            sub = self.eventApp.length ? self.eventApp : @"任意 App";
        return SBCardCell(@"事件", sub, val, SBTileImage(SBTileGreen, sym), YES);
    }

    if (sec == 3) {
        if (row == 0) {
            return SBCardCell(@"动作类型", nil, SBActionTitle(self.actionType),
                              SBTileImage(SBTilePurple, @"square.stack"), YES);
        }
        if (row == 1) {
            if ([self.actionType isEqualToString:@"ui_flow"]) {
                NSString *val = self.flowSteps.count
                    ? [NSString stringWithFormat:@"%ld 步", (long)self.flowSteps.count]
                    : @"未添加";
                return SBCardCell(@"步骤", @"点进去逐条编辑", val,
                                  SBTileImage(SBTileGray, @"list.number"), YES);
            }
            NSString *val = self.actionParam.length ? self.actionParam : @"未填写";
            return SBCardCell([self sbParamTitle], nil, val, SBTileImage(SBTileGray, @"text.cursor"), YES);
        }
        NSString *appVal = self.actionApp.length ? self.actionApp : @"不限";
        return SBCardCell(@"限定 App", nil, appVal, SBTileImage(SBTileBlue, @"app"), YES);
    }

    if (sec == 4) {
        if (row == 0) {
            return SBCardCell(@"立即运行一次", nil, nil, SBTileImage(SBTileBlue, @"play.fill"), YES);
        }
        UITableViewCell *cell = SBCardCell(@"删除这个任务", nil, nil, SBTileImage(SBTileRed, @"trash"), NO);
        cell.textLabel.textColor = [UIColor systemRedColor];
        return cell;
    }

    return [[UITableViewCell alloc] init];
}

#pragma mark - 选中

- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [tv deselectRowAtIndexPath:ip animated:YES];
    [self.view endEditing:YES];

    NSInteger sec = ip.section, row = ip.row;

    if (sec == 2) {
        if (row < 3) {
            self.triggerMode = row;
            [tv reloadSections:[NSIndexSet indexSetWithIndex:2] withRowAnimation:UITableViewRowAnimationFade];
            return;
        }
        if (self.triggerMode == 0 && row == 4) {
            [self sbPickDays];
            return;
        }
        if (self.triggerMode == 1) {
            [self sbAskNumber];
            return;
        }
        if (self.triggerMode == 2) {
            [self sbPickEvent];
            return;
        }
        return;
    }

    if (sec == 3) {
        if (row == 0) { [self sbPickActionType]; return; }
        if (row == 1) {
            if ([self.actionType isEqualToString:@"ui_flow"]) { [self sbEditSteps]; return; }
            [self sbAskParam];
            return;
        }
        [self sbAskActionApp];
        return;
    }

    if (sec == 4) {
        if (row == 0) { [self sbFire]; return; }
        [self sbDelete];
        return;
    }
}

#pragma mark - 交互

- (void)sbNameChanged:(UITextField *)tf { self.name = tf.text ?: @""; }

- (void)sbEnabledChanged:(UISwitch *)sw { self.enabled = sw.isOn; }

- (void)sbTimeChanged:(UIDatePicker *)dp { self.timeDate = dp.date; }

- (BOOL)textFieldShouldReturn:(UITextField *)tf {
    [tf resignFirstResponder];
    return YES;
}

- (NSString *)sbDaysText {
    if (!self.days.count) return @"每天";
    NSArray *names = @[@"一", @"二", @"三", @"四", @"五", @"六", @"日"];
    NSMutableArray *sorted = [[self.days sortedArrayUsingSelector:@selector(compare:)] mutableCopy];
    if (sorted.count == 7) return @"每天";
    if (sorted.count == 5 && [sorted containsObject:@1] && [sorted containsObject:@5]
        && ![sorted containsObject:@6]) return @"工作日";
    if (sorted.count == 2 && [sorted containsObject:@6] && [sorted containsObject:@7]) return @"周末";

    NSMutableArray *parts = [NSMutableArray array];
    for (NSNumber *d in sorted) {
        NSInteger v = d.integerValue;
        if (v >= 1 && v <= 7) [parts addObject:[NSString stringWithFormat:@"周%@", names[v - 1]]];
    }
    return parts.count ? [parts componentsJoinedByString:@"、"] : @"每天";
}

- (void)sbPickDays {
    SBDaysPickController *vc = [[SBDaysPickController alloc] initWithStyle:UITableViewStyleGrouped];
    vc.days = [self.days mutableCopy] ?: [NSMutableArray array];
    __weak typeof(self) weakSelf = self;
    vc.onDone = ^(NSArray *days) {
        weakSelf.days = [days mutableCopy];
        [weakSelf.tableView reloadSections:[NSIndexSet indexSetWithIndex:2]
                         withRowAnimation:UITableViewRowAnimationNone];
    };
    [self.navigationController pushViewController:vc animated:YES];
}

- (void)sbAskNumber {
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"间隔（分钟）"
                                                               message:@"最短 1 分钟"
                                                        preferredStyle:UIAlertControllerStyleAlert];
    [ac addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.keyboardType = UIKeyboardTypeNumberPad;
        tf.text = [NSString stringWithFormat:@"%ld", (long)self.everyMinutes];
    }];
    __weak typeof(self) weakSelf = self;
    [ac addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [ac addAction:[UIAlertAction actionWithTitle:@"确定" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        NSInteger v = [ac.textFields.firstObject.text integerValue];
        weakSelf.everyMinutes = MAX(1, v);
        [weakSelf.tableView reloadSections:[NSIndexSet indexSetWithIndex:2]
                         withRowAnimation:UITableViewRowAnimationNone];
    }]];
    [self presentViewController:ac animated:YES completion:nil];
}

- (void)sbPickEvent {
    __weak typeof(self) weakSelf = self;
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"系统事件"
                                                               message:@"先选分类"
                                                        preferredStyle:UIAlertControllerStyleActionSheet];
    for (NSDictionary *g in SBEventCatalog()) {
        NSDictionary *group = g;
        [ac addAction:[UIAlertAction actionWithTitle:group[@"t"]
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *a) {
            [weakSelf sbPickEventInGroup:group];
        }]];
    }
    [ac addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    ac.popoverPresentationController.sourceView = self.view;
    ac.popoverPresentationController.sourceRect = CGRectMake(self.view.bounds.size.width / 2,
                                                             self.view.bounds.size.height / 2, 1, 1);
    [self presentViewController:ac animated:YES completion:nil];
}

- (void)sbPickEventInGroup:(NSDictionary *)g {
    __weak typeof(self) weakSelf = self;
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:g[@"t"]
                                                               message:nil
                                                        preferredStyle:UIAlertControllerStyleActionSheet];
    for (NSDictionary *it in g[@"items"]) {
        NSString *n = it[@"n"];
        [ac addAction:[UIAlertAction actionWithTitle:it[@"t"]
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *a) {
            weakSelf.eventName = n;
            if (SBEventNeedsLevel(n))      [weakSelf sbAskEventLevel];
            else if (SBEventNeedsApp(n))   [weakSelf sbAskEventApp];
            else                           [weakSelf sbReloadTriggerSection];
        }]];
    }
    [ac addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    ac.popoverPresentationController.sourceView = self.view;
    ac.popoverPresentationController.sourceRect = CGRectMake(self.view.bounds.size.width / 2,
                                                             self.view.bounds.size.height / 2, 1, 1);
    [self presentViewController:ac animated:YES completion:nil];
}

- (void)sbReloadTriggerSection {
    [self.tableView reloadSections:[NSIndexSet indexSetWithIndex:2]
                 withRowAnimation:UITableViewRowAnimationNone];
}

- (void)sbAskEventLevel {
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"电量阈值"
                                                               message:@"电量跌到该值以下时触发（1–100）"
                                                        preferredStyle:UIAlertControllerStyleAlert];
    [ac addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.keyboardType = UIKeyboardTypeNumberPad;
        tf.text = [NSString stringWithFormat:@"%ld", (long)self.eventLevel];
    }];
    __weak typeof(self) weakSelf = self;
    [ac addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [ac addAction:[UIAlertAction actionWithTitle:@"确定" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        NSInteger v = [ac.textFields.firstObject.text integerValue];
        weakSelf.eventLevel = MIN(100, MAX(1, v));
        [weakSelf sbReloadTriggerSection];
    }]];
    [self presentViewController:ac animated:YES completion:nil];
}

- (void)sbAskEventApp {
    BOOL isNotif = [self.eventName isEqualToString:@"notif"];
    UIAlertController *ac = [UIAlertController
                            alertControllerWithTitle:isNotif ? @"哪一个 App 的通知" : @"哪一个 App"
                                             message:isNotif ? @"填 bundle id；留空表示任意 App"
                                                             : @"填 bundle id，例如 com.tencent.xin"
                                      preferredStyle:UIAlertControllerStyleAlert];
    [ac addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.text = self.eventApp;
        tf.placeholder = @"com.tencent.xin";
        tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
        tf.autocorrectionType = UITextAutocorrectionTypeNo;
    }];
    __weak typeof(self) weakSelf = self;
    [ac addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [ac addAction:[UIAlertAction actionWithTitle:@"确定" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        NSString *t = ac.textFields.firstObject.text ?: @"";
        weakSelf.eventApp = [t stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        [weakSelf sbReloadTriggerSection];
    }]];
    [self presentViewController:ac animated:YES completion:nil];
}

- (void)sbPickActionType {
    __weak typeof(self) weakSelf = self;
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"执行动作"
                                                               message:@"先选大类"
                                                        preferredStyle:UIAlertControllerStyleActionSheet];
    for (NSString *k in @[@"prompt", @"open_app", @"url", @"shortcut"]) {
        NSString *key = k;
        [ac addAction:[UIAlertAction actionWithTitle:SBActionTitle(key)
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *a) { [weakSelf sbSetActionType:key]; }]];
    }
    [ac addAction:[UIAlertAction actionWithTitle:@"界面动作…"
                                          style:UIAlertActionStyleDefault
                                        handler:^(UIAlertAction *a) { [weakSelf sbPickUIAction]; }]];
    [ac addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    ac.popoverPresentationController.sourceView = self.view;
    ac.popoverPresentationController.sourceRect = CGRectMake(self.view.bounds.size.width / 2,
                                                             self.view.bounds.size.height / 2, 1, 1);
    [self presentViewController:ac animated:YES completion:nil];
}

- (void)sbPickUIAction {
    __weak typeof(self) weakSelf = self;
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"界面动作"
                                                               message:@"具体做什么"
                                                        preferredStyle:UIAlertControllerStyleActionSheet];
    NSArray *ui = @[@"ui_tap", @"ui_tapxy", @"ui_swipe", @"ui_act", @"ui_search",
                    @"ui_back", @"ui_home", @"ui_flow", @"ui_run", @"ui_shot", @"ui_do"];
    for (NSString *k in ui) {
        NSString *key = k;
        [ac addAction:[UIAlertAction actionWithTitle:SBActionTitle(key)
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *a) { [weakSelf sbSetActionType:key]; }]];
    }
    [ac addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    ac.popoverPresentationController.sourceView = self.view;
    ac.popoverPresentationController.sourceRect = CGRectMake(self.view.bounds.size.width / 2,
                                                             self.view.bounds.size.height / 2, 1, 1);
    [self presentViewController:ac animated:YES completion:nil];
}

- (void)sbSetActionType:(NSString *)key {
    self.actionType = key;
    if (![self sbActionNeedsParam]) self.actionParam = @"";
    if (![self sbActionNeedsApp]) self.actionApp = @"";
    [self.tableView reloadSections:[NSIndexSet indexSetWithIndex:3]
                 withRowAnimation:UITableViewRowAnimationNone];
}

- (BOOL)sbActionNeedsParam {
    return !([self.actionType isEqualToString:@"ui_back"] ||
             [self.actionType isEqualToString:@"ui_home"] ||
             [self.actionType isEqualToString:@"ui_shot"]);
}

- (BOOL)sbActionNeedsApp {
    return ([self.actionType isEqualToString:@"ui_tap"] ||
            [self.actionType isEqualToString:@"ui_act"] ||
            [self.actionType isEqualToString:@"ui_search"]);
}

- (void)sbAskActionApp {
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"限定 App"
                                                               message:@"只在某个 App 里做，留空表示不限"
                                                        preferredStyle:UIAlertControllerStyleAlert];
    [ac addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.text = self.actionApp;
        tf.placeholder = @"com.apple.Preferences";
        tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
        tf.autocorrectionType = UITextAutocorrectionTypeNo;
    }];
    __weak typeof(self) weakSelf = self;
    [ac addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [ac addAction:[UIAlertAction actionWithTitle:@"确定" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        NSString *t = ac.textFields.firstObject.text ?: @"";
        weakSelf.actionApp = [t stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        [weakSelf.tableView reloadSections:[NSIndexSet indexSetWithIndex:3]
                         withRowAnimation:UITableViewRowAnimationNone];
    }]];
    [self presentViewController:ac animated:YES completion:nil];
}

- (NSString *)sbParamTitle {
    if ([self.actionType isEqualToString:@"open_app"]) return @"Bundle ID";
    if ([self.actionType isEqualToString:@"url"]) return @"链接";
    if ([self.actionType isEqualToString:@"shortcut"]) return @"快捷指令名称";
    if ([self.actionType isEqualToString:@"ui_do"]) return @"操作描述";
    if ([self.actionType isEqualToString:@"ui_tap"]) return @"要点击的文字";
    if ([self.actionType isEqualToString:@"ui_tapxy"]) return @"坐标";
    if ([self.actionType isEqualToString:@"ui_swipe"]) return @"起终点";
    if ([self.actionType isEqualToString:@"ui_act"]) return @"要找的文字";
    if ([self.actionType isEqualToString:@"ui_search"]) return @"搜索词";
    if ([self.actionType isEqualToString:@"ui_flow"]) return @"步骤";
    if ([self.actionType isEqualToString:@"ui_run"]) return @"例程名";
    return @"指令内容";
}

- (NSString *)sbParamHint {
    if ([self.actionType isEqualToString:@"open_app"]) return @"例如 com.tencent.xin";
    if ([self.actionType isEqualToString:@"url"]) return @"例如 shortcuts:// 或 https://…";
    if ([self.actionType isEqualToString:@"shortcut"]) return @"要和「快捷指令」里的名字完全一致";
    if ([self.actionType isEqualToString:@"ui_do"]) return @"例如：打开设置，点蓝牙";
    if ([self.actionType isEqualToString:@"ui_tap"]) return @"屏幕上出现这个词就点它";
    if ([self.actionType isEqualToString:@"ui_tapxy"]) return @"x,y，例如 215,466";
    if ([self.actionType isEqualToString:@"ui_swipe"]) return @"x1,y1,x2,y2，例如 215,700,215,300";
    if ([self.actionType isEqualToString:@"ui_act"]) return @"配合「限定 App」定位到具体入口";
    if ([self.actionType isEqualToString:@"ui_search"]) return @"在 App 的搜索框里输入";
    if ([self.actionType isEqualToString:@"ui_flow"]) return @"每行一步，例如：open 设置 / act 设置 无线局域网";
    if ([self.actionType isEqualToString:@"ui_run"]) return @"已经保存过的例程名";
    return @"例如：把今天的天气播报一遍";
}

- (void)sbAskParam {
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:[self sbParamTitle]
                                                               message:[self sbParamHint]
                                                        preferredStyle:UIAlertControllerStyleAlert];
    [ac addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.text = self.actionParam;
        tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
        tf.autocorrectionType = UITextAutocorrectionTypeNo;
    }];
    __weak typeof(self) weakSelf = self;
    [ac addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [ac addAction:[UIAlertAction actionWithTitle:@"确定" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        weakSelf.actionParam = ac.textFields.firstObject.text ?: @"";
        [weakSelf.tableView reloadSections:[NSIndexSet indexSetWithIndex:3]
                         withRowAnimation:UITableViewRowAnimationNone];
    }]];
    [self presentViewController:ac animated:YES completion:nil];
}

- (void)sbEditSteps {
    SBStepsEditorController *vc = [[SBStepsEditorController alloc] initWithStyle:UITableViewStyleGrouped];
    vc.steps = [self.flowSteps mutableCopy] ?: [NSMutableArray array];
    __weak typeof(self) weakSelf = self;
    vc.onDone = ^(NSArray *steps) {
        weakSelf.flowSteps = [steps mutableCopy] ?: [NSMutableArray array];
        weakSelf.actionParam = [steps componentsJoinedByString:@"\n"];
        [weakSelf.tableView reloadSections:[NSIndexSet indexSetWithIndex:3]
                          withRowAnimation:UITableViewRowAnimationNone];
    };
    [self.navigationController pushViewController:vc animated:YES];
}

#pragma mark - 组装与保存

- (NSDictionary *)sbBuildJob:(NSString **)errText {
    NSString *name = [self.name stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (!name.length) { if (errText) *errText = @"名称不能为空。"; return nil; }

    NSString *param = [self.actionParam stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if ([self.actionType isEqualToString:@"ui_flow"]) {
        if (!self.flowSteps.count) {
            if (errText) *errText = @"多步流程至少要有一步。";
            return nil;
        }
    } else if ([self sbActionNeedsParam] && !param.length) {
        if (errText) *errText = @"动作参数不能为空。";
        return nil;
    }

    NSMutableDictionary *trigger = [NSMutableDictionary dictionary];
    if (self.triggerMode == 0) {
        NSDateFormatter *df = [[NSDateFormatter alloc] init];
        df.dateFormat = @"HH:mm";
        trigger[@"type"] = @"daily";
        trigger[@"at"] = [df stringFromDate:self.timeDate ?: [NSDate date]];
        if (self.days.count && self.days.count < 7) {
            trigger[@"days"] = [self.days sortedArrayUsingSelector:@selector(compare:)];
        }
    } else if (self.triggerMode == 1) {
        trigger[@"type"] = @"interval";
        trigger[@"every"] = @(MAX(1, self.everyMinutes) * 60);
    } else {
        trigger[@"type"] = @"event";
        trigger[@"name"] = self.eventName ?: @"unlock";
        if (SBEventNeedsLevel(self.eventName)) trigger[@"level"] = @(MAX(1, self.eventLevel));
        if (SBEventNeedsApp(self.eventName) && self.eventApp.length) trigger[@"app"] = self.eventApp;
    }

    NSMutableDictionary *action = [NSMutableDictionary dictionary];
    if ([self.actionType isEqualToString:@"open_app"]) {
        action[@"type"] = @"open_app";
        action[@"bundle"] = param;
    } else if ([self.actionType isEqualToString:@"url"]) {
        action[@"type"] = @"url";
        action[@"url"] = param;
    } else if ([self.actionType isEqualToString:@"shortcut"]) {
        action[@"type"] = @"shortcut";
        action[@"name"] = param;
    } else if ([self.actionType hasPrefix:@"ui_"]) {
        NSString *verb = [self.actionType substringFromIndex:3];
        action[@"type"] = @"ui";
        if ([verb isEqualToString:@"do"]) {
            action[@"do"] = param;
        } else if ([verb isEqualToString:@"tapxy"]) {
            NSArray *p = [param componentsSeparatedByString:@","];
            if (p.count < 2) { if (errText) *errText = @"坐标要写成 x,y。"; return nil; }
            action[@"verb"] = @"tapxy";
            action[@"x"] = @([p[0] doubleValue]);
            action[@"y"] = @([p[1] doubleValue]);
        } else if ([verb isEqualToString:@"swipe"]) {
            NSArray *p = [param componentsSeparatedByString:@","];
            if (p.count < 4) { if (errText) *errText = @"起终点要写成 x1,y1,x2,y2。"; return nil; }
            action[@"verb"] = @"swipe";
            action[@"x"] = @([p[0] doubleValue]);
            action[@"y"] = @([p[1] doubleValue]);
            action[@"x2"] = @([p[2] doubleValue]);
            action[@"y2"] = @([p[3] doubleValue]);
        } else if ([verb isEqualToString:@"flow"]) {
            NSMutableArray *steps = [NSMutableArray array];
            for (NSString *line in self.flowSteps) {
                NSString *s = [line stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
                if (s.length) [steps addObject:s];
            }
            if (!steps.count) { if (errText) *errText = @"多步流程至少要有一步。"; return nil; }
            action[@"verb"] = @"flow";
            action[@"steps"] = steps;
        } else if ([verb isEqualToString:@"run"]) {
            action[@"verb"] = @"run";
            action[@"name"] = param;
        } else {
            action[@"verb"] = verb;
            if ([verb isEqualToString:@"tap"] || [verb isEqualToString:@"act"] || [verb isEqualToString:@"search"]) {
                if (param.length) action[@"text"] = param;
                if (self.actionApp.length) action[@"app"] = self.actionApp;
            }
        }
    } else {
        action[@"type"] = @"prompt";
        action[@"text"] = param;
    }

    NSMutableDictionary *out = [NSMutableDictionary dictionary];
    NSString *jid = self.job[@"id"];
    if (![jid isKindOfClass:[NSString class]] || !jid.length) {
        jid = [NSString stringWithFormat:@"job_%lld", (long long)[[NSDate date] timeIntervalSince1970]];
    }
    out[@"id"] = jid;
    out[@"name"] = name;
    out[@"enabled"] = @(self.enabled);
    out[@"trigger"] = trigger;
    out[@"action"] = action;
    if ([self.actionType isEqualToString:@"prompt"]) out[@"prompt"] = param;
    if (self.job[@"maxRuns"]) out[@"maxRuns"] = self.job[@"maxRuns"];
    return out;
}

- (void)sbSave {
    NSString *errText = nil;
    NSDictionary *job = [self sbBuildJob:&errText];
    if (!job) { [self sbShow:@"还不能保存" msg:errText ?: @"参数不完整。"]; return; }

    NSError *err = nil;
    if (!SBJobPut(job, &err)) { [self sbShow:@"保存失败" msg:err.localizedDescription]; return; }

    self.job = [job mutableCopy];
    [self sbShow:@"已保存" msg:@"任务已经交给 sbd，到点会自动执行。"];
    [self.tableView reloadData];
}

- (void)sbFire {
    NSString *errText = nil;
    NSDictionary *job = [self sbBuildJob:&errText];
    if (!job) { [self sbShow:@"还不能运行" msg:errText ?: @"参数不完整。"]; return; }

    NSError *err = nil;
    if (!SBJobPut(job, &err)) { [self sbShow:@"保存失败" msg:err.localizedDescription]; return; }
    if (!SBJobFire(job[@"id"], &err)) { [self sbShow:@"没触发" msg:err.localizedDescription]; return; }
    [self sbShow:@"已下发" msg:@"执行结果看列表里的状态。"];
}

- (void)sbDelete {
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"删除任务"
                                                               message:self.name.length ? self.name : @""
                                                        preferredStyle:UIAlertControllerStyleActionSheet];
    __weak typeof(self) weakSelf = self;
    [ac addAction:[UIAlertAction actionWithTitle:@"删除" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) {
        NSError *err = nil;
        if (!SBJobDel(weakSelf.job[@"id"], &err)) {
            [weakSelf sbShow:@"删除失败" msg:err.localizedDescription];
            return;
        }
        [weakSelf.navigationController popViewControllerAnimated:YES];
    }]];
    [ac addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    ac.popoverPresentationController.sourceView = self.view;
    ac.popoverPresentationController.sourceRect = CGRectMake(self.view.bounds.size.width / 2,
                                                             self.view.bounds.size.height / 2, 1, 1);
    [self presentViewController:ac animated:YES completion:nil];
}

- (void)sbShow:(NSString *)title msg:(NSString *)msg {
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:title
                                                               message:msg
                                                        preferredStyle:UIAlertControllerStyleAlert];
    [ac addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:ac animated:YES completion:nil];
}

@end
