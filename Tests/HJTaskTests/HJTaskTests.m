//
//  HJTaskTests.m
//  HJTaskTests
//

#import <XCTest/XCTest.h>
#import <stdatomic.h>
#import <objc/runtime.h>
#import <os/lock.h>
#import <HJTask/HJTask.h>  // the same import works with SPM and CocoaPods
#if TARGET_OS_IOS
#import <UIKit/UIKit.h>
#endif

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
- (instancetype)initWithKey:(HJTaskKey)key
                       task:(id<HJTaskProtocol>)task
                   progress:(nullable HJTaskProgressHandler)progress
                 completion:(nullable void (^)(HJTaskStage stage, id _Nullable callbackInfo, NSError * _Nullable error))completion;
- (void)deliverCancellation;
- (void)endBackgroundTask;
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
    [self waitForExpectations:@[started] timeout:5];
    [self.manager cancelWithKey:key];
    [self waitForExpectations:@[done] timeout:5];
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
    [self waitForExpectations:@[started] timeout:5];
    [self.manager cancelWithKey:key];
    [self waitForExpectations:@[cancelled, next] timeout:5 enforceOrder:YES];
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
    [self waitForExpectations:@[queuedDone, firstDone] timeout:5];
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
    [self waitForExpectations:@[olderDone, newerDone] timeout:5 enforceOrder:YES];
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
    [self waitForExpectations:@[olderDone] timeout:5];
    [self.manager cancelWithKey:@"k"];
    [self waitForExpectations:@[newerDone] timeout:1];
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
    [self waitForExpectations:@[done] timeout:5];
    XCTestExpectation *wait = [self expectationWithDescription:@"wait"];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ [wait fulfill]; });
    [self waitForExpectations:@[wait] timeout:2];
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
    [self waitForExpectations:@[second, first] timeout:5 enforceOrder:YES];
    XCTAssertEqual(task.startCount, 1);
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
    [self waitForExpectations:@[again] timeout:5];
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
        XCTAssertEqual(dispatch_semaphore_wait(returnFromStart, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)), 0);
        dispatch_semaphore_signal(exitedStart);
    };
    [self.manager runTask:task progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
        XCTAssertEqual(stage, HJTaskStageFinished);
        [finished fulfill];
    }];
    [self waitForExpectations:@[insideStart] timeout:3];

    HJTaskManager *otherManager = [HJTaskManager new];
    [otherManager runTask:task progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
        XCTAssertEqual(stage, HJTaskStageRejected);
        [rejected fulfill];
    }];
    [self waitForExpectations:@[rejected] timeout:3];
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
    [self waitForExpectations:@[finished, nextFinished] timeout:3];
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
        XCTAssertEqual(dispatch_semaphore_wait(returnFromCancel, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)), 0);
    };
    [self.manager runTask:task progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
        XCTAssertEqual(stage, HJTaskStageCancelled);
        XCTAssertNil(info);
        [cancelled fulfill];
    }];
    [self waitForExpectations:@[started] timeout:3];
    [self.manager cancelTask:task];
    [self waitForExpectations:@[insideCancel] timeout:3];

    [self.manager runTask:task progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
        XCTAssertEqual(stage, HJTaskStageRejected);
        [rejected fulfill];
    }];
    [self waitForExpectations:@[rejected] timeout:3];
    dispatch_semaphore_signal(returnFromCancel);
    [self waitForExpectations:@[cancelled] timeout:3];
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
    [self waitForExpectations:@[started] timeout:3];
    [self.manager cancelTask:task];
    [self waitForExpectations:@[cancelled] timeout:3];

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
    [self waitForExpectations:@[finished] timeout:3];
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
    [self waitForExpectations:@[started] timeout:3];
    [token cancel];
    [self waitForExpectations:@[cancelled] timeout:3];
    XCTAssertEqual(task.cancelCount, 1);
    XCTAssertFalse([self.manager containsTaskWithKey:key]);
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
    [self waitForExpectations:@[cancelled] timeout:3];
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
    [self waitForExpectations:@[started] timeout:3];
    HJTaskCancellationToken *token = [HJTaskCancellationToken new];
    [token cancel];
    HJTaskKey returnedKey = [self.manager runTask:task progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
        XCTAssertEqual(stage, HJTaskStageCancelled);
        XCTAssertEqual(error.code, HJTaskErrorCancelled);
        XCTAssertNil(info);
        [cancelled fulfill];
    } cancellationToken:token];
    XCTAssertEqualObjects(returnedKey, key);
    [self waitForExpectations:@[cancelled] timeout:3];
    XCTAssertTrue([self.manager containsTaskWithKey:key]);
    finish(@"done", nil);
    [self waitForExpectations:@[finished] timeout:3];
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
    [self waitForExpectations:@[cancelled] timeout:3];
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
    [self waitForExpectations:@[cancelled] timeout:3];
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
    [self waitForExpectations:@[finished] timeout:3];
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
    [self waitForExpectations:expectations timeout:10];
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
    [self waitForExpectations:expectations timeout:5];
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
        [self waitForExpectations:@[started] timeout:5];
    }
    [self waitForExpectations:@[done] timeout:5];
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
    [self waitForExpectations:@[done] timeout:5];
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
    [self waitForExpectations:@[done] timeout:5];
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
    [self waitForExpectations:@[started] timeout:5];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
        callerQoS = qos_class_self();
        [manager cancelTask:task];
    });
    [self waitForExpectations:@[done] timeout:5];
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
    [self waitForExpectations:@[done] timeout:5];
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
    [self waitForExpectations:@[reported] timeout:5];
    dispatch_resume(queue);
    [self waitForExpectations:@[done] timeout:5];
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
    [self waitForExpectations:@[done, released] timeout:5];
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
        dispatch_semaphore_wait(leaveFirst, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC));
        [firstDone fulfill];
    }];
    [self waitForExpectations:@[insideFirst] timeout:5];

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
    [self waitForExpectations:@[secondEnded] timeout:5];
    [self waitForExpectations:@[overlap] timeout:0.3];
    dispatch_semaphore_signal(leaveFirst);
    [self waitForExpectations:@[firstDone, secondDone] timeout:5 enforceOrder:YES];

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
            dispatch_semaphore_wait(leaveCancel, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC));
        };
        [manager runTask:task progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
            XCTAssertEqual(stage, HJTaskStageCancelled);
            XCTAssertEqual(manager.taskCount, 0u, @"%@", way);
            XCTAssertFalse([manager containsTaskWithKey:way], @"%@", way);
            [done fulfill];
        } cancellationToken:token];
        [self waitForExpectations:@[started] timeout:5];
        ways[way](task);
        [self waitForExpectations:@[insideCancel] timeout:5];
        XCTAssertEqual(manager.taskCount, 1u, @"%@", way);
        XCTAssertTrue([manager containsTaskWithKey:way], @"%@", way);
        // Cancelling again, in any way, does nothing.
        for (NSString *again in ways) ways[again](task);
        XCTAssertEqual(manager.taskCount, 1u, @"%@", way);
        dispatch_semaphore_signal(leaveCancel);
        [self waitForExpectations:@[done] timeout:5];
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
        dispatch_semaphore_wait(leaveCancel, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC));
    };
    [self.manager runTask:older progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
        XCTAssertEqual(stage, HJTaskStageCancelled);
        [olderDone fulfill];
    }];
    [self waitForExpectations:@[olderStarted] timeout:5];
    // Cancelled by key first: it still holds the key when the newer task takes it.
    [self.manager cancelWithKey:@"same"];
    [self waitForExpectations:@[insideCancel] timeout:5];
    [self.manager runTask:newer progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) {
        XCTAssertEqual(stage, HJTaskStageCancelled);
        [newerDone fulfill];
    }];
    XCTAssertEqual(self.manager.taskCount, 1u);
    dispatch_semaphore_signal(leaveCancel);
    [self waitForExpectations:@[olderDone] timeout:5];
    XCTAssertEqual(self.manager.taskCount, 1u);
    XCTAssertTrue([self.manager containsTaskWithKey:@"same"]);
    [self.manager cancelWithKey:@"same"];
    [self waitForExpectations:@[newerDone] timeout:5];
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
    [self waitForExpectations:@[started] timeout:3];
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
    [self waitForExpectations:@[cancelled, released] timeout:3];
    XCTAssertEqual(self.manager.taskCount, 1u);
    finish(nil, nil);
    [self waitForExpectations:@[finished] timeout:3];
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
    [self waitForExpectations:@[started] timeout:3];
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
    [self waitForExpectations:@[cancelled] timeout:5];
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
    [self waitForExpectations:@[nextDone] timeout:3];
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
    [self waitForExpectations:@[started] timeout:3];
    [self.manager cancelAll];
    [self waitForExpectations:@[cancelled] timeout:5];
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
    [self waitForExpectations:@[started[0]] timeout:3];
    [self pause];
    XCTAssertEqual(startedCount, 1);

    self.manager.maxConcurrentTaskCount = 3;
    XCTAssertEqual(self.manager.maxConcurrentTaskCount, 3);
    [self waitForExpectations:@[started[1], started[2]] timeout:3];
    [self pause];
    XCTAssertEqual(startedCount, 3);

    self.manager.maxConcurrentTaskCount = 1;
    tasks[0].taskCompletion(nil, nil);
    tasks[1].taskCompletion(nil, nil);
    [self pause];
    XCTAssertEqual(startedCount, 3, @"one task still runs: the lower limit is used up");
    tasks[2].taskCompletion(nil, nil);
    [self waitForExpectations:@[started[3]] timeout:3];
    [self pause];
    XCTAssertEqual(startedCount, 4);

    self.manager.maxConcurrentTaskCount = -1;
    XCTAssertEqual(self.manager.maxConcurrentTaskCount, 0);
    [self waitForExpectations:[started subarrayWithRange:NSMakeRange(4, count - 4)] timeout:3];
}

