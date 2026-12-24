//
//  HJTaskExpiringActivity.m
//  HJTask
//
//  Copyright © 2026 navy. All rights reserved.
//

#import "HJTaskExpiringActivity.h"

#if !TARGET_OS_OSX
#import <os/lock.h>
#import "HJTaskOperation.h"

/// One call of performExpiringActivity, shared by the activities that begin before it is over.
@interface HJTaskProcessActivity : NSObject {
@public
    dispatch_semaphore_t _over;                        // signaled once, when it is over
    BOOL _granted;                                     // guarded by HJActivityLock
    BOOL _expired;                                     // guarded by HJActivityLock
    uint64_t _lastSubmission;                          // set with _expired
    NSMutableSet<HJTaskExpiringActivity *> *_members;  // guarded by HJActivityLock
}
@end

@implementation HJTaskProcessActivity
@end

// Guards the current activity and its members. Never held while calling out or releasing a handler.
static os_unfair_lock HJActivityLock = OS_UNFAIR_LOCK_INIT;
static HJTaskProcessActivity *HJCurrentActivity;

@implementation HJTaskExpiringActivity {
    HJTaskExpirationHandler _handler;  // never changes
    // Set before -beginWithExpirationHandler: returns, then never changes. The block given to the system
    // keeps the activity, which keeps its members: weak, or a refused activity would stay for ever.
    __weak HJTaskProcessActivity *_activity;
}

+ (BOOL)isAppExtension {
    static BOOL result;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        result = [NSBundle.mainBundle.bundlePath hasSuffix:@".appex"];
    });
    return result;
}

+ (instancetype)beginWithExpirationHandler:(HJTaskExpirationHandler)handler {
    HJTaskExpiringActivity *member = [[self alloc] initWithHandler:handler];
    HJTaskProcessActivity *started = nil;
    os_unfair_lock_lock(&HJActivityLock);
    if (!HJCurrentActivity) {
        started = [HJTaskProcessActivity new];
        started->_over = dispatch_semaphore_create(0);
        started->_members = [NSMutableSet set];
        HJCurrentActivity = started;
    }
    [HJCurrentActivity->_members addObject:member];
    member->_activity = HJCurrentActivity;
    os_unfair_lock_unlock(&HJActivityLock);

    if (started) {
        // Called with NO on a queue of the system, and the time lasts until that call returns. Called
        // again with YES, on another thread, when the time is up; only with YES if there is none.
        [NSProcessInfo.processInfo performExpiringActivityWithReason:@"com.hj.task" usingBlock:^(BOOL expired) {
            if (expired) {
                [self expireActivity:started];
                return;
            }
            os_unfair_lock_lock(&HJActivityLock);
            started->_granted = YES;
            BOOL expiredAlready = started->_expired;
            os_unfair_lock_unlock(&HJActivityLock);
            if (expiredAlready) {
                // The call with YES overtook this one: it was no refusal.
                [self callHandlersOfActivity:started];
                return;
            }
            dispatch_semaphore_wait(started->_over, DISPATCH_TIME_FOREVER);
        }];
    }
    return member;
}

+ (void)expireActivity:(HJTaskProcessActivity *)activity {
    os_unfair_lock_lock(&HJActivityLock);
    if (activity != HJCurrentActivity) {  // over already
        os_unfair_lock_unlock(&HJActivityLock);
        return;
    }
    HJCurrentActivity = nil;  // whoever begins from now on asks for time again
    activity->_expired = YES;
    activity->_lastSubmission = HJTaskLastSubmissionNumber();
    BOOL granted = activity->_granted;
    os_unfair_lock_unlock(&HJActivityLock);

    // Not granted: refused, unless the call with NO is still on its way.
    if (granted) [self callHandlersOfActivity:activity];
    dispatch_semaphore_signal(activity->_over);
}

+ (void)callHandlersOfActivity:(HJTaskProcessActivity *)activity {
    os_unfair_lock_lock(&HJActivityLock);
    NSSet<HJTaskExpiringActivity *> *members = activity->_members;
    activity->_members = nil;
    uint64_t lastSubmission = activity->_lastSubmission;
    os_unfair_lock_unlock(&HJActivityLock);
    // This set belongs to one system expiration, including when the grant arrived late.
    NSHashTable *managers = [NSHashTable hashTableWithOptions:NSPointerFunctionsObjectPointerPersonality];
    NSMutableArray<dispatch_block_t> *deliveries = [NSMutableArray arrayWithCapacity:members.count];
    for (HJTaskExpiringActivity *member in members) {
        dispatch_block_t deliver = member->_handler(managers, lastSubmission);
        if (deliver) [deliveries addObject:deliver];
    }
    for (dispatch_block_t deliver in deliveries) deliver();
}

- (instancetype)initWithHandler:(HJTaskExpirationHandler)handler {
    if (self = [super init]) _handler = [handler copy];
    return self;
}

- (void)end {
    HJTaskProcessActivity *over = nil;
    HJTaskProcessActivity *activity = _activity;  // loaded and released without the lock
    if (!activity) return;
    os_unfair_lock_lock(&HJActivityLock);
    if ([activity->_members containsObject:self]) {
        [activity->_members removeObject:self];  // the caller still holds it: releases no handler here
        if (activity->_members.count == 0 && activity == HJCurrentActivity) {
            over = activity;
            HJCurrentActivity = nil;
        }
    }
    os_unfair_lock_unlock(&HJActivityLock);
    if (over) dispatch_semaphore_signal(over->_over);
}

@end

#endif
