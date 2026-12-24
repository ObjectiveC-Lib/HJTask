//
//  ViewController.m
//  HJTaskDemo
//
//  Created by navy on 2021/1/5.
//
//  HJTask from Objective-C: run, progress, cancel. The task is in DemoTask.m. Its use in the
//  background and in app extensions is in ExtensionTest.m, tried out in ExtensionTestViewController.m.
//

#import "ViewController.h"
#import <HJTask/HJTask.h>
#import <UserNotifications/UserNotifications.h>
#import "DemoTask.h"
#import "ExtensionTestViewController.h"

@interface ViewController () <UNUserNotificationCenterDelegate>
@property (nonatomic, strong) HJTaskManager *manager;
@property (nonatomic, strong) UIProgressView *progressView;
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, copy) HJTaskKey key;
@property (nonatomic) NSUInteger runID;  // of the latest run
@end

@implementation ViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    self.manager = [HJTaskManager new];
    UNUserNotificationCenter.currentNotificationCenter.delegate = self;
    
    self.statusLabel = [UILabel new];
    self.statusLabel.text = @"未开始";
    self.statusLabel.textAlignment = NSTextAlignmentCenter;
    self.progressView = [[UIProgressView alloc] initWithProgressViewStyle:UIProgressViewStyleDefault];
    
    UIButton *run = [UIButton buttonWithType:UIButtonTypeSystem];
    [run setTitle:@"运行任务" forState:UIControlStateNormal];
    [run addTarget:self action:@selector(runTask) forControlEvents:UIControlEventTouchUpInside];
    UIButton *cancel = [UIButton buttonWithType:UIButtonTypeSystem];
    [cancel setTitle:@"取消" forState:UIControlStateNormal];
    [cancel addTarget:self action:@selector(cancelTask) forControlEvents:UIControlEventTouchUpInside];
    
    UIButton *extension = [UIButton buttonWithType:UIButtonTypeSystem];
    [extension setTitle:@"扩展测试" forState:UIControlStateNormal];
    [extension addTarget:self action:@selector(openExtensionTest) forControlEvents:UIControlEventTouchUpInside];

    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[self.statusLabel, self.progressView, run, cancel, extension]];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 16;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.centerYAnchor constraintEqualToAnchor:self.view.centerYAnchor],
        [stack.leadingAnchor constraintEqualToAnchor:self.view.layoutMarginsGuide.leadingAnchor],
        [stack.trailingAnchor constraintEqualToAnchor:self.view.layoutMarginsGuide.trailingAnchor],
    ]];
}

- (void)runTask {
    DemoTask *task = [DemoTask new];
    task.taskKey = @"demo"; // running again replaces the previous run
    self.statusLabel.text = @"进行中";
    self.progressView.progress = 0;
    
    // Callbacks of a replaced run can arrive after the new one has started: only the latest run
    // updates the UI.
    NSUInteger runID = ++self.runID;
    __weak typeof(self) weakSelf = self;
    self.key = [self.manager runTask:task progress:^(HJTaskKey key, NSProgress *progress) {
        if (weakSelf.runID != runID) return;
        weakSelf.progressView.progress = progress.fractionCompleted;
    } completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
        if (weakSelf.runID != runID) return;
        if (stage == HJTaskStageCancelled) {
            weakSelf.statusLabel.text = @"已取消";
        } else if (error) {
            weakSelf.statusLabel.text = [NSString stringWithFormat:@"失败：%@", error.localizedDescription];
        } else {
            weakSelf.statusLabel.text = [NSString stringWithFormat:@"完成：%@", info];
        }
    }];
}

- (void)cancelTask {
    if (self.key) [self.manager cancelWithKey:self.key];
}

/// Tasks that go on in the background, in the app and in its extensions.
- (void)openExtensionTest {
    UIViewController *test = [ExtensionTestViewController new];
    __weak typeof(self) weakSelf = self;
    test.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone primaryAction:[UIAction actionWithHandler:^(UIAction *action) {
        [weakSelf dismissViewControllerAnimated:YES completion:nil];
    }]];
    [self presentViewController:[[UINavigationController alloc] initWithRootViewController:test] animated:YES completion:nil];
}

/// The notifications of the extension test, while the app is in front: not shown without this.
- (void)userNotificationCenter:(UNUserNotificationCenter *)center willPresentNotification:(UNNotification *)notification withCompletionHandler:(void (^)(UNNotificationPresentationOptions))completionHandler {
    completionHandler(UNNotificationPresentationOptionBanner | UNNotificationPresentationOptionList);
}

@end
