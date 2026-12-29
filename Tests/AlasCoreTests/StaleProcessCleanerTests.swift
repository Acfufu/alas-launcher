import XCTest
import Darwin
@testable import AlasCore

final class StaleProcessCleanerTests: XCTestCase {
    // MARK: Ownership predicate

    func testOwnershipPredicateRequiresThisProfilesVenvAndBridgeModule() {
        let venv = URL(fileURLWithPath: "/tmp/example/home/Library/Application Support/Alas-Dev/venv")
        let python = venv.path + "/bin/python"

        XCTAssertTrue(StaleProcessCleaner.isOwnedBridgeCommand("\(python) -m alas_bridge --port 22367", venvDir: venv))
        XCTAssertTrue(StaleProcessCleaner.isOwnedBridgeCommand("\(venv.path)/bin/python3 -m alas_bridge", venvDir: venv))
        XCTAssertTrue(StaleProcessCleaner.isOwnedBridgeCommand("\(venv.path)/bin/python3.15 -u -m alas_bridge", venvDir: venv))

        // Other venv prefix with same leading string is not this profile.
        XCTAssertFalse(StaleProcessCleaner.isOwnedBridgeCommand("\(venv.path)-other/bin/python -m alas_bridge", venvDir: venv))
        // Missing module name.
        XCTAssertFalse(StaleProcessCleaner.isOwnedBridgeCommand("\(python) -m module.cli run web --port 22367", venvDir: venv))
        // Different interpreter.
        XCTAssertFalse(StaleProcessCleaner.isOwnedBridgeCommand("/usr/bin/python3 -m alas_bridge", venvDir: venv))
        // The live legacy ALAS stack (must NEVER match).
        XCTAssertFalse(StaleProcessCleaner.isOwnedBridgeCommand(
            "/Applications/AzurLaneAutoScript.app/Contents/AzurLaneAutoScript/.venv/bin/python -m module.cli run web --host 127.0.0.1 --port 22267 --no-open",
            venvDir: venv
        ))
        // Prod venv while cleaning Dev profile (and vice versa) must not match.
        let prodVenv = URL(fileURLWithPath: "/tmp/example/home/Library/Application Support/Alas/venv")
        XCTAssertFalse(StaleProcessCleaner.isOwnedBridgeCommand(
            "\(prodVenv.path)/bin/python -m alas_bridge",
            venvDir: venv
        ))
    }

    // MARK: ps parsing

    func testSystemProcessListerParse() {
        let text = """
          101   101   501 /usr/bin/python3 -m alas_bridge --host 127.0.0.1
          202   202   501 /bin/sleep 300
        garbage line here
          303 303 501
        not-a-pid 1 1 cmd
          404   404   501 command with   internal   spaces
        \r
          505\t505\t501\tpython3 -c pass
        """
        let parsed = SystemProcessLister.parse(text)
        XCTAssertEqual(parsed, [
            ProcessSnapshot(pid: 101, pgid: 101, uid: 501, command: "/usr/bin/python3 -m alas_bridge --host 127.0.0.1"),
            ProcessSnapshot(pid: 202, pgid: 202, uid: 501, command: "/bin/sleep 300"),
            ProcessSnapshot(pid: 404, pgid: 404, uid: 501, command: "command with   internal   spaces"),
            ProcessSnapshot(pid: 505, pgid: 505, uid: 501, command: "python3 -c pass"),
        ])
        XCTAssertTrue(SystemProcessLister.parse("").isEmpty)
    }

    // MARK: Real-process safety

