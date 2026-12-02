//
//  SBPrefStore.h —— 设置界面的唯一数据出入口
//
//  两个真实数据源，界面只通过这里读写，不自己拼路径：
//    1) /var/mobile/Library/SiriBridge/sb.conf     行式 key=value，tweak 每 10 秒重读
//    2) /var/mobile/Library/SiriBridge/sbd.sock    daemon 的 unix socket，一行一个 JSON
//
//  为什么任务不走文件：SBDJobs.m 的注释写得很清楚 —— tick 线程每 0.5 秒读内存里的
//  gDefs，外部直接改 jobs.json 会出现读到半截、运行态（runs/nextAt）对不上的问题。
//  所以界面的增删改一律走 daemon 的 jobput / jobdel / jobon / joboff / jobfire。
//

#pragma once
#import <Foundation/Foundation.h>

// 目录与文件
NSString *SBPHome(void);        // /var/mobile/Library/SiriBridge
NSString *SBPConfPath(void);
NSString *SBPJobsPath(void);    // 只读兜底用

// ---- daemon ----
// 发一条请求并读一条应答；失败返回 nil 并填 err（用于界面显示「daemon 未运行」）
NSDictionary *SBSBDRequest(NSDictionary *req, NSError **err);
BOOL SBHasDaemon(void);

// 任务列表：每项是 daemon 的 SBDJobsList 结构
//   id/name/enabled/trigger/prompt/action/maxRuns/runs/lastAt/nextAt/lastStatus/lastAct
NSArray *SBJobsFetch(NSError **err);
BOOL SBJobPut(NSDictionary *job, NSError **err);
BOOL SBJobDel(NSString *jobId, NSError **err);
BOOL SBJobSetEnabled(NSString *jobId, BOOL on, NSError **err);
BOOL SBJobFire(NSString *jobId, NSError **err);
BOOL SBJobsReload(NSError **err);

// ---- sb.conf ----
// 只返回已知的字符串键，值为 nil 的键表示文件里没有
NSMutableDictionary *SBConfLoad(void);
// 就地改写已知键，保留注释与未知键、保留原有顺序；失败返回 NO
BOOL SBConfSave(NSDictionary *kv, NSError **err);

// ---- 展示用的小工具 ----
NSString *SBTriggerSummary(NSDictionary *job);   // 「每天 08:30」「每 10 分钟（周一至周五）」
NSString *SBStatusText(NSString *status);        // ok -> 成功
NSString *SBTimeText(long long epoch);           // 「今天 23:30」「明天 08:00」「12-03 08:00」
NSString *SBDaemonVersion(void);                 // ping 拿到的 ver，拿不到返回 nil
NSString *SBPackageVersion(void);                // 从 dpkg status 读主包版本
NSString *SBHumanBytes(unsigned long long n);
