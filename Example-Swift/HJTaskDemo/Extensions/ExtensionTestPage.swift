//
//  ExtensionTestPage.swift
//  HJTaskDemo
//
//  Starts the scenarios of ExtensionTest in the app and in each extension, and shows their results.
//

import SwiftUI
import UserNotifications
import WidgetKit

struct ExtensionTestPage: View {
    @State private var message: String?
    @State private var showsShareSheet = false

    var body: some View {
        List {
            ForEach(ExtensionTest.Host.allCases, id: \.self) { host in
                Section {
                    ForEach(ExtensionTest.Scenario.allCases, id: \.self) { row($0, host) }
                } header: {
                    Text(host.title)
                } footer: {
                    Text(host.hint)
                }
            }
        }
        .navigationTitle("扩展测试")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showsShareSheet) { ShareSheet() }
        .alert(message ?? "", isPresented: Binding { message != nil } set: { _ in message = nil }) {}
    }

    private func row(_ scenario: ExtensionTest.Scenario, _ host: ExtensionTest.Host) -> some View {
        Button {
            Task { await start(scenario, in: host) }
        } label: {
            VStack(alignment: .leading) {
                Text(scenario == .finish ? "短任务：约 10 秒，应当完成" : "长任务：应当在时间耗尽时取消")
                // The extensions write their results in other processes.
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    let result = ExtensionTest.result(of: scenario, in: host)
                    Text(result)
                        .font(.caption)
                        .foregroundStyle(result.hasPrefix("通过") ? .green : result.hasPrefix("失败") ? .red : .secondary)
                }
            }
        }
        .accessibilityIdentifier("\(host.rawValue).\(scenario.rawValue)")  // for the UI tests
    }

    private func start(_ scenario: ExtensionTest.Scenario, in host: ExtensionTest.Host) async {
        // Before anything is prepared: the row would go on waiting for the start.
        if host == .custom, #unavailable(iOS 26.0) { return message = "自定义扩展需要 iOS 26" }
        guard ExtensionTest.prepare(scenario, for: host) else { return }  // the row says why
        switch host {
        case .app:
            ExtensionTest.runPrepared(for: .app)
        case .custom:
            guard #available(iOS 26.0, *) else { return }  // checked above
            do { try await CustomExtensionHost.start() } catch { message = error.localizedDescription }
        case .action:
            // Asked for here: the action extension reports its result with a notification, but cannot ask.
            _ = await allowsNotifications()
            showsShareSheet = true
        case .widget:
            if await !isWidgetInstalled() { message = "请先把 HJTask 小组件加到主屏幕" }
            WidgetCenter.shared.reloadAllTimelines()
        case .notification:
            guard await allowsNotifications() else { return message = "请在“设置”里允许 HJTaskDemo 发送通知" }
            let content = UNMutableNotificationContent()
            content.title = "HJTask"
            content.body = "长按这条通知，在通知内容扩展里运行任务"
            content.categoryIdentifier = "HJTASK_TEST"  // UNNotificationExtensionCategory of the extension
            // A new identifier each time: the system updates a delivered notification without showing it again.
            let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
            try? await UNUserNotificationCenter.current().add(request)
        }
    }

    private func allowsNotifications() async -> Bool {
        (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])) == true
    }

    private func isWidgetInstalled() async -> Bool {
        await withCheckedContinuation { continuation in
            WidgetCenter.shared.getCurrentConfigurations { widgets in
                continuation.resume(returning: (try? widgets.get().isEmpty) == false)
            }
        }
    }
}

private extension ExtensionTest.Host {
    var title: String {
        switch self {
        case .app: "App"
        case .custom: "自定义扩展"
        case .action: "操作扩展"
        case .widget: "小组件"
        case .notification: "通知内容扩展"
        }
    }

    var hint: String {
        switch self {
        case .app: "点一项后马上回到主屏幕，任务在后台继续运行。"
        case .custom: "App 直接启动，需要 iOS 26。"
        case .action: "在分享面板里选“HJTask Swift 扩展”。"
        case .widget: "先把 HJTask 小组件加到主屏幕。系统可能过一会儿才刷新它。"
        case .notification: "收到通知后长按展开，看到“任务已启动”就可以关掉。"
        }
    }
}

private struct ShareSheet: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: ["HJTask"], applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

/// Shows notifications while the app is in front: not shown without this.
final class NotificationPresenter: NSObject, UNUserNotificationCenterDelegate {
    static let shared = NotificationPresenter()

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        .banner
    }
}