/// Lets anything that should not happen show up.
- (void)pause {
    [NSRunLoop.mainRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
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
    [self waitForExpectations:@[completed] timeout:30];
    XCTAssertEqual(overLimit, 0);
    XCTAssertEqual(manager.taskCount, 0u);
    [self pause];
    XCTAssertEqual(self.operationCount, 0u);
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
    [self waitForExpectations:@[olderStarted] timeout:3];

    dispatch_semaphore_t resume = dispatch_semaphore_create(0);
    __block _Atomic BOOL pauseNext = YES;
    dispatch_block_t restore = HJReplaceMethod(HJTaskOperation.class, @selector(deliverCancellation), ^id(IMP original) {
        return ^(HJTaskOperation *operation) {
            if (atomic_exchange(&pauseNext, NO)) {
                [paused fulfill];
                dispatch_semaphore_wait(resume, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC));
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
    [self waitForExpectations:@[paused] timeout:3];
    if (withMiddleTask) [manager runTask:newest progress:nil completion:newestCompletion];
    else manager.maxConcurrentTaskCount = 8;  // starts the waiting tasks from this thread
    [self waitForExpectations:@[newestStarted] timeout:3];
    finishOlder(@"stale", nil);
    [self pause];
    dispatch_semaphore_signal(resume);
    [self waitForExpectations:@[olderDone, newestDone] timeout:3];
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
    [self waitForExpectations:@[firstStarted] timeout:3];
    raiseLimit();
    XCTAssertEqual(manager.maxConcurrentTaskCount, count);
    manager.maxConcurrentTaskCount = 1;
    resumeStarts();
    [self pause];
    XCTAssertEqual(startedCount, 1, @"started although the only slot is taken");
    finishFirst(nil, nil);
    [self waitForExpectations:@[done] timeout:3];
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
                        dispatch_semaphore_wait(resume, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC));
                    }
                    ((void (*)(id, SEL, id))original)(queue, selector, operation);
                };
            })];
        }
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ manager.maxConcurrentTaskCount = 5; });
        [self waitForExpectations:@[paused] timeout:3];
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
    [self waitForExpectations:@[started] timeout:3];

    dispatch_semaphore_t resume = dispatch_semaphore_create(0);
    XCTestExpectation *paused = [self expectationWithDescription:@"paused"];
    paused.expectedFulfillmentCount = limit - 1;
    dispatch_block_t restore = HJReplaceMethod(HJTaskOperation.class, @selector(start), ^id(IMP original) {
        return ^(HJTaskOperation *operation) {
            [paused fulfill];
            dispatch_semaphore_wait(resume, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC));
            ((void (*)(id, SEL))original)(operation, @selector(start));
        };
    });
    submit();
    [self waitForExpectations:@[paused] timeout:3];
    restore();
    manager.maxConcurrentTaskCount = 1;
    for (NSInteger i = 1; i < limit; i++) dispatch_semaphore_signal(resume);
    for (int i = 0; i < 300 && [self countOf:@"running"] > 1; i++) usleep(10000);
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
    [self waitForExpectations:@[done] timeout:3];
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
    [self waitForExpectations:@[paused] timeout:3];
    restore();
    manager.maxConcurrentTaskCount = 1;
    // The last one is asked first.
    [operations sortUsingDescriptors:@[[NSSortDescriptor sortDescriptorWithKey:@"key" ascending:NO]]];
    for (HJTaskOperation *operation in operations) {
        [operation start];
        usleep(20000);
    }
    [self waitForExpectations:@[done] timeout:3];
    XCTAssertEqualObjects(order, (@[@"0", @"1", @"2", @"3"]));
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
    [self waitForExpectations:@[done] timeout:3];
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
        [self waitForExpectations:@[done] timeout:3];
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
    [self waitForExpectations:@[newerDone] timeout:3];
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
    [self waitForExpectations:@[done] timeout:3];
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
    for (int i = 0; i < 300 && [self countOf:@"running"] > 0; i++) usleep(10000);
    [manager cancelTask:later];
    [self waitForExpectations:@[laterDone] timeout:3];
    queue.suspended = NO;
    [self waitForExpectations:@[withdrawnDone] timeout:3];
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
    [self waitForExpectations:@[started] timeout:3];
    [manager cancelTask:withdrawn];
    [self waitForExpectations:@[cancelled, laterDone] timeout:3];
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
    [self waitForExpectations:@[done] timeout:3];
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
                dispatch_semaphore_wait(resume, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC));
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
    [self waitForExpectations:@[paused] timeout:3];
    restore();
    manager.qualityOfService = to;
    HJHookTask *later = [HJHookTask new];
    later.onStart = ^(HJHookTask *runningTask) { laterQoS = qos_class_self(); runningTask.taskCompletion(nil, nil); };
    [manager runTask:later progress:nil completion:^(HJTaskKey key, HJTaskStage stage, id info, NSError *error) { [laterDone fulfill]; }];
    if (cancel) [manager cancelTask:task];
    dispatch_semaphore_signal(resume);
    [self waitForExpectations:@[started] timeout:cancel ? 0.3 : 3];
    if (!cancel) [manager cancelTask:task];
    [self waitForExpectations:@[done, laterDone] timeout:3];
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
                dispatch_semaphore_wait(resume, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC));
            }
            ((void (*)(id, SEL, NSQualityOfService))original)(operationQueue, setter, value);
        };
    });
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        manager.qualityOfService = NSQualityOfServiceUserInitiated;
        [firstDone fulfill];
    });
    [self waitForExpectations:@[paused] timeout:3];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        manager.qualityOfService = NSQualityOfServiceUtility;
        [secondDone fulfill];
    });
    [self pause];  // the second setter has run, or waits for the first one
    dispatch_semaphore_signal(resume);
    [self waitForExpectations:@[firstDone, secondDone] timeout:3];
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
    [self waitForExpectations:@[done] timeout:5];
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
    [self waitForExpectations:@[done] timeout:10];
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
    [self waitForExpectations:@[completed] timeout:30];
    XCTAssertEqual(manager.taskCount, 0u);
    [self pause];
    XCTAssertEqual([self countOf:@"waiting"], 0u);
    XCTAssertEqual([self countOf:@"running"], 0u);
    XCTAssertEqual(self.operationCount, 0u);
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
    [self waitForExpectations:@[released] timeout:3];
    dispatch_resume(queue);
    [self waitForExpectations:@[done] timeout:3];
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
    [self waitForExpectations:@[released] timeout:10];
    XCTAssertEqual(dispatch_group_wait(lookups, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)), 0);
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
    [self waitForExpectations:@[started] timeout:5];
    [self.manager cancelTask:target];
    [self waitForExpectations:@[targetDone, otherDone] timeout:5 enforceOrder:YES];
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
    [self waitForExpectations:@[done] timeout:5];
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
    [self waitForExpectations:@[olderDone, newerDone] timeout:5 enforceOrder:YES];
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
            dispatch_group_wait(submissions, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC));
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
        [self waitForExpectations:@[both] timeout:15];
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
        [self waitForExpectations:@[started] timeout:5];
    }
    [self waitForExpectations:expectations timeout:5];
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
        [self waitForExpectations:@[done] timeout:5];
        // let any late delivery show up
        XCTestExpectation *wait = [self expectationWithDescription:@"wait"];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.05 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ [wait fulfill]; });
        [self waitForExpectations:@[wait] timeout:2];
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
    [self waitForExpectations:@[started] timeout:5];
    NSDate *begin = [NSDate date];
    [self.manager cancelWithKey:key];
    [self waitForExpectations:@[cancelled] timeout:2];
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
    [self waitForExpectations:@[done] timeout:5];
    XCTAssertEqual(self.manager.taskCount, 0u);
    XCTAssertFalse([self.manager containsTaskWithKey:@"count-me"]);
}

