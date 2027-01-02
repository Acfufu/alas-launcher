import Foundation
import XCTest
@testable import AlasCore

// MARK: - Clock

final class FakeClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(_ start: Date = Date(timeIntervalSince1970: 1_700_000_000)) {
        self.current = start
    }

    var now: Date {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    func advance(_ seconds: TimeInterval) {
        lock.lock()
        current = current.addingTimeInterval(seconds)
        lock.unlock()
    }

    func set(_ date: Date) {
        lock.lock()
        current = date
        lock.unlock()
    }

    func provider() -> @Sendable () -> Date {
        let clock = self
        return { clock.now }
    }
}

// MARK: - Settings box

final class SettingsBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: AppSettings

    init(_ settings: AppSettings = AppSettings()) {
        self.value = settings
    }

    var settings: AppSettings {
        get {
            lock.lock()
            defer { lock.unlock() }
            return value
        }
        set {
            lock.lock()
            value = newValue
            lock.unlock()
        }
    }

    func update(_ transform: (inout AppSettings) -> Void) {
        lock.lock()
        transform(&value)
        lock.unlock()
    }

    func provider() -> @Sendable () -> AppSettings {
        let box = self
        return { box.settings }
    }
}

// MARK: - Synchronization helpers

/// One-shot / gate used to hold a fake spawn in flight.
actor AsyncGate {
    private var isOpen = false
    private var arrivals = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var arrivalWaiters: [CheckedContinuation<Void, Never>] = []

    func arriveAndWait() async {
        arrivals += 1
        let pending = arrivalWaiters
        arrivalWaiters.removeAll()
        for continuation in pending { continuation.resume() }
        if isOpen { return }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func waitForArrival() async {
        if arrivals > 0 { return }
        await withCheckedContinuation { continuation in
            arrivalWaiters.append(continuation)
        }
    }

    func open() {
        isOpen = true
        let pending = waiters
        waiters.removeAll()
        for continuation in pending { continuation.resume() }
    }
}

actor EventCollector {
    private var events: [EmuEvent] = []
    private var consumer: Task<Void, Never>?

    func start(_ stream: AsyncStream<EmuEvent>) {
        guard consumer == nil else { return }
        consumer = Task { [weak self] in
            for await event in stream {
                await self?.append(event)
            }
        }
    }

    private func append(_ event: EmuEvent) {
        events.append(event)
    }

    func all() -> [EmuEvent] {
        events
    }

    func waitForCount(_ count: Int, timeout: TimeInterval = 2.0) async -> [EmuEvent] {
        let deadline = Date().addingTimeInterval(timeout)
        while events.count < count && Date() < deadline {
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
        return events
    }

    func settle(_ nanoseconds: UInt64 = 25_000_000) async {
        try? await Task.sleep(nanoseconds: nanoseconds)
    }

    func stop() {
        consumer?.cancel()
        consumer = nil
    }
}

// MARK: - Fake emulator process control

enum FakeShellReply: Sendable, Equatable {
    case text(String)
    case timeout
}

struct FakeAVDState: Sendable, Equatable {
    var name: String
    var running: Bool = false
    var qemuVisible: Bool = true
    var headless: Bool = false
    var port: UInt16?
    var pid: Int32 = 0
    var serial: String?
}

/// Fully in-memory `EmulatorProcessControl`: never spawns a real process and
/// never runs real `adb`/`emulator`. Tests configure fake AVDs, fake ps lines,
/// fake adb outputs and containment flags.
final class FakeEmulatorProcessControl: EmulatorProcessControl, @unchecked Sendable {
    private let lock = NSLock()
    private var avds: [String: FakeAVDState] = [:]
    private var nextPID: Int32 = 4000

    var maaendPresent: Bool = false
    var maaendAfterKill: Bool = false
    var failSpawn: Bool = false
    var killShouldFail: Bool = false
    var killRemovesAVD: Bool = true
    var devicesShouldFail: Bool = false
    var timeoutSerials: Set<String> = []
    var shellReplies: [String: FakeShellReply] = [:]
    var bootCompletedReplies: [String: [String?]] = [:]
    var spawnBlocker: AsyncGate?
    var adbAvdNameDelay: TimeInterval = 0

    private(set) var invocations: [CommandInvocation] = []
    private(set) var spawnInvocations: [CommandInvocation] = []
    private(set) var killInvocations: [CommandInvocation] = []
    private(set) var shellInvocations: [CommandInvocation] = []
    private(set) var activeAvdNameProbes = 0
    private(set) var maxActiveAvdNameProbes = 0

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    func upsert(_ state: FakeAVDState) {
        locked {
            if state.pid == 0 {
                var copy = state
                nextPID += 1
                copy.pid = nextPID
                avds[state.name] = copy
            } else {
                avds[state.name] = state
            }
        }
    }

    func configure(name: String, _ body: (inout FakeAVDState) -> Void) {
        locked {
            var state = avds[name] ?? FakeAVDState(name: name)
            body(&state)
            avds[name] = state
        }
    }

    func removeRunning(_ name: String) {
        locked {
            avds[name]?.running = false
        }
    }

    func setRunning(_ name: String, _ running: Bool) {
        locked {
            avds[name]?.running = running
        }
    }

    func setShellReply(_ reply: FakeShellReply, for serial: String) {
        locked {
            shellReplies[serial] = reply
        }
    }

    func setBootCompletedReplies(_ replies: [String?], for serial: String) {
        locked {
            bootCompletedReplies[serial] = replies
        }
    }

    func setMaaEnd(_ present: Bool) {
        locked {
            maaendPresent = present
        }
    }

    func setDevicesShouldFail(_ value: Bool) {
        locked { devicesShouldFail = value }
    }

    func setKillShouldFail(_ value: Bool) {
        locked { killShouldFail = value }
    }

    func setKillRemovesAVD(_ value: Bool) {
        locked { killRemovesAVD = value }
    }

    func setFailSpawn(_ value: Bool) {
        locked { failSpawn = value }
    }

    func setMaaendAfterKill(_ value: Bool) {
        locked { maaendAfterKill = value }
    }

    func setTimeoutSerials(_ serials: Set<String>) {
        locked { timeoutSerials = serials }
    }

    func setSpawnBlocker(_ gate: AsyncGate?) {
        locked { spawnBlocker = gate }
    }

    func setAdbAvdNameDelay(_ delay: TimeInterval) {
        locked { adbAvdNameDelay = delay }
    }

    func count(_ predicate: (CommandInvocation) -> Bool) -> Int {
        locked { invocations.filter(predicate).count }
    }

    func spawnCount() -> Int {
        locked { spawnInvocations.count }
    }

    func killCount() -> Int {
        locked { killInvocations.count }
    }

    func shellCount() -> Int {
        locked { shellInvocations.count }
    }

    func recordedInvocations() -> [CommandInvocation] {
        locked { invocations }
    }

    func recordedSpawnInvocations() -> [CommandInvocation] {
        locked { spawnInvocations }
    }

    func recordedKillInvocations() -> [CommandInvocation] {
        locked { killInvocations }
    }

    func recordedShellInvocations() -> [CommandInvocation] {
        locked { shellInvocations }
    }

    func maxProbeConcurrency() -> Int {
        locked { maxActiveAvdNameProbes }
    }

    func currentState(_ name: String) -> FakeAVDState? {
        locked { avds[name] }
    }

    private func buildPSOutput() -> String {
        var lines: [String] = []
        if maaendPresent {
            lines.append("900 /Applications/MaaEnd.app/Contents/MacOS/MaaEnd --serve")
        }
        for name in avds.keys.sorted() {
            guard let state = avds[name], state.running, state.qemuVisible else { continue }
            var command = "\(state.pid) /Users/test/Library/Android/sdk/emulator/qemu-system-aarch64 -avd \(name)"
            if let port = state.port {
                command += " -port \(port)"
            }
            if state.headless {
                command += " -no-window -feature GuestAngle"
            }
            lines.append(command)
        }
        return lines.joined(separator: "\n")
    }

    private func buildDevicesOutput() -> String {
        var lines = ["List of devices attached"]
        for name in avds.keys.sorted() {
            guard let state = avds[name], state.running, let serial = state.serial else { continue }
            lines.append("\(serial)\tdevice")
        }
        return lines.joined(separator: "\n")
    }

    private func avdName(forSerial serial: String) -> String? {
        for (name, state) in avds where state.serial == serial {
            return name
        }
        return nil
    }

    func runProbe(_ invocation: CommandInvocation) async -> String? {
        locked { invocations.append(invocation) }
        let executable = invocation.executable.lastPathComponent
        if executable == "ps" || invocation.executable.path == "/bin/ps" {
            return locked { buildPSOutput() }
        }
        guard executable == "adb" else { return nil }
        let args = invocation.arguments
        if args == ["devices"] {
            return locked {
                if devicesShouldFail { return nil }
                return buildDevicesOutput()
            }
        }
        guard args.count >= 2, args[0] == "-s" else { return nil }
        let serial = args[1]
        if args == ["-s", serial, "emu", "avd", "name"] {
            let delay = locked { adbAvdNameDelay }
            let shouldTimeout = locked { timeoutSerials.contains(serial) }
            locked {
                activeAvdNameProbes += 1
                maxActiveAvdNameProbes = max(maxActiveAvdNameProbes, activeAvdNameProbes)
            }
            defer {
                locked { activeAvdNameProbes -= 1 }
            }
            if delay > 0 {
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
            if shouldTimeout { return nil }
            return locked {
                guard let name = avdName(forSerial: serial), let state = avds[name], state.running else {
                    return nil
                }
                return "\(name)\nOK\n"
            }
        }
        if args == ["-s", serial, "emu", "kill"] {
            locked { killInvocations.append(invocation) }
            return locked {
                if killShouldFail { return nil }
                if let name = avdName(forSerial: serial), killRemovesAVD {
                    avds[name]?.running = false
                }
                if maaendAfterKill {
                    maaendPresent = true
                }
                return ""
            }
        }
        if args == ["-s", serial, "shell", "echo", "ok"] {
            locked { shellInvocations.append(invocation) }
            return locked {
                let reply = shellReplies[serial] ?? .text("ok\n")
                switch reply {
                case .text(let value): return value
                case .timeout: return nil
                }
            }
        }
        if args == ["-s", serial, "shell", "getprop", "sys.boot_completed"] {
            locked { shellInvocations.append(invocation) }
            return locked {
                guard var queue = bootCompletedReplies[serial], !queue.isEmpty else {
                    return "1\n"
                }
                let next = queue.removeFirst()
                if !queue.isEmpty {
                    bootCompletedReplies[serial] = queue
                } else {
                    bootCompletedReplies[serial] = [next]
                }
                return next
            }
        }
        return nil
    }

    func spawnDetached(_ invocation: CommandInvocation) async -> Result<Int32, EmulatorProcessControlError> {
        locked { spawnInvocations.append(invocation) }
        let blocker = locked { spawnBlocker }
        if let blocker {
            await blocker.arriveAndWait()
        }
        if locked({ failSpawn }) {
            return .failure(.launchFailed("fake spawn failed"))
        }
        let args = invocation.arguments
        guard let avdIndex = args.firstIndex(of: "-avd"), avdIndex + 1 < args.count else {
            return .failure(.launchFailed("missing -avd"))
        }
        let name = args[avdIndex + 1]
        let headless = args.contains("-no-window")
        var port: UInt16?
        if let portIndex = args.firstIndex(of: "-port"), portIndex + 1 < args.count {
            port = UInt16(args[portIndex + 1])
        }
        return locked {
            guard avds[name] != nil else {
                return .failure(.launchFailed("unknown fake avd \(name)"))
            }
            let pid = nextPID + 1
            nextPID += 1
            avds[name]?.running = true
            avds[name]?.qemuVisible = true
            avds[name]?.headless = headless
            avds[name]?.pid = pid
            if let port {
                avds[name]?.port = port
            } else if avds[name]?.port == nil {
                avds[name]?.port = pinnedPort(for: name)
            }
            return .success(pid)
        }
    }
}

// MARK: - Shared workspace helpers

func makeFakeEmulatorEnvironment(workspace: TestWorkspace) throws -> EmulatorEnvironment {
    let sdk = workspace.root.appendingPathComponent("fake-sdk", isDirectory: true)
    let avdHome = workspace.root.appendingPathComponent("fake-avd-home", isDirectory: true)
    let fm = FileManager.default
    try fm.createDirectory(at: avdHome, withIntermediateDirectories: true)
    try fm.createDirectory(at: sdk.appendingPathComponent("platform-tools", isDirectory: true), withIntermediateDirectories: true)
    try fm.createDirectory(at: sdk.appendingPathComponent("emulator", isDirectory: true), withIntermediateDirectories: true)
    try fm.createDirectory(at: sdk.appendingPathComponent("emulator/lib64/vulkan", isDirectory: true), withIntermediateDirectories: true)
    try Data("#!/bin/sh\n".utf8).write(to: sdk.appendingPathComponent("platform-tools/adb"))
    try Data("#!/bin/sh\n".utf8).write(to: sdk.appendingPathComponent("emulator/emulator"))
    try Data("{}".utf8).write(to: sdk.appendingPathComponent(EmulatorLaunch.moltenVKICDRelativePath))
    for name in ["Azurelane", "Arknight", "Endfield"] {
        try Data("avd.ini.encoding=UTF-8\n".utf8).write(to: avdHome.appendingPathComponent("\(name).ini"))
    }
    return EmulatorEnvironment(sdkRoot: sdk, avdHome: avdHome)
}

func sleepAdvancing(_ clock: FakeClock, record: (@Sendable (TimeInterval) -> Void)? = nil) -> @Sendable (TimeInterval) async throws -> Void {
    { seconds in
        record?(seconds)
        clock.advance(seconds)
        try? await Task.sleep(nanoseconds: 1_000_000)
    }
}
