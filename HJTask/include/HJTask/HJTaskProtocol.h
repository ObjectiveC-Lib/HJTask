//
//  HJTaskProtocol.h
//  HJTask
//
//  Created by navy on 2020/12/30.
//  Copyright © 2020 navy. All rights reserved.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// How a task ended.
typedef NS_ENUM(NSInteger, HJTaskStage) {
    HJTaskStageCancelled = 0,
    HJTaskStageFinished  = 1, /// ran and succeeded or failed (see error).
    HJTaskStageRejected  = 2, /// never ran: the task was still running from an earlier submission (HJTaskErrorBusy),
                              /// or there was no task (HJTaskErrorInvalidTask).
};

FOUNDATION_EXPORT NSErrorDomain const HJTaskErrorDomain;

typedef NS_ERROR_ENUM(HJTaskErrorDomain, HJTaskError) {
    /// The task was cancelled (cancelWithKey:, cancelAll, replaced by a task with the same key,
    /// background time expired, or the manager was deallocated).
    HJTaskErrorCancelled = 1,
    /// The task object was submitted again before its previous run ended. Nothing was started.
    HJTaskErrorBusy      = 2,
    /// nil was submitted instead of a task (from Objective-C). Nothing was started.
    HJTaskErrorInvalidTask = 3,
};

/// Identifies a task inside a HJTaskManager. Any non-empty string is a valid key.
/// Tasks submitted with the same key replace each other.
typedef NSString * HJTaskKey;

#pragma mark - Callbacks of HJTaskManager

/// progress: progress of the task, nil if unknown.
typedef void (NS_SWIFT_SENDABLE ^HJTaskProgressBlock)(HJTaskKey key, NSProgress * _Nullable progress);

/// stage HJTaskStageCancelled comes with an HJTaskErrorCancelled error, HJTaskStageRejected with an
/// HJTaskErrorBusy or HJTaskErrorInvalidTask error; neither has a callbackInfo. callbackInfo is the value the task ended with
/// (see HJTaskCompletionHandler).
typedef void (NS_SWIFT_SENDABLE ^HJTaskCompletionBlock)(HJTaskKey key,
                                                        HJTaskStage stage,
                                                        id NS_SWIFT_SENDABLE _Nullable callbackInfo,
                                                        NSError * _Nullable error);

#pragma mark - Task

/// Called by a task to report its progress.
typedef void (NS_SWIFT_SENDABLE ^HJTaskProgressHandler)(NSProgress * _Nullable progress);

/// Called once by a task when it ends: a result (callbackInfo) or an error.
/// callbackInfo is handed to another thread (the callback queue), so it must be safe to share:
/// an immutable value (NSString, NSNumber, NSData, an immutable collection of such...). In Swift
/// it is `(any Sendable)?`.
typedef void (NS_SWIFT_SENDABLE ^HJTaskCompletionHandler)(id NS_SWIFT_SENDABLE _Nullable callbackInfo, NSError * _Nullable error);

/// A task run by HJTaskManager. Subclass HJBaseTask, or implement the protocol yourself.
///
/// The task implements startTask / cancelTask, reports progress through taskProgress and calls
/// taskCompletion once when it ends. startTask and cancelTask of one task are called one after
/// the other on a background queue, never at the same time; the properties are set and read from
/// other threads, so they must be thread safe (atomic).
///
/// startTask must return soon: start the work on another queue or with an asynchronous API. Work done
/// inside startTask cannot be stopped: cancelTask (and with it the cancelled completion, also when the
/// background time expires) waits until startTask returns. It also blocks a thread for each running
/// task: many of them, with no maxConcurrentTaskCount, can use up the threads of the process and hold up
/// unrelated work. A task that has to block needs a maxConcurrentTaskCount.
///
/// cancelTask must return soon too: the cancelled completion comes after it. When the background time is
/// up, the process may be suspended a few seconds later. What has not been delivered by then waits until
/// the process runs again, and is lost if the system ends it (usual for an app extension).
///
/// In Swift, in a target whose default actor isolation is MainActor, declare the class nonisolated:
/// startTask and cancelTask are not called on the main thread.
///
/// Capture the progress and completion blocks in startTask before starting asynchronous work.
/// Each block belongs to that submission. If the object is reused, its properties hold the
/// new submission's blocks.
///
/// HJTaskManager reports cancellation after cancelTask returns and ignores callbacks from the
/// cancelled submission. A task cancelled before it starts, or after it called its completion
/// block, gets no cancelTask.
@protocol HJTaskProtocol <NSObject>
/// Tasks with the same key replace each other in a HJTaskManager. HJTaskManager sets a unique key
/// on a task submitted without one.
@property (copy, nullable) HJTaskKey taskKey;
/// Set by HJTaskManager before startTask, nil once the task ended.
@property (copy, nullable) HJTaskProgressHandler taskProgress;
/// Set by HJTaskManager before startTask, nil once the task ended. Call it once when the task ends.
/// Only for HJTaskManager to set: a task whose taskCompletion is not nil counts as running, so if you
/// set one yourself, every submission of the task is rejected with HJTaskErrorBusy.
@property (copy, nullable) HJTaskCompletionHandler taskCompletion;

- (void)startTask;
- (void)cancelTask;

@optional
/// Keep running for a while when the app goes to the background (iOS, tvOS), until completion has
/// been called or the time is up (the task is then cancelled). Default: NO.
/// The time is requested right before startTask, whether the app is in the foreground or not. A task
/// waiting for a slot has none and does not keep the app running. When the time of a running task is up
/// in the background, the tasks of the same manager that have this set and still wait do not start:
/// in an app they start once it is back in the foreground, in an app extension they are cancelled too.
/// In an app extension the time comes from -[NSProcessInfo performExpiringActivityWithReason:usingBlock:].
/// If the system grants none, the task runs without it, and the extension can be suspended or
/// terminated before the task ends.
/// Has no effect on macOS and on watchOS: the task runs without background time.
@property (readonly) BOOL taskAllowBackground;
@end

/// A base class for tasks: stores the HJTaskProtocol properties. Subclasses override startTask /
/// cancelTask (the implementations here do nothing). Its properties are atomic.
@interface HJBaseTask : NSObject <HJTaskProtocol>
@property (copy, nullable) HJTaskKey taskKey;
@property (copy, nullable) HJTaskProgressHandler taskProgress;
@property (copy, nullable) HJTaskCompletionHandler taskCompletion;
/// Default: NO.
@property (assign) BOOL taskAllowBackground;

- (void)startTask;
- (void)cancelTask;
@end

NS_ASSUME_NONNULL_END
