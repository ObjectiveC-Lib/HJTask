//
//  ExamplePage.swift
//  HJTaskDemo
//
//  Shared UI of the examples: a short description, a row of actions, the tasks with their progress,
//  and a log of the callbacks.
//

import SwiftUI
import Observation
import HJTask

@MainActor @Observable
final class ExampleLog {
    struct Row: Identifiable {
        let id = UUID()
        let name: String
        var fraction: Double = 0
        var status = "排队中"
    }

    private(set) var rows: [Row] = []
    private(set) var lines: [String] = []

    func add(_ line: String) {
        lines.append("\(Self.time.string(from: Date()))  \(line)")
    }

    func clear() {
        rows.removeAll()
        lines.removeAll()
    }

    func track(_ name: String) {
        rows.append(Row(name: name))
    }

    func update(_ name: String, _ change: (inout Row) -> Void) {
        // the latest row of that name: a resubmitted task gets a new row
        guard let index = rows.lastIndex(where: { $0.name == name }) else { return }
        change(&rows[index])
    }

    /// Callable from any thread (DemoTask.onStart runs on a background queue).
    nonisolated func post(_ line: String) {
        Task { @MainActor in self.add(line) }
    }

    nonisolated func postStarted(_ name: String) {
        Task { @MainActor in
            self.update(name) { $0.status = "进行中" }
            self.add("\(name) 开始")
        }
    }

    private static let time: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        return formatter
    }()
}

/// Submits `task` to `manager` and shows its callbacks in `log`.
/// HJTaskManager calls progress and completion on the main queue.
@discardableResult
func submit(_ task: DemoTask, to manager: HJTaskManager, log: ExampleLog) -> String {
    let name = task.name
    log.track(name)
    task.onStart = { [log] name in log.postStarted(name) }
    // The callbacks are @Sendable; they run on the manager's callbackQueue, the main queue here.
    let key = manager.runTask(task, progress: { _, progress in
        guard let fraction = progress?.fractionCompleted else { return }
        MainActor.assumeIsolated {
            log.update(name) { $0.fraction = fraction }
        }
    }, completion: { _, stage, info, error in
        let status: String
        if stage == .cancelled {
            status = "已取消"
        } else if let error {
            status = "失败：\(error.localizedDescription)"
        } else {
            status = "完成：\(info ?? "")"
        }
        MainActor.assumeIsolated {
            log.update(name) { $0.status = status }
            log.add("\(name) \(status)")
        }
    })
    log.add("提交 \(name)，key = \(key.prefix(8))…")
    return key
}

struct ExampleAction: Identifiable {
    let id = UUID()
    let title: String
    var role: ButtonRole?
    let run: () -> Void
}

struct ExamplePage: View {
    let title: String
    let summary: String
    let actions: [ExampleAction]
    let log: ExampleLog

    var body: some View {
        List {
            Section {
                Text(summary).font(.callout).foregroundStyle(.secondary)
            }
            Section("操作") {
                ForEach(actions) { action in
                    Button(action.title, role: action.role, action: action.run)
                }
                Button("清空", role: .destructive) { log.clear() }
            }
            if !log.rows.isEmpty {
                Section("任务") {
                    ForEach(log.rows) { row in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(row.name).font(.headline)
                                Spacer()
                                Text(row.status).font(.caption).foregroundStyle(.secondary)
                            }
                            ProgressView(value: row.fraction)
                        }
                    }
                }
            }
            Section("回调日志") {
                ForEach(Array(log.lines.enumerated()), id: \.offset) { _, line in
                    Text(line).font(.system(.footnote, design: .monospaced))
                }
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
    }
}
