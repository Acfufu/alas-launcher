import Foundation
import Darwin

/// Snapshot of one live process (one `ps axww` scan pass).
public struct ProcessSnapshot: Sendable, Equatable {
    public let pid: Int32
    public let pgid: Int32
    public let uid: uid_t
    public let command: String

    public init(pid: Int32, pgid: Int32, uid: uid_t, command: String) {
        self.pid = pid
        self.pgid = pgid
        self.uid = uid
        self.command = command
    }
}

public protocol ProcessListing: Sendable {
    func listProcesses() async -> [ProcessSnapshot]
}

/// Single-pass `ps axww -o pid=,pgid=,uid=,command=` lister.
public struct SystemProcessLister: ProcessListing {
    public init() {}

    public func listProcesses() async -> [ProcessSnapshot] {
        let invocation = CommandInvocation(
            executable: URL(fileURLWithPath: "/bin/ps"),
            arguments: ["axww", "-o", "pid=,pgid=,uid=,command="],
            timeout: 10
        )
        guard let output = try? await SystemCommandRunner().run(invocation), output.succeeded else {
            return []
        }
        return Self.parse(output.stdout)
    }

    public static func parse(_ text: String) -> [ProcessSnapshot] {
        var results: [ProcessSnapshot] = []
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            let parts = line.split(maxSplits: 3, whereSeparator: \.isWhitespace).map(String.init)
            guard parts.count == 4,
                  let pid = Int32(parts[0]),
                  let pgid = Int32(parts[1]),
                  let uidValue = UInt32(parts[2]) else {
                continue
            }
            results.append(ProcessSnapshot(pid: pid, pgid: pgid, uid: uid_t(uidValue), command: parts[3]))
        }
        return results
    }
}

public struct RefusedProcess: Sendable, Equatable {
    public let pid: Int32
    public let reason: String

    public init(pid: Int32, reason: String) {
        self.pid = pid
        self.reason = reason
    }
}

public struct StaleCleanupReport: Sendable, Equatable {
    public var runtimeFilePresent: Bool = false
    public var inspectedRuntimePID: Int32?
    public var killedPIDs: [Int32] = []
    public var refused: [RefusedProcess] = []
    public var removedRuntimeFile: Bool = false
    public var scannedCount: Int = 0
}

/// Pre-start stale bridge cleanup with a strict ownership boundary.
///
/// A process is only killed when ALL of the following hold:
/// 1. it is owned by the current user (`uid == getuid()`),
/// 2. it is not us and not in our own process group,
/// 3. its command line references THIS profile's venv interpreter
///    (`<dataRoot>/venv/bin/python`) AND `alas_bridge`.
///
/// Ports alone are never evidence: the legacy
/// `/Applications/AzurLaneAutoScript.app` stack also listens on 22267, so
/// killing by port would be catastrophic. Processes referenced by
/// `state/runtime.json` that do not satisfy the ownership predicate are
/// reported under `refused` and left untouched.
public struct StaleProcessCleaner: Sendable {
    public let gracePeriod: TimeInterval
    public let lister: any ProcessListing

    public init(gracePeriod: TimeInterval = 2.0, lister: any ProcessListing = SystemProcessLister()) {
        self.gracePeriod = gracePeriod
        self.lister = lister
    }

    /// Ownership predicate: command line must reference this profile's venv
    /// interpreter and the bridge module.
    public static func isOwnedBridgeCommand(_ command: String, venvDir: URL) -> Bool {
        let venv = venvDir.standardizedFileURL.path
        guard command.contains(venv) else { return false }
        let hasInterpreter = command.contains(venv + "/bin/python")
            || command.contains(venv + "/bin/python3")
            || command.contains(venv + "/bin/python3.")
        guard hasInterpreter else { return false }
        return command.contains("alas_bridge")
    }

    @discardableResult
    public func clean(paths: AppPaths, expectedPort: Int) async -> StaleCleanupReport {
        var report = StaleCleanupReport()
        let store = RuntimeFileStore(paths: paths)
        let runtimeInfo = store.load()
        let runtimeFileExists = FileManager.default.fileExists(atPath: paths.runtimeFile.path)
        report.runtimeFilePresent = runtimeFileExists
        report.inspectedRuntimePID = runtimeInfo?.pid

        let processes = await lister.listProcesses()
        report.scannedCount = processes.count
        let byPID = Dictionary(processes.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })
        let ownPID = getpid()
        let ownPGID = getpgrp()
        let ownUID = getuid()
        let venvDir = paths.venvDir

        var toKill: [Int32: ProcessSnapshot] = [:]

        for snapshot in processes {
            guard snapshot.pid != ownPID, snapshot.pgid != ownPGID else { continue }
            guard snapshot.uid == ownUID else { continue }
            if Self.isOwnedBridgeCommand(snapshot.command, venvDir: venvDir) {
                toKill[snapshot.pid] = snapshot
            }
        }

        if let runtimeInfo {
            let pid = runtimeInfo.pid
            if let snapshot = byPID[pid] {
                if Self.isOwnedBridgeCommand(snapshot.command, venvDir: venvDir), snapshot.uid == ownUID,
                   snapshot.pid != ownPID, snapshot.pgid != ownPGID {
                    toKill[pid] = snapshot
                } else {
                    report.refused.append(RefusedProcess(
                        pid: pid,
                        reason: "runtime.json pid \(pid) is alive but its command does not reference this profile's bridge (\(venvDir.path)/bin/python + alas_bridge)"
                    ))
                }
            }
            // pid not found => stale runtime.json from a dead process.
        }

        for pid in toKill.keys.sorted() {
            guard let snapshot = toKill[pid] else { continue }
            await terminate(snapshot: snapshot)
            report.killedPIDs.append(pid)
        }

        if runtimeFileExists {
            store.remove()
            report.removedRuntimeFile = true
        }
        return report
    }

    private func terminate(snapshot: ProcessSnapshot) async {
        let pid = snapshot.pid
        // Signal the whole process group only when the target leads its own
        // group; otherwise signal just the PID (never a shared group).
        let killsGroup = snapshot.pgid == pid && snapshot.pgid > 1 && snapshot.pgid != getpgrp()
        signal(pid: pid, pgid: snapshot.pgid, killsGroup: killsGroup, signal: SIGTERM)
        let deadline = Date().addingTimeInterval(gracePeriod)
        while Date() < deadline {
            if kill(pid, 0) != 0 && errno == ESRCH { return }
            try? await Task.sleep(nanoseconds: 25_000_000)
        }
        if kill(pid, 0) == 0 || errno == EPERM {
            signal(pid: pid, pgid: snapshot.pgid, killsGroup: killsGroup, signal: SIGKILL)
            let killDeadline = Date().addingTimeInterval(1.0)
            while Date() < killDeadline {
                if kill(pid, 0) != 0 && errno == ESRCH { return }
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
        }
    }

    private func signal(pid: Int32, pgid: Int32, killsGroup: Bool, signal sig: Int32) {
        if killsGroup {
            _ = kill(-pgid, sig)
        } else {
            _ = kill(pid, sig)
        }
    }
}
