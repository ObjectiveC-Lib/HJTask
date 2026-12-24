//
//  HJTaskOperation.m
//  HJTask
//
//  Created by navy on 2019/3/13.
//  Copyright © 2019 navy. All rights reserved.
//

#import "HJTaskOperation.h"
#import <os/lock.h>
#import <stdatomic.h>

#if HJ_TASK_BACKGROUND_TASK
#import <UIKit/UIKit.h>
#import "HJTaskExpiringActivity.h"
#endif

static _Atomic uint64_t HJSubmissionCount;
uint64_t HJTaskNextSubmissionNumber(void) { return atomic_fetch_add(&HJSubmissionCount, 1) + 1; }
uint64_t HJTaskLastSubmissionNumber(void) { return atomic_load(&HJSubmissionCount); }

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
/// Not in an app extension. performSelector: the library also has to compile for extensions.
static UIApplication *HJSharedApplication(void) {
    if (![UIApplication respondsToSelector:@selector(sharedApplication)]) return nil;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wundeclared-selector"
    return [UIApplication performSelector:@selector(sharedApplication)];
#pragma clang diagnostic pop
}

/// The background times of the app that run out together: UIKit calls one handler for each task, one
/// after the other. Shared by the tasks that got their time since the last expiration.
@interface HJTaskAppExpiration : NSObject
+ (instancetype)next;
- (NSHashTable *)managers;
@end

@implementation HJTaskAppExpiration {
    NSUInteger _foregroundGeneration;
    NSHashTable *_managers;  // accessed on the main thread, holds managers weakly
}

static os_unfair_lock HJAppExpirationLock = OS_UNFAIR_LOCK_INIT;
// All three are guarded by HJAppExpirationLock.
static NSUInteger HJForegroundGeneration;
static HJTaskAppExpiration *HJForegroundExpiration;
static HJTaskAppExpiration *HJNextAppExpiration;

/// The one that a background time that begins now belongs to.
+ (instancetype)next {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(appWillEnterForeground:)
                                                   name:UIApplicationWillEnterForegroundNotification object:nil];
    });
    os_unfair_lock_lock(&HJAppExpirationLock);
    HJTaskAppExpiration *next = HJNextAppExpiration;
    os_unfair_lock_unlock(&HJAppExpirationLock);
    if (next) return next;
    HJTaskAppExpiration *created = [self new];
    os_unfair_lock_lock(&HJAppExpirationLock);
    if (!HJNextAppExpiration) {
        created->_foregroundGeneration = HJForegroundGeneration;
        HJNextAppExpiration = created;
    }
    next = HJNextAppExpiration;
    os_unfair_lock_unlock(&HJAppExpirationLock);
    return next;
}

- (instancetype)init {
    if (self = [super init]) {
        _managers = [NSHashTable hashTableWithOptions:NSPointerFunctionsWeakMemory |
                                                     NSPointerFunctionsObjectPointerPersonality];
    }
    return self;
}

+ (void)appWillEnterForeground:(NSNotification *)notification {
    HJTaskAppExpiration *expiration = [self new];
    os_unfair_lock_lock(&HJAppExpirationLock);
    expiration->_foregroundGeneration = ++HJForegroundGeneration;
    HJForegroundExpiration = expiration;
    HJNextAppExpiration = expiration;
    os_unfair_lock_unlock(&HJAppExpirationLock);
}

/// It has begun: a task that gets its time from now on belongs to another one.
- (NSHashTable *)managers {
    os_unfair_lock_lock(&HJAppExpirationLock);
    // After returning to the foreground, all surviving times and times granted
    // before the first expiration belong to the same group.
    HJTaskAppExpiration *expiration = _foregroundGeneration == HJForegroundGeneration
        ? self : HJForegroundExpiration;
    if (HJNextAppExpiration == expiration) HJNextAppExpiration = nil;
    os_unfair_lock_unlock(&HJAppExpirationLock);
    return expiration->_managers;
}

@end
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
    BOOL _backgroundExpired;  // the background time ran out, maybe before the ID or activity is set
    BOOL _taskStarted;  // startTask called; only used on _taskQueue
    // shouldStartTask is asked or has said NO: a new -start goes on. Meanwhile isExecuting stays YES,
    // which does not matter: the operation is in no NSOperationQueue.
    BOOL _askingToStart;
