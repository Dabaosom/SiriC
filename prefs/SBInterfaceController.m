//
//  SBInterfaceController.m —— AI 接口表单
//
//  为什么不用 PSListController 的文本框 cell：Preferences 的 text field cell
//  在不同 SDK 上类名和初始化方式都变过，一升级就编不过。这里用原生 UITextField
//  自己排一个表单，编译期零私有依赖，只有「写 sb.conf」这一步是真正要紧的。
//

#import "SBInterfaceController.h"
#import "SBPrefStore.h"

@interface SBInterfaceController () <UITextFieldDelegate>
@property (nonatomic, strong) UIScrollView *scroll;
@property (nonatomic, strong) UITextField *urlField;
@property (nonatomic, strong) UITextField *keyField;
@property (nonatomic, strong) UITextField *modelField;
@property (nonatomic, strong) UITextField *tokensField;
@property (nonatomic, strong) UILabel *hintLabel;
@end

@implementation SBInterfaceController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"AI 接口";
    self.view.backgroundColor = [UIColor systemGroupedBackgroundColor];

    self.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc] initWithTitle:@"保存"
                                         style:UIBarButtonItemStyleDone
                                        target:self
                                        action:@selector(sbSave)];

    UIScrollView *sv = [[UIScrollView alloc] initWithFrame:self.view.bounds];
    sv.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    sv.alwaysBounceVertical = YES;
    [self.view addSubview:sv];
    self.scroll = sv;

    NSDictionary *conf = SBConfLoad();
    CGFloat y = 18;
    UITextField *field = nil;

    field = [self sbAddField:@"接入点（chat/completions 全路径）"
                       value:conf[@"url"]
                        hint:@"https://ark.cn-beijing.volces.com/api/v3/chat/completions"
                         top:y];
    self.urlField = field;
    y = CGRectGetMaxY(field.frame) + 14;

    field = [self sbAddField:@"密钥"
                       value:conf[@"key"]
                        hint:@"ark-…"
                         top:y];
    self.keyField = field;
    y = CGRectGetMaxY(field.frame) + 14;

    field = [self sbAddField:@"模型"
                       value:conf[@"model"]
                        hint:@"deepseek-v4-1-flash-economy-261017"
                         top:y];
    self.modelField = field;
    y = CGRectGetMaxY(field.frame) + 14;

    field = [self sbAddField:@"max_tokens"
                       value:conf[@"max_tokens"]
                        hint:@"500"
                         top:y];
    self.tokensField = field;
    self.tokensField.keyboardType = UIKeyboardTypeNumberPad;
    y = CGRectGetMaxY(field.frame) + 18;

    UILabel *hint = [[UILabel alloc] initWithFrame:CGRectMake(20, y, self.view.bounds.size.width - 40, 80)];
    hint.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    hint.numberOfLines = 0;
    hint.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
    hint.textColor = [UIColor secondaryLabelColor];
    hint.text = @"保存后写回 /var/mobile/Library/SiriBridge/sb.conf，"
                @"tweak 每 10 秒重读一次，Siri 下一句话就按新配置走，不用重启。";
    [sv addSubview:hint];
    self.hintLabel = hint;
    y = CGRectGetMaxY(hint.frame);

    UIButton *test = [UIButton buttonWithType:UIButtonTypeSystem];
    test.frame = CGRectMake(20, y, self.view.bounds.size.width - 40, 44);
    test.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    [test setTitle:@"保存并测试连通性" forState:UIControlStateNormal];
    [test addTarget:self action:@selector(sbSaveAndTest) forControlEvents:UIControlEventTouchUpInside];
    [sv addSubview:test];
    y = CGRectGetMaxY(test.frame) + 30;

    sv.contentSize = CGSizeMake(self.view.bounds.size.width, y);
}

// 在 scroll 里排一组「标签 + 输入框」，返回输入框
- (UITextField *)sbAddField:(NSString *)title
                      value:(NSString *)value
                       hint:(NSString *)hint
                        top:(CGFloat)y {
    CGFloat w = self.view.bounds.size.width;

    UILabel *lab = [[UILabel alloc] initWithFrame:CGRectMake(20, y, w - 40, 18)];
    lab.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    lab.font = [UIFont preferredFontForTextStyle:UIFontTextStyleCaption1];
    lab.textColor = [UIColor secondaryLabelColor];
    lab.text = title;
    [self.scroll addSubview:lab];
    y = CGRectGetMaxY(lab.frame) + 5;

    UITextField *tf = [[UITextField alloc] initWithFrame:CGRectMake(12, y, w - 24, 44)];
    tf.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    tf.backgroundColor = [UIColor secondarySystemGroupedBackgroundColor];
    tf.layer.cornerRadius = 10;
    tf.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    tf.text = value ?: @"";
    tf.placeholder = hint;
    tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
    tf.autocorrectionType = UITextAutocorrectionTypeNo;
    tf.clearButtonMode = UITextFieldViewModeWhileEditing;
    tf.returnKeyType = UIReturnKeyDone;
    tf.delegate = self;
    UIView *pad = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 10, 44)];
    tf.leftView = pad;
    tf.leftViewMode = UITextFieldViewModeAlways;
    [self.scroll addSubview:tf];

    return tf;
}

