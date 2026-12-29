import Foundation

// MARK: - Policy

/// Cadence and timeout of the read-only live screen preview: 1 fps, one
/// 5s adb capture in flight, no scrcpy, no user-adjustable knobs in v1.
public struct ScreenCapturePolicy: Sendable, Equatable {
    public var interval: TimeInterval
    public var captureTimeout: TimeInterval

    public init(interval: TimeInterval = 1.0, captureTimeout: TimeInterval = 5.0) {
        self.interval = interval
        self.captureTimeout = captureTimeout
    }

    public static let standard = ScreenCapturePolicy()
}

// MARK: - Failures

public enum ScreenCaptureFailure: Error, Equatable, Sendable {
    case timedOut
    case launchFailed(String)
    case commandFailed(exitCode: Int32, message: String)
    case emptyImage
    case invalidImage
}

// MARK: - State

/// In-memory preview state. Only the latest PNG is retained — frames are
/// never queued, persisted or kept as history.
public struct ScreenCaptureState: Sendable, Equatable {
    public var avd: String?
    public var serial: String?
    public var frame: Data?
    public var lastFrameAt: Date?
    public var error: ScreenCaptureFailure?
    public var isCapturing: Bool

    public init(
        avd: String? = nil,
        serial: String? = nil,
        frame: Data? = nil,
        lastFrameAt: Date? = nil,
        error: ScreenCaptureFailure? = nil,
        isCapturing: Bool = false
    ) {
        self.avd = avd
        self.serial = serial
        self.frame = frame
        self.lastFrameAt = lastFrameAt
        self.error = error
        self.isCapturing = isCapturing
    }

    public static let idle = ScreenCaptureState()

    public var isActive: Bool { avd != nil }
    /// A frame exists but the latest capture attempt failed.
    public var isStale: Bool { frame != nil && error != nil }
}

// MARK: - Capture executor

public protocol ScreenCaptureExecuting: Sendable {
    /// Performs one read-only screen capture for `serial` and returns raw PNG
    /// bytes. Must honor task cancellation and its own timeout.
    func capture(serial: String) async throws -> Data
}

/// Runs `adb -s <serial> exec-out screencap -p` through the binary-safe
/// command runner. Read-only: it never touches emulator lifecycle and never
/// acquires the fleet's operation permit.
public struct AdbScreenCaptureExecutor: ScreenCaptureExecuting {
    public let environment: EmulatorEnvironment
    public let timeout: TimeInterval
    private let runner: any CommandDataRunning

    public init(
        environment: EmulatorEnvironment,
        timeout: TimeInterval = ScreenCapturePolicy.standard.captureTimeout,
        runner: any CommandDataRunning = SystemCommandRunner()
    ) {
        self.environment = environment
        self.timeout = timeout
        self.runner = runner
    }

    public func capture(serial: String) async throws -> Data {
        let invocation = CommandInvocation(
            executable: environment.adbURL,
            arguments: ["-s", serial, "exec-out", "screencap", "-p"],
            timeout: timeout
        )
        do {
            let output = try await runner.runData(invocation)
            if output.timedOut { throw ScreenCaptureFailure.timedOut }
            guard output.exitCode == 0 else {
                throw ScreenCaptureFailure.commandFailed(
                    exitCode: output.exitCode,
                    message: output.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                )
            }
            return output.stdout
        } catch let error as CommandRunnerError {
            switch error {
            case .timedOut: throw ScreenCaptureFailure.timedOut
            case .cancelled: throw CancellationError()
            case .launchFailed(let message): throw ScreenCaptureFailure.launchFailed(message)
            }
        }
    }
}

// MARK: - Capture actor

