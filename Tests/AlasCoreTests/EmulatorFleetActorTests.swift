import XCTest
@testable import AlasCore

final class SleepRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [TimeInterval] = []

    func append(_ value: TimeInterval) {
        lock.lock()
        values.append(value)
        lock.unlock()
    }

    var intervals: [TimeInterval] {
        lock.lock()
        defer { lock.unlock() }
        return values
    }

    var count: Int { intervals.count }
}

private actor ConcurrencyTracker {
    private(set) var active = 0
    private(set) var maxActive = 0
    private(set) var total = 0

    func begin() {
        active += 1
        total += 1
        maxActive = max(maxActive, active)
    }

    func end() {
        active -= 1
    }

    func snapshot() -> (active: Int, maxActive: Int, total: Int) {
        (active, maxActive, total)
    }
}

private struct FleetHarness {
    let workspace: TestWorkspace
    let environment: EmulatorEnvironment
    let control: FakeEmulatorProcessControl
    let settings: SettingsBox
    let clock: FakeClock
    let sleeps: SleepRecorder
    let fleet: EmulatorFleet
}

private func makeHarness(
    label: String = "fleet",
    tier: ControlTier = .manual,
    defaultHeadless: Bool = false,
    quickSwitch: Bool = false,
    maaend: Bool = false,
    policy: EmulatorFleetPolicy = EmulatorFleetPolicy()
) throws -> FleetHarness {
    let workspace = try TestWorkspace(label: label)
    let environment = try makeFakeEmulatorEnvironment(workspace: workspace)
    let control = FakeEmulatorProcessControl()
    control.setMaaEnd(maaend)
    let settings = SettingsBox(AppSettings(
        emulatorControlTier: tier.settingsTier,
        emulatorDefaultHeadless: defaultHeadless,
        emulatorQuickSwitch: quickSwitch
    ))
    let clock = FakeClock()
    let sleeps = SleepRecorder()
    let sleeper = sleepAdvancing(clock, record: { seconds in sleeps.append(seconds) })
    let fleet = EmulatorFleet(
        environment: environment,
        settingsProvider: settings.provider(),
        processControl: control,
        policy: policy,
        now: clock.provider(),
        sleeper: sleeper
    )
    return FleetHarness(
        workspace: workspace,
        environment: environment,
        control: control,
        settings: settings,
        clock: clock,
        sleeps: sleeps,
        fleet: fleet
    )
}

private func assertFleetError(
    _ expected: EmulatorFleetError,
    file: StaticString = #filePath,
    line: UInt = #line,
    _ operation: () async throws -> Void
) async {
    do {
        try await operation()
        XCTFail("expected \(expected), operation succeeded", file: file, line: line)
    } catch let error as EmulatorFleetError {
        XCTAssertEqual(error, expected, file: file, line: line)
    } catch {
        XCTFail("unexpected error \(error)", file: file, line: line)
    }
}

final class EmulatorFleetActorTests: XCTestCase {
    // MARK: Snapshot / refresh

    func testRefreshSinglePSScanConcurrentAdbAndSnapshotMetadata() async throws {
        let h = try makeHarness(tier: .manual, defaultHeadless: true, quickSwitch: true, maaend: true)
        try Data("x".utf8).write(to: h.environment.avdHome.appendingPathComponent("Other.ini"))
        h.control.upsert(FakeAVDState(
            name: "Azurelane",
            running: true,
            qemuVisible: true,
            headless: true,
            port: 5554,
            serial: "emulator-5554"
        ))
        h.control.upsert(FakeAVDState(
            name: "Arknight",
            running: false,
            qemuVisible: true,
            headless: false,
            port: 5556,
            serial: "emulator-5556"
        ))
        h.control.upsert(FakeAVDState(
            name: "Endfield",
            running: true,
            qemuVisible: false,
            headless: false,
            port: 5558,
            serial: "emulator-5558"
        ))
        h.control.upsert(FakeAVDState(
            name: "Other",
            running: true,
            qemuVisible: true,
            headless: false,
            port: 5560,
            serial: nil
        ))

        let stream = await h.fleet.stateUpdates()
        var iterator = stream.makeAsyncIterator()
        let initial = await iterator.next()
        XCTAssertEqual(initial?.avds, [])

        let snapshot = await h.fleet.refresh()
        let streamed = await iterator.next()
        XCTAssertEqual(streamed, snapshot)

        XCTAssertEqual(snapshot.tier, .manual)
        XCTAssertTrue(snapshot.maaendPresent)
        XCTAssertTrue(snapshot.defaultHeadless)
        XCTAssertTrue(snapshot.quickSwitch)
        XCTAssertEqual(snapshot.avds.map(\.name), ["Arknight", "Azurelane", "Endfield", "Other"])

        let byName = Dictionary(uniqueKeysWithValues: snapshot.avds.map { ($0.name, $0) })
        let azure = try XCTUnwrap(byName["Azurelane"])
        XCTAssertTrue(azure.running)
        XCTAssertEqual(azure.mode, .headless)
        XCTAssertEqual(azure.port, 5554)
        XCTAssertEqual(azure.pinnedPort, 5554)
        XCTAssertEqual(azure.serial, "emulator-5554")
        XCTAssertNotNil(azure.pid)
        XCTAssertEqual(azure.blockedReason, "maaend-mutex")

        let ark = try XCTUnwrap(byName["Arknight"])
        XCTAssertFalse(ark.running)
        XCTAssertNil(ark.mode)
        XCTAssertNil(ark.port)
        XCTAssertEqual(ark.pinnedPort, 5556)
        XCTAssertNil(ark.pid)
        XCTAssertNil(ark.serial)
        XCTAssertEqual(ark.blockedReason, "maaend-mutex")

        // adb-only running AVD: running, mode unknown, serial from adb map.
        let endfield = try XCTUnwrap(byName["Endfield"])
        XCTAssertTrue(endfield.running)
        XCTAssertNil(endfield.mode)
        XCTAssertNil(endfield.port)
        XCTAssertEqual(endfield.pinnedPort, 5558)
        XCTAssertNil(endfield.pid)
        XCTAssertEqual(endfield.serial, "emulator-5558")
        XCTAssertNil(endfield.blockedReason) // Endfield exempt from MaaEnd mutex

        // qemu-only running AVD: serial derived from observed port.
        let other = try XCTUnwrap(byName["Other"])
        XCTAssertTrue(other.running)
        XCTAssertEqual(other.mode, .windowed)
        XCTAssertEqual(other.port, 5560)
        XCTAssertNil(other.pinnedPort)
        XCTAssertNotNil(other.pid)
        XCTAssertEqual(other.serial, "emulator-5560")
        XCTAssertEqual(other.blockedReason, "maaend-mutex")

        // Exactly ONE ps scan shared for MaaEnd + qemu map.
        let psInvocations = h.control.recordedInvocations().filter { $0.executable.path == "/bin/ps" }
        XCTAssertEqual(psInvocations.count, 1)
        XCTAssertEqual(psInvocations.first?.arguments, ["axww", "-o", "pid=,command="])
        XCTAssertEqual(psInvocations.first?.timeout, 5)
        // adb devices once, avd name probes only for running serials.
        let adbDevices = h.control.recordedInvocations().filter { $0.executable.lastPathComponent == "adb" && $0.arguments == ["devices"] }
        XCTAssertEqual(adbDevices.count, 1)
        XCTAssertEqual(adbDevices.first?.timeout, 5)
        let avdNameProbes = h.control.recordedInvocations().filter { $0.arguments.count >= 2 && $0.arguments[0] == "-s" && $0.arguments.contains("avd") }
        XCTAssertEqual(avdNameProbes.count, 2)
        XCTAssertTrue(avdNameProbes.allSatisfy { $0.timeout == 5 })
    }

