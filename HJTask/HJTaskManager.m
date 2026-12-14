//
//  HJTaskManager.m
//  HJTask
//
//  Created by navy on 2021/1/4.
//  Copyright © 2021 navy. All rights reserved.
//

#import "HJTaskManager.h"
#import <os/lock.h>
#import "HJTaskOperation.h"

/// Delivers progress on a queue, at most one pending delivery at a time (the latest progress wins).
@interface HJTaskProgressRelay : NSObject
- (instancetype)initWithKey:(HJTaskKey)key queue:(dispatch_queue_t)queue block:(HJTaskProgressBlock)block;
- (void)report:(nullable NSProgress *)progress;
/// Drops the reports from now on: called before the completion is enqueued, so it comes last.
- (void)close;
@end

@implementation HJTaskProgressRelay {
    os_unfair_lock _lock;
    HJTaskKey _key;
    dispatch_queue_t _queue;
    HJTaskProgressBlock _block;
    NSProgress *_latest;
    BOOL _scheduled;
    BOOL _closed;
}

- (instancetype)initWithKey:(HJTaskKey)key queue:(dispatch_queue_t)queue block:(HJTaskProgressBlock)block {
    if (self = [super init]) {
        _lock = OS_UNFAIR_LOCK_INIT;
        _key = [key copy];
        _queue = queue;
        _block = [block copy];
    }
    return self;
}

- (void)report:(NSProgress *)progress {
    // Released when this method returns, after the unlock: its dealloc can run code of the task,
    // which can report again.
    NS_VALID_UNTIL_END_OF_SCOPE NSProgress *replaced = nil;
    os_unfair_lock_lock(&_lock);
    if (_closed) {
        os_unfair_lock_unlock(&_lock);
        return;
    }
    replaced = _latest;
    _latest = progress;
    if (!_scheduled) {
        _scheduled = YES;
        // Enqueued under the lock: once -close returns, no delivery can be enqueued after it.
        dispatch_async(_queue, ^{
            os_unfair_lock_lock(&self->_lock);
            NSProgress *latest = self->_latest;
            self->_latest = nil;
            self->_scheduled = NO;
            os_unfair_lock_unlock(&self->_lock);
            self->_block(self->_key, latest);
        });
    }
    os_unfair_lock_unlock(&_lock);
}

- (void)close {
    os_unfair_lock_lock(&_lock);
    _closed = YES;
    os_unfair_lock_unlock(&_lock);
}

@end

@interface HJTaskCancellationToken ()
- (BOOL)registerOperation:(HJTaskOperation *)operation;
- (BOOL)isCancelled;
@end

@implementation HJTaskCancellationToken {
    os_unfair_lock _lock;
    NSHashTable<HJTaskOperation *> *_operations;
    BOOL _cancelled;
}

- (instancetype)init {
    if (self = [super init]) {
        _lock = OS_UNFAIR_LOCK_INIT;
        _operations = [NSHashTable weakObjectsHashTable];
    }
    return self;
}

- (BOOL)registerOperation:(HJTaskOperation *)operation {
    os_unfair_lock_lock(&_lock);
    BOOL accepted = !_cancelled;
    if (accepted) [_operations addObject:operation];
    os_unfair_lock_unlock(&_lock);
    return accepted;
}

- (BOOL)isCancelled {
    os_unfair_lock_lock(&_lock);
    BOOL cancelled = _cancelled;
    os_unfair_lock_unlock(&_lock);
    return cancelled;
}

- (void)cancel {
    os_unfair_lock_lock(&_lock);
    _cancelled = YES;
    NSArray<HJTaskOperation *> *operations = _operations.allObjects;
    [_operations removeAllObjects];
    os_unfair_lock_unlock(&_lock);
    for (HJTaskOperation *operation in operations) {
        [operation cancel];
    }
}

@end

