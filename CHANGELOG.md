# Changelog

## 2.2.0

### 新增

- `taskAllowBackground` 在 App Extension 里生效：用 `performExpiringActivity` 申请时间，请求结束后任务可以继续运行；时间耗尽时任务被取消并回调。以前在扩展里不起作用。扩展里已把它设为 YES 的任务，升级后可能在时间耗尽时收到 `HJTaskStageCancelled`。
- 两个示例都加入自定义扩展（ExtensionFoundation，iOS 26）、操作扩展、小组件和通知内容扩展，演示在扩展里使用；“扩展测试”页面显示每个扩展里任务完成或到期取消的结果，并有 UI 测试。

### 变更

- watchOS 最低版本从 8 提高到 9，SwiftPM 和 CocoaPods 保持一致，解决 Xcode 27.3 校验 watchOS 8 目标失败的问题。
- 后台时间耗尽时，同一个 Manager 里还在排队、`taskAllowBackground` 为 YES 的任务不再接着启动。以前它们会占用被取消任务的名额，刚启动几秒就随进程挂起。现在 App 里等回到前台再启动；App Extension 里直接取消，回调 `HJTaskStageCancelled`。没有设置它的任务和之后才提交的任务不受影响。
- Swift：`runTask` 的任务参数标注为 `Sendable`。把没有遵守 `Sendable` 的任务交给它时，编译器现在会警告；以前 Swift 6 模式也不提示，提交后再修改任务会发生数据竞争。处理方法：给任务类加 `Sendable` 或 `@unchecked Sendable`（自己保证线程安全）。在 Swift 里继承 `HJTaskManager` 并重写 `runTask` 的，参数类型要改为 `any HJTaskProtocol & Sendable`，否则编译报错。运行时行为和 Objective-C 用法不变。

### 修复

- 后台时间耗尽时先登记取消，避免到期处理期间收到的正常完成回调覆盖取消结果。
- 筛选排队任务时暂停分配和确认并发名额，防止其他任务恰好完成时启动应等待前台或取消的任务。
- 多个任务同时到期时，每个 Manager 只处理一次当时的等待队列。App 回到前台后仍在运行的后台任务，与下一次到期前新申请的任务共用同一份到期记录，避免同一轮到期的后续回调暂停后来提交的任务。扩展里也不会误取消后来提交的任务。
- 扩展里系统的到期回调先于授权回调执行时，两次回调之间提交的任务不再被误取消：收到到期回调时就确定受影响的提交，确认曾获授权后才取消它们。系统拒绝授权时仍不取消任何任务。
- Objective-C 示例在深色模式下看不到任务状态的问题。

### 文档

- 写明扩展的后台时间是异步批准的：请求在批准之前结束，扩展会被挂起，任务停在中途。
- 写明后台时间在任务启动时申请、排队的任务不申请，`cancelTask` 要尽快返回，以及 Swift 任务在默认隔离为 `MainActor` 的工程里要加 `nonisolated`。

### 测试

- CI 在 Xcode 26 和 Xcode 27 上都运行全部测试。
- 两个压力测试检查调度队列时，改为限时等它清空，不再因电脑繁忙偶发失败。

## 2.1.0

### 新增

- `HJTaskErrorInvalidTask`（Swift `HJTaskError.invalidTask`）：Objective-C 调用方提交 nil 任务时，completion 收到 `HJTaskStageRejected` 和这个错误，返回的 key 为空字符串。以前 Debug 触发断言；关闭断言的 Release 不回调，还会一直占住一个并发名额。

### 修复

