//
//  SBTaskEditorController.m —— 任务详情 / 编辑
//
//  字段顺序刻意跟 daemon 的 jobs.json 结构一一对应：
//    name / enabled / trigger{type,at,days|every} / action{type,...} / prompt / maxRuns
//  保存时整条丢给 jobput，由 daemon 原子落盘并清运行态。
//

#import "SBTaskEditorController.h"
#import "SBPrefStore.h"
#include <time.h>

@interface SBTaskEditorController () <UITextFieldDelegate, UITextViewDelegate>
@property (nonatomic, strong) NSMutableDictionary *job;   // 原始（daemon 回的结构）
@property (nonatomic, strong) UIScrollView *scroll;

@property (nonatomic, strong) UITextField *nameField;
@property (nonatomic, strong) UISwitch *enabledSwitch;
@property (nonatomic, strong) UISegmentedControl *triggerSeg;
@property (nonatomic, strong) UITextField *timeField;
@property (nonatomic, strong) UITextField *daysField;
@property (nonatomic, strong) UITextField *everyField;
@property (nonatomic, strong) UISegmentedControl *actionSeg;
@property (nonatomic, strong) UITextView *paramView;
@end

@implementation SBTaskEditorController

- (instancetype)initWithJob:(NSDictionary *)job {
    self = [super initWithNibName:nil bundle:nil];
    if (self) _job = [job mutableCopy] ?: [NSMutableDictionary dictionary];
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = self.job[@"id"] ? @"任务详情" : @"新建任务";
    self.view.backgroundColor = [UIColor systemGroupedBackgroundColor];

    UIScrollView *sv = [[UIScrollView alloc] initWithFrame:self.view.bounds];
    sv.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    sv.alwaysBounceVertical = YES;
    sv.keyboardDismissMode = UIScrollViewKeyboardDismissModeInteractive;
    [self.view addSubview:sv];
    self.scroll = sv;

    CGFloat w = self.view.bounds.size.width;
    CGFloat y = 16;

    // ---- 运行记录（只读） ----
    if (self.job[@"id"]) {
        NSString *info = [NSString stringWithFormat:@"上次：%@ · %@\n下次：%@ · 已运行 %d 次",
                          SBTimeText([self.job[@"lastAt"] longLongValue]),
                          SBStatusText(self.job[@"lastStatus"]),
                          SBTimeText([self.job[@"nextAt"] longLongValue]),
                          [self.job[@"runs"] intValue]];
        UILabel *lab = [self sbLabel:info frame:CGRectMake(16, y, w - 32, 46) font:[UIFont preferredFontForTextStyle:UIFontTextStyleFootnote]];
        lab.textColor = [UIColor secondaryLabelColor];
        lab.numberOfLines = 0;
        y = CGRectGetMaxY(lab.frame) + 14;
    }

    // ---- 名称 ----
    y = [self sbSectionTitle:@"名称" y:y];
    self.nameField = [self sbField:self.job[@"name"] placeholder:@"例如：到公司开空调" y:y];
    [self.nameField becomeFirstResponder];
    y = CGRectGetMaxY(self.nameField.frame) + 16;

    // ---- 启用 ----
    y = [self sbSectionTitle:@"状态" y:y];
    UIView *swBox = [[UIView alloc] initWithFrame:CGRectMake(12, y, w - 24, 48)];
    swBox.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    swBox.backgroundColor = [UIColor secondarySystemGroupedBackgroundColor];
    swBox.layer.cornerRadius = 10;
    UILabel *swLab = [[UILabel alloc] initWithFrame:CGRectMake(12, 0, w - 100, 48)];
    swLab.text = @"启用这个任务";
    swLab.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    [swBox addSubview:swLab];
    self.enabledSwitch = [[UISwitch alloc] initWithFrame:CGRectZero];
    self.enabledSwitch.on = self.job[@"enabled"] ? [self.job[@"enabled"] boolValue] : YES;
    self.enabledSwitch.center = CGPointMake(w - 56, 24);
    [swBox addSubview:self.enabledSwitch];
    [sv addSubview:swBox];
    y = CGRectGetMaxY(swBox.frame) + 16;

    // ---- 触发 ----
    y = [self sbSectionTitle:@"触发方式" y:y];
    self.triggerSeg = [[UISegmentedControl alloc] initWithItems:@[@"每天定时", @"固定间隔"]];
    self.triggerSeg.frame = CGRectMake(12, y, w - 24, 34);
    self.triggerSeg.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    NSDictionary *trig = [self.job[@"trigger"] isKindOfClass:[NSDictionary class]] ? self.job[@"trigger"] : @{};
    self.triggerSeg.selectedSegmentIndex = [trig[@"type"] isEqual:@"interval"] ? 1 : 0;
    [sv addSubview:self.triggerSeg];
    y = CGRectGetMaxY(self.triggerSeg.frame) + 12;

    self.timeField = [self sbField:trig[@"at"] ?: @"08:30" placeholder:@"时间 HH:MM，例如 08:30" y:y];
    self.timeField.keyboardType = UIKeyboardTypeNumbersAndPunctuation;
    y = CGRectGetMaxY(self.timeField.frame) + 8;

    NSArray *days = [trig[@"days"] isKindOfClass:[NSArray class]] ? trig[@"days"] : nil;
    NSString *daysText = nil;
    if (days.count) {
        NSMutableArray *parts = [NSMutableArray array];
        for (id d in days) [parts addObject:[NSString stringWithFormat:@"%d", [d intValue]]];
        daysText = [parts componentsJoinedByString:@","];
    }
    self.daysField = [self sbField:daysText placeholder:@"星期 1-7，留空=每天；如 1-5 或 1,3,5" y:y];
    self.daysField.keyboardType = UIKeyboardTypeNumbersAndPunctuation;
    y = CGRectGetMaxY(self.daysField.frame) + 8;

    self.everyField = [self sbField:trig[@"every"] ? [NSString stringWithFormat:@"%d", [trig[@"every"] intValue]] : @""
                        placeholder:@"间隔秒数（≥30），例如 600 = 每 10 分钟" y:y];
    self.everyField.keyboardType = UIKeyboardTypeNumberPad;
    y = CGRectGetMaxY(self.everyField.frame) + 8;

    UILabel *trigHint = [self sbLabel:@"选了「每天定时」就只填时间和星期；选了「固定间隔」只填秒数。另一个留空即可。"
                                frame:CGRectMake(16, y, w - 32, 34)
                                 font:[UIFont preferredFontForTextStyle:UIFontTextStyleCaption1]];
    trigHint.textColor = [UIColor secondaryLabelColor];
    trigHint.numberOfLines = 0;
    y = CGRectGetMaxY(trigHint.frame) + 16;

    // ---- 动作 ----
    y = [self sbSectionTitle:@"执行动作" y:y];
    self.actionSeg = [[UISegmentedControl alloc] initWithItems:@[@"AI 指令", @"打开 App", @"打开 URL", @"界面动作"]];
    self.actionSeg.frame = CGRectMake(12, y, w - 24, 34);
    self.actionSeg.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    self.actionSeg.selectedSegmentIndex = [self sbActionIndex];
    [sv addSubview:self.actionSeg];
    y = CGRectGetMaxY(self.actionSeg.frame) + 12;

    UILabel *paramLab = [self sbLabel:@"参数（AI 指令写一句话；打开 App 写 bundle id；打开 URL 写链接；界面动作写 do 语句）"
                                frame:CGRectMake(16, y, w - 32, 34)
                                 font:[UIFont preferredFontForTextStyle:UIFontTextStyleCaption1]];
    paramLab.textColor = [UIColor secondaryLabelColor];
    paramLab.numberOfLines = 0;
    y = CGRectGetMaxY(paramLab.frame) + 6;

    self.paramView = [[UITextView alloc] initWithFrame:CGRectMake(12, y, w - 24, 96)];
    self.paramView.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    self.paramView.backgroundColor = [UIColor secondarySystemGroupedBackgroundColor];
    self.paramView.layer.cornerRadius = 10;
    self.paramView.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    self.paramView.text = [self sbParamText];
    self.paramView.delegate = self;
    [sv addSubview:self.paramView];
    y = CGRectGetMaxY(self.paramView.frame) + 20;

    // ---- 按钮 ----
    UIButton *save = [self sbBigButton:@"保存" color:[UIColor systemBlueColor] y:y];
    [save addTarget:self action:@selector(sbSave) forControlEvents:UIControlEventTouchUpInside];
    y = CGRectGetMaxY(save.frame) + 10;

    if (self.job[@"id"]) {
        UIButton *fire = [self sbBigButton:@"立即运行一次" color:[UIColor systemBlueColor] y:y];
        [fire addTarget:self action:@selector(sbFire) forControlEvents:UIControlEventTouchUpInside];
        y = CGRectGetMaxY(fire.frame) + 10;

        UIButton *del = [self sbBigButton:@"删除这个任务" color:[UIColor systemRedColor] y:y];
        [del addTarget:self action:@selector(sbDelete) forControlEvents:UIControlEventTouchUpInside];
        y = CGRectGetMaxY(del.frame) + 10;
    }

    sv.contentSize = CGSizeMake(w, y + 40);
}

