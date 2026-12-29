import Foundation

/// Result of running a child command to completion.
public struct CommandOutput: Sendable, Equatable {
    public let exitCode: Int32
    public let stdout: String
    public let stderr: String
    public let timedOut: Bool

    public init(exitCode: Int32, stdout: String, stderr: String, timedOut: Bool = false) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
        self.timedOut = timedOut
    }

    public var succeeded: Bool { exitCode == 0 && !timedOut }

    /// Combined output for diagnostics, trimmed to `limit` characters.
    public func combined(limit: Int = 4000) -> String {
        let text: String
        if stderr.isEmpty {
            text = stdout
        } else if stdout.isEmpty {
            text = stderr
        } else {
            text = stdout + "\n" + stderr
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.count <= limit { return trimmed }
        return String(trimmed.suffix(limit))
    }
}

/// Result of running a child command whose stdout is binary (e.g. PNG bytes).
public struct CommandDataOutput: Sendable, Equatable {
    public let exitCode: Int32
    public let stdout: Data
    public let stderr: String
    public let timedOut: Bool

    public init(exitCode: Int32, stdout: Data, stderr: String, timedOut: Bool = false) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
        self.timedOut = timedOut
    }

    public var succeeded: Bool { exitCode == 0 && !timedOut }
}

/// Declarative description of one child process invocation.
public struct CommandInvocation: Sendable, Equatable {
    public var executable: URL
    public var arguments: [String]
    public var workingDirectory: URL?
    /// Extra environment variables overlaid on the inherited environment;
    /// `nil` inherits the parent environment unchanged.
    public var environment: [String: String]?
    public var timeout: TimeInterval?

    public init(
        executable: URL,
        arguments: [String],
        workingDirectory: URL? = nil,
        environment: [String: String]? = nil,
        timeout: TimeInterval? = nil
    ) {
        self.executable = executable
        self.arguments = arguments
        self.workingDirectory = workingDirectory
        self.environment = environment
        self.timeout = timeout
    }
}

public protocol CommandRunning: Sendable {
    func run(_ invocation: CommandInvocation) async throws -> CommandOutput
}

public protocol CommandDataRunning: Sendable {
    func runData(_ invocation: CommandInvocation) async throws -> CommandDataOutput
}

public enum CommandRunnerError: Error, Equatable, Sendable, LocalizedError {
    case launchFailed(String)
    case timedOut(seconds: TimeInterval, output: String)
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .launchFailed(let message): return "Failed to launch command: \(message)"
        case .timedOut(let seconds, let output): return "Command timed out after \(seconds)s: \(output)"
        case .cancelled: return "Command cancelled"
        }
    }
}

/// Production runner using Foundation `Process`, capturing stdout/stderr to
/// temporary files (no pipe-buffer deadlock) with timeout + SIGTERM→SIGKILL.
public struct SystemCommandRunner: CommandRunning, CommandDataRunning {
    public init() {}

    public func run(_ invocation: CommandInvocation) async throws -> CommandOutput {
        let raw = try await execute(invocation)
        let stdout = String(decoding: raw.stdout, as: UTF8.self)
        let stderr = String(decoding: raw.stderr, as: UTF8.self)
        return CommandOutput(
            exitCode: raw.exitCode,
            stdout: stdout,
            stderr: stderr,
            timedOut: raw.timedOut
        )
    }

    public func runData(_ invocation: CommandInvocation) async throws -> CommandDataOutput {
        let raw = try await execute(invocation)
        let stderr = String(decoding: raw.stderr, as: UTF8.self)
        return CommandDataOutput(
            exitCode: raw.exitCode,
            stdout: raw.stdout,
            stderr: stderr,
            timedOut: raw.timedOut
        )
    }

    private struct RawResult: Sendable {
        let exitCode: Int32
        let stdout: Data
        let stderr: Data
        let timedOut: Bool
    }

    private func execute(_ invocation: CommandInvocation) async throws -> RawResult {
        try Task.checkCancellation()
        let fileManager = FileManager.default
        let scratch = fileManager.temporaryDirectory
            .appendingPathComponent("alas-cmd-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: scratch) }

        let stdoutURL = scratch.appendingPathComponent("stdout")
        let stderrURL = scratch.appendingPathComponent("stderr")
        fileManager.createFile(atPath: stdoutURL.path, contents: nil)
        fileManager.createFile(atPath: stderrURL.path, contents: nil)

        let box = ProcessBox()
        let process = box.process
        process.executableURL = invocation.executable
        process.arguments = invocation.arguments
        if let workingDirectory = invocation.workingDirectory {
            process.currentDirectoryURL = workingDirectory
        }
        if let extra = invocation.environment {
            var environment = ProcessInfo.processInfo.environment
            for (key, value) in extra { environment[key] = value }
            process.environment = environment
        }
        let stdoutHandle = try FileHandle(forWritingTo: stdoutURL)
        let stderrHandle = try FileHandle(forWritingTo: stderrURL)
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = stdoutHandle
        process.standardError = stderrHandle

        do {
            try process.run()
        } catch {
            try? stdoutHandle.close()
            try? stderrHandle.close()
            throw CommandRunnerError.launchFailed("\(invocation.executable.path): \(error)")
        }

        let started = Date()
        var timedOut = false
        var cancelled = false
        // Poll `isRunning` instead of calling `waitUntilExit()` on a background
        // thread: Foundation's `waitUntilExit()` can miss the termination
        // notification when the child exits right after launch, blocking a
        // cooperative thread forever (and starving the async runtime).
        while process.isRunning {
            if Task.isCancelled {
                cancelled = true
            }
            if cancelled {
                terminate(process: process)
                break
            }
            if let timeout = invocation.timeout, Date().timeIntervalSince(started) >= timeout {
                timedOut = true
                terminate(process: process)
                break
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }

        let exitCode = process.terminationStatus
        try? stdoutHandle.close()
        try? stderrHandle.close()

        let stdoutData = (try? Data(contentsOf: stdoutURL)) ?? Data()
        let stderrData = (try? Data(contentsOf: stderrURL)) ?? Data()

        if cancelled {
            throw CommandRunnerError.cancelled
        }
        if timedOut {
            let stdout = String(decoding: stdoutData, as: UTF8.self)
            let stderr = String(decoding: stderrData, as: UTF8.self)
            let output = CommandOutput(exitCode: exitCode, stdout: stdout, stderr: stderr, timedOut: true)
            throw CommandRunnerError.timedOut(seconds: invocation.timeout ?? 0, output: output.combined())
        }
        return RawResult(exitCode: exitCode, stdout: stdoutData, stderr: stderrData, timedOut: false)
    }

    private func terminate(process: Process) {
        process.terminate()
        let graceEnd = Date().addingTimeInterval(0.5)
        while process.isRunning && Date() < graceEnd {
            usleep(15_000)
        }
        if process.isRunning {
            kill(process.processIdentifier, SIGKILL)
            let killEnd = Date().addingTimeInterval(1.0)
            while process.isRunning && Date() < killEnd {
                usleep(15_000)
            }
        }
    }
}

/// `Process` is not Sendable but is only touched by one owner at a time here;
/// the detached waiter reads `terminationStatus` after `waitUntilExit()`.
private final class ProcessBox: @unchecked Sendable {
    let process = Process()
}