    func testBlockReasonQueryUsesFreshSettingsAndPS() async throws {
        let h = try makeHarness(tier: .manual, maaend: false)
        let initiallyAllowed = await h.fleet.blockReason(for: "Azurelane")
        XCTAssertNil(initiallyAllowed)
        h.control.setMaaEnd(true)
        let blocked = await h.fleet.blockReason(for: "Azurelane")
        XCTAssertEqual(blocked, "maaend-mutex")
        let exempt = await h.fleet.blockReason(for: "Endfield")
        XCTAssertNil(exempt)
        h.settings.update { $0.emulatorControlTier = .readonly }
        let readOnly = await h.fleet.blockReason(for: "Endfield")
        XCTAssertEqual(readOnly, "read-only")
    }

    // MARK: Start

    func testStartGatingMaaEndAndLaunchEnvironment() async throws {
        let h = try makeHarness(tier: .manual, defaultHeadless: true, maaend: true)
        h.control.upsert(FakeAVDState(name: "Endfield", running: false, port: 5558, serial: "emulator-5558"))
        h.control.upsert(FakeAVDState(name: "Azurelane", running: false, port: 5554, serial: "emulator-5554"))

        // MaaEnd mutex blocks Azurelane, Endfield is exempt.
        await assertFleetError(.maaendMutex) {
            try await h.fleet.start(avd: "Azurelane")
        }
        XCTAssertEqual(h.control.spawnCount(), 0)

        // Endfield starts headless by default and carries MoltenVK pins.
        let pid = try await h.fleet.start(avd: "Endfield")
        XCTAssertNotNil(pid)
        XCTAssertEqual(h.control.spawnCount(), 1)
        let spawn = try XCTUnwrap(h.control.recordedSpawnInvocations().first)
        XCTAssertEqual(spawn.executable, h.environment.emulatorURL)
        XCTAssertEqual(spawn.arguments, buildLaunchArgs(name: "Endfield", headless: true))
        XCTAssertTrue(spawn.arguments.contains("-no-window"))
        XCTAssertTrue(spawn.arguments.contains("GuestAngle"))
        XCTAssertEqual(spawn.arguments.suffix(2), ["-port", "5558"])
        XCTAssertEqual(spawn.environment?["ANDROID_EMU_VK_SELECT_ICD"], "moltenvk")
        XCTAssertEqual(
            spawn.environment?["VK_ICD_FILENAMES"],
            h.environment.moltenVKICDURL.path
        )
        XCTAssertNil(spawn.workingDirectory)
        XCTAssertNil(spawn.timeout)
        XCTAssertEqual(h.control.currentState("Endfield")?.headless, true)

        // Already running is refused (qemu scan sees it now).
        await assertFleetError(.alreadyRunning) {
            try await h.fleet.start(avd: "Endfield")
        }
        XCTAssertEqual(h.control.spawnCount(), 1)

        // Unknown AVD while MaaEnd runs is blocked by the mutex first.
        await assertFleetError(.maaendMutex) {
            try await h.fleet.start(avd: "Ghost")
        }
        XCTAssertEqual(h.control.spawnCount(), 1)

        // Explicit windowed override ignores defaultHeadless.
        h.settings.update { $0.emulatorControlTier = .manual }
        h.control.setMaaEnd(false)
        await assertFleetError(.noSuchAVD) {
            try await h.fleet.start(avd: "Ghost")
        }
        XCTAssertEqual(h.control.spawnCount(), 1)
        let pid2 = try await h.fleet.start(avd: "Azurelane", headless: false)
        XCTAssertNotNil(pid2)
        let spawn2 = try XCTUnwrap(h.control.recordedSpawnInvocations().last)
        XCTAssertEqual(spawn2.arguments, buildLaunchArgs(name: "Azurelane", headless: false))
        XCTAssertFalse(spawn2.arguments.contains("-no-window"))
        XCTAssertEqual(h.control.currentState("Azurelane")?.headless, false)
    }

    func testStartReadonlyAndBinaryMissingAndSpawnFailure() async throws {
        let h = try makeHarness(tier: .readonly, maaend: false)
        h.control.upsert(FakeAVDState(name: "Arknight", running: false, port: 5556, serial: "emulator-5556"))
        await assertFleetError(.readOnly) {
            try await h.fleet.start(avd: "Arknight")
        }
        XCTAssertEqual(h.control.spawnCount(), 0)

        h.settings.update { $0.emulatorControlTier = .manual }
        try FileManager.default.removeItem(at: h.environment.emulatorURL)
        await assertFleetError(.emulatorBinaryMissing) {
            try await h.fleet.start(avd: "Arknight")
        }
        XCTAssertEqual(h.control.spawnCount(), 0)

        try Data("#!/bin/sh\n".utf8).write(to: h.environment.emulatorURL)
        h.control.setFailSpawn(true)
        await assertFleetError(.spawnFailed("launchFailed(\"fake spawn failed\")")) {
            try await h.fleet.start(avd: "Arknight")
        }
        XCTAssertEqual(h.control.spawnCount(), 1)
        XCTAssertEqual(h.control.currentState("Arknight")?.running, false)

        h.control.setFailSpawn(false)
        let pid = try await h.fleet.start(avd: "Arknight")
        XCTAssertNotNil(pid)
        XCTAssertEqual(h.control.currentState("Arknight")?.running, true)
    }