- 任务在 `startTask` 等方法里长时间持有 `@synchronized(self)` 时，再次提交同一任务会立即被拒绝，不再卡住调用线程：提交改用内部的锁，不再锁任务对象。
- `progress` 和 `completion` 最后在回调队列上释放。以前只被它们持有的对象（例如界面对象）偶尔会在后台线程释放。
- `runTask:completionHandler:` 的 `completionHandler` 为 nil 时不再触发断言或崩溃，任务照常运行。
- 取消共享的 `HJTaskCancellationToken` 时，整批任务先登记取消再投递取消通知。排队任务在启动前复查令牌，避免在批量取消期间抢到名额并执行。
- `cancelAll` 同样先登记整批取消再投递：已占到名额但还没通过启动检查的任务不再启动，运行中的任务不再在取消期间以 `HJTaskStageFinished` 结束。
- 降低并发上限后，若较早提交的任务已退回等待队列，正在运行的任务此时完成或被取消，后提交的任务不再抢先占用腾出的名额。
- 生成 key 或安装回调时，KVO 或自定义属性访问器同步重入提交同一任务会被拒绝，避免覆盖回调、长期占用并发名额。在其中同步等待会提交同一任务的其他线程仍会死锁，限制见 README。
- 管理器在加锁前保存 key 的字符串内容，避免在锁内调用自定义 NSString 子类的哈希或比较方法。
- 测试的等待时间放宽到 30 秒（大量提交的压力用例 120 秒），电脑或 CI 繁忙时不再偶发超时；tvOS 上也运行后台任务的测试。
- CI：pod 检查覆盖全部平台，并构建 Objective-C 示例，用 Xcode 27 构建 Swift 示例。
- 文档补充：`startTask` 不应阻塞、同 key 替换时两个任务会短暂重叠、`taskCompletion` 只由管理器设置、App Extension 里没有后台时间；CocoaPods 的安装写法改为指定 Git 地址。
- Swift 示例通过相对路径引用仓库根目录，改名或解压到带版本号的目录后也能构建。

## 2.0.0

不兼容 1.x，升级方法见 README 的“从 1.x 升级”。

### 新增

- `HJTaskCancellationToken`：取消与它关联的提交，包括取消之后才用它提交的任务；不影响同一任务对象或同 key 的其他提交。
- `runTask:progress:completion:cancellationToken:` 和 `runTask:cancellationToken:completionHandler:`（Swift `try await manager.runTask(task, cancellationToken: token)`）。

### 变更

- 任务应在 `startTask` 中先保存 `taskProgress` / `taskCompletion`，后续异步工作只调用保存的 block：每个 block 只属于当次提交，任务对象被复用后属性里是新提交的 block。
- `startTask` / `cancelTask` 返回后才释放任务对象和并发名额，即使任务在其中同步调用了 `taskCompletion`。
- `taskCount` / `containsTaskWithKey:`：任务在 completion 交给回调队列时才算结束。`cancelWithKey:`、`cancelTask:`、`cancelAll` 之后，取消中的任务（`cancelTask` 还没返回）仍计入，与用 `HJTaskCancellationToken` 取消一致；以前这三种方式会立即移除。
- 任务对象在任务结束时就释放，不再保留到 completion 执行完：completion 里用 weak 引用访问任务、别处又没有强引用时，可能得到 nil。需要时自己强引用任务，或通过 `callbackInfo` 传结果。

### 修复

