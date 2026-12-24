//
//  DemoTask.swift
//  HJTaskDemo
//
//  A task for HJTaskManager, written in Swift.
//
//  A task subclasses HJBaseTask (or implements HJTaskProtocol), overrides startTask / cancelTask,
//  reports progress through taskProgress and calls taskCompletion once when it ends. A cancel is
//  reported by HJTaskManager itself, so a cancelled task does not have to call taskCompletion.
//
import Foundation
import HJTask

/// A fake job of `steps` steps of `stepDuration` seconds, reporting progress after each step.
/// HJTaskManager calls startTask / cancelTask on a background queue, so the class is not main-actor isolated.
nonisolated final class DemoTask: HJBaseTask, @unchecked Sendable {
    let name: String
    private let steps: Int
    private let stepDuration: TimeInterval
    private let shouldFail: Bool
    /// Called on a background queue when the manager starts the task (used to show queueing).
    var onStart: (@Sendable (String) -> Void)?

    private var currentProgress: Progress?

    /// - Parameter identifier: tasks with the same identifier get the same key (see ReplaceExample).
    init(name: String, identifier: String? = nil, steps: Int = 5, stepDuration: TimeInterval = 0.4, shouldFail: Bool = false) {
        self.name = name
        self.steps = steps
        self.stepDuration = stepDuration
        self.shouldFail = shouldFail
        super.init()
        // Tasks with the same key replace each other; without one, HJTaskManager makes a unique key.
        if let identifier { taskKey = identifier }
    }

    override func startTask() {
        let reportProgress = taskProgress
        let complete = taskCompletion
        let progress = Progress(totalUnitCount: Int64(steps))
        currentProgress = progress
        onStart?(name)
        DispatchQueue.global(qos: .utility).async {
            self.run(progress: progress, reportProgress: reportProgress, complete: complete)
        }
    }

    override func cancelTask() {
        currentProgress?.cancel()
    }

    private func run(
        progress: Progress,
        reportProgress: HJTaskProgressHandler?,
        complete: HJTaskCompletionHandler?
    ) {
        for step in 1...steps {
            Thread.sleep(forTimeInterval: stepDuration)
            if progress.isCancelled { return }
            progress.completedUnitCount = Int64(step)
            reportProgress?(progress)
        }
        if shouldFail {
            let error = NSError(domain: "HJTaskDemo", code: 1, userInfo: [NSLocalizedDescriptionKey: "模拟的失败"])
            complete?(nil, error)
        } else {
            complete?("\(name) 的结果", nil)
        }
    }
}
