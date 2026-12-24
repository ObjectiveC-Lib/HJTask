//
//  TaskWidget.swift
//  HJTaskDemoWidget
//
//  Runs a task that goes on after the timeline has been delivered. WidgetKit has no Objective-C API.
//

import SwiftUI
import WidgetKit

struct TaskEntry: TimelineEntry {
    let date: Date
    let started: Bool
}

struct TaskProvider: TimelineProvider {
    func placeholder(in context: Context) -> TaskEntry { TaskEntry(date: .now, started: false) }

    func getSnapshot(in context: Context, completion: @escaping (TaskEntry) -> Void) {
        completion(placeholder(in: context))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<TaskEntry>) -> Void) {
        // The system asks for a timeline at other times too: then nothing has been prepared.
        let started = ExtensionTest.runPrepared(forHost: .widget)
        let timeline = Timeline(entries: [TaskEntry(date: .now, started: started)], policy: .never)
        guard started else { return completion(timeline) }
        // The request is over after the completion. The task goes on. Not at once: the system grants the background
        // time a moment after the task has been submitted, and suspends the process if the request is over before that.
        DispatchQueue.global().asyncAfter(deadline: .now() + 1) { completion(timeline) }
    }
}

@main
struct TaskWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "task", provider: TaskProvider()) { entry in
            VStack(spacing: 4) {
                Text("HJTask").font(.headline)
                Text(entry.started ? "任务已启动" : "等待测试").font(.caption)
                Text(entry.date, style: .time).font(.caption2).foregroundStyle(.secondary)
            }
            .containerBackground(.background, for: .widget)
        }
        .configurationDisplayName("HJTask")
        .description("在小组件里运行 HJTask 任务。")
        .supportedFamilies([.systemSmall])
    }
}