    func testStartBusyPermitDuringInFlightSpawn() async throws {
        let h = try makeHarness(tier: .manual, maaend: false)
        h.control.upsert(FakeAVDState(name: "Arknight", running: false, port: 5556, serial: "emulator-5556"))
        h.control.upsert(FakeAVDState(name: "Azurelane", running: true, headless: true, port: 5554, serial: "emulator-5554"))
        let gate = AsyncGate()
        h.control.setSpawnBlocker(gate)

        let fleet = h.fleet
        let startTask = Task { try await fleet.start(avd: "Arknight") }
        await gate.waitForArrival()
        await assertFleetError(.busy) {
            try await h.fleet.start(avd: "Endfield")
        }
        await assertFleetError(.busy) {
            try await h.fleet.stop(avd: "Azurelane")
        }
        await assertFleetError(.busy) {
            try await h.fleet.switchMode(avd: "Azurelane", to: false)
        }
        XCTAssertEqual(h.control.spawnCount(), 1)
        XCTAssertEqual(h.control.killCount(), 0)
        await gate.open()
        let pid = try await startTask.value
        XCTAssertNotNil(pid)
        XCTAssertEqual(h.control.spawnCount(), 1)
        XCTAssertEqual(h.control.currentState("Arknight")?.running, true)
    }

    // MARK: Stop

    func testStopUsesAdbEmuKillAndGatesReadonly() async throws {
        let h = try makeHarness(tier: .manual, maaend: false)
        h.control.upsert(FakeAVDState(name: "Arknight", running: true, headless: false, port: 5556, serial: "emulator-5556"))
        h.control.upsert(FakeAVDState(name: "Azurelane", running: true, headless: true, port: 5554, serial: "emulator-5554"))

        // Readonly refuses stop without touching adb.
        h.settings.update { $0.emulatorControlTier = .readonly }
        await assertFleetError(.readOnly) {
            try await h.fleet.stop(avd: "Arknight")
        }
        XCTAssertEqual(h.control.killCount(), 0)

        h.settings.update { $0.emulatorControlTier = .manual }
        try await h.fleet.stop(avd: "Arknight")
        XCTAssertEqual(h.control.killCount(), 1)
        let kill = try XCTUnwrap(h.control.recordedKillInvocations().first)
        XCTAssertEqual(kill.executable, h.environment.adbURL)
        XCTAssertEqual(kill.arguments, ["-s", "emulator-5556", "emu", "kill"])
        XCTAssertEqual(kill.timeout, 10)
        XCTAssertEqual(h.control.currentState("Arknight")?.running, false)

        // Stopped AVD → not-running, no additional kill.
        await assertFleetError(.notRunning) {
            try await h.fleet.stop(avd: "Arknight")
        }
        XCTAssertEqual(h.control.killCount(), 1)

        // Kill failure surfaces adb-failed and leaves it running.
        h.control.setKillShouldFail(true)
        await assertFleetError(.adbFailed) {
            try await h.fleet.stop(avd: "Azurelane")
        }
        XCTAssertEqual(h.control.killCount(), 2)
        XCTAssertEqual(h.control.currentState("Azurelane")?.running, true)
    }

    func testManualStopDoesNotEmitSelfHealDeath() async throws {
        let h = try makeHarness(tier: .selfheal, defaultHeadless: true, maaend: false)
        h.control.upsert(FakeAVDState(name: "Arknight", running: true, headless: true, port: 5556, serial: "emulator-5556"))
        let collector = EventCollector()
        await collector.start(await h.fleet.eventUpdates())
        await h.fleet.pollSelfHealOnce() // starts tracking
        h.clock.advance(400)
        try await h.fleet.stop(avd: "Arknight")
        await h.fleet.pollSelfHealOnce()
        await collector.settle()
        let events = await collector.all()
        XCTAssertEqual(events, [])
        XCTAssertEqual(h.control.spawnCount(), 0)
        await collector.stop()
    }

    // MARK: Self-heal

    func testSelfHealCrashLoopBreaker300sAndRecovery() async throws {
        let h = try makeHarness(tier: .selfheal, defaultHeadless: true, maaend: false)
        h.control.upsert(FakeAVDState(
            name: "Azurelane",
            running: true,
            headless: true,
            port: 5554,
            serial: "emulator-5554"
        ))
        let collector = EventCollector()
        await collector.start(await h.fleet.eventUpdates())

        await h.fleet.pollSelfHealOnce() // T0 marks running
        h.clock.advance(100)
        h.control.removeRunning("Azurelane")
        await h.fleet.pollSelfHealOnce() // dies after 100s < 300s → halt
        var events = await collector.waitForCount(1)
        XCTAssertEqual(events, [EmuEvent(avd: "Azurelane", incident: .crashHalt)])
        XCTAssertEqual(h.control.spawnCount(), 0)

        // Halted: further dead polls stay quiet and never spawn.
        h.clock.advance(500)
        await h.fleet.pollSelfHealOnce()
        await collector.settle()
        events = await collector.all()
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(h.control.spawnCount(), 0)

        // Manual start clears halt and restarts the uptime window.
        let pid = try await h.fleet.start(avd: "Azurelane", headless: false)
        XCTAssertNotNil(pid)
        XCTAssertEqual(h.control.spawnCount(), 1)
        // Stable running for 300s, then death → revived (breaker reset).
        h.clock.advance(300)
        await h.fleet.pollSelfHealOnce()
        h.control.removeRunning("Azurelane")
        h.clock.advance(10)
        await h.fleet.pollSelfHealOnce()
        events = await collector.waitForCount(2)
        XCTAssertEqual(events.last, EmuEvent(avd: "Azurelane", incident: .crashRevived))
        XCTAssertEqual(h.control.spawnCount(), 2)
        // Revived in preserved last mode (windowed manual start).
        let reviveSpawn = try XCTUnwrap(h.control.recordedSpawnInvocations().last)
        XCTAssertFalse(reviveSpawn.arguments.contains("-no-window"))
        XCTAssertEqual(h.control.currentState("Azurelane")?.headless, false)

        // Immediate death after revive (5s uptime) trips the breaker again.
        h.clock.advance(5)
        h.control.removeRunning("Azurelane")
        await h.fleet.pollSelfHealOnce()
        events = await collector.waitForCount(3)
        XCTAssertEqual(events.last, EmuEvent(avd: "Azurelane", incident: .crashHalt))
        XCTAssertEqual(h.control.spawnCount(), 2)
        await collector.stop()
    }