    /// Decoy `sleep` referenced by runtime.json: ownership fails, so it is
    /// refused and left alive; runtime.json is removed.
    func testDecoyProcessInRuntimeJSONIsRefusedAndNotKilled() async throws {
        let workspace = try TestWorkspace(label: "stale-decoy")
        let paths = workspace.makePaths(profile: .dev, useResources: false)
        try paths.ensureDirectories()

        let decoy = Process()
        decoy.executableURL = URL(fileURLWithPath: "/bin/sleep")
        decoy.arguments = ["300"]
        try decoy.run()
        let decoyPid = decoy.processIdentifier
        defer {
            if decoy.isRunning { decoy.terminate() }
            waitForExit(decoy, timeout: 2)
        }
        XCTAssertTrue(processExists(decoyPid))

        let store = RuntimeFileStore(paths: paths)
        try store.save(RuntimeInfo(port: 22367, token: "decoy-token", pid: decoyPid))

        let cleaner = StaleProcessCleaner(gracePeriod: 0.2)
        let report = await cleaner.clean(paths: paths, expectedPort: 22367)

        XCTAssertTrue(report.runtimeFilePresent)
        XCTAssertEqual(report.inspectedRuntimePID, decoyPid)
        XCTAssertTrue(report.killedPIDs.isEmpty, "killed: \(report.killedPIDs)")
        XCTAssertTrue(report.refused.contains { $0.pid == decoyPid }, "refused: \(report.refused)")
        XCTAssertTrue(report.removedRuntimeFile)
        XCTAssertFalse(fileExists(paths.runtimeFile))
        XCTAssertNil(store.load())

        // Give any (incorrect) signal time to land, then verify it is alive.
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertTrue(processExists(decoyPid), "decoy sleep process must never be killed")
        XCTAssertTrue(decoy.isRunning)
    }

    /// Foreign commands (legacy ALAS style, other venv, other uid) are never
    /// signalled even when their PIDs are real live processes.
    func testForeignCommandsAreNeverSignalled() async throws {
        let workspace = try TestWorkspace(label: "stale-foreign")
        let paths = workspace.makePaths(profile: .dev, useResources: false)
        try paths.ensureDirectories()

        func spawnSleep() throws -> Process {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sleep")
            process.arguments = ["300"]
            try process.run()
            return process
        }
        let legacy = try spawnSleep()
        let otherVenv = try spawnSleep()
        let otherUser = try spawnSleep()
        defer {
            let processes = [legacy, otherVenv, otherUser]
            for process in processes where process.isRunning {
                process.terminate()
            }
            for process in processes {
                waitForExit(process, timeout: 2)
            }
        }

        let legacyPid = legacy.processIdentifier
        let otherVenvPid = otherVenv.processIdentifier
        let otherUserPid = otherUser.processIdentifier
        let ownVenv = paths.venvDir
        let otherVenvDir = workspace.path("other-profile/venv")
        let uid = getuid()

        let snapshots = [
            ProcessSnapshot(
                pid: legacyPid,
                pgid: legacyPid,
                uid: uid,
                command: "/Applications/AzurLaneAutoScript.app/Contents/AzurLaneAutoScript/.venv/bin/python -m module.cli run web --host 127.0.0.1 --port 22267 --no-open"
            ),
            ProcessSnapshot(
                pid: otherVenvPid,
                pgid: otherVenvPid,
                uid: uid,
                command: "\(otherVenvDir.path)/bin/python -m alas_bridge --port 22367"
            ),
            ProcessSnapshot(
                pid: otherUserPid,
                pgid: otherUserPid,
                uid: uid &+ 1,
                command: "\(ownVenv.path)/bin/python -m alas_bridge --port 22367"
            ),
        ]
        let cleaner = StaleProcessCleaner(gracePeriod: 0.2, lister: StaticProcessLister(snapshots: snapshots))
        let report = await cleaner.clean(paths: paths, expectedPort: 22367)

        XCTAssertEqual(report.scannedCount, 3)
        XCTAssertTrue(report.killedPIDs.isEmpty, "killed: \(report.killedPIDs)")
        XCTAssertTrue(report.refused.isEmpty)
        XCTAssertFalse(report.runtimeFilePresent)
        XCTAssertFalse(report.removedRuntimeFile)

        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertTrue(processExists(legacyPid))
        XCTAssertTrue(processExists(otherVenvPid))
        XCTAssertTrue(processExists(otherUserPid))
        XCTAssertTrue(legacy.isRunning)
        XCTAssertTrue(otherVenv.isRunning)
        XCTAssertTrue(otherUser.isRunning)
    }

