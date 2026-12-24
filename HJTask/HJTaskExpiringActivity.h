//
//  HJTaskExpiringActivity.h
//  HJTask
//
//  Copyright © 2026 navy. All rights reserved.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// First mark every member and snapshot each manager once. Only then run the
/// returned blocks, which may call task code or release concurrency slots.
/// lastSubmission: the last one made when the time was up. The handler can be called later than that.
typedef dispatch_block_t _Nullable (^HJTaskExpirationHandler)(NSHashTable *managers, uint64_t lastSubmission);

/// Keeps an app extension running for a while when the system wants to suspend it: what a
/// UIApplication background task does for an app. UIApplication cannot be used in an extension.
///
/// NSProcessInfo keeps the process running for as long as a block given to it has not returned, so an
/// activity takes a thread. All the tasks of the process share one activity, hence one thread.
/// Thread safe.
API_UNAVAILABLE(macos)
@interface HJTaskExpiringActivity : NSObject
- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;

/// YES in the process of an app extension.
@property (class, readonly, getter=isAppExtension) BOOL appExtension;

/// Asks for time. Call -end on the result when the work is done.
/// handler is called on any thread, at most once, when the time is up: the process may be suspended soon
/// after it returns. It can be called before this method returns, or while another thread calls -end. It is not
/// called if the system grants no time at all: the work goes on without it, as with
/// UIBackgroundTaskInvalid in an app.
+ (instancetype)beginWithExpirationHandler:(HJTaskExpirationHandler)handler;
/// Can be called more than once.
- (void)end;
@end

NS_ASSUME_NONNULL_END