    func testSelfHealRevivesAfterExact300sUptime() async throws {
        let h = try makeHarness(tier: .selfheal, defaultHeadless: true, maaend: false)
        h.control.upsert(FakeAVDState(
            name: "Azurelane",
            running: true,
            headless: true,
            port: 5554,
            serial: "emulator-5554"
        ))
        let collector = EventCollector()
        await collector.start(await h.fleet.eventUpdates())

        await h.fleet.pollSelfHealOnce()
        h.clock.advance(300)
        h.control.removeRunning("Azurelane")
        await h.fleet.pollSelfHealOnce()

        let events = await collector.waitForCount(1)
        XCTAssertEqual(events, [EmuEvent(avd: "Azurelane", incident: .crashRevived)])
        XCTAssertEqual(h.control.spawnCount(), 1)
        let spawn = try XCTUnwrap(h.control.recordedSpawnInvocations().first)
        XCTAssertEqual(spawn.arguments, buildLaunchArgs(name: "Azurelane", headless: true))
        XCTAssertTrue(spawn.arguments.contains("-no-window"))
        XCTAssertTrue(spawn.arguments.contains("GuestAngle"))
        XCTAssertEqual(spawn.environment?["ANDROID_EMU_VK_SELECT_ICD"], "moltenvk")
        XCTAssertEqual(h.control.currentState("Azurelane")?.running, true)
        XCTAssertEqual(h.control.currentState("Azurelane")?.headless, true)
        await collector.stop()
    }

    func testRevivePreservesObservedAndRequestedMode() async throws {
        let h = try makeHarness(tier: .selfheal, defaultHeadless: false, maaend: false)
        h.control.upsert(FakeAVDState(
            name: "Azurelane",
            running: true,
            headless: true,
            port: 5554,
            serial: "emulator-5554"
        ))
        h.control.upsert(FakeAVDState(
            name: "Arknight",
            running: false,
            headless: false,
            port: 5556,
            serial: "emulator-5556"
        ))
        let collector = EventCollector()
        await collector.start(await h.fleet.eventUpdates())

        // Azurelane is observed headless. Arknight is manually started windowed
        // (explicit request, defaultHeadless false).
        await h.fleet.pollSelfHealOnce()
        let pid = try await h.fleet.start(avd: "Arknight", headless: false)
        XCTAssertNotNil(pid)
        XCTAssertEqual(h.control.spawnCount(), 1)

        h.clock.advance(400)
        h.control.removeRunning("Azurelane")
        h.control.removeRunning("Arknight")
        await h.fleet.pollSelfHealOnce()

        let events = await collector.waitForCount(2)
        XCTAssertEqual(Set(events.map(\.avd)), ["Azurelane", "Arknight"])
        XCTAssertTrue(events.allSatisfy { $0.incident == .crashRevived })
        let spawns = h.control.recordedSpawnInvocations()
        XCTAssertEqual(spawns.count, 3)
        let azureRevive = try XCTUnwrap(spawns.first { $0.arguments.contains("Azurelane") })
        XCTAssertTrue(azureRevive.arguments.contains("-no-window"))
        XCTAssertTrue(azureRevive.arguments.contains("GuestAngle"))
        let arkRevive = try XCTUnwrap(spawns.last { $0.arguments.contains("Arknight") })
        XCTAssertFalse(arkRevive.arguments.contains("-no-window"))
        XCTAssertEqual(h.control.currentState("Azurelane")?.headless, true)
        XCTAssertEqual(h.control.currentState("Arknight")?.headless, false)
        await collector.stop()
    }

    func testReviveFallsBackToDefaultHeadlessWhenModeUnknown() async throws {
        let h = try makeHarness(tier: .selfheal, defaultHeadless: true, maaend: false)
        // adb-only running AVD: no qemu line, so the observed mode is unknown.
        h.control.upsert(FakeAVDState(
            name: "Arknight",
            running: true,
            qemuVisible: false,
            headless: false,
            port: 5556,
            serial: "emulator-5556"
        ))
        let collector = EventCollector()
        await collector.start(await h.fleet.eventUpdates())

        await h.fleet.pollSelfHealOnce()
        h.clock.advance(300)
        h.control.removeRunning("Arknight")
        await h.fleet.pollSelfHealOnce()

        let events = await collector.waitForCount(1)
        XCTAssertEqual(events, [EmuEvent(avd: "Arknight", incident: .crashRevived)])
        let spawn = try XCTUnwrap(h.control.recordedSpawnInvocations().first)
        XCTAssertTrue(spawn.arguments.contains("-no-window"))
        XCTAssertTrue(spawn.arguments.contains("GuestAngle"))
        await collector.stop()
    }

    func testSelfHealManualTierAndMaaEndEmitDiedWithoutRevive() async throws {
        let h = try makeHarness(tier: .manual, defaultHeadless: true, maaend: false)
        h.control.upsert(FakeAVDState(
            name: "Azurelane",
            running: true,
            headless: true,
            port: 5554,
            serial: "emulator-5554"
        ))
        let collector = EventCollector()
        await collector.start(await h.fleet.eventUpdates())
        await h.fleet.pollSelfHealOnce()
        h.clock.advance(400)
        h.control.removeRunning("Azurelane")
        await h.fleet.pollSelfHealOnce()
        var events = await collector.waitForCount(1)
        XCTAssertEqual(events, [EmuEvent(avd: "Azurelane", incident: .died)])
        XCTAssertEqual(h.control.spawnCount(), 0)
        // One-shot: subsequent dead polls are silent.
        await h.fleet.pollSelfHealOnce()
        await collector.settle()
        events = await collector.all()
        XCTAssertEqual(events.count, 1)
        await collector.stop()

        // Self-heal tier + MaaEnd present: fixed mutex also skips revive.
        let h2 = try makeHarness(tier: .selfheal, defaultHeadless: true, maaend: true)
        h2.control.upsert(FakeAVDState(
            name: "Azurelane",
            running: true,
            headless: true,
            port: 5554,
            serial: "emulator-5554"
        ))
        let collector2 = EventCollector()
        await collector2.start(await h2.fleet.eventUpdates())
        await h2.fleet.pollSelfHealOnce()
        h2.clock.advance(400)
        h2.control.removeRunning("Azurelane")
        await h2.fleet.pollSelfHealOnce()
        let events2 = await collector2.waitForCount(1)
        XCTAssertEqual(events2, [EmuEvent(avd: "Azurelane", incident: .died)])
        XCTAssertEqual(h2.control.spawnCount(), 0)
        await collector2.stop()
    }

