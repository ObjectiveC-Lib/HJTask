//
//  HJTaskManager.m
//  HJTask
//
//  Created by navy on 2021/1/4.
//  Copyright © 2021 navy. All rights reserved.
//

#import "HJTaskManager.h"
#import <objc/runtime.h>
#import <os/lock.h>
#import "HJTaskOperation.h"
#if HJ_TASK_BACKGROUND_TASK
#import <UIKit/UIKit.h>
#endif

// A custom NSString can return itself from -copy. Materialize its contents before
// dictionary access so hash, equality and copying under _lock use Foundation strings.
static NSString *HJTaskKeySnapshot(NSString *key) {
    if (!key.length) return @"";
    NSMutableString *snapshot = [NSMutableString string];
    [snapshot appendString:key];
    return [snapshot copy];
}

/// What the submissions of `task` synchronize on, in all managers. Not the task itself: it may hold
/// @synchronized(self) for as long as its work takes, and a submission would wait for that.
static id HJTaskSubmissionLock(id task) {
    static const char kKey = 0;
    static os_unfair_lock tableLock = OS_UNFAIR_LOCK_INIT;
    id created = [NSObject new];
    os_unfair_lock_lock(&tableLock);
    id lock = objc_getAssociatedObject(task, &kKey);
    if (!lock) {
        lock = created;
        // Replaces nothing, so it releases nothing under the lock.
        objc_setAssociatedObject(task, &kKey, lock, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    os_unfair_lock_unlock(&tableLock);
    return lock;
}

// The submission lock excludes other threads, but a synchronous observer can
// submit again on this thread, even via another manager or an intervening task.
typedef struct HJTaskSubmission {
    __strong id task;
    __strong NSString *key;
    struct HJTaskSubmission *previous;
} HJTaskSubmission;
static _Thread_local HJTaskSubmission *HJCurrentSubmission;

/// Delivers progress on a queue, at most one pending delivery at a time (the latest progress wins).
@interface HJTaskProgressRelay : NSObject
- (instancetype)initWithKey:(HJTaskKey)key queue:(dispatch_queue_t)queue block:(HJTaskProgressBlock)block;
- (void)report:(nullable NSProgress *)progress;
/// Drops the reports from now on: called before the completion is enqueued, so it comes last.
- (void)close;
/// Releases the block. Called on the queue, after the last delivery.
- (void)releaseBlock;
@end

/// Holds the completion of the caller until the callback queue takes it, so that its last reference is
/// released there, not on the queue of the task.
@interface HJTaskCompletionBox : NSObject
- (instancetype)initWithBlock:(HJTaskCompletionBlock)block;
/// The block, only the first time.
- (nullable HJTaskCompletionBlock)take NS_RETURNS_RETAINED;
@end

@implementation HJTaskCompletionBox {
    HJTaskCompletionBlock _block;  // used by one thread at a time: made with the operation, then taken once
}

- (instancetype)initWithBlock:(HJTaskCompletionBlock)block {
    if (self = [super init]) _block = [block copy];
    return self;
}

- (HJTaskCompletionBlock)take {
    HJTaskCompletionBlock block = _block;
    _block = nil;
    return block;
}

@end

@implementation HJTaskProgressRelay {
    os_unfair_lock _lock;
    HJTaskKey _key;
    dispatch_queue_t _queue;
    HJTaskProgressBlock _block;  // used on _queue only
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
            HJTaskProgressBlock block = self->_block;
            if (block) block(self->_key, latest);
        });
    }
    os_unfair_lock_unlock(&_lock);
}

- (void)close {
    os_unfair_lock_lock(&_lock);
    _closed = YES;
    os_unfair_lock_unlock(&_lock);
}