- (void)viewWillLayoutSubviews {
    [super viewWillLayoutSubviews];
    // 分段控件和输入框都按屏幕宽度布局，转屏后重新摆一次最省事
    CGFloat w = self.view.bounds.size.width;
    self.triggerSeg.frame = CGRectMake(12, CGRectGetMinY(self.triggerSeg.frame), w - 24, 34);
    self.actionSeg.frame = CGRectMake(12, CGRectGetMinY(self.actionSeg.frame), w - 24, 34);
}

// ---------- 小工具 ----------

- (UILabel *)sbLabel:(NSString *)text frame:(CGRect)frame font:(UIFont *)font {
    UILabel *lab = [[UILabel alloc] initWithFrame:frame];
    lab.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    lab.font = font;
    lab.text = text;
    lab.numberOfLines = 0;
    [self.scroll addSubview:lab];
    return lab;
}

- (CGFloat)sbSectionTitle:(NSString *)text y:(CGFloat)y {
    UILabel *lab = [self sbLabel:text
                           frame:CGRectMake(20, y, self.view.bounds.size.width - 40, 18)
                            font:[UIFont preferredFontForTextStyle:UIFontTextStyleCaption1]];
    lab.textColor = [UIColor secondaryLabelColor];
    return CGRectGetMaxY(lab.frame) + 5;
}

