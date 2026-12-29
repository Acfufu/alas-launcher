import XCTest
import Foundation
@testable import AlasCore

// MARK: - Fixtures

private enum ScreenCaptureFixtures {
    static let pngMagic: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]

    /// Minimal PNG-magic payload; the tag byte distinguishes frames.
    static func makePNG(tag: UInt8 = 0x01) -> Data {
        Data(pngMagic + [tag])
    }
}

private enum CaptureStep {
    case success(Data)
    case failure(ScreenCaptureFailure)
    /// Blocks inside the capture until the gate opens, then yields `then`.
    case hold(AsyncGate, then: Data)
}

/// Executor replaying a scripted sequence of capture outcomes; once the
/// script is exhausted every further call uses `defaultStep` (mutable mid-test
/// so observation phases stay durable against the 1 fps loop).
private final class ScriptedCaptureExecutor: ScreenCaptureExecuting, @unchecked Sendable {
    private let lock = NSLock()
    private var steps: [CaptureStep]
    private var defaultStep: CaptureStep
    private var calls: [String] = []
    private var active = 0
    private var maxActive = 0

    init(steps: [CaptureStep] = [], defaultStep: CaptureStep = .success(ScreenCaptureFixtures.makePNG())) {
        self.steps = steps
        self.defaultStep = defaultStep
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    func setDefault(_ step: CaptureStep) {
        locked { defaultStep = step }
    }

    func capture(serial: String) async throws -> Data {
        let step: CaptureStep = locked { () -> CaptureStep in
            calls.append(serial)
            if !steps.isEmpty { return steps.removeFirst() }
            return defaultStep
        }
        locked {
            active += 1
            maxActive = max(maxActive, active)
        }
        defer { locked { active -= 1 } }
        switch step {
        case .success(let data):
            return data
        case .failure(let failure):
            throw failure
        case .hold(let gate, let then):
            await gate.arriveAndWait()
            return then
        }
    }

    func callCount() -> Int {
        locked { calls.count }
    }

    func serials() -> [String] {
        locked { calls }
    }

    func concurrencySnapshot() -> (calls: Int, maxActive: Int) {
        locked { (calls.count, maxActive) }
    }
}

// MARK: - Harness

private struct CaptureHarness {
    let clock: FakeClock
    let sleeps: SleepRecorder
    let executor: ScriptedCaptureExecutor
    let capture: EmulatorScreenCapture
}

private func makeCaptureHarness(
    steps: [CaptureStep] = [],
    defaultStep: CaptureStep = .success(ScreenCaptureFixtures.makePNG())
) -> CaptureHarness {
    let clock = FakeClock()
    let sleeps = SleepRecorder()
    let sleeper = sleepAdvancing(clock, record: { seconds in sleeps.append(seconds) })
    let executor = ScriptedCaptureExecutor(steps: steps, defaultStep: defaultStep)
    let capture = EmulatorScreenCapture(
        environment: EmulatorEnvironment(
            sdkRoot: URL(fileURLWithPath: "/tmp/alas-capture-tests/sdk"),
            avdHome: URL(fileURLWithPath: "/tmp/alas-capture-tests/avd")
        ),
        executor: executor,
        now: clock.provider(),
        sleeper: sleeper
    )
    return CaptureHarness(clock: clock, sleeps: sleeps, executor: executor, capture: capture)
}

private func waitForState(
    timeout: TimeInterval = 2.0,
    of capture: EmulatorScreenCapture,
    _ condition: @escaping @Sendable (ScreenCaptureState) -> Bool
) async -> ScreenCaptureState {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        let state = await capture.state
        if condition(state) { return state }
        try? await Task.sleep(nanoseconds: 2_000_000)
    }
    return await capture.state
}

private func waitForExecutorCount(
    _ count: Int,
    timeout: TimeInterval = 2.0,
    of executor: ScriptedCaptureExecutor
) async {
    let deadline = Date().addingTimeInterval(timeout)
    while executor.callCount() < count && Date() < deadline {
        try? await Task.sleep(nanoseconds: 2_000_000)
    }
}

// MARK: - Tests

final class EmulatorScreenCaptureTests: XCTestCase {
    func testStartCapturesAtOneFpsAndStopClearsEverything() async throws {
        let first = ScreenCaptureFixtures.makePNG(tag: 1)
        let second = ScreenCaptureFixtures.makePNG(tag: 2)
        let harness = makeCaptureHarness(steps: [.success(first), .success(second)])
        await harness.capture.start(avd: "Azurelane", serial: "emulator-5554")

        let live = await waitForState(of: harness.capture) { $0.frame != nil }
        assertEqual("Azurelane", live.avd)
        assertEqual("emulator-5554", live.serial)
        assertNil(live.error)
        assertTrue(live.isCapturing)
        XCTAssertNotNil(live.lastFrameAt)

        _ = await waitForState(of: harness.capture) { $0.frame == second }
        assertTrue(harness.executor.callCount() >= 2)
        for interval in harness.sleeps.intervals {
            assertEqual(1.0, interval, accuracy: 0.001, "instant captures must tick exactly once per second")
        }

        await harness.capture.stop()
        let stopped = await harness.capture.state
        assertEqual(ScreenCaptureState.idle, stopped)
    }

