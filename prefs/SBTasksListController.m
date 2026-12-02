//
//  SBTasksListController.m —— 自动化任务列表（纯 UIKit 表格）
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

#pragma mark - 表格

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tv {
    return self.loaded ? 2 : 1;
}

- (NSString *)tableView:(UITableView *)tv titleForHeaderInSection:(NSInteger)section {
    if (!self.loaded) return @"连不上 daemon";
    if (section == 0) {
        return self.onJobs.count
            ? [NSString stringWithFormat:@"运行中（%lu）", (unsigned long)self.onJobs.count] : nil;
    }
    return self.offJobs.count
        ? [NSString stringWithFormat:@"已停用（%lu）", (unsigned long)self.offJobs.count] : nil;
}

- (NSString *)tableView:(UITableView *)tv titleForFooterInSection:(NSInteger)section {
    if (!self.loaded) {
        return [NSString stringWithFormat:@"%@\n任务列表由 sbd 提供。先去主页面确认「守护进程」是运行中；"
                                          @"sbd 没起时任务不会触发，但已经配好的任务不会丢。",
                                          self.loadError ?: @"未知错误"];
    }
    if (section == 1 && !self.onJobs.count && !self.offJobs.count) {
        return @"还没有任务。点右上角「＋」新建。任务由 sbd 定时触发，不依赖 App 在前台。";
    }
    return nil;
}

- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)section {
    if (!self.loaded) return 0;
    return [self sbSectionJobs:section].count;
}

- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    static NSString *cid = @"task";
    UITableViewCell *cell = [tv dequeueReusableCellWithIdentifier:cid];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:cid];
    }

    NSDictionary *job = [self sbSectionJobs:ip.section][ip.row];
    NSString *name = [job[@"name"] isKindOfClass:[NSString class]] && [job[@"name"] length]
                   ? job[@"name"] : @"（未命名任务）";
    NSString *status = SBStatusText(job[@"lastStatus"]);
    long long nextAt = [job[@"nextAt"] longLongValue];
    NSString *next = nextAt > 0 ? [NSString stringWithFormat:@"下次 %@", SBTimeText(nextAt)] : @"未排期";

    cell.textLabel.text = name;
    cell.detailTextLabel.text = [NSString stringWithFormat:@"%@  ·  %@  ·  %@",
                                 SBTriggerSummary(job), next, status ?: @"—"];
    cell.detailTextLabel.textColor = [UIColor secondaryLabelColor];
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    return cell;
}

- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [tv deselectRowAtIndexPath:ip animated:YES];
    NSArray *jobs = [self sbSectionJobs:ip.section];
    if (ip.row >= (NSInteger)jobs.count) return;
    SBTaskEditorController *vc = [[SBTaskEditorController alloc] initWithJob:jobs[ip.row]];
    [self.navigationController pushViewController:vc animated:YES];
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
