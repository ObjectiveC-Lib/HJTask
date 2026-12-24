//
//  CustomExtensionHost.swift
//  HJTaskDemo
//

import ExtensionFoundation
import Foundation

@available(iOS 26.0, *)
extension AppExtensionPoint {
    /// The extension point of the app: "navy.HJTaskSwift.test", see HJTaskDemoCustom.
    @Definition static var test: AppExtensionPoint {
        Name("test")
        UserInterface(false)
        Scope(restriction: .application)
    }
}

/// Starts the custom extension and has it run what ExtensionTest has prepared.
@available(iOS 26.0, *)
enum CustomExtensionHost {
    /// Returns once the task runs. The request is over then: the app lets go of the extension.
    static func start() async throws {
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