    func testPendingReviveDeferredWhileManualOpInFlight() async throws {
        let h = try makeHarness(tier: .selfheal, defaultHeadless: true, maaend: false)
        h.control.upsert(FakeAVDState(
            name: "Azurelane",
            running: true,
            headless: true,
            port: 5554,
            serial: "emulator-5554"
        ))
        h.control.upsert(FakeAVDState(
            name: "Arknight",
            running: false,
            headless: false,
            port: 5556,
            serial: "emulator-5556"
        ))
        let collector = EventCollector()
        await collector.start(await h.fleet.eventUpdates())

        await h.fleet.pollSelfHealOnce() // track Azurelane
        h.clock.advance(400)
        h.control.removeRunning("Azurelane")

        // Hold the operation permit with a manual start blocked inside spawn.
        let gate = AsyncGate()
        h.control.setSpawnBlocker(gate)
        let fleet = h.fleet
        let manualStart = Task { try await fleet.start(avd: "Arknight") }
        await gate.waitForArrival()

        // Poll detects the death but cannot revive while the manual op holds
        // the permit; pendingRevive stays set.
        await h.fleet.pollSelfHealOnce()
        XCTAssertEqual(h.control.spawnCount(), 1)
        await collector.settle()
        let beforeRelease = await collector.all()
        XCTAssertEqual(beforeRelease.count, 0)

        // Release; next poll executes the deferred revive exactly once.
        await gate.open()
        _ = try await manualStart.value
        await h.fleet.pollSelfHealOnce()
        let events = await collector.waitForCount(1)
        XCTAssertEqual(events, [EmuEvent(avd: "Azurelane", incident: .crashRevived)])
        XCTAssertEqual(h.control.spawnCount(), 2)
        XCTAssertEqual(h.control.currentState("Azurelane")?.running, true)

        // A follow-up poll while running does not revive again.
        await h.fleet.pollSelfHealOnce()
        await collector.settle()
        let afterFollowUp = await collector.all()
        XCTAssertEqual(afterFollowUp.count, 1)
        XCTAssertEqual(h.control.spawnCount(), 2)
        await collector.stop()
    }

    // MARK: Stuck detection

    func testStuckAfterTwoUnresponsiveShellProbesWithBootGrace() async throws {
        let h = try makeHarness(tier: .manual, defaultHeadless: true, maaend: false)
        let serial = "emulator-5554"
        h.control.upsert(FakeAVDState(
            name: "Azurelane",
            running: true,
            headless: true,
            port: 5554,
            serial: serial
        ))
        h.control.setShellReply(.timeout, for: serial)
        let collector = EventCollector()
        await collector.start(await h.fleet.eventUpdates())

        await h.fleet.pollSelfHealOnce() // T0, boot grace not reached
        XCTAssertEqual(h.control.shellCount(), 0)

        h.clock.advance(119)
        await h.fleet.pollSelfHealOnce()
        XCTAssertEqual(h.control.shellCount(), 0)
        await collector.settle()
        let beforeGrace = await collector.all()
        XCTAssertEqual(beforeGrace.count, 0)

        h.clock.advance(1) // exactly 120s boot grace
        await h.fleet.pollSelfHealOnce()
        XCTAssertEqual(h.control.shellCount(), 1)
        let probe = try XCTUnwrap(h.control.recordedShellInvocations().first)
        XCTAssertEqual(probe.executable, h.environment.adbURL)
        XCTAssertEqual(probe.arguments, ["-s", serial, "shell", "echo", "ok"])
        XCTAssertEqual(probe.timeout, 5)
        await collector.settle()
        let afterOneMiss = await collector.all()
        XCTAssertEqual(afterOneMiss.count, 0) // one miss is not yet stuck

        await h.fleet.pollSelfHealOnce() // second consecutive miss
        var events = await collector.waitForCount(1)
        XCTAssertEqual(events, [EmuEvent(avd: "Azurelane", incident: .stuck)])
        XCTAssertEqual(h.control.shellCount(), 2)

        await h.fleet.pollSelfHealOnce() // further misses stay latched
        await collector.settle()
        events = await collector.all()
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(h.control.shellCount(), 3)

        // A successful probe resets and re-arms.
        h.control.setShellReply(.text("ok\n"), for: serial)
        await h.fleet.pollSelfHealOnce()
        await collector.settle()
        let afterSuccessProbe = await collector.all()
        XCTAssertEqual(afterSuccessProbe.count, 1)
        XCTAssertEqual(h.control.shellCount(), 4)

        h.control.setShellReply(.text("not ok\n"), for: serial)
        await h.fleet.pollSelfHealOnce()
        await collector.settle()
        let afterReFailOne = await collector.all()
        XCTAssertEqual(afterReFailOne.count, 1)
        await h.fleet.pollSelfHealOnce()
        events = await collector.waitForCount(2)
        XCTAssertEqual(events.count, 2)
        XCTAssertEqual(events.last, EmuEvent(avd: "Azurelane", incident: .stuck))
        await collector.stop()
    }

    // MARK: Concurrent adb probes

    func testSerialsByAVDMergesInInputOrderWithLastSerialWinsAndConcurrencyCap() async throws {
        let h = try makeHarness()
        let tracker = ConcurrencyTracker()
        let serials = [
            "emulator-5554",
            "emulator-5556",
            "emulator-5558",
            "emulator-5570",
            "emulator-5572",
        ]
        let map = await h.fleet.serialsByAVD(serials: serials) { serial in
            await tracker.begin()
            try? await Task.sleep(nanoseconds: 25_000_000)
            await tracker.end()
            switch serial {
            case "emulator-5554": return "Dup\nOK\n"
            case "emulator-5556": return "Arknight\nOK\n"
            case "emulator-5558": return "Dup\nOK\n"
            case "emulator-5570": return "KO: closed\n"
            default: return "Endfield\nOK\n"
            }
        }
        XCTAssertEqual(map["Dup"], "emulator-5558") // last serial in input order wins
        XCTAssertEqual(map["Arknight"], "emulator-5556")
        XCTAssertEqual(map["Endfield"], "emulator-5572")
        XCTAssertEqual(map.count, 3)
        let snapshot = await tracker.snapshot()
        XCTAssertEqual(snapshot.total, 5)
        XCTAssertEqual(snapshot.active, 0)
        XCTAssertLessThanOrEqual(snapshot.maxActive, 3)
        XCTAssertGreaterThanOrEqual(snapshot.maxActive, 2)
    }