static qos_class_t HJQoSClass(NSQualityOfService qualityOfService) {
    switch (qualityOfService) {
        case NSQualityOfServiceUserInteractive: return QOS_CLASS_USER_INTERACTIVE;
        case NSQualityOfServiceUserInitiated: return QOS_CLASS_USER_INITIATED;
        case NSQualityOfServiceUtility: return QOS_CLASS_UTILITY;
        case NSQualityOfServiceBackground: return QOS_CLASS_BACKGROUND;
        case NSQualityOfServiceDefault: return QOS_CLASS_DEFAULT;  // what an NSOperationQueue runs at with it
        default: return QOS_CLASS_UNSPECIFIED;  // keeps the one the task has
    }
}

@implementation HJTaskManager {
    // Guards the ivars below. Never held while calling out, or releasing an object of the caller.
    os_unfair_lock _lock;
    // The latest operation of each key. Removed only when the operation completes, however it ends.
    NSMutableDictionary<HJTaskKey, HJTaskOperation *> *_operations;
    dispatch_queue_t _callbackQueue;        // as set
    dispatch_queue_t _serialCallbackQueue;  // serial, targets _callbackQueue
    
    // Waiting for a slot, in submission order. Kept out of _operationQueue, which holds a cancelled
    // operation until it has a slot for it.
    NSMutableOrderedSet<HJTaskOperation *> *_waiting;
    NSMutableSet<HJTaskOperation *> *_running;  // takes a slot: started, not completed
    uint64_t _lastSubmissionNumber;
    NSUInteger _scheduledStarts;                // -startNextOperation calls enqueued and not run yet
    NSInteger _maxConcurrentTaskCount;          // 0: no limit

    NSQualityOfService _qualityOfService;  // as set; the tasks get it when their slot is confirmed
    // Held by -setQualityOfService: only, around both steps: _operationQueue ends up with the last value.
    os_unfair_lock _qualityOfServiceSetterLock;
    NSOperationQueue *_operationQueue;  // runs -startNextOperation, no limit of its own
}

- (instancetype)init {
    if (self = [super init]) {
        _lock = OS_UNFAIR_LOCK_INIT;
        _qualityOfServiceSetterLock = OS_UNFAIR_LOCK_INIT;
        _operations = [NSMutableDictionary dictionary];
        _waiting = [NSMutableOrderedSet orderedSet];
        _running = [NSMutableSet set];
        _callbackQueue = dispatch_get_main_queue();
        _serialCallbackQueue = _callbackQueue;
        _operationQueue = [NSOperationQueue new];
        _operationQueue.name = @"com.hj.task";
        _qualityOfService = NSQualityOfServiceUtility;
        _operationQueue.qualityOfService = _qualityOfService;
    }
    return self;
}

- (void)dealloc {
    // Nothing else uses the manager now, and the completions cannot reach it any more.
    for (HJTaskOperation *operation in _waiting) [operation cancel];
    for (HJTaskOperation *operation in _running) [operation cancel];
}

#pragma mark - Settings

- (NSInteger)maxConcurrentTaskCount {
    os_unfair_lock_lock(&_lock);
    NSInteger count = _maxConcurrentTaskCount;
    os_unfair_lock_unlock(&_lock);
    return count;
}

- (void)setMaxConcurrentTaskCount:(NSInteger)count {
    os_unfair_lock_lock(&_lock);
    _maxConcurrentTaskCount = MAX(count, 0);
    os_unfair_lock_unlock(&_lock);
    [self scheduleStarts];
}

- (NSQualityOfService)qualityOfService {
    os_unfair_lock_lock(&_lock);
    NSQualityOfService qualityOfService = _qualityOfService;
    os_unfair_lock_unlock(&_lock);
    return qualityOfService;
}

- (void)setQualityOfService:(NSQualityOfService)qualityOfService {
    os_unfair_lock_lock(&_qualityOfServiceSetterLock);
    os_unfair_lock_lock(&_lock);
    _qualityOfService = qualityOfService;
    os_unfair_lock_unlock(&_lock);
    // Runs the -startNextOperation calls. Set without _lock: it is no object of ours.
    _operationQueue.qualityOfService = qualityOfService;
    os_unfair_lock_unlock(&_qualityOfServiceSetterLock);
}

