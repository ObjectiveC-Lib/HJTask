//
//  ExtensionTest.m
//  HJTaskDemo
//

#import "ExtensionTest.h"
#import "DemoTask.h"

ExtensionTestHost const ExtensionTestHostApp = @"app";
ExtensionTestHost const ExtensionTestHostCustom = @"custom";
ExtensionTestHost const ExtensionTestHostAction = @"action";
ExtensionTestHost const ExtensionTestHostWidget = @"widget";
ExtensionTestHost const ExtensionTestHostNotification = @"notification";

// The same as in HJTaskDemo.entitlements.
static NSString * const kAppGroup = @"group.navy.HJTaskDemo";

// Of a run in the App Group.
static NSString * const kRunID = @"id";
static NSString * const kStarted = @"started";
static NSString * const kEnded = @"ended";
static NSString * const kStage = @"stage";

@implementation ExtensionTest

/// Lives as long as the process: a manager cancels its tasks when it is released, and an extension
/// releases its objects when the request is over.
+ (HJTaskManager *)manager {
    static HJTaskManager *manager;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        manager = [HJTaskManager new];
        // Not the main queue: a completion may wait, see ActionRequestHandler.
        manager.callbackQueue = dispatch_queue_create("navy.HJTaskDemo.test.callback", DISPATCH_QUEUE_SERIAL);
    });
    return manager;
}

/// nil if the app is not signed for the App Group.
+ (NSUserDefaults *)defaults {
    if (![NSFileManager.defaultManager containerURLForSecurityApplicationGroupIdentifier:kAppGroup]) return nil;
    return [[NSUserDefaults alloc] initWithSuiteName:kAppGroup];
}

+ (NSString *)preparedKeyForHost:(ExtensionTestHost)host {
    return [@"prepared." stringByAppendingString:host];
}

+ (NSString *)resultKeyForScenario:(ExtensionTestScenario)scenario host:(ExtensionTestHost)host {
    return [NSString stringWithFormat:@"result.%@.%ld", host, (long)scenario];
}

+ (BOOL)prepareScenario:(ExtensionTestScenario)scenario host:(ExtensionTestHost)host {
    NSUserDefaults *defaults = self.defaults;
    [defaults setObject:@{} forKey:[self resultKeyForScenario:scenario host:host]];
    [defaults setInteger:scenario forKey:[self preparedKeyForHost:host]];
    return defaults != nil;
}

+ (BOOL)runPreparedForHost:(ExtensionTestHost)host completion:(void (^)(NSString *))completion {
    NSUserDefaults *defaults = self.defaults;
    NSNumber *prepared = [defaults objectForKey:[self preparedKeyForHost:host]];
    if (!prepared) return NO;
    [defaults removeObjectForKey:[self preparedKeyForHost:host]];

    ExtensionTestScenario scenario = prepared.integerValue;
    NSString *resultKey = [self resultKeyForScenario:scenario host:host];
    NSString *runID = NSUUID.UUID.UUIDString;
    NSDate *started = NSDate.date;
    [defaults setObject:@{ kRunID: runID, kStarted: started } forKey:resultKey];

    DemoTask *task = [DemoTask new];
    task.stepCount = scenario == ExtensionTestScenarioFinish ? 27 : 400;  // of 0.3 s
    // Without this, the system suspends the process soon after the request is over (or the app has gone to
    // the background), and the task with it. The system decides how much time it gives.
    task.taskAllowBackground = YES;
    [self.manager runTask:task progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
        // Started again in the meantime: the result belongs to the newer run.
        if ([[defaults dictionaryForKey:resultKey][kRunID] isEqual:runID]) {
            [defaults setObject:@{ kRunID: runID, kStarted: started, kEnded: NSDate.date, kStage: @(stage) } forKey:resultKey];
        }
        if (completion) completion([self resultOfScenario:scenario host:host]);
    }];
    return YES;
}

+ (NSString *)resultOfScenario:(ExtensionTestScenario)scenario host:(ExtensionTestHost)host {
    NSUserDefaults *defaults = self.defaults;
    if (!defaults) return @"没有 App Group 权限，请检查签名";
    NSDictionary *run = [defaults dictionaryForKey:[self resultKeyForScenario:scenario host:host]];
    if (!run) return @"未运行";
    NSDate *started = run[kStarted], *ended = run[kEnded];
    if (!started) return @"等待启动";
    NSTimeInterval seconds = [ended ?: NSDate.date timeIntervalSinceDate:started];
    if (!ended) {
        return seconds < 150 ? [NSString stringWithFormat:@"进行中：%.0f 秒", seconds] : @"失败：没有结果，进程已被系统结束";
    }
    BOOL finished = [run[kStage] integerValue] == HJTaskStageFinished;
    if (scenario == ExtensionTestScenarioFinish) {
        return [NSString stringWithFormat:finished ? @"通过：%.1f 秒完成" : @"失败：%.1f 秒时被取消", seconds];
    }
    return [NSString stringWithFormat:finished ? @"失败：运行了 %.0f 秒，时间没有耗尽" : @"通过：%.0f 秒时间耗尽，任务已取消", seconds];
}

@end
