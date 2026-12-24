//
//  HJTaskTests.m
//  HJTaskTests
//

#import <XCTest/XCTest.h>
#import <stdatomic.h>
#import <objc/runtime.h>
#import <os/lock.h>
#import <HJTask/HJTask.h>  // the same import works with SPM and CocoaPods
#if TARGET_OS_IOS || TARGET_OS_TV
#import <UIKit/UIKit.h>
#endif

/// For what has to happen. Generous: a busy machine (CI, Thread Sanitizer) can be seconds late, and
/// the wait ends as soon as it happens. Inverted expectations have short timeouts of their own.
static const NSTimeInterval HJTestTimeout = 30;
/// For the tests with thousands of submissions: on an overloaded machine they took over 30 seconds.
static const NSTimeInterval HJStressTimeout = 120;
static dispatch_time_t HJTestDeadline(void) {
    return dispatch_time(DISPATCH_TIME_NOW, (int64_t)(HJTestTimeout * NSEC_PER_SEC));
}

#pragma mark - Test task

/// Finishes `duration` seconds after startTask, with `result`, reporting progress halfway.
@interface HJTestTask : HJBaseTask
@property (atomic) NSTimeInterval duration;
@property (atomic) BOOL ignoresCancel;          // keeps running and never calls taskCompletion after a cancel
@property (atomic) BOOL completesTwice;
@property (atomic, strong, nullable) id result;
@property (atomic, strong, nullable) NSError *error;
@property (atomic, copy, nullable) void (^onStart)(HJTestTask *task);
@property (atomic, copy, nullable) void (^onFinish)(HJTestTask *task);   // right before taskCompletion
@property (atomic, readonly) NSInteger startCount;
@property (atomic, readonly) NSInteger cancelCount;
@property (atomic, readonly) qos_class_t startQoS;
@end

@implementation HJTestTask {
    BOOL _cancelled;
}

- (instancetype)init {
    if (self = [super init]) {
        _duration = 0.05;
        _result = @"done";
    }
    return self;
}

- (void)startTask {
    @synchronized (self) {
        _startCount++;
        _startQoS = qos_class_self();
        _cancelled = NO;
    }
    HJTaskProgressHandler handler = self.taskProgress;
    HJTaskCompletionHandler completion = self.taskCompletion;
    if (self.onStart) self.onStart(self);
    
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(self.duration / 2 * NSEC_PER_SEC)), dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        if (self.isCancelled) return;
        NSProgress *progress = [NSProgress progressWithTotalUnitCount:2];
        progress.completedUnitCount = 1;
        if (handler) handler(progress);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(self.duration / 2 * NSEC_PER_SEC)), dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            if (self.isCancelled) return;
            if (self.onFinish) self.onFinish(self);
            if (completion) completion(self.result, self.error);
            if (completion && self.completesTwice) completion(@"second", nil);
        });
    });
}

- (void)cancelTask {
    @synchronized (self) {
        _cancelCount++;
        if (!self.ignoresCancel) _cancelled = YES;
    }
}

- (BOOL)isCancelled {
    @synchronized (self) {
        return _cancelled;
    }
}

@end

@interface HJHookTask : HJBaseTask
@property (atomic, copy) void (^onStart)(HJHookTask *);
@property (atomic, copy) void (^onCancel)(HJHookTask *);
@end

@implementation HJHookTask
- (void)startTask {
    void (^onStart)(HJHookTask *) = self.onStart;
    if (onStart) onStart(self);
}
- (void)cancelTask {
    void (^onCancel)(HJHookTask *) = self.onCancel;
    if (onCancel) onCancel(self);
}
@end

@interface HJKeyObserver : NSObject
@property (nonatomic, copy) void (^onKey)(HJBaseTask *);
@end

@implementation HJKeyObserver
- (void)observeValueForKeyPath:(NSString *)path ofObject:(id)object change:(NSDictionary *)change context:(void *)context {
    self.onKey(object);
}
@end

@interface HJReentrantTask : HJTestTask
@property (nonatomic, copy) void (^onInstall)(HJBaseTask *);
@end

@implementation HJReentrantTask
- (void)setTaskProgress:(HJTaskProgressHandler)progress {
    if (progress && self.onInstall) self.onInstall(self);
    [super setTaskProgress:progress];
}
@end

/// Immutable subclass that survives -copy. The manager must never hash it directly.
@interface HJCustomKey : NSString
@property (atomic) BOOL hashed;
@end

@implementation HJCustomKey
- (NSUInteger)length { return [@"🔑key" length]; }
- (unichar)characterAtIndex:(NSUInteger)index { return [@"🔑key" characterAtIndex:index]; }
- (id)copyWithZone:(NSZone *)zone { return self; }
- (NSUInteger)hash {
    self.hashed = YES;
    return [@"🔑key" hash];
}
@end

/// Calls onDealloc when the last reference goes away.
@interface HJHookProgress : NSProgress
@property (atomic, copy) void (^onDealloc)(void);
@end

@implementation HJHookProgress
- (void)dealloc {
    if (_onDealloc) _onDealloc();
}
@end

/// Replaces an instance method until the returned block is called.
static dispatch_block_t HJReplaceMethod(Class cls, SEL selector, id (^makeBlock)(IMP original)) {
    Method method = class_getInstanceMethod(cls, selector);
    IMP original = method_getImplementation(method);
    method_setImplementation(method, imp_implementationWithBlock(makeBlock(original)));
    return ^{ method_setImplementation(method, original); };
}

#pragma mark - Internal API

/// Declared in HJTaskOperation.h, which is not public.
@interface HJTaskOperation : NSOperation
@property (nonatomic, copy) BOOL (^shouldStartTask)(HJTaskOperation *, qos_class_t *);
- (BOOL)requestCancellation;
- (instancetype)initWithKey:(HJTaskKey)key
                       task:(id<HJTaskProtocol>)task
                   progress:(nullable HJTaskProgressHandler)progress
                 completion:(nullable void (^)(HJTaskStage stage, id _Nullable callbackInfo, NSError * _Nullable error))completion;
- (void)deliverCancellation;
- (void)completeWithStage:(HJTaskStage)stage callbackInfo:(id)callbackInfo error:(NSError *)error finishOperation:(BOOL)finishOperation;
- (void)endBackgroundTask;
@end

@interface HJTaskManager (SlotTesting)
- (BOOL)confirmSlotOfOperation:(HJTaskOperation *)operation qos:(qos_class_t *)qos;
@end

/// Pause only the first slot check for each pending task. Retries must run freely.
@interface HJSlotTestManager : HJTaskManager
@property (nonatomic, copy) void (^beforeCheck)(NSString *);
@property (nonatomic, copy) void (^afterWithdrawal)(NSString *);
@end

@implementation HJSlotTestManager {
    BOOL _checkedB, _checkedC;
}
- (BOOL)confirmSlotOfOperation:(HJTaskOperation *)operation qos:(qos_class_t *)qos {
    NSString *key = operation.name;
    BOOL first = NO;
    @synchronized (self) {
        if ([key isEqualToString:@"B"] && !_checkedB) first = _checkedB = YES;
        if ([key isEqualToString:@"C"] && !_checkedC) first = _checkedC = YES;
    }
    if (first) self.beforeCheck(key);
    BOOL accepted = [super confirmSlotOfOperation:operation qos:qos];
    if (first && !accepted) self.afterWithdrawal(key);
    return accepted;
}
@end

#pragma mark - Tests

@interface HJTaskTests : XCTestCase
@property (nonatomic, strong) HJTaskManager *manager;
@end

@implementation HJTaskTests

- (void)setUp {
    [super setUp];
    self.manager = [HJTaskManager new];
}

- (void)tearDown {
    [self.manager cancelAll];
    self.manager = nil;
    [super tearDown];
}

- (void)testRunFinishesOnMainWithProgressFirst {
    HJTestTask *task = [HJTestTask new];
    XCTestExpectation *done = [self expectationWithDescription:@"completion"];
    __block BOOL sawProgress = NO;
    HJTaskKey key = [self.manager runTask:task progress:^(HJTaskKey key, NSProgress *progress) {
        XCTAssertTrue(NSThread.isMainThread);
        sawProgress = YES;
    } completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
        XCTAssertTrue(NSThread.isMainThread);
        XCTAssertTrue(sawProgress);
        XCTAssertEqual(stage, HJTaskStageFinished);
        XCTAssertEqualObjects(info, @"done");
        XCTAssertNil(error);
        [done fulfill];
    }];
    XCTAssertTrue(key.length > 0, @"a key is made for a task without one");
    XCTAssertEqualObjects(task.taskKey, key);
    [self waitForExpectationsWithTimeout:5 handler:nil];
    XCTAssertNil(task.taskCompletion, @"blocks are cleared when the task ends");
    XCTAssertNil(task.taskProgress);
}

- (void)testCancelRunningTask {
    HJTestTask *task = [HJTestTask new];
    task.duration = 2;
    XCTestExpectation *started = [self expectationWithDescription:@"started"];
    task.onStart = ^(HJTestTask *t) { [started fulfill]; };
    XCTestExpectation *done = [self expectationWithDescription:@"completion"];
    HJTaskKey key = [self.manager runTask:task progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
        XCTAssertEqual(stage, HJTaskStageCancelled);
        XCTAssertNil(info);
        XCTAssertEqualObjects(error.domain, HJTaskErrorDomain);
        XCTAssertEqual(error.code, HJTaskErrorCancelled);
        [done fulfill];
    }];
    [self waitForExpectations:@[started] timeout:HJTestTimeout];
    [self.manager cancelWithKey:key];
    [self waitForExpectations:@[done] timeout:HJTestTimeout];
    XCTAssertEqual(task.cancelCount, 1);
}

- (void)testCancelEndsTaskThatIgnoresCancel {
    self.manager.maxConcurrentTaskCount = 1;
    HJTestTask *stubborn = [HJTestTask new];
    stubborn.duration = 60;
    stubborn.ignoresCancel = YES;
    XCTestExpectation *started = [self expectationWithDescription:@"started"];
    stubborn.onStart = ^(HJTestTask *t) { [started fulfill]; };
    XCTestExpectation *cancelled = [self expectationWithDescription:@"cancelled"];
    HJTaskKey key = [self.manager runTask:stubborn progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
        XCTAssertEqual(stage, HJTaskStageCancelled);
        [cancelled fulfill];
    }];
    XCTestExpectation *next = [self expectationWithDescription:@"next task runs"];
    [self.manager runTask:[HJTestTask new] progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
        XCTAssertEqual(stage, HJTaskStageFinished);
        [next fulfill];
    }];
    [self waitForExpectations:@[started] timeout:HJTestTimeout];
    [self.manager cancelWithKey:key];
    [self waitForExpectations:@[cancelled, next] timeout:HJTestTimeout enforceOrder:YES];
}

- (void)testCancelQueuedTaskNeverStarts {
    self.manager.maxConcurrentTaskCount = 1;
    HJTestTask *first = [HJTestTask new];
    first.duration = 0.5;
    HJTestTask *queued = [HJTestTask new];
    XCTestExpectation *firstDone = [self expectationWithDescription:@"first"];
    XCTestExpectation *queuedDone = [self expectationWithDescription:@"queued"];
    [self.manager runTask:first progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
        XCTAssertEqual(stage, HJTaskStageFinished);
        [firstDone fulfill];
    }];
    HJTaskKey key = [self.manager runTask:queued progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
        XCTAssertEqual(stage, HJTaskStageCancelled);
        [queuedDone fulfill];
    }];
    [self.manager cancelWithKey:key];
    [self waitForExpectations:@[queuedDone, firstDone] timeout:HJTestTimeout];
    XCTAssertEqual(queued.startCount, 0);
    XCTAssertEqual(queued.cancelCount, 0);
}

- (void)testSameKeyReplacesOlderTask {
    HJTestTask *older = [HJTestTask new];
    older.duration = 1;
    older.taskKey = @"same";
    HJTestTask *newer = [HJTestTask new];
    newer.taskKey = @"same";
    XCTestExpectation *olderDone = [self expectationWithDescription:@"older"];
    XCTestExpectation *newerDone = [self expectationWithDescription:@"newer"];
    [self.manager runTask:older progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
        XCTAssertEqual(stage, HJTaskStageCancelled);
        [olderDone fulfill];
    }];
    HJTaskKey key = [self.manager runTask:newer progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
        XCTAssertEqual(stage, HJTaskStageFinished);
        [newerDone fulfill];
    }];
    [self waitForExpectations:@[olderDone, newerDone] timeout:HJTestTimeout enforceOrder:YES];
    XCTAssertEqualObjects(key, @"same");
}

- (void)testCancelByKeyAfterReplacement {
    HJTestTask *older = [HJTestTask new];
    older.duration = 2;
    older.taskKey = @"k";
    HJTestTask *newer = [HJTestTask new];
    newer.duration = 2;
    newer.taskKey = @"k";
    XCTestExpectation *olderDone = [self expectationWithDescription:@"older"];
    XCTestExpectation *newerDone = [self expectationWithDescription:@"newer"];
    [self.manager runTask:older progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
        [olderDone fulfill];
    }];
    [self.manager runTask:newer progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
        XCTAssertEqual(stage, HJTaskStageCancelled);
        [newerDone fulfill];
    }];
    [self waitForExpectations:@[olderDone] timeout:HJTestTimeout];
    [self.manager cancelWithKey:@"k"];
    [self waitForExpectations:@[newerDone] timeout:HJTestTimeout];
}

- (void)testCompletionCalledOnce {
    HJTestTask *task = [HJTestTask new];
    task.completesTwice = YES;
    __block NSInteger calls = 0;
    XCTestExpectation *done = [self expectationWithDescription:@"completion"];
    [self.manager runTask:task progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
        calls++;
        XCTAssertEqualObjects(info, @"done");
        [done fulfill];
    }];
    [self waitForExpectations:@[done] timeout:HJTestTimeout];
    XCTestExpectation *wait = [self expectationWithDescription:@"wait"];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ [wait fulfill]; });
    [self waitForExpectations:@[wait] timeout:HJTestTimeout];
    XCTAssertEqual(calls, 1);
}

- (void)testBusyTaskIsRejected {
    HJTestTask *task = [HJTestTask new];
    task.duration = 0.3;
    XCTestExpectation *first = [self expectationWithDescription:@"first"];
    XCTestExpectation *second = [self expectationWithDescription:@"second"];
    [self.manager runTask:task progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
        XCTAssertEqual(stage, HJTaskStageFinished);
        XCTAssertNil(error);
        [first fulfill];
    }];
    [self.manager runTask:task progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
        XCTAssertEqual(stage, HJTaskStageRejected);
        XCTAssertNil(info);
        XCTAssertEqual(error.code, HJTaskErrorBusy);
        [second fulfill];
    }];
    [self waitForExpectations:@[second, first] timeout:HJTestTimeout enforceOrder:YES];
    XCTAssertEqual(task.startCount, 1);
}

/// Objective-C callers can pass nil whatever the annotations say: they get an error, and nothing is kept.
- (void)testNilTaskIsRejected {
    HJTaskManager *manager = self.manager;
    manager.maxConcurrentTaskCount = 1;
    id<HJTaskProtocol> none = nil;
    XCTestExpectation *rejected = [self expectationWithDescription:@"rejected"];
    XCTAssertEqualObjects([manager runTask:none progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
        XCTAssertTrue(NSThread.isMainThread);
        XCTAssertEqual(stage, HJTaskStageRejected);
        XCTAssertEqualObjects(error.domain, HJTaskErrorDomain);
        XCTAssertEqual(error.code, HJTaskErrorInvalidTask);
        [rejected fulfill];
    }], @"");
    XCTestExpectation *failed = [self expectationWithDescription:@"completionHandler"];
    [manager runTask:none completionHandler:^(id info, NSError *error) {
        XCTAssertEqual(error.code, HJTaskErrorInvalidTask);
        [failed fulfill];
    }];
    HJTaskCancellationToken *token = [HJTaskCancellationToken new];
    [token cancel];
    XCTestExpectation *cancelled = [self expectationWithDescription:@"cancelled token comes first"];
    [manager runTask:none cancellationToken:token completionHandler:^(id info, NSError *error) {
        XCTAssertEqual(error.code, HJTaskErrorCancelled);
        [cancelled fulfill];
    }];
    XCTAssertEqual(manager.taskCount, 0u);
    // The only slot is free.
    XCTestExpectation *done = [self expectationWithDescription:@"next task"];
    [manager runTask:[HJTestTask new] progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
        XCTAssertEqual(stage, HJTaskStageFinished);
        [done fulfill];
    }];
    [self waitForExpectations:@[rejected, failed, cancelled, done] timeout:HJTestTimeout];
}

- (void)testNilCompletionHandlerIsAllowed {
    void (^none)(id, NSError *) = nil;
    for (int i = 0; i < 2; i++) {
        HJHookTask *task = [HJHookTask new];
        XCTestExpectation *started = [self expectationWithDescription:@"started"];
        task.onStart = ^(HJHookTask *runningTask) {
            runningTask.taskCompletion(nil, nil);
            [started fulfill];
        };
        if (i == 0) [self.manager runTask:task completionHandler:none];
        else [self.manager runTask:task cancellationToken:nil completionHandler:none];
        [self waitForExpectations:@[started] timeout:HJTestTimeout];
    }
}

/// A task may use itself as its lock for as long as it wants: a submission does not wait for it.
- (void)testBusyRejectionDoesNotWaitForLockOfTask {
    HJHookTask *task = [HJHookTask new];
    dispatch_semaphore_t submitted = dispatch_semaphore_create(0);
    XCTestExpectation *started = [self expectationWithDescription:@"started"];
    XCTestExpectation *finished = [self expectationWithDescription:@"finished"];
    XCTestExpectation *rejected = [self expectationWithDescription:@"rejected"];
    __block BOOL rejectedInTime = NO;
    task.onStart = ^(HJHookTask *runningTask) {
        @synchronized (runningTask) {
            [started fulfill];
            rejectedInTime = dispatch_semaphore_wait(submitted, HJTestDeadline()) == 0;
        }
        runningTask.taskCompletion(nil, nil);
    };
    [self.manager runTask:task progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
        [finished fulfill];
    }];
    [self waitForExpectations:@[started] timeout:HJTestTimeout];
    [self.manager runTask:task progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
        XCTAssertEqual(stage, HJTaskStageRejected);
        [rejected fulfill];
    }];
    dispatch_semaphore_signal(submitted);
    [self waitForExpectations:@[rejected, finished] timeout:HJTestTimeout];
    XCTAssertTrue(rejectedInTime, @"runTask waited for the lock of the task");
}

/// What only the callbacks hold (a view controller...) is released on the callback queue, here the main
/// queue, even when the queue of the task is held back right after it handed over the completion.
- (void)testCallbacksAreReleasedOnCallbackQueue {
    for (int mode = 0; mode < 3; mode++) {  // completion only, progress only, both
        __block BOOL onMain = NO;
        XCTestExpectation *released = [self expectationWithDescription:@"released"];
        released.expectedFulfillmentCount = mode == 2 ? 2 : 1;
        dispatch_block_t restore = HJReplaceMethod(HJTaskOperation.class, @selector(completeWithStage:callbackInfo:error:finishOperation:), ^id(IMP original) {
            return ^(HJTaskOperation *operation, HJTaskStage stage, id info, NSError *error, BOOL finish) {
                // Keeps the block that the operation calls until the main queue had its turn.
                __attribute__((objc_precise_lifetime)) id held = [operation valueForKey:@"completion"];
                ((void (*)(id, SEL, HJTaskStage, id, NSError *, BOOL))original)(operation, @selector(completeWithStage:callbackInfo:error:finishOperation:), stage, info, error, finish);
                dispatch_sync(dispatch_get_main_queue(), ^{});
                (void)held;
            };
        });
        @autoreleasepool {
            HJHookTask *task = [HJHookTask new];
            task.onStart = ^(HJHookTask *runningTask) { runningTask.taskCompletion(nil, nil); };
            HJHookProgress *(^probe)(void) = ^{
                HJHookProgress *object = [HJHookProgress new];
                object.onDealloc = ^{
                    onMain = NSThread.isMainThread;
                    XCTAssertTrue(onMain, @"mode %d", mode);
                    [released fulfill];
                };
                return object;
            };
            HJTaskProgressBlock progress = nil;
            HJTaskCompletionBlock completion = nil;
            if (mode != 1) {
                HJHookProgress *object = probe();
                completion = ^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) { (void)object; };
            }
            if (mode != 0) {
                HJHookProgress *object = probe();
                progress = ^(HJTaskKey key, NSProgress *value) { (void)object; };
            }
            [self.manager runTask:task progress:progress completion:completion];
        }
        [self waitForExpectations:@[released] timeout:HJTestTimeout];
        restore();
    }
}

- (void)testKeyObserverCannotReplaceSubmissionDuringSetup {
    HJTaskManager *manager = self.manager;
    manager.maxConcurrentTaskCount = 1;
    HJTestTask *task = [HJTestTask new];
    XCTestExpectation *rejected = [self expectationWithDescription:@"observer rejected"];
    XCTestExpectation *finished = [self expectationWithDescription:@"original finished"];
    HJKeyObserver *observer = [HJKeyObserver new];
    observer.onKey = ^(HJBaseTask *observed) {
        NSString *nested = [manager runTask:observed progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
            XCTAssertEqual(stage, HJTaskStageRejected);
            XCTAssertEqual(error.code, HJTaskErrorBusy);
            [rejected fulfill];
        }];
        XCTAssertEqualObjects(nested, observed.taskKey);
    };
    [task addObserver:observer forKeyPath:@"taskKey" options:0 context:NULL];
    [manager runTask:task progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
        XCTAssertEqual(stage, HJTaskStageFinished);
        XCTAssertEqualObjects(info, @"done");
        [finished fulfill];
    }];
    [task removeObserver:observer forKeyPath:@"taskKey"];
    [self waitForExpectations:@[rejected, finished] timeout:HJTestTimeout];
    XCTAssertEqual(task.startCount, 1);
    XCTAssertEqual(manager.taskCount, 0u);
    XCTAssertNil(task.taskCompletion);
}

