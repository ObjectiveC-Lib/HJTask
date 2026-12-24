//
//  DemoTask.h
//  HJTaskDemo
//

#import <HJTask/HJTask.h>

NS_ASSUME_NONNULL_BEGIN

/// A fake job of stepCount steps of 0.3 s. Used by the app and by its extensions.
@interface DemoTask : HJBaseTask
@property (nonatomic) NSInteger stepCount;  // default: 10
@end

NS_ASSUME_NONNULL_END