    func testAdbProbeTimeoutAndDevicesFailureDegradeGracefully() async throws {
        let h = try makeHarness(tier: .manual, maaend: false)
        h.control.upsert(FakeAVDState(
            name: "Azurelane",
            running: true,
            headless: true,
            port: 5554,
            serial: "emulator-5554"
        ))
        h.control.upsert(FakeAVDState(
            name: "Arknight",
            running: true,
            headless: false,
            port: 5556,
            serial: "emulator-5556"
        ))
        h.control.setTimeoutSerials(["emulator-5554"])

        let snapshot = await h.fleet.refresh()
        let byName = Dictionary(uniqueKeysWithValues: snapshot.avds.map { ($0.name, $0) })
        XCTAssertEqual(byName["Azurelane"]?.mode, .headless)
        // Timed-out avd-name probe falls back to port-derived serial.
        XCTAssertEqual(byName["Azurelane"]?.serial, "emulator-5554")
        XCTAssertEqual(byName["Arknight"]?.serial, "emulator-5556")
        XCTAssertEqual(byName["Arknight"]?.mode, .windowed)

        // All adb fails: qemu info still drives the snapshot.
        h.control.setDevicesShouldFail(true)
        let degraded = await h.fleet.refresh()
        let degradedByName = Dictionary(uniqueKeysWithValues: degraded.avds.map { ($0.name, $0) })
        XCTAssertEqual(degradedByName["Azurelane"]?.running, true)
        XCTAssertEqual(degradedByName["Azurelane"]?.mode, .headless)
        XCTAssertEqual(degradedByName["Azurelane"]?.serial, "emulator-5554")
        XCTAssertEqual(degradedByName["Arknight"]?.port, 5556)
    }

    // MARK: switchMode

    func testSwitchModePreconditions() async throws {
        let h = try makeHarness(tier: .manual, quickSwitch: true, maaend: false)
        try Data("x".utf8).write(to: h.environment.avdHome.appendingPathComponent("NoSerial.ini"))
        h.control.upsert(FakeAVDState(
            name: "Azurelane",
            running: true,
            headless: false,
            port: 5554,
            serial: "emulator-5554"
        ))
        h.control.upsert(FakeAVDState(
            name: "Arknight",
            running: false,
            headless: false,
            port: 5556,
            serial: "emulator-5556"
        ))
        h.control.upsert(FakeAVDState(
            name: "NoSerial",
            running: true,
            headless: false,
            port: 5560,
            serial: nil
        ))

        // quick-switch-disabled first.
        h.settings.update { $0.emulatorQuickSwitch = false }
        await assertFleetError(.quickSwitchDisabled) {
            try await h.fleet.switchMode(avd: "Azurelane", to: true)
        }
        XCTAssertEqual(h.control.killCount(), 0)

        // read-only.
        h.settings.update {
            $0.emulatorQuickSwitch = true
            $0.emulatorControlTier = .readonly
        }
        await assertFleetError(.readOnly) {
            try await h.fleet.switchMode(avd: "Azurelane", to: true)
        }
        XCTAssertEqual(h.control.killCount(), 0)

        // MaaEnd mutex.
        h.settings.update { $0.emulatorControlTier = .manual }
        h.control.setMaaEnd(true)
        await assertFleetError(.maaendMutex) {
            try await h.fleet.switchMode(avd: "Azurelane", to: true)
        }
        XCTAssertEqual(h.control.killCount(), 0)
        h.control.setMaaEnd(false)

        // no-such-avd.
        await assertFleetError(.noSuchAVD) {
            try await h.fleet.switchMode(avd: "Ghost", to: true)
        }
        XCTAssertEqual(h.control.killCount(), 0)

        // emulator-binary-missing.
        try FileManager.default.removeItem(at: h.environment.emulatorURL)
        await assertFleetError(.emulatorBinaryMissing) {
            try await h.fleet.switchMode(avd: "Azurelane", to: true)
        }
        XCTAssertEqual(h.control.killCount(), 0)
        try Data("#!/bin/sh\n".utf8).write(to: h.environment.emulatorURL)

        // not-running.
        await assertFleetError(.notRunning) {
            try await h.fleet.switchMode(avd: "Arknight", to: true)
        }
        XCTAssertEqual(h.control.killCount(), 0)

        // already-in-mode.
        await assertFleetError(.alreadyInMode) {
            try await h.fleet.switchMode(avd: "Azurelane", to: false)
        }
        XCTAssertEqual(h.control.killCount(), 0)

        // not-ready (mode differs but serial unknown).
        await assertFleetError(.notReady) {
            try await h.fleet.switchMode(avd: "NoSerial", to: true)
        }
        XCTAssertEqual(h.control.killCount(), 0)

        // adb-failed: expected-stop marker cleared and no spawn.
        h.control.setKillShouldFail(true)
        await assertFleetError(.adbFailed) {
            try await h.fleet.switchMode(avd: "Azurelane", to: true)
        }
        XCTAssertEqual(h.control.killCount(), 1)
        XCTAssertEqual(h.control.spawnCount(), 0)
        XCTAssertEqual(h.control.currentState("Azurelane")?.running, true)
    }

    func testSwitchModeSequenceAndModeRoundTrip() async throws {
        let h = try makeHarness(tier: .manual, defaultHeadless: false, quickSwitch: true, maaend: false)
        h.control.upsert(FakeAVDState(
            name: "Azurelane",
            running: true,
            headless: false,
            port: 5554,
            serial: "emulator-5554"
        ))

        try await h.fleet.switchMode(avd: "Azurelane", to: true)
        XCTAssertEqual(h.control.killCount(), 1)
        let kill = try XCTUnwrap(h.control.recordedKillInvocations().first)
        XCTAssertEqual(kill.arguments, ["-s", "emulator-5554", "emu", "kill"])
        XCTAssertEqual(kill.timeout, 10)
        XCTAssertEqual(h.control.spawnCount(), 1)
        let spawn = try XCTUnwrap(h.control.recordedSpawnInvocations().first)
        XCTAssertEqual(spawn.arguments, buildLaunchArgs(name: "Azurelane", headless: true))
        XCTAssertTrue(spawn.arguments.contains("-no-window"))
        XCTAssertTrue(spawn.arguments.contains("GuestAngle"))
        XCTAssertEqual(spawn.environment?["ANDROID_EMU_VK_SELECT_ICD"], "moltenvk")
        // Kill removed the AVD immediately, so the only sleep is post-exit settle.
        XCTAssertEqual(h.sleeps.intervals, [0.3])
        XCTAssertEqual(h.control.currentState("Azurelane")?.headless, true)
        let snapshot = await h.fleet.refresh()
        let azure = try XCTUnwrap(snapshot.avds.first { $0.name == "Azurelane" })
        XCTAssertEqual(azure.mode, .headless)

        // Switch back to windowed.
        try await h.fleet.switchMode(avd: "Azurelane", to: false)
        XCTAssertEqual(h.control.killCount(), 2)
        XCTAssertEqual(h.control.spawnCount(), 2)
        let spawnBack = try XCTUnwrap(h.control.recordedSpawnInvocations().last)
        XCTAssertEqual(spawnBack.arguments, buildLaunchArgs(name: "Azurelane", headless: false))
        XCTAssertFalse(spawnBack.arguments.contains("-no-window"))
        XCTAssertEqual(h.sleeps.intervals, [0.3, 0.3])
        XCTAssertEqual(h.control.currentState("Azurelane")?.headless, false)
    }