- (dispatch_queue_t)callbackQueue {
    os_unfair_lock_lock(&_lock);
    dispatch_queue_t queue = _callbackQueue;
    os_unfair_lock_unlock(&_lock);
    return queue;
}

- (void)setCallbackQueue:(dispatch_queue_t)callbackQueue {
    dispatch_queue_t queue = callbackQueue ?: dispatch_get_main_queue();
    // Released after the unlock.
    NS_VALID_UNTIL_END_OF_SCOPE dispatch_queue_t oldQueue = nil;
    NS_VALID_UNTIL_END_OF_SCOPE dispatch_queue_t oldSerial = nil;
    os_unfair_lock_lock(&_lock);
    // Set again: keep the serial queue, or the callbacks of earlier and later tasks could overlap.
    if (queue != _callbackQueue) {
        oldQueue = _callbackQueue;
        oldSerial = _serialCallbackQueue;
        _callbackQueue = queue;
        _serialCallbackQueue = queue == dispatch_get_main_queue()
            ? queue
            : dispatch_queue_create_with_target("com.hj.task.callback", DISPATCH_QUEUE_SERIAL, queue);
    }
    os_unfair_lock_unlock(&_lock);
}

#pragma mark - Tasks

- (HJTaskOperation *)operationForTask:(id<HJTaskProtocol>)task
                                 key:(HJTaskKey)key
                       callbackQueue:(dispatch_queue_t)callbackQueue
                            progress:(HJTaskProgressBlock)progress
                          completion:(HJTaskCompletionBlock)completion {
    HJTaskProgressRelay *relay = nil;
    HJTaskProgressHandler operationProgress = nil;
    if (progress) {
        relay = [[HJTaskProgressRelay alloc] initWithKey:key queue:callbackQueue block:progress];
        operationProgress = ^(NSProgress *taskProgress) {
            [relay report:taskProgress];
        };
    }
    
    // Set before the operation is added to the queue, so before it can complete.
    __block __weak HJTaskOperation *weakOperation = nil;
    __weak typeof(self) weakSelf = self;
    HJTaskOperationCompletion operationCompletion = ^(HJTaskStage stage, id callbackInfo, NSError *error) {
        HJTaskOperation *operation = weakOperation;
        if (operation) [weakSelf removeOperation:operation forKey:key];
        [relay close];
        if (completion) {
            dispatch_async(callbackQueue, ^{
                completion(key, stage, callbackInfo, error);
                // Not before: in the background the app could be suspended without calling completion.
                [operation endBackgroundTask];
            });
        } else {
            [operation endBackgroundTask];
        }
    };
    
    HJTaskOperation *operation = [[HJTaskOperation alloc] initWithKey:key
                                                                task:task
                                                            progress:operationProgress
                                                          completion:operationCompletion];
    weakOperation = operation;
    operation.shouldStartTask = ^BOOL(HJTaskOperation *startingOperation, qos_class_t *qos) {
        return [weakSelf confirmSlotOfOperation:startingOperation qos:qos];
    };
    return operation;
}

- (HJTaskKey)runTask:(id<HJTaskProtocol>)task
            progress:(HJTaskProgressBlock)progress
          completion:(HJTaskCompletionBlock)completion {
    return [self runTask:task progress:progress completion:completion cancellationToken:nil];
}