- (BOOL)textFieldShouldReturn:(UITextField *)textField {
    [textField resignFirstResponder];
    return YES;
}

- (BOOL)sbCollect:(NSMutableDictionary *)conf {
    NSMutableDictionary *kv = [NSMutableDictionary dictionary];
    NSString *url = [self.urlField.text stringByTrimmingCharactersInSet:
                     [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSString *model = [self.modelField.text stringByTrimmingCharactersInSet:
                       [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (!url.length || !model.length) {
        [self sbShow:@"配置不全" msg:@"接入点和模型不能为空。"];
        return NO;
    }
    if (![url hasPrefix:@"http"]) {
        [self sbShow:@"接入点格式不对" msg:@"要以 http:// 或 https:// 开头，并且是 chat/completions 的完整路径。"];
        return NO;
    }
    kv[@"url"] = url;
    kv[@"model"] = model;
    kv[@"key"] = [self.keyField.text stringByTrimmingCharactersInSet:
                  [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSString *tk = self.tokensField.text.length ? self.tokensField.text : @"500";
    kv[@"max_tokens"] = tk;

    // 保留 speak_fresh 等界面不展示的键
    NSMutableDictionary *merged = [conf mutableCopy] ?: [NSMutableDictionary dictionary];
    [merged addEntriesFromDictionary:kv];
    [conf setDictionary:merged];
    return YES;
}

- (void)sbSave {
    NSMutableDictionary *conf = [SBConfLoad() mutableCopy];
    if (![self sbCollect:conf]) return;
    NSError *err = nil;
    if (!SBConfSave(conf, &err)) {
        [self sbShow:@"保存失败" msg:[NSString stringWithFormat:@"%@\n\n如果是权限问题，先把目录 chown 到 mobile。", err.localizedDescription]];
        return;
    }
    [self.navigationController popViewControllerAnimated:YES];
}

- (void)sbSaveAndTest {
    NSMutableDictionary *conf = [SBConfLoad() mutableCopy];
    if (![self sbCollect:conf]) return;
    NSError *err = nil;
    if (!SBConfSave(conf, &err)) {
        [self sbShow:@"保存失败" msg:err.localizedDescription];
        return;
    }

    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:conf[@"url"]]];
    req.HTTPMethod = @"POST";
    req.timeoutInterval = 15;
    [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    if ([conf[@"key"] length]) [req setValue:[@"Bearer " stringByAppendingString:conf[@"key"]] forHTTPHeaderField:@"Authorization"];
    req.HTTPBody = [NSJSONSerialization dataWithJSONObject:@{@"model": conf[@"model"],
                                                            @"max_tokens": @1,
                                                            @"messages": @[@{@"role": @"user", @"content": @"ping"}]}
                                                   options:0 error:nil];

    NSDate *t0 = [NSDate date];
    [[[NSURLSession sharedSession] dataTaskWithRequest:req
                                     completionHandler:^(NSData *data, NSURLResponse *resp, NSError *e) {
        double ms = [[NSDate date] timeIntervalSinceDate:t0] * 1000.0;
        NSString *body = data.length ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : @"";
        if (body.length > 400) body = [body substringToIndex:400];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (e) {
                [self sbShow:@"连不上" msg:[NSString stringWithFormat:@"%@（%.0f ms）", e.localizedDescription, ms]];
                return;
            }
            NSInteger code = [(NSHTTPURLResponse *)resp statusCode];
            if (code == 200) {
                [self sbShow:@"正常" msg:[NSString stringWithFormat:@"HTTP 200 · %.0f ms\n配置已保存。", ms]];
            } else {
                [self sbShow:[NSString stringWithFormat:@"HTTP %ld", (long)code] msg:body ?: @"没有返回内容"];
            }
        });
    }] resume];
}

- (void)sbShow:(NSString *)title msg:(NSString *)msg {
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:title
                                                               message:msg
                                                        preferredStyle:UIAlertControllerStyleAlert];
    [ac addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:ac animated:YES completion:nil];
}

@end
