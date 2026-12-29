import XCTest
@testable import AlasCore

private final class ManualClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(_ start: Date = Date(timeIntervalSince1970: 1_000_000)) {
        self.current = start
    }

    func now() -> Date {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    func advance(_ seconds: TimeInterval) {
        lock.lock()
        current = current.addingTimeInterval(seconds)
        lock.unlock()
    }
}

final class OperationGateTests: XCTestCase {
    func testExclusiveBeginAndStaleEndDoesNotReleaseNewHandle() async throws {
        let gate = OperationGate()
        let first = try await gate.tryBegin(.sync, timeout: 10)
        XCTAssertEqual(first.kind, .sync)
        assertEqual(await gate.activeOperation(), .sync)

        do {
            _ = try await gate.tryBegin(.startBridge, timeout: 10)
            XCTFail("expected busy")
        } catch let error as OperationGate.GateError {
            XCTAssertEqual(error, .busy(active: .sync))
        }

        await gate.end(first)
        assertNil(await gate.activeOperation())

        let second = try await gate.tryBegin(.uvSync, timeout: 10)
        assertEqual(await gate.activeOperation(), .uvSync)
        // Ending a handle that is no longer active must not clear the new one.
        await gate.end(first)
        assertEqual(await gate.activeOperation(), .uvSync)
        await gate.end(second)
        assertNil(await gate.activeOperation())
    }

    func testRunRejectsConcurrentCallerAndReleasesGate() async throws {
        let gate = OperationGate()
        let task = Task { () -> Int in
            try await gate.run(.sync, timeout: 5) {
                try await Task.sleep(nanoseconds: 300_000_000)
                return 42
            }
        }
        let becameActive = await waitUntil(timeout: 2) { await gate.activeOperation() == .sync }
        XCTAssertTrue(becameActive)

        do {
            _ = try await gate.run(.startBridge, timeout: 1) { 0 }
            XCTFail("expected busy")
        } catch let error as OperationGate.GateError {
            XCTAssertEqual(error, .busy(active: .sync))
        } catch {
            XCTFail("unexpected error: \(error)")
        }

        let value = try await task.value
        XCTAssertEqual(value, 42)
        assertNil(await gate.activeOperation())

        // Gate is reusable afterwards.
        let next = try await gate.run(.uvSync, timeout: 1) { 7 }
        XCTAssertEqual(next, 7)
        assertNil(await gate.activeOperation())
    }

    func testDeadlineExceededCancelsBodyAndReleasesGate() async throws {
        let gate = OperationGate()
        let started = Date()
        do {
            _ = try await gate.run(.sync, timeout: 0.15) {
                try await Task.sleep(nanoseconds: 5_000_000_000)
                return 1
            }
            XCTFail("expected deadlineExceeded")
        } catch let error as OperationGate.GateError {
            XCTAssertEqual(error, .deadlineExceeded(operation: .sync, seconds: 0.15))
        } catch {
            XCTFail("unexpected error: \(error)")
        }
        let elapsed = Date().timeIntervalSince(started)
        XCTAssertGreaterThanOrEqual(elapsed, 0.10)
        XCTAssertLessThan(elapsed, 2.0, "deadline must abort the body promptly")
        assertNil(await gate.activeOperation())

        let next = try await gate.run(.sync, timeout: 1) { "ok" }
        XCTAssertEqual(next, "ok")
        assertNil(await gate.activeOperation())
    }

    func testDeadlinePropagatesTimeoutValueAndKind() async throws {
        let gate = OperationGate()
        do {
            _ = try await gate.run(.uvSync, timeout: 0.05) {
                try await Task.sleep(nanoseconds: 2_000_000_000)
                return 0
            }
            XCTFail("expected deadlineExceeded")
        } catch let error as OperationGate.GateError {
            XCTAssertEqual(error, .deadlineExceeded(operation: .uvSync, seconds: 0.05))
        }
        assertNil(await gate.activeOperation())
    }

    func testCallerCancellationReleasesGate() async throws {
        let gate = OperationGate()
        let task = Task { () -> Int in
            try await gate.run(.sync, timeout: 10) {
                try await Task.sleep(nanoseconds: 5_000_000_000)
                return 1
            }
        }
        let becameActive = await waitUntil(timeout: 2) { await gate.activeOperation() == .sync }
        XCTAssertTrue(becameActive)

        task.cancel()
        do {
            _ = try await task.value
            XCTFail("expected cancellation")
        } catch let error as OperationGate.GateError {
            XCTAssertEqual(error, .cancelled(operation: .sync))
        } catch is CancellationError {
            // Acceptable alternative shape; gate must still be released.
        }
        let released = await waitUntil(timeout: 2) { await gate.activeOperation() == nil }
        XCTAssertTrue(released)
        let next = try await gate.run(.startBridge, timeout: 1) { true }
        XCTAssertTrue(next)
    }

    func testBodyErrorPropagatesAndReleasesGate() async throws {
        struct TestError: Error, Equatable {}
        let gate = OperationGate()
        do {
            _ = try await gate.run(.sync, timeout: 5) { () -> Int in
                throw TestError()
            }
            XCTFail("expected body error")
        } catch let error as TestError {
            XCTAssertEqual(error, TestError())
        }
        assertNil(await gate.activeOperation())
        let next = try await gate.run(.sync, timeout: 1) { 1 }
        XCTAssertEqual(next, 1)
    }

    func testExpiredHandleIsReclaimedWithInjectableClock() async throws {
        let clock = ManualClock()
        let gate = OperationGate(now: { clock.now() })

        let first = try await gate.tryBegin(.sync, timeout: 5)
        assertFalse(await gate.isExpired(first))
        assertEqual(await gate.remainingTime(for: first), 5, accuracy: 0.0001)
        assertEqual(await gate.activeOperation(), .sync)

        clock.advance(3)
        assertEqual(await gate.remainingTime(for: first), 2, accuracy: 0.0001)
        do {
            _ = try await gate.tryBegin(.startBridge, timeout: 5)
            XCTFail("expected busy before expiry")
        } catch let error as OperationGate.GateError {
            XCTAssertEqual(error, .busy(active: .sync))
        }

        clock.advance(2.5)
        assertTrue(await gate.isExpired(first))
        assertEqual(await gate.remainingTime(for: first), 0, accuracy: 0.0001)
        assertNil(await gate.activeOperation())

        let second = try await gate.tryBegin(.startBridge, timeout: 4)
        XCTAssertEqual(second.kind, .startBridge)
        assertEqual(await gate.activeOperation(), .startBridge)
        await gate.end(second)
        assertNil(await gate.activeOperation())
    }
}