- (void)testSetterReentryAcrossManagers {
    HJTaskManager *other = [HJTaskManager new];
    HJReentrantTask *task = [HJReentrantTask new];
    task.taskKey = @"existing";
    XCTestExpectation *rejected = [self expectationWithDescription:@"other manager rejected"];
    XCTestExpectation *finished = [self expectationWithDescription:@"original finished"];
    task.onInstall = ^(HJBaseTask *installing) {
        ((HJReentrantTask *)installing).onInstall = nil;
        [other runTask:installing progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
            XCTAssertEqualObjects(key, @"existing");
            XCTAssertEqual(stage, HJTaskStageRejected);
            XCTAssertEqual(error.code, HJTaskErrorBusy);
            [rejected fulfill];
        }];
    };
    [self.manager runTask:task progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
        XCTAssertEqual(stage, HJTaskStageFinished);
        [finished fulfill];
    }];
    [self waitForExpectations:@[rejected, finished] timeout:HJTestTimeout];
    XCTAssertEqual(task.startCount, 1);
    XCTAssertEqual(other.taskCount, 0u);
}

- (void)testCustomKeyIsSnapshottedBeforeDictionaryAccess {
    HJCustomKey *key = [HJCustomKey new];
    for (int i = 0; i < 2; i++) {
        HJBaseTask *task = [HJBaseTask new];
        task.taskKey = key;
        XCTestExpectation *cancelled = [self expectationWithDescription:@"cancelled"];
        NSString *submitted = [self.manager runTask:task progress:nil completion:^(HJTaskKey result, HJTaskStage stage, id info, NSError *error) {
            XCTAssertEqualObjects(result, @"🔑key");
            XCTAssertEqual(stage, HJTaskStageCancelled);
            [cancelled fulfill];
        }];
        XCTAssertEqualObjects(submitted, @"🔑key");
        XCTAssertFalse(submitted == key);
        XCTAssertTrue([self.manager containsTaskWithKey:key]);
        XCTAssertTrue([self.manager containsTaskWithKey:@"🔑key"]);
        if (i == 0) [self.manager cancelWithKey:key];
        else [self.manager cancelTask:task];
        [self waitForExpectations:@[cancelled] timeout:HJTestTimeout];
        XCTAssertFalse([self.manager containsTaskWithKey:key]);
        XCTAssertFalse(key.hashed);
    }
}

- (void)testResubmitFromCompletion {
    HJTestTask *task = [HJTestTask new];
    XCTestExpectation *again = [self expectationWithDescription:@"again"];
    __weak typeof(self) weakSelf = self;
    [self.manager runTask:task progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
        [weakSelf.manager runTask:task progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
            XCTAssertNil(error);
            XCTAssertEqual(stage, HJTaskStageFinished);
            [again fulfill];
        }];
    }];
    [self waitForExpectations:@[again] timeout:HJTestTimeout];
    XCTAssertEqual(task.startCount, 2);
}

- (void)testSynchronousCompletionKeepsTaskBusyUntilStartReturns {
    self.manager.maxConcurrentTaskCount = 1;
    HJHookTask *task = [HJHookTask new];
    XCTestExpectation *insideStart = [self expectationWithDescription:@"inside start after calling completion"];
    XCTestExpectation *finished = [self expectationWithDescription:@"finished after start returns"];
    XCTestExpectation *rejected = [self expectationWithDescription:@"resubmission rejected"];
    XCTestExpectation *nextFinished = [self expectationWithDescription:@"next task finished"];
    dispatch_semaphore_t returnFromStart = dispatch_semaphore_create(0);
    dispatch_semaphore_t exitedStart = dispatch_semaphore_create(0);
    task.onStart = ^(HJHookTask *runningTask) {
        runningTask.taskCompletion(@"done", nil);
        [insideStart fulfill];
        XCTAssertEqual(dispatch_semaphore_wait(returnFromStart, HJTestDeadline()), 0);
        dispatch_semaphore_signal(exitedStart);
    };
    [self.manager runTask:task progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
        XCTAssertEqual(stage, HJTaskStageFinished);
        [finished fulfill];
    }];
    [self waitForExpectations:@[insideStart] timeout:HJTestTimeout];

    HJTaskManager *otherManager = [HJTaskManager new];
    [otherManager runTask:task progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
        XCTAssertEqual(stage, HJTaskStageRejected);
        [rejected fulfill];
    }];
    [self waitForExpectations:@[rejected] timeout:HJTestTimeout];
    XCTAssertEqual(self.manager.taskCount, 1);

    HJHookTask *next = [HJHookTask new];
    next.onStart = ^(HJHookTask *runningTask) {
        XCTAssertEqual(dispatch_semaphore_wait(exitedStart, DISPATCH_TIME_NOW), 0);
        runningTask.taskCompletion(nil, nil);
    };
    [self.manager runTask:next progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
        XCTAssertEqual(stage, HJTaskStageFinished);
        [nextFinished fulfill];
    }];
    dispatch_semaphore_signal(returnFromStart);
    [self waitForExpectations:@[finished, nextFinished] timeout:HJTestTimeout];
}

- (void)testSynchronousCompletionKeepsTaskBusyUntilCancelReturns {
    HJHookTask *task = [HJHookTask new];
    XCTestExpectation *started = [self expectationWithDescription:@"started"];
    XCTestExpectation *insideCancel = [self expectationWithDescription:@"inside cancel after calling completion"];
    XCTestExpectation *cancelled = [self expectationWithDescription:@"cancelled after cancel returns"];
    XCTestExpectation *rejected = [self expectationWithDescription:@"resubmission rejected"];
    dispatch_semaphore_t returnFromCancel = dispatch_semaphore_create(0);
    task.onStart = ^(HJHookTask *runningTask) { [started fulfill]; };
    task.onCancel = ^(HJHookTask *runningTask) {
        runningTask.taskCompletion(@"discarded", nil);
        [insideCancel fulfill];
        XCTAssertEqual(dispatch_semaphore_wait(returnFromCancel, HJTestDeadline()), 0);
    };
    [self.manager runTask:task progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
        XCTAssertEqual(stage, HJTaskStageCancelled);
        XCTAssertNil(info);
        [cancelled fulfill];
    }];
    [self waitForExpectations:@[started] timeout:HJTestTimeout];
    [self.manager cancelTask:task];
    [self waitForExpectations:@[insideCancel] timeout:HJTestTimeout];

    [self.manager runTask:task progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
        XCTAssertEqual(stage, HJTaskStageRejected);
        [rejected fulfill];
    }];
    [self waitForExpectations:@[rejected] timeout:HJTestTimeout];
    dispatch_semaphore_signal(returnFromCancel);
    [self waitForExpectations:@[cancelled] timeout:HJTestTimeout];
}

- (void)testCapturedCallbacksFromCancelledRunCannotAffectReuse {
    HJHookTask *task = [HJHookTask new];
    XCTestExpectation *started = [self expectationWithDescription:@"first run started"];
    XCTestExpectation *cancelled = [self expectationWithDescription:@"first run cancelled"];
    XCTestExpectation *finished = [self expectationWithDescription:@"second run finished"];
    __block HJTaskCompletionHandler oldCompletion;
    __block HJTaskProgressHandler oldProgress;
    task.onStart = ^(HJHookTask *runningTask) {
        oldCompletion = runningTask.taskCompletion;
        oldProgress = runningTask.taskProgress;
        [started fulfill];
    };
    [self.manager runTask:task progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
        XCTAssertEqual(stage, HJTaskStageCancelled);
        [cancelled fulfill];
    }];
    [self waitForExpectations:@[started] timeout:HJTestTimeout];
    [self.manager cancelTask:task];
    [self waitForExpectations:@[cancelled] timeout:HJTestTimeout];

    task.onStart = ^(HJHookTask *runningTask) {
        oldProgress([NSProgress progressWithTotalUnitCount:1]);
        oldCompletion(@"old", nil);
        runningTask.taskCompletion(@"new", nil);
    };
    [self.manager runTask:task progress:^(HJTaskKey key, NSProgress *progress) {
        XCTFail(@"progress from the old submission reached the new one");
    } completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
        XCTAssertEqual(stage, HJTaskStageFinished);
        XCTAssertEqualObjects(info, @"new");
        [finished fulfill];
    }];
    [self waitForExpectations:@[finished] timeout:HJTestTimeout];
}

- (void)testCancellationTokenCancelsRunningTask {
    HJTestTask *task = [HJTestTask new];
    task.duration = 5;
    XCTestExpectation *started = [self expectationWithDescription:@"started"];
    XCTestExpectation *cancelled = [self expectationWithDescription:@"cancelled"];
    task.onStart = ^(HJTestTask *startedTask) { [started fulfill]; };
    HJTaskCancellationToken *token = [HJTaskCancellationToken new];
    HJTaskKey key = [self.manager runTask:task progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
        XCTAssertEqual(stage, HJTaskStageCancelled);
        XCTAssertEqual(error.code, HJTaskErrorCancelled);
        XCTAssertNil(info);
        [cancelled fulfill];
    } cancellationToken:token];
    XCTAssertEqualObjects(key, task.taskKey);
    [self waitForExpectations:@[started] timeout:HJTestTimeout];
    [token cancel];
    [self waitForExpectations:@[cancelled] timeout:HJTestTimeout];
    XCTAssertEqual(task.cancelCount, 1);
    XCTAssertFalse([self.manager containsTaskWithKey:key]);
}

/// Cancelling the running member frees a slot while the token is still delivering
/// cancellation to the rest. Even a task that could finish immediately must not start.
- (void)testSharedTokenCancellationStartsNoWaitingTask {
    self.manager.maxConcurrentTaskCount = 1;
    HJTaskCancellationToken *token = [HJTaskCancellationToken new];
    XCTestExpectation *started = [self expectationWithDescription:@"first task started"];
    XCTestExpectation *cancelled = [self expectationWithDescription:@"entire batch cancelled"];
    const NSUInteger count = 5001;
    cancelled.expectedFulfillmentCount = count;
    __block _Atomic int unexpectedStarts = 0;
    __block _Atomic int unexpectedResults = 0;
    for (NSUInteger i = 0; i < count; i++) {
        HJHookTask *task = [HJHookTask new];
        task.onStart = ^(HJHookTask *running) {
            if (i == 0) {
                [started fulfill];
            } else {
                unexpectedStarts++;
                running.taskCompletion(@"unexpected", nil);
            }
        };
        [self.manager runTask:task progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
            if (stage != HJTaskStageCancelled || error.code != HJTaskErrorCancelled || info) unexpectedResults++;
            [cancelled fulfill];
        } cancellationToken:token];
    }
    [self waitForExpectations:@[started] timeout:HJTestTimeout];
    [token cancel];
    [self waitForExpectations:@[cancelled] timeout:HJTestTimeout];
    XCTAssertEqual(unexpectedStarts, 0);
    XCTAssertEqual(unexpectedResults, 0);
    XCTAssertEqual(self.manager.taskCount, 0u);
}

/// Release an unrelated slot after the token has been cancelled but before its
/// queued operation receives the individual cancellation request.
- (void)testTokenCancelledDuringSlotConfirmation {
    HJTaskManager *manager = self.manager;
    manager.maxConcurrentTaskCount = 1;
    XCTestExpectation *started = [self expectationWithDescription:@"unrelated task started"];
    XCTestExpectation *ended = [self expectationWithDescription:@"both tasks ended"];
    ended.expectedFulfillmentCount = 2;
    HJHookTask *first = [HJHookTask new];
    first.onStart = ^(HJHookTask *task) { [started fulfill]; };
    [manager runTask:first progress:nil completion:^(HJTaskKey k, HJTaskStage stage, id info, NSError *error) {
        XCTAssertEqual(stage, HJTaskStageFinished);
        [ended fulfill];
    }];
    [self waitForExpectations:@[started] timeout:HJTestTimeout];

    HJTaskCancellationToken *token = [HJTaskCancellationToken new];
    HJHookTask *waiting = [HJHookTask new];
    waiting.taskKey = @"waiting-for-token-check";
    waiting.onStart = ^(HJHookTask *task) { XCTFail(@"started with a cancelled token"); };
    [manager runTask:waiting progress:nil completion:^(HJTaskKey k, HJTaskStage stage, id info, NSError *error) {
        XCTAssertEqual(stage, HJTaskStageCancelled);
        [ended fulfill];
    } cancellationToken:token];

    dispatch_semaphore_t checked = dispatch_semaphore_create(0);
    __block BOOL allowed = YES;
    __block BOOL checkedBeforeRequest = NO;
    HJTaskCompletionHandler finish = first.taskCompletion;
    dispatch_block_t restore = HJReplaceMethod(HJTaskOperation.class, @selector(requestCancellation), ^id(IMP original) {
        return ^BOOL(HJTaskOperation *operation) {
            if ([operation.name isEqualToString:@"waiting-for-token-check"]) {
                BOOL (^check)(HJTaskOperation *, qos_class_t *) = operation.shouldStartTask;
                operation.shouldStartTask = ^BOOL(HJTaskOperation *candidate, qos_class_t *qos) {
                    allowed = check(candidate, qos);
                    dispatch_semaphore_signal(checked);
                    return allowed;
                };
                finish(nil, nil);
                checkedBeforeRequest = dispatch_semaphore_wait(checked, HJTestDeadline()) == 0;
            }
            return ((BOOL (*)(id, SEL))original)(operation, @selector(requestCancellation));
        };
    });
    XCTestExpectation *returned = [self expectationWithDescription:@"cancel returned"];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        [token cancel];
        [returned fulfill];
    });
    [self waitForExpectations:@[returned, ended] timeout:HJTestTimeout];
    restore();
    XCTAssertTrue(checkedBeforeRequest);
    XCTAssertFalse(allowed);
    XCTAssertEqual(manager.taskCount, 0u);
}

- (void)testSharedTokenAcrossManagersLeavesUnrelatedTasksRunning {
    HJTaskCancellationToken *shared = [HJTaskCancellationToken new];
    HJTaskCancellationToken *other = [HJTaskCancellationToken new];
    NSArray<HJTaskManager *> *managers = @[self.manager, [HJTaskManager new]];
    XCTestExpectation *started = [self expectationWithDescription:@"one running per manager"];
    started.expectedFulfillmentCount = managers.count;
    XCTestExpectation *ended = [self expectationWithDescription:@"every submission completed"];
    ended.expectedFulfillmentCount = managers.count * 4;
    for (HJTaskManager *manager in managers) {
        manager.maxConcurrentTaskCount = 1;
        for (NSUInteger i = 0; i < 4; i++) {
            HJTaskCancellationToken *token = i < 2 ? shared : (i == 2 ? other : nil);
            HJHookTask *task = [HJHookTask new];
            task.onStart = ^(HJHookTask *running) {
                if (i == 0) {
                    [started fulfill];
                } else {
                    XCTAssertGreaterThan(i, 1u);
                    running.taskCompletion(@"done", nil);
                }
            };
            [manager runTask:task progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
                if (i < 2) {
                    XCTAssertEqual(stage, HJTaskStageCancelled);
                    XCTAssertEqual(error.code, HJTaskErrorCancelled);
                } else {
                    XCTAssertEqual(stage, HJTaskStageFinished);
                    XCTAssertEqualObjects(info, @"done");
                }
                [ended fulfill];
            } cancellationToken:token];
        }
    }
    [self waitForExpectations:@[started] timeout:HJTestTimeout];
    [shared cancel];
    [shared cancel];
    [self waitForExpectations:@[ended] timeout:HJTestTimeout];
    for (HJTaskManager *manager in managers) XCTAssertEqual(manager.taskCount, 0u);
}

/// Runs `block` right before the first task of the batch is told that it is cancelled.
- (void)cancelBatch:(dispatch_block_t)cancel beforeFirstDelivery:(void (^)(NSString *key))block {
    __block BOOL first = YES;
    dispatch_block_t restore = HJReplaceMethod(HJTaskOperation.class, @selector(deliverCancellation), ^id(IMP original) {
        return ^(HJTaskOperation *operation) {
            if (first) {
                first = NO;
                block(operation.name);
            }
            ((void (*)(id, SEL))original)(operation, @selector(deliverCancellation));
        };
    });
    cancel();
    restore();
    XCTAssertFalse(first);
}

/// Two tasks run. While the first one is being told, the other calls its completion: too late, the
/// whole batch is cancelled already.
- (void)checkBatchIsClaimedBeforeDeliveryWithToken:(HJTaskCancellationToken *)token {
    HJTaskManager *manager = self.manager;
    XCTestExpectation *started = [self expectationWithDescription:@"both started"];
    started.expectedFulfillmentCount = 2;
    XCTestExpectation *ended = [self expectationWithDescription:@"both ended"];
    ended.expectedFulfillmentCount = 2;
    __block _Atomic int cancelCount = 0;
    NSMutableDictionary<NSString *, HJTaskCompletionHandler> *finish = [NSMutableDictionary dictionary];
    for (NSString *key in @[@"X", @"Y"]) {
        HJHookTask *task = [HJHookTask new];
        task.taskKey = key;
        task.onStart = ^(HJHookTask *running) {
            @synchronized (finish) { finish[key] = running.taskCompletion; }
            [started fulfill];
        };
        task.onCancel = ^(HJHookTask *running) { cancelCount++; };
        [manager runTask:task progress:nil completion:^(HJTaskKey k, HJTaskStage stage, id info, NSError *error) {
            XCTAssertEqual(stage, HJTaskStageCancelled);
            [ended fulfill];
        } cancellationToken:token];
    }
    [self waitForExpectations:@[started] timeout:HJTestTimeout];
    [self cancelBatch:^{
        if (token) [token cancel];
        else [manager cancelAll];
    } beforeFirstDelivery:^(NSString *key) {
        finish[[key isEqualToString:@"X"] ? @"Y" : @"X"](@"late", nil);
    }];
    [self waitForExpectations:@[ended] timeout:HJTestTimeout];
    // A task whose completion was accepted would not be told.
    XCTAssertEqual(cancelCount, 2);
    XCTAssertEqual(manager.taskCount, 0u);
}

- (void)testTokenClaimsRunningTasksBeforeDelivery {
    [self checkBatchIsClaimedBeforeDeliveryWithToken:[HJTaskCancellationToken new]];
}

- (void)testCancelAllClaimsRunningTasksBeforeDelivery {
    [self checkBatchIsClaimedBeforeDeliveryWithToken:nil];
}

/// B and C have a slot, but are checked for the last time only while cancelAll is delivering.
- (void)testCancelAllStartsNoTaskWaitingForSlotCheck {
    HJSlotTestManager *manager = [HJSlotTestManager new];
    manager.maxConcurrentTaskCount = 2;
    XCTestExpectation *reserved = [self expectationWithDescription:@"B and C reserved"];
    reserved.expectedFulfillmentCount = 2;
    XCTestExpectation *ended = [self expectationWithDescription:@"B and C ended"];
    ended.expectedFulfillmentCount = 2;
    dispatch_semaphore_t resume = dispatch_semaphore_create(0);
    dispatch_semaphore_t started = dispatch_semaphore_create(0);
    manager.beforeCheck = ^(NSString *key) {
        [reserved fulfill];
        XCTAssertEqual(dispatch_semaphore_wait(resume, HJTestDeadline()), 0);
    };
    manager.afterWithdrawal = ^(NSString *key) {};
    for (NSString *key in @[@"B", @"C"]) {
        HJHookTask *task = [HJHookTask new];
        task.taskKey = key;
        task.onStart = ^(HJHookTask *running) {
            XCTFail(@"%@ started during cancelAll", key);
            dispatch_semaphore_signal(started);
            running.taskCompletion(nil, nil);
        };
        [manager runTask:task progress:nil completion:^(HJTaskKey k, HJTaskStage stage, id info, NSError *error) {
            XCTAssertEqual(stage, HJTaskStageCancelled);
            [ended fulfill];
        }];
    }
    [self waitForExpectations:@[reserved] timeout:HJTestTimeout];
    [self cancelBatch:^{ [manager cancelAll]; } beforeFirstDelivery:^(NSString *key) {
        dispatch_semaphore_signal(resume);
        dispatch_semaphore_signal(resume);
        // Gives a task that wrongly passes the check the time to start.
        dispatch_semaphore_wait(started, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 5));
    }];
    [self waitForExpectations:@[ended] timeout:HJTestTimeout];
    XCTAssertEqual(manager.taskCount, 0u);
}

- (void)testCancelledTokenPreventsStart {
    HJTestTask *task = [HJTestTask new];
    XCTestExpectation *cancelled = [self expectationWithDescription:@"cancelled"];
    HJTaskCancellationToken *token = [HJTaskCancellationToken new];
    [token cancel];
    [self.manager runTask:task progress:^(HJTaskKey key, NSProgress *progress) {
        XCTFail(@"progress of a task that must not start");
    } completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
        XCTAssertEqual(stage, HJTaskStageCancelled);
        [cancelled fulfill];
    } cancellationToken:token];
    [self waitForExpectations:@[cancelled] timeout:HJTestTimeout];
    XCTAssertEqual(task.startCount, 0);
    XCTAssertEqual(task.cancelCount, 0);
    XCTAssertNil(task.taskCompletion);
}

