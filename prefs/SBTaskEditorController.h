//
//  SBTaskEditorController.h —— 任务详情 / 编辑
//
//  1.0.13 起改成 UITableViewController：表单分组、时间滚轮、动作分类
//  都走系统控件，跟 iOS 设置 / 闹钟的手感一致。
//
#pragma once
#import <UIKit/UIKit.h>

@interface SBTaskEditorController : UITableViewController

// job 为 nil 表示新建
- (instancetype)initWithJob:(NSDictionary *)job;

@end
