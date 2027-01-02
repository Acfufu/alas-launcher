import Darwin
import Foundation
import XCTest
@testable import AlasCore

private func sendUnixJSON(
    socketPath: String,
    payload: Data,
    sendDelay: TimeInterval = 0
) throws -> Data {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    XCTAssertGreaterThanOrEqual(fd, 0)
    defer { close(fd) }

    var noSigPipe: Int32 = 1
    _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let bytes = Array(socketPath.utf8)
    withUnsafeMutableBytes(of: &addr.sun_path) { buf in
        for (i, b) in bytes.enumerated() { buf[i] = b }
        buf[bytes.count] = 0
    }
    #if os(macOS)
    addr.sun_len = UInt8(MemoryLayout.offset(of: \sockaddr_un.sun_path)! + bytes.count + 1)
    #endif
    let rc = withUnsafePointer(to: &addr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
            Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    guard rc == 0 else {
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }

    if sendDelay > 0 {
        Thread.sleep(forTimeInterval: sendDelay)
    }

    var wire = payload
    wire.append(0x0A)
    wire.withUnsafeBytes { raw in
        guard let base = raw.baseAddress else { return }
        var sent = 0
        while sent < wire.count {
            let n = send(fd, base.advanced(by: sent), wire.count - sent, 0)
            if n <= 0 { break }
            sent += n
        }
    }

    var out = Data()
    var chunk = [UInt8](repeating: 0, count: 4096)
    while true {
        let n = recv(fd, &chunk, chunk.count, 0)
        if n <= 0 { break }
        out.append(chunk, count: n)
        if out.contains(0x0A) { break }
    }
    return out
}

final class EmulatorRecoveryAndControlTests: XCTestCase {
    // MARK: Ownership tracking & persistence

    func testOwnershipTracksManagedVsExternalAcrossRestartsAndTakeover() async throws {
        let workspace = try TestWorkspace(label: "ownership")
        let env = try makeFakeEmulatorEnvironment(workspace: workspace)
        let store = EmulatorOwnershipStore(fileURL: workspace.root.appendingPathComponent("ownership.json"))
        let control = FakeEmulatorProcessControl()
        let settings = SettingsBox(AppSettings(
            emulatorControlTier: .manual,
            emulatorDefaultHeadless: true,
            emulatorQuickSwitch: false,
            emulatorIdleRestartMode: .off
        ))
        let clock = FakeClock()
        let sleeper = sleepAdvancing(clock)

        control.upsert(FakeAVDState(
            name: "Azurelane",
            running: true,
            headless: true,
            port: 5554,
            pid: 7001,
            serial: "emulator-5554"
        ))

        let fleet1 = EmulatorFleet(
            environment: env,
            settingsProvider: settings.provider(),
            processControl: control,
            ownershipStore: store,
            now: clock.provider(),
            sleeper: sleeper
        )

        // Pre-existing emulator not spawned by Alas is flagged external.
        var snap = await fleet1.refresh()
        var azure = try XCTUnwrap(snap.avds.first { $0.name == "Azurelane" })
        XCTAssertEqual(azure.ownership, .external)

        // Takeover via restart works even when quickSwitch=false and idleRestart=off.
        let newPid = try await fleet1.restart(avd: "Azurelane")
        XCTAssertNotEqual(newPid, 7001)
        XCTAssertEqual(store.load()["Azurelane"], newPid)

        snap = await fleet1.refresh()
        azure = try XCTUnwrap(snap.avds.first { $0.name == "Azurelane" })
        XCTAssertEqual(azure.ownership, .managed)
        XCTAssertEqual(azure.mode, .headless)
        XCTAssertEqual(azure.pid, newPid)

        // A new EmulatorFleet instance (simulating Alas.app relaunch) still sees it as managed.
        let fleet2 = EmulatorFleet(
            environment: env,
            settingsProvider: settings.provider(),
            processControl: control,
            ownershipStore: store,
            now: clock.provider(),
            sleeper: sleeper
        )
        snap = await fleet2.refresh()
        azure = try XCTUnwrap(snap.avds.first { $0.name == "Azurelane" })
        XCTAssertEqual(azure.ownership, .managed)

        // If an external script replaces the PID, refresh detects external and prunes the stale record.
        control.configure(name: "Azurelane") { state in
            state.pid = 8888
        }
        snap = await fleet2.refresh()
        azure = try XCTUnwrap(snap.avds.first { $0.name == "Azurelane" })
        XCTAssertEqual(azure.ownership, .external)
        XCTAssertNil(store.load()["Azurelane"])

        // When stopped, ownership becomes nil.
        control.removeRunning("Azurelane")
        snap = await fleet2.refresh()
        azure = try XCTUnwrap(snap.avds.first { $0.name == "Azurelane" })
        XCTAssertNil(azure.ownership)
    }

    func testRestartGatingRefusesBeforeKillAndHaltsOnPostKillMutex() async throws {
        let workspace = try TestWorkspace(label: "restart-gates")
        let env = try makeFakeEmulatorEnvironment(workspace: workspace)
        let control = FakeEmulatorProcessControl()
        control.upsert(FakeAVDState(
            name: "Azurelane",
            running: true,
            headless: true,
            port: 5554,
            serial: "emulator-5554"
        ))
        let settings = SettingsBox(AppSettings(emulatorControlTier: .readonly))
        let clock = FakeClock()
        let fleet = EmulatorFleet(
            environment: env,
            settingsProvider: settings.provider(),
            processControl: control,
            now: clock.provider(),
            sleeper: sleepAdvancing(clock)
        )

        // Read-only tier refuses before kill.
        do {
            _ = try await fleet.restart(avd: "Azurelane")
            XCTFail("expected readOnly")
        } catch let error as EmulatorFleetError {
            XCTAssertEqual(error, .readOnly)
        }
        XCTAssertEqual(control.killCount(), 0)

        // MaaEnd mutex before kill refuses.
        settings.update { $0.emulatorControlTier = .manual }
        control.setMaaEnd(true)
        do {
            _ = try await fleet.restart(avd: "Azurelane")
            XCTFail("expected maaendMutex")
        } catch let error as EmulatorFleetError {
            XCTAssertEqual(error, .maaendMutex)
        }
        XCTAssertEqual(control.killCount(), 0)

        // MaaEnd appearing mid-restart aborts relaunch.
        control.setMaaEnd(false)
        control.setMaaendAfterKill(true)
        do {
            _ = try await fleet.restart(avd: "Azurelane", headless: false)
            XCTFail("expected maaendMutex after kill")
        } catch let error as EmulatorFleetError {
            XCTAssertEqual(error, .maaendMutex)
        }
        XCTAssertEqual(control.killCount(), 1)
        XCTAssertEqual(control.spawnCount(), 0)
    }

    func testIdleRestartCandidatesIncludeExternalHeadlessOnlyWhenEnabled() async throws {
        let workspace = try TestWorkspace(label: "idle-external")
        let env = try makeFakeEmulatorEnvironment(workspace: workspace)
        let control = FakeEmulatorProcessControl()
        let settings = SettingsBox(AppSettings(
            emulatorControlTier: .manual,
            emulatorIdleRestartMode: .standard
        ))
        let clock = FakeClock()
        let fleet = EmulatorFleet(
            environment: env,
            settingsProvider: settings.provider(),
            processControl: control,
            now: clock.provider(),
            sleeper: sleepAdvancing(clock)
        )
        control.upsert(FakeAVDState(
            name: "Azurelane",
            running: true,
            headless: true,
            port: 5554,
            serial: "emulator-5554"
        ))
        control.upsert(FakeAVDState(
            name: "Arknight",
            running: true,
            headless: false,
            port: 5556,
            serial: "emulator-5556"
        ))

        _ = await fleet.refresh()
        // Default includeExternal=false stays gated on uptime/activity.
        let regular = await fleet.idleRestartCandidates()
        XCTAssertEqual(regular, [])
        // includeExternal=true surfaces external headless AVDs, never windowed ones.
        let withExternal = await fleet.idleRestartCandidates(includeExternal: true)
        XCTAssertEqual(withExternal, ["Azurelane"])

        // Mode .off suppresses even external takeover candidates.
        settings.update { $0.emulatorIdleRestartMode = .off }
        let disabled = await fleet.idleRestartCandidates(includeExternal: true)
        XCTAssertEqual(disabled, [])

        // After takeover, ownership becomes .managed so it is no longer an external candidate.
        settings.update { $0.emulatorIdleRestartMode = .standard }
        _ = try await fleet.restart(avd: "Azurelane")
        _ = await fleet.refresh()
        let afterTakeover = await fleet.idleRestartCandidates(includeExternal: true)
        XCTAssertEqual(afterTakeover, [])
    }

    func testWaitForBootCompletedPollsUntilOneAndTimesOut() async throws {
        let workspace = try TestWorkspace(label: "boot-wait")
        let env = try makeFakeEmulatorEnvironment(workspace: workspace)
        let control = FakeEmulatorProcessControl()
        control.upsert(FakeAVDState(
            name: "Azurelane",
            running: true,
            headless: true,
            port: 5554,
            serial: "emulator-5554"
        ))
        control.setBootCompletedReplies([nil, "0\n", "1\n"], for: "emulator-5554")
        let clock = FakeClock()
        let sleeps = SleepRecorder()
        let fleet = EmulatorFleet(
            environment: env,
            settingsProvider: SettingsBox().provider(),
            processControl: control,
            now: clock.provider(),
            sleeper: sleepAdvancing(clock, record: { sleeps.append($0) })
        )

        let ok = await fleet.waitForBootCompleted(avd: "Azurelane", timeout: 10, pollInterval: 1.0)
        XCTAssertTrue(ok)
        XCTAssertEqual(sleeps.count, 2)

        // Never completes -> times out and returns false.
        control.setBootCompletedReplies(["0\n"], for: "emulator-5554")
        let timedOut = await fleet.waitForBootCompleted(avd: "Azurelane", timeout: 3, pollInterval: 1.0)
        XCTAssertFalse(timedOut)
    }

    // MARK: Process-group isolation

    func testSpawnDetachedPlacesChildInItsOwnProcessGroup() async throws {
        let control = SystemEmulatorProcessControl()
        let invocation = CommandInvocation(
            executable: URL(fileURLWithPath: "/bin/sleep"),
            arguments: ["5"],
            workingDirectory: nil,
            environment: nil,
            timeout: nil
        )
        let result = await control.spawnDetached(invocation)
        let pid: Int32
        switch result {
        case .success(let value):
            pid = value
        case .failure(let error):
            XCTFail("spawnDetached failed: \(error)")
            return
        }
        defer {
            _ = kill(-pid, SIGKILL)
            _ = kill(pid, SIGKILL)
        }
        let childPgid = getpgid(pid)
        XCTAssertEqual(childPgid, pid, "detached emulator must lead its own POSIX process group")
        XCTAssertNotEqual(childPgid, getpgrp())
    }

    // MARK: SchedulerRecoveryTracker guards

    func testSchedulerRecoveryTrackerEnforcesAllGuardsAndBreaker() {
        let policy = SchedulerRecoveryPolicy(recoveryWindow: 120, maxAutoRestarts: 2, breakerWindow: 1800)
        var tracker = SchedulerRecoveryTracker(policy: policy)
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)

        let crashed = InstanceSummary(name: "alas", mod: "alas", modified: nil, state: 3, alive: false, runningFunc: nil, pid: nil)
        let other = InstanceSummary(name: "ark", mod: "alas", modified: nil, state: 3, alive: false, runningFunc: nil, pid: nil)

        // 1. Running main loop transitions to error -> eligible under selfheal when serial matches.
        tracker.recordStatusTransition(
            instance: "alas",
            previousAlive: true,
            previousState: 1,
            newAlive: false,
            newState: 3,
            isMainLoop: true,
            now: t0
        )
        tracker.recordStatusTransition(
            instance: "ark",
            previousAlive: true,
            previousState: 1,
            newAlive: false,
            newState: 3,
            isMainLoop: true,
            now: t0
        )

        // Below selfheal: strictly refused (and does not consume death marker).
        XCTAssertEqual(
            tracker.instancesToRestart(
                revivedAVD: "Azurelane",
                avdSerial: "emulator-5554",
                instances: [crashed, other],
                instanceSerials: ["alas": "emulator-5554", "ark": "emulator-5556"],
                tier: .manual,
                now: t0.addingTimeInterval(20)
            ),
            []
        )

        // Under selfheal: matches "alas" (emulator-5554), skips "ark" (emulator-5556).
        XCTAssertEqual(
            tracker.instancesToRestart(
                revivedAVD: "Azurelane",
                avdSerial: "emulator-5554",
                instances: [crashed, other],
                instanceSerials: ["alas": "emulator-5554", "ark": "emulator-5556"],
                tier: .selfheal,
                now: t0.addingTimeInterval(20)
            ),
            ["alas"]
        )

        // Consumed death cannot double-trigger.
        XCTAssertEqual(
            tracker.instancesToRestart(
                revivedAVD: "Azurelane",
                avdSerial: "emulator-5554",
                instances: [crashed],
                instanceSerials: ["alas": "emulator-5554"],
                tier: .selfheal,
                now: t0.addingTimeInterval(25)
            ),
            []
        )

        // 2. Manual stop is never auto-restarted.
        tracker.recordStatusTransition(
            instance: "alas", previousAlive: false, previousState: 3, newAlive: true, newState: 1, isMainLoop: true, now: t0.addingTimeInterval(30)
        )
        tracker.markManualStop(instance: "alas")
        tracker.recordStatusTransition(
            instance: "alas", previousAlive: true, previousState: 1, newAlive: false, newState: 3, isMainLoop: true, now: t0.addingTimeInterval(35)
        )
        XCTAssertEqual(
            tracker.instancesToRestart(
                revivedAVD: "Azurelane",
                avdSerial: "emulator-5554",
                instances: [crashed],
                instanceSerials: ["alas": "auto"],
                tier: .selfheal,
                now: t0.addingTimeInterval(40)
            ),
            []
        )

        // 3. Non-main-loop tool crash is ignored.
        tracker.recordStatusTransition(
            instance: "alas", previousAlive: false, previousState: 2, newAlive: true, newState: 1, isMainLoop: true, now: t0.addingTimeInterval(50)
        )
        tracker.recordStatusTransition(
            instance: "alas", previousAlive: true, previousState: 1, newAlive: false, newState: 3, isMainLoop: false, now: t0.addingTimeInterval(55)
        )
        XCTAssertEqual(
            tracker.instancesToRestart(
                revivedAVD: "Azurelane",
                avdSerial: "emulator-5554",
                instances: [crashed],
                instanceSerials: ["alas": "emulator-5554"],
                tier: .selfheal,
                now: t0.addingTimeInterval(60)
            ),
            []
        )

        // 4. Stale death outside recoveryWindow (> 120s) is rejected.
        tracker.recordStatusTransition(
            instance: "alas", previousAlive: true, previousState: 1, newAlive: false, newState: 3, isMainLoop: true, now: t0.addingTimeInterval(100)
        )
        XCTAssertEqual(
            tracker.instancesToRestart(
                revivedAVD: "Azurelane",
                avdSerial: "emulator-5554",
                instances: [crashed],
                instanceSerials: ["alas": "emulator-5554"],
                tier: .selfheal,
                now: t0.addingTimeInterval(221)
            ),
            []
        )

        // 5. Circuit breaker allows 2nd restart, blocks 3rd, and resets on manual start.
        tracker.recordStatusTransition(
            instance: "alas", previousAlive: true, previousState: 1, newAlive: false, newState: 3, isMainLoop: true, now: t0.addingTimeInterval(300)
        )
        XCTAssertEqual(
            tracker.instancesToRestart(
                revivedAVD: "Azurelane",
                avdSerial: "emulator-5554",
                instances: [crashed],
                instanceSerials: ["alas": "emulator-5554"],
                tier: .selfheal,
                now: t0.addingTimeInterval(310)
            ),
            ["alas"]
        )
        // 3rd crash within 30 min breaker window -> blocked.
        tracker.recordStatusTransition(
            instance: "alas", previousAlive: true, previousState: 1, newAlive: false, newState: 3, isMainLoop: true, now: t0.addingTimeInterval(400)
        )
        XCTAssertEqual(
            tracker.instancesToRestart(
                revivedAVD: "Azurelane",
                avdSerial: "emulator-5554",
                instances: [crashed],
                instanceSerials: ["alas": "emulator-5554"],
                tier: .selfheal,
                now: t0.addingTimeInterval(410)
            ),
            []
        )
        // Manual start clears the breaker.
        tracker.markManualStart(instance: "alas")
        tracker.recordStatusTransition(
            instance: "alas", previousAlive: true, previousState: 1, newAlive: false, newState: 3, isMainLoop: true, now: t0.addingTimeInterval(500)
        )
        XCTAssertEqual(
            tracker.instancesToRestart(
                revivedAVD: "Azurelane",
                avdSerial: "emulator-5554",
                instances: [crashed],
                instanceSerials: ["alas": "emulator-5554"],
                tier: .selfheal,
                now: t0.addingTimeInterval(510)
            ),
            ["alas"]
        )
    }

    // MARK: ShellControlServer Unix-domain socket + auth + Fleet dispatch

    func testShellControlServerAuthPermissionsAndFleetRoundtrip() async throws {
        let workspace = try TestWorkspace(label: "shell-ctl")
        let env = try makeFakeEmulatorEnvironment(workspace: workspace)
        let control = FakeEmulatorProcessControl()
        control.upsert(FakeAVDState(
            name: "Azurelane",
            running: true,
            headless: true,
            port: 5554,
            pid: 7777,
            serial: "emulator-5554"
        ))
        let settings = SettingsBox(AppSettings(emulatorControlTier: .manual))
        let clock = FakeClock()
        let fleet = EmulatorFleet(
            environment: env,
            settingsProvider: settings.provider(),
            processControl: control,
            now: clock.provider(),
            sleeper: sleepAdvancing(clock)
        )

        // Keep Unix socket path short (< 104 bytes sockaddr_un limit).
        let shortId = String(UUID().uuidString.prefix(8))
        let sockURL = URL(fileURLWithPath: "/tmp/alas-ctl-\(shortId).sock")
        let metaURL = workspace.root.appendingPathComponent("shell_control.json")
        defer { try? FileManager.default.removeItem(at: sockURL) }

        // Refuse to overwrite a non-socket regular file.
        try Data("not-a-socket".utf8).write(to: sockURL)
        let guarded = ShellControlServer(socketURL: sockURL, metadataURL: metaURL)
        do {
            _ = try await guarded.start { _ in .success(.null) }
            XCTFail("expected nonSocketAtPath")
        } catch let error as ShellControlServerError {
            XCTAssertEqual(error, .nonSocketAtPath(sockURL.path))
        }
        try FileManager.default.removeItem(at: sockURL)

        let server = ShellControlServer(socketURL: sockURL, metadataURL: metaURL)
        let info = try await server.start(token: "secret-test-token") { request in
            await ShellControlDispatcher.handle(request, fleet: fleet)
        }

        XCTAssertEqual(info.socket, sockURL.path)
        XCTAssertEqual(info.token, "secret-test-token")
        let sockAttrs = try FileManager.default.attributesOfItem(atPath: sockURL.path)
        XCTAssertEqual((sockAttrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        let metaAttrs = try FileManager.default.attributesOfItem(atPath: metaURL.path)
        XCTAssertEqual((metaAttrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)

        // Bad token is rejected with unauthorized and never mutates fleet.
        let badRespData = try sendUnixJSON(
            socketPath: sockURL.path,
            payload: try JSONEncoder().encode(ShellControlRequest(token: "wrong", action: "emulators.stop", avd: "Azurelane"))
        )
        let badResp = try JSONDecoder().decode(ShellControlResponse.self, from: badRespData)
        XCTAssertFalse(badResp.ok)
        XCTAssertEqual(badResp.error, "unauthorized")
        XCTAssertEqual(control.killCount(), 0)

        // List returns external ownership for Azurelane.
        let listData = try sendUnixJSON(
            socketPath: sockURL.path,
            payload: try JSONEncoder().encode(ShellControlRequest(token: "secret-test-token", action: "emulators.list"))
        )
        let listResp = try JSONDecoder().decode(ShellControlResponse.self, from: listData)
        XCTAssertTrue(listResp.ok)
        let avds = listResp.data?["avds"]?.arrayValue ?? []
        let azureBefore = avds.first { $0["name"]?.stringValue == "Azurelane" }
        XCTAssertEqual(azureBefore?["ownership"]?.stringValue, "external")

        // Restart takes over into managed ownership.
        let restartData = try sendUnixJSON(
            socketPath: sockURL.path,
            payload: try JSONEncoder().encode(ShellControlRequest(token: "secret-test-token", action: "emulators.restart", avd: "Azurelane", headless: true))
        )
        let restartResp = try JSONDecoder().decode(ShellControlResponse.self, from: restartData)
        XCTAssertTrue(restartResp.ok)
        XCTAssertEqual(control.killCount(), 1)
        XCTAssertEqual(control.spawnCount(), 1)
        let afterAvds = restartResp.data?["fleet"]?["avds"]?.arrayValue ?? []
        let azureAfter = afterAvds.first { $0["name"]?.stringValue == "Azurelane" }
        XCTAssertEqual(azureAfter?["ownership"]?.stringValue, "managed")

        // Read-only tier error propagates cleanly.
        settings.update { $0.emulatorControlTier = .readonly }
        let roData = try sendUnixJSON(
            socketPath: sockURL.path,
            payload: try JSONEncoder().encode(ShellControlRequest(token: "secret-test-token", action: "emulators.stop", avd: "Azurelane"))
        )
        let roResp = try JSONDecoder().decode(ShellControlResponse.self, from: roData)
        XCTAssertFalse(roResp.ok)
        XCTAssertEqual(roResp.error, "read-only")

        // Stop cleans up socket + metadata file.
        await server.stop()
        XCTAssertFalse(FileManager.default.fileExists(atPath: sockURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: metaURL.path))
    }

    func testShellControlServerWaitsForDelayedClientPayload() async throws {
        let workspace = try TestWorkspace(label: "ctl-delayed")
        let shortId = String(UUID().uuidString.prefix(8))
        let sockURL = URL(fileURLWithPath: "/tmp/alas-ctl-delay-\(shortId).sock")
        let metaURL = workspace.root.appendingPathComponent("shell_control.json")
        defer { try? FileManager.default.removeItem(at: sockURL) }

        let server = ShellControlServer(socketURL: sockURL, metadataURL: metaURL)
        _ = try await server.start(token: "delayed-token") { request in
            .success(.object(["action": .string(request.action)]))
        }
        defer { Task { await server.stop() } }

        // On macOS, accept() inherits O_NONBLOCK from the listening socket;
        // without clearing it on clientFD, a payload arriving after accept
        // fails immediately with EAGAIN ("bad-request") despite SO_RCVTIMEO.
        let payload = try JSONEncoder().encode(
            ShellControlRequest(token: "delayed-token", action: "emulators.list")
        )
        let respData = try sendUnixJSON(socketPath: sockURL.path, payload: payload, sendDelay: 0.15)
        let resp = try JSONDecoder().decode(ShellControlResponse.self, from: respData)
        XCTAssertTrue(resp.ok, "expected ok response, got error=\(resp.error ?? "nil") message=\(resp.message ?? "nil")")
        XCTAssertEqual(resp.data?["action"]?.stringValue, "emulators.list")

        await server.stop()
    }

    func testAppPathsExposesNewStateFiles() {
        let paths = AppPaths(profile: .dev, homeDirectory: URL(fileURLWithPath: "/tmp/alas-home"))
        XCTAssertEqual(paths.emulatorOwnershipFile.lastPathComponent, "emulator_ownership.json")
        XCTAssertEqual(paths.shellControlFile.lastPathComponent, "shell_control.json")
        XCTAssertEqual(paths.shellControlSocketFile.lastPathComponent, "shell_control.sock")
    }
}
