import Foundation
import Darwin

/// Side-effect boundary for the emulator fleet: bounded probe execution and
/// detached emulator spawn. Production uses `SystemEmulatorProcessControl`
/// (async off-main `SystemCommandRunner` with timeout + SIGTERM→SIGKILL +
/// reap; detached `posix_spawn` in its own process group with null stdio).
/// Tests inject fakes and NEVER spawn a real emulator or mutate a real adb
/// device.
public protocol EmulatorProcessControl: Sendable {
    /// Run a bounded probe. Returns stdout ONLY on exit 0 within the
    /// invocation timeout; `nil` on spawn failure, non-zero exit or timeout
    /// (child killed and reaped). Mirrors Rust `run_with_timeout`.
    func runProbe(_ invocation: CommandInvocation) async -> String?

    /// Spawn an emulator process detached (own process group, null stdio) and
    /// return its pid without waiting for exit. The child may outlive the
    /// launcher.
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

    /// Spawns the emulator via `posix_spawn` with `POSIX_SPAWN_SETPGROUP`
    /// (`pgroup = 0`) and `POSIX_SPAWN_CLOEXEC_DEFAULT` so it runs in its own
    /// POSIX process group (immune to controlling-terminal `SIGHUP` when
    /// `AlasDev` is launched from a shell) while staying in the launcher's
    /// LaunchServices birth band (`USER_INTERACTIVE`) and BTM approval.
    public func spawnDetached(
        _ invocation: CommandInvocation
    ) async -> Result<Int32, EmulatorProcessControlError> {
        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }

        var flags: Int16 = Int16(POSIX_SPAWN_SETPGROUP)
        #if os(macOS)
        flags |= Int16(POSIX_SPAWN_CLOEXEC_DEFAULT)
        #endif
        let setFlagsResult = posix_spawnattr_setflags(&attributes, flags)
        guard setFlagsResult == 0 else {
            return .failure(.launchFailed("posix_spawn setflags failed (errno \(setFlagsResult))"))
        }
        let pgroupResult = posix_spawnattr_setpgroup(&attributes, 0)
        guard pgroupResult == 0 else {
            return .failure(.launchFailed("posix_spawn setpgroup failed (errno \(pgroupResult))"))
        }

        if let workingDirectory = invocation.workingDirectory {
            let chdirResult = workingDirectory.path.withCString { path in
                posix_spawn_file_actions_addchdir(&actions, path)
            }
            guard chdirResult == 0 else {
                return .failure(.launchFailed("posix_spawn addchdir failed (errno \(chdirResult))"))
            }
        }

        let devNull = "/dev/null"
        let stdinResult = devNull.withCString { path in
            posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, path, O_RDONLY, 0)
        }
        guard stdinResult == 0 else {
            return .failure(.launchFailed("posix_spawn stdin open failed (errno \(stdinResult))"))
        }
        let stdoutResult = devNull.withCString { path in
            posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, path, O_WRONLY, 0)
        }
        guard stdoutResult == 0 else {
            return .failure(.launchFailed("posix_spawn stdout open failed (errno \(stdoutResult))"))
        }
        let stderrResult = devNull.withCString { path in
            posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, path, O_WRONLY, 0)
        }
        guard stderrResult == 0 else {
            return .failure(.launchFailed("posix_spawn stderr open failed (errno \(stderrResult))"))
        }

        var mergedEnv = ProcessInfo.processInfo.environment
        if let overrides = invocation.environment {
            for (key, value) in overrides {
                mergedEnv[key] = value
            }
        }

        let executablePath = invocation.executable.path
        let argvStrings = [executablePath] + invocation.arguments
        let envpStrings = mergedEnv.map { "\($0.key)=\($0.value)" }
        let argv = Self.makeCStringArray(argvStrings)
        let envp = Self.makeCStringArray(envpStrings)
        defer {
            Self.freeCStringArray(argv)
            Self.freeCStringArray(envp)
        }

        var pid: pid_t = 0
        let spawnResult = executablePath.withCString { path in
            posix_spawn(&pid, path, &actions, &attributes, argv, envp)
        }
        guard spawnResult == 0 else {
            let message = String(cString: strerror(spawnResult))
            return .failure(.launchFailed("posix_spawn failed (errno \(spawnResult)): \(message)"))
        }

        DetachedProcessReaper.shared.track(pid)
        return .success(pid)
    }

    private static func makeCStringArray(_ strings: [String]) -> [UnsafeMutablePointer<CChar>?] {
        var result = strings.map { strdup($0) }
        result.append(nil)
        return result
    }

    private static func freeCStringArray(_ array: [UnsafeMutablePointer<CChar>?]) {
        for ptr in array where ptr != nil {
            free(ptr)
        }
    }
}

/// Passively reaps detached child PIDs when they exit so no zombies accumulate
/// while the launcher is running. Never signals or kills tracked children on
/// launcher exit.
private final class DetachedProcessReaper: @unchecked Sendable {
    static let shared = DetachedProcessReaper()

    private let lock = NSLock()
    private let queue = DispatchQueue(label: "moe.taiho.alas.emulator-reaper", qos: .utility)
    private var sources: [pid_t: DispatchSourceProcess] = [:]

    func track(_ pid: pid_t) {
        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: queue)
        source.setEventHandler { [weak self] in
            var status: Int32 = 0
            _ = waitpid(pid, &status, WNOHANG)
            self?.finish(pid)
        }
        lock.lock()
        sources[pid] = source
        lock.unlock()
        source.resume()

        // Guard against a child that exited before the source registered.
        queue.async { [weak self] in
            var status: Int32 = 0
            if waitpid(pid, &status, WNOHANG) > 0 {
                self?.finish(pid)
            }
        }
    }

    private func finish(_ pid: pid_t) {
        lock.lock()
        let source = sources.removeValue(forKey: pid)
        lock.unlock()
        source?.cancel()
    }
}