#if HJ_TASK_BACKGROUND_TASK
    // One of the two, for a task with taskAllowBackground.
    UIBackgroundTaskIdentifier _backgroundTaskID;    // in an app
    HJTaskExpiringActivity *_backgroundActivity;     // in an app extension
    HJTaskAppExpiration *_appExpiration;             // in an app: set once the time has been given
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
    [_backgroundActivity end];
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

- (BOOL)allowsBackground {
    os_unfair_lock_lock(&_lock);
    id<HJTaskProtocol> task = _task;
    os_unfair_lock_unlock(&_lock);
    return [task respondsToSelector:@selector(taskAllowBackground)] && task.taskAllowBackground;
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
    [self beginBackgroundTaskIfNeeded];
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
    NS_VALID_UNTIL_END_OF_SCOPE __unused HJTaskProgressHandler progress = nil;  // only kept, never read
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

- (void)beginBackgroundTaskIfNeeded {
#if HJ_TASK_BACKGROUND_TASK
    if (!self.allowsBackground) return;
    __weak typeof(self) weakSelf = self;
    if (HJTaskExpiringActivity.isAppExtension) {
        HJTaskExpiringActivity *activity = [HJTaskExpiringActivity beginWithExpirationHandler:^dispatch_block_t(NSHashTable *managers, uint64_t lastSubmission) {
            return [weakSelf prepareExpirationWithManagers:managers lastSubmission:lastSubmission inExtension:YES];
        }];
        os_unfair_lock_lock(&_lock);
        BOOL ended = _backgroundExpired || _cancellationRequested;
        if (!ended) _backgroundActivity = activity;
        os_unfair_lock_unlock(&_lock);
        if (ended) [activity end];
        return;
    }

    UIApplication *app = HJSharedApplication();
    if (!app) return;
    
    UIBackgroundTaskIdentifier taskID = [app beginBackgroundTaskWithExpirationHandler:^{
        // Outside the background the process is not about to be suspended: nothing has to wait.
        BOOL inBackground = HJSharedApplication().applicationState == UIApplicationStateBackground;
        dispatch_block_t deliver = [weakSelf prepareExpirationWithManagers:inBackground ? [weakSelf appExpiration].managers : nil
                                                            lastSubmission:HJTaskLastSubmissionNumber()
                                                               inExtension:NO];
        if (deliver) deliver();
    }];
    if (taskID == UIBackgroundTaskInvalid) return;  // no background time: the task runs without it

    // Asked for now, not before the time was: an expiration handled in between was not of this time,
    // and has scanned the manager already.
    HJTaskAppExpiration *expiration = [HJTaskAppExpiration next];
    os_unfair_lock_lock(&_lock);
    _appExpiration = expiration;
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
/// The expiration that the time of this task belongs to. The time can be up before it is set.
- (HJTaskAppExpiration *)appExpiration {
    os_unfair_lock_lock(&_lock);
    HJTaskAppExpiration *expiration = _appExpiration;
    os_unfair_lock_unlock(&_lock);
    return expiration ?: [HJTaskAppExpiration next];
}

/// Called by UIKit on the main thread, or by HJTaskExpiringActivity on any thread.
/// managers: nil if the tasks waiting for a slot are not affected.
- (dispatch_block_t)prepareExpirationWithManagers:(NSHashTable *)managers lastSubmission:(uint64_t)lastSubmission inExtension:(BOOL)inExtension {
    os_unfair_lock_lock(&_lock);
    _backgroundExpired = YES;
    BOOL claimed = !_completed && !_cancellationRequested;
    if (claimed) _cancellationRequested = YES;
    os_unfair_lock_unlock(&_lock);
    dispatch_block_t classify = nil;
    if (managers && _prepareBackgroundExpiration) classify = _prepareBackgroundExpiration(managers, lastSubmission, inExtension);
    return ^{
        if (classify) classify();
        if (claimed) [self deliverCancellation];
        [self endBackgroundTask];
    };
}
#endif

- (void)endBackgroundTask {
#if HJ_TASK_BACKGROUND_TASK
    os_unfair_lock_lock(&_lock);
    HJTaskExpiringActivity *activity = _backgroundActivity;
    _backgroundActivity = nil;
    os_unfair_lock_unlock(&_lock);
    [activity end];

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
