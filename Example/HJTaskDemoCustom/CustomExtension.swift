//
//  CustomExtension.swift
//  HJTaskDemoCustom
//
//  An extension of an extension point that the app itself defines (ExtensionFoundation, iOS 26), started by the app.
//

import ExtensionFoundation
import Foundation

final class Service: NSObject, CustomExtensionService {
    func runPreparedTest(reply: @escaping @Sendable () -> Void) {
        ExtensionTest.runPrepared(forHost: .custom)
        // The app lets go of the extension after the reply. The system grants the background time a moment after
        // the task has been submitted, and suspends the process if the request is over before that.
        DispatchQueue.global().asyncAfter(deadline: .now() + 1, execute: reply)
    }
}

@main
struct CustomExtension: AppExtension {
    @AppExtensionPoint.Bind var extensionPoint: AppExtensionPoint {
        AppExtensionPoint.Identifier(host: "navy.HJTaskDemo", name: "test")
    }

    var configuration: some AppExtensionConfiguration {
        ConnectionHandler { connection in
            connection.exportedInterface = NSXPCInterface(with: CustomExtensionService.self)
            connection.exportedObject = Service()
            connection.resume()
            return true
        }
    }
}
