//
//  HJTaskOperation.m
//  HJTask
//
//  Created by navy on 2019/3/13.
//  Copyright © 2019 navy. All rights reserved.
//

#import "HJTaskOperation.h"
#import <os/lock.h>

#if __has_include(<UIKit/UIKit.h>) && !TARGET_OS_WATCH
#import <UIKit/UIKit.h>
#define HJ_TASK_BACKGROUND_TASK 1
#else
#define HJ_TASK_BACKGROUND_TASK 0
#endif

NSError *HJTaskMakeError(HJTaskError code, NSString *description) {
    return [NSError errorWithDomain:HJTaskErrorDomain
                               code:code
                           userInfo:@{ NSLocalizedDescriptionKey : description }];
}

/// Runs block on queue at qos, whatever the quality of service of the caller.
static void HJTaskAsync(dispatch_queue_t queue, qos_class_t qos, dispatch_block_t block) {
    dispatch_async(queue, dispatch_block_create_with_qos_class(DISPATCH_BLOCK_ENFORCE_QOS_CLASS, qos, 0, block));
}

#if HJ_TASK_BACKGROUND_TASK
/// Returns nil in App Extension.
static UIApplication *HJSharedApplication(void) {
    static BOOL isAppExtension = NO;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        Class cls = NSClassFromString(@"UIApplication");
        if (!cls || ![cls respondsToSelector:@selector(sharedApplication)]) isAppExtension = YES;
        if ([[[NSBundle mainBundle] bundlePath] hasSuffix:@".appex"]) isAppExtension = YES;
    });
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wundeclared-selector"
    return isAppExtension ? nil : [UIApplication performSelector:@selector(sharedApplication)];
#pragma clang diagnostic pop
}
#endif

@implementation HJTaskOperation {
    // Guards the ivars below. Never held while calling out (KVO, task, blocks), or releasing a block
    // or the task.
    os_unfair_lock _lock;
    BOOL _startCalled;
    BOOL _executing;
    BOOL _finished;
    BOOL _cancellationRequested;
    BOOL _completionQueued;
    BOOL _completed;
    BOOL _backgroundExpired;  // the background time ran out, maybe before _backgroundTaskID is set
    BOOL _taskStarted;  // startTask called; only used on _taskQueue
    // shouldStartTask is asked or has said NO: a new -start goes on. Meanwhile isExecuting stays YES,
    // which does not matter: the operation is in no NSOperationQueue.
    BOOL _askingToStart;
#if HJ_TASK_BACKGROUND_TASK
    UIBackgroundTaskIdentifier _backgroundTaskID;
#endif
    
    id<HJTaskProtocol> _task;  // nil once completed
    dispatch_queue_t _taskQueue;
    qos_class_t _taskQoS;  // set with _taskQueue
    HJTaskProgressHandler _progress;
    HJTaskOperationCompletion _completion;
}

- (instancetype)initWithKey:(HJTaskKey)key
                       task:(id<HJTaskProtocol>)task
                   progress:(HJTaskProgressHandler)progress
                 completion:(HJTaskOperationCompletion)completion {
    self = [super init];
    if (!self) return nil;
    
    _lock = OS_UNFAIR_LOCK_INIT;
    _key = [key copy];
    self.name = _key;  // shows the task in the debugger and Instruments
    _task = task;
    _progress = [progress copy];
    _completion = [completion copy];
#if HJ_TASK_BACKGROUND_TASK
    _backgroundTaskID = UIBackgroundTaskInvalid;
#endif
    __weak typeof(self) weakSelf = self;
    task.taskProgress = ^(NSProgress *progress) {
        [weakSelf reportProgress:progress];
    };
    task.taskCompletion = ^(id callbackInfo, NSError *error) {
        [weakSelf enqueueCompletionWithInfo:callbackInfo error:error];
    };
    
    return self;
}

- (void)dealloc {
#if HJ_TASK_BACKGROUND_TASK
    // Normally ended already, see -endBackgroundTask.
    if (_backgroundTaskID != UIBackgroundTaskInvalid) {
        [HJSharedApplication() endBackgroundTask:_backgroundTaskID];
    }
#endif
}

