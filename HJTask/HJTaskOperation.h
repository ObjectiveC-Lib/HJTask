//
//  HJTaskOperation.h
//  HJTask
//
//  Created by navy on 2019/3/13.
//  Copyright © 2019 navy. All rights reserved.
//

#import <Foundation/Foundation.h>
#import "HJTaskProtocol.h"

/// 1 where tasks can get background time.
#if __has_include(<UIKit/UIKit.h>) && !TARGET_OS_WATCH
#define HJ_TASK_BACKGROUND_TASK 1
#else
#define HJ_TASK_BACKGROUND_TASK 0
#endif

NS_ASSUME_NONNULL_BEGIN

typedef void (^HJTaskOperationCompletion)(HJTaskStage stage, id _Nullable callbackInfo, NSError * _Nullable error);

/// Runs one HJTaskProtocol task as an asynchronous NSOperation.
///
/// - The task's taskProgress / taskCompletion are set when the operation is made, and set back to
///   nil when it ends: a task with a taskCompletion is busy.
/// - completion is called exactly once: when the task calls taskCompletion, or with
///   HJTaskStageCancelled when the operation is cancelled. The operation finishes right after,
///   even if the task never calls taskCompletion after a cancel.
/// - The task is released when it ends. The operation can live longer: until the completion it was
///   given has been delivered.
/// - startTask / cancelTask are called on a serial queue of the operation, outside of any lock,
///   at the quality of service that shouldStartTask gives, or without it the one -start is called at.
@interface HJTaskOperation : NSOperation
@property (nonatomic, copy, readonly) HJTaskKey key;

/// For the owner of the operation, which guards them with its own lock.
@property (nonatomic, assign) uint64_t submissionNumber;
@property (nonatomic, assign) BOOL slotConfirmed;
@property (nonatomic, assign) BOOL heldAtSlotCheck;

/// Asked on the queue of the task, outside of any lock, right before the background task begins and
/// startTask is called. If it returns NO, the task does not start: the operation waits for another
/// -start, and can be cancelled meanwhile. If YES, it sets `qos`: the task runs at it from now on.
/// Set it before -start.
@property (nonatomic, copy, nullable) BOOL (^shouldStartTask)(HJTaskOperation *operation, qos_class_t *qos);

/// Capture the pending submissions now and return the work to classify them.
/// `managers` has the managers that did so already for the same expiration: each does it once, or it
/// would take in what was submitted since. Submissions after `lastSubmission` are not affected.
@property (nonatomic, copy, nullable) dispatch_block_t _Nullable (^prepareBackgroundExpiration)(NSHashTable *managers, uint64_t lastSubmission, BOOL inExtension);

- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;
- (instancetype)initWithKey:(HJTaskKey)key
                       task:(id<HJTaskProtocol>)task
                   progress:(nullable HJTaskProgressHandler)progress
                 completion:(nullable HJTaskOperationCompletion)completion NS_DESIGNATED_INITIALIZER;

/// YES if the operation was made for `task` and has not completed yet. Only compares: a caller that
/// holds a lock cannot end up releasing the task.
- (BOOL)isRunningTask:(id<HJTaskProtocol>)task;

/// The taskAllowBackground of the task, NO once completed. Calls the task: not for a caller that holds a lock.
- (BOOL)allowsBackground;

/// -cancel in two steps, for a caller that holds a lock. From the first one on, the operation can only
/// end as cancelled. It calls nothing out. If it returns YES, the caller has to call the second one,
/// without the lock. NO: completed or cancelled already.
- (BOOL)requestCancellation;
- (void)deliverCancellation;

/// Ends the background task of a task with taskAllowBackground. Does nothing if there is none or it
/// has ended. Whoever gets completion calls this once the result is delivered: the operation
/// finishes earlier, and without the background task the app may be suspended in between.
/// Called on another thread than the main thread, it ends the background task on the main queue. In an
/// app extension, where the time comes from HJTaskExpiringActivity, it ends it at once.
- (void)endBackgroundTask;
@end

/// Numbers the submissions of the process, all managers together, from 1.
FOUNDATION_EXTERN uint64_t HJTaskNextSubmissionNumber(void);
FOUNDATION_EXTERN uint64_t HJTaskLastSubmissionNumber(void);

FOUNDATION_EXTERN NSError *HJTaskMakeError(HJTaskError code, NSString *description);

NS_ASSUME_NONNULL_END