- (HJTaskKey)runTask:(id<HJTaskProtocol>)task
            progress:(HJTaskProgressBlock)progress
          completion:(HJTaskCompletionBlock)completion
   cancellationToken:(HJTaskCancellationToken *)cancellationToken {
    NSParameterAssert(task);
    os_unfair_lock_lock(&_lock);
    dispatch_queue_t callbackQueue = _serialCallbackQueue;
    os_unfair_lock_unlock(&_lock);

    HJTaskKey key;
    HJTaskOperation *operation = nil;
    @synchronized (task) {
        key = [task.taskKey copy] ?: @"";
        if (!task.taskCompletion) {
            if (key.length == 0) {
                key = [NSUUID UUID].UUIDString;
                task.taskKey = key;
            }
            operation = [self operationForTask:task key:key callbackQueue:callbackQueue
                                     progress:progress completion:completion];
        }
    }
    if (!operation) {
        // Still running from an earlier submission: its blocks would be replaced and its work mixed up.
        if (completion) {
            // A cancelled token comes first: the result does not depend on the task being busy.
            BOOL cancelled = cancellationToken.isCancelled;
            HJTaskStage stage = cancelled ? HJTaskStageCancelled : HJTaskStageRejected;
            NSError *error = cancelled
                ? HJTaskMakeError(HJTaskErrorCancelled, @"HJTask cancelled")
                : HJTaskMakeError(HJTaskErrorBusy, @"HJTask is already running");
            dispatch_async(callbackQueue, ^{
                completion(key, stage, nil, error);
            });
        }
        return key;
    }
    os_unfair_lock_lock(&_lock);
    // Publish the operation before a concurrent token cancellation can remove it.
    BOOL accepted = !cancellationToken || [cancellationToken registerOperation:operation];
    HJTaskOperation *previous = nil;
    if (accepted) {
        previous = _operations[key];
        // Before the newer one can start: from now on the older cannot end as finished.
        if (![previous requestCancellation]) previous = nil;
        _operations[key] = operation;
        operation.submissionNumber = ++_lastSubmissionNumber;
        [_waiting addObject:operation];
    }
    os_unfair_lock_unlock(&_lock);

    if (!accepted) {
        [operation cancel];
        return key;
    }
    [previous deliverCancellation];
    [self scheduleStarts];
    
    return key;
}

/// Schedules one -startNextOperation for each free slot that a waiting operation can take.
- (void)scheduleStarts {
    NSUInteger count = 0;
    os_unfair_lock_lock(&_lock);
    while (_scheduledStarts < _waiting.count && [self hasSlotWithCount:_running.count + _scheduledStarts]) {
        _scheduledStarts++;
        count++;
    }
    os_unfair_lock_unlock(&_lock);
    __weak typeof(self) weakSelf = self;
    for (NSUInteger i = 0; i < count; i++) {
        [_operationQueue addOperationWithBlock:^{ [weakSelf startNextOperation]; }];
    }
}

/// Runs on _operationQueue. The operation and its slot are taken only here: the limit may have been
/// lowered, or the operation cancelled, since the start was scheduled.
- (void)startNextOperation {
    HJTaskOperation *operation = nil;
    os_unfair_lock_lock(&_lock);
    _scheduledStarts--;
    if (_waiting.count > 0 && [self hasSlotWithCount:_running.count]) {
        operation = _waiting.firstObject;
        [_running addObject:operation];
        [_waiting removeObjectAtIndex:0];
    }
    os_unfair_lock_unlock(&_lock);
    [operation start];
}

/// The last check before startTask, on the queue of the task. If the limit has been lowered since the
/// operation took its slot, the slots left go to the tasks that have started and then to the ones
/// submitted first. An operation without one waits again, in its old place. With its slot, it gets the
/// quality of service it runs at: the task starts now.
- (BOOL)confirmSlotOfOperation:(HJTaskOperation *)operation qos:(qos_class_t *)qos {
    os_unfair_lock_lock(&_lock);
    BOOL confirmed = [_running containsObject:operation];
    if (confirmed && ![self hasSlotWithCount:_running.count - 1]) {
        NSUInteger count = 0;
        for (HJTaskOperation *other in _running) {
            if (other.slotConfirmed || other.submissionNumber < operation.submissionNumber) count++;
        }
        if (![self hasSlotWithCount:count]) {
            confirmed = NO;
            // No start to schedule: the operations counted above do that when they complete.
            [_running removeObject:operation];
            NSUInteger index = 0;
            while (index < _waiting.count && _waiting[index].submissionNumber < operation.submissionNumber) index++;
            [_waiting insertObject:operation atIndex:index];
        }
    }
    if (confirmed) {
        operation.slotConfirmed = YES;
        *qos = HJQoSClass(_qualityOfService);
    }
    os_unfair_lock_unlock(&_lock);
    return confirmed;
}

