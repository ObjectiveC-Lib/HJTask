//
//  ExtensionTest.h
//  HJTaskDemo
//
//  Runs a DemoTask with taskAllowBackground in the app or in one of its extensions, and shares the result
//  through the App Group. Compiled into the app and into each extension.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Where the task runs. Also part of the keys in the App Group.
typedef NSString * ExtensionTestHost NS_TYPED_ENUM;
FOUNDATION_EXPORT ExtensionTestHost const ExtensionTestHostApp;
FOUNDATION_EXPORT ExtensionTestHost const ExtensionTestHostCustom;
FOUNDATION_EXPORT ExtensionTestHost const ExtensionTestHostAction;
FOUNDATION_EXPORT ExtensionTestHost const ExtensionTestHostWidget;
FOUNDATION_EXPORT ExtensionTestHost const ExtensionTestHostNotification;

typedef NS_ENUM(NSInteger, ExtensionTestScenario) {
    ExtensionTestScenarioFinish = 0,  // about 10 s: has to finish although the request is over
    ExtensionTestScenarioExpire = 1,  // 2 min: has to be cancelled when the background time is up
};

@interface ExtensionTest : NSObject

/// App: the next run of `host` is this scenario. Replaces the last result. NO without the App Group.
+ (BOOL)prepareScenario:(ExtensionTestScenario)scenario host:(ExtensionTestHost)host;

/// App or extension: runs the scenario that was prepared, once. Returns NO if there is none.
/// completion is called on a background queue. The background time lasts until it returns.
+ (BOOL)runPreparedForHost:(ExtensionTestHost)host completion:(nullable void (^)(NSString *result))completion;

/// What to show for the last run: waiting, running, or how it ended.
+ (NSString *)resultOfScenario:(ExtensionTestScenario)scenario host:(ExtensionTestHost)host;

@end

NS_ASSUME_NONNULL_END
