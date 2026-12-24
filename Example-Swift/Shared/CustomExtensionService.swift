//
//  CustomExtensionService.swift
//  HJTaskDemo
//
//  What the app asks its custom extension for, over XPC.
//

import Foundation

@objc nonisolated protocol CustomExtensionService {
    /// Replies soon after the task has been submitted. The task goes on after that.
    func runPreparedTest(reply: @escaping @Sendable () -> Void)
}
