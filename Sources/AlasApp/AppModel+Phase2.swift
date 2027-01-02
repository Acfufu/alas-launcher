import AppKit
import Foundation
import ServiceManagement
import UserNotifications
import AlasCore

// MARK: - Thread-safe helpers shared with AlasCore actors

/// Thread-safe box carrying the live `AppSettings` value into the
/// `@Sendable` settings providers of `EmulatorFleet` / `LogRetentionService`.
/// Kept in sync by `AppModel.updateSettings` so actor reads never hit disk or
/// touch the main actor.
final class LiveSettingsBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: AppSettings

    init(_ initial: AppSettings) {
        self.value = initial
    }

    func get() -> AppSettings {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set(_ newValue: AppSettings) {
        lock.lock()
        self.value = newValue
        lock.unlock()
    }
}

/// Forwards OnePush relay requests to the *current* `BridgeClient` (the hub is
/// constructed once at launch, before any engine session exists).
final class RelayRouter: OnePushRelaySending, @unchecked Sendable {
    private let lock = NSLock()
    private var client: BridgeClient?
    private var locale: Locale

    init(locale: Locale = .current) {
        self.locale = locale
    }

    func update(_ client: BridgeClient?) {
        lock.lock()
        self.client = client
        lock.unlock()
    }

    func updateLocale(_ locale: Locale) {
        lock.lock()
        self.locale = locale
        lock.unlock()
    }

    private func current() -> BridgeClient? {
        lock.lock()
        defer { lock.unlock() }
        return client
    }

    private func currentLocale() -> Locale {
        lock.lock()
        defer { lock.unlock() }
        return locale
    }

    func sendRelay(_ request: NotifyRequest) async throws -> NotifyResponse {
        guard let client = current() else {
            throw BridgeClientError.offline(
                String(localized: LocalizedStringResource("Bridge is offline", locale: currentLocale()))
            )
        }
        return try await client.sendRelay(request)
    }
}

// MARK: - AppModel Phase 2 integration (P2-1 .. P2-5)

@MainActor
extension AppModel {
    // MARK: Lifecycle

    /// Starts the emulator monitor, log-retention scheduler, notification hub
    /// feed and refreshes local integration state. Idempotent.
    func startPhase2Services() {
        guard !phase2Started else { return }
        phase2Started = true
        settingsBox.set(settings)
        refreshMCPConfig()
        refreshLoginItemStatus()
        startEmulatorMonitoring()
        Task { [weak self] in
            guard let self else { return }
            await self.startShellControlServer()
            await self.syncSelfHealWithTier()
            await self.logRetention.start()
            await self.refreshNotificationAuthorization(requestIfNeeded: self.settings.notifyEnabled)
            await self.refreshFleet()
        }
    }

    /// Called from `shutdown()` (engine stop / quit) to cancel background loops.
    func stopPhase2Services() {
        fleetStateTask?.cancel()
        fleetStateTask = nil
        fleetEventTask?.cancel()
        fleetEventTask = nil
        fleetRefreshTask?.cancel()
        fleetRefreshTask = nil
        screenCaptureTask?.cancel()
        screenCaptureTask = nil
        for task in recoveryTasks.values {
            task.cancel()
        }
        recoveryTasks.removeAll()
        phase2Started = false
        Task { [weak self] in
            await self?.shellControlServer.stop()
            await self?.emulatorFleet.stopSelfHeal()
            await self?.logRetention.stop()
            await self?.screenCapture.stop()
        }
    }

    private func startShellControlServer() async {
        let fleet = self.emulatorFleet
        let capture = self.screenCapture
        let syncSnapshot: @Sendable (FleetSnapshot) async -> Void = { @MainActor [weak self] snapshot in
            guard let self else { return }
            self.fleetSnapshot = snapshot
            await self.reconcileScreenPreview(with: snapshot)
        }
        do {
            _ = try await shellControlServer.start { request in
                await ShellControlDispatcher.handle(
                    request,
                    fleet: fleet,
                    onBeforeMutate: { avd in
                        await capture.invalidate(avd: avd)
                    },
                    onAfterMutate: syncSnapshot
                )
            }
        } catch {
            ShellLog.shared.warning(.lifecycle, "shell control server failed to start", fields: [
                "error": Self.describe(error),
            ])
        }
    }

