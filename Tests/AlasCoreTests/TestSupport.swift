import XCTest
import Darwin
@testable import AlasCore

// MARK: - Workspace

struct TestFailure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

// Async-friendly assertion shims: XCTest's autoclosures are synchronous, so
// `XCTAssertEqual(await ...)` does not compile under Swift 6. These accept the
// evaluated values as ordinary arguments instead.

func assertEqual<T: Equatable>(
    _ actual: T,
    _ expected: T,
    _ message: String = "",
    file: StaticString = #filePath,
    line: UInt = #line
) {
    XCTAssertEqual(actual, expected, message, file: file, line: line)
}

func assertEqual(
    _ actual: Double,
    _ expected: Double,
    accuracy: Double,
    _ message: String = "",
    file: StaticString = #filePath,
    line: UInt = #line
) {
    XCTAssertEqual(actual, expected, accuracy: accuracy, message, file: file, line: line)
}

func assertNil<T>(
    _ value: T?,
    _ message: String = "",
    file: StaticString = #filePath,
    line: UInt = #line
) {
    XCTAssertNil(value, message, file: file, line: line)
}

func assertTrue(
    _ value: Bool,
    _ message: String = "",
    file: StaticString = #filePath,
    line: UInt = #line
) {
    XCTAssertTrue(value, message, file: file, line: line)
}

func assertFalse(
    _ value: Bool,
    _ message: String = "",
    file: StaticString = #filePath,
    line: UInt = #line
) {
    XCTAssertFalse(value, message, file: file, line: line)
}

/// Isolated temp workspace rooted under `/private/tmp/alas-swift-work/tests`
/// (physical path, so `getcwd()` from child processes matches our URL paths).
final class TestWorkspace {
    static let base = URL(fileURLWithPath: "/private/tmp/alas-swift-work/tests", isDirectory: true)

    let root: URL
    let home: URL
    let resources: URL

    init(label: String = "test") throws {
        let fm = FileManager.default
        try fm.createDirectory(at: Self.base, withIntermediateDirectories: true)
        let dir = Self.base.appendingPathComponent("\(label)-\(UUID().uuidString.prefix(12))", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        self.root = dir
        self.home = dir.appendingPathComponent("home", isDirectory: true)
        self.resources = dir.appendingPathComponent("resources", isDirectory: true)
        try fm.createDirectory(at: home, withIntermediateDirectories: true)
        try fm.createDirectory(at: resources, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: root)
    }

    func makePaths(profile: AppProfile = .dev, useResources: Bool = true) -> AppPaths {
        AppPaths(
            profile: profile,
            homeDirectory: home,
            resourcesRoot: useResources ? resources : nil
        )
    }

    func path(_ relative: String) -> URL {
        root.appendingPathComponent(relative)
    }
}

// MARK: - File helpers

@discardableResult
func writeFile(_ url: URL, _ content: String, permissions: Int? = nil) throws -> URL {
    let fm = FileManager.default
    try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(content.utf8).write(to: url)
    if let permissions {
        try fm.setAttributes([.posixPermissions: permissions], ofItemAtPath: url.path)
    }
    return url
}

@discardableResult
func writeData(_ url: URL, _ data: Data, permissions: Int? = nil) throws -> URL {
    let fm = FileManager.default
    try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try data.write(to: url)
    if let permissions {
        try fm.setAttributes([.posixPermissions: permissions], ofItemAtPath: url.path)
    }
    return url
}

func writeScript(_ url: URL, _ content: String) throws -> URL {
    try writeFile(url, content, permissions: 0o755)
}

func readText(_ url: URL) throws -> String {
    String(decoding: try Data(contentsOf: url), as: UTF8.self)
}

func fileExists(_ url: URL) -> Bool {
    FileManager.default.fileExists(atPath: url.path)
}

func posixMode(_ url: URL) -> Int? {
    let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
    return (attributes?[.posixPermissions] as? NSNumber)?.intValue
}

func symlinkTarget(_ url: URL) -> String? {
    try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)
}