#pragma mark - State

- (BOOL)isRunningTask:(id<HJTaskProtocol>)task {
    os_unfair_lock_lock(&_lock);
    BOOL result = task && _task == task;
    os_unfair_lock_unlock(&_lock);
    return result;
}

- (BOOL)isExecuting {
    os_unfair_lock_lock(&_lock);
    BOOL executing = _executing;
    os_unfair_lock_unlock(&_lock);
    return executing;
}

- (BOOL)isFinished {
    os_unfair_lock_lock(&_lock);
    BOOL finished = _finished;
    os_unfair_lock_unlock(&_lock);
    return finished;
}

- (BOOL)isAsynchronous {
    return YES;
}

+ (BOOL)automaticallyNotifiesObserversForKey:(NSString *)key {
    if ([key isEqualToString:@"isExecuting"] || [key isEqualToString:@"isFinished"]) {
        return NO;
    }
    return [super automaticallyNotifiesObserversForKey:key];
}

#pragma mark - Override NSOperation

- (void)start {
    os_unfair_lock_lock(&_lock);
    BOOL alreadyStarted = _startCalled;
    _startCalled = YES;
    // A task that shouldStartTask has held back asks again (otherwise this does nothing).
    BOOL askAgain = alreadyStarted && _askingToStart && !_cancellationRequested;
    if (askAgain) _askingToStart = NO;
    dispatch_queue_t startedQueue = _taskQueue;
    qos_class_t startedQoS = _taskQoS;
    os_unfair_lock_unlock(&_lock);
    if (alreadyStarted) {
        if (askAgain) HJTaskAsync(startedQueue, startedQoS, ^{ [self startTaskIfNeeded]; });
        return;
    }

    // Until shouldStartTask gives the quality of service to run at.
    qos_class_t qos = qos_class_self();
    dispatch_queue_t queue = dispatch_queue_create("com.hj.task.task",
        dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, qos, 0));
    // Cancellation can enqueue work as soon as isExecuting changes. Wait until KVO is done.
    dispatch_suspend(queue);
    [self willChangeValueForKey:@"isExecuting"];
    os_unfair_lock_lock(&_lock);
    BOOL shouldStart = !_cancellationRequested;
    if (shouldStart) {
        _taskQueue = queue;
        _taskQoS = qos;
        _executing = YES;
    }
    os_unfair_lock_unlock(&_lock);
    [self didChangeValueForKey:@"isExecuting"];

    if (shouldStart) {
        HJTaskAsync(queue, qos, ^{ [self startTaskIfNeeded]; });
    } else {
        // Cancellation already owns the delivery, even if the operation queue gets here first.
        [self finish];
    }
    dispatch_resume(queue);
}

- (void)cancel {
    if ([self requestCancellation]) [self deliverCancellation];
}

- (BOOL)requestCancellation {
    os_unfair_lock_lock(&_lock);
    BOOL accepted = !_completed && !_cancellationRequested;
    if (accepted) _cancellationRequested = YES;
    os_unfair_lock_unlock(&_lock);
    return accepted;
}

- (void)deliverCancellation {
    os_unfair_lock_lock(&_lock);
    // Does not change any more: once the cancellation is requested, -start sets no queue.
    dispatch_queue_t queue = _taskQueue;
    qos_class_t qos = _taskQoS;
    os_unfair_lock_unlock(&_lock);
    [super cancel];

    if (!queue) {
        [self completeWithStage:HJTaskStageCancelled callbackInfo:nil error:nil finishOperation:NO];
        return;
    }

    HJTaskAsync(queue, qos, ^{
        os_unfair_lock_lock(&self->_lock);
        BOOL taskEnded = self->_completionQueued;
        os_unfair_lock_unlock(&self->_lock);
        // A task that already called its completion has no work left to stop.
        if (self->_taskStarted && !taskEnded) {
            @autoreleasepool {
                [self->_task cancelTask];
            }
        }
        [self completeWithStage:HJTaskStageCancelled callbackInfo:nil error:nil finishOperation:YES];
    });
}

