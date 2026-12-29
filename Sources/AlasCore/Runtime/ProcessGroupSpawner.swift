import Foundation
import Darwin

/// Spawns a child in its own POSIX process group (`setpgid` via
/// `POSIX_SPAWN_SETPGROUP`) with a dedicated working directory and file-backed
/// stdio, so the whole tree can be signalled with `kill(-pid, …)`.
public enum ProcessGroupSpawner {
    public struct Request: Sendable {
        public var executable: String
        public var arguments: [String]
        public var environment: [String: String]
        public var workingDirectory: String
        public var stdoutPath: String?
        public var stderrPath: String?
        public var stdinPath: String?

        public init(
            executable: String,
            arguments: [String],
            environment: [String: String],
            workingDirectory: String,
            stdoutPath: String? = nil,
            stderrPath: String? = nil,
            stdinPath: String? = nil
        ) {
            self.executable = executable
            self.arguments = arguments
            self.environment = environment
            self.workingDirectory = workingDirectory
            self.stdoutPath = stdoutPath
            self.stderrPath = stderrPath
            self.stdinPath = stdinPath
        }
    }

    public enum SpawnError: Error, Equatable, Sendable, LocalizedError {
        case setupFailed(step: String, code: Int32)
        case spawnFailed(code: Int32, message: String)

        public var errorDescription: String? {
            switch self {
            case .setupFailed(let step, let code):
                return "posix_spawn setup failed at \(step) (errno \(code))"
            case .spawnFailed(let code, let message):
                return "posix_spawn failed (errno \(code)): \(message)"
            }
        }
    }

    /// Spawn and return the child PID (process group leader: pgid == pid).
    public static func spawn(_ request: Request) throws -> pid_t {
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
            throw SpawnError.setupFailed(step: "setflags", code: setFlagsResult)
        }
        let pgroupResult = posix_spawnattr_setpgroup(&attributes, 0)
        guard pgroupResult == 0 else {
            throw SpawnError.setupFailed(step: "setpgroup", code: pgroupResult)
        }

        let chdirResult = request.workingDirectory.withCString { path in
            posix_spawn_file_actions_addchdir_np(&actions, path)
        }
        guard chdirResult == 0 else {
            throw SpawnError.setupFailed(step: "addchdir", code: chdirResult)
        }

        let stdinPath = request.stdinPath ?? "/dev/null"
        let stdinResult = stdinPath.withCString { path in
            posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, path, O_RDONLY, 0)
        }
        guard stdinResult == 0 else {
            throw SpawnError.setupFailed(step: "stdin", code: stdinResult)
        }
        if let stdoutPath = request.stdoutPath {
            let result = stdoutPath.withCString { path in
                posix_spawn_file_actions_addopen(
                    &actions, STDOUT_FILENO, path, O_WRONLY | O_CREAT | O_APPEND, mode_t(0o644)
                )
            }
            guard result == 0 else {
                throw SpawnError.setupFailed(step: "stdout", code: result)
            }
        }
        if let stderrPath = request.stderrPath {
            let result = stderrPath.withCString { path in
                posix_spawn_file_actions_addopen(
                    &actions, STDERR_FILENO, path, O_WRONLY | O_CREAT | O_APPEND, mode_t(0o644)
                )
            }
            guard result == 0 else {
                throw SpawnError.setupFailed(step: "stderr", code: result)
            }
        }

        let argvStrings = [request.executable] + request.arguments
        var argv: [UnsafeMutablePointer<CChar>?] = argvStrings.map { strdup($0) }
        argv.append(nil)
        var envp: [UnsafeMutablePointer<CChar>?] = request.environment.map { strdup("\($0.key)=\($0.value)") }
        envp.append(nil)
        defer {
            for item in argv { if let item { free(item) } }
            for item in envp { if let item { free(item) } }
        }

        var pid: pid_t = 0
        let spawnResult = posix_spawn(&pid, request.executable, &actions, &attributes, argv, envp)
        guard spawnResult == 0 else {
            let message = String(cString: strerror(spawnResult))
            throw SpawnError.spawnFailed(code: spawnResult, message: message)
        }
        return pid
    }
}

/// Reaps a spawned child on a dedicated thread immediately after spawn so no
/// zombie can survive even if the supervisor crashes or forgets the handle.
public final class ChildProcessHandle: @unchecked Sendable {
    public let pid: pid_t
    private let lock = NSLock()
    private var storedStatus: Int32?

    public init(pid: pid_t) {
        self.pid = pid
        startReaper()
    }

    private func startReaper() {
        let thread = Thread { [weak self] in
            guard let self else { return }
            var status: Int32 = 0
            let result = waitpid(self.pid, &status, 0)
            let exitCode: Int32
            if result == self.pid {
                let signal = status & 0x7f
                if signal == 0 {
                    exitCode = (status >> 8) & 0xff
                } else {
                    exitCode = 128 + signal
                }
            } else {
                exitCode = -1
            }
            self.lock.lock()
            self.storedStatus = exitCode
            self.lock.unlock()
        }
        thread.name = "AlasChildReaper-\(pid)"
        thread.start()
    }

    /// Exit code once the child has been reaped; `nil` while still running.
    public var terminationStatus: Int32? {
        lock.lock()
        defer { lock.unlock() }
        return storedStatus
    }

    public var isRunning: Bool {
        terminationStatus == nil
    }

    /// Send a signal to the child's process group (pgid == pid), falling back
    /// to the child PID if the group is gone.
    @discardableResult
    public func signalGroup(_ signal: Int32) -> Int32 {
        if kill(-pid, signal) == 0 {
            return 0
        }
        return kill(pid, signal)
    }

    /// Poll until the child is reaped or `timeout` elapses.
    public func waitForExit(timeout: TimeInterval) async -> Int32? {
        let deadline = Date().addingTimeInterval(timeout)
        while terminationStatus == nil {
            if Date() >= deadline { break }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return terminationStatus
    }
}