func directoryEntries(_ url: URL) -> [String] {
    ((try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []).sorted()
}

// MARK: - Process helpers

func processExists(_ pid: pid_t) -> Bool {
    if kill(pid, 0) == 0 { return true }
    return errno == EPERM
}

/// Poll `Process.isRunning` instead of calling `waitUntilExit()`, which can
/// miss the termination notification under Swift concurrency and block
/// forever. Escalates to SIGKILL after `timeout` so tests never hang.
@discardableResult
func waitForExit(_ process: Process, timeout: TimeInterval = 10) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while process.isRunning && Date() < deadline {
        usleep(5_000)
    }
    if process.isRunning {
        kill(process.processIdentifier, SIGKILL)
        let killDeadline = Date().addingTimeInterval(2)
        while process.isRunning && Date() < killDeadline {
            usleep(5_000)
        }
    }
    return !process.isRunning
}

func waitUntilProcessGone(_ pid: pid_t, timeout: TimeInterval) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if !processExists(pid) { return true }
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    return !processExists(pid)
}

func waitUntil(
    timeout: TimeInterval = 5,
    interval: TimeInterval = 0.02,
    _ condition: () async -> Bool
) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if await condition() { return true }
        try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
    }
    return await condition()
}

enum TestRuntime {
    /// First working `python3` on the host (used by the fake bridge script).
    static func findPython3() -> URL? {
        let candidates = [
            "/opt/homebrew/bin/python3",
            "/usr/local/bin/python3",
            "/usr/bin/python3",
        ]
        for path in candidates where FileManager.default.isExecutableFile(atPath: path) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: path)
            process.arguments = ["-c", "import sys; sys.exit(0 if sys.version_info[0] >= 3 else 1)"]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            process.standardInput = FileHandle.nullDevice
            do {
                try process.run()
                waitForExit(process, timeout: 10)
                if !process.isRunning && process.terminationStatus == 0 {
                    return URL(fileURLWithPath: path)
                }
            } catch {
                continue
            }
        }
        return nil
    }

    /// Install an executable `<venv>/bin/python` that runs `-m alas_bridge`
    /// using the host python3. Prefers a direct symlink (preserves argv[0] in
    /// `ps`), falls back to a tiny exec wrapper.
    static func installVenvPython(venvDir: URL) throws -> URL {
        guard let python = findPython3() else {
            throw TestFailure("No working python3 found on host")
        }
        let binDir = venvDir.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)
        let link = binDir.appendingPathComponent("python")
        try? FileManager.default.removeItem(at: link)
        // Try symlink first; verify it actually executes.
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: python.path)
        let probe = Process()
        probe.executableURL = link
        probe.arguments = ["-c", "import sys; sys.exit(0)"]
        probe.standardOutput = FileHandle.nullDevice
        probe.standardError = FileHandle.nullDevice
        probe.standardInput = FileHandle.nullDevice
        var symlinkWorks = false
        do {
            try probe.run()
            waitForExit(probe, timeout: 5)
            symlinkWorks = !probe.isRunning && probe.terminationStatus == 0
        } catch {
            symlinkWorks = false
        }
        if symlinkWorks {
            return link
        }
        try? FileManager.default.removeItem(at: link)
        let wrapper = "#!/bin/sh\nexec \"\(python.path)\" \"$@\"\n"
        try writeFile(link, wrapper, permissions: 0o755)
        return link
    }

    /// Allocate an ephemeral loopback TCP port (never 22267/22367).
    static func freePort() throws -> Int {
        for _ in 0..<10 {
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            if fd < 0 { throw TestFailure("socket() failed: errno \(errno)") }
            defer { close(fd) }
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = 0
            addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
            let bindResult = withUnsafePointer(to: &addr) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { raw in
                    bind(fd, raw, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            if bindResult != 0 { throw TestFailure("bind() failed: errno \(errno)") }
            var bound = sockaddr_in()
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let nameResult = withUnsafeMutablePointer(to: &bound) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { raw in
                    getsockname(fd, raw, &length)
                }
            }
            if nameResult != 0 { throw TestFailure("getsockname() failed: errno \(errno)") }
            let port = Int(UInt16(bigEndian: bound.sin_port))
            if port > 1024, port != 22267, port != 22367 {
                return port
            }
        }
        throw TestFailure("could not allocate a safe ephemeral port")
    }
}

// MARK: - Fake collaborators

