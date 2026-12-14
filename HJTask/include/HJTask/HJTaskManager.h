//
//  HJTaskManager.h
//  HJTask
//
//  Created by navy on 2021/1/4.
//  Copyright © 2021 navy. All rights reserved.
//

#import <Foundation/Foundation.h>
#import "HJTaskProtocol.h"

NS_ASSUME_NONNULL_BEGIN

/// Cancels submissions associated with this token, including submissions made after cancellation.
NS_SWIFT_SENDABLE
@interface HJTaskCancellationToken : NSObject
- (void)cancel;
@end

/// Runs HJTaskProtocol tasks on its own operation queue. Thread safe.
///
/// - A task submitted with the key of a task that has not ended yet replaces it: the older task is
///   cancelled and its completion gets HJTaskStageCancelled. The newer task starts only after that
///   is settled: the older one cannot end as finished any more.
/// - Releasing the manager cancels its tasks.
/// - The manager keeps a task until it ends, not until its completion is called.
NS_SWIFT_SENDABLE
@interface HJTaskManager : NSObject

/// Maximum number of tasks running at the same time, <= 0: no limit. Default: 0.
/// Waiting tasks get their slots in submission order. Tasks that run at the same time may enter
/// startTask in any order; with a limit of 1, they run strictly in submission order.
/// Lowering it stops no running task: no other task starts until fewer are running than the new limit.
/// A task counts as running from the last check of the limit, right before startTask (and before the
/// background time of a task with taskAllowBackground is requested). If the limit is lowered just
/// after that check, startTask is still called.
@property (atomic, assign) NSInteger maxConcurrentTaskCount;

/// Quality of service of the tasks (startTask / cancelTask run at it). Default: NSQualityOfServiceUtility.
/// A task gets the current one when its slot is confirmed, right before startTask (also after waiting
/// again because the limit was lowered), and keeps it to its end: changing it affects the tasks that
/// have not got that far. With NSQualityOfServiceDefault, tasks run at QOS_CLASS_DEFAULT. Reading it
/// gives the value set last, also when it is set from several threads: the one the tasks get.
@property (atomic, assign) NSQualityOfService qualityOfService;

/// Queue on which progress and completion are called, for the tasks submitted after it is set.
/// Default (and nil): the main queue. A concurrent queue is used serially: progress and completion
/// of the tasks come one at a time, completion after the last progress. This covers the tasks
/// submitted under the same setting. Setting the current queue again changes nothing; after a change
/// to another queue (and back), callbacks of tasks submitted before and after it can overlap.
@property (atomic, strong, null_resettable) dispatch_queue_t callbackQueue;

/// Runs `task`. If the task has no taskKey, a unique one is made and set on it.
///
/// progress is coalesced: when updates come faster than the callback queue runs them, only the
/// latest is delivered. If `task` is still running from an earlier submission, nothing is started
/// and completion gets an HJTaskErrorBusy error.
/// @return The task's key. A busy rejection returns its current key, or an empty string if cleared.
- (HJTaskKey)runTask:(id<HJTaskProtocol>)task
            progress:(nullable HJTaskProgressBlock)progress
          completion:(nullable HJTaskCompletionBlock)completion;

/// Same as runTask:progress:completion:, with a cancellation token. Cancelling the token cancels
/// the submissions made with it, not other submissions of the same task or key. If the token is
/// already cancelled, the task is not started, does not replace a task with the same key, and
/// completion gets HJTaskStageCancelled, even if `task` is still running from an earlier submission.
/// Neither that nor a busy rejection affects the earlier submission.
/// @return The task's key, as in runTask:progress:completion:.
- (HJTaskKey)runTask:(id<HJTaskProtocol>)task
            progress:(nullable HJTaskProgressBlock)progress
          completion:(nullable HJTaskCompletionBlock)completion
   cancellationToken:(nullable HJTaskCancellationToken *)cancellationToken;

/// Runs `task` and calls completionHandler with its result (the callbackInfo it ends with), or an
/// error: HJTaskErrorCancelled if it was cancelled, HJTaskErrorBusy if it is still running from an
/// earlier submission.
///
/// In Swift: `let info = try await manager.runTask(task)`. Cancelling the Swift Task does not cancel
/// `task`. Use the cancellationToken overload to link cancellation to this submission.
- (void)runTask:(id<HJTaskProtocol>)task
completionHandler:(void (NS_SWIFT_SENDABLE ^)(id NS_SWIFT_SENDABLE _Nullable_result callbackInfo, NSError * _Nullable error))completionHandler;

/// Runs a task with a cancellation token. A cancelled token prevents a new submission from
/// starting or replacing an existing task, and gives HJTaskErrorCancelled even if `task` is busy.
/// Neither that nor a busy rejection affects the existing submission.
- (void)runTask:(id<HJTaskProtocol>)task
cancellationToken:(nullable HJTaskCancellationToken *)cancellationToken
completionHandler:(void (NS_SWIFT_SENDABLE ^)(id NS_SWIFT_SENDABLE _Nullable_result callbackInfo, NSError * _Nullable error))completionHandler;

/// Cancels the task running under `key`.
- (void)cancelWithKey:(HJTaskKey)key NS_SWIFT_NAME(cancel(key:));
/// Cancels `task` if it is running (or waiting to run) in this manager: only that task object,
/// whatever its key. Does nothing if another task has replaced it.
- (void)cancelTask:(id<HJTaskProtocol>)task NS_SWIFT_NAME(cancel(task:));
- (void)cancelAll;

/// Number of tasks submitted and not ended yet (running, waiting to run or being cancelled).
///
/// A task ends when its completion is handed to callbackQueue, so it is no longer counted inside its
/// completion. A cancelled task ends after its cancelTask returns: until then it is counted, whichever
/// way it was cancelled. A task replaced by one with the same key is not counted: only the newer is.
@property (atomic, readonly) NSUInteger taskCount;
/// YES if a task submitted under `key` has not ended yet, see taskCount.
- (BOOL)containsTaskWithKey:(HJTaskKey)key NS_SWIFT_NAME(containsTask(key:));

@end

NS_ASSUME_NONNULL_END