    func testStartWithoutSerialWaitsThenCapturesOnReconcile() async throws {
        let harness = makeCaptureHarness()
        await harness.capture.start(avd: "Azurelane", serial: nil)

        let waiting = await harness.capture.state
        assertEqual("Azurelane", waiting.avd)
        assertNil(waiting.serial)
        assertNil(waiting.frame)
        assertFalse(waiting.isCapturing)
        assertEqual(0, harness.executor.callCount())

        await harness.capture.reconcile(avd: "Azurelane", running: true, serial: "emulator-5554")
        let captured = await waitForState(of: harness.capture) { $0.frame != nil }
        assertEqual("emulator-5554", captured.serial)
        assertTrue(captured.isCapturing)
        assertEqual("emulator-5554", harness.executor.serials().first)
    }

    func testHeldCaptureBlocksLoopWithoutOverlapAndResumesAfterRelease() async throws {
        let gate = AsyncGate()
        let held = ScreenCaptureFixtures.makePNG(tag: 9)
        let harness = makeCaptureHarness(
            steps: [.hold(gate, then: held)],
            defaultStep: .success(held)
        )

        await harness.capture.start(avd: "Azurelane", serial: "emulator-5554")
        await waitForExecutorCount(1, of: harness.executor)
        assertEqual(1, harness.executor.callCount())

        // While the capture is held in flight, the sequential loop must not
        // start another capture or queue ticks behind it.
        try? await Task.sleep(nanoseconds: 120_000_000)
        let blocked = harness.executor.concurrencySnapshot()
        assertEqual(1, blocked.calls)
        assertEqual(1, blocked.maxActive)
        assertTrue(harness.sleeps.intervals.isEmpty, "the loop must wait on the capture, not queue ticks")

        await gate.open()
        let state = await waitForState(of: harness.capture) { $0.frame == held }
        assertNil(state.error)
        assertEqual(1, harness.executor.concurrencySnapshot().maxActive)
        await waitForExecutorCount(2, of: harness.executor)
        assertTrue(harness.executor.callCount() >= 2, "the loop must resume capturing after the held capture returns")
    }

    func testSwitchingAVDDiscardsLateFrameFromPreviousCard() async throws {
        let gate = AsyncGate()
        let heldPNG = ScreenCaptureFixtures.makePNG(tag: 7)
        let freshPNG = ScreenCaptureFixtures.makePNG(tag: 8)
        let harness = makeCaptureHarness(
            steps: [.hold(gate, then: heldPNG)],
            defaultStep: .success(freshPNG)
        )

        await harness.capture.start(avd: "Azurelane", serial: "emulator-5554")
        await waitForExecutorCount(1, of: harness.executor)
        assertEqual(1, harness.executor.callCount())

        await harness.capture.start(avd: "Arknight", serial: "emulator-5556")
        let switched = await harness.capture.state
        assertEqual("Arknight", switched.avd)
        assertEqual("emulator-5556", switched.serial)
        assertNil(switched.frame)
        assertNil(switched.error)

        // The old capture finishes late; its frame must never surface.
        await gate.open()
        let state = await waitForState(of: harness.capture) { $0.frame == freshPNG }
        assertEqual("Arknight", state.avd)
        assertNil(state.error)
        XCTAssertNotEqual(heldPNG, state.frame)
        let calls = harness.executor.concurrencySnapshot()
        assertEqual(1, calls.maxActive)
        assertTrue(calls.calls >= 2, "expected the fresh AVD to capture after the held one returned")
    }

    func testFailureAfterSuccessMarksStaleThenRecovers() async throws {
        let first = ScreenCaptureFixtures.makePNG(tag: 1)
        let recovered = ScreenCaptureFixtures.makePNG(tag: 3)
        let harness = makeCaptureHarness(
            steps: [.success(first), .failure(.timedOut)],
            defaultStep: .failure(.timedOut)
        )
        await harness.capture.start(avd: "Azurelane", serial: "emulator-5554")

        let withFrame = await waitForState(of: harness.capture) { $0.frame == first }
        let goodFrameAt = withFrame.lastFrameAt
        XCTAssertNotNil(goodFrameAt)

        // Default keeps failing, so the stale phase is durable to observe.
        let stale = await waitForState(of: harness.capture) { $0.error == .timedOut }
        assertTrue(stale.isStale)
        assertEqual(first, stale.frame, "stale frame must be retained")
        assertEqual(goodFrameAt, stale.lastFrameAt, "stale state keeps the last good timestamp")
        assertTrue(stale.isCapturing)

        harness.executor.setDefault(.success(recovered))
        let back = await waitForState(of: harness.capture) { $0.error == nil && $0.frame == recovered }
        assertFalse(back.isStale)
        if let newAt = back.lastFrameAt, let oldAt = goodFrameAt {
            assertTrue(newAt > oldAt, "recovered frame should carry a newer timestamp")
        } else {
            XCTFail("expected timestamps before and after recovery")
        }
    }