actor RecordingCommandRunner: CommandRunning {
    private var recorded: [CommandInvocation] = []
    private let handler: @Sendable (CommandInvocation) async throws -> CommandOutput

    init(handler: @escaping @Sendable (CommandInvocation) async throws -> CommandOutput) {
        self.handler = handler
    }

    func run(_ invocation: CommandInvocation) async throws -> CommandOutput {
        recorded.append(invocation)
        return try await handler(invocation)
    }

    func invocations() -> [CommandInvocation] {
        recorded
    }
}

struct StaticProcessLister: ProcessListing {
    let snapshots: [ProcessSnapshot]

    func listProcesses() async -> [ProcessSnapshot] {
        snapshots
    }
}

actor FakeSmokeRunner: ImportSmokeRunning {
    private var calls = 0
    private var output: CommandOutput

    init(exitCode: Int32 = 0, stdout: String = "smoke ok", stderr: String = "") {
        self.output = CommandOutput(exitCode: exitCode, stdout: stdout, stderr: stderr)
    }

    func setOutput(exitCode: Int32, stdout: String = "", stderr: String = "") {
        self.output = CommandOutput(exitCode: exitCode, stdout: stdout, stderr: stderr)
    }

    func callCount() -> Int {
        calls
    }

    func runImportSmoke(upstreamDir: URL, runtimeDir: URL, pythonExecutable: URL) async -> CommandOutput {
        calls += 1
        return output
    }
}

// MARK: - Git test helper

enum GitTest {
    static let executable = URL(fileURLWithPath: "/usr/bin/git")

