//
//  TaskExamples.swift
//  HJTaskDemo
//
//  HJTaskManager: run, cancel, resubmit with the same key, limit concurrency.
//

import SwiftUI
import HJTask

// MARK: - Run

struct BasicExample: View {
    @State private var log = ExampleLog()
    @State private var manager = HJTaskManager()
    @State private var count = 0

    var body: some View {
        ExamplePage(
            title: "执行任务",
            summary: "把继承 HJBaseTask、实现了 startTask / cancelTask 的任务交给 HJTaskManager.runTask(_:progress:completion:)。任务通过 taskProgress 报告进度，结束时调用一次 taskCompletion；管理器在主线程回调 progress 和 completion，也可以 try await manager.runTask(task) 直接拿结果。",
            actions: [
                ExampleAction(title: "执行一个任务") {
                    count += 1
                    submit(DemoTask(name: "任务 \(count)"), to: manager, log: log)
                },
                ExampleAction(title: "执行一个会失败的任务") {
                    count += 1
                    submit(DemoTask(name: "任务 \(count)", shouldFail: true), to: manager, log: log)
                },
            ],
            log: log
        )
    }
}

// MARK: - Cancel

struct CancelExample: View {
    @State private var log = ExampleLog()
    @State private var manager = HJTaskManager()
    @State private var keys: [String] = []
    @State private var count = 0

    var body: some View {
        ExamplePage(
            title: "取消任务",
            summary: "runTask 返回任务的 key。cancelWithKey 取消一个，cancelAll 取消这个管理器的全部任务；已开始的任务会收到 cancelTask，completion 收到 HJTaskStage.cancelled。",
            actions: [
                ExampleAction(title: "启动 3 个任务（每个约 4 秒）") {
                    for _ in 0..<3 {
                        count += 1
                        keys.append(submit(DemoTask(name: "任务 \(count)", steps: 10), to: manager, log: log))
                    }
                },
                ExampleAction(title: "cancelWithKey：取消最早的一个") {
                    // The keys of the tasks that ended by themselves are still in the list.
                    keys.removeAll { !manager.containsTask(key: $0) }
                    guard !keys.isEmpty else { return log.add("没有可取消的任务") }
                    let key = keys.removeFirst()
                    log.add("cancelWithKey \(key.prefix(8))…")
                    manager.cancel(key: key)
                },
                ExampleAction(title: "cancelAll", role: .destructive) {
                    log.add("cancelAll")
                    manager.cancelAll()
                    keys.removeAll()
                },
            ],
            log: log
        )
    }
}

// MARK: - Same key

struct ReplaceExample: View {
    @State private var log = ExampleLog()
    @State private var manager = HJTaskManager()
    @State private var count = 0

    var body: some View {
        ExamplePage(
            title: "同一个 key",
            summary: "任务的 key 直接用标识字符串（这里是 \"avatar\"）。用同一个 key 再提交时，管理器会先取消还没结束的旧任务（旧任务的 completion 收到 cancelled），只保留新的。适合“同一个资源只下载一次”“搜索框只保留最后一次请求”这类场景。",
            actions: [
                ExampleAction(title: "提交 key = \"avatar\" 的任务") {
                    count += 1
                    submit(DemoTask(name: "avatar 第 \(count) 次", identifier: "avatar", steps: 8), to: manager, log: log)
                },
            ],
            log: log
        )
    }
}

// MARK: - Concurrency

struct ConcurrencyExample: View {
    @State private var log = ExampleLog()
    @State private var manager = HJTaskManager()
    @State private var count = 0

    var body: some View {
        ExamplePage(
            title: "并发数限制",
            summary: "HJTaskManager.maxConcurrentTaskCount 设置管理器的最大并发数（<= 0 不限制）。这里一次提交 5 个任务、并发数为 2：两个任务同时进行，其余排队，有任务结束才开始下一个。",
            actions: [
                ExampleAction(title: "提交 5 个任务，并发数 2") {
                    submitBatch(limit: 2)
                },
                ExampleAction(title: "提交 5 个任务，不限并发") {
                    submitBatch(limit: 0)
                },
                ExampleAction(title: "cancelAll", role: .destructive) {
                    log.add("cancelAll")
                    manager.cancelAll()
                },
            ],
            log: log
        )
    }

    private func submitBatch(limit: Int) {
        manager.maxConcurrentTaskCount = limit
        for _ in 0..<5 {
            count += 1
            let task = DemoTask(name: "任务 \(count)", steps: 5, stepDuration: 0.3)
            submit(task, to: manager, log: log)
        }
    }
}
