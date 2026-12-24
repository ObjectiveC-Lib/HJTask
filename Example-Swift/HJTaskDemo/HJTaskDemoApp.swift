//
//  HJTaskDemoApp.swift
//  HJTaskDemo
//
//  HJTask used through Swift Package Manager (the package at the root of this repository).
//

import SwiftUI
import UserNotifications

@main
struct HJTaskDemoApp: App {
    init() {
        UNUserNotificationCenter.current().delegate = NotificationPresenter.shared
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}
