//
//  SBPrefStyle.h —— 设置界面共用样式
//
//  视觉稿是深色分组卡片 + 左侧彩色圆角图标块。iOS 的 grouped 表格本身
//  就是这种卡片结构，所以只需要把"图标块"和"徽标"这两样自绘出来，
//  其余交给系统，深浅色切换也能自动跟随。
//
#pragma once
#import <UIKit/UIKit.h>

typedef NS_ENUM(NSInteger, SBTileColor) {
    SBTileBlue = 0,
    SBTileGreen,
    SBTileOrange,
    SBTilePurple,
    SBTilePink,
    SBTileTeal,
    SBTileGray,
    SBTileRed
};

// 29×29，圆角 7.5，双色竖向渐变，中间是白色线性图标
UIImage *SBTileImage(SBTileColor color, NSString *symbolName);

// 分组卡片里的普通行：左图标、标题（可带副标题）、右侧值、可选箭头
UITableViewCell *SBCardCell(NSString *title,
                            NSString *subtitle,
                            NSString *value,
                            UIImage *icon,
                            BOOL chevron);

// 右下角的状态徽标：运行中 / 等待触发 / 已停用
UILabel *SBBadgeLabel(NSString *text, UIColor *bg, UIColor *fg);
