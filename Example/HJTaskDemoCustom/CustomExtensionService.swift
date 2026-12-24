//
//  CustomExtensionService.swift
//  HJTaskDemoCustom
//
//  What the app asks its custom extension for, over XPC. Compiled into both.
//

import Foundation

@objc protocol CustomExtensionService {
    /// Replies soon after the task has been submitted. The task goes on after that.
    func runPreparedTest(reply: @escaping @Sendable () -> Void)
}