/// The token decides before the busy check, and the running submission goes on.
- (void)testCancelledTokenWithBusyTaskIsCancelled {
    HJHookTask *task = [HJHookTask new];
    XCTestExpectation *started = [self expectationWithDescription:@"started"];
    XCTestExpectation *cancelled = [self expectationWithDescription:@"cancelled"];
    XCTestExpectation *finished = [self expectationWithDescription:@"running submission finished"];
    __block HJTaskCompletionHandler finish;
    task.onStart = ^(HJHookTask *runningTask) {
        finish = runningTask.taskCompletion;
        [started fulfill];
    };
    task.onCancel = ^(HJHookTask *runningTask) { XCTFail(@"the running submission was cancelled"); };
    HJTaskKey key = [self.manager runTask:task progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
        XCTAssertEqual(stage, HJTaskStageFinished);
        XCTAssertEqualObjects(info, @"done");
        [finished fulfill];
    }];
    [self waitForExpectations:@[started] timeout:HJTestTimeout];
    HJTaskCancellationToken *token = [HJTaskCancellationToken new];
    [token cancel];
    HJTaskKey returnedKey = [self.manager runTask:task progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
        XCTAssertEqual(stage, HJTaskStageCancelled);
        XCTAssertEqual(error.code, HJTaskErrorCancelled);
        XCTAssertNil(info);
        [cancelled fulfill];
    } cancellationToken:token];
    XCTAssertEqualObjects(returnedKey, key);
    [self waitForExpectations:@[cancelled] timeout:HJTestTimeout];
    XCTAssertTrue([self.manager containsTaskWithKey:key]);
    finish(@"done", nil);
    [self waitForExpectations:@[finished] timeout:HJTestTimeout];
}

- (void)testCancelAfterTaskCompletedDoesNotCallCancelTask {
    HJHookTask *task = [HJHookTask new];
    HJTaskManager *manager = self.manager;
    XCTestExpectation *cancelled = [self expectationWithDescription:@"cancelled"];
    task.onStart = ^(HJHookTask *runningTask) {
        runningTask.taskCompletion(@"discarded", nil);
        [manager cancelTask:runningTask];
    };
    task.onCancel = ^(HJHookTask *runningTask) {
        XCTFail(@"cancelTask after the task called its completion");
    };
    [manager runTask:task progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
        XCTAssertEqual(stage, HJTaskStageCancelled);
        XCTAssertNil(info);
        [cancelled fulfill];
    }];
    [self waitForExpectations:@[cancelled] timeout:HJTestTimeout];
}

- (void)testNoProgressAfterCancelRequest {
    HJHookTask *task = [HJHookTask new];
    __block NSOperation *operation;
    XCTestExpectation *cancelled = [self expectationWithDescription:@"cancelled"];
    task.onStart = ^(HJHookTask *runningTask) {
        HJTaskProgressHandler reportProgress = runningTask.taskProgress;
        [operation cancel];
        reportProgress([NSProgress progressWithTotalUnitCount:1]);
    };
    operation = [[HJTaskOperation alloc] initWithKey:@"key" task:task progress:^(NSProgress *progress) {
        XCTFail(@"progress after the cancel request");
    } completion:^(HJTaskStage stage, id info, NSError *error) {
        XCTAssertEqual(stage, HJTaskStageCancelled);
        [cancelled fulfill];
    }];
    [operation start];
    [self waitForExpectations:@[cancelled] timeout:HJTestTimeout];
}

- (void)testOperationStartedTwiceRunsTaskOnce {
    HJTestTask *task = [HJTestTask new];
    XCTestExpectation *finished = [self expectationWithDescription:@"finished"];
    NSOperation *operation = [[HJTaskOperation alloc] initWithKey:@"key" task:task progress:nil completion:^(HJTaskStage stage, id info, NSError *error) {
        XCTAssertEqual(stage, HJTaskStageFinished);
        [finished fulfill];
    }];
    [operation start];
    [operation start];
    [self waitForExpectations:@[finished] timeout:HJTestTimeout];
    [operation start];  // finished: does nothing
    XCTAssertTrue(operation.isFinished);
    XCTAssertFalse(operation.isExecuting);
    XCTAssertEqual(task.startCount, 1);

    // Cancelled before it starts: start only finishes it, once.
    HJTestTask *cancelledTask = [HJTestTask new];
    __block NSInteger completions = 0;
    NSOperation *cancelledOperation = [[HJTaskOperation alloc] initWithKey:@"key" task:cancelledTask progress:nil completion:^(HJTaskStage stage, id info, NSError *error) {
        XCTAssertEqual(stage, HJTaskStageCancelled);
        completions++;
    }];
    [cancelledOperation cancel];
    XCTAssertFalse(cancelledOperation.isFinished);
    [cancelledOperation start];
    [cancelledOperation start];
    XCTAssertTrue(cancelledOperation.isFinished);
    XCTAssertEqual(completions, 1);
    XCTAssertEqual(cancelledTask.startCount, 0);
}

- (void)testMaxConcurrentTaskCount {
    self.manager.maxConcurrentTaskCount = 2;
    __block NSInteger running = 0, maxRunning = 0;
    NSObject *lock = [NSObject new];
    NSMutableArray *expectations = [NSMutableArray array];
    for (int i = 0; i < 6; i++) {
        HJTestTask *task = [HJTestTask new];
        task.duration = 0.2;
        task.onStart = ^(HJTestTask *t) {
            @synchronized (lock) { running++; maxRunning = MAX(maxRunning, running); }
        };
        // Counted down when the task ends, not in the completion: that runs later on the main queue,
        // after the next task may already have started.
        task.onFinish = ^(HJTestTask *t) {
            @synchronized (lock) { running--; }
        };
        XCTestExpectation *done = [self expectationWithDescription:[NSString stringWithFormat:@"%d", i]];
        [expectations addObject:done];
        [self.manager runTask:task progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
            [done fulfill];
        }];
    }
    [self waitForExpectations:expectations timeout:HJTestTimeout];
    XCTAssertEqual(maxRunning, 2);
}

- (void)testCancelAll {
    NSMutableArray *expectations = [NSMutableArray array];
    self.manager.maxConcurrentTaskCount = 1;
    for (int i = 0; i < 4; i++) {
        HJTestTask *task = [HJTestTask new];
        task.duration = 2;
        XCTestExpectation *done = [self expectationWithDescription:[NSString stringWithFormat:@"%d", i]];
        [expectations addObject:done];
        [self.manager runTask:task progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
            XCTAssertEqual(stage, HJTaskStageCancelled);
            [done fulfill];
        }];
    }
    [self.manager cancelAll];
    [self waitForExpectations:expectations timeout:HJTestTimeout];
}

- (void)testReleasingManagerCancelsTasks {
    HJTestTask *task = [HJTestTask new];
    task.duration = 5;
    XCTestExpectation *started = [self expectationWithDescription:@"started"];
    task.onStart = ^(HJTestTask *t) { [started fulfill]; };
    XCTestExpectation *done = [self expectationWithDescription:@"completion"];
    @autoreleasepool {
        HJTaskManager *manager = [HJTaskManager new];
        [manager runTask:task progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
            XCTAssertEqual(stage, HJTaskStageCancelled);
            [done fulfill];
        }];
        [self waitForExpectations:@[started] timeout:HJTestTimeout];
    }
    [self waitForExpectations:@[done] timeout:HJTestTimeout];
}

- (void)testCallbackQueue {
    dispatch_queue_t queue = dispatch_queue_create("test.callback", DISPATCH_QUEUE_CONCURRENT);
    static void *kKey = &kKey;
    dispatch_queue_set_specific(queue, kKey, kKey, NULL);
    self.manager.callbackQueue = queue;
    XCTAssertEqual(self.manager.callbackQueue, queue);
    XCTestExpectation *done = [self expectationWithDescription:@"completion"];
    [self.manager runTask:[HJTestTask new] progress:^(HJTaskKey key, NSProgress *progress) {
        XCTAssertTrue(dispatch_get_specific(kKey) == kKey);
    } completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
        XCTAssertTrue(dispatch_get_specific(kKey) == kKey);
        [done fulfill];
    }];
    [self waitForExpectations:@[done] timeout:HJTestTimeout];
    self.manager.callbackQueue = nil;
    XCTAssertEqual(self.manager.callbackQueue, dispatch_get_main_queue());
}

- (void)testTaskRunsAtManagerQoS {
    self.manager.qualityOfService = NSQualityOfServiceUserInitiated;
    HJTestTask *task = [HJTestTask new];
    XCTestExpectation *done = [self expectationWithDescription:@"completion"];
    [self.manager runTask:task progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
        [done fulfill];
    }];
    [self waitForExpectations:@[done] timeout:HJTestTimeout];
    XCTAssertEqual(task.startQoS, QOS_CLASS_USER_INITIATED);
}

- (void)testCancelRunsAtManagerQoS {
    self.manager.qualityOfService = NSQualityOfServiceUtility;
    HJTaskManager *manager = self.manager;
    HJHookTask *task = [HJHookTask new];
    XCTestExpectation *started = [self expectationWithDescription:@"started"];
    XCTestExpectation *done = [self expectationWithDescription:@"completion"];
    __block qos_class_t startQoS = QOS_CLASS_UNSPECIFIED, callerQoS = QOS_CLASS_UNSPECIFIED, cancelQoS = QOS_CLASS_UNSPECIFIED;
    task.onStart = ^(HJHookTask *runningTask) {
        startQoS = qos_class_self();
        [started fulfill];
    };
    task.onCancel = ^(HJHookTask *runningTask) { cancelQoS = qos_class_self(); };
    [manager runTask:task progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
        [done fulfill];
    }];
    [self waitForExpectations:@[started] timeout:HJTestTimeout];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
        callerQoS = qos_class_self();
        [manager cancelTask:task];
    });
    [self waitForExpectations:@[done] timeout:HJTestTimeout];
    XCTAssertEqual(callerQoS, QOS_CLASS_USER_INTERACTIVE);
    XCTAssertEqual(startQoS, QOS_CLASS_UTILITY);
    XCTAssertEqual(cancelQoS, QOS_CLASS_UTILITY);
}

- (void)testCompletionFromAnotherQoSKeepsOperationQoS {
    HJHookTask *task = [HJHookTask new];
    XCTestExpectation *done = [self expectationWithDescription:@"completion"];
    __block qos_class_t completionQoS = QOS_CLASS_UNSPECIFIED;
    task.onStart = ^(HJHookTask *runningTask) {
        HJTaskCompletionHandler complete = runningTask.taskCompletion;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{ complete(nil, nil); });
    };
    NSOperation *operation = [[HJTaskOperation alloc] initWithKey:@"key" task:task progress:nil completion:^(HJTaskStage stage, id info, NSError *error) {
        completionQoS = qos_class_self();
        [done fulfill];
    }];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{ [operation start]; });
    [self waitForExpectations:@[done] timeout:HJTestTimeout];
    XCTAssertEqual(completionQoS, QOS_CLASS_UTILITY);
}

/// The older of two coalesced progress objects is released outside the lock: its dealloc can report.
- (void)testReplacedProgressCanReportFromDealloc {
    dispatch_queue_t queue = dispatch_queue_create("test.callback", DISPATCH_QUEUE_SERIAL);
    self.manager.callbackQueue = queue;
    HJHookTask *task = [HJHookTask new];
    XCTestExpectation *reported = [self expectationWithDescription:@"reported"];
    XCTestExpectation *done = [self expectationWithDescription:@"completion"];
    NSProgress *last = [NSProgress progressWithTotalUnitCount:3];
    __block NSInteger deallocs = 0;
    NSMutableArray *delivered = [NSMutableArray array];
    task.onStart = ^(HJHookTask *runningTask) {
        HJTaskProgressHandler report = runningTask.taskProgress;
        @autoreleasepool {
            HJHookProgress *first = [[HJHookProgress alloc] initWithParent:nil userInfo:nil];
            first.onDealloc = ^{
                deallocs++;
                report(last);
            };
            report(first);
        }
        report([NSProgress progressWithTotalUnitCount:2]);  // replaces and releases `first`
        XCTAssertEqual(deallocs, 1);
        [reported fulfill];
        runningTask.taskCompletion(nil, nil);
    };
    dispatch_suspend(queue);  // nothing is delivered: the reports are coalesced
    [self.manager runTask:task progress:^(HJTaskKey key, NSProgress *progress) {
        [delivered addObject:progress];
    } completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
        XCTAssertEqual(stage, HJTaskStageFinished);
        [done fulfill];
    }];
    [self waitForExpectations:@[reported] timeout:HJTestTimeout];
    dispatch_resume(queue);
    [self waitForExpectations:@[done] timeout:HJTestTimeout];
    XCTAssertEqual(delivered.count, 1u);
    XCTAssertEqual(delivered.firstObject, last);
}

/// Same for the progress block of an operation, which can hold the last reference to an object.
- (void)testProgressBlockIsReleasedOutsideTheLock {
    HJHookTask *task = [HJHookTask new];
    XCTestExpectation *released = [self expectationWithDescription:@"progress block released"];
    XCTestExpectation *done = [self expectationWithDescription:@"completion"];
    __block __weak NSOperation *weakOperation;
    NSOperation *operation;
    @autoreleasepool {
        HJHookProgress *captured = [[HJHookProgress alloc] initWithParent:nil userInfo:nil];
        captured.onDealloc = ^{
            XCTAssertTrue(weakOperation.isFinished);  // takes the lock of the operation
            [released fulfill];
        };
        operation = [[HJTaskOperation alloc] initWithKey:@"key" task:task progress:^(NSProgress *progress) {
            [captured totalUnitCount];
        } completion:^(HJTaskStage stage, id info, NSError *error) {
            [done fulfill];
        }];
    }
    weakOperation = operation;
    task.onStart = ^(HJHookTask *runningTask) { runningTask.taskCompletion(nil, nil); };
    [operation start];
    [self waitForExpectations:@[done, released] timeout:HJTestTimeout];
}

- (void)testSettingSameCallbackQueueKeepsCallbacksSerial {
    dispatch_queue_t queue = dispatch_queue_create("test.callback", DISPATCH_QUEUE_CONCURRENT);
    self.manager.callbackQueue = queue;
    dispatch_semaphore_t leaveFirst = dispatch_semaphore_create(0);
    XCTestExpectation *insideFirst = [self expectationWithDescription:@"inside first completion"];
    XCTestExpectation *firstDone = [self expectationWithDescription:@"first"];
    XCTestExpectation *secondEnded = [self expectationWithDescription:@"second task ended"];
    XCTestExpectation *secondDone = [self expectationWithDescription:@"second"];
    XCTestExpectation *overlap = [self expectationWithDescription:@"second completion during the first"];
    overlap.inverted = YES;
    HJHookTask *first = [HJHookTask new];
    first.onStart = ^(HJHookTask *runningTask) { runningTask.taskCompletion(nil, nil); };
    [self.manager runTask:first progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
        [insideFirst fulfill];
        dispatch_semaphore_wait(leaveFirst, HJTestDeadline());
        [firstDone fulfill];
    }];
    [self waitForExpectations:@[insideFirst] timeout:HJTestTimeout];

    self.manager.callbackQueue = queue;
    HJHookTask *second = [HJHookTask new];
    second.onStart = ^(HJHookTask *runningTask) {
        runningTask.taskCompletion(nil, nil);
        [secondEnded fulfill];
    };
    [self.manager runTask:second progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
        [overlap fulfill];
        [secondDone fulfill];
    }];
    [self waitForExpectations:@[secondEnded] timeout:HJTestTimeout];
    [self waitForExpectations:@[overlap] timeout:0.3];
    dispatch_semaphore_signal(leaveFirst);
    [self waitForExpectations:@[firstDone, secondDone] timeout:HJTestTimeout enforceOrder:YES];

    self.manager.callbackQueue = nil;
    self.manager.callbackQueue = nil;
    XCTAssertEqual(self.manager.callbackQueue, dispatch_get_main_queue());
}

/// taskCount / containsTaskWithKey: while cancelTask runs, for every way to cancel.
- (void)testTaskCountsUntilCancelEnds {
    HJTaskManager *manager = self.manager;
    __block HJTaskCancellationToken *token;
    NSDictionary<NSString *, void (^)(HJHookTask *)> *ways = @{
        @"cancelWithKey" : ^(HJHookTask *task) { [manager cancelWithKey:task.taskKey]; },
        @"cancelTask" : ^(HJHookTask *task) { [manager cancelTask:task]; },
        @"cancelAll" : ^(HJHookTask *task) { [manager cancelAll]; },
        @"token" : ^(HJHookTask *task) { [token cancel]; },
    };
    for (NSString *way in ways) {
        HJHookTask *task = [HJHookTask new];
        task.taskKey = way;
        token = [HJTaskCancellationToken new];
        XCTestExpectation *started = [self expectationWithDescription:@"started"];
        XCTestExpectation *insideCancel = [self expectationWithDescription:@"inside cancel"];  // fails if called twice
        XCTestExpectation *done = [self expectationWithDescription:@"completion"];
        dispatch_semaphore_t leaveCancel = dispatch_semaphore_create(0);
        task.onStart = ^(HJHookTask *runningTask) { [started fulfill]; };
        task.onCancel = ^(HJHookTask *runningTask) {
            [insideCancel fulfill];
            dispatch_semaphore_wait(leaveCancel, HJTestDeadline());
        };
        [manager runTask:task progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
            XCTAssertEqual(stage, HJTaskStageCancelled);
            XCTAssertEqual(manager.taskCount, 0u, @"%@", way);
            XCTAssertFalse([manager containsTaskWithKey:way], @"%@", way);
            [done fulfill];
        } cancellationToken:token];
        [self waitForExpectations:@[started] timeout:HJTestTimeout];
        ways[way](task);
        [self waitForExpectations:@[insideCancel] timeout:HJTestTimeout];
        XCTAssertEqual(manager.taskCount, 1u, @"%@", way);
        XCTAssertTrue([manager containsTaskWithKey:way], @"%@", way);
        // Cancelling again, in any way, does nothing.
        for (NSString *again in ways) ways[again](task);
        XCTAssertEqual(manager.taskCount, 1u, @"%@", way);
        dispatch_semaphore_signal(leaveCancel);
        [self waitForExpectations:@[done] timeout:HJTestTimeout];
    }
}

- (void)testReplacedTaskEndingKeepsNewerTask {
    HJHookTask *older = [HJHookTask new];
    older.taskKey = @"same";
    HJHookTask *newer = [HJHookTask new];
    newer.taskKey = @"same";
    XCTestExpectation *olderStarted = [self expectationWithDescription:@"older started"];
    XCTestExpectation *insideCancel = [self expectationWithDescription:@"inside cancel"];
    XCTestExpectation *olderDone = [self expectationWithDescription:@"older"];
    XCTestExpectation *newerDone = [self expectationWithDescription:@"newer"];
    dispatch_semaphore_t leaveCancel = dispatch_semaphore_create(0);
    older.onStart = ^(HJHookTask *runningTask) { [olderStarted fulfill]; };
    older.onCancel = ^(HJHookTask *runningTask) {
        [insideCancel fulfill];
        dispatch_semaphore_wait(leaveCancel, HJTestDeadline());
    };
    [self.manager runTask:older progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
        XCTAssertEqual(stage, HJTaskStageCancelled);
        [olderDone fulfill];
    }];
    [self waitForExpectations:@[olderStarted] timeout:HJTestTimeout];
    // Cancelled by key first: it still holds the key when the newer task takes it.
    [self.manager cancelWithKey:@"same"];
    [self waitForExpectations:@[insideCancel] timeout:HJTestTimeout];
    [self.manager runTask:newer progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
        XCTAssertEqual(stage, HJTaskStageCancelled);
        [newerDone fulfill];
    }];
    XCTAssertEqual(self.manager.taskCount, 1u);
    dispatch_semaphore_signal(leaveCancel);
    [self waitForExpectations:@[olderDone] timeout:HJTestTimeout];
    XCTAssertEqual(self.manager.taskCount, 1u);
    XCTAssertTrue([self.manager containsTaskWithKey:@"same"]);
    [self.manager cancelWithKey:@"same"];
    [self waitForExpectations:@[newerDone] timeout:HJTestTimeout];
    XCTAssertEqual(self.manager.taskCount, 0u);
}

/// A task cancelled while queued is released at once, not when the running task frees the slot.
- (void)testCancelledQueuedTasksAreReleased {
    self.manager.maxConcurrentTaskCount = 1;
    const NSUInteger count = 20;
    XCTestExpectation *started = [self expectationWithDescription:@"started"];
    XCTestExpectation *finished = [self expectationWithDescription:@"running task finished"];
    XCTestExpectation *cancelled = [self expectationWithDescription:@"cancelled"];
    cancelled.expectedFulfillmentCount = count;
    XCTestExpectation *released = [self expectationWithDescription:@"released"];
    released.expectedFulfillmentCount = count;
    __block HJTaskCompletionHandler finish;
    HJHookTask *running = [HJHookTask new];
    running.onStart = ^(HJHookTask *runningTask) {
        finish = runningTask.taskCompletion;
        [started fulfill];
    };
    [self.manager runTask:running progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
        XCTAssertEqual(stage, HJTaskStageFinished);
        [finished fulfill];
    }];
    [self waitForExpectations:@[started] timeout:HJTestTimeout];
    for (NSUInteger i = 0; i < count; i++) {
        @autoreleasepool {
            HJHookTask *queued = [self taskWithDealloc:^{ [released fulfill]; }];
            [self.manager runTask:queued progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
                XCTAssertEqual(stage, HJTaskStageCancelled);
                [cancelled fulfill];
            }];
            [self.manager cancelTask:queued];
        }
    }
    [self waitForExpectations:@[cancelled, released] timeout:HJTestTimeout];
    XCTAssertEqual(self.manager.taskCount, 1u);
    finish(nil, nil);
    [self waitForExpectations:@[finished] timeout:HJTestTimeout];
}

/// Number of operations in the queue under the manager (a private ivar).
- (NSUInteger)operationCount {
    return [[self.manager valueForKey:@"operationQueue"] operationCount];
}