    func testSwitchModeStopTimeoutHaltsWithoutSpawn() async throws {
        var policy = EmulatorFleetPolicy()
        policy.switchStopTimeout = 0.05
        policy.switchStopPoll = 0.01
        policy.switchPostExitSettle = 0.3
        let h = try makeHarness(tier: .manual, quickSwitch: true, maaend: false, policy: policy)
        h.control.upsert(FakeAVDState(
            name: "Azurelane",
            running: true,
            headless: false,
            port: 5554,
            serial: "emulator-5554"
        ))
        h.control.setKillRemovesAVD(false) // simulates an AVD that never exits

        await assertFleetError(.stopTimeout) {
            try await h.fleet.switchMode(avd: "Azurelane", to: true)
        }
        XCTAssertEqual(h.control.killCount(), 1)
        XCTAssertEqual(h.control.spawnCount(), 0)
        XCTAssertEqual(h.control.currentState("Azurelane")?.running, true)
        XCTAssertTrue(h.sleeps.intervals.allSatisfy { $0 == 0.01 })
        XCTAssertGreaterThanOrEqual(h.sleeps.count, 2)
        XCTAssertFalse(h.sleeps.intervals.contains(0.3)) // never reached settle/spawn
    }

    func testSwitchModeRecheckMaaEndAndSpawnFailureHalt() async throws {
        let h = try makeHarness(tier: .manual, quickSwitch: true, maaend: false)
        h.control.upsert(FakeAVDState(
            name: "Azurelane",
            running: true,
            headless: false,
            port: 5554,
            serial: "emulator-5554"
        ))
        // MaaEnd appears while the emulator is shutting down.
        h.control.setMaaendAfterKill(true)
        await assertFleetError(.maaendMutex) {
            try await h.fleet.switchMode(avd: "Azurelane", to: true)
        }
        XCTAssertEqual(h.control.killCount(), 1)
        XCTAssertEqual(h.control.spawnCount(), 0)
        XCTAssertEqual(h.control.currentState("Azurelane")?.running, false)

        // Spawn failure after a successful stop surfaces spawn-failed and halts.
        let h2 = try makeHarness(tier: .manual, quickSwitch: true, maaend: false)
        h2.control.upsert(FakeAVDState(
            name: "Azurelane",
            running: true,
            headless: false,
            port: 5554,
            serial: "emulator-5554"
        ))
        h2.control.setFailSpawn(true)
        await assertFleetError(.spawnFailed("launchFailed(\"fake spawn failed\")")) {
            try await h2.fleet.switchMode(avd: "Azurelane", to: true)
        }
        XCTAssertEqual(h2.control.killCount(), 1)
        XCTAssertEqual(h2.control.spawnCount(), 1)
        XCTAssertEqual(h2.control.currentState("Azurelane")?.running, false)
    }

    // MARK: Poller scheduling

