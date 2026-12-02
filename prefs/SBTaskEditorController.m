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

@property (nonatomic, strong) NSString *actionType;    // prompt / open_app / url / shortcut / ui
@property (nonatomic, strong) NSString *actionParam;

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

    // 动作
    NSDictionary *a = [self.job[@"action"] isKindOfClass:[NSDictionary class]] ? self.job[@"action"] : nil;
    NSString *at2 = a[@"type"];
    if ([at2 isEqualToString:@"open_app"])      { self.actionType = @"open_app"; self.actionParam = a[@"bundle"] ?: @""; }
    else if ([at2 isEqualToString:@"url"])      { self.actionType = @"url"; self.actionParam = a[@"url"] ?: @""; }
    else if ([at2 isEqualToString:@"shortcut"]) { self.actionType = @"shortcut"; self.actionParam = a[@"name"] ?: @""; }
    else if ([at2 isEqualToString:@"ui"] || [at2 isEqualToString:@"act"])
                                                { self.actionType = @"ui"; self.actionParam = a[@"do"] ?: @""; }
    else                                        { self.actionType = @"prompt"; self.actionParam = a[@"text"] ?: (self.job[@"prompt"] ?: @""); }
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
    if (section == 3) return 2;                       // 动作分类 + 参数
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
        return @"时间与重复跟系统闹钟一致：滚轮选时刻，「重复」里选周几，不选就是每天。";
    }
    if (section == 3) {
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
        NSString *val = [self.eventName isEqualToString:@"wifi"] ? @"连接 Wi-Fi" : @"解锁设备";
        return SBCardCell(@"事件", nil, val, SBTileImage(SBTileGreen, @"wifi"), YES);
    }

    if (sec == 3) {
        if (row == 0) {
            NSArray *names = @[@"AI 指令", @"打开 App", @"打开链接", @"运行快捷指令", @"界面动作"];
            NSArray *keys = @[@"prompt", @"open_app", @"url", @"shortcut", @"ui"];
            NSUInteger idx = [keys indexOfObject:self.actionType];
            NSString *shown = idx == NSNotFound ? @"AI 指令" : names[idx];
            return SBCardCell(@"动作类型", nil, shown, SBTileImage(SBTilePurple, @"square.stack"), YES);
        }
        NSString *val = self.actionParam.length ? self.actionParam : @"未填写";
        return SBCardCell([self sbParamTitle], nil, val, SBTileImage(SBTileGray, @"text.cursor"), YES);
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
        [self sbAskParam];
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
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"系统事件"
                                                               message:nil
                                                        preferredStyle:UIAlertControllerStyleActionSheet];
    __weak typeof(self) weakSelf = self;
    [ac addAction:[UIAlertAction actionWithTitle:@"解锁设备" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        weakSelf.eventName = @"unlock";
        [weakSelf.tableView reloadSections:[NSIndexSet indexSetWithIndex:2]
                         withRowAnimation:UITableViewRowAnimationNone];
    }]];
    [ac addAction:[UIAlertAction actionWithTitle:@"连接 Wi-Fi" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        weakSelf.eventName = @"wifi";
        [weakSelf.tableView reloadSections:[NSIndexSet indexSetWithIndex:2]
                         withRowAnimation:UITableViewRowAnimationNone];
    }]];
    [ac addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    ac.popoverPresentationController.sourceView = self.view;
    ac.popoverPresentationController.sourceRect = CGRectMake(self.view.bounds.size.width / 2,
                                                             self.view.bounds.size.height / 2, 1, 1);
    [self presentViewController:ac animated:YES completion:nil];
}

- (void)sbPickActionType {
    NSArray *names = @[@"AI 指令", @"打开 App", @"打开链接", @"运行快捷指令", @"界面动作"];
    NSArray *keys = @[@"prompt", @"open_app", @"url", @"shortcut", @"ui"];

    UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"执行动作"
                                                               message:nil
                                                        preferredStyle:UIAlertControllerStyleActionSheet];
    __weak typeof(self) weakSelf = self;
    for (NSUInteger i = 0; i < names.count; i++) {
        NSString *key = keys[i];
        [ac addAction:[UIAlertAction actionWithTitle:names[i] style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
            weakSelf.actionType = key;
            if (!weakSelf.actionParam.length) weakSelf.actionParam = @"";
            [weakSelf.tableView reloadSections:[NSIndexSet indexSetWithIndex:3]
                             withRowAnimation:UITableViewRowAnimationNone];
        }]];
    }
    [ac addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    ac.popoverPresentationController.sourceView = self.view;
    ac.popoverPresentationController.sourceRect = CGRectMake(self.view.bounds.size.width / 2,
                                                             self.view.bounds.size.height / 2, 1, 1);
    [self presentViewController:ac animated:YES completion:nil];
}

- (NSString *)sbParamTitle {
    if ([self.actionType isEqualToString:@"open_app"]) return @"Bundle ID";
    if ([self.actionType isEqualToString:@"url"]) return @"链接";
    if ([self.actionType isEqualToString:@"shortcut"]) return @"快捷指令名称";
    if ([self.actionType isEqualToString:@"ui"]) return @"操作描述";
    return @"指令内容";
}

- (NSString *)sbParamHint {
    if ([self.actionType isEqualToString:@"open_app"]) return @"例如 com.tencent.xin";
    if ([self.actionType isEqualToString:@"url"]) return @"例如 shortcuts:// 或 https://…";
    if ([self.actionType isEqualToString:@"shortcut"]) return @"要和「快捷指令」里的名字完全一致";
    if ([self.actionType isEqualToString:@"ui"]) return @"例如：打开设置，点蓝牙";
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

#pragma mark - 组装与保存

- (NSDictionary *)sbBuildJob:(NSString **)errText {
    NSString *name = [self.name stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (!name.length) { if (errText) *errText = @"名称不能为空。"; return nil; }

    NSString *param = [self.actionParam stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (!param.length) { if (errText) *errText = @"动作参数不能为空。"; return nil; }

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
    } else if ([self.actionType isEqualToString:@"ui"]) {
        action[@"type"] = @"ui";
        action[@"do"] = param;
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
