//
//  ExtensionLauncher.swift
//  HJTaskDemo
//
//  What an Objective-C app needs Swift for: ExtensionFoundation and WidgetKit have no Objective-C API.
//

import ExtensionFoundation
import Foundation
import WidgetKit

@available(iOS 26.0, *)
extension AppExtensionPoint {
    /// The extension point of the app: "navy.HJTaskDemo.test", see HJTaskDemoCustom.
    @Definition static var test: AppExtensionPoint {
        Name("test")
        UserInterface(false)
        Scope(restriction: .application)
    }
}

/// Starts the custom extension and has it run what ExtensionTest has prepared.
@available(iOS 26.0, *)
@objc final class CustomExtensionHost: NSObject {
    /// Returns once the task runs. The request is over then: the app lets go of the extension.
    @MainActor @objc static func start() async throws {
        let monitor = try await AppExtensionPoint.Monitor(appExtensionPoint: .test)
        for _ in 0..<50 where monitor.identities.isEmpty { try await Task.sleep(for: .milliseconds(100)) }
        guard let identity = monitor.identities.first else { throw CocoaError(.featureUnsupported) }
        let process = try await AppExtensionProcess(configuration: .init(appExtensionIdentity: identity))
        defer { process.invalidate() }
        let connection = try process.makeXPCConnection()
        connection.remoteObjectInterface = NSXPCInterface(with: CustomExtensionService.self)
        connection.resume()
        defer { connection.invalidate() }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            let service = connection.remoteObjectProxyWithErrorHandler { continuation.resume(throwing: $0) }
            (service as! any CustomExtensionService).runPreparedTest { continuation.resume() }
        }
    }
}

@available(iOS 17.0, *)
@objc final class WidgetReloader: NSObject {
    /// Has the system ask the widget for a new timeline. false: the widget is not on the Home Screen.
    @MainActor @objc static func reload() async -> Bool {
        let installed = await withCheckedContinuation { continuation in
            WidgetCenter.shared.getCurrentConfigurations { widgets in
                continuation.resume(returning: (try? widgets.get().isEmpty) == false)
            }
        }
        WidgetCenter.shared.reloadAllTimelines()
        return installed
    }
}
