//
//  DemoTask.m
//  HJTaskDemo
//

#import "DemoTask.h"

@implementation DemoTask {
    NSProgress *_currentProgress;
}

- (instancetype)init {
    if (self = [super init]) _stepCount = 10;
    return self;
}

- (void)startTask {
    HJTaskProgressHandler reportProgress = self.taskProgress;
    HJTaskCompletionHandler complete = self.taskCompletion;
    NSInteger stepCount = self.stepCount;
    NSProgress *progress = [NSProgress progressWithTotalUnitCount:stepCount];
    _currentProgress = progress;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        for (NSInteger step = 1; step <= stepCount; step++) {
            [NSThread sleepForTimeInterval:0.3];
            if (progress.cancelled) return;
            progress.completedUnitCount = step;
            if (reportProgress) reportProgress(progress);
        }
        if (complete) complete(@"OK", nil);
    });
}

- (void)cancelTask {
    // HJTaskManager reports the cancel itself: only stop the work here.
    [_currentProgress cancel];
}

@end
