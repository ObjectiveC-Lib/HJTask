//
//  ContentView.swift
//  HJTaskDemo
//

import SwiftUI

/// Examples of HJTask, one page per feature. Every page has its own HJTaskManager.
struct ContentView: View {
    var body: some View {
        NavigationStack {
            List {
                Section("HJTaskManager") {
                    NavigationLink("执行任务：进度与结果") { BasicExample() }
                    NavigationLink("取消任务：cancelWithKey / cancelAll") { CancelExample() }
                    NavigationLink("同一个 key 再次提交：替换旧任务") { ReplaceExample() }
                    NavigationLink("并发数限制：maxConcurrentTaskCount") { ConcurrencyExample() }
                }
            }
            .navigationTitle("HJTask 示例")
        }
    }
}

#Preview {
    ContentView()
}