    func testFailureWithoutFrameKeepsWaitingState() async throws {
        let failure = ScreenCaptureFailure.commandFailed(exitCode: 1, message: "device offline")
        let harness = makeCaptureHarness(
            steps: [.failure(failure)],
            defaultStep: .failure(failure)
        )
        await harness.capture.start(avd: "Azurelane", serial: "emulator-5554")

        let failed = await waitForState(of: harness.capture) { $0.error == failure }
        assertNil(failed.frame)
        assertNil(failed.lastFrameAt)
        assertFalse(failed.isStale)
        assertTrue(failed.isCapturing)
    }

    func testEmptyAndInvalidImagesAreRejected() async throws {
        let nonPNG = Data([0x00, 0x01, 0x02, 0x03])
        let harness = makeCaptureHarness(
            steps: [.success(Data())],
            defaultStep: .success(Data())
        )
        await harness.capture.start(avd: "Azurelane", serial: "emulator-5554")

        let empty = await waitForState(of: harness.capture) { $0.error == .emptyImage }
        assertNil(empty.frame)
        assertNil(empty.lastFrameAt)

        harness.executor.setDefault(.success(nonPNG))
        let invalid = await waitForState(of: harness.capture) { $0.error == .invalidImage }
        assertNil(invalid.frame)
        assertNil(invalid.lastFrameAt)
    }

    func testReconcileClearsOnStopSerialLossAndSerialSwitch() async throws {
        let harness = makeCaptureHarness(steps: [
            .success(ScreenCaptureFixtures.makePNG(tag: 1)),
            .success(ScreenCaptureFixtures.makePNG(tag: 2)),
        ])
        await harness.capture.start(avd: "Azurelane", serial: "emulator-5554")
        _ = await waitForState(of: harness.capture) { $0.frame != nil }

        // AVD stopped.
        await harness.capture.reconcile(avd: "Azurelane", running: false, serial: "emulator-5554")
        assertEqual(ScreenCaptureState.idle, await harness.capture.state)

        // Serial disappeared while still running.
        await harness.capture.start(avd: "Azurelane", serial: "emulator-5554")
        _ = await waitForState(of: harness.capture) { $0.frame != nil }
        await harness.capture.reconcile(avd: "Azurelane", running: true, serial: nil)
        assertEqual(ScreenCaptureState.idle, await harness.capture.state)

        // Serial switched: preview restarts on the new serial with a cleared frame.
        await harness.capture.start(avd: "Azurelane", serial: "emulator-5554")
        _ = await waitForState(of: harness.capture) { $0.frame != nil }
        await harness.capture.reconcile(avd: "Azurelane", running: true, serial: "emulator-5556")
        let switched = await waitForState(of: harness.capture) { $0.frame != nil && $0.serial == "emulator-5556" }
        assertEqual("emulator-5556", switched.serial)
        assertTrue(harness.executor.serials().contains("emulator-5556"))

        // Waiting preview with no serial stays untouched and capture-free.
        await harness.capture.start(avd: "Endfield", serial: nil)
        let callsBefore = harness.executor.callCount()
        await harness.capture.reconcile(avd: "Endfield", running: true, serial: nil)
        let waiting = await harness.capture.state
        assertEqual("Endfield", waiting.avd)
        assertNil(waiting.serial)
        assertFalse(waiting.isCapturing)
        assertEqual(callsBefore, harness.executor.callCount())
    }

    func testStopDiscardsLateInFlightResult() async throws {
        let gate = AsyncGate()
        let held = ScreenCaptureFixtures.makePNG(tag: 5)
        let harness = makeCaptureHarness(
            steps: [.hold(gate, then: held)],
            defaultStep: .success(held)
        )

        await harness.capture.start(avd: "Azurelane", serial: "emulator-5554")
        await waitForExecutorCount(1, of: harness.executor)
        assertEqual(1, harness.executor.callCount())

        await harness.capture.stop()
        assertEqual(ScreenCaptureState.idle, await harness.capture.state)

        await gate.open()
        try? await Task.sleep(nanoseconds: 80_000_000)
        let after = await harness.capture.state
        assertEqual(ScreenCaptureState.idle, after, "late result from a stopped loop must be discarded")
        assertEqual(1, harness.executor.callCount(), "the cancelled loop must not capture again")
    }