#pragma mark - Private

/// Runs on _taskQueue.
- (void)startTaskIfNeeded {
    // When this returns early, the block enqueued by -cancel completes the operation.
    if (_taskStarted || self.shouldNotStartTask) return;
    if (_shouldStartTask) {
        os_unfair_lock_lock(&_lock);
        _askingToStart = YES;
        os_unfair_lock_unlock(&_lock);
        qos_class_t qos = QOS_CLASS_UNSPECIFIED;
        if (!_shouldStartTask(self, &qos)) return;
        os_unfair_lock_lock(&_lock);
        _askingToStart = NO;
        // Changed since this queue was made: the task goes on, and stays, on one at the new QoS.
        // Nothing waits on this one: the task has not been told to cancel, nor called its completion,
        // and has no background time yet. Everything later reads _taskQueue under the lock.
        dispatch_queue_t newQueue = nil;
        if (qos != QOS_CLASS_UNSPECIFIED && qos != _taskQoS
            && !_cancellationRequested && !_completionQueued && !_completed) {
            newQueue = dispatch_queue_create("com.hj.task.task",
                dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, qos, 0));
            _taskQueue = newQueue;
            _taskQoS = qos;
        }
        os_unfair_lock_unlock(&_lock);
        if (newQueue) {
            HJTaskAsync(newQueue, qos, ^{ [self startConfirmedTask]; });
            return;
        }
    }
    [self startConfirmedTask];
}

/// Runs on _taskQueue.
- (void)startConfirmedTask {
    if (self.shouldNotStartTask) return;
    [self beginBackgroundTaskIfNeeded:_task];
    // Cancelled or expired in the meantime.
    if (self.shouldNotStartTask) return;
    _taskStarted = YES;
    @autoreleasepool {
        [_task startTask];
    }
}

- (BOOL)shouldNotStartTask {
    os_unfair_lock_lock(&_lock);
    BOOL result = _cancellationRequested || _backgroundExpired;
    os_unfair_lock_unlock(&_lock);
    return result;
}

- (void)reportProgress:(NSProgress *)progress {
    os_unfair_lock_lock(&_lock);
    HJTaskProgressHandler block = (_completed || _cancellationRequested) ? nil : _progress;
    os_unfair_lock_unlock(&_lock);
    if (block) block(progress);
}

- (void)enqueueCompletionWithInfo:(id)callbackInfo error:(NSError *)error {
    os_unfair_lock_lock(&_lock);
    dispatch_queue_t queue = _taskQueue;
    qos_class_t qos = _taskQoS;
    BOOL shouldEnqueue = queue && !_completionQueued && !_completed && !_cancellationRequested;
    if (shouldEnqueue) _completionQueued = YES;
    os_unfair_lock_unlock(&_lock);
    if (!shouldEnqueue) return;

    // The task can invoke its completion inline. Keep the task and its concurrency slot
    // occupied until startTask (or cancelTask) returns to this serial queue.
    HJTaskAsync(queue, qos, ^{
        [self completeWithStage:HJTaskStageFinished callbackInfo:callbackInfo error:error finishOperation:YES];
    });
}

/// Frees the concurrency slot. The background task goes on until the result is delivered.
- (void)finish {
    [self willChangeValueForKey:@"isExecuting"];
    [self willChangeValueForKey:@"isFinished"];
    os_unfair_lock_lock(&_lock);
    _executing = NO;
    _finished = YES;
    os_unfair_lock_unlock(&_lock);
    [self didChangeValueForKey:@"isFinished"];
    [self didChangeValueForKey:@"isExecuting"];
}