/// Nothing of the tasks cancelled while queued stays behind, and the slot still works.
- (void)testCancelledQueuedTasksLeaveTheQueue {
    self.manager.maxConcurrentTaskCount = 1;
    const NSUInteger count = 1000;
    XCTestExpectation *started = [self expectationWithDescription:@"started"];
    XCTestExpectation *cancelled = [self expectationWithDescription:@"cancelled"];
    cancelled.expectedFulfillmentCount = count;
    __block HJTaskCompletionHandler finish;
    HJHookTask *running = [HJHookTask new];
    running.onStart = ^(HJHookTask *runningTask) {
        finish = runningTask.taskCompletion;
        [started fulfill];
    };
    [self.manager runTask:running progress:nil completion:nil];
    [self waitForExpectations:@[started] timeout:HJTestTimeout];
    NSHashTable<HJTaskKey> *keys = [NSHashTable hashTableWithOptions:NSPointerFunctionsWeakMemory | NSPointerFunctionsObjectPointerPersonality];
    for (NSUInteger i = 0; i < count; i++) {
        @autoreleasepool {
            HJTaskKey key = [self.manager runTask:[HJHookTask new] progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
                XCTAssertEqual(stage, HJTaskStageCancelled);
                [cancelled fulfill];
            }];
            [keys addObject:key];
            [self.manager cancelWithKey:key];
        }
    }
    XCTAssertEqual(self.manager.taskCount, 1u);
    // At most the running task: whether the queue holds it is up to the manager.
    XCTAssertLessThanOrEqual(self.operationCount, 1u);
    [self waitForExpectations:@[cancelled] timeout:HJTestTimeout];
    @autoreleasepool {
        // The last callback block is released right after it has returned to the main queue.
        [NSRunLoop.mainRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
        XCTAssertEqual(keys.allObjects.count, 0u, @"keys of cancelled tasks are still alive");
    }

    XCTestExpectation *nextDone = [self expectationWithDescription:@"next task runs"];
    XCTestExpectation *early = [self expectationWithDescription:@"next task runs without a slot"];
    early.inverted = YES;
    HJHookTask *next = [HJHookTask new];
    next.onStart = ^(HJHookTask *runningTask) {
        [early fulfill];
        runningTask.taskCompletion(nil, nil);
    };
    [self.manager runTask:next progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
        XCTAssertEqual(stage, HJTaskStageFinished);
        [nextDone fulfill];
    }];
    [self waitForExpectations:@[early] timeout:0.1];
    finish(nil, nil);
    [self waitForExpectations:@[nextDone] timeout:HJTestTimeout];
}

/// The slots freed by cancelAll do not start tasks that it is about to cancel.
- (void)testCancelAllStartsNoWaitingTask {
    const NSUInteger count = 2000;
    self.manager.maxConcurrentTaskCount = 1;
    XCTestExpectation *started = [self expectationWithDescription:@"started"];
    XCTestExpectation *cancelled = [self expectationWithDescription:@"cancelled"];
    cancelled.expectedFulfillmentCount = count;
    __block _Atomic int startedCount = 0;
    for (NSUInteger i = 0; i < count; i++) {
        HJHookTask *task = [HJHookTask new];
        task.onStart = ^(HJHookTask *runningTask) {
            startedCount++;
            if (i == 0) [started fulfill];
        };
        [self.manager runTask:task progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
            XCTAssertEqual(stage, HJTaskStageCancelled);
            [cancelled fulfill];
        }];
    }
    [self waitForExpectations:@[started] timeout:HJTestTimeout];
    [self.manager cancelAll];
    [self waitForExpectations:@[cancelled] timeout:HJTestTimeout];
    XCTAssertEqual(startedCount, 1);
    XCTAssertEqual(self.manager.taskCount, 0u);
}

/// Raising the limit starts waiting tasks in submission order, lowering it stops no running task.
- (void)testChangingMaxConcurrentTaskCountWhileTasksWait {
    const NSUInteger count = 8;
    NSMutableArray<XCTestExpectation *> *started = [NSMutableArray array];
    NSMutableArray<HJHookTask *> *tasks = [NSMutableArray array];
    __block _Atomic int startedCount = 0;
    self.manager.maxConcurrentTaskCount = 1;
    for (NSUInteger i = 0; i < count; i++) {
        XCTestExpectation *expectation = [self expectationWithDescription:[NSString stringWithFormat:@"started %lu", (unsigned long)i]];
        [started addObject:expectation];
        HJHookTask *task = [HJHookTask new];
        task.onStart = ^(HJHookTask *runningTask) {
            startedCount++;
            [expectation fulfill];
        };
        [tasks addObject:task];
        [self.manager runTask:task progress:nil completion:nil];
    }
    [self waitForExpectations:@[started[0]] timeout:HJTestTimeout];
    [self pause];
    XCTAssertEqual(startedCount, 1);

    self.manager.maxConcurrentTaskCount = 3;
    XCTAssertEqual(self.manager.maxConcurrentTaskCount, 3);
    [self waitForExpectations:@[started[1], started[2]] timeout:HJTestTimeout];
    [self pause];
    XCTAssertEqual(startedCount, 3);

    self.manager.maxConcurrentTaskCount = 1;
    tasks[0].taskCompletion(nil, nil);
    tasks[1].taskCompletion(nil, nil);
    [self pause];
    XCTAssertEqual(startedCount, 3, @"one task still runs: the lower limit is used up");
    tasks[2].taskCompletion(nil, nil);
    [self waitForExpectations:@[started[3]] timeout:HJTestTimeout];
    [self pause];
    XCTAssertEqual(startedCount, 4);

    self.manager.maxConcurrentTaskCount = -1;
    XCTAssertEqual(self.manager.maxConcurrentTaskCount, 0);
    [self waitForExpectations:[started subarrayWithRange:NSMakeRange(4, count - 4)] timeout:HJTestTimeout];
}

/// Lets anything that should not happen show up.
- (void)pause {
    [NSRunLoop.mainRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
}

/// The last scheduled starts, which find no task to start, can be late on a busy machine.
- (void)verifyOperationQueueDrains {
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:HJTestTimeout];
    while (self.operationCount > 0 && deadline.timeIntervalSinceNow > 0) [self pause];
    XCTAssertEqual(self.operationCount, 0u);
}

/// Submissions and cancels from many threads: never over the limit, and every task completes.
- (void)testConcurrentSubmitAndCancelKeepsLimit {
    const int count = 2000, limit = 4;
    HJTaskManager *manager = self.manager;
    manager.maxConcurrentTaskCount = limit;
    __block _Atomic int running = 0, overLimit = 0;
    XCTestExpectation *completed = [self expectationWithDescription:@"completed"];
    completed.expectedFulfillmentCount = count;
    for (int i = 0; i < count; i++) {
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            HJHookTask *task = [HJHookTask new];
            if (i % 7 == 0) task.taskKey = @"shared";
            task.onStart = ^(HJHookTask *runningTask) {
                if (++running > limit) overLimit++;
                usleep(10);
                running--;
                runningTask.taskCompletion(nil, nil);
            };
            [manager runTask:task progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
                [completed fulfill];
            }];
            if (i % 3 == 0) [manager cancelTask:task];
            if (i % 500 == 0) [manager cancelAll];
        });
    }
    [self waitForExpectations:@[completed] timeout:HJStressTimeout];
    XCTAssertEqual(overLimit, 0);
    XCTAssertEqual(manager.taskCount, 0u);
    [self pause];
    [self verifyOperationQueueDrains];
}

/// The thread that submits the replacement stops after it is published, before the older task is told
/// to cancel. Once the replacement has started, the older task must not end as finished.
- (void)verifyReplacementWhilePausedWithMiddleTask:(BOOL)withMiddleTask {
    HJTaskManager *manager = self.manager;
    XCTestExpectation *olderStarted = [self expectationWithDescription:@"older started"];
    XCTestExpectation *olderDone = [self expectationWithDescription:@"older"];
    XCTestExpectation *paused = [self expectationWithDescription:@"paused"];
    XCTestExpectation *newestStarted = [self expectationWithDescription:@"newest started"];
    XCTestExpectation *newestDone = [self expectationWithDescription:@"newest"];
    __block HJTaskCompletionHandler finishOlder;
    HJHookTask *older = [HJHookTask new];
    older.taskKey = @"same";
    older.onStart = ^(HJHookTask *runningTask) {
        finishOlder = runningTask.taskCompletion;
        [olderStarted fulfill];
    };
    [manager runTask:older progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
        XCTAssertEqual(stage, HJTaskStageCancelled, @"a replaced task ended as finished");
        XCTAssertNil(info);
        [olderDone fulfill];
    }];
    [self waitForExpectations:@[olderStarted] timeout:HJTestTimeout];

    dispatch_semaphore_t resume = dispatch_semaphore_create(0);
    __block _Atomic BOOL pauseNext = YES;
    dispatch_block_t restore = HJReplaceMethod(HJTaskOperation.class, @selector(deliverCancellation), ^id(IMP original) {
        return ^(HJTaskOperation *operation) {
            if (atomic_exchange(&pauseNext, NO)) {
                [paused fulfill];
                dispatch_semaphore_wait(resume, HJTestDeadline());
            }
            ((void (*)(id, SEL))original)(operation, @selector(deliverCancellation));
        };
    });
    HJHookTask *newest = [HJHookTask new];
    newest.taskKey = @"same";
    newest.onStart = ^(HJHookTask *runningTask) {
        [newestStarted fulfill];
        runningTask.taskCompletion(nil, nil);
    };
    HJTaskCompletionBlock newestCompletion = ^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
        XCTAssertEqual(stage, HJTaskStageFinished);
        [newestDone fulfill];
    };
    HJHookTask *middle = [HJHookTask new];
    middle.taskKey = @"same";
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        if (withMiddleTask) [manager runTask:middle progress:nil completion:nil];
        else [manager runTask:newest progress:nil completion:newestCompletion];
    });
    [self waitForExpectations:@[paused] timeout:HJTestTimeout];
    if (withMiddleTask) [manager runTask:newest progress:nil completion:newestCompletion];
    else manager.maxConcurrentTaskCount = 8;  // starts the waiting tasks from this thread
    [self waitForExpectations:@[newestStarted] timeout:HJTestTimeout];
    finishOlder(@"stale", nil);
    [self pause];
    dispatch_semaphore_signal(resume);
    [self waitForExpectations:@[olderDone, newestDone] timeout:HJTestTimeout];
    restore();
    XCTAssertEqual(manager.taskCount, 0u);
}

- (void)testReplacedTaskCannotFinishAfterNewerStarted {
    [self verifyReplacementWhilePausedWithMiddleTask:NO];
}

- (void)testTaskReplacedTwiceCannotFinishAfterNewestStarted {
    [self verifyReplacementWhilePausedWithMiddleTask:YES];
}

/// `raiseLimit` raises the limit from 1 to 5 and returns with the starts held back. The limit is
/// lowered again before they go on: only the first task may run until it ends, then the others in order.
- (void)verifyLoweredLimitAfter:(void (^)(void))raiseLimit resume:(void (^)(void))resumeStarts {
    HJTaskManager *manager = self.manager;
    manager.maxConcurrentTaskCount = 1;
    const int count = 5;
    __block _Atomic int startedCount = 0;
    __block HJTaskCompletionHandler finishFirst;
    XCTestExpectation *firstStarted = [self expectationWithDescription:@"first started"];
    XCTestExpectation *done = [self expectationWithDescription:@"completions"];
    done.expectedFulfillmentCount = count;
    for (int i = 0; i < count; i++) {
        HJHookTask *task = [HJHookTask new];
        task.onStart = ^(HJHookTask *runningTask) {
            XCTAssertEqual(startedCount++, i);
            if (i == 0) {
                finishFirst = runningTask.taskCompletion;
                [firstStarted fulfill];
            } else {
                runningTask.taskCompletion(nil, nil);
            }
        };
        [manager runTask:task progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
            XCTAssertEqual(stage, HJTaskStageFinished);
            [done fulfill];
        }];
    }
    [self waitForExpectations:@[firstStarted] timeout:HJTestTimeout];
    raiseLimit();
    XCTAssertEqual(manager.maxConcurrentTaskCount, count);
    manager.maxConcurrentTaskCount = 1;
    resumeStarts();
    [self pause];
    XCTAssertEqual(startedCount, 1, @"started although the only slot is taken");
    finishFirst(nil, nil);
    [self waitForExpectations:@[done] timeout:HJTestTimeout];
}

/// The thread that raised the limit stops before the queue under the manager gets anything.
- (void)testLoweringLimitWhileStartsAreEnqueued {
    HJTaskManager *manager = self.manager;
    XCTestExpectation *paused = [self expectationWithDescription:@"paused"];
    dispatch_semaphore_t resume = dispatch_semaphore_create(0);
    __block _Atomic BOOL pauseNext = YES;
    NSMutableArray<dispatch_block_t> *restores = [NSMutableArray array];
    [self verifyLoweredLimitAfter:^{
        for (NSString *name in @[@"addOperation:", @"addOperationWithBlock:"]) {
            SEL selector = NSSelectorFromString(name);
            [restores addObject:HJReplaceMethod(NSOperationQueue.class, selector, ^id(IMP original) {
                return ^(NSOperationQueue *queue, id operation) {
                    if (atomic_exchange(&pauseNext, NO)) {
                        [paused fulfill];
                        dispatch_semaphore_wait(resume, HJTestDeadline());
                    }
                    ((void (*)(id, SEL, id))original)(queue, selector, operation);
                };
            })];
        }
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ manager.maxConcurrentTaskCount = 5; });
        [self waitForExpectations:@[paused] timeout:HJTestTimeout];
    } resume:^{ dispatch_semaphore_signal(resume); }];
    for (dispatch_block_t restore in restores) restore();
}

/// The queue under the manager has got the starts, but has not run them yet.
- (void)testLoweringLimitBeforeEnqueuedStartsRun {
    HJTaskManager *manager = self.manager;
    NSOperationQueue *queue = [manager valueForKey:@"operationQueue"];
    [self verifyLoweredLimitAfter:^{
        queue.suspended = YES;
        manager.maxConcurrentTaskCount = 5;
    } resume:^{ queue.suspended = NO; }];
}

/// Number of waiting or running operations, read under the lock of the manager.
- (NSUInteger)countOf:(NSString *)name {
    HJTaskManager *manager = self.manager;
    Ivar lockIvar = class_getInstanceVariable(HJTaskManager.class, "_lock");
    os_unfair_lock_t lock = (os_unfair_lock_t)((uint8_t *)(__bridge void *)manager + ivar_getOffset(lockIvar));
    id operations = [manager valueForKey:name];
    os_unfair_lock_lock(lock);
    NSUInteger count = [operations count];
    os_unfair_lock_unlock(lock);
    return count;
}

/// Starts a task that runs until the returned block is called, then runs `submit` with a limit of
/// `limit`, stops the operations that got a slot before they start, and lowers the limit to 1.
/// Returns once they wait again.
- (dispatch_block_t)withdrawSlotsWithLimit:(NSInteger)limit submit:(void (^)(void))submit {
    HJTaskManager *manager = self.manager;
    manager.maxConcurrentTaskCount = limit;
    XCTestExpectation *started = [self expectationWithDescription:@"running"];
    __block HJTaskCompletionHandler finish;
    HJHookTask *running = [HJHookTask new];
    running.onStart = ^(HJHookTask *task) {
        finish = task.taskCompletion;
        [started fulfill];
    };
    [manager runTask:running progress:nil completion:nil];
    [self waitForExpectations:@[started] timeout:HJTestTimeout];

    dispatch_semaphore_t resume = dispatch_semaphore_create(0);
    XCTestExpectation *paused = [self expectationWithDescription:@"paused"];
    paused.expectedFulfillmentCount = limit - 1;
    dispatch_block_t restore = HJReplaceMethod(HJTaskOperation.class, @selector(start), ^id(IMP original) {
        return ^(HJTaskOperation *operation) {
            [paused fulfill];
            dispatch_semaphore_wait(resume, HJTestDeadline());
            ((void (*)(id, SEL))original)(operation, @selector(start));
        };
    });
    submit();
    [self waitForExpectations:@[paused] timeout:HJTestTimeout];
    restore();
    manager.maxConcurrentTaskCount = 1;
    for (NSInteger i = 1; i < limit; i++) dispatch_semaphore_signal(resume);
    for (int i = 0; i < 3000 && [self countOf:@"running"] > 1; i++) usleep(10000);
    XCTAssertEqual([self countOf:@"running"], 1u);
    return ^{ finish(nil, nil); };
}

/// Lowered after tasks got their slots, before they started: they wait again and keep their order,
/// ahead of the tasks submitted later.
- (void)testTasksWithSlotsWaitAgainAfterLoweringLimit {
    HJTaskManager *manager = self.manager;
    const int count = 8;
    NSMutableArray<NSNumber *> *order = [NSMutableArray array];
    NSMutableArray<NSNumber *> *expected = [NSMutableArray array];
    __block _Atomic int runningCount = 0;
    XCTestExpectation *done = [self expectationWithDescription:@"completions"];
    done.expectedFulfillmentCount = count;
    dispatch_block_t finish = [self withdrawSlotsWithLimit:5 submit:^{
        for (int i = 0; i < count; i++) {
            [expected addObject:@(i)];
            HJHookTask *task = [HJHookTask new];
            task.onStart = ^(HJHookTask *runningTask) {
                XCTAssertEqual(++runningCount, 1);
                @synchronized (order) { [order addObject:@(i)]; }
                runningCount--;
                runningTask.taskCompletion(nil, nil);
            };
            [manager runTask:task progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
                XCTAssertEqual(stage, HJTaskStageFinished);
                [done fulfill];
            }];
        }
    }];
    [self pause];
    @synchronized (order) { XCTAssertEqual(order.count, 0u, @"started although the only slot is taken"); }
    finish();
    [self waitForExpectations:@[done] timeout:HJTestTimeout];
    XCTAssertEqualObjects(order, expected);
}

/// None has started when the limit is lowered: the first one keeps its slot, whichever is asked first.
- (void)testFirstSubmittedTaskKeepsSlotAfterLoweringLimit {
    HJTaskManager *manager = self.manager;
    const int count = 4;
    manager.maxConcurrentTaskCount = count;
    NSMutableArray<HJTaskOperation *> *operations = [NSMutableArray array];
    XCTestExpectation *paused = [self expectationWithDescription:@"paused"];
    paused.expectedFulfillmentCount = count;
    dispatch_block_t restore = HJReplaceMethod(HJTaskOperation.class, @selector(start), ^id(IMP original) {
        return ^(HJTaskOperation *operation) {
            @synchronized (operations) { [operations addObject:operation]; }
            [paused fulfill];
        };
    });
    NSMutableArray<NSString *> *order = [NSMutableArray array];
    XCTestExpectation *done = [self expectationWithDescription:@"completions"];
    done.expectedFulfillmentCount = count;
    for (int i = 0; i < count; i++) {
        HJHookTask *task = [HJHookTask new];
        task.taskKey = @(i).stringValue;
        task.onStart = ^(HJHookTask *runningTask) {
            @synchronized (order) { [order addObject:runningTask.taskKey]; }
            runningTask.taskCompletion(nil, nil);
        };
        [manager runTask:task progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
            [done fulfill];
        }];
    }
    [self waitForExpectations:@[paused] timeout:HJTestTimeout];
    restore();
    manager.maxConcurrentTaskCount = 1;
    // The last one is asked first.
    [operations sortUsingDescriptors:@[[NSSortDescriptor sortDescriptorWithKey:@"key" ascending:NO]]];
    for (HJTaskOperation *operation in operations) {
        [operation start];
        usleep(20000);
    }
    [self waitForExpectations:@[done] timeout:HJTestTimeout];
    XCTAssertEqualObjects(order, (@[@"0", @"1", @"2", @"3"]));
}

/// A ends after B has returned to the waiting queue but before C checks its reservation. The limit is
/// lowered to `limit`: with more than 1, other tasks keep the rest of the slots until B and C are done.
- (void)checkPartialWithdrawalWithLimit:(NSInteger)limit cancellingFirst:(BOOL)cancel {
    HJSlotTestManager *manager = [HJSlotTestManager new];
    manager.maxConcurrentTaskCount = limit + 2;
    XCTestExpectation *ready = [self expectationWithDescription:@"A and others started, B and C reserved"];
    ready.expectedFulfillmentCount = limit + 2;
    XCTestExpectation *withdrawn = [self expectationWithDescription:@"B waiting again"];
    XCTestExpectation *ended = [self expectationWithDescription:@"A released its slot"];
    XCTestExpectation *done = [self expectationWithDescription:@"B and C finished"];
    done.expectedFulfillmentCount = 2;
    XCTestExpectation *allEnded = [self expectationWithDescription:@"all completions"];
    allEnded.expectedFulfillmentCount = limit + 2;
    dispatch_semaphore_t resumeB = dispatch_semaphore_create(0);
    dispatch_semaphore_t resumeC = dispatch_semaphore_create(0);
    manager.beforeCheck = ^(NSString *key) {
        [ready fulfill];
        dispatch_semaphore_t gate = [key isEqualToString:@"B"] ? resumeB : resumeC;
        XCTAssertEqual(dispatch_semaphore_wait(gate, HJTestDeadline()), 0);
    };
    manager.afterWithdrawal = ^(NSString *key) {
        if ([key isEqualToString:@"B"]) [withdrawn fulfill];
    };
    NSMutableArray *order = [NSMutableArray array];
    __block HJTaskCompletionHandler finishA;
    __block _Atomic NSInteger runningCount = 0;
    for (NSInteger i = 1; i < limit; i++) {
        HJHookTask *other = [HJHookTask new];
        other.onStart = ^(HJHookTask *running) {
            XCTAssertLessThanOrEqual(++runningCount, limit);
            [ready fulfill];
        };
        [manager runTask:other progress:nil completion:^(HJTaskKey k, HJTaskStage stage, id info, NSError *error) {
            XCTAssertEqual(stage, HJTaskStageCancelled);
            [allEnded fulfill];
        }];
    }
    for (NSString *key in @[@"A", @"B", @"C"]) {
        HJHookTask *task = [HJHookTask new];
        task.taskKey = key;
        task.onStart = ^(HJHookTask *running) {
            XCTAssertLessThanOrEqual(++runningCount, limit);
            @synchronized (order) { [order addObject:key]; }
            if ([key isEqualToString:@"A"]) {
                finishA = running.taskCompletion;
                [ready fulfill];
            } else {
                runningCount--;
                running.taskCompletion(nil, nil);
            }
        };
        [manager runTask:task progress:nil completion:^(HJTaskKey k, HJTaskStage stage, id info, NSError *error) {
            BOOL first = [k isEqualToString:@"A"];
            XCTAssertEqual(stage, first && cancel ? HJTaskStageCancelled : HJTaskStageFinished);
            [(first ? ended : done) fulfill];
            [allEnded fulfill];
        }];
    }
    [self waitForExpectations:@[ready] timeout:HJTestTimeout];
    manager.maxConcurrentTaskCount = limit;
    dispatch_semaphore_signal(resumeB);
    [self waitForExpectations:@[withdrawn] timeout:HJTestTimeout];
    runningCount--;  // A
    if (cancel) [manager cancelWithKey:@"A"];
    else if (finishA) finishA(nil, nil);
    [self waitForExpectations:@[ended] timeout:HJTestTimeout];
    dispatch_semaphore_signal(resumeC);
    [self waitForExpectations:@[done] timeout:HJTestTimeout];
    XCTAssertEqualObjects(order, (@[@"A", @"B", @"C"]));
    [manager cancelAll];
    [self waitForExpectations:@[allEnded] timeout:HJTestTimeout];
    XCTAssertEqual(manager.taskCount, 0u);
}

