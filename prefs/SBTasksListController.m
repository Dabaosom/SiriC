//
//  SBTasksListController.m —— 自动化任务列表
//
//  数据全部来自 daemon 的 jobs 应答（定义 + 运行态合并），不读本地文件。
//  改成按钮行而不是预览稿里的开关行：Preferences 的自定义 cell 在不同 iOS 上
//  初始化签名不一致，开关放进详情页，列表这一层只用最稳的 group/value/button 三种 cell。
//

#import "SBTasksListController.h"
#import "SBPrefStore.h"
#import "SBTaskEditorController.h"

static void SBTAlert(NSString *title, NSString *msg, UIViewController *from) {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIAlertController *ac = [UIAlertController alertControllerWithTitle:title
                                                                   message:msg
                                                            preferredStyle:UIAlertControllerStyleAlert];
        [ac addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
        [from presentViewController:ac animated:YES completion:nil];
    });
}

@interface SBTasksListController ()
@property (nonatomic, strong) NSArray *jobs;
@property (nonatomic, strong) NSString *loadError;
@end

@implementation SBTasksListController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"自动化";
    self.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemAdd
                                                      target:self
                                                      action:@selector(sbAddTask)];
    [self sbReload];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self sbReload];
}

- (void)sbReload {
    NSError *err = nil;
    NSArray *jobs = SBJobsFetch(&err);
    self.jobs = jobs;
    self.loadError = jobs ? nil : (err.localizedDescription ?: @"读不到任务列表");
    [self setSpecifiers:[self sbBuildSpecifiers]];
    [self reloadSpecifiers];
}

- (PSSpecifier *)sbGroup:(NSString *)title footer:(NSString *)footer {
    PSSpecifier *g = [PSSpecifier groupSpecifierWithName:title];
    if (footer.length) [g setProperty:footer forKey:@"footerText"];
    return g;
}

- (PSSpecifier *)sbTaskRow:(NSDictionary *)job {
    NSString *name = [job[@"name"] isKindOfClass:[NSString class]] && [job[@"name"] length]
                   ? job[@"name"] : @"（未命名任务）";
    NSString *status = SBStatusText(job[@"lastStatus"]);
    NSString *next = SBTimeText([job[@"nextAt"] longLongValue]);
    NSString *label = [NSString stringWithFormat:@"%@  ·  %@  ·  %@", name, SBTriggerSummary(job), status];

    PSSpecifier *s = [PSSpecifier preferenceSpecifierNamed:label
                                                    target:self
                                                       set:nil
                                                       get:nil
                                                    detail:nil
                                                      cell:SB_CELL_TYPE(SBCellButton)
                                                      edit:nil];
    [s setProperty:job forKey:@"sbJob"];
    [s setProperty:(next.length ? next : @"—") forKey:@"sbNext"];
    [s setButtonAction:@selector(sbOpenTask:)];
    return s;
}

- (NSMutableArray *)sbBuildSpecifiers {
    NSMutableArray *out = [NSMutableArray array];

    if (!self.jobs) {
        [out addObject:[self sbGroup:@"连不上 daemon" footer:
            @"任务列表由 sbd 提供。先去主页面确认「守护进程」是运行中；"
            @"sbd 没起来时任务不会触发，但已经配好的任务不会丢。"]];
        PSSpecifier *hint = [PSSpecifier preferenceSpecifierNamed:self.loadError ?: @"未知错误"
                                                           target:self
                                                              set:nil
                                                              get:@selector(sbEmpty:)
                                                           detail:nil
                                                             cell:SB_CELL_TYPE(SBCellValue)
                                                             edit:nil];
        [hint setProperty:self.loadError ?: @"未知错误" forKey:@"sbValue"];
        [out addObject:hint];
        return out;
    }

    NSMutableArray *on = [NSMutableArray array];
    NSMutableArray *off = [NSMutableArray array];
    for (NSDictionary *j in self.jobs) {
        if ([j[@"enabled"] boolValue]) [on addObject:j];
        else [off addObject:j];
    }

    if (on.count) {
        [out addObject:[self sbGroup:[NSString stringWithFormat:@"运行中（%lu）", (unsigned long)on.count] footer:nil]];
        for (NSDictionary *j in on) [out addObject:[self sbTaskRow:j]];
    }
    if (off.count) {
        [out addObject:[self sbGroup:[NSString stringWithFormat:@"已停用（%lu）", (unsigned long)off.count] footer:nil]];
        for (NSDictionary *j in off) [out addObject:[self sbTaskRow:j]];
    }
    if (!self.jobs.count) {
        [out addObject:[self sbGroup:@"还没有任务" footer:
            @"点右上角「＋」新建。任务由 sbd 定时触发，不依赖 App 在前台。"]];
    }

    [out addObject:[self sbGroup:@"说明" footer:
        @"每行显示：名称 · 触发规则 · 上次结果，进入详情可以改规则、立即跑一次或删除。"
        @"任务只在 sbd 运行期间触发，SpringBoard 重启不影响定时。"]];
    return out;
}

- (id)sbEmpty:(PSSpecifier *)spec {
    return [spec propertyForKey:@"sbValue"] ?: @"";
}

- (void)sbAddTask {
    if (!self.jobs) {
        SBTAlert(@"先让 daemon 起来", @"连不上 sbd，新建的任务没有地方落盘。", self);
        return;
    }
    SBTaskEditorController *vc = [[SBTaskEditorController alloc] initWithJob:nil];
    [self.navigationController pushViewController:vc animated:YES];
}

- (void)sbOpenTask:(PSSpecifier *)spec {
    NSDictionary *job = [spec propertyForKey:@"sbJob"];
    if (![job isKindOfClass:[NSDictionary class]]) return;
    SBTaskEditorController *vc = [[SBTaskEditorController alloc] initWithJob:job];
    [self.navigationController pushViewController:vc animated:YES];
}

@end