- (void)completeWithStage:(HJTaskStage)stage
             callbackInfo:(id)callbackInfo
                    error:(NSError *)error
          finishOperation:(BOOL)finishOperation {
    // Released when this method returns, after the unlock: these can be the last references to the
    // task and other objects of the caller, whose dealloc can call back into the operation.
    NS_VALID_UNTIL_END_OF_SCOPE HJTaskProgressHandler progress = nil;
    NS_VALID_UNTIL_END_OF_SCOPE id<HJTaskProtocol> task = nil;
    os_unfair_lock_lock(&_lock);
    if (_completed || (stage == HJTaskStageFinished && _cancellationRequested)) {
        os_unfair_lock_unlock(&_lock);
        return;
    }
    _completed = YES;
    HJTaskOperationCompletion completion = _completion;
    _completion = nil;
    progress = _progress;
    _progress = nil;
    task = _task;
    _task = nil;
    os_unfair_lock_unlock(&_lock);

    if (stage == HJTaskStageCancelled) {
        error = HJTaskMakeError(HJTaskErrorCancelled, @"HJTask cancelled");
    }

    task.taskProgress = nil;
    task.taskCompletion = nil;
    if (finishOperation) [self finish];
    if (completion) {
        @autoreleasepool {
            completion(stage, callbackInfo, error);
        }
    } else {
        [self endBackgroundTask];
    }
}

#pragma mark - Background task

- (void)beginBackgroundTaskIfNeeded:(id<HJTaskProtocol>)task {
#if HJ_TASK_BACKGROUND_TASK
    if (![task respondsToSelector:@selector(taskAllowBackground)] || !task.taskAllowBackground) return;
    UIApplication *app = HJSharedApplication();
    if (!app) return;
    
    __weak typeof(self) weakSelf = self;
    UIBackgroundTaskIdentifier taskID = [app beginBackgroundTaskWithExpirationHandler:^{
        [weakSelf backgroundTaskExpired];
    }];
    if (taskID == UIBackgroundTaskInvalid) return;  // no background time: the task runs without it

    os_unfair_lock_lock(&_lock);
    BOOL expired = _backgroundExpired;
    BOOL cancelled = _cancellationRequested;
    if (!expired) _backgroundTaskID = taskID;
    os_unfair_lock_unlock(&_lock);
    if (expired) {
        // The expiration handler ran before there was an ID to end.
        [app endBackgroundTask:taskID];
    } else if (cancelled) {
        [self endBackgroundTask];
    }
#endif
}

#if HJ_TASK_BACKGROUND_TASK
/// Called by UIKit on the main thread.
- (void)backgroundTaskExpired {
    os_unfair_lock_lock(&_lock);
    _backgroundExpired = YES;
    os_unfair_lock_unlock(&_lock);
    [self cancel];
    // The expiration handler has to end the background task before it returns.
    [self endBackgroundTask];
}
#endif

- (void)endBackgroundTask {
#if HJ_TASK_BACKGROUND_TASK
    if (!NSThread.isMainThread) {
        os_unfair_lock_lock(&_lock);
        BOOL needed = _backgroundTaskID != UIBackgroundTaskInvalid;
        os_unfair_lock_unlock(&_lock);
        // Always ended on the main thread, where the expiration handler runs. Otherwise the handler
        // could find the ID cleared and return before UIKit got the end from the other thread.
        if (needed) dispatch_async(dispatch_get_main_queue(), ^{ [self endBackgroundTask]; });
        return;
    }
    os_unfair_lock_lock(&_lock);
    UIBackgroundTaskIdentifier taskID = _backgroundTaskID;
    _backgroundTaskID = UIBackgroundTaskInvalid;
    os_unfair_lock_unlock(&_lock);
    if (taskID != UIBackgroundTaskInvalid) {
        [HJSharedApplication() endBackgroundTask:taskID];
    }
#endif
}

- (NSString *)description {
    return [NSString stringWithFormat:@"<%@: %p key:%@ executing:%@ finished:%@ cancelled:%@>",
            self.class, self, _key,
            self.isExecuting ? @"YES" : @"NO",
            self.isFinished ? @"YES" : @"NO",
            self.isCancelled ? @"YES" : @"NO"];
}

@end
