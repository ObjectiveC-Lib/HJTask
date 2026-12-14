# HJTask

基于 NSOperation 的任务管理：把实现了 `HJTaskProtocol` 的对象交给 `HJTaskManager` 执行，统一回调进度和结果，支持取消、后台执行和并发数限制。

## 集成

### CocoaPods

```ruby
pod 'HJTask'
```

### Swift Package Manager

在 Xcode 中选择 File → Add Package Dependencies，输入仓库地址：

```
https://github.com/ObjectiveC-Lib/HJTask.git
```

或者写进 `Package.swift`：

```swift
dependencies: [
    .package(url: "https://github.com/ObjectiveC-Lib/HJTask.git", from: "2.0.0")
],
targets: [
    .target(name: "YourApp", dependencies: [
        .product(name: "HJTask", package: "HJTask"),
    ])
]
```

使用（SPM 和 CocoaPods 写法相同）：

```swift
import HJTask              // Swift
```

```objc
#import <HJTask/HJTask.h>  // Objective-C
```

注意：

- 纯 Objective-C 库，SPM 和 CocoaPods 下都是模块 `HJTask`，也可以写 `@import HJTask;`。
- 支持 iOS 15+、macOS 12+、tvOS 15+、watchOS 8+（SPM 需要 Xcode 16+）。后台执行（`taskAllowBackground`）只在 iOS / tvOS 上生效。

## 使用

任务继承 `HJBaseTask`（或自己实现 `HJTaskProtocol`），重写 `startTask` / `cancelTask`，通过 `taskProgress` 报告进度，结束时调用一次 `taskCompletion`：

```objc
@interface DownloadTask : HJBaseTask
@end

@implementation DownloadTask
- (void)startTask {
    HJTaskProgressHandler reportProgress = self.taskProgress;
    HJTaskCompletionHandler complete = self.taskCompletion;
    // 把这两个 block 传给本次异步工作，用它们报告进度和结果。
}
- (void)cancelTask {
    // 停止工作即可，取消由 HJTaskManager 回调
}
@end
```

```objc
HJTaskManager *manager = [HJTaskManager new];
manager.maxConcurrentTaskCount = 2;                // <= 0 不限制，默认 0
manager.qualityOfService = NSQualityOfServiceUtility; // 默认 Utility，startTask / cancelTask 按这个 QoS 执行
manager.callbackQueue = dispatch_get_main_queue(); // 默认主队列

DownloadTask *task = [DownloadTask new];
task.taskKey = @"avatar";                         // 可选：同一个 key 的新任务会取消旧任务；不设置则自动生成
HJTaskKey key = [manager runTask:task
                        progress:^(HJTaskKey key, NSProgress *progress) {
    NSLog(@"%lld / %lld", progress.completedUnitCount, progress.totalUnitCount);
} completion:^(HJTaskKey key, HJTaskStage stage, id callbackInfo, NSError *error) {
    // stage 为 HJTaskStageCancelled 表示被取消（包括被同 key 的新任务替换），此时 error 为 HJTaskErrorCancelled
}];

[manager cancelWithKey:key];   // 取消这个 key 下的任务
[manager cancelTask:task];     // 只取消这个任务对象（已被同 key 的新任务替换时什么都不做）
[manager cancelAll];
```

Swift 里也可以直接 `await` 结果，来自 Objective-C 的 `runTask:completionHandler:`。任务被取消（`cancel(key:)`、`cancel(task:)`、`cancelAll()`、被同 key 替换）时抛出 `HJTaskError.cancelled`：

```swift
let info = try await manager.runTask(task)
```

需要让外层 Swift `Task` 的取消传到本次提交时，用 `HJTaskCancellationToken` 和 `withTaskCancellationHandler`：

