//
//  ExtensionTestViewController.m
//  HJTaskDemo
//

#import "ExtensionTestViewController.h"
#import <UserNotifications/UserNotifications.h>
#import "ExtensionTest.h"
#import "HJTaskDemo-Swift.h"

@implementation ExtensionTestViewController {
    NSArray<ExtensionTestHost> *_hosts;
    NSTimer *_timer;
}

- (instancetype)init {
    if (self = [super initWithStyle:UITableViewStyleInsetGrouped]) {
        _hosts = @[ExtensionTestHostApp, ExtensionTestHostCustom, ExtensionTestHostAction, ExtensionTestHostWidget, ExtensionTestHostNotification];
        self.title = @"扩展测试";
    }
    return self;
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    __weak typeof(self) weakSelf = self;
    // Appears again without having disappeared when the user pulls the sheet down and lets it go.
    [_timer invalidate];
    // The extensions write their results in other processes.
    _timer = [NSTimer scheduledTimerWithTimeInterval:1 repeats:YES block:^(NSTimer *timer) { [weakSelf showResults]; }];
}

- (void)viewDidDisappear:(BOOL)animated {
    [super viewDidDisappear:animated];
    [_timer invalidate];
    _timer = nil;
}

#pragma mark - Table

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return _hosts.count;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return 2;  // ExtensionTestScenario
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    return @{
        ExtensionTestHostApp: @"App",
        ExtensionTestHostCustom: @"自定义扩展",
        ExtensionTestHostAction: @"操作扩展",
        ExtensionTestHostWidget: @"小组件",
        ExtensionTestHostNotification: @"通知内容扩展",
    }[_hosts[section]];
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    return @{
        ExtensionTestHostApp: @"点一项后马上回到主屏幕，任务在后台继续运行。",
        ExtensionTestHostCustom: @"App 直接启动，需要 iOS 26。",
        ExtensionTestHostAction: @"在分享面板里选“HJTask 扩展”。",
        ExtensionTestHostWidget: @"先把 HJTask 小组件加到主屏幕。系统可能过一会儿才刷新它。",
        ExtensionTestHostNotification: @"收到通知后长按展开，看到“任务已启动”就可以关掉。",
    }[_hosts[section]];
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"cell"]
        ?: [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"cell"];
    cell.textLabel.text = indexPath.row == ExtensionTestScenarioFinish ? @"短任务：约 10 秒，应当完成" : @"长任务：应当在时间耗尽时取消";
    cell.textLabel.textColor = self.view.tintColor;
    cell.accessibilityIdentifier = [NSString stringWithFormat:@"%@.%ld", _hosts[indexPath.section], (long)indexPath.row];  // for the UI tests
    cell.detailTextLabel.numberOfLines = 0;
    [self showResultInCell:cell atIndexPath:indexPath];
    return cell;
}

- (void)showResults {
    for (NSIndexPath *indexPath in self.tableView.indexPathsForVisibleRows) {
        [self showResultInCell:[self.tableView cellForRowAtIndexPath:indexPath] atIndexPath:indexPath];
    }
}

- (void)showResultInCell:(UITableViewCell *)cell atIndexPath:(NSIndexPath *)indexPath {
    NSString *result = [ExtensionTest resultOfScenario:indexPath.row host:_hosts[indexPath.section]];
    cell.detailTextLabel.text = result;
    cell.detailTextLabel.textColor = [result hasPrefix:@"通过"] ? UIColor.systemGreenColor
        : [result hasPrefix:@"失败"] ? UIColor.systemRedColor : UIColor.secondaryLabelColor;
}

#pragma mark - Start

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    ExtensionTestHost host = _hosts[indexPath.section];
    // Before anything is prepared: the row would go on waiting for the start.
    NSString *requirement = [self missingRequirementOfHost:host];
    if (requirement) return [self showMessage:requirement];
    if (![ExtensionTest prepareScenario:indexPath.row host:host]) return;  // the row says why
    [self showResults];

    if ([host isEqualToString:ExtensionTestHostApp]) {
        [ExtensionTest runPreparedForHost:host completion:nil];
    } else if ([host isEqualToString:ExtensionTestHostCustom]) {
        [self startCustomExtension];
    } else if ([host isEqualToString:ExtensionTestHostAction]) {
        [self openShareSheetFrom:[tableView cellForRowAtIndexPath:indexPath]];
    } else if ([host isEqualToString:ExtensionTestHostWidget]) {
        [self reloadWidget];
    } else {
        [self sendNotification];
    }
}

/// What to tell the user if this system is too old for the extension, nil if it is not.
- (NSString *)missingRequirementOfHost:(ExtensionTestHost)host {
    if ([host isEqualToString:ExtensionTestHostCustom]) {
        if (@available(iOS 26.0, *)) return nil;
        return @"自定义扩展需要 iOS 26";
    }
    if ([host isEqualToString:ExtensionTestHostWidget]) {
        if (@available(iOS 17.0, *)) return nil;
        return @"小组件需要 iOS 17";
    }
    return nil;
}

- (void)startCustomExtension {
    if (@available(iOS 26.0, *)) {
        [CustomExtensionHost startWithCompletionHandler:^(NSError *error) {
            if (error) [self showMessage:error.localizedDescription];
        }];
    }
}

- (void)openShareSheetFrom:(UIView *)source {
    // Asked for here: the action extension reports its result with a notification, but cannot ask.
    [self requestNotifications:^(BOOL granted) {
        UIActivityViewController *sheet = [[UIActivityViewController alloc] initWithActivityItems:@[@"HJTask"] applicationActivities:nil];
        sheet.popoverPresentationController.sourceView = source;
        [self presentViewController:sheet animated:YES completion:nil];
    }];
}

- (void)reloadWidget {
    if (@available(iOS 17.0, *)) {
        [WidgetReloader reloadWithCompletionHandler:^(BOOL installed) {
            if (!installed) [self showMessage:@"请先把 HJTask 小组件加到主屏幕"];
        }];
    }
}

- (void)sendNotification {
    [self requestNotifications:^(BOOL granted) {
        if (!granted) return [self showMessage:@"请在“设置”里允许 HJTaskDemo 发送通知"];
        UNMutableNotificationContent *content = [UNMutableNotificationContent new];
        content.title = @"HJTask";
        content.body = @"长按这条通知，在通知内容扩展里运行任务";
        content.categoryIdentifier = @"HJTASK_TEST";  // UNNotificationExtensionCategory of the extension
        // A new identifier each time: the system updates a delivered notification without showing it again.
        UNNotificationRequest *request = [UNNotificationRequest requestWithIdentifier:NSUUID.UUID.UUIDString content:content trigger:nil];
        [UNUserNotificationCenter.currentNotificationCenter addNotificationRequest:request withCompletionHandler:nil];
    }];
}

- (void)requestNotifications:(void (^)(BOOL granted))completion {
    UNAuthorizationOptions options = UNAuthorizationOptionAlert | UNAuthorizationOptionSound;
    [UNUserNotificationCenter.currentNotificationCenter requestAuthorizationWithOptions:options completionHandler:^(BOOL granted, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{ completion(granted); });
    }];
}

- (void)showMessage:(NSString *)message {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:nil message:message preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

@end