- (UITextField *)sbField:(NSString *)value placeholder:(NSString *)ph y:(CGFloat)y {
    CGFloat w = self.view.bounds.size.width;
    UITextField *tf = [[UITextField alloc] initWithFrame:CGRectMake(12, y, w - 24, 44)];
    tf.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    tf.backgroundColor = [UIColor secondarySystemGroupedBackgroundColor];
    tf.layer.cornerRadius = 10;
    tf.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    tf.text = value ?: @"";
    tf.placeholder = ph;
    tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
    tf.autocorrectionType = UITextAutocorrectionTypeNo;
    tf.clearButtonMode = UITextFieldViewModeWhileEditing;
    tf.returnKeyType = UIReturnKeyDone;
    tf.delegate = self;
    UIView *pad = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 10, 44)];
    tf.leftView = pad;
    tf.leftViewMode = UITextFieldViewModeAlways;
    [self.scroll addSubview:tf];
    return tf;
}

- (UIButton *)sbBigButton:(NSString *)title color:(UIColor *)color y:(CGFloat)y {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    b.frame = CGRectMake(12, y, self.view.bounds.size.width - 24, 46);
    b.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    b.backgroundColor = [UIColor secondarySystemGroupedBackgroundColor];
    b.layer.cornerRadius = 10;
    [b setTitle:title forState:UIControlStateNormal];
    [b setTitleColor:color forState:UIControlStateNormal];
    b.titleLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    [self.scroll addSubview:b];
    return b;
}

- (BOOL)textFieldShouldReturn:(UITextField *)textField {
    [textField resignFirstResponder];
    return YES;
}

// ---------- 现有动作 -> 分段下标 / 参数文本 ----------

- (NSInteger)sbActionIndex {
    NSDictionary *act = [self.job[@"action"] isKindOfClass:[NSDictionary class]] ? self.job[@"action"] : nil;
    NSString *type = act[@"type"];
    if ([type isEqualToString:@"open_app"]) return 1;
    if ([type isEqualToString:@"url"]) return 2;
    if ([type isEqualToString:@"ui"] || [type isEqualToString:@"act"]) return 3;
    return 0;
}

- (NSString *)sbParamText {
    NSDictionary *act = [self.job[@"action"] isKindOfClass:[NSDictionary class]] ? self.job[@"action"] : nil;
    NSString *type = act[@"type"];
    if ([type isEqualToString:@"open_app"]) return act[@"bundle"] ?: @"";
    if ([type isEqualToString:@"url"]) return act[@"url"] ?: @"";
    if ([type isEqualToString:@"ui"] || [type isEqualToString:@"act"]) return act[@"do"] ?: @"";
    if ([self.job[@"prompt"] isKindOfClass:[NSString class]]) return self.job[@"prompt"];
    return act[@"text"] ?: @"";
}

// ---------- 保存 ----------

