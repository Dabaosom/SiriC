//
//  SBTaskEditorController.h
//

#import <UIKit/UIKit.h>

@interface SBTaskEditorController : UIViewController
// job 为 nil 表示新建
- (instancetype)initWithJob:(NSDictionary *)job;
@end