/// Owns the live-screen preview loop for one AVD at a time. Independent from
/// `EmulatorFleet`: it never acquires the fleet permit and only consumes
/// (avd, serial) pairs handed over by the UI layer.
public actor EmulatorScreenCapture {
    public let policy: ScreenCapturePolicy

    private let executor: any ScreenCaptureExecuting
    private let now: @Sendable () -> Date
    private let sleeper: @Sendable (TimeInterval) async throws -> Void

    public private(set) var state: ScreenCaptureState = .idle

    private var loopTask: Task<Void, Never>?
    private var loopGeneration: UUID?
    private var captureInFlight = false
    private var stateContinuations: [UUID: AsyncStream<ScreenCaptureState>.Continuation] = [:]

    public init(
        environment: EmulatorEnvironment,
        policy: ScreenCapturePolicy = .standard,
        executor: (any ScreenCaptureExecuting)? = nil,
        now: @escaping @Sendable () -> Date = { Date() },
        sleeper: @escaping @Sendable (TimeInterval) async throws -> Void = { seconds in
            try await EmulatorScreenCapture.defaultSleeper(seconds)
        }
    ) {
        self.policy = policy
        self.executor = executor ?? AdbScreenCaptureExecutor(environment: environment, timeout: policy.captureTimeout)
        self.now = now
        self.sleeper = sleeper
    }

    public static func defaultSleeper(_ seconds: TimeInterval) async throws {
        guard seconds > 0 else { return }
        let clamped = min(seconds, 86_400 * 30)
        try await Task.sleep(nanoseconds: UInt64(clamped * 1_000_000_000))
    }

    // MARK: Control

    /// Opens the preview panel for `avd` (switching cards clears the previous
    /// frame). With a known serial the capture loop starts at once; otherwise
    /// the panel waits for `reconcile` to hand over a serial.
    public func start(avd: String, serial: String?) {
        if state.avd == avd {
            applySerial(serial)
            return
        }
        if let serial {
            beginLoop(avd: avd, serial: serial)
        } else {
            cancelLoop()
            publish(ScreenCaptureState(avd: avd))
        }
    }

    /// Stops the loop and clears all preview state, including the last frame.
    public func stop() {
        cancelLoop()
        if state != .idle {
            publish(.idle)
        }
    }

    /// Reconciles the active preview against the latest fleet snapshot: clears
    /// it when the AVD stopped, restarts on a serial change, waits while the
    /// serial has not been probed yet.
    public func reconcile(avd name: String, running: Bool, serial: String?) {
        guard state.avd == name else { return }
        guard running else {
            stop()
            return
        }
        applySerial(serial)
    }

    /// Stops the preview if it is currently showing `avd`.
    public func invalidate(avd name: String) {
        guard state.avd == name else { return }
        stop()
    }

    private func applySerial(_ serial: String?) {
        guard let avd = state.avd else { return }
        if state.serial == serial {
            if serial != nil, loopTask == nil {
                // Serial handed over while no loop is running (serial-less
                // start whose reconcile raced the loop teardown).
                beginLoop(avd: avd, serial: serial!)
            }
            return
        }
        if let serial {
            beginLoop(avd: avd, serial: serial)
        } else if state.serial != nil {
            // Serial disappeared: device detached or emulator restarting.
            stop()
        }
    }

    // MARK: Loop

    private func beginLoop(avd: String, serial: String) {
        cancelLoop()
        let generation = UUID()
        loopGeneration = generation
        publish(ScreenCaptureState(avd: avd, serial: serial, isCapturing: true))
        let sleeper = self.sleeper
        loopTask = Task { [weak self] in
            guard let self else { return }
            if Task.isCancelled { return }
            await self.runLoop(generation: generation, serial: serial, sleeper: sleeper)
        }
    }

    private func cancelLoop() {
        loopTask?.cancel()
        loopTask = nil
        loopGeneration = nil
    }

    /// 1 fps tick grid: captures run sequentially (the previous one must have
    /// returned before the next tick), and a slow capture simply skips the
    /// ticks it overran — frames are dropped, never queued.
    private func runLoop(generation: UUID, serial: String, sleeper: @Sendable (TimeInterval) async throws -> Void) async {
        while !Task.isCancelled, generation == loopGeneration {
            let startedAt = now()
            await captureOnce(generation: generation, serial: serial)
            if Task.isCancelled || generation != loopGeneration { break }
            let remaining = policy.interval - now().timeIntervalSince(startedAt)
            if remaining > 0 {
                do {
                    try await sleeper(remaining)
                } catch {
                    break
                }
            }
        }
    }

    private func captureOnce(generation: UUID, serial: String) async {
        guard !captureInFlight else { return }
        captureInFlight = true
        defer { captureInFlight = false }

        let outcome: Result<Data, ScreenCaptureFailure>
        do {
            let data = try await executor.capture(serial: serial)
            outcome = Self.validate(data)
        } catch let failure as ScreenCaptureFailure {
            outcome = .failure(failure)
        } catch is CancellationError {
            return
        } catch {
            outcome = .failure(.launchFailed(String(describing: error)))
        }

        // A late result from a cancelled generation (stop / switch) must not
        // touch the fresh state.
        guard generation == loopGeneration, !Task.isCancelled else { return }

        var next = state
        next.serial = serial
        next.isCapturing = true
        switch outcome {
        case .success(let data):
            next.frame = data
            next.lastFrameAt = now()
            next.error = nil
        case .failure(let failure):
            // Keep the previous frame visible and mark it stale.
            next.error = failure
        }
        publish(next)
    }

    private static func validate(_ data: Data) -> Result<Data, ScreenCaptureFailure> {
        if data.isEmpty { return .failure(.emptyImage) }
        let magic: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        guard data.starts(with: magic) else { return .failure(.invalidImage) }
        return .success(data)
    }

    // MARK: State stream

    /// Async stream of preview states. Yields the current state immediately.
    public func stateUpdates() -> AsyncStream<ScreenCaptureState> {
        let id = UUID()
        let current = state
        return AsyncStream { continuation in
            stateContinuations[id] = continuation
            continuation.yield(current)
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeStateContinuation(id) }
            }
        }
    }

    private func removeStateContinuation(_ id: UUID) {
        stateContinuations.removeValue(forKey: id)
    }

    private func publish(_ next: ScreenCaptureState) {
        guard next != state else { return }
        state = next
        for continuation in stateContinuations.values {
            continuation.yield(next)
        }
    }
}
