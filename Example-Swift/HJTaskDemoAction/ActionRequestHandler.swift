//
//  ActionRequestHandler.swift
//  HJTaskDemoAction
//
//  An action extension without UI, in the share sheet of any app that shares text. The task goes on after
//  the request is over.
//

import Foundation
import UserNotifications

/// The principal class, see NSExtension in Info.plist.
@objc(ActionRequestHandler)
final class ActionRequestHandler: NSObject, NSExtensionRequestHandling {
    func beginRequest(with context: NSExtensionContext) {
        // Opened from another app, nothing has been prepared.
        if !runTest() {
            ExtensionTest.prepare(.finish, for: .action)
            _ = runTest()
        }
        // The task goes on after this. The system decides how much time it gives: when it is up, the task is cancelled.
        // Not at once: the time is granted a moment after the task has been submitted, and the process can be
        // suspended if the request is over before that.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { context.completeRequest(returningItems: []) }
    }

    private func runTest() -> Bool {
        ExtensionTest.runPrepared(for: .action) { Self.notify($0) }
    }

    /// Returns once the system has the notification: the background time ends when the completion of the
    /// task returns, and the extension can be suspended right after.
    private static func notify(_ text: String) {
        let content = UNMutableNotificationContent()
        content.title = "HJTask Swift 扩展"
        content.body = text
        let added = DispatchSemaphore(value: 0)
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)) { error in
            if let error { NSLog("HJTask: no notification: \(error)") }
            added.signal()
        }
        _ = added.wait(timeout: .now() + 3)
    }
}
