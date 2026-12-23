//
//  HJTaskSwiftTests.swift
//  HJTaskSwiftTests
//

import XCTest
import HJTask

/// Finishes `duration` seconds after startTask with `result`, unless cancelled.
final class SwiftTestTask: HJBaseTask, @unchecked Sendable {
    private let lock = NSLock()
    private var _startCount = 0
    private var _cancelCount = 0
    private var _cancelled = false
    private var _onStart: (() -> Void)?

    let duration: TimeInterval
    let result: String

    init(duration: TimeInterval = 0.05, result: String = "done", key: String? = nil) {
        self.duration = duration
        self.result = result
        super.init()
        taskKey = key
    }

    var startCount: Int { lock.withLock { _startCount } }
    var cancelCount: Int { lock.withLock { _cancelCount } }
    var onStart: (() -> Void)? {
        get { lock.withLock { _onStart } }
        set { lock.withLock { _onStart = newValue } }
    }

    override func startTask() {
        let onStart = lock.withLock { () -> (() -> Void)? in
            _startCount += 1
            _cancelled = false
            return _onStart
        }
        let complete = taskCompletion
        onStart?()
        DispatchQueue.global().asyncAfter(deadline: .now() + duration) {
            let cancelled = self.lock.withLock { self._cancelled }
            if cancelled { return }
            complete?(self.result, nil)
        }
    }

    override func cancelTask() {
        lock.withLock {
            _cancelCount += 1
            _cancelled = true
        }
    }
}

private func isCancelledError(_ error: Error) -> Bool {
    let nsError = error as NSError
    return nsError.domain == HJTaskErrorDomain && nsError.code == HJTaskError.cancelled.rawValue
}

final class HJTaskSwiftTests: XCTestCase {
    var manager: HJTaskManager!

    override func setUp() {
        super.setUp()
        manager = HJTaskManager()
    }

    override func tearDown() {
        manager.cancelAll()
        manager = nil
        super.tearDown()
    }

    func testAwaitReturnsResult() async throws {
        let info = try await manager.runTask(SwiftTestTask(result: "hello"))
        XCTAssertEqual(info as? String, "hello")
    }

    func testAwaitThrowsWhenCancelledByKey() async {
        let task = SwiftTestTask(duration: 5, key: "cancel-me")
        let started = expectation(description: "started")
        task.onStart = { started.fulfill() }
        let manager = self.manager!
        let run = Task { try await manager.runTask(task) }
        await fulfillment(of: [started], timeout: 30)
        manager.cancel(key: "cancel-me")
        do {
            _ = try await run.value
            XCTFail("expected a cancel error")
        } catch {
            XCTAssertTrue(isCancelledError(error), "\(error)")
            XCTAssertEqual((error as? HJTaskError)?.code, .cancelled)
        }
        XCTAssertEqual(task.cancelCount, 1)
    }

    func testCancelTaskByObject() async {
        let task = SwiftTestTask(duration: 5)
        let started = expectation(description: "started")
        task.onStart = { started.fulfill() }
        let manager = self.manager!
        let run = Task { try await manager.runTask(task) }
        await fulfillment(of: [started], timeout: 30)
        manager.cancel(task: task)
        do {
            _ = try await run.value
            XCTFail("expected a cancel error")
        } catch {
            XCTAssertTrue(isCancelledError(error), "\(error)")
        }
    }

    func testBusyTaskThrows() async throws {
        let task = SwiftTestTask(duration: 0.5)
        let started = expectation(description: "started")
        task.onStart = { started.fulfill() }
        let manager = self.manager!
        let first = Task { try await manager.runTask(task) }
        await fulfillment(of: [started], timeout: 30)
        do {
            _ = try await manager.runTask(task)
            XCTFail("expected a busy error")
        } catch {
            XCTAssertEqual((error as? HJTaskError)?.code, .busy, "\(error)")
        }
        let info = try await first.value
        XCTAssertEqual(info as? String, "done")
    }

    func testCancelledTokenDoesNotReplaceExistingTask() async throws {
        let manager = self.manager!
        let existing = SwiftTestTask(duration: 0.3, result: "existing", key: "shared")
        let started = expectation(description: "existing submission started")
        existing.onStart = { started.fulfill() }
        let first = Task { try await manager.runTask(existing) }
        await fulfillment(of: [started], timeout: 30)

        let token = HJTaskCancellationToken()
        token.cancel()
        let replacement = SwiftTestTask(key: "shared")
        do {
            _ = try await manager.runTask(replacement, cancellationToken: token)
            XCTFail("expected a cancel error")
        } catch {
            XCTAssertTrue(isCancelledError(error), "\(error)")
        }
        XCTAssertEqual(replacement.startCount, 0)
        let result = try await first.value
        XCTAssertEqual(result as? String, "existing")
    }

    func testCancelledTokenWithBusyTaskThrowsCancelled() async throws {
        let manager = self.manager!
        let task = SwiftTestTask(duration: 0.3)
        let started = expectation(description: "existing submission started")
        task.onStart = { started.fulfill() }
        let first = Task { try await manager.runTask(task) }
        await fulfillment(of: [started], timeout: 30)

        let token = HJTaskCancellationToken()
        token.cancel()
        do {
            _ = try await manager.runTask(task, cancellationToken: token)
            XCTFail("expected a cancel error")
        } catch {
            XCTAssertTrue(isCancelledError(error), "\(error)")
        }
        let result = try await first.value
        XCTAssertEqual(result as? String, "done")
        XCTAssertEqual(task.cancelCount, 0)
    }

    func testCancellingRejectedSubmissionLeavesExistingTaskRunning() async throws {
        let manager = self.manager!
        let task = SwiftTestTask(duration: 0.3)
        let started = expectation(description: "existing submission started")
        task.onStart = { started.fulfill() }
        let first = Task { try await manager.runTask(task) }
        await fulfillment(of: [started], timeout: 30)

        let token = HJTaskCancellationToken()
        do {
            _ = try await manager.runTask(task, cancellationToken: token)
            XCTFail("expected a busy error")
        } catch {
            XCTAssertEqual((error as? HJTaskError)?.code, .busy)
        }
        token.cancel()
        let result = try await first.value
        XCTAssertEqual(result as? String, "done")
        XCTAssertEqual(task.cancelCount, 0)
    }

    /// The README's way to cancel the task with the Swift Task.
    func testCancellableWrapperFromReadme() async {
        let task = SwiftTestTask(duration: 5)
        let started = expectation(description: "started")
        task.onStart = { started.fulfill() }
        let manager = self.manager!
        let run = Task { try await manager.runCancellableTask(task) }
        await fulfillment(of: [started], timeout: 30)
        run.cancel()
        do {
            _ = try await run.value
            XCTFail("expected a cancel error")
        } catch {
            XCTAssertTrue(isCancelledError(error), "\(error)")
        }
        XCTAssertEqual(task.cancelCount, 1)
    }
}

// Same as in README.md.
extension HJTaskManager {
    func runCancellableTask<T: HJTaskProtocol & Sendable>(_ task: T) async throws -> (any Sendable)? {
        let token = HJTaskCancellationToken()
        return try await withTaskCancellationHandler {
            try await runTask(task, cancellationToken: token)
        } onCancel: {
            token.cancel()
        }
    }
}
