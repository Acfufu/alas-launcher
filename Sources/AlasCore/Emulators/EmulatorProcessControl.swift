import Foundation

/// Side-effect boundary for the emulator fleet: bounded probe execution and
/// detached emulator spawn. Production uses `SystemEmulatorProcessControl`
/// (async off-main `SystemCommandRunner` with timeout + SIGTERM→SIGKILL +
/// reap; detached `Process` with null stdio). Tests inject fakes and NEVER
/// spawn a real emulator or mutate a real adb device.
public protocol EmulatorProcessControl: Sendable {
    /// Run a bounded probe. Returns stdout ONLY on exit 0 within the
    /// invocation timeout; `nil` on spawn failure, non-zero exit or timeout
    /// (child killed and reaped). Mirrors Rust `run_with_timeout`.
    func runProbe(_ invocation: CommandInvocation) async -> String?

    /// Spawn an emulator process detached (null stdio) and return its pid
    /// without waiting for exit. The child may outlive the launcher.
    func spawnDetached(_ invocation: CommandInvocation) async -> Result<Int32, EmulatorProcessControlError>
}

public enum EmulatorProcessControlError: Error, Equatable, Sendable, LocalizedError {
    case launchFailed(String)

    public var errorDescription: String? {
        switch self {
        case .launchFailed(let message): return "emulator launch failed: \(message)"
        }
    }
}

/// Production implementation.
public struct SystemEmulatorProcessControl: EmulatorProcessControl {
    public init() {}

    public func runProbe(_ invocation: CommandInvocation) async -> String? {
        let runner = SystemCommandRunner()
        guard let output = try? await runner.run(invocation), output.succeeded else {
            return nil
        }
        return output.stdout
    }

    public func spawnDetached(
        _ invocation: CommandInvocation
    ) async -> Result<Int32, EmulatorProcessControlError> {
        let process = Process()
        process.executableURL = invocation.executable
        process.arguments = invocation.arguments
        if let workingDirectory = invocation.workingDirectory {
            process.currentDirectoryURL = workingDirectory
        }
        if let overrides = invocation.environment {
            var env = ProcessInfo.processInfo.environment
            for (key, value) in overrides {
                env[key] = value
            }
            process.environment = env
        }
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return .failure(.launchFailed(String(describing: error)))
        }
        let pid = process.processIdentifier
        DetachedProcessRegistry.shared.track(process)
        return .success(pid)
    }
}

/// Retains spawned `Process` objects until they terminate so Foundation's
/// internal child monitor can reap them (no zombie accumulation). The
/// emulator may outlive the launcher; no exit-time kill is registered.
private final class DetachedProcessRegistry: @unchecked Sendable {
    static let shared = DetachedProcessRegistry()

    private let lock = NSLock()
    private var processes: [Int32: Process] = [:]

    func track(_ process: Process) {
        let pid = process.processIdentifier
        lock.lock()
        processes[pid] = process
        lock.unlock()
        process.terminationHandler = { [weak self] exited in
            guard let self else { return }
            self.lock.lock()
            self.processes.removeValue(forKey: exited.processIdentifier)
            self.lock.unlock()
        }
    }
}