    func testAdbExecutorMapsCommandRunnerErrorsAndBuildsInvocation() async throws {
        let environment = EmulatorEnvironment(
            sdkRoot: URL(fileURLWithPath: "/tmp/alas-capture-tests/sdk"),
            avdHome: URL(fileURLWithPath: "/tmp/alas-capture-tests/avd")
        )

        // Happy path: exit 0, PNG bytes pass through untouched.
        let okRunner = FakeDataRunner(.success(CommandDataOutput(exitCode: 0, stdout: ScreenCaptureFixtures.makePNG(tag: 4), stderr: "")))
        let okExecutor = AdbScreenCaptureExecutor(environment: environment, timeout: 5.0, runner: okRunner)
        let okData = try await okExecutor.capture(serial: "emulator-5554")
        assertEqual(ScreenCaptureFixtures.makePNG(tag: 4), okData)
        let recorded = okRunner.recorded()
        assertEqual(1, recorded.count)
        assertEqual(environment.adbURL, recorded[0].executable)
        assertEqual(["-s", "emulator-5554", "exec-out", "screencap", "-p"], recorded[0].arguments)
        XCTAssertEqual(recorded[0].timeout, 5.0)

        // Runner-level timeout flag and thrown CommandRunnerError map 1:1.
        let flaggedRunner = FakeDataRunner(.success(CommandDataOutput(exitCode: 0, stdout: Data(), stderr: "", timedOut: true)))
        let flaggedExecutor = AdbScreenCaptureExecutor(environment: environment, timeout: 5.0, runner: flaggedRunner)
        await assertThrows(ScreenCaptureFailure.timedOut) {
            _ = try await flaggedExecutor.capture(serial: "emulator-5554")
        }

        let timedOutRunner = FakeDataRunner(.error(.timedOut(seconds: 5, output: "partial bytes")))
        let timedOutExecutor = AdbScreenCaptureExecutor(environment: environment, timeout: 5.0, runner: timedOutRunner)
        await assertThrows(ScreenCaptureFailure.timedOut) {
            _ = try await timedOutExecutor.capture(serial: "emulator-5554")
        }

        let cancelledRunner = FakeDataRunner(.error(.cancelled))
        let cancelledExecutor = AdbScreenCaptureExecutor(environment: environment, timeout: 5.0, runner: cancelledRunner)
        do {
            _ = try await cancelledExecutor.capture(serial: "emulator-5554")
            XCTFail("expected CancellationError")
        } catch {
            assertTrue(error is CancellationError, "expected CancellationError, got \(error)")
        }

        let launchRunner = FakeDataRunner(.error(.launchFailed("adb missing")))
        let launchExecutor = AdbScreenCaptureExecutor(environment: environment, timeout: 5.0, runner: launchRunner)
        await assertThrows(ScreenCaptureFailure.launchFailed("adb missing")) {
            _ = try await launchExecutor.capture(serial: "emulator-5554")
        }

        // Non-zero exit with adb's stderr becomes commandFailed.
        let failedRunner = FakeDataRunner(.success(CommandDataOutput(exitCode: 1, stdout: Data(), stderr: "adb: device offline\n")))
        let failedExecutor = AdbScreenCaptureExecutor(environment: environment, timeout: 5.0, runner: failedRunner)
        await assertThrows(ScreenCaptureFailure.commandFailed(exitCode: 1, message: "adb: device offline")) {
            _ = try await failedExecutor.capture(serial: "emulator-5554")
        }
    }
}

// MARK: - Fake binary runner

private final class FakeDataRunner: CommandDataRunning, @unchecked Sendable {
    enum Behavior {
        case success(CommandDataOutput)
        case error(CommandRunnerError)
    }

    private let lock = NSLock()
    private let behavior: Behavior
    private var invocations: [CommandInvocation] = []

    init(_ behavior: Behavior) {
        self.behavior = behavior
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    func runData(_ invocation: CommandInvocation) async throws -> CommandDataOutput {
        locked { invocations.append(invocation) }
        switch behavior {
        case .success(let output): return output
        case .error(let error): throw error
        }
    }

    func recorded() -> [CommandInvocation] {
        locked { invocations }
    }
}

private func assertThrows<E: Error & Equatable>(
    _ expected: E,
    _ message: String = "",
    file: StaticString = #filePath,
    line: UInt = #line,
    _ body: @escaping () async throws -> Void
) async {
    do {
        try await body()
        XCTFail("\(message.isEmpty ? "expected error \(expected)" : message)", file: file, line: line)
    } catch {
        if let thrown = error as? E {
            assertEqual(expected, thrown, message, file: file, line: line)
        } else {
            XCTFail("expected \(expected), got \(error)", file: file, line: line)
        }
    }
}
