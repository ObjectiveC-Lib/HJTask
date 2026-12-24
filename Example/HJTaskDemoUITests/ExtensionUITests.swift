//
//  ExtensionUITests.swift
//  HJTaskDemoUITests
//
//  Goes through the "扩展测试" page: the system runs each extension, as when a user does it by hand.
//

import XCTest

final class ExtensionUITests: XCTestCase {
    private let app = XCUIApplication()
    private let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")

    override func setUp() {
        continueAfterFailure = false
        app.launch()
        app.buttons["扩展测试"].tap()
    }

    func testApp() {
        start("app.0")
        XCUIDevice.shared.press(.home)
        sleep(10)
        app.activate()
        waitForPass("app.0")
    }

    func testCustomExtension() {
        start("custom.0")
        waitForPass("custom.0")
    }

    func testActionExtension() {
        start("action.0")
        let action = app.descendants(matching: .any)["HJTask 扩展"].firstMatch
        for _ in 0..<20 where !(action.exists && action.isHittable) {
            if !allowNotifications() { app.swipeUp() }  // further down in the share sheet
            sleep(1)
        }
        action.tap()
        waitForPass("action.0")
    }

    func testWidget() {
        start("widget.0")
        let missing = app.alerts.firstMatch
        if missing.waitForExistence(timeout: 3) {
            missing.buttons.firstMatch.tap()
            addWidget()
            app.activate()
            start("widget.0")
        }
        waitForPass("widget.0")
    }

    func testNotificationExtension() {
        for _ in 0..<3 {
            start("notification.0")
            sleep(2)
            if allowNotifications() { sleep(2) }
            // The banner, by its place: it is not always among the elements of the system.
            springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.11)).press(forDuration: 1.5)
            sleep(3)  // The extension is loaded, and starts the task.
            app.activate()  // Closes the notification.
            if !result("notification.0").contains("等待启动") { break }
        }
        waitForPass("notification.0")
    }

    // MARK: - Steps

    private func row(_ name: String) -> XCUIElement {
        app.cells[name]
    }

    private func start(_ name: String) {
        for _ in 0..<5 where !(row(name).exists && row(name).isHittable) { app.swipeUp() }
        row(name).tap()
    }

    /// What the row says about the last run.
    private func result(_ name: String) -> String {
        row(name).staticTexts.allElementsBoundByIndex.map(\.label).joined(separator: " ")
    }

    private func waitForPass(_ name: String) {
        for _ in 0..<40 where !result(name).contains("通过") && !result(name).contains("失败") { sleep(1) }
        XCTAssertTrue(result(name).contains("通过"), result(name))
    }

    /// A button of the system, in English or in Chinese.
    private func systemButton(_ names: String...) -> XCUIElement {
        springboard.buttons.matching(NSPredicate(format: "label IN %@", names)).firstMatch
    }

    /// The app asks for the permission the first time only. Returns whether it did.
    private func allowNotifications() -> Bool {
        let allow = systemButton("Allow", "允许")
        guard allow.exists else { return false }
        allow.tap()
        return true
    }

    private func addWidget() {
        XCUIDevice.shared.press(.home)
        springboard.press(forDuration: 2)
        let edit = systemButton("Edit", "编辑")
        if edit.waitForExistence(timeout: 5) { edit.tap() }
        systemButton("Add Widget", "添加小组件").tap()
        let search = springboard.searchFields.firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 10), springboard.debugDescription)
        search.tap()
        search.typeText("HJTask")
        // In the gallery, not the icon on the Home Screen behind it.
        let result = springboard.descendants(matching: .any)
            .matching(NSPredicate(format: "elementType != %d AND label CONTAINS 'HJTask'", XCUIElement.ElementType.icon.rawValue))
            .firstMatch
        XCTAssertTrue(result.waitForExistence(timeout: 10), springboard.debugDescription)
        result.tap()
        let add = systemButton("Add Widget", " Add Widget", "添加小组件", " 添加小组件")
        XCTAssertTrue(add.waitForExistence(timeout: 10), springboard.debugDescription)
        add.tap()
        let done = systemButton("Done", "完成")
        if done.waitForExistence(timeout: 5) { done.tap() }
    }
}
