import Foundation

/// Android-emulator fleet control (100% guard/invariant parity with
/// `src/emulators.rs`): one shared `ps` scan, concurrent adb probes with hard
/// timeouts, MaaEnd mutex, strict `ControlTier` gating, MoltenVK-pinned
/// launch, crash-loop-guarded 15s self-heal poller and one-click mode switch.
///
/// Ownership contract: the LAUNCHER is the sole executor of emulator
/// start/stop; the self-heal poller shares one operation permit with manual
/// actions so double-clicks and queued revives cannot race.
public actor EmulatorFleet {
    public let environment: EmulatorEnvironment
    public let policy: EmulatorFleetPolicy

    private let settingsProvider: @Sendable () -> AppSettings
    private let processControl: any EmulatorProcessControl
    private let ownershipStore: EmulatorOwnershipStore?
    private let now: @Sendable () -> Date
    private let sleeper: @Sendable (TimeInterval) async throws -> Void

    public private(set) var snapshot: FleetSnapshot

    private var opInFlight = false
    private var pollInFlight = false
    private var healState: [String: HealTrack] = [:]
    private var expectedStops: [String: Date] = [:]
    private var managedPIDs: [String: Int32]
    private struct IdleAnchor {
        var pid: Int32?
        var since: Date
        var activeSeconds: TimeInterval = 0
        var lastActivitySample: Date?
    }

    /// First-observation anchors for the idle-restart guardian, keyed by AVD
    /// name and stamped with the observed qemu pid (a new pid restarts the
    /// uptime clock and clears accumulated ALAS-active time).
    private var idleAnchors: [String: IdleAnchor] = [:]
    private var selfHealTask: Task<Void, Never>?
    private var selfHealGeneration: UUID?
    private var stateContinuations: [UUID: AsyncStream<FleetSnapshot>.Continuation] = [:]
    private var eventContinuations: [UUID: AsyncStream<EmuEvent>.Continuation] = [:]

    public init(
        environment: EmulatorEnvironment = .detect(),
        paths: AppPaths? = nil,
        settingsProvider: (@Sendable () -> AppSettings)? = nil,
        processControl: any EmulatorProcessControl = SystemEmulatorProcessControl(),
        ownershipStore: EmulatorOwnershipStore? = nil,
        policy: EmulatorFleetPolicy = EmulatorFleetPolicy(),
        now: @escaping @Sendable () -> Date = { Date() },
        sleeper: @escaping @Sendable (TimeInterval) async throws -> Void = { seconds in
            try await EmulatorFleet.defaultSleeper(seconds)
        }
    ) {
        self.environment = environment
        self.policy = policy
        let provider: @Sendable () -> AppSettings
        if let settingsProvider {
            provider = settingsProvider
        } else {
            let store = AppSettingsStore(paths: paths ?? AppPaths())
            provider = { store.load() }
        }
        self.settingsProvider = provider
        self.processControl = processControl
        let resolvedOwnershipStore = ownershipStore ?? paths.map { EmulatorOwnershipStore(paths: $0) }
        self.ownershipStore = resolvedOwnershipStore
        self.managedPIDs = resolvedOwnershipStore?.load() ?? [:]
        self.now = now
        self.sleeper = sleeper
        let settings = provider()
        self.snapshot = FleetSnapshot(
            tier: ControlTier(settings.emulatorControlTier),
            maaendPresent: false,
            defaultHeadless: settings.emulatorDefaultHeadless,
            quickSwitch: settings.emulatorQuickSwitch,
            avds: []
        )
    }

    public static func defaultSleeper(_ seconds: TimeInterval) async throws {
        guard seconds > 0 else { return }
        let clamped = min(seconds, 86_400 * 30)
        try await Task.sleep(nanoseconds: UInt64(clamped * 1_000_000_000))
    }

    // MARK: Observable state / event streams

    /// Async stream of fleet snapshots. Yields the current snapshot immediately.
    public func stateUpdates() -> AsyncStream<FleetSnapshot> {
        let id = UUID()
        let current = snapshot
        return AsyncStream { continuation in
            stateContinuations[id] = continuation
            continuation.yield(current)
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeStateContinuation(id) }
            }
        }
    }

    /// Async stream of emulator incidents (`Died` / `CrashRevived` /
    /// `CrashHalt` / `Stuck`). Passive detection runs on every tier.
    public func eventUpdates() -> AsyncStream<EmuEvent> {
        let id = UUID()
        return AsyncStream { continuation in
            eventContinuations[id] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeEventContinuation(id) }
            }
        }
    }

    private func removeStateContinuation(_ id: UUID) {
        stateContinuations.removeValue(forKey: id)
    }

    private func removeEventContinuation(_ id: UUID) {
        eventContinuations.removeValue(forKey: id)
    }

    private func yieldState(_ value: FleetSnapshot) {
        for continuation in stateContinuations.values {
            continuation.yield(value)
        }
    }

    private func emitEvent(_ event: EmuEvent) {
        for continuation in eventContinuations.values {
            continuation.yield(event)
        }
    }

    // MARK: Fleet snapshot

    /// Probe everything and update the observable snapshot. Settings come from
    /// the settings provider (fresh read — parity with `fleet_snapshot`).
    @discardableResult
    public func refresh() async -> FleetSnapshot {
        let settings = settingsProvider()
        let tier = ControlTier(settings.emulatorControlTier)
        let scan = await scanProcesses()
        let serials = await serialsByAVD()
        let inventory = avdInventory()
        let observedNow = now()
        var ownershipDirty = false
        for name in inventory {
            let qemu = scan.running[name]
            let runningFlag = qemu != nil || serials[name] != nil
            if runningFlag {
                if let tracked = managedPIDs[name], qemu?.pid != tracked {
                    managedPIDs.removeValue(forKey: name)
                    ownershipDirty = true
                }
                if let anchor = idleAnchors[name], anchor.pid == qemu?.pid { continue }
                idleAnchors[name] = IdleAnchor(pid: qemu?.pid, since: observedNow)
            } else {
                if managedPIDs.removeValue(forKey: name) != nil {
                    ownershipDirty = true
                }
                idleAnchors.removeValue(forKey: name)
            }
        }
        if ownershipDirty {
            ownershipStore?.save(managedPIDs)
        }
        let avds: [AvdStatus] = inventory.map { name in
            let qemu = scan.running[name]
            let runningFlag = qemu != nil || serials[name] != nil
            let mode: EmulatorRunMode? = runningFlag ? qemu.map { $0.headless ? .headless : .windowed } : nil
            let serial = serials[name] ?? qemu?.port.map { "emulator-\($0)" }
            let ownership: EmulatorOwnership?
            if runningFlag {
                if let pid = qemu?.pid, managedPIDs[name] == pid {
                    ownership = .managed
                } else {
                    ownership = .external
                }
            } else {
                ownership = nil
            }
            return AvdStatus(
                name: name,
                running: runningFlag,
                mode: mode,
                port: qemu?.port,
                pinnedPort: pinnedPort(for: name),
                pid: qemu?.pid,
                serial: serial,
                blockedReason: startBlockReason(
                    tier: tier,
                    name: name,
                    maaendPresent: scan.maaendPresent
                ),
                ownership: ownership
            )
        }
        let updated = FleetSnapshot(
            tier: tier,
            maaendPresent: scan.maaendPresent,
            defaultHeadless: settings.emulatorDefaultHeadless,
            quickSwitch: settings.emulatorQuickSwitch,
            avds: avds
        )
        snapshot = updated
        yieldState(updated)
        return updated
    }

    /// Live start-block query for one AVD (fresh settings + one ps scan).
    public func blockReason(for avd: String) async -> String? {
        let settings = settingsProvider()
        let scan = await scanProcesses()
        return startBlockReason(
            tier: ControlTier(settings.emulatorControlTier),
            name: avd,
            maaendPresent: scan.maaendPresent
        )
    }

    // MARK: Manual actions

    /// Manual start (mirrors `manual_start`): enforces tier + MaaEnd mutex at
    /// click time, checks already-running, validates AVD/binary, spawns with
    /// the pinned MoltenVK environment and clears any self-heal halt.
    @discardableResult
    public func start(avd: String, headless: Bool? = nil) async throws -> Int32? {
        guard acquirePermit() else { throw EmulatorFleetError.busy }
        defer { releasePermit() }

        let settings = settingsProvider()
        let targetHeadless = headless ?? settings.emulatorDefaultHeadless
        let scan = await scanProcesses()
        let tier = ControlTier(settings.emulatorControlTier)
        if let reason = startBlockReason(tier: tier, name: avd, maaendPresent: scan.maaendPresent) {
            throw EmulatorFleetError.fromBlockReason(reason) ?? .maaendMutex
        }
        if scan.running[avd] != nil {
            throw EmulatorFleetError.alreadyRunning
        }
        let serials = await serialsByAVD()
        if serials[avd] != nil {
            throw EmulatorFleetError.alreadyRunning
        }
        let pid = try await spawnEmulator(avd: avd, headless: targetHeadless)
        clearHaltWithMode(name: avd, headless: targetHeadless)
        return pid
    }

    /// Manual stop (mirrors `manual_stop`): graceful `adb emu kill`, never a
    /// signal. `readonly` observes only and refuses all control actions.
    public func stop(avd: String) async throws {
        guard acquirePermit() else { throw EmulatorFleetError.busy }
        defer { releasePermit() }

        let settings = settingsProvider()
        let tier = ControlTier(settings.emulatorControlTier)
        guard tier.allowsManualControl else { throw EmulatorFleetError.readOnly }

        markExpectedStop(name: avd)
        let serials = await serialsByAVD()
        guard let serial = serials[avd] else {
            setHalt(name: avd)
            throw EmulatorFleetError.notRunning
        }
        guard await runAdb(
            ["-s", serial, "emu", "kill"],
            timeout: policy.emuKillTimeout
        ) != nil else {
            throw EmulatorFleetError.adbFailed
        }
        // A purposeful stop must not be revived by the self-heal poller.
        setHalt(name: avd)
    }

    /// One-click windowed ↔ headless switch (mirrors `manual_switch_mode`):
    /// gated by `emulatorQuickSwitch`, validates tier/mutex/binary/AVD/current
    /// mode BEFORE issuing `emu kill`, waits for exit, re-checks the start gate
    /// (MaaEnd may have appeared) and relaunches in the target mode.
    public func switchMode(avd: String, to targetHeadless: Bool) async throws {
        guard acquirePermit() else { throw EmulatorFleetError.busy }
        defer { releasePermit() }

        let settings = settingsProvider()
        let scan = await scanProcesses()
        let serials = await serialsByAVD()
        let pre = SwitchPreSnapshot(
            tier: ControlTier(settings.emulatorControlTier),
            quickSwitch: settings.emulatorQuickSwitch,
            maaend: scan.maaendPresent,
            avdExists: avdInventory().contains(avd),
            emulatorExists: FileManager.default.fileExists(atPath: environment.emulatorURL.path),
            qemu: scan.running[avd],
            serial: serials[avd]
        )
        try await switchModeWith(avd: avd, targetHeadless: targetHeadless, pre: pre)
    }

    /// Graceful stop and relaunch under Alas ownership (takeover / restart).
    /// Unlike `switchMode`, works without `emulatorQuickSwitch` and preserves
    /// the current display mode unless `headless` is explicitly supplied.
    /// Every gate (tier, MaaEnd mutex, AVD, binary, running/serial) is checked
    /// BEFORE `emu kill`; post-kill gate failure halts self-heal for the AVD.
    @discardableResult
    public func restart(avd: String, headless: Bool? = nil) async throws -> Int32 {
        guard acquirePermit() else { throw EmulatorFleetError.busy }
        defer { releasePermit() }

        let settings = settingsProvider()
        let tier = ControlTier(settings.emulatorControlTier)
        guard tier.allowsManualControl else { throw EmulatorFleetError.readOnly }
        let scan = await scanProcesses()
        if let reason = startBlockReason(tier: tier, name: avd, maaendPresent: scan.maaendPresent) {
            throw EmulatorFleetError.fromBlockReason(reason) ?? .maaendMutex
        }
        guard avdInventory().contains(avd) else { throw EmulatorFleetError.noSuchAVD }
        guard FileManager.default.fileExists(atPath: environment.emulatorURL.path) else {
            throw EmulatorFleetError.emulatorBinaryMissing
        }
        let serials = await serialsByAVD()
        let qemu = scan.running[avd]
        let serial = serials[avd]
        guard qemu != nil || serial != nil else { throw EmulatorFleetError.notRunning }
        guard let serial else { throw EmulatorFleetError.notReady }
        let targetHeadless = headless ?? qemu?.headless ?? settings.emulatorDefaultHeadless

        markExpectedStop(name: avd)
        guard await runAdb(
            ["-s", serial, "emu", "kill"],
            timeout: policy.emuKillTimeout
        ) != nil else {
            clearExpectedStop(name: avd)
            throw EmulatorFleetError.adbFailed
        }

        let deadline = now().addingTimeInterval(policy.switchStopTimeout)
        var exited = false
        while true {
            if !(await isAVDRunning(avd)) {
                exited = true
                break
            }
            if now() >= deadline { break }
            do {
                try await sleeper(policy.switchStopPoll)
            } catch {
                setHalt(name: avd)
                throw EmulatorFleetError.stopTimeout
            }
        }
        if !exited {
            setHalt(name: avd)
            throw EmulatorFleetError.stopTimeout
        }
        if policy.switchPostExitSettle > 0 {
            do {
                try await sleeper(policy.switchPostExitSettle)
            } catch {
                setHalt(name: avd)
                throw EmulatorFleetError.stopTimeout
            }
        }

        let freshSettings = settingsProvider()
        let freshTier = ControlTier(freshSettings.emulatorControlTier)
        let freshScan = await scanProcesses()
        if let reason = startBlockReason(
            tier: freshTier,
            name: avd,
            maaendPresent: freshScan.maaendPresent
        ) {
            setHalt(name: avd)
            throw EmulatorFleetError.fromBlockReason(reason) ?? .maaendMutex
        }

        let pid: Int32
        do {
            pid = try await spawnEmulator(avd: avd, headless: targetHeadless)
            clearHaltWithMode(name: avd, headless: targetHeadless)
        } catch {
            setHalt(name: avd)
            throw error
        }
        idleAnchors.removeValue(forKey: avd)
        return pid
    }

    // MARK: Idle maintenance

    /// Feed one ALAS activity sample (`true` while a task runs or a tool is
    /// executing) into the guardian. Active wall time accrues per AVD anchor,
    /// capped per sample, and resets with the qemu pid.
    public func recordIdleActivity(active: Bool) {
        let observedNow = now()
        for (name, var anchor) in idleAnchors {
            if active, let last = anchor.lastActivitySample {
                let delta = observedNow.timeIntervalSince(last)
                anchor.activeSeconds += min(max(0, delta), EmulatorIdlePolicy.activitySampleCap)
            }
            anchor.lastActivitySample = observedNow
            idleAnchors[name] = anchor
        }
    }

    /// Running headless AVDs eligible under the configured
    /// `EmulatorIdleRestartMode`: `.conservative` needs uptime ≥
    /// `policy.idleRestartThreshold`; `.standard`/`.aggressive` need cumulative
    /// ALAS-active time ≥ the mode's threshold, with the same uptime fallback.
    /// When `includeExternal` is `true`, externally-started headless AVDs also
    /// qualify so the guardian can take them over in the next quiet window.
    /// Anchors are refreshed by `refresh()`; windowed AVDs are never eligible.
    public func idleRestartCandidates(includeExternal: Bool = false) -> [String] {
        let mode = settingsProvider().emulatorIdleRestartMode
        guard mode.isEnabled else { return [] }
        let observedNow = now()
        return snapshot.avds.compactMap { avd in
            guard avd.running, avd.mode == .headless,
                  let anchor = idleAnchors[avd.name]
            else { return nil }
            if includeExternal && avd.ownership == .external {
                return avd.name
            }
            let uptimeDue = observedNow.timeIntervalSince(anchor.since) >= policy.idleRestartThreshold
            if let activeThreshold = mode.activeThreshold {
                return anchor.activeSeconds >= activeThreshold || uptimeDue ? avd.name : nil
            }
            return uptimeDue ? avd.name : nil
        }
    }

    /// Stop a headless AVD gracefully and relaunch it headless. Every gate
    /// (switch, tier, MaaEnd mutex, AVD/binary) is checked BEFORE `emu kill`;
    /// a failure after the kill halts the AVD like `switchMode`. Success
    /// announces itself through `.idleRestarted` on the event stream.
    public func idleRestart(avd: String) async throws {
        guard acquirePermit() else { throw EmulatorFleetError.busy }
        defer { releasePermit() }

        let settings = settingsProvider()
        guard settings.emulatorIdleRestartMode.isEnabled else { throw EmulatorFleetError.idleRestartDisabled }
        let tier = ControlTier(settings.emulatorControlTier)
        guard tier.allowsManualControl else { throw EmulatorFleetError.readOnly }
        let scan = await scanProcesses()
        guard let qemu = scan.running[avd] else { throw EmulatorFleetError.notRunning }
        guard qemu.headless else { throw EmulatorFleetError.notHeadless }
        if let reason = startBlockReason(tier: tier, name: avd, maaendPresent: scan.maaendPresent) {
            throw EmulatorFleetError.fromBlockReason(reason) ?? .maaendMutex
        }
        guard avdInventory().contains(avd) else { throw EmulatorFleetError.noSuchAVD }
        guard FileManager.default.fileExists(atPath: environment.emulatorURL.path) else {
            throw EmulatorFleetError.emulatorBinaryMissing
        }
        let serials = await serialsByAVD()
        guard let serial = serials[avd] else { throw EmulatorFleetError.notReady }

        markExpectedStop(name: avd)
        guard await runAdb(
            ["-s", serial, "emu", "kill"],
            timeout: policy.emuKillTimeout
        ) != nil else {
            clearExpectedStop(name: avd)
            throw EmulatorFleetError.adbFailed
        }

        let deadline = now().addingTimeInterval(policy.switchStopTimeout)
        var exited = false
        while true {
            if !(await isAVDRunning(avd)) {
                exited = true
                break
            }
            if now() >= deadline { break }
            do {
                try await sleeper(policy.switchStopPoll)
            } catch {
                setHalt(name: avd)
                throw EmulatorFleetError.stopTimeout
            }
        }
        if !exited {
            setHalt(name: avd)
            throw EmulatorFleetError.stopTimeout
        }
        if policy.switchPostExitSettle > 0 {
            do {
                try await sleeper(policy.switchPostExitSettle)
            } catch {
                setHalt(name: avd)
                throw EmulatorFleetError.stopTimeout
            }
        }

        // Re-check the gates (MaaEnd may have appeared, tier/switch may have
        // changed while the old emulator was exiting).
        let freshSettings = settingsProvider()
        let freshScan = await scanProcesses()
        if let reason = startBlockReason(
            tier: ControlTier(freshSettings.emulatorControlTier),
            name: avd,
            maaendPresent: freshScan.maaendPresent
        ) {
            setHalt(name: avd)
            throw EmulatorFleetError.fromBlockReason(reason) ?? .maaendMutex
        }
        guard freshSettings.emulatorIdleRestartMode.isEnabled else {
            setHalt(name: avd)
            throw EmulatorFleetError.idleRestartDisabled
        }

        do {
            _ = try await spawnEmulator(avd: avd, headless: true)
            clearHaltWithMode(name: avd, headless: true)
        } catch {
            setHalt(name: avd)
            throw error
        }
        idleAnchors.removeValue(forKey: avd)
        emitEvent(EmuEvent(avd: avd, incident: .idleRestarted))
    }

    // MARK: Self-heal

    /// Start the 15s self-heal poller (tier read fresh each cycle, so a
    /// settings change takes effect within one poll). Passive detection
    /// (Died/Stuck) runs on every tier; only auto-revive is gated.
    public func startSelfHeal() {
        guard selfHealTask == nil else { return }
        let id = UUID()
        selfHealGeneration = id
        let interval = policy.pollInterval
        let sleeper = self.sleeper
        selfHealTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await sleeper(interval)
                } catch {
                    break
                }
                guard let self else { break }
                if Task.isCancelled { break }
                await self.pollSelfHealOnce()
            }
            await self?.selfHealLoopFinished(id)
        }
    }

    public func stopSelfHeal() {
        selfHealTask?.cancel()
        selfHealTask = nil
        selfHealGeneration = nil
    }

    private func selfHealLoopFinished(_ id: UUID) {
        if selfHealGeneration == id {
            selfHealTask = nil
            selfHealGeneration = nil
        }
    }

    /// Trigger one immediate self-heal / passive-detection cycle (e.g. when an
    /// ALAS instance exits abnormally, to avoid waiting for the 15s tick).
    public func pollSelfHealNow() async {
        await pollSelfHealOnce()
    }

    /// Poll `sys.boot_completed` until the guest finishes booting (`"1"`) or
    /// `timeout` elapses. Used before auto-restarting a crashed ALAS instance
    /// after `.crashRevived`.
    public func waitForBootCompleted(
        avd: String,
        timeout: TimeInterval = 60,
        pollInterval: TimeInterval = 1.0
    ) async -> Bool {
        let deadline = now().addingTimeInterval(max(0, timeout))
        let step = max(0.05, pollInterval)
        while true {
            if let serial = (await serialsByAVD())[avd] {
                let output = await runAdb(
                    ["-s", serial, "shell", "getprop", "sys.boot_completed"],
                    timeout: policy.stuckProbeTimeout
                )
                if let output, output.trimmingCharacters(in: .whitespacesAndNewlines) == "1" {
                    return true
                }
            }
            let remaining = deadline.timeIntervalSince(now())
            if remaining <= 0 { return false }
            do {
                try await sleeper(min(step, remaining))
            } catch {
                return false
            }
        }
    }

    /// One poll cycle (internal so tests can drive it deterministically with
    /// an injected clock). Mirrors `spawn_self_heal_poller` loop body.
    func pollSelfHealOnce() async {
        guard !pollInFlight else { return }
        pollInFlight = true
        defer { pollInFlight = false }
        let revisions: [String: UInt64] = healState.mapValues { $0.revision }
        let settings = settingsProvider()
        let tier = ControlTier(settings.emulatorControlTier)
        let scan = await scanProcesses()
        let serials = await serialsByAVD()
        let inventory = avdInventory()
        let observedNow = now()

        enum Action {
            case revive(UInt64)
            case notify(EmuIncident)
        }
        var actions: [(String, Action)] = []

        for name in inventory {
            let isRunning = scan.running[name] != nil || serials[name] != nil
            var track = healState[name] ?? HealTrack()
            // A manual operation during the scan owns the newer state.
            if track.revision != (revisions[name] ?? 0) { continue }
            if isRunning {
                let observedHeadless: Bool? = scan.running[name].map { $0.headless }
                if track.runningSince == nil {
                    track.markRunning(mode: observedHeadless, now: observedNow)
                } else if let observedHeadless {
                    track.lastHeadless = observedHeadless
                }
                healState[name] = track
                continue
            }
            if track.pendingRevive {
                healState[name] = track
                actions.append((name, .revive(track.revision)))
                continue
            }
            guard let since = track.runningSince else {
                healState[name] = track
                continue
            }
            track.runningSince = nil
            let uptime = observedNow.timeIntervalSince(since)
            if track.halted {
                healState[name] = track
                continue
            }
            if consumeExpectedStop(name: name) {
                // manual_stop announced this death — not an incident.
                healState[name] = track
                continue
            }
            switch reviveDecision(
                tier: tier,
                maaendPresent: scan.maaendPresent,
                uptimeBeforeDeath: uptime,
                minUptime: policy.minUptime
            ) {
            case .revive:
                track.pendingRevive = true
                healState[name] = track
                actions.append((name, .revive(track.revision)))
            case .skip:
                healState[name] = track
                actions.append((name, .notify(.died)))
            case .halt:
                track.halted = true
                healState[name] = track
                actions.append((name, .notify(.crashHalt)))
            }
        }

        for (name, action) in actions {
            switch action {
            case .revive(let revision):
                if let incident = await attemptRevive(name: name, revision: revision) {
                    emitEvent(EmuEvent(avd: name, incident: incident))
                }
            case .notify(let incident):
                emitEvent(EmuEvent(avd: name, incident: incident))
            }
        }

        // Stuck probe (passive, ALL tiers): one bounded `adb shell echo` per
        // running AVD past the boot grace. Observation, not control.
        let stuckNow = now()
        for (name, serial) in serials.sorted(by: { $0.key < $1.key }) {
            guard let track = healState[name], let since = track.runningSince else { continue }
            guard stuckNow.timeIntervalSince(since) >= policy.stuckBootGrace else { continue }
            let probeRevision = track.revision
            let invocation = CommandInvocation(
                executable: environment.adbURL,
                arguments: ["-s", serial, "shell", "echo", "ok"],
                timeout: policy.stuckProbeTimeout
            )
            let output = await processControl.runProbe(invocation)
            let probeOK = classifyShellProbe(output)
            var current = healState[name] ?? HealTrack()
            if current.runningSince == nil || current.revision != probeRevision { continue }
            let fired = stuckDecision(
                probeOK: probeOK,
                failStreak: &current.stuckFails,
                fired: &current.stuckFired
            )
            healState[name] = current
            if fired {
                emitEvent(EmuEvent(avd: name, incident: .stuck))
            }
        }
    }

    /// Attempt one queued revive. Shares the operation permit so a manual
    /// action in flight preserves `pendingRevive` until the next cycle
    /// (starts exactly once, never concurrently with manual ops).
    func attemptRevive(name: String, revision: UInt64) async -> EmuIncident? {
        guard acquirePermit() else { return nil }
        defer { releasePermit() }
        guard let track = healState[name], track.canRevive(revision: revision) else { return nil }

        let settings = settingsProvider()
        let scan = await scanProcesses()
        var running = scan.running[name] != nil
        if !running {
            running = (await serialsByAVD())[name] != nil
        }
        let probe = ReviveProbe(
            tier: ControlTier(settings.emulatorControlTier),
            maaend: scan.maaendPresent,
            running: running,
            defaultHeadless: settings.emulatorDefaultHeadless
        )

        guard var track = healState[name], track.canRevive(revision: revision) else { return nil }
        if probe.running {
            track.markRunning(mode: nil, now: now())
            healState[name] = track
            return nil
        }
        if probe.tier != .selfheal || probe.maaend {
            track.cancelRevive()
            healState[name] = track
            return .died
        }
        let reviveHeadless = track.lastHeadless ?? probe.defaultHeadless
        healState[name] = track

        let spawnSucceeded: Bool
        do {
            _ = try await spawnEmulator(avd: name, headless: reviveHeadless)
            spawnSucceeded = true
        } catch {
            spawnSucceeded = false
        }

        guard var after = healState[name] else { return nil }
        if spawnSucceeded {
            after.markRunning(mode: reviveHeadless, now: now())
            healState[name] = after
            return .crashRevived
        }
        after.cancelRevive()
        after.halted = true
        healState[name] = after
        return .died
    }

    // MARK: Internals

    private func acquirePermit() -> Bool {
        if opInFlight { return false }
        opInFlight = true
        return true
    }

    private func releasePermit() {
        opInFlight = false
    }

    private func scanProcesses() async -> EmulatorProcessScan {
        let invocation = CommandInvocation(
            executable: URL(fileURLWithPath: "/bin/ps"),
            arguments: ["axww", "-o", "pid=,command="],
            timeout: policy.probeTimeout
        )
        guard let output = await processControl.runProbe(invocation) else {
            return .empty
        }
        let lines = output.split(whereSeparator: \.isNewline).map(String.init)
        return parseEmulatorProcessLines(lines)
    }

    private func runAdb(_ arguments: [String], timeout: TimeInterval) async -> String? {
        let invocation = CommandInvocation(
            executable: environment.adbURL,
            arguments: arguments,
            timeout: timeout
        )
        return await processControl.runProbe(invocation)
    }

    /// serial↔AVD mapping via the emulator consoles. `adb devices` then at
    /// most three concurrent `adb -s <serial> emu avd name` probes per chunk;
    /// results merge in input order (duplicate AVD names: last serial wins).
    func serialsByAVD() async -> [String: String] {
        guard let output = await runAdb(["devices"], timeout: policy.probeTimeout) else {
            return [:]
        }
        let serials = parseAdbDevices(output)
        let control = processControl
        let adbURL = environment.adbURL
        let timeout = policy.probeTimeout
        return await serialsByAVD(serials: serials) { serial in
            let invocation = CommandInvocation(
                executable: adbURL,
                arguments: ["-s", serial, "emu", "avd", "name"],
                timeout: timeout
            )
            return await control.runProbe(invocation)
        }
    }

    func serialsByAVD(
        serials: [String],
        query: @escaping @Sendable (String) async -> String?
    ) async -> [String: String] {
        var map: [String: String] = [:]
        var offset = 0
        while offset < serials.count {
            let end = min(offset + 3, serials.count)
            let chunk = Array(serials[offset..<end])
            let results = await withTaskGroup(of: (Int, String?).self) { group in
                for (index, serial) in chunk.enumerated() {
                    group.addTask { (index, await query(serial)) }
                }
                var collected: [Int: String?] = [:]
                for await (index, output) in group {
                    collected[index] = output
                }
                return collected
            }
            for index in chunk.indices {
                let output = (results[index] ?? nil) ?? nil
                if let name = output.flatMap(parseEmuAvdName) {
                    map[name] = chunk[index]
                }
            }
            offset = end
        }
        return map
    }

    private func avdInventory() -> [String] {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(atPath: environment.avdHome.path) else {
            return []
        }
        var names: [String] = []
        for entry in entries where entry.hasSuffix(".ini") {
            let name = String(entry.dropLast(4))
            if !name.isEmpty { names.append(name) }
        }
        names.sort()
        return names
    }

    private func spawnEmulator(avd: String, headless: Bool) async throws -> Int32 {
        guard avdInventory().contains(avd) else {
            throw EmulatorFleetError.noSuchAVD
        }
        guard FileManager.default.fileExists(atPath: environment.emulatorURL.path) else {
            throw EmulatorFleetError.emulatorBinaryMissing
        }
        let launchEnv = EmulatorLaunch.environment(for: environment)
        let invocation = CommandInvocation(
            executable: environment.emulatorURL,
            arguments: buildLaunchArgs(name: avd, headless: headless),
            workingDirectory: nil,
            environment: launchEnv,
            timeout: nil
        )
        switch await processControl.spawnDetached(invocation) {
        case .success(let pid):
            managedPIDs[avd] = pid
            ownershipStore?.save(managedPIDs)
            return pid
        case .failure(let error):
            throw EmulatorFleetError.spawnFailed(String(describing: error))
        }
    }

    // MARK: Purposeful-stop markers

    private func markExpectedStop(name: String) {
        var track = healState[name] ?? HealTrack()
        track.cancelRevive()
        healState[name] = track
        expectedStops[name] = now()
    }

    private func clearExpectedStop(name: String) {
        expectedStops.removeValue(forKey: name)
    }

    /// Whether a death right now was pre-announced by `stop`/`switchMode`
    /// (consuming the marker). Stale markers expire after `expectedStopTTL`.
    private func consumeExpectedStop(name: String) -> Bool {
        guard let at = expectedStops.removeValue(forKey: name) else { return false }
        return now().timeIntervalSince(at) < policy.expectedStopTTL
    }

    private func setHalt(name: String) {
        var track = healState[name] ?? HealTrack()
        track.cancelRevive()
        track.halted = true
        healState[name] = track
    }

    private func clearHaltWithMode(name: String, headless: Bool) {
        var track = healState[name] ?? HealTrack()
        track.markRunning(mode: headless, now: now())
        healState[name] = track
        expectedStops.removeValue(forKey: name)
    }

    // MARK: switchMode

    private struct SwitchPreSnapshot {
        let tier: ControlTier
        let quickSwitch: Bool
        let maaend: Bool
        let avdExists: Bool
        let emulatorExists: Bool
        let qemu: QemuProcessInfo?
        let serial: String?
    }

    private func isAVDRunning(_ name: String) async -> Bool {
        let scan = await scanProcesses()
        if scan.running[name] != nil { return true }
        let serials = await serialsByAVD()
        return serials[name] != nil
    }

    private func switchModeWith(
        avd: String,
        targetHeadless: Bool,
        pre: SwitchPreSnapshot
    ) async throws {
        if !pre.quickSwitch { throw EmulatorFleetError.quickSwitchDisabled }
        if let reason = startBlockReason(tier: pre.tier, name: avd, maaendPresent: pre.maaend) {
            throw EmulatorFleetError.fromBlockReason(reason) ?? .maaendMutex
        }
        if !pre.avdExists { throw EmulatorFleetError.noSuchAVD }
        if !pre.emulatorExists { throw EmulatorFleetError.emulatorBinaryMissing }
        if pre.qemu == nil && pre.serial == nil { throw EmulatorFleetError.notRunning }
        if let qemu = pre.qemu, qemu.headless == targetHeadless {
            throw EmulatorFleetError.alreadyInMode
        }
        guard let serial = pre.serial else { throw EmulatorFleetError.notReady }

        markExpectedStop(name: avd)
        guard await runAdb(
            ["-s", serial, "emu", "kill"],
            timeout: policy.emuKillTimeout
        ) != nil else {
            clearExpectedStop(name: avd)
            throw EmulatorFleetError.adbFailed
        }

        let deadline = now().addingTimeInterval(policy.switchStopTimeout)
        var exited = false
        while true {
            if !(await isAVDRunning(avd)) {
                exited = true
                break
            }
            if now() >= deadline { break }
            do {
                try await sleeper(policy.switchStopPoll)
            } catch {
                setHalt(name: avd)
                throw EmulatorFleetError.stopTimeout
            }
        }
        if !exited {
            setHalt(name: avd)
            throw EmulatorFleetError.stopTimeout
        }
        if policy.switchPostExitSettle > 0 {
            do {
                try await sleeper(policy.switchPostExitSettle)
            } catch {
                setHalt(name: avd)
                throw EmulatorFleetError.stopTimeout
            }
        }

        // Re-check the start gate (MaaEnd may have appeared during shutdown).
        let freshSettings = settingsProvider()
        let freshScan = await scanProcesses()
        if let reason = startBlockReason(
            tier: ControlTier(freshSettings.emulatorControlTier),
            name: avd,
            maaendPresent: freshScan.maaendPresent
        ) {
            setHalt(name: avd)
            throw EmulatorFleetError.fromBlockReason(reason) ?? .maaendMutex
        }

        do {
            _ = try await spawnEmulator(avd: avd, headless: targetHeadless)
            clearHaltWithMode(name: avd, headless: targetHeadless)
        } catch {
            setHalt(name: avd)
            throw error
        }
    }
}

// MARK: - Heal tracking

struct HealTrack: Equatable {
    /// First poll that saw this AVD running (uptime anchor).
    var runningSince: Date?
    /// Crash-loop halt; cleared only by a manual start.
    var halted = false
    /// Consecutive failed adb-shell probes (stuck detection).
    var stuckFails: UInt8 = 0
    /// Stuck incident already fired for this episode (re-armed by success).
    var stuckFired = false
    /// Last observed or requested display mode (`true` = headless).
    var lastHeadless: Bool?
    var revision: UInt64 = 0
    var pendingRevive = false

    mutating func cancelRevive() {
        revision &+= 1
        pendingRevive = false
    }

    mutating func markRunning(mode: Bool?, now: Date) {
        cancelRevive()
        runningSince = now
        halted = false
        stuckFails = 0
        stuckFired = false
        if let mode {
            lastHeadless = mode
        }
    }

    func canRevive(revision: UInt64) -> Bool {
        self.revision == revision && pendingRevive && !halted
    }
}

struct ReviveProbe {
    let tier: ControlTier
    let maaend: Bool
    let running: Bool
    let defaultHeadless: Bool
}