- (void)releaseBlock {
    _block = nil;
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

    // Delivery can release slots, invoke task setters and reenter a manager.
    // Claim the whole batch first, without holding the token lock.
    NSMutableArray<HJTaskOperation *> *claimed = [NSMutableArray arrayWithCapacity:operations.count];
    for (HJTaskOperation *operation in operations) {
        if ([operation requestCancellation]) [claimed addObject:operation];
    }
    for (HJTaskOperation *operation in claimed) {
        [operation deliverCancellation];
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
    // Was waiting for a slot when the background time of the app was up: waits again, in its old place,
    // once the app is back in the foreground.
    NSMutableSet<HJTaskOperation *> *_held;
    NSUInteger _expirationChecks;  // snapshots being classified outside _lock
    BOOL _observesForeground;  // used on the main thread only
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
        _held = [NSMutableSet set];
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
    for (HJTaskOperation *operation in _held) [operation cancel];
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
                   cancellationToken:(HJTaskCancellationToken *)token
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
    
    HJTaskCompletionBox *box = completion ? [[HJTaskCompletionBox alloc] initWithBlock:completion] : nil;
    // Set before the operation is added to the queue, so before it can complete.
    __block __weak HJTaskOperation *weakOperation = nil;
    __weak typeof(self) weakSelf = self;
    HJTaskOperationCompletion operationCompletion = ^(HJTaskStage stage, id callbackInfo, NSError *error) {
        HJTaskOperation *operation = weakOperation;
        if (operation) [weakSelf removeOperation:operation forKey:key];
        [relay close];
        if (box || relay) {
            // Both blocks end on the callback queue, with the objects that only they hold.
            dispatch_async(callbackQueue, ^{
                [relay releaseBlock];
                HJTaskCompletionBlock block = [box take];
                if (block) block(key, stage, callbackInfo, error);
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
    __weak HJTaskCancellationToken *weakToken = token;
    operation.shouldStartTask = ^BOOL(HJTaskOperation *startingOperation, qos_class_t *qos) {
        if (![weakSelf confirmSlotOfOperation:startingOperation qos:qos]) return NO;
        // An unrelated task may have freed this slot while the token was still
        // marking its batch. The token owns cancellation delivery in that case.
        return !weakToken.isCancelled;
    };
#if HJ_TASK_BACKGROUND_TASK
    operation.prepareBackgroundExpiration = ^dispatch_block_t(NSHashTable *managers, uint64_t lastSubmission, BOOL inExtension) {
        HJTaskManager *manager = weakSelf;
        if (!manager || [managers containsObject:manager]) return nil;
        [managers addObject:manager];
        return [manager prepareBackgroundExpirationWithLastSubmission:lastSubmission inExtension:inExtension];
    };
#endif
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
    os_unfair_lock_lock(&_lock);
    dispatch_queue_t callbackQueue = _serialCallbackQueue;
    os_unfair_lock_unlock(&_lock);

    if (!task) {
        [self rejectWithKey:@"" error:HJTaskMakeError(HJTaskErrorInvalidTask, @"There is no task to run")
          cancellationToken:cancellationToken callbackQueue:callbackQueue completion:completion];
        return @"";
    }

    HJTaskKey key = nil;
    HJTaskOperation *operation = nil;
    @synchronized (HJTaskSubmissionLock(task)) {
        for (HJTaskSubmission *entry = HJCurrentSubmission; entry; entry = entry->previous) {
            if (entry->task == task) {
                key = entry->key;
                break;
            }
        }
        if (!key) {
            HJTaskSubmission entry = { task, @"", HJCurrentSubmission };
            HJCurrentSubmission = &entry;
            @try {
                key = HJTaskKeySnapshot(task.taskKey);
                entry.key = key;
                if (!task.taskCompletion) {
                    if (key.length == 0) {
                        key = [NSUUID UUID].UUIDString;
                        entry.key = key;
                        task.taskKey = key;
                    }
                    operation = [self operationForTask:task key:key cancellationToken:cancellationToken
                                         callbackQueue:callbackQueue
                                             progress:progress completion:completion];
                }
            } @finally {
                HJCurrentSubmission = entry.previous;
            }
        }
    }
    if (!operation) {
        // Still running from an earlier submission: its blocks would be replaced and its work mixed up.
        [self rejectWithKey:key error:HJTaskMakeError(HJTaskErrorBusy, @"HJTask is already running")
          cancellationToken:cancellationToken callbackQueue:callbackQueue completion:completion];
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
        operation.submissionNumber = HJTaskNextSubmissionNumber();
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

/// Ends a submission that started nothing.
- (void)rejectWithKey:(HJTaskKey)key
                error:(NSError *)error
    cancellationToken:(HJTaskCancellationToken *)cancellationToken
        callbackQueue:(dispatch_queue_t)callbackQueue
           completion:(HJTaskCompletionBlock)completion {
    if (!completion) return;
    // A cancelled token comes first: the result does not depend on the task.
    HJTaskStage stage = HJTaskStageRejected;
    if (cancellationToken.isCancelled) {
        stage = HJTaskStageCancelled;
        error = HJTaskMakeError(HJTaskErrorCancelled, @"HJTask cancelled");
    }
    dispatch_async(callbackQueue, ^{
        completion(key, stage, nil, error);
    });
}

/// Schedules one -startNextOperation for each free slot that a waiting operation can take.
- (void)scheduleStarts {
    NSUInteger count = 0;
    os_unfair_lock_lock(&_lock);
    while (!_expirationChecks && _scheduledStarts < _waiting.count && [self hasSlotWithCount:_running.count + _scheduledStarts]) {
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
    if (!_expirationChecks && _waiting.count > 0 && [self hasSlotWithCount:_running.count]) {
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
    if (confirmed && operation.heldAtSlotCheck) {
        confirmed = NO;
        operation.heldAtSlotCheck = NO;
        [_running removeObject:operation];
        [_held addObject:operation];
    }
    // An earlier reservation may already have been withdrawn. Its owner keeps
    // priority even if a running task ended between the two slot checks.
    BOOL earlierWaiting = _waiting.count && _waiting.firstObject.submissionNumber < operation.submissionNumber;
    BOOL checkLimit = _maxConcurrentTaskCount > 0 &&
        (earlierWaiting || ![self hasSlotWithCount:_running.count - 1]);
    if (confirmed && (_expirationChecks || checkLimit)) {
        NSUInteger index = 0;
        while (index < _waiting.count && _waiting[index].submissionNumber < operation.submissionNumber) index++;
        NSUInteger count = index;
        for (HJTaskOperation *other in _running) {
            if (other.slotConfirmed || other.submissionNumber < operation.submissionNumber) count++;
        }
        if (_expirationChecks || ![self hasSlotWithCount:count]) {
            confirmed = NO;
            [_running removeObject:operation];
            [_waiting insertObject:operation atIndex:index];
        }
    }
    if (confirmed) {
        operation.slotConfirmed = YES;
        *qos = HJQoSClass(_qualityOfService);
    }
    os_unfair_lock_unlock(&_lock);
    // Giving up this reservation may have freed the only slot for an earlier task.
    if (!confirmed) [self scheduleStarts];
    return confirmed;
}

#if HJ_TASK_BACKGROUND_TASK
/// The process may be suspended in a few seconds. A task with taskAllowBackground that has not started
/// must not start now: it would be suspended in the middle of its work, with no time of its own. An app
/// comes back, so there it waits for the foreground. An extension may not: there it is cancelled.
/// Tasks without taskAllowBackground, and the ones submitted after lastSubmission, are not affected.
- (dispatch_block_t)prepareBackgroundExpirationWithLastSubmission:(uint64_t)lastSubmission inExtension:(BOOL)inExtension {
    os_unfair_lock_lock(&_lock);
    NSMutableArray<HJTaskOperation *> *operations = [NSMutableArray array];
    for (HJTaskOperation *operation in _waiting) {
        if (operation.submissionNumber <= lastSubmission) [operations addObject:operation];
    }
    for (HJTaskOperation *operation in _running) {
        if (!operation.slotConfirmed && operation.submissionNumber <= lastSubmission) [operations addObject:operation];
    }
    // No reservation can become a start while we ask the tasks, even if another operation frees a slot.
    if (operations.count) _expirationChecks++;
    os_unfair_lock_unlock(&_lock);
    if (!operations.count) return nil;
    return ^{
        [self classifyPendingOperations:operations inExtension:inExtension];
    };
}

- (void)classifyPendingOperations:(NSMutableArray<HJTaskOperation *> *)operations inExtension:(BOOL)inExtension {
    // Calls the tasks, so without the lock.
    [operations filterUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(HJTaskOperation *operation, NSDictionary *bindings) {
        return operation.allowsBackground;
    }]];
    // On the main thread, like the notification: the app cannot come back in between.
    if (!inExtension && operations.count && !_observesForeground) {
        _observesForeground = YES;
        [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(appWillEnterForeground)
                                                   name:UIApplicationWillEnterForegroundNotification object:nil];
    }
    NSMutableArray<HJTaskOperation *> *claimed = inExtension ? [NSMutableArray arrayWithCapacity:operations.count] : nil;
    os_unfair_lock_lock(&_lock);
    for (HJTaskOperation *operation in operations) {
        if (inExtension) {
            if ([operation requestCancellation]) [claimed addObject:operation];
        } else if ([_waiting containsObject:operation]) {
            [_waiting removeObject:operation];
            [_held addObject:operation];
        } else if (!operation.slotConfirmed && [_running containsObject:operation]) {
            operation.heldAtSlotCheck = YES;  // its queue is about to ask, see -confirmSlotOfOperation:qos:
        }
    }
    _expirationChecks--;
    os_unfair_lock_unlock(&_lock);
    for (HJTaskOperation *operation in claimed) [operation deliverCancellation];
    [self scheduleStarts];
}

- (void)appWillEnterForeground {
    os_unfair_lock_lock(&_lock);
    for (HJTaskOperation *operation in _running) operation.heldAtSlotCheck = NO;
    if (_held.count > 0) {
        [_waiting addObjectsFromArray:_held.allObjects];
        [_waiting sortUsingComparator:^NSComparisonResult(HJTaskOperation *a, HJTaskOperation *b) {
            return a.submissionNumber < b.submissionNumber ? NSOrderedAscending : NSOrderedDescending;
        }];
        [_held removeAllObjects];
    }
    os_unfair_lock_unlock(&_lock);
    [self scheduleStarts];
}
#endif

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
    [_held removeObject:operation];
    os_unfair_lock_unlock(&_lock);
    [self scheduleStarts];
}

- (void)runTask:(id<HJTaskProtocol>)task
completionHandler:(void (^)(id _Nullable, NSError * _Nullable))completionHandler {
    [self runTask:task cancellationToken:nil completionHandler:completionHandler];
}

- (void)runTask:(id<HJTaskProtocol>)task
cancellationToken:(HJTaskCancellationToken *)cancellationToken
completionHandler:(void (^)(id _Nullable, NSError * _Nullable))completionHandler {
    HJTaskCompletionBlock completion = nil;
    if (completionHandler) {  // nil is not allowed, but must not crash in the middle of the submission
        completion = ^(HJTaskKey key, HJTaskStage stage, id callbackInfo, NSError *error) {
            completionHandler(callbackInfo, error);
        };
    }
    [self runTask:task progress:nil completion:completion cancellationToken:cancellationToken];
}

- (void)cancelWithKey:(HJTaskKey)key {
    key = HJTaskKeySnapshot(key);
    if (key.length == 0) return;
    
    os_unfair_lock_lock(&_lock);
    HJTaskOperation *operation = _operations[key];
    os_unfair_lock_unlock(&_lock);
    
    [operation cancel];
}

- (void)cancelTask:(id<HJTaskProtocol>)task {
    if (!task) return;
    HJTaskKey key = HJTaskKeySnapshot(task.taskKey);
    
    os_unfair_lock_lock(&_lock);
    HJTaskOperation *operation = _operations[key];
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
    key = HJTaskKeySnapshot(key);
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
    // Claimed under the lock of the slot check: a task that has a slot but has not passed that check
    // cannot start any more. Delivered without the lock: it calls out.
    NSMutableArray<HJTaskOperation *> *claimed = [NSMutableArray arrayWithCapacity:operations.count];
    for (HJTaskOperation *operation in operations) {
        if ([operation requestCancellation]) [claimed addObject:operation];
    }
    os_unfair_lock_unlock(&_lock);
    
    for (HJTaskOperation *operation in claimed) {
        [operation deliverCancellation];
    }
}

@end