- (void)testPartialWithdrawalWhenFirstTaskFinishes {
    [self checkPartialWithdrawalWithLimit:1 cancellingFirst:NO];
}

- (void)testPartialWithdrawalWhenFirstTaskIsCancelled {
    [self checkPartialWithdrawalWithLimit:1 cancellingFirst:YES];
}

- (void)testPartialWithdrawalWithLimitAboveOne {
    [self checkPartialWithdrawalWithLimit:2 cancellingFirst:NO];
    [self checkPartialWithdrawalWithLimit:3 cancellingFirst:YES];
}

- (void)testWithdrawnTaskStartsWhenLimitIsRaised {
    HJTaskManager *manager = self.manager;
    XCTestExpectation *done = [self expectationWithDescription:@"completion"];
    HJTestTask *task = [HJTestTask new];
    dispatch_block_t finish = [self withdrawSlotsWithLimit:2 submit:^{
        [manager runTask:task progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
            XCTAssertEqual(stage, HJTaskStageFinished);
            [done fulfill];
        }];
    }];
    XCTAssertEqual(task.startCount, 0);
    manager.maxConcurrentTaskCount = 2;
    [self waitForExpectations:@[done] timeout:HJTestTimeout];
    XCTAssertEqual(task.startCount, 1);
    finish();
}

/// Ends a task that waits again, with `cancel`: completed once, as cancelled, without a slot, and released.
- (void)verifyWithdrawnTaskIsCancelledBy:(void (^)(HJTaskManager *manager, HJTestTask *task, HJTaskCancellationToken *token))cancel {
    HJTaskManager *manager = self.manager;
    HJTaskCancellationToken *token = [HJTaskCancellationToken new];
    XCTestExpectation *done = [self expectationWithDescription:@"completion"];
    done.assertForOverFulfill = YES;
    __weak HJTestTask *weakTask = nil;
    dispatch_block_t finish = nil;
    @autoreleasepool {
        HJTestTask *task = [HJTestTask new];
        task.taskKey = @"withdrawn";
        weakTask = task;
        finish = [self withdrawSlotsWithLimit:2 submit:^{
            [manager runTask:task progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
                XCTAssertEqual(stage, HJTaskStageCancelled);
                [done fulfill];
            } cancellationToken:token];
        }];
        cancel(manager, task, token);
        [self waitForExpectations:@[done] timeout:HJTestTimeout];
        XCTAssertEqual(task.startCount, 0);
        XCTAssertEqual(task.cancelCount, 0, @"never started");
    }
    finish();
    for (int i = 0; i < 300 && (manager.taskCount > 0 || weakTask); i++) [self pause];
    XCTAssertNil(weakTask);
    XCTAssertEqual(manager.taskCount, 0u);
    XCTAssertEqual([self countOf:@"waiting"], 0u);
    XCTAssertEqual([self countOf:@"running"], 0u);
}

- (void)testCancellingWithdrawnTask {
    [self verifyWithdrawnTaskIsCancelledBy:^(HJTaskManager *manager, HJTestTask *task, HJTaskCancellationToken *token) {
        [manager cancelTask:task];
    }];
}

- (void)testCancellingTokenOfWithdrawnTask {
    [self verifyWithdrawnTaskIsCancelledBy:^(HJTaskManager *manager, HJTestTask *task, HJTaskCancellationToken *token) {
        [token cancel];
    }];
}

- (void)testCancelAllWithWithdrawnTask {
    [self verifyWithdrawnTaskIsCancelledBy:^(HJTaskManager *manager, HJTestTask *task, HJTaskCancellationToken *token) {
        [manager cancelAll];
    }];
}

- (void)testReplacingWithdrawnTask {
    XCTestExpectation *newerDone = [self expectationWithDescription:@"newer"];
    [self verifyWithdrawnTaskIsCancelledBy:^(HJTaskManager *manager, HJTestTask *task, HJTaskCancellationToken *token) {
        HJTestTask *newer = [HJTestTask new];
        newer.taskKey = task.taskKey;
        [manager runTask:newer progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
            XCTAssertEqual(stage, HJTaskStageFinished);
            [newerDone fulfill];
        }];
    }];
    [self waitForExpectations:@[newerDone] timeout:HJTestTimeout];
}

- (void)testReleasingManagerCancelsWithdrawnTask {
    XCTestExpectation *done = [self expectationWithDescription:@"completion"];
    HJTestTask *task = [HJTestTask new];
    __weak HJTaskManager *weakManager = self.manager;
    @autoreleasepool {
        [self withdrawSlotsWithLimit:2 submit:^{
            [weakManager runTask:task progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
                XCTAssertEqual(stage, HJTaskStageCancelled);
                [done fulfill];
            }];
        }];
        self.manager = nil;
    }
    [self waitForExpectations:@[done] timeout:HJTestTimeout];
    XCTAssertNil(weakManager);
    XCTAssertEqual(task.startCount, 0);
}

/// The slot that gets free is meant for a later task, which is cancelled before its start runs: the
/// withdrawn task has to get it.
- (void)testWithdrawnTaskGetsSlotOfCancelledTask {
    HJTaskManager *manager = self.manager;
    NSOperationQueue *queue = [manager valueForKey:@"operationQueue"];
    HJTestTask *withdrawn = [HJTestTask new];
    HJTestTask *later = [HJTestTask new];
    XCTestExpectation *withdrawnDone = [self expectationWithDescription:@"withdrawn"];
    XCTestExpectation *laterDone = [self expectationWithDescription:@"later"];
    dispatch_block_t finish = [self withdrawSlotsWithLimit:2 submit:^{
        [manager runTask:withdrawn progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
            XCTAssertEqual(stage, HJTaskStageFinished);
            [withdrawnDone fulfill];
        }];
        // A start is enqueued for the later task, and held back until it is cancelled.
        queue.suspended = YES;
        manager.maxConcurrentTaskCount = 3;
        [manager runTask:later progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
            XCTAssertEqual(stage, HJTaskStageCancelled);
            [laterDone fulfill];
        }];
    }];
    finish();
    for (int i = 0; i < 3000 && [self countOf:@"running"] > 0; i++) usleep(10000);
    [manager cancelTask:later];
    [self waitForExpectations:@[laterDone] timeout:HJTestTimeout];
    queue.suspended = NO;
    [self waitForExpectations:@[withdrawnDone] timeout:HJTestTimeout];
    XCTAssertEqual(manager.taskCount, 0u);
}

/// The quality of service is changed while a task waits again: it starts, and is cancelled, at the
/// new one, like a task that has not had a slot yet.
- (void)testWithdrawnTaskRunsAtCurrentQoS {
    HJTaskManager *manager = self.manager;
    manager.qualityOfService = NSQualityOfServiceUtility;
    __block qos_class_t withdrawnStart = QOS_CLASS_UNSPECIFIED, withdrawnCancel = QOS_CLASS_UNSPECIFIED, laterStart = QOS_CLASS_UNSPECIFIED;
    XCTestExpectation *started = [self expectationWithDescription:@"withdrawn started"];
    XCTestExpectation *cancelled = [self expectationWithDescription:@"withdrawn cancelled"];
    XCTestExpectation *laterDone = [self expectationWithDescription:@"later"];
    HJHookTask *withdrawn = [HJHookTask new];
    withdrawn.onStart = ^(HJHookTask *task) { withdrawnStart = qos_class_self(); [started fulfill]; };
    withdrawn.onCancel = ^(HJHookTask *task) { withdrawnCancel = qos_class_self(); };
    HJHookTask *later = [HJHookTask new];
    later.onStart = ^(HJHookTask *task) { laterStart = qos_class_self(); task.taskCompletion(nil, nil); };
    dispatch_block_t finish = [self withdrawSlotsWithLimit:2 submit:^{
        [manager runTask:withdrawn progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
            XCTAssertEqual(stage, HJTaskStageCancelled);
            [cancelled fulfill];
        }];
    }];
    manager.qualityOfService = NSQualityOfServiceUserInitiated;
    [manager runTask:later progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) { [laterDone fulfill]; }];
    finish();
    [self waitForExpectations:@[started] timeout:HJTestTimeout];
    [manager cancelTask:withdrawn];
    [self waitForExpectations:@[cancelled, laterDone] timeout:HJTestTimeout];
    XCTAssertEqual(laterStart, QOS_CLASS_USER_INITIATED);
    XCTAssertEqual(withdrawnStart, QOS_CLASS_USER_INITIATED);
    XCTAssertEqual(withdrawnCancel, QOS_CLASS_USER_INITIATED);
}

/// The other way round: lowered while it waits again.
- (void)testWithdrawnTaskRunsAtLoweredQoS {
    HJTaskManager *manager = self.manager;
    manager.qualityOfService = NSQualityOfServiceUserInitiated;
    __block qos_class_t withdrawnStart = QOS_CLASS_UNSPECIFIED;
    XCTestExpectation *done = [self expectationWithDescription:@"withdrawn"];
    HJHookTask *withdrawn = [HJHookTask new];
    withdrawn.onStart = ^(HJHookTask *task) { withdrawnStart = qos_class_self(); task.taskCompletion(nil, nil); };
    dispatch_block_t finish = [self withdrawSlotsWithLimit:2 submit:^{
        [manager runTask:withdrawn progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) { [done fulfill]; }];
    }];
    manager.qualityOfService = NSQualityOfServiceUtility;
    finish();
    [self waitForExpectations:@[done] timeout:HJTestTimeout];
    XCTAssertEqual(withdrawnStart, QOS_CLASS_UTILITY);
}

/// Changes the quality of service while a task that has a slot waits for the last check of it, then
/// lets it go on. `cancel`: cancel it instead, while it waits.
- (void)verifyQoSChangeBeforeConfirmFrom:(NSQualityOfService)from to:(NSQualityOfService)to cancel:(BOOL)cancel {
    HJTaskManager *manager = self.manager;
    manager.qualityOfService = from;
    qos_class_t expected = to == NSQualityOfServiceUserInitiated ? QOS_CLASS_USER_INITIATED
        : to == NSQualityOfServiceDefault ? QOS_CLASS_DEFAULT : QOS_CLASS_UTILITY;
    __block qos_class_t startQoS = QOS_CLASS_UNSPECIFIED, cancelQoS = QOS_CLASS_UNSPECIFIED, laterQoS = QOS_CLASS_UNSPECIFIED;
    __block _Atomic int startCount = 0;
    XCTestExpectation *paused = [self expectationWithDescription:@"paused"];
    XCTestExpectation *started = [self expectationWithDescription:@"started"];
    started.inverted = cancel;
    XCTestExpectation *done = [self expectationWithDescription:@"completion"];
    XCTestExpectation *laterDone = [self expectationWithDescription:@"later"];
    dispatch_semaphore_t resume = dispatch_semaphore_create(0);
    __block _Atomic BOOL pauseNext = YES;
    SEL check = NSSelectorFromString(@"confirmSlotOfOperation:qos:");
    dispatch_block_t restore = HJReplaceMethod(HJTaskManager.class, check, ^id(IMP original) {
        return ^BOOL(id owner, id operation, qos_class_t *qos) {
            if (atomic_exchange(&pauseNext, NO)) {
                [paused fulfill];
                dispatch_semaphore_wait(resume, HJTestDeadline());
            }
            return ((BOOL (*)(id, SEL, id, qos_class_t *))original)(owner, check, operation, qos);
        };
    });
    HJHookTask *task = [HJHookTask new];
    task.onStart = ^(HJHookTask *runningTask) { startCount++; startQoS = qos_class_self(); [started fulfill]; };
    task.onCancel = ^(HJHookTask *runningTask) { cancelQoS = qos_class_self(); };
    [manager runTask:task progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
        XCTAssertEqual(stage, HJTaskStageCancelled);
        [done fulfill];
    }];
    [self waitForExpectations:@[paused] timeout:HJTestTimeout];
    restore();
    manager.qualityOfService = to;
    HJHookTask *later = [HJHookTask new];
    later.onStart = ^(HJHookTask *runningTask) { laterQoS = qos_class_self(); runningTask.taskCompletion(nil, nil); };
    [manager runTask:later progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) { [laterDone fulfill]; }];
    if (cancel) [manager cancelTask:task];
    dispatch_semaphore_signal(resume);
    [self waitForExpectations:@[started] timeout:cancel ? 0.3 : HJTestTimeout];
    if (!cancel) [manager cancelTask:task];
    [self waitForExpectations:@[done, laterDone] timeout:HJTestTimeout];
    XCTAssertEqual(laterQoS, expected);
    if (cancel) {
        XCTAssertEqual(startCount, 0);
    } else {
        XCTAssertEqual(startQoS, expected);
        XCTAssertEqual(cancelQoS, expected);
    }
    XCTAssertEqual(manager.taskCount, 0u);
}

- (void)testQoSSetToDefaultBeforeSlotIsConfirmed {
    [self verifyQoSChangeBeforeConfirmFrom:NSQualityOfServiceUtility to:NSQualityOfServiceDefault cancel:NO];
}

- (void)testQoSSetFromDefaultBeforeSlotIsConfirmed {
    [self verifyQoSChangeBeforeConfirmFrom:NSQualityOfServiceDefault to:NSQualityOfServiceUtility cancel:NO];
}

/// The first setter stops before it sets the queue under the manager, while a second one is called.
/// Once both have returned, the property and the tasks have the same value.
- (void)testConcurrentQoSSettersAgree {
    HJTaskManager *manager = self.manager;
    dispatch_semaphore_t resume = dispatch_semaphore_create(0);
    XCTestExpectation *paused = [self expectationWithDescription:@"paused"];
    XCTestExpectation *firstDone = [self expectationWithDescription:@"first setter"];
    XCTestExpectation *secondDone = [self expectationWithDescription:@"second setter"];
    __block _Atomic BOOL pauseNext = YES;
    NSOperationQueue *queue = [manager valueForKey:@"operationQueue"];
    SEL setter = @selector(setQualityOfService:);
    dispatch_block_t restore = HJReplaceMethod(NSOperationQueue.class, setter, ^id(IMP original) {
        return ^(NSOperationQueue *operationQueue, NSQualityOfService value) {
            if (operationQueue == queue && atomic_exchange(&pauseNext, NO)) {
                [paused fulfill];
                dispatch_semaphore_wait(resume, HJTestDeadline());
            }
            ((void (*)(id, SEL, NSQualityOfService))original)(operationQueue, setter, value);
        };
    });
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        manager.qualityOfService = NSQualityOfServiceUserInitiated;
        [firstDone fulfill];
    });
    [self waitForExpectations:@[paused] timeout:HJTestTimeout];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        manager.qualityOfService = NSQualityOfServiceUtility;
        [secondDone fulfill];
    });
    [self pause];  // the second setter has run, or waits for the first one
    dispatch_semaphore_signal(resume);
    [self waitForExpectations:@[firstDone, secondDone] timeout:HJTestTimeout];
    restore();

    NSQualityOfService value = manager.qualityOfService;
    // Not Background: on a busy machine a task at it may wait longer than the test does.
    XCTAssertTrue(value == NSQualityOfServiceUserInitiated || value == NSQualityOfServiceUtility);
    XCTAssertEqual(queue.qualityOfService, value);
    __block qos_class_t startQoS = QOS_CLASS_UNSPECIFIED;
    XCTestExpectation *done = [self expectationWithDescription:@"task"];
    HJHookTask *task = [HJHookTask new];
    task.onStart = ^(HJHookTask *runningTask) {
        startQoS = qos_class_self();
        runningTask.taskCompletion(nil, nil);
    };
    [manager runTask:task progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
        [done fulfill];
    }];
    [self waitForExpectations:@[done] timeout:HJTestTimeout];
    XCTAssertEqual(startQoS, value == NSQualityOfServiceUtility ? QOS_CLASS_UTILITY : QOS_CLASS_USER_INITIATED);
}

- (void)testQoSRaisedBeforeSlotIsConfirmed {
    [self verifyQoSChangeBeforeConfirmFrom:NSQualityOfServiceUtility to:NSQualityOfServiceUserInitiated cancel:NO];
}

- (void)testQoSLoweredBeforeSlotIsConfirmed {
    [self verifyQoSChangeBeforeConfirmFrom:NSQualityOfServiceUserInitiated to:NSQualityOfServiceUtility cancel:NO];
}

- (void)testCancelledWhileQoSChangesBeforeSlotIsConfirmed {
    [self verifyQoSChangeBeforeConfirmFrom:NSQualityOfServiceUtility to:NSQualityOfServiceUserInitiated cancel:YES];
}

- (void)testTasksRunInSubmissionOrderWithLimitOfOne {
    HJTaskManager *manager = self.manager;
    manager.maxConcurrentTaskCount = 1;
    NSOperationQueue *queue = [manager valueForKey:@"operationQueue"];
    queue.suspended = YES;
    const int count = 300;
    __block _Atomic int startedCount = 0;
    XCTestExpectation *done = [self expectationWithDescription:@"completions"];
    done.expectedFulfillmentCount = count;
    for (int i = 0; i < count; i++) {
        HJHookTask *task = [HJHookTask new];
        task.onStart = ^(HJHookTask *runningTask) {
            XCTAssertEqual(startedCount++, i);
            runningTask.taskCompletion(nil, nil);
        };
        [manager runTask:task progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
            [done fulfill];
        }];
    }
    queue.suspended = NO;
    [self waitForExpectations:@[done] timeout:HJTestTimeout];
}

/// Submissions, replacements, cancels and limit changes at once: no task is forgotten.
- (void)testChangingLimitFromManyThreadsForgetsNoTask {
    HJTaskManager *manager = self.manager;
    const int count = 3000;
    XCTestExpectation *completed = [self expectationWithDescription:@"completed"];
    completed.expectedFulfillmentCount = count;
    for (int i = 0; i < count; i++) {
        qos_class_t qos = i % 2 ? QOS_CLASS_USER_INITIATED : QOS_CLASS_UTILITY;
        dispatch_async(dispatch_get_global_queue(qos, 0), ^{
            if (i % 5 == 0) manager.maxConcurrentTaskCount = 1 + i % 4;
            HJHookTask *task = [HJHookTask new];
            if (i % 4 == 0) task.taskKey = @"shared";
            task.onStart = ^(HJHookTask *runningTask) { runningTask.taskCompletion(nil, nil); };
            [manager runTask:task progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
                [completed fulfill];
            }];
            if (i % 3 == 0) [manager cancelTask:task];
            if (i % 700 == 0) [manager cancelAll];
        });
    }
    [self waitForExpectations:@[completed] timeout:HJStressTimeout];
    XCTAssertEqual(manager.taskCount, 0u);
    [self pause];
    XCTAssertEqual([self countOf:@"waiting"], 0u);
    XCTAssertEqual([self countOf:@"running"], 0u);
    [self verifyOperationQueueDrains];
}

/// A task that ended is released although its completion still waits for the callback queue.
- (void)testEndedTaskIsReleasedBeforeCompletionIsCalled {
    dispatch_queue_t queue = dispatch_queue_create("test.callback", DISPATCH_QUEUE_SERIAL);
    self.manager.callbackQueue = queue;
    XCTestExpectation *released = [self expectationWithDescription:@"released"];
    XCTestExpectation *done = [self expectationWithDescription:@"completion"];
    dispatch_suspend(queue);
    @autoreleasepool {
        HJHookTask *task = [self taskWithDealloc:^{ [released fulfill]; }];
        task.onStart = ^(HJHookTask *runningTask) { runningTask.taskCompletion(@"done", nil); };
        [self.manager runTask:task progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
            XCTAssertEqual(stage, HJTaskStageFinished);
            XCTAssertEqualObjects(info, @"done");
            [done fulfill];
        }];
    }
    [self waitForExpectations:@[released] timeout:HJTestTimeout];
    dispatch_resume(queue);
    [self waitForExpectations:@[done] timeout:HJTestTimeout];
}

/// No lock is held when a task is released, also while other threads look for tasks.
- (void)testTaskCanUseManagerInDealloc {
    HJTaskManager *manager = self.manager;
    manager.maxConcurrentTaskCount = 1;
    const NSUInteger count = 200;
    XCTestExpectation *released = [self expectationWithDescription:@"released"];
    released.expectedFulfillmentCount = count;
    HJHookTask *unknown = [HJHookTask new];
    dispatch_group_t lookups = dispatch_group_create();
    for (NSUInteger i = 0; i < count; i++) {
        @autoreleasepool {
            HJHookTask *task = [self taskWithDealloc:^{
                (void)manager.taskCount;
                [manager cancelWithKey:@"none"];
                [released fulfill];
            }];
            task.onStart = ^(HJHookTask *runningTask) { runningTask.taskCompletion(nil, nil); };
            [manager runTask:task progress:nil completion:nil];
            dispatch_group_async(lookups, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                [manager cancelTask:unknown];  // compares with every task
            });
            if (i % 2) [manager cancelTask:task];
        }
    }
    [self waitForExpectations:@[released] timeout:HJTestTimeout];
    XCTAssertEqual(dispatch_group_wait(lookups, HJTestDeadline()), 0);
}