@end

#if TARGET_OS_IOS

#pragma mark - Background task

/// Stands in for UIApplication, which a test bundle without a host app does not have.
@interface HJFakeApplication : NSObject
@property (atomic, copy) void (^onBegin)(void);
@property (atomic, copy) void (^onEnd)(void);
@property (atomic, copy) void (^expirationHandler)(void);
@property (atomic) NSInteger beginCount;
@property (atomic) NSInteger endCount;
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
        XCTAssertEqual(dispatch_semaphore_wait(next, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC)), 0);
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
    [self waitForExpectations:@[nextStarted, completed, ended] timeout:5 enforceOrder:YES];
    XCTAssertEqual(app.beginCount, 1);
}

- (void)testEndsWithoutCompletion {
    XCTestExpectation *ended = [self endedExpectation];
    HJHookTask *task = [self backgroundTask];
    task.onStart = ^(HJHookTask *runningTask) { runningTask.taskCompletion(nil, nil); };
    [self.manager runTask:task progress:nil completion:nil];
    [self waitForExpectations:@[ended] timeout:3];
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
    [self waitForExpectations:@[started] timeout:3];
    app.expirationHandler();
    XCTAssertEqual(app.endCount, 1, @"must end before the expiration handler returns");
    [self waitForExpectations:@[ended, cancelled] timeout:3];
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
    [self waitForExpectations:@[ended, cancelled, nextDone] timeout:5];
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
        [self waitForExpectations:@[ended, cancelled] timeout:5];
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
    long waitResult = dispatch_semaphore_wait(cleanupRequested, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC));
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
    [self waitForExpectations:@[cleanupDrained] timeout:3];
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
    [self waitForExpectations:@[started] timeout:3];
    HJHookTask *newer = [HJHookTask new];
    newer.taskKey = @"key";
    newer.onStart = ^(HJHookTask *runningTask) { runningTask.taskCompletion(nil, nil); };
    [self.manager runTask:newer progress:nil completion:nil];
    [self waitForExpectations:@[cancelled, ended] timeout:3 enforceOrder:YES];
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
        [self waitForExpectations:@[started] timeout:3];
        self.manager = nil;
    }
    [self waitForExpectations:@[cancelled, ended] timeout:3 enforceOrder:YES];
}

- (void)testNotBegunForTasksThatNeverStart {
    self.manager.maxConcurrentTaskCount = 1;
    XCTestExpectation *started = [self expectationWithDescription:@"first started"];
    HJHookTask *first = [HJHookTask new];
    first.onStart = ^(HJHookTask *runningTask) { [started fulfill]; };
    [self.manager runTask:first progress:nil completion:nil];
    [self waitForExpectations:@[started] timeout:3];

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
    [self waitForExpectations:@[cancelled] timeout:3];
    XCTAssertEqual(self.app.beginCount, 0);
    XCTAssertEqual(self.app.endCount, 0);
}

@end

#endif
