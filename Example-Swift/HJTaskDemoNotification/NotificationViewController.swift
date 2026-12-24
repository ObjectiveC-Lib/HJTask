//
//  NotificationViewController.swift
//  HJTaskDemoNotification
//
//  Shown when a notification of the category HJTASK_TEST is expanded. The task goes on after it is closed.
//

import UIKit
import UserNotifications
import UserNotificationsUI

/// The principal class, see NSExtension in Info.plist.
@objc(NotificationViewController)
final class NotificationViewController: UIViewController, UNNotificationContentExtension {
    private let label = UILabel()

    override func viewDidLoad() {
        super.viewDidLoad()
        label.textAlignment = .center
        label.frame = view.bounds
        label.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(label)
    }

    func didReceive(_ notification: UNNotification) {
        let started = ExtensionTest.runPrepared(for: .notification) { [weak label] result in
            DispatchQueue.main.async { label?.text = result }  // if it is still open
        }
        label.text = started ? "任务已启动" : "请在 App 的“扩展测试”里开始"
    }
}
