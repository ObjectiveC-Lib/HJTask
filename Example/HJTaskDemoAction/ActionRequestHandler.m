//
//  ActionRequestHandler.m
//  HJTaskDemoAction
//

#import "ActionRequestHandler.h"
#import <UserNotifications/UserNotifications.h>
#import "ExtensionTest.h"

@implementation ActionRequestHandler

- (void)beginRequestWithExtensionContext:(NSExtensionContext *)context {
    // Opened from another app, nothing has been prepared.
    if (![self runTest]) {
        [ExtensionTest prepareScenario:ExtensionTestScenarioFinish host:ExtensionTestHostAction];
        [self runTest];
    }
    // The task goes on after this. The system decides how much time it gives: when it is up, the task is cancelled.
    // Not at once: the time is granted a moment after the task has been submitted, and the process can be
    // suspended if the request is over before that.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        [context completeRequestReturningItems:@[] completionHandler:nil];
    });
}

- (BOOL)runTest {
    return [ExtensionTest runPreparedForHost:ExtensionTestHostAction completion:^(NSString *result) {
        [self notify:result];
    }];
}

/// Returns once the system has the notification: the background time ends when the completion of the
/// task returns, and the extension can be suspended right after.
- (void)notify:(NSString *)text {
    UNMutableNotificationContent *content = [UNMutableNotificationContent new];
    content.title = @"HJTask 扩展";
    content.body = text;
    UNNotificationRequest *request = [UNNotificationRequest requestWithIdentifier:NSUUID.UUID.UUIDString content:content trigger:nil];
    dispatch_semaphore_t added = dispatch_semaphore_create(0);
    [UNUserNotificationCenter.currentNotificationCenter addNotificationRequest:request withCompletionHandler:^(NSError *error) {
        if (error) NSLog(@"HJTask: no notification: %@", error);
        dispatch_semaphore_signal(added);
    }];
    dispatch_semaphore_wait(added, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC));
}

@end