/// A task that calls onDealloc when it is released.
- (HJHookTask *)taskWithDealloc:(void (^)(void))onDealloc {
    HJHookProgress *probe = [[HJHookProgress alloc] initWithParent:nil userInfo:nil];
    probe.onDealloc = onDealloc;
    HJHookTask *task = [HJHookTask new];
    task.onCancel = ^(HJHookTask *cancelledTask) { (void)probe; };  // the only reference to probe
    return task;
}

- (void)testCancelTaskCancelsOnlyThatTask {
    HJTestTask *target = [HJTestTask new];
    target.duration = 2;
    target.taskKey = @"target";
    HJTestTask *other = [HJTestTask new];
    other.duration = 0.3;
    other.taskKey = @"other";
    XCTestExpectation *started = [self expectationWithDescription:@"started"];
    target.onStart = ^(HJTestTask *t) { [started fulfill]; };
    XCTestExpectation *targetDone = [self expectationWithDescription:@"target"];
    XCTestExpectation *otherDone = [self expectationWithDescription:@"other"];
    [self.manager runTask:target progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
        XCTAssertEqual(stage, HJTaskStageCancelled);
        XCTAssertEqual(error.code, HJTaskErrorCancelled);
        [targetDone fulfill];
    }];
    [self.manager runTask:other progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
        XCTAssertEqual(stage, HJTaskStageFinished);
        XCTAssertEqualObjects(info, @"done");
        [otherDone fulfill];
    }];
    [self waitForExpectations:@[started] timeout:HJTestTimeout];
    [self.manager cancelTask:target];
    [self waitForExpectations:@[targetDone, otherDone] timeout:HJTestTimeout enforceOrder:YES];
    XCTAssertEqual(target.cancelCount, 1);
    XCTAssertEqual(other.cancelCount, 0);
}

- (void)testCancelTaskFindsTaskWhoseKeyChanged {
    HJTestTask *task = [HJTestTask new];
    task.duration = 2;
    task.taskKey = @"before";
    XCTestExpectation *done = [self expectationWithDescription:@"completion"];
    [self.manager runTask:task progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
        XCTAssertEqual(stage, HJTaskStageCancelled);
        XCTAssertEqualObjects(key, @"before");
        [done fulfill];
    }];
    task.taskKey = @"after";
    [self.manager cancelTask:task];
    [self waitForExpectations:@[done] timeout:HJTestTimeout];
}

- (void)testCancelTaskIgnoresReplacedTask {
    HJTestTask *older = [HJTestTask new];
    older.duration = 1;
    older.taskKey = @"same";
    HJTestTask *newer = [HJTestTask new];
    newer.duration = 0.3;
    newer.taskKey = @"same";
    XCTestExpectation *olderDone = [self expectationWithDescription:@"older"];
    XCTestExpectation *newerDone = [self expectationWithDescription:@"newer"];
    [self.manager runTask:older progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
        XCTAssertEqual(stage, HJTaskStageCancelled);
        [olderDone fulfill];
    }];
    [self.manager runTask:newer progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
        XCTAssertEqual(stage, HJTaskStageFinished);
        [newerDone fulfill];
    }];
    [self.manager cancelTask:older];  // already replaced: must not touch the newer task
    [self waitForExpectations:@[olderDone, newerDone] timeout:HJTestTimeout enforceOrder:YES];
}

- (void)testSameTaskSubmittedConcurrentlyRunsOnce {
    // Many rounds: two threads (two managers) submit the same task at the same time.
    HJTaskManager *other = [HJTaskManager new];
    for (int round = 0; round < 50; round++) {
        HJTestTask *task = [HJTestTask new];
        task.duration = 0.01;
        // The task can only end after both submissions, however slowly the threads run.
        dispatch_group_t submissions = dispatch_group_create();
        task.onStart = ^(HJTestTask *startedTask) {
            dispatch_group_wait(submissions, HJTestDeadline());
        };
        __block NSInteger finished = 0, rejected = 0;
        NSObject *lock = [NSObject new];
        XCTestExpectation *both = [self expectationWithDescription:[NSString stringWithFormat:@"round %d", round]];
        both.expectedFulfillmentCount = 2;
        HJTaskCompletionBlock completion = ^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
            XCTAssertEqualObjects(key, task.taskKey);
            @synchronized (lock) {
                if (stage == HJTaskStageFinished) finished++;
                if (stage == HJTaskStageRejected) rejected++;
            }
            [both fulfill];
        };
        NSArray<HJTaskManager *> *managers = @[self.manager, other];
        dispatch_group_enter(submissions);  // not empty until both are submitted
        for (HJTaskManager *manager in managers) {
            dispatch_group_async(submissions, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                HJTaskKey returnedKey = [manager runTask:task progress:nil completion:completion];
                XCTAssertEqualObjects(returnedKey, task.taskKey);
            });
        }
        dispatch_group_leave(submissions);
        [self waitForExpectations:@[both] timeout:HJTestTimeout];
        XCTAssertEqual(finished, 1, @"round %d", round);
        XCTAssertEqual(rejected, 1, @"round %d", round);
        XCTAssertEqual(task.startCount, 1, @"round %d", round);
        XCTAssertNil(task.taskCompletion);
    }
}

- (void)testReleasingManagerCancelsQueuedTasks {
    NSMutableArray *expectations = [NSMutableArray array];
    NSMutableArray<HJTestTask *> *tasks = [NSMutableArray array];
    XCTestExpectation *started = [self expectationWithDescription:@"first started"];
    @autoreleasepool {
        HJTaskManager *manager = [HJTaskManager new];
        manager.maxConcurrentTaskCount = 1;
        for (int i = 0; i < 3; i++) {
            HJTestTask *task = [HJTestTask new];
            task.duration = 5;
            if (i == 0) task.onStart = ^(HJTestTask *t) { [started fulfill]; };
            [tasks addObject:task];
            XCTestExpectation *done = [self expectationWithDescription:[NSString stringWithFormat:@"%d", i]];
            [expectations addObject:done];
            [manager runTask:task progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
                XCTAssertEqual(stage, HJTaskStageCancelled);
                [done fulfill];
            }];
        }
        [self waitForExpectations:@[started] timeout:HJTestTimeout];
    }
    [self waitForExpectations:expectations timeout:HJTestTimeout];
    XCTAssertEqual(tasks[1].startCount, 0, @"queued tasks never start");
    XCTAssertEqual(tasks[2].startCount, 0);
    for (HJTestTask *task in tasks) XCTAssertNil(task.taskCompletion, @"every task is free again");
}

- (void)testNoProgressAfterCompletion {
    // A task that reports progress right up to (and racing with) its completion.
    for (int round = 0; round < 20; round++) {
        HJTestTask *task = [HJTestTask new];
        task.duration = 0.02;
        __block BOOL completed = NO;
        XCTestExpectation *done = [self expectationWithDescription:[NSString stringWithFormat:@"round %d", round]];
        task.onStart = ^(HJTestTask *t) {
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                for (int i = 0; i < 2000; i++) {
                    HJTaskProgressHandler handler = t.taskProgress;
                    if (!handler) break;
                    handler([NSProgress progressWithTotalUnitCount:1]);
                }
            });
        };
        [self.manager runTask:task progress:^(HJTaskKey key, NSProgress *progress) {
            XCTAssertFalse(completed, @"progress after completion, round %d", round);
        } completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
            completed = YES;
            [done fulfill];
        }];
        [self waitForExpectations:@[done] timeout:HJTestTimeout];
        // let any late delivery show up
        XCTestExpectation *wait = [self expectationWithDescription:@"wait"];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.05 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ [wait fulfill]; });
        [self waitForExpectations:@[wait] timeout:HJTestTimeout];
    }
}

- (void)testCancelQueuedTaskReportsImmediately {
    self.manager.maxConcurrentTaskCount = 1;
    HJTestTask *running = [HJTestTask new];
    running.duration = 3;
    XCTestExpectation *started = [self expectationWithDescription:@"started"];
    running.onStart = ^(HJTestTask *t) { [started fulfill]; };
    [self.manager runTask:running progress:nil completion:nil];
    HJTestTask *queued = [HJTestTask new];
    XCTestExpectation *cancelled = [self expectationWithDescription:@"cancelled"];
    HJTaskKey key = [self.manager runTask:queued progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
        XCTAssertEqual(stage, HJTaskStageCancelled);
        [cancelled fulfill];
    }];
    [self waitForExpectations:@[started] timeout:HJTestTimeout];
    NSDate *begin = [NSDate date];
    [self.manager cancelWithKey:key];
    [self waitForExpectations:@[cancelled] timeout:HJTestTimeout];
    XCTAssertLessThan([[NSDate date] timeIntervalSinceDate:begin], 1.0, @"not held back by the running task");
    XCTAssertNil(queued.taskCompletion, @"the cancelled task is free again");
    XCTAssertEqual(queued.startCount, 0);
}

- (void)testTaskCountAndContains {
    HJTestTask *task = [HJTestTask new];
    task.duration = 0.3;
    task.taskKey = @"count-me";
    XCTAssertEqual(self.manager.taskCount, 0u);
    XCTAssertFalse([self.manager containsTaskWithKey:@"count-me"]);
    XCTestExpectation *done = [self expectationWithDescription:@"done"];
    [self.manager runTask:task progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
        [done fulfill];
    }];
    XCTAssertEqual(self.manager.taskCount, 1u);
    XCTAssertTrue([self.manager containsTaskWithKey:@"count-me"]);
    [self waitForExpectations:@[done] timeout:HJTestTimeout];
    XCTAssertEqual(self.manager.taskCount, 0u);
    XCTAssertFalse([self.manager containsTaskWithKey:@"count-me"]);
}

@end

#if TARGET_OS_IOS || TARGET_OS_TV

#pragma mark - Background task

/// Run a hook on the first read during expiration, not on later startup reads.
@interface HJExpirationProbeTask : HJHookTask
@property (atomic, copy) dispatch_block_t onInspection;
@end

@implementation HJExpirationProbeTask
- (BOOL)taskAllowBackground {
    dispatch_block_t hook = nil;
    @synchronized (self) {
        hook = self.onInspection;
        self.onInspection = nil;
    }
    if (hook) hook();
    return YES;
}
@end

/// Stands in for UIApplication, which a test bundle without a host app does not have.
@interface HJFakeApplication : NSObject
@property (atomic, copy) void (^onBegin)(void);
@property (atomic, copy) void (^onEnd)(void);
@property (atomic, copy) void (^expirationHandler)(void);
@property (atomic) NSInteger beginCount;
@property (atomic) NSInteger endCount;
@property (atomic) UIApplicationState applicationState;
@end

@implementation HJFakeApplication
- (UIBackgroundTaskIdentifier)beginBackgroundTaskWithExpirationHandler:(void (^)(void))handler {
    self.expirationHandler = handler;
    self.beginCount++;
    if (self.onBegin) self.onBegin();
    return 42;
}
- (void)endBackgroundTask:(UIBackgroundTaskIdentifier)identifier {
    XCTAssertEqual(identifier, 42);
    self.endCount++;
    if (self.onEnd) self.onEnd();
}
@end

@interface HJTaskBackgroundTests : XCTestCase
@property (nonatomic, strong) HJFakeApplication *app;
@property (nonatomic, strong) HJTaskManager *manager;
@end

@implementation HJTaskBackgroundTests {
    IMP _sharedApplication;
}

- (void)setUp {
    [super setUp];
    HJFakeApplication *app = [HJFakeApplication new];
    self.app = app;
    self.manager = [HJTaskManager new];
    Method method = class_getClassMethod(UIApplication.class, @selector(sharedApplication));
    _sharedApplication = method_setImplementation(method, imp_implementationWithBlock(^id(id cls) { return app; }));
}

- (void)tearDown {
    self.manager = nil;
    method_setImplementation(class_getClassMethod(UIApplication.class, @selector(sharedApplication)), _sharedApplication);
    [super tearDown];
}

- (HJHookTask *)backgroundTask {
    HJHookTask *task = [HJHookTask new];
    task.taskAllowBackground = YES;
    return task;
}

/// Fails if the background task is ended twice.
- (XCTestExpectation *)endedExpectation {
    XCTestExpectation *ended = [self expectationWithDescription:@"background task ended"];
    self.app.onEnd = ^{ [ended fulfill]; };
    return ended;
}

- (void)testEndsAfterCompletionWithoutHoldingTheSlot {
    HJFakeApplication *app = self.app;
    XCTestExpectation *ended = [self endedExpectation];
    XCTestExpectation *completed = [self expectationWithDescription:@"completed"];
    XCTestExpectation *nextStarted = [self expectationWithDescription:@"next started"];
    dispatch_semaphore_t next = dispatch_semaphore_create(0);
    self.manager.maxConcurrentTaskCount = 1;
    self.manager.callbackQueue = dispatch_queue_create("test.callback", DISPATCH_QUEUE_SERIAL);
    HJHookTask *task = [self backgroundTask];
    task.onStart = ^(HJHookTask *runningTask) {
        XCTAssertEqual(app.beginCount, 1);
        runningTask.taskCompletion(@"done", nil);
    };
    [self.manager runTask:task progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
        // The next task gets the slot while this completion still runs.
        XCTAssertEqual(dispatch_semaphore_wait(next, HJTestDeadline()), 0);
        XCTAssertEqual(stage, HJTaskStageFinished);
        XCTAssertEqual(app.endCount, 0, @"ended before completion returned");
        [completed fulfill];
    }];
    HJHookTask *nextTask = [HJHookTask new];
    nextTask.onStart = ^(HJHookTask *runningTask) {
        [nextStarted fulfill];
        dispatch_semaphore_signal(next);
        runningTask.taskCompletion(nil, nil);
    };
    [self.manager runTask:nextTask progress:nil completion:nil];
    [self waitForExpectations:@[nextStarted, completed, ended] timeout:HJTestTimeout enforceOrder:YES];
    XCTAssertEqual(app.beginCount, 1);
}

- (void)testEndsWithoutCompletion {
    XCTestExpectation *ended = [self endedExpectation];
    HJHookTask *task = [self backgroundTask];
    task.onStart = ^(HJHookTask *runningTask) { runningTask.taskCompletion(nil, nil); };
    [self.manager runTask:task progress:nil completion:nil];
    [self waitForExpectations:@[ended] timeout:HJTestTimeout];
}

- (void)testExpirationEndsImmediatelyAndOnce {
    HJFakeApplication *app = self.app;
    XCTestExpectation *ended = [self endedExpectation];
    XCTestExpectation *started = [self expectationWithDescription:@"started"];
    XCTestExpectation *cancelled = [self expectationWithDescription:@"cancelled"];
    HJHookTask *task = [self backgroundTask];
    task.onStart = ^(HJHookTask *runningTask) { [started fulfill]; };
    [self.manager runTask:task progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
        XCTAssertEqual(stage, HJTaskStageCancelled);
        [cancelled fulfill];
    }];
    [self waitForExpectations:@[started] timeout:HJTestTimeout];
    app.expirationHandler();
    XCTAssertEqual(app.endCount, 1, @"must end before the expiration handler returns");
    [self waitForExpectations:@[ended, cancelled] timeout:HJTestTimeout];
    XCTAssertEqual(app.endCount, 1);
}

/// Runs a background task with interrupt called inside beginBackgroundTask, before it returns the ID.
/// The task must end as cancelled without startTask or cancelTask, and the ID must be ended once.
- (void)verifyTaskDoesNotStartWhen:(void (^)(HJHookTask *task))interrupt {
    HJFakeApplication *app = self.app;
    XCTestExpectation *ended = [self endedExpectation];
    XCTestExpectation *cancelled = [self expectationWithDescription:@"cancelled"];
    XCTestExpectation *nextDone = [self expectationWithDescription:@"the slot is free again"];
    self.manager.maxConcurrentTaskCount = 1;
    HJHookTask *task = [self backgroundTask];
    __weak HJHookTask *weakTask = task;
    __weak HJFakeApplication *weakApp = app;
    app.onBegin = ^{
        interrupt(weakTask);
        XCTAssertEqual(weakApp.endCount, 0, @"there is no ID to end yet");
    };
    task.onStart = ^(HJHookTask *runningTask) { XCTFail(@"startTask after the interruption"); };
    task.onCancel = ^(HJHookTask *runningTask) { XCTFail(@"cancelTask of a task that did not start"); };
    [self.manager runTask:task progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
        XCTAssertEqual(stage, HJTaskStageCancelled);
        XCTAssertEqual(error.code, HJTaskErrorCancelled);
        XCTAssertEqual(app.endCount, 1);
        [cancelled fulfill];
    }];
    HJHookTask *next = [HJHookTask new];
    next.onStart = ^(HJHookTask *runningTask) { runningTask.taskCompletion(nil, nil); };
    [self.manager runTask:next progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
        XCTAssertEqual(stage, HJTaskStageFinished);
        [nextDone fulfill];
    }];
    [self waitForExpectations:@[ended, cancelled, nextDone] timeout:HJTestTimeout];
    XCTAssertEqual(app.beginCount, 1);
    XCTAssertEqual(app.endCount, 1);
}

- (void)testExpirationBeforeIDIsSavedDoesNotStart {
    HJFakeApplication *app = self.app;
    [self verifyTaskDoesNotStartWhen:^(HJHookTask *task) {
        // UIKit calls the handler on another thread than the one that asked for the time.
        dispatch_sync(dispatch_get_main_queue(), ^{ app.expirationHandler(); });
    }];
}

- (void)testCancelWhileAskingForBackgroundTimeDoesNotStart {
    HJTaskManager *manager = self.manager;
    [self verifyTaskDoesNotStartWhen:^(HJHookTask *task) { [manager cancelTask:task]; }];
}

/// Expiration at any point around the start: the ID is ended exactly once and the task is cancelled.
- (void)testExpirationRacingWithStartEndsOnce {
    HJFakeApplication *app = self.app;
    __weak HJFakeApplication *weakApp = app;
    for (NSInteger round = 1; round <= 200; round++) {
        XCTestExpectation *ended = [self endedExpectation];
        XCTestExpectation *cancelled = [self expectationWithDescription:@"cancelled"];
        app.onBegin = ^{
            void (^expire)(void) = weakApp.expirationHandler;
            dispatch_async(dispatch_get_main_queue(), ^{  // where UIKit calls the handler
                usleep((useconds_t)(round % 20));
                expire();
            });
        };
        [self.manager runTask:[self backgroundTask] progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
            XCTAssertEqual(stage, HJTaskStageCancelled);
            [cancelled fulfill];
        }];
        [self waitForExpectations:@[ended, cancelled] timeout:HJTestTimeout];
        XCTAssertEqual(app.endCount, round);
    }
}

/// Expiration on the main thread after normal completion requests background cleanup from another
/// thread, while that cleanup is still queued on the main queue.
- (void)verifyExpirationDuringEndWithCompletion:(HJTaskCompletionBlock)completion {
    HJFakeApplication *app = self.app;
    dispatch_semaphore_t cleanupRequested = dispatch_semaphore_create(0);
    SEL endBackgroundTask = @selector(endBackgroundTask);
    dispatch_block_t restore = HJReplaceMethod(HJTaskOperation.class, endBackgroundTask, ^id(IMP original) {
        return ^(HJTaskOperation *operation) {
            ((void (*)(id, SEL))original)(operation, endBackgroundTask);
            if (!NSThread.isMainThread) dispatch_semaphore_signal(cleanupRequested);
        };
    });
    app.onEnd = ^{
        XCTAssertTrue(NSThread.isMainThread);
    };
    self.manager.callbackQueue = dispatch_queue_create("test.callback", DISPATCH_QUEUE_SERIAL);
    HJHookTask *task = [self backgroundTask];
    task.onStart = ^(HJHookTask *runningTask) { runningTask.taskCompletion(nil, nil); };
    [self.manager runTask:task progress:nil completion:completion];

    // Keep the main queue blocked until the worker has queued cleanup after normal completion.
    long waitResult = dispatch_semaphore_wait(cleanupRequested, HJTestDeadline());
    restore();
    XCTAssertEqual(waitResult, 0, @"normal completion did not request background cleanup");
    if (waitResult != 0) return;

    void (^expire)(void) = app.expirationHandler;
    XCTAssertNotNil(expire);
    if (!expire) return;
    XCTAssertEqual(app.endCount, 0, @"normal cleanup ran before expiration");
    expire();
    XCTAssertEqual(app.endCount, 1, @"the handler returned before UIKit got the end");

    XCTestExpectation *cleanupDrained = [self expectationWithDescription:@"queued cleanup ran"];
    dispatch_async(dispatch_get_main_queue(), ^{ [cleanupDrained fulfill]; });
    [self waitForExpectations:@[cleanupDrained] timeout:HJTestTimeout];
    XCTAssertEqual(app.endCount, 1);
}

- (void)testExpirationDuringEndAfterCompletion {
    [self verifyExpirationDuringEndWithCompletion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
        XCTAssertEqual(stage, HJTaskStageFinished);
    }];
}

- (void)testExpirationDuringEndWithoutCompletion {
    [self verifyExpirationDuringEndWithCompletion:nil];
}

- (void)testEndsWhenReplaced {
    XCTestExpectation *ended = [self endedExpectation];
    XCTestExpectation *started = [self expectationWithDescription:@"started"];
    XCTestExpectation *cancelled = [self expectationWithDescription:@"cancelled"];
    HJHookTask *task = [self backgroundTask];
    task.taskKey = @"key";
    task.onStart = ^(HJHookTask *runningTask) { [started fulfill]; };
    [self.manager runTask:task progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
        [cancelled fulfill];
    }];
    [self waitForExpectations:@[started] timeout:HJTestTimeout];
    HJHookTask *newer = [HJHookTask new];
    newer.taskKey = @"key";
    newer.onStart = ^(HJHookTask *runningTask) { runningTask.taskCompletion(nil, nil); };
    [self.manager runTask:newer progress:nil completion:nil];
    [self waitForExpectations:@[cancelled, ended] timeout:HJTestTimeout enforceOrder:YES];
}