```swift
extension HJTaskManager {
    func runCancellableTask<T: HJTaskProtocol & Sendable>(_ task: T) async throws -> (any Sendable)? {
        let token = HJTaskCancellationToken()
        return try await withTaskCancellationHandler {
            try await runTask(task, cancellationToken: token)
        } onCancel: {
            token.cancel()
        }
    }
}
```

说明：

- `completion` 对每个任务只回调一次。任务被取消时由 `HJTaskManager` 回调 `HJTaskStageCancelled`，任务之后再调用本次执行捕获的回调会被忽略；排队中被取消的任务不会收到 `cancelTask`。
- 任务结束后 `taskProgress` / `taskCompletion` 会被置为 nil，任务对象可以再次提交（包括在 completion 里提交）；还没结束就再次提交同一个任务对象（包括从多个线程、多个 Manager 同时提交），只有一次会运行，其余直接收到 `HJTaskStageRejected` 和 `HJTaskErrorBusy`。
- 同一个任务的 `startTask` / `cancelTask` 在后台串行调用。正在执行的调用返回后才释放任务和并发名额。异步任务应在 `startTask` 中保存本次的回调，后续工作始终调用保存的 block。
- `progress` 会合并：更新比回调队列处理得快时，只回调最新的一次；`completion` 总在最后一次 `progress` 之后。`callbackQueue` 是并发队列时也按串行回调；重复设置同一个队列不影响串行，换成别的队列后，之前和之后提交的任务的回调可能重叠。
- `HJTaskManager` 释放时会取消它的所有任务。
- 取消还没开始的任务（排队中）时立即回调 `HJTaskStageCancelled`，不用等并发名额。
- `taskCount` 是还没结束的任务数，`containsTaskWithKey:` 查询某个 key 的任务是否还没结束。任务在 completion 交给回调队列时结束：取消中的任务（`cancelTask` 还没返回）仍算在内，无论用哪种方式取消；被同 key 替换的旧任务不算。
- `taskAllowBackground` 为 YES 时，任务在 App 退到后台后会申请后台时间继续执行，时间耗尽时任务被取消。

### 从 1.x 升级

- `NSObject` 不再自动遵守 `HJTaskProtocol`：任务改为继承 `HJBaseTask`，或自己实现协议。
- `-executor:progress:completion:` 改名为 `-runTask:progress:completion:`，返回值不再为 nil；`cancelWithKey:` 的参数不能为 nil，`HJTaskKeyInvalid` 已删除。
- 任务调用的回调简化为 `taskProgress(progress)`、`taskCompletion(callbackInfo, error)`，不再传 key 和 stage。
- 任务的 `taskMaxConcurrentCount` 改为 `HJTaskManager.maxConcurrentTaskCount`。
- 取消的错误改为 `HJTaskErrorDomain` / `HJTaskErrorCancelled`（原来是 `NSURLErrorCancelled`）。
- `HJCreateTaskKey` 已删除：任何非空字符串都可以直接当 key，例如 `task.taskKey = @"avatar"`。
- 最低支持 iOS 15 / macOS 12 / tvOS 15 / watchOS 8。
- 任务结果 `callbackInfo` 在 Swift 里是 `(any Sendable)?`。

## 测试

```sh
swift test   # 在 macOS 上运行 Tests/HJTaskTests（Objective-C）和 Tests/HJTaskSwiftTests（Swift 调用）
```

## 示例工程

- `Example/`：Objective-C，通过 CocoaPods 集成（先 `pod install`，再打开 `HJTaskDemo.xcworkspace`）。演示继承 `HJBaseTask` 写任务、运行、进度和取消，见 `HJTaskDemo/ViewController.m`。
- `Example-Swift/`：SwiftUI，通过 Swift Package Manager 引用本仓库根目录的包，直接打开 `HJTaskDemo.xcodeproj` 即可。演示执行任务、取消、同一个 key 替换旧任务、并发数限制，任务的写法见 `Examples/DemoTask.swift`。

## License

MIT，见 [LICENSE](LICENSE)。