    private func startEmulatorMonitoring() {
        fleetStateTask?.cancel()
        fleetStateTask = Task { [weak self] in
            guard let self else { return }
            let stream = await self.emulatorFleet.stateUpdates()
            for await snapshot in stream {
                if Task.isCancelled { break }
                self.fleetSnapshot = snapshot
                await self.reconcileScreenPreview(with: snapshot)
            }
        }
        screenCaptureTask?.cancel()
        screenCaptureTask = Task { [weak self] in
            guard let self else { return }
            let stream = await self.screenCapture.stateUpdates()
            for await state in stream {
                if Task.isCancelled { break }
                self.screenCaptureState = state
            }
        }
        fleetEventTask?.cancel()
        fleetEventTask = Task { [weak self] in
            guard let self else { return }
            let stream = await self.emulatorFleet.eventUpdates()
            for await event in stream {
                if Task.isCancelled { break }
                await self.handleFleetEvent(event)
            }
        }
        fleetRefreshTask?.cancel()
        fleetRefreshTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { break }
                await self.refreshFleet()
                await self.evaluateIdleRestart()
                do {
                    try await Task.sleep(for: .seconds(15))
                } catch {
                    break
                }
            }
        }
    }

    // MARK: P2-1 Emulators

    /// Refresh the fleet snapshot (read-only `ps` scan + adb probes, actor-side
    /// so the main thread never blocks).
    func refreshFleet() async {
        let snapshot = await emulatorFleet.refresh()
        fleetSnapshot = snapshot
        await reconcileScreenPreview(with: snapshot)
    }

    /// Keep the 15s emulator monitor running on EVERY tier so passive
    /// `died`/`stuck` detection and notifications always work; auto-revive
    /// itself remains strictly gated by `tier == .selfheal` inside
    /// `EmulatorFleet`. `selfHealActive` reflects whether auto-revive is on.
    func syncSelfHealWithTier() async {
        await emulatorFleet.startSelfHeal()
        selfHealActive = ControlTier(settings.emulatorControlTier) == .selfheal
    }

    func startEmulator(avd: String, headless: Bool) async {
        guard fleetActionInFlight == nil else { return }
        fleetActionInFlight = avd
        fleetActionError = nil
        defer { fleetActionInFlight = nil }
        do {
            _ = try await emulatorFleet.start(avd: avd, headless: headless)
        } catch {
            fleetActionError = String(localized: LocalizedStringResource("Start \(avd) failed: \(Self.describe(error))",
                locale: appLocale
            ))
        }
        await refreshFleet()
    }

    func stopEmulator(avd: String) async {
        guard fleetActionInFlight == nil else { return }
        fleetActionInFlight = avd
        fleetActionError = nil
        defer { fleetActionInFlight = nil }
        do {
            try await emulatorFleet.stop(avd: avd)
            await screenCapture.invalidate(avd: avd)
        } catch {
            fleetActionError = String(localized: LocalizedStringResource("Stop \(avd) failed: \(Self.describe(error))",
                locale: appLocale
            ))
        }
        await refreshFleet()
    }

    func switchEmulatorMode(avd: String, to targetHeadless: Bool) async {
        guard fleetActionInFlight == nil else { return }
        fleetActionInFlight = avd
        fleetActionError = nil
        defer { fleetActionInFlight = nil }
        // The AVD stops and relaunches during a switch; the preview would only
        // show stale frames in between, so clear it upfront.
        await screenCapture.invalidate(avd: avd)
        do {
            try await emulatorFleet.switchMode(avd: avd, to: targetHeadless)
        } catch {
            fleetActionError = targetHeadless
                ? String(localized: LocalizedStringResource("Switch \(avd) to headless failed: \(Self.describe(error))",
                    locale: appLocale
                ))
                : String(localized: LocalizedStringResource("Switch \(avd) to windowed failed: \(Self.describe(error))",
                    locale: appLocale
                ))
        }
        await refreshFleet()
    }

    /// Gracefully stop and relaunch an AVD under Alas ownership (used for
    /// one-click takeover of externally-started emulators or manual restart).
    func restartEmulator(avd: String, headless: Bool? = nil) async {
        guard fleetActionInFlight == nil else { return }
        fleetActionInFlight = avd
        fleetActionError = nil
        defer { fleetActionInFlight = nil }
        await screenCapture.invalidate(avd: avd)
        do {
            _ = try await emulatorFleet.restart(avd: avd, headless: headless)
        } catch {
            fleetActionError = String(localized: LocalizedStringResource("Restart \(avd) failed: \(Self.describe(error))",
                locale: appLocale
            ))
        }
        await refreshFleet()
    }

    private func handleFleetEvent(_ event: EmuEvent) async {
        lastFleetEvent = event
        switch event.incident {
        case .died:
            await screenCapture.invalidate(avd: event.avd)
            postIslandEvent(
                title: String(localized: LocalizedStringResource("Emulator died: \(event.avd)", locale: appLocale)),
                subtitle: String(localized: LocalizedStringResource("Check Log Terminal", locale: appLocale)),
                tone: .destructive,
                symbol: "exclamationmark.triangle.fill",
                kind: .error,
                dedupeKey: "emu-died:\(event.avd)",
                opensLogs: true
            )
        case .crashHalt:
            await screenCapture.invalidate(avd: event.avd)
            postIslandEvent(
                title: String(localized: LocalizedStringResource("Emulator halted: \(event.avd)", locale: appLocale)),
                subtitle: String(localized: LocalizedStringResource("Check Log Terminal", locale: appLocale)),
                tone: .destructive,
                symbol: "xmark.octagon.fill",
                kind: .error,
                dedupeKey: "emu-crashHalt:\(event.avd)",
                opensLogs: true
            )
        case .idleRestarted:
            await screenCapture.invalidate(avd: event.avd)
            postIslandEvent(
                title: String(localized: LocalizedStringResource("Emulator idle restarted: \(event.avd)", locale: appLocale)),
                subtitle: String(localized: LocalizedStringResource("Quiet-window memory reclaim", locale: appLocale)),
                tone: .info,
                symbol: "arrow.clockwise.circle.fill",
                kind: .lifecycle,
                dedupeKey: "emu-idleRestarted:\(event.avd)",
                opensLogs: false
            )
        case .crashRevived:
            schedulePostReviveRecovery(for: event.avd)
            postIslandEvent(
                title: String(localized: LocalizedStringResource("Emulator revived: \(event.avd)", locale: appLocale)),
                subtitle: String(localized: LocalizedStringResource("Automatic recovery triggered", locale: appLocale)),
                tone: .info,
                symbol: "arrow.triangle.2.circlepath.circle.fill",
                kind: .lifecycle,
                dedupeKey: "emu-crashRevived:\(event.avd)",
                opensLogs: false
            )
        case .stuck:
            break
        }
        let fields = ["avd": event.avd, "incident": event.incident.rawValue]
        switch NotificationTemplates.level(for: event.incident) {
        case .info:
            ShellLog.shared.info(.lifecycle, "emulator event", fields: fields)
        case .warning:
            ShellLog.shared.warning(.lifecycle, "emulator event", fields: fields)
        case .error:
            ShellLog.shared.error(.lifecycle, "emulator event", fields: fields)
        }
        let intents = await notificationHub.handleEmulatorEvent(event, settings: settings)
        if !intents.isEmpty {
            await relayIfEnabled(intents)
        }
    }

    /// After `EmulatorFleet` revives a crashed AVD under `.selfheal`, wait for
    /// Android `sys.boot_completed=1`, then auto-restart any ALAS main-loop
    /// instance that just exited with an error while bound to that AVD.
    private func schedulePostReviveRecovery(for avd: String) {
        recoveryTasks[avd]?.cancel()
        recoveryTasks[avd] = Task { [weak self] in
            guard let self else { return }
            defer { self.recoveryTasks.removeValue(forKey: avd) }
            let booted = await self.emulatorFleet.waitForBootCompleted(avd: avd, timeout: 60, pollInterval: 1.0)
            if Task.isCancelled { return }
            guard booted else {
                ShellLog.shared.warning(.lifecycle, "post-revive scheduler recovery skipped: boot timeout", fields: [
                    "avd": avd,
                ])
                return
            }
            await self.refreshFleet()
            await self.refreshInstances()
            if Task.isCancelled { return }
            guard let client = self.client else { return }

            let avdSerial = self.fleetSnapshot?.avds.first(where: { $0.name == avd })?.serial
            var instanceSerials: [String: String] = [:]
            for instance in self.instances where !instance.alive && instance.state == 3 {
                if let response = try? await client.getConfig(instance: instance.name),
                   let serial = response.config["Alas"]?["Emulator"]?["Serial"]?.stringValue {
                    instanceSerials[instance.name] = serial
                }
            }
            let tier = ControlTier(self.settings.emulatorControlTier)
            let targets = self.schedulerRecoveryTracker.instancesToRestart(
                revivedAVD: avd,
                avdSerial: avdSerial,
                instances: self.instances,
                instanceSerials: instanceSerials,
                tier: tier,
                now: Date()
            )
            guard !targets.isEmpty else { return }
            for name in targets {
                if Task.isCancelled { break }
                do {
                    _ = try await client.startInstance(name: name, function: "scheduler")
                    ShellLog.shared.info(.lifecycle, "scheduler auto-restarted after emulator revive", fields: [
                        "avd": avd,
                        "instance": name,
                    ])
                } catch {
                    ShellLog.shared.warning(.lifecycle, "scheduler auto-restart failed", fields: [
                        "avd": avd,
                        "instance": name,
                        "error": Self.describe(error),
                    ])
                }
            }
            await self.refreshAll()
        }
    }

    /// Idle-restart guardian driven by the always-active 15s refresh loop
    /// (the self-heal poller is dormant below `selfheal`). Every tick feeds
    /// the fleet's activity accumulator (task running or tool executing); the
    /// tier threshold is evaluated in `idleRestartCandidates()`. Acts only
    /// when the tier is enabled, the control tier permits manual control, no
    /// instance runs a tool, and the scheduler is quiet (nothing running or
    /// due, nearest waiting task at least `scheduleHeadroom` away) for
    /// `requiredQuietTicks` consecutive ticks (~30s). A failed attempt blocks
    /// that AVD until the next quiet window.
    func evaluateIdleRestart() async {
        let tier = ControlTier(settings.emulatorControlTier)
        guard settings.emulatorIdleRestartMode.isEnabled, tier.allowsManualControl else {
            idleQuietStreak = 0
            idleRestartBlockedAVDs.removeAll()
            return
        }
        let toolRunning = instances.contains { instance in
            instance.alive && !Self.isMainLoopFunction(instance.runningFunc, mod: instance.mod)
        }
        await emulatorFleet.recordIdleActivity(active: toolRunning || scheduler?.current != nil)
        let quiet = !toolRunning && EmulatorIdlePolicy.isScheduleQuiet(scheduler: scheduler, now: Date())
        guard quiet else {
            idleQuietStreak = 0
            idleRestartBlockedAVDs.removeAll()
            return
        }
        idleQuietStreak += 1
        guard idleQuietStreak >= EmulatorIdlePolicy.requiredQuietTicks else { return }
        let candidates = await emulatorFleet.idleRestartCandidates(includeExternal: true)
        guard !candidates.isEmpty else { return }
        idleQuietStreak = 0
        for avd in candidates where !idleRestartBlockedAVDs.contains(avd) {
            await screenCapture.invalidate(avd: avd)
            do {
                try await emulatorFleet.idleRestart(avd: avd)
            } catch {
                idleRestartBlockedAVDs.insert(avd)
                ShellLog.shared.warning(.lifecycle, "idle auto-restart failed", fields: [
                    "avd": avd,
                    "error": Self.describe(error),
                ])
            }
        }
    }

    // MARK: P2 Screen preview

    /// Toggles the inline live preview for one AVD card. Clicking another card
    /// switches the preview; the fleet permit is never touched.
    func toggleScreenPreview(for avd: AvdStatus) async {
        if screenCaptureState.avd == avd.name {
            await screenCapture.stop()
        } else if avd.running {
            await screenCapture.start(avd: avd.name, serial: avd.serial)
        }
    }

    /// Stops and clears the preview (leaving the Emulators page, hiding or
    /// minimizing the window, shutdown).
    func stopScreenPreview() {
        guard screenCaptureState.isActive else { return }
        Task { await screenCapture.stop() }
    }

    /// Keeps the preview honest against fleet snapshots: clears it when the
    /// AVD stopped, restarts on a serial change, waits while serial unknown.
    private func reconcileScreenPreview(with snapshot: FleetSnapshot) async {
        guard let active = screenCaptureState.avd else { return }
        let avd = snapshot.avds.first { $0.name == active }
        await screenCapture.reconcile(
            avd: active,
            running: avd?.running ?? false,
            serial: avd?.serial
        )
    }

    // MARK: P2-2 Log retention

    func cleanLogsNow() async {
        guard !logRetentionBusy else { return }
        logRetentionBusy = true
        logRetentionError = nil
        defer { logRetentionBusy = false }
        let plan = await logRetention.plan()
        let report = await logRetention.cleanNow()
        logRetentionLastReport = report
        logRetentionLastPreservedCount = max(0, plan.scannedEntries.count - report.deletedCount)
        if !report.failedPaths.isEmpty {
            logRetentionError = String(localized: LocalizedStringResource("\(report.failedPaths.count) item(s) could not be deleted",
                locale: appLocale
            ))
        }
    }

    func syncLogRetentionBudgets() {
        let days = settings.logRetentionDays
        let gb = settings.logSizeLimitGB
        Task { [weak self] in
            await self?.logRetention.updateBudgets(days: days, sizeLimitGB: gb)
        }
    }

    /// Human-readable byte formatter shared by the retention UI.
    static func formatBytes(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(min(bytes, UInt64(Int64.max))), countStyle: .file)
    }

    // MARK: P2-3 Notifications

    func observeSchedulerForNotifications(_ snapshot: SchedulerSnapshot) async {
        let observation = SchedulerObservation(
            alive: snapshot.alive,
            lifecycleState: snapshot.state,
            backendRunning: isBridgeRunning,
            gatesOK: true,
            instanceName: snapshot.name
        )
        let deathIntents = await notificationHub.observeScheduler(observation, settings: settings)
        var states: [NotificationTaskState] = []
        if let current = snapshot.current {
            states.append(NotificationTaskState(name: current.command, command: current.command, nextRun: current.nextRun))
        }
        for task in snapshot.pending + snapshot.waiting {
            states.append(NotificationTaskState(name: task.command, command: task.command, nextRun: task.nextRun))
        }
        let taskIntents = await notificationHub.observeTasks(states, settings: settings)
        let intents = deathIntents + taskIntents
        if !intents.isEmpty {
            await relayIfEnabled(intents)
        }
    }

    func observeStatusEventForNotifications(state: Int, alive: Bool, instanceName: String) async {
        let observation = SchedulerObservation(
            alive: alive,
            lifecycleState: state,
            backendRunning: true,
            gatesOK: true,
            instanceName: instanceName
        )
        let intents = await notificationHub.observeScheduler(observation, settings: settings)
        if !intents.isEmpty {
            await relayIfEnabled(intents)
        }
    }

    func refreshNotificationAuthorization(requestIfNeeded: Bool) async {
        let status: UNAuthorizationStatus
        if requestIfNeeded {
            status = await notificationPresenter.ensureAuthorization()
        } else {
            status = await notificationPresenter.refreshAuthorizationStatus()
        }
        notificationAuthorization = SystemNotificationPresenter.label(for: status, locale: appLocale)
    }

    /// Relay intents through the bridge using the instance's
    /// `Alas.Error.OnePushConfig`. An empty/unconfigured provider yields an
    /// honest skipped outcome (never an error) from `NotificationHub.relay`.
    func relayIfEnabled(_ intents: [NotificationIntent]) async {
        guard settings.notifyEnabled, settings.notifyOnepush, !intents.isEmpty else { return }
        let configText = await fetchOnePushConfigText()
        let deliveries = await notificationHub.relay(
            intents: intents,
            settings: settings,
            onepushConfigText: configText,
            instance: selectedInstance
        )
        if !deliveries.isEmpty {
            lastRelayDeliveries = deliveries
        }
        for delivery in deliveries {
            if case .failed(let reason) = delivery.outcome {
                ShellLog.shared.warning(.notify, "onepush relay failed", fields: [
                    "instance": delivery.payload.instance ?? selectedInstance,
                    "reason": reason
                ])
            }
        }
    }

    func fetchOnePushConfigText() async -> String? {
        if let configResponse,
           let text = Self.onePushConfigText(from: configResponse.config) {
            return text
        }
        guard let client else { return nil }
        if let response = try? await client.getConfig(instance: selectedInstance) {
            return Self.onePushConfigText(from: response.config)
        }
        return nil
    }

    static func onePushConfigText(from config: [String: JSONValue]) -> String? {
        config["Alas"]?["Error"]?["OnePushConfig"]?.stringValue
    }

    // MARK: P2-4 Instances

    func createInstance(name: String) async -> String? {
        guard let client else { return String(localized: LocalizedStringResource("Bridge is offline", locale: appLocale)) }
        let trimmed = InstanceNameValidator.normalized(name)
        if let issue = InstanceNameValidator.issue(in: trimmed) { return localizedInstanceNameIssue(issue, locale: appLocale) }
        instancesBusy = true
        defer { instancesBusy = false }
        do {
            _ = try await client.createInstance(name: trimmed)
            await refreshInstances()
            instancesActionMessage = String(localized: LocalizedStringResource("Created instance \(trimmed)", locale: appLocale))
            return nil
        } catch {
            return Self.describe(error)
        }
    }

    func renameInstance(_ name: String, to newName: String) async -> String? {
        guard let client else { return String(localized: LocalizedStringResource("Bridge is offline", locale: appLocale)) }
        if InstanceNameValidator.isProtected(name) {
            return String(localized: LocalizedStringResource("template is read-only", locale: appLocale))
        }
        let trimmed = InstanceNameValidator.normalized(newName)
        if let issue = InstanceNameValidator.issue(in: trimmed) { return localizedInstanceNameIssue(issue, locale: appLocale) }
        instancesBusy = true
        defer { instancesBusy = false }
        do {
            _ = try await client.renameInstance(name: name, to: trimmed)
            if selectedInstance == name { selectedInstance = trimmed }
            await refreshInstances()
            await refreshScheduler()
            instancesActionMessage = String(localized: LocalizedStringResource("Renamed \(name) to \(trimmed)", locale: appLocale))
            return nil
        } catch {
            return Self.describe(error)
        }
    }

    func deleteInstance(_ name: String) async -> String? {
        guard let client else { return String(localized: LocalizedStringResource("Bridge is offline", locale: appLocale)) }
        if InstanceNameValidator.isProtected(name) {
            return String(localized: LocalizedStringResource("template is read-only", locale: appLocale))
        }
        instancesBusy = true
        defer { instancesBusy = false }
        do {
            _ = try await client.deleteInstance(name: name)
            if selectedInstance == name {
                selectedInstance = instances.contains(where: { $0.name == "alas" }) ? "alas" : ""
            }
            await refreshInstances()
            await refreshScheduler()
            instancesActionMessage = String(localized: LocalizedStringResource("Deleted instance \(name)", locale: appLocale))
            return nil
        } catch {
            return Self.describe(error)
        }
    }

    /// Fetch + save one instance's config as JSON via `NSSavePanel`.
    func exportInstance(_ name: String) async -> String {
        guard let client else { return String(localized: LocalizedStringResource("Bridge is offline", locale: appLocale)) }
        do {
            let json = try await client.exportInstance(name: name)
            let panel = NSSavePanel()
            panel.title = String(localized: LocalizedStringResource("Export instance \(name)", locale: appLocale))
            panel.nameFieldStringValue = "\(name).json"
            panel.canCreateDirectories = true
            panel.isExtensionHidden = false
            let response = panel.runModal()
            guard response == .OK, let url = panel.url else {
                return String(localized: LocalizedStringResource("Export cancelled", locale: appLocale))
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(JSONValue.object(json))
            try data.write(to: url, options: .atomic)
            return String(localized: LocalizedStringResource("Exported \(name) to \(url.path)", locale: appLocale))
        } catch {
            return String(localized: LocalizedStringResource("Export failed: \(Self.describe(error))", locale: appLocale))
        }
    }

    func importInstance(
        name: String,
        config: [String: JSONValue],
        overwrite: Bool,
        clearSerial: Bool
    ) async -> String? {
        guard let client else { return String(localized: LocalizedStringResource("Bridge is offline", locale: appLocale)) }
        let trimmed = InstanceNameValidator.normalized(name)
        if let issue = InstanceNameValidator.issue(in: trimmed) { return localizedInstanceNameIssue(issue, locale: appLocale) }
        instancesBusy = true
        defer { instancesBusy = false }
        do {
            let response = try await client.importInstance(
                name: trimmed,
                config: config,
                overwrite: overwrite,
                clearSerial: clearSerial
            )
            await refreshInstances()
            var notes: [String] = []
            if response.overwritten {
                notes.append(String(localized: LocalizedStringResource("existing config overwritten", locale: appLocale)))
            }
            if clearSerial {
                notes.append(String(localized: LocalizedStringResource("emulator serial cleared", locale: appLocale)))
            }
            instancesActionMessage = notes.isEmpty
                ? String(localized: LocalizedStringResource("Imported \(trimmed)", locale: appLocale))
                : String(localized: LocalizedStringResource("Imported \(trimmed) (\(notes.joined(separator: ", ")))",
                    locale: appLocale
                ))
            return nil
        } catch {
            return Self.describe(error)
        }
    }

    // MARK: P2-5 MCP / login item / shortcuts

    var bundledMCPServerPath: String? {
        paths.existingMCPServerFile?.path
    }

    func refreshMCPConfig() {
        let serverPath = bundledMCPServerPath ?? String(localized: LocalizedStringResource("<Resources/mcp/mcp_server.py missing from bundle>",
            locale: appLocale
        ))
        mcpConfigText = MCPClientConfig.configurationJSON(
            serverPath: serverPath,
            runtimeJSONPath: paths.runtimeFile.path
        )
    }

    func copyMCPConfigToPasteboard() {
        refreshMCPConfig()
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(mcpConfigText, forType: .string)
        mcpConfigCopied = true
        let token = UUID()
        mcpCopyResetToken = token
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard let self, self.mcpCopyResetToken == token else { return }
            self.mcpConfigCopied = false
        }
    }

    func refreshLoginItemStatus() {
        loginItemStatus = Self.describeLoginItemStatus(SMAppService.mainApp.status, locale: appLocale)
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        let service = SMAppService.mainApp
        loginItemError = nil
        do {
            if enabled {
                if service.status != .enabled {
                    try service.register()
                }
            } else {
                if service.status == .enabled || service.status == .requiresApproval {
                    try service.unregister()
                }
            }
            updateSettings { $0.launchAtLogin = enabled }
        } catch {
            loginItemError = Self.describe(error)
        }
        refreshLoginItemStatus()
    }

    static func describeLoginItemStatus(_ status: SMAppService.Status, locale: Locale) -> String {
        switch status {
        case .notRegistered: return String(localized: LocalizedStringResource("Not registered", locale: locale))
        case .enabled: return String(localized: LocalizedStringResource("Enabled", locale: locale))
        case .requiresApproval:
            return String(localized: LocalizedStringResource("Requires approval in System Settings → General → Login Items",
                locale: locale
            ))
        case .notFound: return String(localized: LocalizedStringResource("Not found", locale: locale))
        @unknown default: return String(localized: LocalizedStringResource("Unknown", locale: locale))
        }
    }

    func clearCurrentLogView() {
        switch terminalLogSource {
        case .alas:
            logStore.clear()
        case .shell:
            shellLogStore.clear()
        }
        logClearRequestToken &+= 1
    }

    func manualRefresh() async {
        await refreshAll()
        await refreshFleet()
        refreshLoginItemStatus()
        refreshLocalUpdateInfo()
    }

    func navigate(to target: NotificationViewTarget) {
        if selectedSection == .emulators, target != .emulators {
            stopScreenPreview()
        }
        switch target {
        case .overview:
            selectedSection = .overview
        case .emulators:
            selectedSection = .emulators
        }
        AppDelegateBridge.showMainWindow()
    }

    /// `⌘Q` confirmation + safe shutdown: asks before stopping a running
    /// engine/bridge, then lets `AppDelegate.applicationShouldTerminate` stop
    /// the bridge cleanly through `BridgeSupervisor`.
    func confirmAndQuit() {
        let active = isBridgeRunning || phase.isBusy || instances.contains { $0.alive }
        if active {
            let alert = NSAlert()
            alert.messageText = String(localized: LocalizedStringResource("Quit Alas?", locale: appLocale))
            alert.informativeText = String(localized: LocalizedStringResource("The engine and bridge will be stopped cleanly before quitting.",
                locale: appLocale
            ))
            alert.alertStyle = .warning
            alert.addButton(withTitle: String(localized: LocalizedStringResource("Quit", locale: appLocale)))
            alert.addButton(withTitle: String(localized: LocalizedStringResource("Cancel", locale: appLocale)))
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        NSApp.terminate(nil)
    }

    // MARK: Settings change fan-out

    /// Applies live setting changes to Phase 2 services (called by
    /// `AppModel.updateSettings` after persisting).
    func handlePhase2SettingsChanged(previous: AppSettings, updated: AppSettings) {
        if updated.emulatorControlTier != previous.emulatorControlTier {
            Task { [weak self] in
                await self?.syncSelfHealWithTier()
                await self?.refreshFleet()
            }
        }
        if updated.emulatorDefaultHeadless != previous.emulatorDefaultHeadless
            || updated.emulatorQuickSwitch != previous.emulatorQuickSwitch {
            Task { [weak self] in await self?.refreshFleet() }
        }
        if updated.logRetentionDays != previous.logRetentionDays
            || updated.logSizeLimitGB != previous.logSizeLimitGB {
            Task { [weak self] in
                await self?.logRetention.updateBudgets(
                    days: updated.logRetentionDays,
                    sizeLimitGB: updated.logSizeLimitGB
                )
            }
        }
        if updated.notifyEnabled != previous.notifyEnabled {
            let ask = updated.notifyEnabled
            Task { [weak self] in await self?.refreshNotificationAuthorization(requestIfNeeded: ask) }
        }
    }
}