/// Call with the lock held.
- (BOOL)hasSlotWithCount:(NSUInteger)count {
    return _maxConcurrentTaskCount == 0 || count < (NSUInteger)_maxConcurrentTaskCount;
}

/// Called when the operation completes, however it ends: frees its key (unless a newer operation has
/// taken it) and its slot or its place among the waiting ones.
- (void)removeOperation:(HJTaskOperation *)operation forKey:(HJTaskKey)key {
    os_unfair_lock_lock(&_lock);
    if (_operations[key] == operation) {
        [_operations removeObjectForKey:key];
    }
    [_waiting removeObject:operation];
    [_running removeObject:operation];
    os_unfair_lock_unlock(&_lock);
    [self scheduleStarts];
}

- (void)runTask:(id<HJTaskProtocol>)task
completionHandler:(void (^)(id _Nullable, NSError * _Nullable))completionHandler {
    NSParameterAssert(completionHandler);
    [self runTask:task progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id callbackInfo, NSError *error) {
        completionHandler(callbackInfo, error);
    }];
}

- (void)runTask:(id<HJTaskProtocol>)task
cancellationToken:(HJTaskCancellationToken *)cancellationToken
completionHandler:(void (^)(id _Nullable, NSError * _Nullable))completionHandler {
    NSParameterAssert(completionHandler);
    [self runTask:task progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id callbackInfo, NSError *error) {
        completionHandler(callbackInfo, error);
    } cancellationToken:cancellationToken];
}

- (void)cancelWithKey:(HJTaskKey)key {
    if (key.length == 0) return;
    
    os_unfair_lock_lock(&_lock);
    HJTaskOperation *operation = _operations[key];
    os_unfair_lock_unlock(&_lock);
    
    [operation cancel];
}

- (void)cancelTask:(id<HJTaskProtocol>)task {
    if (!task) return;
    HJTaskKey key = task.taskKey;  // read outside the lock: it calls the task
    
    os_unfair_lock_lock(&_lock);
    HJTaskOperation *operation = key ? _operations[key] : nil;
    if (![operation isRunningTask:task]) {
        // The key was changed on the task after it was submitted.
        operation = nil;
        for (HJTaskOperation *candidate in _operations.objectEnumerator) {
            if ([candidate isRunningTask:task]) {
                operation = candidate;
                break;
            }
        }
    }
    os_unfair_lock_unlock(&_lock);
    
    [operation cancel];
}

- (NSUInteger)taskCount {
    os_unfair_lock_lock(&_lock);
    NSUInteger count = _operations.count;
    os_unfair_lock_unlock(&_lock);
    return count;
}

- (BOOL)containsTaskWithKey:(HJTaskKey)key {
    if (key.length == 0) return NO;
    os_unfair_lock_lock(&_lock);
    BOOL contains = _operations[key] != nil;
    os_unfair_lock_unlock(&_lock);
    return contains;
}

- (void)cancelAll {
    // Released after the unlock.
    NS_VALID_UNTIL_END_OF_SCOPE NSMutableOrderedSet<HJTaskOperation *> *waiting = nil;
    os_unfair_lock_lock(&_lock);
    NSArray<HJTaskOperation *> *operations = _operations.allValues;
    // Taken away at once: a slot freed below starts none of them, and they are not removed one by one.
    waiting = _waiting;
    _waiting = [NSMutableOrderedSet orderedSet];
    os_unfair_lock_unlock(&_lock);
    
    for (HJTaskOperation *operation in operations) {
        [operation cancel];
    }
}

@end
