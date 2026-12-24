//
//  ExtensionTest.swift
//  HJTaskDemo
//
//  Runs a DemoTask with taskAllowBackground in the app or in one of its extensions, and shares the result
//  through the App Group. The folder Shared is compiled into the app and into each extension.
//

import Foundation
import HJTask

nonisolated enum ExtensionTest {
    /// Where the task runs. Also part of the keys in the App Group.
    enum Host: String, CaseIterable {
        case app, custom, action, widget, notification
    }

    enum Scenario: Int, CaseIterable {
        case finish  // about 10 s: has to finish although the request is over
        case expire  // 2 min: has to be cancelled when the background time is up
    }

    /// The same as in HJTaskDemo.entitlements.
    private static let appGroup = "group.navy.HJTaskSwift"

    /// Lives as long as the process: a manager cancels its tasks when it is released, and an extension
    /// releases its objects when the request is over.
    private static let manager: HJTaskManager = {
        let manager = HJTaskManager()
        // Not the main queue: a completion may wait, see ActionRequestHandler.
        manager.callbackQueue = DispatchQueue(label: "navy.HJTaskSwift.test.callback")
        return manager
    }()

    /// nil if the app is not signed for the App Group.
    private static var defaults: UserDefaults? {
        guard FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup) != nil else { return nil }
        return UserDefaults(suiteName: appGroup)
    }

    private static func preparedKey(_ host: Host) -> String { "prepared.\(host.rawValue)" }
    private static func resultKey(_ scenario: Scenario, _ host: Host) -> String { "result.\(host.rawValue).\(scenario.rawValue)" }

    /// App: the next run of `host` is this scenario. Replaces the last result. false without the App Group.
    @discardableResult
    static func prepare(_ scenario: Scenario, for host: Host) -> Bool {
        guard let defaults else { return false }
        defaults.set([String: Any](), forKey: resultKey(scenario, host))
        defaults.set(scenario.rawValue, forKey: preparedKey(host))
        return true
    }

    /// App or extension: runs the scenario that was prepared, once. Returns false if there is none.
    /// `completion` is called on a background queue. The background time lasts until it returns.
    @discardableResult
    static func runPrepared(for host: Host, completion: (@Sendable (_ result: String) -> Void)? = nil) -> Bool {
        guard let defaults, let prepared = defaults.object(forKey: preparedKey(host)) as? Int,
              let scenario = Scenario(rawValue: prepared) else { return false }
        defaults.removeObject(forKey: preparedKey(host))

        let key = resultKey(scenario, host)
        let id = UUID().uuidString
        let started = Date()
        defaults.set(["id": id, "started": started], forKey: key)

        let task = DemoTask(name: "扩展测试", steps: scenario == .finish ? 27 : 400, stepDuration: 0.3)
        // Without this, the system suspends the process soon after the request is over (or the app has gone to
        // the background), and the task with it. The system decides how much time it gives.
        task.taskAllowBackground = true
        manager.runTask(task, progress: nil) { _, stage, _, _ in
            // Started again in the meantime: the result belongs to the newer run.
            if let defaults = Self.defaults, defaults.dictionary(forKey: key)?["id"] as? String == id {
                defaults.set(["id": id, "started": started, "ended": Date(), "finished": stage == .finished], forKey: key)
            }
            completion?(result(of: scenario, in: host))
        }
        return true
    }

    /// What to show for the last run: waiting, running, or how it ended.
    static func result(of scenario: Scenario, in host: Host) -> String {
        guard let defaults else { return "没有 App Group 权限，请检查签名" }
        guard let run = defaults.dictionary(forKey: resultKey(scenario, host)) else { return "未运行" }
        guard let started = run["started"] as? Date else { return "等待启动" }
        guard let ended = run["ended"] as? Date else {
            let seconds = Date().timeIntervalSince(started)
            return seconds < 150 ? "进行中：\(Int(seconds)) 秒" : "失败：没有结果，进程已被系统结束"
        }
        let seconds = ended.timeIntervalSince(started).formatted(.number.precision(.fractionLength(1)))
        switch (scenario, run["finished"] as? Bool == true) {
        case (.finish, true): return "通过：\(seconds) 秒完成"
        case (.finish, false): return "失败：\(seconds) 秒时被取消"
        case (.expire, true): return "失败：运行了 \(seconds) 秒，时间没有耗尽"
        case (.expire, false): return "通过：\(seconds) 秒时间耗尽，任务已取消"
        }
    }
}
