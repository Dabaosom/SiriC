//
//  SBDJobs.h —— 自动化任务中心：任务定义、定时触发、运行状态
//
//  文件分工（Phase B）：
//    jobs.json        你（或以后的任务中心界面）写的任务定义，daemon 只读不写
//    jobs.state.json  daemon 独占的运行状态（runs / lastAt / nextAt / lastStatus）
//    jobs.run.log     每次触发的流水，纯文本追加
//
//  触发类型：
//    daily     {"type":"daily","at":"08:30"}            每天该时刻；可选 "days":[1..7]（1=周一，7=周日）
//    interval  {"type":"interval","every":600}           每 N 秒（下限 30）
//    event     {"type":"event","name":"unlock"}          系统事件；由 SpringBoard 侧监听后经
//                                                        {"op":"event"} 送进来（0.5.0 新增）
//                                                        可用：unlock / lock / wifi_on / wifi_off
//
//  Phase B 只负责「到点触发 + 落记录」。真正把 prompt 交给 Agent 跑，
//  在 Phase C 把 Agent 循环迁进 daemon 后接在 SBDJobsFire 的落点上。
//

#import <Foundation/Foundation.h>

// 由 SBDMain.m 实现（内部转发到 daemon 自己的日志通道）
void SBDJobsLog(const char *fmt, ...);

// 由 SBDMain.m 实现（Phase C）：把一条 SBUiExec 动作 JSON 下发到 SpringBoard 执行并等结果
// 返回 >=0 = 已执行（rc 原样），-1 = 超时，-2 = 没有 executor，-3 = 参数不是 JSON 对象
int SBDExec(const char *json, char *out, int outSz, int timeoutMs);
int SBDExecReady(void);

// 设置工作目录（通常就是 daemon 的 home），必须在 Start 之前调用
void SBDJobsSetHome(const char *home);

// 启动定时线程：每秒 tick 一次。重复调用无副作用。
void SBDJobsStart(void);

// 任务快照（定义 + 运行态合并），可直接丢进 JSON
NSArray *SBDJobsList(void);

// 立即触发一次（手动）。返回 1 = 触发了，0 = 没这个 id 或未启用
int SBDJobsFire(NSString *jobId, NSString *why);

// 重新读取 jobs.json（改完配置不用重启 daemon）
int SBDJobsReload(void);

// 任务增删改（daemon 自己写 jobs.json，原子落盘 + 清运行态）
// SBDJobsPut：同 id 整条替换，返回 1=新增 2=替换 0=参数不合法
int SBDJobsPut(NSDictionary *job);
int SBDJobsDel(NSString *jobId);            // 1=删掉 0=没这个 id
int SBDJobsSetEnabled(NSString *jobId, int on);  // 1=改到 0=没这个 id
NSString *SBDJobsRaw(int maxLen);           // jobs.json 原文（界面展示用）

// 系统事件（0.5.0）：SpringBoard 统一采样后调用，
// 把 trigger.type=event 且 trigger.name 匹配的任务立即跑一遍。返回触发条数。
// 1.8.180：带上 app（进入/离开/通知的 bundle）与 pct（电量上报，只为 battery_low 判阈值）。
int SBDJobsEvent(const char *name);
int SBDJobsEvent2(const char *name, const char *app, int pct);