    @discardableResult
    static func run(_ arguments: [String], cwd: URL) throws -> String {
        let process = Process()
        process.executableURL = executable
        process.arguments = [
            "-C", cwd.path,
            "-c", "user.name=Alas Test",
            "-c", "user.email=alas-test@example.invalid",
            "-c", "init.defaultBranch=master",
            "-c", "commit.gpgsign=false",
            "-c", "protocol.file.allow=always",
        ] + arguments
        var environment = ProcessInfo.processInfo.environment
        environment["GIT_CONFIG_GLOBAL"] = "/dev/null"
        environment["GIT_CONFIG_SYSTEM"] = "/dev/null"
        environment["GIT_TERMINAL_PROMPT"] = "0"
        environment["LC_ALL"] = "C"
        environment["LANG"] = "C"
        environment["GIT_AUTHOR_NAME"] = "Alas Test"
        environment["GIT_AUTHOR_EMAIL"] = "alas-test@example.invalid"
        environment["GIT_COMMITTER_NAME"] = "Alas Test"
        environment["GIT_COMMITTER_EMAIL"] = "alas-test@example.invalid"
        process.environment = environment
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        process.standardInput = FileHandle.nullDevice
        try process.run()
        guard waitForExit(process, timeout: 30) else {
            throw TestFailure("git \(arguments.joined(separator: " ")) did not exit within 30s")
        }
        let stdout = String(decoding: stdoutPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let stderr = String(decoding: stderrPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        if process.terminationStatus != 0 {
            throw TestFailure(
                "git \(arguments.joined(separator: " ")) failed (\(process.terminationStatus)): \(stdout)\n\(stderr)"
            )
        }
        return stdout
    }
}

// MARK: - Fake bridge module

enum FakeBridgeModule {
    /// Python script used as `alas_bridge/__main__.py`. Behavior is selected by
    /// a `fake_bridge_mode` file inside the CWD (the runtime projection):
    ///   - normal:      token-protected `GET /api/v1/health`
    ///   - exit_early:  logs and exits 3 before serving
    ///   - ignore_term: ignores SIGTERM/SIGINT (forces SIGKILL escalation)
    ///   - no_health:   stays alive without listening (readiness timeout)
    ///   - sleeper:     just sleeps
    static let mainPy = #"""
import json
import os
import signal
import socketserver
import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

MODE = ""
mode_path = os.path.join(os.getcwd(), "fake_bridge_mode")
if os.path.exists(mode_path):
    try:
        with open(mode_path, "r", encoding="utf-8") as fh:
            MODE = fh.read().strip()
    except OSError:
        MODE = ""

TOKEN = os.environ.get("ALAS_BRIDGE_TOKEN", "")
PORT = int(os.environ.get("ALAS_BRIDGE_PORT", "0"))
HOST = os.environ.get("ALAS_BRIDGE_HOST", "127.0.0.1")

if MODE == "sleeper":
    time.sleep(300)
    sys.exit(0)

if MODE == "exit_early":
    print("fake bridge exiting early: requested", flush=True)
    print("fake bridge error detail on stderr", file=sys.stderr, flush=True)
    sys.exit(3)

if MODE == "ignore_term":
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
    signal.signal(signal.SIGINT, signal.SIG_IGN)

dump = {
    "ALAS_BRIDGE_TOKEN": os.environ.get("ALAS_BRIDGE_TOKEN"),
    "ALAS_BRIDGE_PORT": os.environ.get("ALAS_BRIDGE_PORT"),
    "ALAS_BRIDGE_HOST": os.environ.get("ALAS_BRIDGE_HOST"),
    "ALAS_OCR_BACKEND": os.environ.get("ALAS_OCR_BACKEND"),
    "ALAS_OCR_MODEL_DIR": os.environ.get("ALAS_OCR_MODEL_DIR"),
    "ALAS_UPSTREAM_SHA": os.environ.get("ALAS_UPSTREAM_SHA"),
    "PYTHONPATH": os.environ.get("PYTHONPATH"),
    "PYTHONDONTWRITEBYTECODE": os.environ.get("PYTHONDONTWRITEBYTECODE"),
    "PYTHONUNBUFFERED": os.environ.get("PYTHONUNBUFFERED"),
    "ALAS_PROFILE": os.environ.get("ALAS_PROFILE"),
}
with open(os.path.join(os.getcwd(), "bridge_env_dump.json"), "w", encoding="utf-8") as fh:
    json.dump(dump, fh)
with open(os.path.join(os.getcwd(), "bridge_cwd.txt"), "w", encoding="utf-8") as fh:
    fh.write(os.getcwd())
with open(os.path.join(os.getcwd(), "bridge_pid.txt"), "w", encoding="utf-8") as fh:
    fh.write(str(os.getpid()))
with open(os.path.join(os.getcwd(), "bridge_pgid.txt"), "w", encoding="utf-8") as fh:
    fh.write(str(os.getpgrp()))


class FastHTTPServer(ThreadingHTTPServer):
    # HTTPServer.server_bind calls socket.getfqdn(), which can block for
    # seconds on slow-DNS hosts (CI runners) before the port is listening.
    def server_bind(self):
        socketserver.TCPServer.server_bind(self)
        host, port = self.server_address[:2]
        self.server_name = host
        self.server_port = port


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):
        pass

    def _send(self, code, payload):
        body = json.dumps(payload).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.path == "/api/v1/health":
            if MODE == "no_health":
                self._send(503, {"detail": "starting"})
                return
            if self.headers.get("Authorization") != "Bearer " + TOKEN:
                self._send(401, {"detail": "unauthorized"})
                return
            self._send(200, {
                "status": "ok",
                "version": "test",
                "bridge_pid": os.getpid(),
                "upstream_sha": None,
                "ocr_backend": os.environ.get("ALAS_OCR_BACKEND"),
                "ocr_model_dir": os.environ.get("ALAS_OCR_MODEL_DIR"),
                "port": PORT,
                "uptime_seconds": 0.1,
                "instances_summary": {"total": 0},
            })
        else:
            self._send(404, {"detail": "not found"})

    def do_POST(self):
        self._send(404, {"detail": "not found"})


if MODE == "no_health":
    print("fake bridge not serving health yet", flush=True)
    while True:
        time.sleep(1)

server = FastHTTPServer((HOST, PORT), Handler)
print("fake bridge listening on %s:%s" % (HOST, PORT), flush=True)
try:
    server.serve_forever()
except KeyboardInterrupt:
    pass
"""#

    static func install(into workspace: TestWorkspace) throws {
        let packageDir = workspace.resources.appendingPathComponent("alas_bridge", isDirectory: true)
        try writeFile(packageDir.appendingPathComponent("__init__.py"), "")
        try writeFile(packageDir.appendingPathComponent("__main__.py"), mainPy)
    }
}