    func testStartSelfHealUses15SecondPollInterval() async throws {
        let workspace = try TestWorkspace(label: "selfheal-loop")
        let environment = try makeFakeEmulatorEnvironment(workspace: workspace)
        let control = FakeEmulatorProcessControl()
        let settings = SettingsBox(AppSettings(emulatorControlTier: .selfheal))
        let clock = FakeClock()
        let sleeps = SleepRecorder()
        let sleeper: @Sendable (TimeInterval) async throws -> Void = { seconds in
            sleeps.append(seconds)
            throw CancellationError()
        }
        let fleet = EmulatorFleet(
            environment: environment,
            settingsProvider: settings.provider(),
            processControl: control,
            policy: .default,
            now: clock.provider(),
            sleeper: sleeper
        )
        await fleet.startSelfHeal()
        let deadline = Date().addingTimeInterval(2)
        while sleeps.count == 0 && Date() < deadline {
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
        await fleet.stopSelfHeal()
        XCTAssertEqual(sleeps.intervals, [15])
    }

    // MARK: Idle auto-restart

    func testIdleRestartCandidatesRequireUptimeHeadlessAndStablePid() async throws {
        var policy = EmulatorFleetPolicy()
        policy.idleRestartThreshold = 60
        let h = try makeHarness(tier: .manual, maaend: false, policy: policy)
        h.control.upsert(FakeAVDState(
            name: "Azurelane",
            running: true,
            headless: true,
            port: 5554,
            serial: "emulator-5554"
        ))
        h.control.upsert(FakeAVDState(
            name: "Arknight",
            running: true,
            headless: false,
            port: 5556,
            serial: "emulator-5556"
        ))

        _ = await h.fleet.refresh()
        var candidates = await h.fleet.idleRestartCandidates()
        XCTAssertEqual(candidates, [])

        h.clock.advance(59)
        _ = await h.fleet.refresh()
        candidates = await h.fleet.idleRestartCandidates()
        XCTAssertEqual(candidates, [])

        h.clock.advance(1)
        _ = await h.fleet.refresh()
        candidates = await h.fleet.idleRestartCandidates()
        XCTAssertEqual(candidates, ["Azurelane"])

        // A new qemu pid resets the uptime anchor.
        h.control.configure(name: "Azurelane") { state in
            state.pid = 9999
        }
        _ = await h.fleet.refresh()
        candidates = await h.fleet.idleRestartCandidates()
        XCTAssertEqual(candidates, [])

        h.clock.advance(60)
        _ = await h.fleet.refresh()
        candidates = await h.fleet.idleRestartCandidates()
        XCTAssertEqual(candidates, ["Azurelane"])

        // Stopping clears the anchor.
        h.control.removeRunning("Azurelane")
        _ = await h.fleet.refresh()
        h.control.configure(name: "Azurelane") { state in
            state.running = true
            state.pid = 10001
        }
        _ = await h.fleet.refresh()
        candidates = await h.fleet.idleRestartCandidates()
        XCTAssertEqual(candidates, [])
    }

    func testIdleRestartRelaunchesHeadlessAndEmitsIdleRestarted() async throws {
        let h = try makeHarness(tier: .manual, maaend: false)
        h.control.upsert(FakeAVDState(
            name: "Azurelane",
            running: true,
            headless: true,
            port: 5554,
            serial: "emulator-5554"
        ))
        let collector = EventCollector()
        await collector.start(await h.fleet.eventUpdates())

        try await h.fleet.idleRestart(avd: "Azurelane")

        XCTAssertEqual(h.control.killCount(), 1)
        let kill = try XCTUnwrap(h.control.recordedKillInvocations().first)
        XCTAssertEqual(kill.arguments, ["-s", "emulator-5554", "emu", "kill"])
        XCTAssertEqual(kill.timeout, 10)
        XCTAssertEqual(h.control.spawnCount(), 1)
        let spawn = try XCTUnwrap(h.control.recordedSpawnInvocations().first)
        XCTAssertEqual(spawn.arguments, buildLaunchArgs(name: "Azurelane", headless: true))
        XCTAssertTrue(spawn.arguments.contains("-no-window"))
        XCTAssertEqual(h.sleeps.intervals, [0.3])
        XCTAssertEqual(h.control.currentState("Azurelane")?.headless, true)

        let events = await collector.waitForCount(1)
        XCTAssertEqual(events, [EmuEvent(avd: "Azurelane", incident: .idleRestarted)])
        let snapshot = await h.fleet.refresh()
        let azure = try XCTUnwrap(snapshot.avds.first { $0.name == "Azurelane" })
        XCTAssertEqual(azure.mode, .headless)
        await collector.stop()
    }

    func testIdleRestartRefusesBeforeKillWhenGated() async throws {
        // Windowed AVD is refused.
        let windowed = try makeHarness(tier: .manual, maaend: false)
        windowed.control.upsert(FakeAVDState(
            name: "Arknight",
            running: true,
            headless: false,
            port: 5556,
            serial: "emulator-5556"
        ))
        await assertFleetError(.notHeadless) {
            try await windowed.fleet.idleRestart(avd: "Arknight")
        }
        XCTAssertEqual(windowed.control.killCount(), 0)
        XCTAssertEqual(windowed.control.spawnCount(), 0)

        // readonly tier refuses.
        let readonly = try makeHarness(tier: .readonly, maaend: false)
        readonly.control.upsert(FakeAVDState(
            name: "Azurelane",
            running: true,
            headless: true,
            port: 5554,
            serial: "emulator-5554"
        ))
        await assertFleetError(.readOnly) {
            try await readonly.fleet.idleRestart(avd: "Azurelane")
        }
        XCTAssertEqual(readonly.control.killCount(), 0)

        // Feature switch off refuses.
        let disabled = try makeHarness(tier: .manual, maaend: false)
        disabled.control.upsert(FakeAVDState(
            name: "Azurelane",
            running: true,
            headless: true,
            port: 5554,
            serial: "emulator-5554"
        ))
        disabled.settings.update { $0.emulatorIdleRestartMode = .off }
        await assertFleetError(.idleRestartDisabled) {
            try await disabled.fleet.idleRestart(avd: "Azurelane")
        }
        XCTAssertEqual(disabled.control.killCount(), 0)

        // MaaEnd mutex refuses before any kill.
        let mutex = try makeHarness(tier: .manual, maaend: true)
        mutex.control.upsert(FakeAVDState(
            name: "Azurelane",
            running: true,
            headless: true,
            port: 5554,
            serial: "emulator-5554"
        ))
        await assertFleetError(.maaendMutex) {
            try await mutex.fleet.idleRestart(avd: "Azurelane")
        }
        XCTAssertEqual(mutex.control.killCount(), 0)

        // Stopped AVD.
        let stopped = try makeHarness(tier: .manual, maaend: false)
        await assertFleetError(.notRunning) {
            try await stopped.fleet.idleRestart(avd: "Azurelane")
        }
        XCTAssertEqual(stopped.control.killCount(), 0)
    }

    func testIdleRestartActiveTiersAccumulateActivityAndResetWithPid() async throws {
        var policy = EmulatorFleetPolicy()
        policy.idleRestartThreshold = 6 * 3600
        let h = try makeHarness(tier: .manual, maaend: false, policy: policy)
        h.control.upsert(FakeAVDState(
            name: "Azurelane",
            running: true,
            headless: true,
            port: 5554,
            serial: "emulator-5554"
        ))
        h.settings.update { $0.emulatorIdleRestartMode = .aggressive }
        _ = await h.fleet.refresh()

        // Idle ticks do not accrue active time.
        await h.fleet.recordIdleActivity(active: false)
        h.clock.advance(60)
        await h.fleet.recordIdleActivity(active: false)
        var candidates = await h.fleet.idleRestartCandidates()
        XCTAssertEqual(candidates, [])

        // 29 active minutes (29 × 60s samples) stay below the 30 min tier.
        await h.fleet.recordIdleActivity(active: true)
        for _ in 0..<29 {
            h.clock.advance(60)
            await h.fleet.recordIdleActivity(active: true)
        }
        candidates = await h.fleet.idleRestartCandidates()
        XCTAssertEqual(candidates, [])

        // The 30th active minute crosses the aggressive threshold.
        h.clock.advance(60)
        await h.fleet.recordIdleActivity(active: true)
        candidates = await h.fleet.idleRestartCandidates()
        XCTAssertEqual(candidates, ["Azurelane"])

        // Standard tier (60 min) is not yet satisfied by 30 min of activity.
        h.settings.update { $0.emulatorIdleRestartMode = .standard }
        candidates = await h.fleet.idleRestartCandidates()
        XCTAssertEqual(candidates, [])

        // Conservative ignores activity and only triggers on uptime.
        h.settings.update { $0.emulatorIdleRestartMode = .conservative }
        candidates = await h.fleet.idleRestartCandidates()
        XCTAssertEqual(candidates, [])

        // A new qemu pid clears accumulated activity and restarts the uptime anchor.
        h.settings.update { $0.emulatorIdleRestartMode = .aggressive }
        h.control.configure(name: "Azurelane") { state in
            state.pid = 9999
        }
        _ = await h.fleet.refresh()
        candidates = await h.fleet.idleRestartCandidates()
        XCTAssertEqual(candidates, [])
    }

    func testIdleRestartActiveTiersKeepUptimeFallbackAndOffHasNoCandidates() async throws {
        var policy = EmulatorFleetPolicy()
        policy.idleRestartThreshold = 60
        let h = try makeHarness(tier: .manual, maaend: false, policy: policy)
        h.control.upsert(FakeAVDState(
            name: "Azurelane",
            running: true,
            headless: true,
            port: 5554,
            serial: "emulator-5554"
        ))
        h.settings.update { $0.emulatorIdleRestartMode = .standard }
        _ = await h.fleet.refresh()

        // Active tiers keep the uptime threshold as fallback even with no activity.
        h.clock.advance(60)
        _ = await h.fleet.refresh()
        var candidates = await h.fleet.idleRestartCandidates()
        XCTAssertEqual(candidates, ["Azurelane"])

        // Off disables candidates entirely.
        h.settings.update { $0.emulatorIdleRestartMode = .off }
        candidates = await h.fleet.idleRestartCandidates()
        XCTAssertEqual(candidates, [])
    }
}