- (NSArray *)sbParseDays:(NSString *)text {
    NSString *t = [text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (!t.length) return nil;

    NSMutableArray *days = [NSMutableArray array];
    for (NSString *piece in [t componentsSeparatedByString:@","]) {
        NSString *p = [piece stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        NSRange dash = [p rangeOfString:@"-"];
        if (dash.location != NSNotFound) {
            int a = [[p substringToIndex:dash.location] intValue];
            int b = [[p substringFromIndex:dash.location + 1] intValue];
            if (a < 1 || b > 7 || a > b) return nil;
            for (int i = a; i <= b; i++) [days addObject:@(i)];
        } else if (p.length) {
            int v = [p intValue];
            if (v < 1 || v > 7) return nil;
            [days addObject:@(v)];
        }
    }
    return days.count ? days : nil;
}

- (BOOL)sbBuildJob:(NSMutableDictionary *)out error:(NSString **)errText {
    NSString *name = [self.nameField.text stringByTrimmingCharactersInSet:
                      [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (!name.length) { if (errText) *errText = @"名称不能为空。"; return NO; }

    NSString *param = [self.paramView.text stringByTrimmingCharactersInSet:
                       [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (!param.length) { if (errText) *errText = @"参数不能为空。"; return NO; }

    // 触发
    NSMutableDictionary *trigger = [NSMutableDictionary dictionary];
    if (self.triggerSeg.selectedSegmentIndex == 1) {
        int every = [self.everyField.text intValue];
        if (every < 30) { if (errText) *errText = @"间隔至少要 30 秒。"; return NO; }
        trigger[@"type"] = @"interval";
        trigger[@"every"] = @(every);
    } else {
        NSString *at = [self.timeField.text stringByTrimmingCharactersInSet:
                        [NSCharacterSet whitespaceCharacterSet]];
        if (!at.length) at = @"08:30";
        NSArray *hm = [at componentsSeparatedByString:@":"];
        if (hm.count != 2 || [hm[0] intValue] < 0 || [hm[0] intValue] > 23
            || [hm[1] intValue] < 0 || [hm[1] intValue] > 59) {
            if (errText) *errText = @"时间要写成 HH:MM，例如 08:30。";
            return NO;
        }
        trigger[@"type"] = @"daily";
        trigger[@"at"] = [NSString stringWithFormat:@"%02d:%02d", [hm[0] intValue], [hm[1] intValue]];
        NSArray *days = [self sbParseDays:self.daysField.text];
        if (days) trigger[@"days"] = days;
        else if (self.daysField.text.length) {
            if (errText) *errText = @"星期只接受 1-7，可写 1-5 或 1,3,5，留空表示每天。";
            return NO;
        }
    }

    // 动作
    NSDictionary *action = nil;
    switch (self.actionSeg.selectedSegmentIndex) {
        case 1: action = @{@"type": @"open_app", @"bundle": param}; break;
        case 2: action = @{@"type": @"url", @"url": param}; break;
        case 3: action = @{@"type": @"ui", @"do": param}; break;
        default: action = @{@"type": @"prompt", @"text": param}; break;
    }

    NSString *jid = self.job[@"id"];
    if (![jid isKindOfClass:[NSString class]] || !jid.length) {
        jid = [NSString stringWithFormat:@"job_%lld", (long long)time(NULL)];
    }

    out[@"id"] = jid;
    out[@"name"] = name;
    out[@"enabled"] = @(self.enabledSwitch.isOn);
    out[@"trigger"] = trigger;
    out[@"action"] = action;
    if (self.actionSeg.selectedSegmentIndex == 0) out[@"prompt"] = param;
    if (self.job[@"maxRuns"]) out[@"maxRuns"] = self.job[@"maxRuns"];
    return YES;
}

- (void)sbSave {
    NSMutableDictionary *job = [NSMutableDictionary dictionary];
    NSString *errText = nil;
    if (![self sbBuildJob:job error:&errText]) {
        [self sbShow:@"还不能保存" msg:errText ?: @"参数不完整。"];
        return;
    }
    NSError *err = nil;
    if (!SBJobPut(job, &err)) {
        [self sbShow:@"保存失败" msg:err.localizedDescription];
        return;
    }
    [self.navigationController popViewControllerAnimated:YES];
}

- (void)sbFire {
    NSMutableDictionary *job = [NSMutableDictionary dictionary];
    NSString *errText = nil;
    if (![self sbBuildJob:job error:&errText]) {
        [self sbShow:@"还不能运行" msg:errText ?: @"参数不完整。"];
        return;
    }
    NSError *err = nil;
    if (!SBJobPut(job, &err)) {
        [self sbShow:@"保存失败" msg:err.localizedDescription];
        return;
    }
    if (!SBJobFire(job[@"id"], &err)) {
        [self sbShow:@"没触发" msg:err.localizedDescription];
        return;
    }
    [self sbShow:@"已下发" msg:@"任务已经交给 sbd，执行结果在列表的状态里看。"];
}

- (void)sbDelete {
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"删除任务"
                                                               message:self.job[@"name"] ?: @""
                                                        preferredStyle:UIAlertControllerStyleActionSheet];
    [ac addAction:[UIAlertAction actionWithTitle:@"删除" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) {
        NSError *err = nil;
        if (!SBJobDel(self.job[@"id"], &err)) {
            [self sbShow:@"删除失败" msg:err.localizedDescription];
            return;
        }
        [self.navigationController popViewControllerAnimated:YES];
    }]];
    [ac addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    // iPad / 分屏下 actionSheet 必须有锚点，否则会崩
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