    /// An owned stale bridge process (this profile's venv path + alas_bridge)
    /// is terminated and runtime.json removed. Uses a `/usr/bin/tail` symlink
    /// as `<venv>/bin/python` so argv matches the ownership predicate.
    func testOwnedStaleBridgeProcessIsKilledAndRuntimeFileRemoved() async throws {
        let workspace = try TestWorkspace(label: "stale-owned")
        let paths = workspace.makePaths(profile: .dev, useResources: false)
        try paths.ensureDirectories()

        let python = paths.venvDir.appendingPathComponent("bin/python")
        try FileManager.default.createDirectory(
            at: python.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try FileManager.default.createSymbolicLink(atPath: python.path, withDestinationPath: "/usr/bin/tail")
        let marker = workspace.path("marker/alas_bridge")
        try writeFile(marker, "marker\n")
        let log = workspace.path("owned-child.log")

        let request = ProcessGroupSpawner.Request(
            executable: python.path,
            arguments: ["-f", marker.path],
            environment: ProcessInfo.processInfo.environment,
            workingDirectory: workspace.root.path,
            stdoutPath: log.path,
            stderrPath: log.path
        )
        let pid = try ProcessGroupSpawner.spawn(request)
        let handle = ChildProcessHandle(pid: pid)
        defer {
            if handle.isRunning {
                handle.signalGroup(SIGKILL)
            }
        }
        XCTAssertTrue(processExists(pid))

        // Confirm the real ps listing exposes an owned-looking command.
        let listed = await SystemProcessLister().listProcesses()
        let own = listed.first { $0.pid == pid }
        XCTAssertNotNil(own, "spawned tail not visible in ps")
        XCTAssertTrue(
            StaleProcessCleaner.isOwnedBridgeCommand(own?.command ?? "", venvDir: paths.venvDir),
            "command was: \(own?.command ?? "nil")"
        )

        let store = RuntimeFileStore(paths: paths)
        try store.save(RuntimeInfo(port: 22367, token: "decoy-token", pid: pid))

        let cleaner = StaleProcessCleaner(gracePeriod: 0.4)
        let report = await cleaner.clean(paths: paths, expectedPort: 22367)

        XCTAssertTrue(report.runtimeFilePresent)
        XCTAssertEqual(report.inspectedRuntimePID, pid)
        XCTAssertEqual(report.killedPIDs, [pid])
        XCTAssertTrue(report.refused.isEmpty)
        XCTAssertTrue(report.removedRuntimeFile)
        XCTAssertFalse(fileExists(paths.runtimeFile))
        XCTAssertNil(store.load())

        let exitStatus = await handle.waitForExit(timeout: 5)
        XCTAssertNotNil(exitStatus, "owned stale process should have been terminated")
        XCTAssertFalse(handle.isRunning)
        assertTrue(await waitUntilProcessGone(pid, timeout: 5))
    }

    /// A runtime.json pointing at an already-dead PID is cleaned without
    /// killing anything or reporting refusals.
    func testDeadRuntimePIDIsCleanedQuietly() async throws {
        let workspace = try TestWorkspace(label: "stale-deadpid")
        let paths = workspace.makePaths(profile: .dev, useResources: false)
        try paths.ensureDirectories()

        let dead = Process()
        dead.executableURL = URL(fileURLWithPath: "/bin/sleep")
        dead.arguments = ["0.05"]
        try dead.run()
        let deadPid = dead.processIdentifier
        waitForExit(dead, timeout: 3)
        XCTAssertFalse(dead.isRunning)
        XCTAssertFalse(processExists(deadPid))

        let store = RuntimeFileStore(paths: paths)
        try store.save(RuntimeInfo(port: 22367, token: "decoy-token", pid: deadPid))

        let cleaner = StaleProcessCleaner(gracePeriod: 0.1)
        let report = await cleaner.clean(paths: paths, expectedPort: 22367)

        XCTAssertTrue(report.runtimeFilePresent)
        XCTAssertEqual(report.inspectedRuntimePID, deadPid)
        XCTAssertTrue(report.killedPIDs.isEmpty)
        XCTAssertTrue(report.refused.isEmpty)
        XCTAssertTrue(report.removedRuntimeFile)
        XCTAssertFalse(fileExists(paths.runtimeFile))
    }
}