- 任务已经调用 `taskCompletion` 后被取消时，不再调用 `cancelTask`（仍回调 `HJTaskStageCancelled`）。
- 请求取消后不再接收任务的进度。
- operation 的 `start` 被重复调用时不再重复执行任务。
- `taskAllowBackground` 的任务在 completion 执行完之后才结束后台任务，避免 App 在回调之前被挂起；后台时间到期时仍立即结束。
- 合并进度、任务结束时不再在锁内释放旧的 `NSProgress` 和进度 block：它们的 `dealloc` 再次报告进度或访问任务时进程会崩溃。
- 后台时间在申请返回前就到期（或任务在此期间被取消）时，立即结束后台任务，并且不再调用 `startTask`。
- 排队中被取消的任务立即释放任务对象、operation 和 key，不再等到有并发名额：等待名额的任务改由 Manager 自己按提交顺序排队，长任务期间反复提交和取消不再累积；回调队列繁忙时，已结束的任务也不再被等待执行的 completion 保留。
- 同 key 替换时，新任务启动后，旧任务不再可能以 `HJTaskStageFinished` 结束（包括连续多次替换）。
- 降低 `maxConcurrentTaskCount` 后，还没开始的任务不再按旧上限启动；已在运行的任务不受影响。调用 `startTask` 前会再确认一次名额，超出新上限的任务按提交顺序重新等待；恰好在确认之后才降低上限时，该任务仍会启动。
- 任务按最终确认名额（紧接着调用 `startTask`）时 Manager 的 `qualityOfService` 运行（`startTask`、`cancelTask` 和 completion），包括因降低并发上限而重新等待的任务；此前在占用名额到确认之间修改的 QoS 对它不生效。
- `qualityOfService` 设为 `NSQualityOfServiceDefault` 时，任务以 `QOS_CLASS_DEFAULT` 运行，确认名额前改为 Default 的任务也一样；多个线程同时设置后，读到的值与新任务实际使用的 QoS 一致（都是最后一次设置的值）。
- 头文件写明启动顺序：名额按提交顺序分配，并发运行的任务进入 `startTask` 的先后不保证，上限为 1 时严格按提交顺序运行。
- `cancelAll` 过程中腾出的并发名额不再启动即将被取消的排队任务。
- Swift 示例：“取消最早的一个”不再选中已经结束的任务。
- 后台任务统一在主线程结束，与到期回调串行：在其他线程结束时恰好到期，到期回调不再先于 UIKit 的 `endBackgroundTask:` 返回。
- 用已取消的 `HJTaskCancellationToken` 提交还在运行的任务对象时，回调 `HJTaskStageCancelled`（原来是 `HJTaskStageRejected`），与头文件一致；正在运行的提交不受影响。
- Objective-C 示例：连续运行时，旧任务的回调不再覆盖新任务的状态和进度。
- 重复设置同一个并发 `callbackQueue` 后，前后提交的任务的回调不再重叠。
- `cancelTask` 始终按 Manager 的 `qualityOfService` 执行，不再受调用取消的线程影响。
- 没有 taskKey 的任务提交时崩溃。
- Manager 释放后任务回调时野指针崩溃。
- 排队中被取消的任务永远不结束，占住并发数。
- 任务取消后不回调 taskCompletion 时，operation 永远不结束。
- completion 可能被多次回调。
- 同 key 的旧任务结束时删掉新任务的记录，之后 cancelWithKey 无效。
- completion 为 nil 时任务记录泄漏。
- 同一个任务对象被复用时，旧任务的取消把新任务取消掉。
- 在锁内调用任务和回调，可能死锁；sentinel 数据竞争。
- 后台任务过期时没有同步结束 background task。

### 改进

- 去掉全局常驻线程：每个任务在自己的串行队列上调用 startTask / cancelTask，按 Manager 的 QoS 执行。
- 进度回调合并，回调队列串行，completion 总在最后一次 progress 之后。
- Manager 释放时取消它的任务。
- 新增 `maxConcurrentTaskCount`、`qualityOfService`、`callbackQueue`。
- 新增 `runTask:completionHandler:`，Swift 中为 `try await manager.runTask(task)`；任务被取消时抛出 `HJTaskError.cancelled`。
- 新增 `cancelTask:`（Swift `cancel(task:)`）：按任务对象取消，不受 key 被替换影响。
- 新增 `HJBaseTask`、`HJTaskErrorDomain`（`HJTaskErrorCancelled`、`HJTaskErrorBusy`）。
- 最低支持 iOS 15 / macOS 12 / tvOS 15 / watchOS 8（与 Xcode 26 能构建和测试的范围一致）。
- 公开头文件移到 `HJTask/include/HJTask/`：SPM 和 CocoaPods 都可以 `#import <HJTask/HJTask.h>`。
- 去掉 `Core` subspec，直接 `pod 'HJTask'`。
- 去掉废弃 API：OSAtomicIncrement32、CC_MD5。
- 新增单元测试（`swift test`，Swift 测试按 Swift 6 语言模式编译）和 GitHub Actions CI。
- 新增 `HJTaskStageRejected`：任务对象还在运行时再次提交，completion 收到它和 `HJTaskErrorBusy`；检查与占用是原子的，并发提交同一个任务只会运行一次。
- 自动生成的 key 改为 UUID 字符串。
- Swift 并发标注：回调和 `HJTaskManager` 为 `Sendable`，任务结果 `callbackInfo` 在 Swift 里是 `(any Sendable)?`，`try await manager.runTask(task)` 可在 Swift 6 语言模式下使用。
- operation 的 `name` 为任务 key；新增 `taskCount`、`containsTaskWithKey:`。
- 取消排队中的任务立即回调，不用等并发名额。

### 删除

- `NSObject (HJTaskProtocol)` 分类、`-executor:progress:completion:`、`taskMaxConcurrentCount`、`HJTaskKeyInvalid`、`HJTaskSetter`。
- `HJCreateTaskKey`：任何非空字符串都可以直接当 key。
