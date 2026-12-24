//
//  NotificationViewController.m
//  HJTaskDemoNotification
//
//  Shown when a notification of the category HJTASK_TEST is expanded. The task goes on after it is closed.
//

#import "NotificationViewController.h"
#import "ExtensionTest.h"

@implementation NotificationViewController {
    UILabel *_label;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    _label = [UILabel new];
    _label.textAlignment = NSTextAlignmentCenter;
    _label.frame = self.view.bounds;
    _label.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [self.view addSubview:_label];
}

- (void)didReceiveNotification:(UNNotification *)notification {
    __weak UILabel *label = _label;
    BOOL started = [ExtensionTest runPreparedForHost:ExtensionTestHostNotification completion:^(NSString *result) {
        dispatch_async(dispatch_get_main_queue(), ^{ label.text = result; });  // if it is still open
    }];
    _label.text = started ? @"任务已启动" : @"请在 App 的“扩展测试”里开始";
}

@end