- (void)testEndsWhenManagerIsReleased {
    XCTestExpectation *ended = [self endedExpectation];
    XCTestExpectation *started = [self expectationWithDescription:@"started"];
    XCTestExpectation *cancelled = [self expectationWithDescription:@"cancelled"];
    HJHookTask *task = [self backgroundTask];
    task.onStart = ^(HJHookTask *runningTask) { [started fulfill]; };
    @autoreleasepool {
        [self.manager runTask:task progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
            [cancelled fulfill];
        }];
        [self waitForExpectations:@[started] timeout:HJTestTimeout];
        self.manager = nil;
    }
    [self waitForExpectations:@[cancelled, ended] timeout:HJTestTimeout enforceOrder:YES];
}

- (void)testNotBegunForTasksThatNeverStart {
    self.manager.maxConcurrentTaskCount = 1;
    XCTestExpectation *started = [self expectationWithDescription:@"first started"];
    HJHookTask *first = [HJHookTask new];
    first.onStart = ^(HJHookTask *runningTask) { [started fulfill]; };
    [self.manager runTask:first progress:nil completion:nil];
    [self waitForExpectations:@[started] timeout:HJTestTimeout];

    XCTestExpectation *cancelled = [self expectationWithDescription:@"queued and rejected by token"];
    cancelled.expectedFulfillmentCount = 2;
    HJTaskCompletionBlock completion = ^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
        XCTAssertEqual(stage, HJTaskStageCancelled);
        [cancelled fulfill];
    };
    HJHookTask *queued = [self backgroundTask];
    [self.manager runTask:queued progress:nil completion:completion];
    [self.manager cancelTask:queued];
    HJTaskCancellationToken *token = [HJTaskCancellationToken new];
    [token cancel];
    [self.manager runTask:[self backgroundTask] progress:nil completion:completion cancellationToken:token];
    [self waitForExpectations:@[cancelled] timeout:HJTestTimeout];
    XCTAssertEqual(self.app.beginCount, 0);
    XCTAssertEqual(self.app.endCount, 0);
}

#pragma mark Tasks waiting when the time is up

/// Submits a task that ends as soon as it starts, and records its key in `starts`.
- (HJHookTask *)submit:(NSString *)key background:(BOOL)background to:(HJTaskManager *)manager
                starts:(NSMutableArray<NSString *> *)starts completion:(HJTaskCompletionBlock)completion {
    HJHookTask *task = [HJHookTask new];
    task.taskKey = key;
    task.taskAllowBackground = background;
    task.onStart = ^(HJHookTask *runningTask) {
        @synchronized (starts) { [starts addObject:key]; }
        runningTask.taskCompletion(key, nil);
    };
    [manager runTask:task progress:nil completion:completion];
    return task;
}

- (HJTaskCompletionBlock)fulfill:(XCTestExpectation *)expectation stage:(HJTaskStage)expected {
    return ^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
        XCTAssertEqual(stage, expected, @"%@", key);
        [expectation fulfill];
    };
}

/// Runs a background task that holds the only slot, until its time is up in the background.
- (void)occupySlotThen:(dispatch_block_t)submitWaiting {
    self.manager.maxConcurrentTaskCount = 1;
    self.app.applicationState = UIApplicationStateBackground;
    XCTestExpectation *started = [self expectationWithDescription:@"started"];
    XCTestExpectation *cancelled = [self expectationWithDescription:@"cancelled"];
    HJHookTask *running = [self backgroundTask];
    running.onStart = ^(HJHookTask *task) { [started fulfill]; };
    [self.manager runTask:running progress:nil completion:[self fulfill:cancelled stage:HJTaskStageCancelled]];
    [self waitForExpectations:@[started] timeout:HJTestTimeout];
    submitWaiting();
    self.app.expirationHandler();
    [self waitForExpectations:@[cancelled] timeout:HJTestTimeout];
}

- (void)enterForeground {
    self.app.applicationState = UIApplicationStateInactive;
    [NSNotificationCenter.defaultCenter postNotificationName:UIApplicationWillEnterForegroundNotification object:nil];
}

- (void)testExpirationHoldsWaitingBackgroundTasksUntilForeground {
    NSMutableArray<NSString *> *starts = [NSMutableArray array];
    XCTestExpectation *others = [self expectationWithDescription:@"the other tasks run"];
    others.expectedFulfillmentCount = 2;
    XCTestExpectation *held = [self expectationWithDescription:@"held tasks run"];
    held.expectedFulfillmentCount = 2;
    [self occupySlotThen:^{
        [self submit:@"held 1" background:YES to:self.manager starts:starts completion:[self fulfill:held stage:HJTaskStageFinished]];
        [self submit:@"plain" background:NO to:self.manager starts:starts completion:[self fulfill:others stage:HJTaskStageFinished]];
        [self submit:@"held 2" background:YES to:self.manager starts:starts completion:[self fulfill:held stage:HJTaskStageFinished]];
    }];
    // Submitted later, for example when the app is woken in the background: not held.
    [self submit:@"later" background:YES to:self.manager starts:starts completion:[self fulfill:others stage:HJTaskStageFinished]];
    [self waitForExpectations:@[others] timeout:HJTestTimeout];
    XCTAssertEqualObjects(starts, (@[@"plain", @"later"]));
    XCTAssertEqual(self.manager.taskCount, 2u);
    XCTAssertTrue([self.manager containsTaskWithKey:@"held 1"]);
    [self enterForeground];
    [self waitForExpectations:@[held] timeout:HJTestTimeout];
    XCTAssertEqualObjects(starts, (@[@"plain", @"later", @"held 1", @"held 2"]));
    XCTAssertEqual(self.manager.taskCount, 0u);
}

- (void)testExpirationClaimsRunningTaskBeforeReadingWaitingTasks {
    self.manager.maxConcurrentTaskCount = 1;
    self.app.applicationState = UIApplicationStateBackground;
    XCTestExpectation *started = [self expectationWithDescription:@"running"];
    XCTestExpectation *cancelled = [self expectationWithDescription:@"expired"];
    XCTestExpectation *resumed = [self expectationWithDescription:@"resumed"];
    HJHookTask *running = [self backgroundTask];
    running.onStart = ^(HJHookTask *task) { [started fulfill]; };
    NSString *key = [self.manager runTask:running progress:nil completion:[self fulfill:cancelled stage:HJTaskStageCancelled]];
    [self waitForExpectations:@[started] timeout:HJTestTimeout];

    HJTaskCompletionHandler finish = running.taskCompletion;
    HJTaskOperation *operation = [self.manager valueForKey:@"operations"][key];
    dispatch_queue_t queue = [operation valueForKey:@"taskQueue"];
    HJExpirationProbeTask *waiting = [HJExpirationProbeTask new];
    waiting.onInspection = ^{
        finish(@"too late", nil);
        dispatch_sync(queue, ^{});  // drain any normal completion before expiration proceeds
    };
    waiting.onStart = ^(HJHookTask *task) { task.taskCompletion(nil, nil); };
    [self.manager runTask:waiting progress:nil completion:[self fulfill:resumed stage:HJTaskStageFinished]];
    self.app.expirationHandler();
    XCTAssertNil(waiting.onInspection);
    [self waitForExpectations:@[cancelled] timeout:HJTestTimeout];
    XCTAssertEqual(self.manager.taskCount, 1u);
    [self enterForeground];
    [self waitForExpectations:@[resumed] timeout:HJTestTimeout];
}

- (void)testSlotFreedDuringExpirationCannotStartBackgroundTask {
    HJSlotTestManager *manager = [HJSlotTestManager new];
    manager.maxConcurrentTaskCount = 3;
    self.app.applicationState = UIApplicationStateBackground;
    XCTestExpectation *ready = [self expectationWithDescription:@"two running and one reserved"];
    ready.expectedFulfillmentCount = 3;
    XCTestExpectation *expired = [self expectationWithDescription:@"expired"];
    XCTestExpectation *resumed = [self expectationWithDescription:@"resumed"];
    dispatch_semaphore_t proceed = dispatch_semaphore_create(0);
    dispatch_semaphore_t checked = dispatch_semaphore_create(0);
    manager.beforeCheck = ^(NSString *key) {
        [ready fulfill];
        dispatch_semaphore_wait(proceed, HJTestDeadline());
    };
    manager.afterWithdrawal = ^(NSString *key) { dispatch_semaphore_signal(checked); };
    HJHookTask *running = [self backgroundTask];
    running.onStart = ^(HJHookTask *task) { [ready fulfill]; };
    [manager runTask:running progress:nil completion:[self fulfill:expired stage:HJTaskStageCancelled]];
    HJHookTask *other = [HJHookTask new];
    other.onStart = ^(HJHookTask *task) { [ready fulfill]; };
    NSString *key = [manager runTask:other progress:nil completion:nil];
    HJExpirationProbeTask *waiting = [HJExpirationProbeTask new];
    waiting.taskKey = @"B";
    __block _Atomic BOOL foreground = NO;
    waiting.onStart = ^(HJHookTask *task) {
        XCTAssertTrue(foreground);
        dispatch_semaphore_signal(checked);
        task.taskCompletion(nil, nil);
    };
    [manager runTask:waiting progress:nil completion:[self fulfill:resumed stage:HJTaskStageFinished]];
    [self waitForExpectations:@[ready] timeout:HJTestTimeout];
    manager.maxConcurrentTaskCount = 2;
    HJTaskOperation *operation = [manager valueForKey:@"operations"][key];
    dispatch_queue_t queue = [operation valueForKey:@"taskQueue"];
    waiting.onInspection = ^{
        other.taskCompletion(nil, nil);
        dispatch_sync(queue, ^{});
        dispatch_semaphore_signal(proceed);
        XCTAssertEqual(dispatch_semaphore_wait(checked, HJTestDeadline()), 0);
    };
    self.app.expirationHandler();
    [self waitForExpectations:@[expired] timeout:HJTestTimeout];
    XCTAssertEqual(manager.taskCount, 1u);
    foreground = YES;
    [self enterForeground];
    [self waitForExpectations:@[resumed] timeout:HJTestTimeout];
    XCTAssertEqual(manager.taskCount, 0u);
}

/// Runs two background tasks that take all the slots until they are cancelled and `release` is signaled
/// for each. Returns their expiration handlers.
- (NSArray<dispatch_block_t> *)runTwoTasksReleasedBy:(dispatch_semaphore_t)release {
    self.manager.maxConcurrentTaskCount = 2;
    self.app.applicationState = UIApplicationStateBackground;
    NSMutableArray<dispatch_block_t> *handlers = [NSMutableArray array];
    for (int i = 0; i < 2; i++) {
        XCTestExpectation *started = [self expectationWithDescription:@"started"];
        HJHookTask *task = [self backgroundTask];
        task.onStart = ^(HJHookTask *runningTask) { [started fulfill]; };
        task.onCancel = ^(HJHookTask *runningTask) { dispatch_semaphore_wait(release, HJTestDeadline()); };
        [self.manager runTask:task progress:nil completion:nil];
        [self waitForExpectations:@[started] timeout:HJTestTimeout];
        [handlers addObject:self.app.expirationHandler];
    }
    return handlers;
}

/// UIKit calls a handler for each task. What is submitted in between is not held by the second one.
- (void)testSecondHandlerOfAnExpirationHoldsNoLaterSubmission {
    dispatch_semaphore_t release = dispatch_semaphore_create(0);
    NSMutableArray<NSString *> *starts = [NSMutableArray array];
    XCTestExpectation *later = [self expectationWithDescription:@"later"];
    XCTestExpectation *held = [self expectationWithDescription:@"held"];
    NSArray<dispatch_block_t> *handlers = [self runTwoTasksReleasedBy:release];
    [self submit:@"held" background:YES to:self.manager starts:starts completion:[self fulfill:held stage:HJTaskStageFinished]];
    handlers[0]();
    [self submit:@"later" background:YES to:self.manager starts:starts completion:[self fulfill:later stage:HJTaskStageFinished]];
    handlers[1]();
    dispatch_semaphore_signal(release);
    dispatch_semaphore_signal(release);
    [self waitForExpectations:@[later] timeout:HJTestTimeout];
    XCTAssertEqualObjects(starts, @[@"later"]);
    [self enterForeground];
    [self waitForExpectations:@[held] timeout:HJTestTimeout];
}

/// The app comes back between the two handlers and goes to the background again: another expiration.
- (void)testExpirationAfterForegroundHoldsAgain {
    dispatch_semaphore_t release = dispatch_semaphore_create(0);
    NSMutableArray<NSString *> *starts = [NSMutableArray array];
    XCTestExpectation *plain = [self expectationWithDescription:@"plain"];
    XCTestExpectation *held = [self expectationWithDescription:@"held"];
    NSArray<dispatch_block_t> *handlers = [self runTwoTasksReleasedBy:release];
    handlers[0]();
    [self enterForeground];
    self.app.applicationState = UIApplicationStateBackground;
    [self submit:@"held" background:YES to:self.manager starts:starts completion:[self fulfill:held stage:HJTaskStageFinished]];
    [self submit:@"plain" background:NO to:self.manager starts:starts completion:[self fulfill:plain stage:HJTaskStageFinished]];
    handlers[1]();
    dispatch_semaphore_signal(release);
    dispatch_semaphore_signal(release);
    [self waitForExpectations:@[plain] timeout:HJTestTimeout];
    XCTAssertEqualObjects(starts, @[@"plain"]);
    [self enterForeground];
    [self waitForExpectations:@[held] timeout:HJTestTimeout];
}

/// A task surviving a foreground transition expires alongside tasks granted time after the transition.
- (void)testExpirationGroupsSurvivingAndNewTasksAfterForeground {
    dispatch_semaphore_t release = dispatch_semaphore_create(0);
    NSArray<dispatch_block_t> *oldHandlers = [self runTwoTasksReleasedBy:release];
    oldHandlers[0]();
    dispatch_semaphore_signal(release);
    [self enterForeground];

    XCTestExpectation *started = [self expectationWithDescription:@"new background activity started"];
    HJHookTask *task = [self backgroundTask];
    task.onStart = ^(HJHookTask *running) { [started fulfill]; };
    task.onCancel = ^(HJHookTask *running) { dispatch_semaphore_wait(release, HJTestDeadline()); };
    [self.manager runTask:task progress:nil completion:nil];
    [self waitForExpectations:@[started] timeout:HJTestTimeout];
    dispatch_block_t newHandler = self.app.expirationHandler;
    self.manager.maxConcurrentTaskCount = 1;
    self.app.applicationState = UIApplicationStateBackground;

    NSMutableArray<NSString *> *starts = [NSMutableArray array];
    XCTestExpectation *later = [self expectationWithDescription:@"later submission finished"];
    XCTestExpectation *plain = [self expectationWithDescription:@"plain task finished"];
    oldHandlers[1]();
    [self submit:@"later" background:YES to:self.manager starts:starts completion:[self fulfill:later stage:HJTaskStageFinished]];
    newHandler();
    [self submit:@"plain" background:NO to:self.manager starts:starts completion:[self fulfill:plain stage:HJTaskStageFinished]];
    dispatch_semaphore_signal(release);
    dispatch_semaphore_signal(release);
    [self waitForExpectations:@[plain] timeout:HJTestTimeout];
    @synchronized (starts) {
        XCTAssertEqualObjects(starts, (@[@"later", @"plain"]));
    }
    [self enterForeground];
    [self waitForExpectations:@[later] timeout:HJTestTimeout];
    XCTAssertEqual(self.manager.taskCount, 0u);
}

/// A task that got its time after an expiration (the app was woken in the background) has its own.
- (void)testTimeGrantedAfterExpirationHoldsAgain {
    NSMutableArray<NSString *> *starts = [NSMutableArray array];
    XCTestExpectation *held = [self expectationWithDescription:@"held"];
    held.expectedFulfillmentCount = 2;
    dispatch_block_t submit = ^{
        [self submit:@"held" background:YES to:self.manager starts:starts completion:[self fulfill:held stage:HJTaskStageFinished]];
    };
    [self occupySlotThen:submit];
    [self occupySlotThen:^{
        [self submit:@"held 2" background:YES to:self.manager starts:starts completion:[self fulfill:held stage:HJTaskStageFinished]];
    }];
    XCTAssertEqual(self.manager.taskCount, 2u);
    XCTAssertEqual(starts.count, 0u);
    [self enterForeground];
    [self waitForExpectations:@[held] timeout:HJTestTimeout];
    XCTAssertEqualObjects(starts, (@[@"held", @"held 2"]));
}

/// The time of the first task is up while the second one asks for its own: that one runs out separately.
- (void)testTimeAskedForDuringExpirationHoldsAgain {
    HJFakeApplication *app = self.app;
    app.applicationState = UIApplicationStateBackground;
    self.manager.maxConcurrentTaskCount = 2;
    dispatch_semaphore_t release = dispatch_semaphore_create(0);
    XCTestExpectation *cancelled = [self expectationWithDescription:@"cancelled"];
    cancelled.expectedFulfillmentCount = 2;
    for (int i = 0; i < 2; i++) {
        XCTestExpectation *started = [self expectationWithDescription:@"started"];
        HJHookTask *task = [self backgroundTask];
        task.onStart = ^(HJHookTask *runningTask) { [started fulfill]; };
        // The first keeps its slot, so that what waits can only get the one of the second.
        if (i == 0) task.onCancel = ^(HJHookTask *runningTask) { dispatch_semaphore_wait(release, HJTestDeadline()); };
        [self.manager runTask:task progress:nil completion:[self fulfill:cancelled stage:HJTaskStageCancelled]];
        [self waitForExpectations:@[started] timeout:HJTestTimeout];
        void (^expire)(void) = app.expirationHandler;
        app.onBegin = i == 0 ? ^{ dispatch_sync(dispatch_get_main_queue(), ^{ expire(); }); } : nil;
    }
    NSMutableArray<NSString *> *starts = [NSMutableArray array];
    XCTestExpectation *plain = [self expectationWithDescription:@"plain"];
    XCTestExpectation *held = [self expectationWithDescription:@"held"];
    [self submit:@"held" background:YES to:self.manager starts:starts completion:[self fulfill:held stage:HJTaskStageFinished]];
    [self submit:@"plain" background:NO to:self.manager starts:starts completion:[self fulfill:plain stage:HJTaskStageFinished]];
    app.expirationHandler();
    [self waitForExpectations:@[plain] timeout:HJTestTimeout];
    XCTAssertEqualObjects(starts, @[@"plain"]);
    dispatch_semaphore_signal(release);
    [self waitForExpectations:@[cancelled] timeout:HJTestTimeout];
    [self enterForeground];
    [self waitForExpectations:@[held] timeout:HJTestTimeout];
    XCTAssertEqual(app.beginCount, 3);
}

/// The record of an expiration does not keep a manager.
- (void)testExpirationDoesNotRetainManager {
    dispatch_semaphore_t release = dispatch_semaphore_create(0);
    __weak HJTaskManager *weakManager = self.manager;
    NSArray<dispatch_block_t> *handlers = nil;
    @autoreleasepool {
        handlers = [self runTwoTasksReleasedBy:release];
        handlers[0]();
        self.manager = nil;
    }
    dispatch_semaphore_signal(release);
    dispatch_semaphore_signal(release);
    NSPredicate *released = [NSPredicate predicateWithBlock:^BOOL(id object, NSDictionary *bindings) { return weakManager == nil; }];
    [self waitForExpectations:@[[self expectationForPredicate:released evaluatedWithObject:self handler:nil]] timeout:HJTestTimeout];
    handlers[1]();
}

- (void)testExpirationOutsideBackgroundHoldsNoTask {
    NSMutableArray<NSString *> *starts = [NSMutableArray array];
    XCTestExpectation *done = [self expectationWithDescription:@"done"];
    [self occupySlotThen:^{
        self.app.applicationState = UIApplicationStateInactive;
        [self submit:@"A" background:YES to:self.manager starts:starts completion:[self fulfill:done stage:HJTaskStageFinished]];
    }];
    [self waitForExpectations:@[done] timeout:HJTestTimeout];
}

/// A held task can be cancelled in every way, at once, and does not start later.
- (void)testHeldTasksCanBeCancelled {
    NSMutableArray<NSString *> *starts = [NSMutableArray array];
    HJTaskCancellationToken *token = [HJTaskCancellationToken new];
    XCTestExpectation *cancelled = [self expectationWithDescription:@"cancelled"];
    cancelled.expectedFulfillmentCount = 5;
    HJTaskCompletionBlock completion = [self fulfill:cancelled stage:HJTaskStageCancelled];
    XCTestExpectation *replaced = [self expectationWithDescription:@"newer task runs"];
    __block HJHookTask *second = nil;
    [self occupySlotThen:^{
        [self submit:@"key" background:YES to:self.manager starts:starts completion:completion];
        second = [self submit:@"task" background:YES to:self.manager starts:starts completion:completion];
        HJHookTask *third = [self backgroundTask];
        third.onStart = ^(HJHookTask *task) { XCTFail(@"started"); };
        [self.manager runTask:third progress:nil completion:completion cancellationToken:token];
        [self submit:@"replaced" background:YES to:self.manager starts:starts completion:completion];
        [self submit:@"all" background:YES to:self.manager starts:starts completion:completion];
    }];
    [self.manager cancelWithKey:@"key"];
    [self.manager cancelTask:second];
    [token cancel];
    [self submit:@"replaced" background:YES to:self.manager starts:starts completion:[self fulfill:replaced stage:HJTaskStageFinished]];
    [self waitForExpectations:@[replaced] timeout:HJTestTimeout];
    [self.manager cancelAll];
    [self waitForExpectations:@[cancelled] timeout:HJTestTimeout];
    XCTAssertEqual(self.manager.taskCount, 0u);
    [self enterForeground];
    usleep(50000);
    XCTAssertEqualObjects(starts, @[@"replaced"]);
}

