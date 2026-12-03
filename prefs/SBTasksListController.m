//
//  SBTasksListController.m —— 自动化任务列表
//
//  按视觉稿：运行中 / 已停用 两个分组，每行左侧彩色圆角图标，
//  右侧状态徽标，副标题写触发方式 + 下次时间。
//  左滑即删（走 daemon 的 jobdel），详情页里也有删除按钮。
//

#import "SBTasksListController.h"
#import "SBPrefStore.h"
#import "SBPrefStyle.h"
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
@property (nonatomic, strong) NSArray *onJobs;
@property (nonatomic, strong) NSArray *offJobs;
@property (nonatomic, strong) NSString *loadError;
@property (nonatomic, assign) BOOL loaded;
@end

@implementation SBTasksListController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"自动化";
    self.tableView.tableFooterView = [[UIView alloc] init];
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
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSError *err = nil;
        NSArray *jobs = SBJobsFetch(&err);
        NSString *errText = jobs ? nil : (err.localizedDescription ?: @"读不到任务列表");

        NSMutableArray *on = [NSMutableArray array], *off = [NSMutableArray array];
        for (NSDictionary *j in jobs) {
            if ([j[@"enabled"] boolValue]) [on addObject:j];
            else [off addObject:j];
        }

        dispatch_async(dispatch_get_main_queue(), ^{
            self.onJobs = on;
            self.offJobs = off;
            self.loadError = errText;
            self.loaded = (jobs != nil);
            [self.tableView reloadData];
        });
    });
}

- (NSArray *)sbSectionJobs:(NSInteger)section {
    if (!self.loaded) return @[];
    if (section == 0) return self.onJobs;
    if (section == 1) return self.offJobs;
    return @[];
}

// 按触发类型给图标配色，跟视觉稿一致：时间=橙、事件=绿、语音/AI=紫
- (UIImage *)sbIconForJob:(NSDictionary *)job {
    NSString *type = job[@"trigger"][@"type"];
    if ([type isEqualToString:@"event"]) return SBTileImage(SBTileGreen, @"wifi");
    if ([type isEqualToString:@"interval"]) return SBTileImage(SBTileTeal, @"clock.arrow.circlepath");
    if ([type isEqualToString:@"daily"]) return SBTileImage(SBTileOrange, @"clock");
    return SBTileImage(SBTilePurple, @"bubble.left");
}

#pragma mark - 表格

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tv {
    if (!self.loaded) return 1;
    if (!self.onJobs.count && !self.offJobs.count) return 1;
    return 2;
}

- (NSString *)tableView:(UITableView *)tv titleForHeaderInSection:(NSInteger)section {
    if (!self.loaded) return @"连不上 daemon";
    if (!self.onJobs.count && !self.offJobs.count) return nil;
    if (section == 0) {
        return self.onJobs.count
            ? [NSString stringWithFormat:@"运行中 · %lu", (unsigned long)self.onJobs.count] : nil;
    }
    return self.offJobs.count
        ? [NSString stringWithFormat:@"已停用 · %lu", (unsigned long)self.offJobs.count] : nil;
}

- (NSString *)tableView:(UITableView *)tv titleForFooterInSection:(NSInteger)section {
    if (!self.loaded) {
        return [NSString stringWithFormat:@"%@\n任务由 sbd 提供。先回主页面确认「守护进程」是运行中。",
                                          self.loadError ?: @"未知错误"];
    }
    if (!self.onJobs.count && !self.offJobs.count) {
        return @"还没有任务。点右上角「＋」新建；左滑任务可直接删除。";
    }
    return nil;
}

- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)section {
    if (!self.loaded) return 0;
    return [self sbSectionJobs:section].count;
}

- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    NSArray *jobs = [self sbSectionJobs:ip.section];
    if (ip.row >= (NSInteger)jobs.count) return [[UITableViewCell alloc] init];
    NSDictionary *job = jobs[ip.row];

    NSString *name = [job[@"name"] isKindOfClass:[NSString class]] && [job[@"name"] length]
                   ? job[@"name"] : @"（未命名任务）";
    long long nextAt = [job[@"nextAt"] longLongValue];
    NSString *status = SBStatusText(job[@"lastStatus"]);

    NSMutableArray *parts = [NSMutableArray array];
    [parts addObject:SBTriggerSummary(job)];

    // 多步任务在列表里直接标出步数，一眼能区分
    NSDictionary *act = [job[@"action"] isKindOfClass:[NSDictionary class]] ? job[@"action"] : nil;
    if ([act[@"verb"] isEqualToString:@"flow"] && [act[@"steps"] isKindOfClass:[NSArray class]]) {
        NSUInteger n = [act[@"steps"] count];
        [parts addObject:n ? [NSString stringWithFormat:@"多步 %lu", (unsigned long)n] : @"多步未配置"];
    }

    if (nextAt > 0) [parts addObject:[NSString stringWithFormat:@"下次 %@", SBTimeText(nextAt)]];
    if (status.length) [parts addObject:status];
    NSString *sub = [parts componentsJoinedByString:@" · "];

    UITableViewCell *cell = SBCardCell(name, sub, nil, [self sbIconForJob:job], YES);

    BOOL enabled = [job[@"enabled"] boolValue];
    if (enabled) {
        cell.accessoryView = SBBadgeLabel(@"运行中",
                                          [UIColor colorWithRed:0.188 green:0.816 blue:0.345 alpha:0.16],
                                          [UIColor colorWithRed:0.298 green:0.878 blue:0.478 alpha:1]);
    } else {
        cell.accessoryView = SBBadgeLabel(@"已停用",
                                          [UIColor colorWithWhite:0.92 alpha:0.12],
                                          [UIColor secondaryLabelColor]);
    }
    return cell;
}

- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [tv deselectRowAtIndexPath:ip animated:YES];
    NSArray *jobs = [self sbSectionJobs:ip.section];
    if (ip.row >= (NSInteger)jobs.count) return;
    SBTaskEditorController *vc = [[SBTaskEditorController alloc] initWithJob:jobs[ip.row]];
    [self.navigationController pushViewController:vc animated:YES];
}

// 左滑删除
- (UISwipeActionsConfiguration *)tableView:(UITableView *)tv
    trailingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)ip {
    NSArray *jobs = [self sbSectionJobs:ip.section];
    if (ip.row >= (NSInteger)jobs.count) return nil;
    NSDictionary *job = jobs[ip.row];
    NSString *jid = job[@"id"];
    NSString *name = job[@"name"] ?: @"这个任务";

    UIContextualAction *del =
        [UIContextualAction contextualActionWithStyle:UIContextualActionStyleDestructive
                                                title:@"删除"
                                              handler:^(UIContextualAction *a, UIView *v, void (^done)(BOOL)) {
        NSError *err = nil;
        BOOL ok = SBJobDel(jid, &err);
        done(ok);
        if (ok) {
            [self sbReload];
        } else {
            SBTAlert(@"删除失败", err.localizedDescription ?: @"daemon 没回应", self);
        }
    }];
    del.backgroundColor = [UIColor systemRedColor];

    UISwipeActionsConfiguration *cfg = [UISwipeActionsConfiguration configurationWithActions:@[del]];
    cfg.performsFirstActionWithFullSwipe = NO;   // 避免误删
    return cfg;
}

#pragma mark - 新建

- (void)sbAddTask {
    if (!self.loaded) {
        SBTAlert(@"先让 daemon 起来", @"连不上 sbd，新建的任务没有地方落盘。", self);
        return;
    }
    SBTaskEditorController *vc = [[SBTaskEditorController alloc] initWithJob:nil];
    [self.navigationController pushViewController:vc animated:YES];
}

@end
