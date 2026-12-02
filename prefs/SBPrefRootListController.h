//
//  SBPrefRootListController.h —— 设置主页
//
//  1.0.6：父类从 PSListController 换成普通 UITableViewController。
//  原因：PSSpecifier 的 cell 类型是个纯数字枚举（PSButtonCell 到底是 8 还是 9/10，
//  各版本头文件写法不一致），传错一个值 PSListController 就会取到不匹配的 cell 类，
//  表现正是「点进去白一下/直接退出」。改用 UIKit 原生表格后，这条链上不再有任何
//  私有枚举参与，界面怎么写完全由我们自己控制。
//  入口 plist（cell=PSLinkCell / detail=SBPrefRootListController / isController）不用改。
//

#import <UIKit/UIKit.h>

@interface SBPrefRootListController : UITableViewController

@end