- (void)testReleasingManagerCancelsHeldTask {
    XCTestExpectation *cancelled = [self expectationWithDescription:@"cancelled"];
    @autoreleasepool {
        [self occupySlotThen:^{
            [self submit:@"A" background:YES to:self.manager starts:[NSMutableArray array] completion:[self fulfill:cancelled stage:HJTaskStageCancelled]];
        }];
        self.manager = nil;
    }
    [self waitForExpectations:@[cancelled] timeout:HJTestTimeout];
}

/// The time is up while a task has its slot but has not passed the last check. `foreground`: the app is
/// back before the check, so it starts at once.
- (void)verifyExpirationBeforeSlotCheck:(BOOL)foreground {
    HJSlotTestManager *manager = [HJSlotTestManager new];
    manager.maxConcurrentTaskCount = 2;
    self.app.applicationState = UIApplicationStateBackground;
    dispatch_semaphore_t checking = dispatch_semaphore_create(0), proceed = dispatch_semaphore_create(0);
    dispatch_semaphore_t withdrawn = dispatch_semaphore_create(0);
    manager.beforeCheck = ^(NSString *key) {
        dispatch_semaphore_signal(checking);
        dispatch_semaphore_wait(proceed, HJTestDeadline());
    };
    manager.afterWithdrawal = ^(NSString *key) { dispatch_semaphore_signal(withdrawn); };
    XCTestExpectation *started = [self expectationWithDescription:@"started"];
    XCTestExpectation *done = [self expectationWithDescription:@"done"];
    HJHookTask *running = [self backgroundTask];
    running.onStart = ^(HJHookTask *task) { [started fulfill]; };
    [manager runTask:running progress:nil completion:nil];
    [self waitForExpectations:@[started] timeout:HJTestTimeout];
    NSMutableArray<NSString *> *starts = [NSMutableArray array];
    [self submit:@"B" background:YES to:manager starts:starts completion:[self fulfill:done stage:HJTaskStageFinished]];
    XCTAssertEqual(dispatch_semaphore_wait(checking, HJTestDeadline()), 0);
    self.app.expirationHandler();
    if (foreground) [self enterForeground];
    dispatch_semaphore_signal(proceed);
    if (!foreground) {
        XCTAssertEqual(dispatch_semaphore_wait(withdrawn, HJTestDeadline()), 0);
        XCTAssertEqual(starts.count, 0u);
        XCTAssertEqual(self.app.beginCount, 1);
        [self enterForeground];
    }
    [self waitForExpectations:@[done] timeout:HJTestTimeout];
    XCTAssertEqualObjects(starts, @[@"B"]);
}

- (void)testExpirationBeforeSlotCheckHoldsTask { [self verifyExpirationBeforeSlotCheck:NO]; }
- (void)testForegroundBeforeSlotCheckStartsTask { [self verifyExpirationBeforeSlotCheck:YES]; }

@end

#pragma mark - App extension

/// Declared in HJTaskExpiringActivity.h, which is not public.
@interface HJTaskExpiringActivity : NSObject
- (void)end;
@end

/// Stands in for the system: runs the blocks of performExpiringActivity when the test wants.
@interface HJTaskExtensionTests : XCTestCase
@property (nonatomic, strong) HJTaskManager *manager;
@end

@implementation HJTaskExtensionTests {
    NSMutableArray<void (^)(BOOL)> *_blocks;  // one for each request of time
    dispatch_group_t _holding;                // the granted blocks that have not returned
    NSMutableSet<HJTaskExpiringActivity *> *_activities;  // begun and not ended
    dispatch_block_t _restoreActivity, _restoreExtension, _restoreApplication, _restoreBegin, _restoreEnd;
}

- (void)setUp {
    [super setUp];
    self.manager = [HJTaskManager new];
    NSMutableArray *blocks = _blocks = [NSMutableArray array];
    _holding = dispatch_group_create();
    _restoreActivity = HJReplaceMethod(object_getClass(NSProcessInfo.processInfo), @selector(performExpiringActivityWithReason:usingBlock:), ^id(IMP original) {
        return ^(id info, NSString *reason, void (^block)(BOOL)) {
            XCTAssertGreaterThan(reason.length, 0u);
            @synchronized (blocks) { [blocks addObject:[block copy]]; }
        };
    });
    _restoreExtension = HJReplaceMethod(object_getClass(HJTaskExpiringActivity.class), NSSelectorFromString(@"isAppExtension"), ^id(IMP original) {
        return ^BOOL(id cls) { return YES; };
    });
    _restoreApplication = HJReplaceMethod(object_getClass(UIApplication.class), @selector(sharedApplication), ^id(IMP original) {
        return ^id(id cls) { XCTFail(@"not allowed in an extension"); return nil; };
    });
    NSMutableSet *activities = _activities = [NSMutableSet set];
    SEL begin = NSSelectorFromString(@"beginWithExpirationHandler:");
    _restoreBegin = HJReplaceMethod(object_getClass(HJTaskExpiringActivity.class), begin, ^id(IMP original) {
        return ^id(id cls, id handler) {
            id activity = ((id (*)(id, SEL, id))original)(cls, begin, handler);
            @synchronized (activities) { [activities addObject:activity]; }
            return activity;
        };
    });
    _restoreEnd = HJReplaceMethod(HJTaskExpiringActivity.class, @selector(end), ^id(IMP original) {
        return ^(HJTaskExpiringActivity *activity) {
            ((void (*)(id, SEL))original)(activity, @selector(end));
            @synchronized (activities) { [activities removeObject:activity]; }
        };
    });
}

- (void)tearDown {
    [self.manager cancelAll];
    self.manager = nil;
    // The process has one activity: a task that ends later would share it with the next test. It ends
    // after its completion, which can need the main queue.
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:HJTestTimeout];
    while (self.activityCount > 0 && deadline.timeIntervalSinceNow > 0) {
        [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.005]];
    }
    XCTAssertEqual(self.activityCount, 0u, @"background time not given back");
    XCTAssertTrue([self released], @"a thread is still held");
    _restoreBegin();
    _restoreEnd();
    _restoreActivity();
    _restoreExtension();
    _restoreApplication();
    [super tearDown];
}

- (NSUInteger)activityCount {
    @synchronized (_activities) { return _activities.count; }
}

- (NSUInteger)requestCount {
    @synchronized (_blocks) { return _blocks.count; }
}

- (void (^)(BOOL))blockAtIndex:(NSUInteger)index {
    @synchronized (_blocks) { return _blocks[index]; }
}

/// The system grants the time: the block is called with NO and holds its thread.
- (void)grant:(NSUInteger)index {
    void (^block)(BOOL) = [self blockAtIndex:index];
    dispatch_semaphore_t entered = dispatch_semaphore_create(0);
    dispatch_group_enter(_holding);
    dispatch_group_t holding = _holding;
    [NSThread detachNewThreadWithBlock:^{
        dispatch_semaphore_signal(entered);
        block(NO);
        dispatch_group_leave(holding);
    }];
    dispatch_semaphore_wait(entered, HJTestDeadline());
    usleep(20000);  // into the wait
}

- (BOOL)isHeld { return dispatch_group_wait(_holding, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 20)) != 0; }
- (BOOL)released { return dispatch_group_wait(_holding, HJTestDeadline()) == 0; }

/// Submits a task that runs until its block is called or it is cancelled, and waits for its start.
- (HJHookTask *)runWithCompletion:(HJTaskCompletionBlock)completion finish:(HJTaskCompletionHandler *)finish {
    HJHookTask *task = [HJHookTask new];
    task.taskAllowBackground = YES;
    XCTestExpectation *started = [self expectationWithDescription:@"started"];
    __block HJTaskCompletionHandler handler = nil;
    task.onStart = ^(HJHookTask *runningTask) {
        handler = runningTask.taskCompletion;
        [started fulfill];
    };
    [self.manager runTask:task progress:nil completion:completion];
    [self waitForExpectations:@[started] timeout:HJTestTimeout];
    if (finish) *finish = handler;
    return task;
}

- (void)testTimeLastsUntilCompletionReturned {
    HJTaskCompletionHandler finish;
    XCTestExpectation *done = [self expectationWithDescription:@"done"];
    [self runWithCompletion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
        XCTAssertEqual(stage, HJTaskStageFinished);
        XCTAssertTrue(self.isHeld, @"ended before completion returned");
        [done fulfill];
    } finish:&finish];
    XCTAssertEqual(self.requestCount, 1u);
    [self grant:0];
    XCTAssertTrue(self.isHeld);
    finish(@"done", nil);
    [self waitForExpectations:@[done] timeout:HJTestTimeout];
    XCTAssertTrue([self released]);
}

- (void)testTasksShareOneActivity {
    NSMutableArray<HJTaskCompletionHandler> *finishes = [NSMutableArray array];
    XCTestExpectation *done = [self expectationWithDescription:@"done"];
    done.expectedFulfillmentCount = 100;
    for (int i = 0; i < 100; i++) {
        HJTaskCompletionHandler finish;
        [self runWithCompletion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) { [done fulfill]; } finish:&finish];
        [finishes addObject:finish];
    }
    XCTAssertEqual(self.requestCount, 1u, @"one thread for all the tasks");
    [self grant:0];
    HJTaskCompletionHandler last = finishes.lastObject;
    [finishes removeLastObject];
    for (HJTaskCompletionHandler finish in finishes) finish(nil, nil);
    while (self.manager.taskCount > 1) usleep(1000);
    XCTAssertTrue(self.isHeld);
    last(nil, nil);
    [self waitForExpectations:@[done] timeout:HJTestTimeout];
    XCTAssertTrue([self released]);
    // Over: the next task asks again.
    [self runWithCompletion:nil finish:nil];
    XCTAssertEqual(self.requestCount, 2u);
}

- (void)testExpirationCancelsAllTasksOnce {
    XCTestExpectation *cancelled = [self expectationWithDescription:@"cancelled"];
    cancelled.expectedFulfillmentCount = 3;
    XCTestExpectation *stopped = [self expectationWithDescription:@"cancelTask"];
    stopped.expectedFulfillmentCount = 3;
    for (int i = 0; i < 3; i++) {
        HJHookTask *task = [self runWithCompletion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
            XCTAssertEqual(stage, HJTaskStageCancelled);
            XCTAssertEqual(error.code, HJTaskErrorCancelled);
            [cancelled fulfill];
        } finish:nil];
        task.onCancel = ^(HJHookTask *runningTask) { [stopped fulfill]; };
    }
    [self grant:0];
    [self blockAtIndex:0](YES);
    XCTAssertTrue([self released]);
    [self waitForExpectations:@[stopped, cancelled] timeout:HJTestTimeout];
    [self blockAtIndex:0](YES);  // late: nothing left to expire
    XCTAssertEqual(self.manager.taskCount, 0u);
}

/// No time at all: the task runs without it, as an app's does with UIBackgroundTaskInvalid.
- (void)testRefusedTimeDoesNotCancel {
    HJTaskCompletionHandler finish;
    XCTestExpectation *done = [self expectationWithDescription:@"done"];
    [self runWithCompletion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
        XCTAssertEqual(stage, HJTaskStageFinished);
        [done fulfill];
    } finish:&finish];
    [self blockAtIndex:0](YES);
    finish(nil, nil);
    [self waitForExpectations:@[done] timeout:HJTestTimeout];
}

/// Extensions do not come back to the foreground: the waiting tasks that need the time are cancelled too.
- (void)testExpirationCancelsWaitingBackgroundTasks {
    self.manager.maxConcurrentTaskCount = 1;
    XCTestExpectation *cancelled = [self expectationWithDescription:@"cancelled"];
    cancelled.expectedFulfillmentCount = 3;
    HJTaskCompletionBlock completion = ^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
        XCTAssertEqual(stage, HJTaskStageCancelled);
        [cancelled fulfill];
    };
    [self runWithCompletion:completion finish:nil];
    for (int i = 0; i < 2; i++) {
        HJHookTask *waiting = [HJHookTask new];
        waiting.taskAllowBackground = YES;
        waiting.onStart = ^(HJHookTask *task) { XCTFail(@"started after the time was up"); };
        [self.manager runTask:waiting progress:nil completion:completion];
    }
    XCTestExpectation *plainDone = [self expectationWithDescription:@"a task without background time runs"];
    HJHookTask *plain = [HJHookTask new];
    plain.onStart = ^(HJHookTask *task) { task.taskCompletion(nil, nil); };
    [self.manager runTask:plain progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
        XCTAssertEqual(stage, HJTaskStageFinished);
        [plainDone fulfill];
    }];
    [self grant:0];
    [self blockAtIndex:0](YES);
    [self waitForExpectations:@[cancelled, plainDone] timeout:HJTestTimeout];
    XCTAssertEqual(self.requestCount, 1u);
}

/// A second member of the same activity must not scan the manager again.
- (void)testSharedExpirationDoesNotCancelLaterSubmission {
    HJTaskManager *manager = self.manager;
    manager.maxConcurrentTaskCount = 2;
    XCTestExpectation *cancelled = [self expectationWithDescription:@"original submissions cancelled"];
    cancelled.expectedFulfillmentCount = 3;
    HJTaskCompletionBlock completion = ^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
        XCTAssertEqual(stage, HJTaskStageCancelled);
        [cancelled fulfill];
    };
    dispatch_semaphore_t release = dispatch_semaphore_create(0);
    for (int i = 0; i < 2; i++) {
        HJHookTask *running = [self runWithCompletion:completion finish:nil];
        running.onCancel = ^(HJHookTask *task) { dispatch_semaphore_wait(release, HJTestDeadline()); };
    }
    [self grant:0];
    XCTestExpectation *done = [self expectationWithDescription:@"later submission finished"];
    HJExpirationProbeTask *waiting = [HJExpirationProbeTask new];
    waiting.onInspection = ^{
        HJHookTask *late = [HJHookTask new];
        late.taskAllowBackground = YES;
        late.onStart = ^(HJHookTask *task) { task.taskCompletion(@"done", nil); };
        [manager runTask:late progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
            XCTAssertEqual(stage, HJTaskStageFinished);
            XCTAssertEqualObjects(info, @"done");
            [done fulfill];
        }];
    };
    [manager runTask:waiting progress:nil completion:completion];
    [self blockAtIndex:0](YES);
    dispatch_semaphore_signal(release);
    dispatch_semaphore_signal(release);
    [self waitForExpectations:@[cancelled, done] timeout:HJTestTimeout];
    XCTAssertEqual(self.requestCount, 2u);
    XCTAssertEqual(manager.taskCount, 0u);
}

/// Submitted after the first member of the activity has scanned the manager, before the second is marked.
- (void)testSubmissionBetweenMembersOfAnExpirationIsNotCancelled {
    HJTaskManager *manager = self.manager;
    manager.maxConcurrentTaskCount = 2;
    XCTestExpectation *cancelled = [self expectationWithDescription:@"cancelled"];
    cancelled.expectedFulfillmentCount = 2;
    for (int i = 0; i < 2; i++) {
        [self runWithCompletion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
            XCTAssertEqual(stage, HJTaskStageCancelled);
            [cancelled fulfill];
        } finish:nil];
    }
    [self grant:0];
    XCTestExpectation *done = [self expectationWithDescription:@"later submission finished"];
    __block NSUInteger scans = 0;
    SEL prepare = NSSelectorFromString(@"prepareBackgroundExpirationWithLastSubmission:inExtension:");
    dispatch_block_t restore = HJReplaceMethod(HJTaskManager.class, prepare, ^id(IMP original) {
        return ^id(HJTaskManager *scanned, uint64_t lastSubmission, BOOL inExtension) {
            id classify = ((id (*)(id, SEL, uint64_t, BOOL))original)(scanned, prepare, lastSubmission, inExtension);
            if (++scans > 1) return classify;
            HJHookTask *late = [HJHookTask new];
            late.taskAllowBackground = YES;
            late.onStart = ^(HJHookTask *task) { task.taskCompletion(nil, nil); };
            [scanned runTask:late progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
                XCTAssertEqual(stage, HJTaskStageFinished);
                [done fulfill];
            }];
            return classify;
        };
    });
    [self blockAtIndex:0](YES);
    restore();
    XCTAssertEqual(scans, 1u);
    [self waitForExpectations:@[cancelled, done] timeout:HJTestTimeout];
}

/// The expiration overtakes the grant on another thread: it must not pass for a refusal.
- (void)testExpirationBeforeGrantIsNotedCancels {
    XCTestExpectation *cancelled = [self expectationWithDescription:@"cancelled"];
    XCTestExpectation *done = [self expectationWithDescription:@"done"];
    HJTaskCompletionHandler finish;
    [self runWithCompletion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
        XCTAssertEqual(stage, HJTaskStageCancelled);
        [cancelled fulfill];
    } finish:nil];
    HJHookTask *ended = [self runWithCompletion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
        XCTAssertEqual(stage, HJTaskStageFinished);
        [done fulfill];
    } finish:&finish];
    ended.onCancel = ^(HJHookTask *task) { XCTFail(@"it has ended"); };
    [self blockAtIndex:0](YES);
    finish(nil, nil);
    [self waitForExpectations:@[done] timeout:HJTestTimeout];
    [self grant:0];
    XCTAssertTrue([self released]);
    [self waitForExpectations:@[cancelled] timeout:HJTestTimeout];
}

/// The call with YES overtakes the one with NO: what was submitted before YES is cancelled once NO shows
/// that time had been granted, what was submitted in between is not.
- (void)testSubmissionBetweenExpirationAndLateGrantIsNotCancelled {
    self.manager.maxConcurrentTaskCount = 1;
    XCTestExpectation *running = [self expectationWithDescription:@"running cancelled"];
    XCTestExpectation *waiting = [self expectationWithDescription:@"waiting cancelled"];
    XCTestExpectation *later = [self expectationWithDescription:@"later finished"];
    [self runWithCompletion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
        XCTAssertEqual(stage, HJTaskStageCancelled);
        [running fulfill];
    } finish:nil];
    HJHookTask *(^submit)(HJTaskStage, XCTestExpectation *) = ^(HJTaskStage expected, XCTestExpectation *ended) {
        HJHookTask *task = [HJHookTask new];
        task.taskAllowBackground = YES;
        task.onStart = ^(HJHookTask *runningTask) { runningTask.taskCompletion(nil, nil); };
        [self.manager runTask:task progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
            XCTAssertEqual(stage, expected, @"%@", ended.expectationDescription);
            [ended fulfill];
        }];
        return task;
    };
    submit(HJTaskStageCancelled, waiting);
    [self blockAtIndex:0](YES);
    submit(HJTaskStageFinished, later);
    [self grant:0];
    [self waitForExpectations:@[running, waiting, later] timeout:HJTestTimeout];
    XCTAssertTrue([self released]);
}

/// The same with a refusal: no NO follows. Nothing is cancelled, and the waiting tasks still start.
- (void)testRefusedTimeLeavesWaitingTasksRunning {
    self.manager.maxConcurrentTaskCount = 1;
    XCTestExpectation *done = [self expectationWithDescription:@"done"];
    done.expectedFulfillmentCount = 3;
    HJTaskCompletionBlock completion = ^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
        XCTAssertEqual(stage, HJTaskStageFinished);
        [done fulfill];
    };
    HJTaskCompletionHandler finish;
    [self runWithCompletion:completion finish:&finish];
    for (int i = 0; i < 2; i++) {
        if (i == 1) [self blockAtIndex:0](YES);
        HJHookTask *task = [HJHookTask new];
        task.taskAllowBackground = YES;
        task.onStart = ^(HJHookTask *runningTask) { runningTask.taskCompletion(nil, nil); };
        [self.manager runTask:task progress:nil completion:completion];
    }
    finish(nil, nil);
    [self waitForExpectations:@[done] timeout:HJTestTimeout];
}

/// The task ends before the system gets to call the block: it must not hold its thread for ever.
- (void)testGrantedAfterEndReturnsAtOnce {
    HJTaskCompletionHandler finish;
    XCTestExpectation *done = [self expectationWithDescription:@"done"];
    [self runWithCompletion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) { [done fulfill]; } finish:&finish];
    finish(nil, nil);
    [self waitForExpectations:@[done] timeout:HJTestTimeout];
    dispatch_sync(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{});
    [self grant:0];
    XCTAssertTrue([self released]);
}

- (void)testNoTimeForOtherTasks {
    HJHookTask *task = [HJHookTask new];
    XCTestExpectation *done = [self expectationWithDescription:@"done"];
    task.onStart = ^(HJHookTask *runningTask) { runningTask.taskCompletion(nil, nil); };
    [self.manager runTask:task progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) { [done fulfill]; }];
    [self waitForExpectations:@[done] timeout:HJTestTimeout];
    XCTAssertEqual(self.requestCount, 0u);
}

/// Expiration racing with ends and new tasks: one completion for each task, no thread left behind.
- (void)testExpirationRacingWithTasks {
    for (int round = 0; round < 200; round++) {
        NSUInteger first = self.requestCount;
        XCTestExpectation *done = [self expectationWithDescription:@"done"];
        done.expectedFulfillmentCount = 4;
        XCTestExpectation *expired = [self expectationWithDescription:@"expired"];
        for (int i = 0; i < 4; i++) {
            HJHookTask *task = [HJHookTask new];
            task.taskAllowBackground = YES;
            task.onStart = ^(HJHookTask *runningTask) {
                HJTaskCompletionHandler finish = runningTask.taskCompletion;
                dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                    usleep(arc4random_uniform(50));
                    finish(nil, nil);
                });
            };
            [self.manager runTask:task progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) { [done fulfill]; }];
        }
        while (self.requestCount == first) usleep(5);
        void (^block)(BOOL) = [self blockAtIndex:first];
        dispatch_group_t holding = _holding;
        dispatch_group_enter(holding);
        [NSThread detachNewThreadWithBlock:^{ block(NO); dispatch_group_leave(holding); }];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            usleep(arc4random_uniform(80));
            block(YES);
            [expired fulfill];
        });
        [self waitForExpectations:@[done, expired] timeout:HJTestTimeout];
        XCTAssertTrue([self released], @"round %d", round);
    }
    XCTAssertEqual(self.manager.taskCount, 0u);
}

@end

#endif
