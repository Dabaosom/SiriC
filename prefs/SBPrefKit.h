//
//  SBPrefKit.h —— Preferences 私有框架的最小声明层
//
//  为什么不用 #import <Preferences/...> 硬依赖：CI 的 theos SDK 里
//  PrivateFrameworks/Preferences.framework/Headers 有时在、有时不在，
//  在不在都要能编过。头文件在就用真声明，不在就用这里的最小声明，
//  只声明真正用到的类与方法，不复制整套私有 API。
//

#pragma once
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

#if __has_include(<Preferences/PSListController.h>)
#import <Preferences/PSListController.h>
#import <Preferences/PSSpecifier.h>
#import <Preferences/PSTableCell.h>
#define SB_HAS_PREF_HEADERS 1
#define SB_CELL_TYPE(x) ((PSCellType)(x))
#else
#define SB_HAS_PREF_HEADERS 0
#define SB_CELL_TYPE(x) ((NSInteger)(x))

@interface PSSpecifier : NSObject
+ (instancetype)groupSpecifierWithName:(NSString *)name;
+ (instancetype)preferenceSpecifierNamed:(NSString *)name
                                 target:(id)target
                                    set:(SEL)setter
                                    get:(SEL)getter
                                 detail:(Class)detail
                                   cell:(NSInteger)cell
                                   edit:(Class)edit;
- (void)setProperty:(id)value forKey:(NSString *)key;
- (id)propertyForKey:(NSString *)key;
- (void)setButtonAction:(SEL)action;
- (void)setTarget:(id)target;
- (void)setIdentifier:(NSString *)identifier;
@end

@interface PSTableCell : UITableViewCell
@end

@interface PSListController : UIViewController <UITableViewDataSource, UITableViewDelegate>
- (void)setSpecifiers:(NSArray *)specifiers;
- (NSArray *)specifiers;
- (void)reloadSpecifiers;
- (void)reload;
@end
#endif

// cell 类型：必须与 Preferences.framework 的 PSCellType 枚举逐值对齐。
// 1.0.6 及之前这里写错了（button=2、value=7），2 实际是 PSLinkListCell，
// 它要求 specifier 带 values 列表，取不到就抛异常 —— 表现就是点进设置页立刻闪退。
static const NSInteger SBCellGroup  = 0;   // PSGroupCell
static const NSInteger SBCellLink   = 1;   // PSLinkCell
static const NSInteger SBCellValue  = 4;   // PSTitleValueCell
static const NSInteger SBCellSwitch = 6;   // PSSwitchCell
static const NSInteger SBCellStatic = 7;   // PSStaticTextCell
static const NSInteger SBCellButton = 8;   // PSButtonCell
