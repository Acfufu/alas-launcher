import AppKit
import Foundation
import Observation
import UniformTypeIdentifiers
import AlasCore

// MARK: - Pipeline errors

enum PipelineError: Error, LocalizedError {
    case missingResources(String)
    case offline(Locale)
    case syncFailed(SyncResult, Locale)

    var errorDescription: String? {
        switch self {
        case .missingResources(let message):
            return message
        case .offline(let locale):
            return String(localized: LocalizedStringResource("Bridge is offline", locale: locale))
        case .syncFailed(let result, let locale):
            let base = result.message.isEmpty
                ? String(localized: LocalizedStringResource("Upstream sync failed", locale: locale))
                : result.message
            if let patch = result.failedPatch, !base.contains(patch) {
                return String(localized: LocalizedStringResource("\(base) (patch \(patch))", locale: locale))
            }
            return base
        }
    }
}

enum EnginePhase: Equatable {
    case idle
    case preparing(String)
    case syncingEnvironment(String)
    case syncingUpstream(String)
    case projectingRuntime
    case startingBridge
    case ready
    case failed(String)

    var isBusy: Bool {
        switch self {
        case .idle, .ready, .failed: return false
        default: return true
        }
    }

    var isReady: Bool {
        if case .ready = self { return true }
        return false
    }

    var isFailed: Bool {
        if case .failed = self { return true }
        return false
    }

    @MainActor
    var message: String {
        localizedMessage(locale: AppModel.shared.appLocale)
    }

    func localizedMessage(locale: Locale) -> String {
        switch self {
        case .idle: return String(localized: LocalizedStringResource("Engine stopped", locale: locale))
        case .preparing(let text), .syncingEnvironment(let text), .syncingUpstream(let text):
            return text
        case .projectingRuntime: return String(localized: LocalizedStringResource("Building runtime projection", locale: locale))
        case .startingBridge: return String(localized: LocalizedStringResource("Starting bridge", locale: locale))
        case .ready: return String(localized: LocalizedStringResource("Engine ready", locale: locale))
        case .failed(let text): return text
        }
    }
}

// MARK: - SSE payloads (snake_case wire format)

private struct BridgeStatusEvent: Decodable {
    let instance: String?
    let state: Int?
    let alive: Bool?
    let runningFunc: String?
    let pid: Int?
    let mod: String?

    private enum CodingKeys: String, CodingKey {
        case instance, state, alive, pid, mod
        case runningFunc = "running_func"
    }
}

private struct BridgeSchedulerTask: Decodable {
    let command: String
    let nextRun: String?

    private enum CodingKeys: String, CodingKey {
        case command
        case nextRun = "next_run"
    }
}

private struct BridgeSchedulerEvent: Decodable {
    let instance: String?
    let current: BridgeSchedulerTask?
    let pending: [BridgeSchedulerTask]?
    let waiting: [BridgeSchedulerTask]?
}

private struct BridgeLogEvent: Decodable {
    let instance: String?
    let seq: Int?
    let ansi: String?
    let level: String?
    let errorDir: String?
    let ts: String?

    private enum CodingKeys: String, CodingKey {
        case instance, seq, ansi, level, ts
        case errorDir = "error_dir"
    }
}

private struct SettingsFingerprint: Equatable {
    let port: Int
    let ocrBackend: OCRBackend
    let uvPath: String

    init(_ settings: AppSettings) {
        self.port = settings.port
        self.ocrBackend = settings.ocrBackend
        self.uvPath = settings.uvPath ?? ""
    }
}

// MARK: - AppModel

@MainActor
@Observable
final class AppModel {
    static let shared = AppModel()

    // Services
    @ObservationIgnored let paths: AppPaths
    @ObservationIgnored let settingsStore: AppSettingsStore
    @ObservationIgnored let uvManager: UvManager
    @ObservationIgnored let projector: RuntimeProjector
    @ObservationIgnored let supervisor: BridgeSupervisor
    @ObservationIgnored let stateStore: SyncStateStore
    @ObservationIgnored let logStore = LogStore()
    @ObservationIgnored let shellLogStore = LogStore()
    @ObservationIgnored let lastFailureStore: LastFailureStore
    @ObservationIgnored private var shellLogSinkID: UUID?
    @ObservationIgnored private var recordedOfflineFailure = false
    let activationPolicy = ActivationPolicyController()
    let napGuard = AppNapGuard()

    // Settings
    var settings: AppSettings
    var settingsRequireRestart = false

    // Engine lifecycle
    var phase: EnginePhase = .idle
    var runtimeInfo: RuntimeInfo?
    var bridgeStatus = BridgeStatus(state: .stopped)
    var connectionState: BridgeConnectionState
    var health: HealthResponse?
    var instances: [InstanceSummary] = []
    var selectedInstance: String = "alas"
    var scheduler: SchedulerSnapshot?
    var schedulerError: String?
    var bannerError: String?
    var lastActionError: String?
    var schedulerActionBusy = false
    var toolActionInFlight: String?
    var toolActionError: String?
    var isDuplicateInstance = false
    var isBootstrapped = false

    // Dynamic settings
    var schema: SchemaResponse?
    var schemaError: String?
    var schemaIsLoading = false
    var configResponse: InstanceConfigResponse?
    var configError: String?
    var configIsLoading = false
    var i18n: [String: JSONValue] = [:]
    var i18nLanguage: String = ""

    // Updates
    var syncState = SyncState()
    var patchManifest: PatchManifest?
    var patchManifestHash: String?
    var patchManifestError: String?
    var syncProgress: SyncProgress?
    var lastSyncResult: SyncResult?
    var lastSyncFinishedAt: Date?
    var lastSyncStateFileDate: Date?
    var isSyncing = false

    @ObservationIgnored private(set) var client: BridgeClient? {
        didSet { relayRouter.update(client) }
    }
    @ObservationIgnored private var sseTask: Task<Void, Never>?
    @ObservationIgnored private var pipelineTask: Task<Void, Never>?
    @ObservationIgnored private var startedFingerprint: SettingsFingerprint?
    @ObservationIgnored private var didInjectDevStressLogs = false

    // Phase 2: emulator fleet, log retention, notifications, instances, MCP
    @ObservationIgnored let settingsBox: LiveSettingsBox
    @ObservationIgnored let relayRouter: RelayRouter
    @ObservationIgnored let emulatorFleet: EmulatorFleet
    @ObservationIgnored let shellControlServer: ShellControlServer
    @ObservationIgnored let screenCapture: EmulatorScreenCapture
    @ObservationIgnored let logRetention: LogRetentionService
    @ObservationIgnored let notificationPresenter: SystemNotificationPresenter
    @ObservationIgnored let notificationHub: NotificationHub
    @ObservationIgnored var fleetStateTask: Task<Void, Never>?
    @ObservationIgnored var fleetEventTask: Task<Void, Never>?
    @ObservationIgnored var fleetRefreshTask: Task<Void, Never>?
    @ObservationIgnored var screenCaptureTask: Task<Void, Never>?
    @ObservationIgnored var recoveryTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored var schedulerRecoveryTracker = SchedulerRecoveryTracker()
    @ObservationIgnored var phase2Started = false
    var fleetSnapshot: FleetSnapshot?
    var fleetActionError: String?
    var fleetActionInFlight: String?
    var selfHealActive = false
    var lastFleetEvent: EmuEvent?
    @ObservationIgnored var idleQuietStreak = 0
    @ObservationIgnored var idleRestartBlockedAVDs: Set<String> = []
    var screenCaptureState: ScreenCaptureState = .idle
    var errorScreenshotPreview: ErrorScreenshotPreview?
    var logRetentionLastReport: LogCleanupReport?
    var logRetentionLastPreservedCount: Int?
    var logRetentionBusy = false
    var logRetentionError: String?
    var notificationAuthorization: String
    var lastRelayDeliveries: [OnePushRelayDelivery] = []
    var instancesBusy = false
    var instancesError: String?
    var instancesActionMessage: String?
    var loginItemStatus: String
    var loginItemError: String?
    var mcpConfigText = ""
    var mcpConfigCopied = false
    var mcpCopyResetToken: UUID?
    var selectedSection: SidebarSection = .overview
    var logClearRequestToken = 0
    var terminalLogSource: TerminalLogSource = .alas
    var lastFailure: LastFailureRecord?
    var shellLogPathCopied = false
    var lastFailureCopied = false

    // Multi-pane workspace & visual companion state
    var schedulerByInstance: [String: SchedulerSnapshot] = [:]
    var tailLogRevision: Int = 0
    @ObservationIgnored var instanceTailLogs: [String: LogRingBuffer] = [:]
    var activeIslandEvent: IslandBannerEvent?
    @ObservationIgnored var islandEventClearTask: Task<Void, Never>?
    var requestCreateInstanceSheet = false
    var requestImportInstancePanel = false
    @ObservationIgnored var onOverlaySettingsChanged: (@MainActor () -> Void)?
    var diagnosticExporting = false
    var diagnosticExportPath: String?
    var diagnosticExportError: String?
    var shellLogPathCopyResetToken: UUID?
    var lastFailureCopyResetToken: UUID?

    // MARK: Init

    private init() {
        let basePaths = AppPaths()
        let settingsStore = AppSettingsStore(paths: basePaths)
        let loadResult = Self.loadInitialSettings(store: settingsStore, paths: basePaths)
        // Launch-time resource root precedence: ALAS_RESOURCES_DIR env >
        // enabled developer setting > bundle Resources. Settings live under
        // dataRoot, which is independent of the resource root.
        let paths = AppPaths.resolveActive(base: basePaths, settings: loadResult.settings)
        self.paths = paths
        self.settingsStore = settingsStore
        self.uvManager = UvManager(paths: paths)
        self.projector = RuntimeProjector(paths: paths)
        self.supervisor = BridgeSupervisor(paths: paths)
        let store = SyncStateStore(paths: paths)
        self.stateStore = store

        let initialLocale = LanguageID.catalogLocale(
            for: LanguageID.resolveID(
                stored: loadResult.settings.language,
                preferredLanguages: Locale.preferredLanguages
            )
        )
        self.settings = loadResult.settings
        self.syncState = store.load()
        self.lastSyncStateFileDate = Self.fileModificationDate(paths.syncStateFile)
        let lastFailureStore = LastFailureStore(paths: paths)
        self.lastFailureStore = lastFailureStore
        self.lastFailure = lastFailureStore.load()
        ShellLog.shared.configure(
            fileURL: paths.shellLogFile,
            level: loadResult.settings.shellLogLevel,
            subsystem: paths.bundleIdentifier
        )

        let box = LiveSettingsBox(loadResult.settings)
        self.settingsBox = box
        let relay = RelayRouter(locale: initialLocale)
        self.relayRouter = relay
        let emulatorEnvironment = EmulatorEnvironment.detect()
        self.emulatorFleet = EmulatorFleet(
            environment: emulatorEnvironment,
            paths: paths,
            settingsProvider: { box.get() }
        )
        self.shellControlServer = ShellControlServer(paths: paths)
        self.screenCapture = EmulatorScreenCapture(environment: emulatorEnvironment)
        self.logRetention = LogRetentionService(
            paths: paths,
            settingsProvider: { box.get() }
        )
        let presenter = SystemNotificationPresenter { target in
            Task { @MainActor in
                AppModel.shared.navigate(to: target)
            }
        }
        self.notificationPresenter = presenter
        self.notificationHub = NotificationHub(
            paths: paths,
            presenter: presenter,
            relayClient: relay
        )
        self.connectionState = .offline(reason: String(localized: LocalizedStringResource("Engine not started", locale: initialLocale)))
        self.notificationAuthorization = String(localized: LocalizedStringResource("Unknown", locale: initialLocale))
        self.loginItemStatus = String(localized: LocalizedStringResource("Unknown", locale: initialLocale))
        self.mcpConfigText = MCPClientConfig.configurationJSON(
            serverPath: paths.existingMCPServerFile?.path ?? String(localized: LocalizedStringResource("<Resources/mcp/mcp_server.py missing from bundle>",
                locale: initialLocale
            )),
            runtimeJSONPath: paths.runtimeFile.path
        )
        Self.loadManifestInfo(paths: paths, into: self)
    }

    private static func loadInitialSettings(store: AppSettingsStore, paths: AppPaths) -> AppSettingsLoadResult {
        store.loadResult()
    }

    private static func fileModificationDate(_ url: URL) -> Date? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else { return nil }
        return attributes[.modificationDate] as? Date
    }

    private static func loadManifestInfo(paths: AppPaths, into model: AppModel) {
        guard let patchesDir = paths.patchesResourcesDir else {
            model.patchManifestError = String(localized: LocalizedStringResource("Bundled patches directory not available", locale: model.appLocale))
            return
        }
        do {
            let bundle = try PatchBundleLoader.load(from: patchesDir)
            model.patchManifest = bundle.manifest
            model.patchManifestHash = bundle.hash
            model.patchManifestError = nil
        } catch {
            model.patchManifest = nil
            model.patchManifestHash = nil
            model.patchManifestError = Self.describe(error)
        }
    }

    // MARK: Derived state

    var isBridgeRunning: Bool {
        if case .running = bridgeStatus.state { return true }
        return false
    }

    var bridgeReachable: Bool {
        if case .connected = connectionState { return true }
        return false
    }

    var currentInstance: InstanceSummary? {
        instances.first(where: { $0.name == selectedInstance })
    }

    var runningFunction: String? {
        currentInstance?.runningFunc ?? scheduler?.runningFunc
    }

    var isMainLoopRunning: Bool {
        guard let instance = currentInstance else { return false }
        return instance.alive && Self.isMainLoopFunction(instance.runningFunc, mod: instance.mod)
    }

    var isToolRunning: Bool {
        guard let instance = currentInstance, instance.alive else { return false }
        return !Self.isMainLoopFunction(instance.runningFunc, mod: instance.mod)
    }

    var canStartScheduler: Bool {
        currentInstance != nil && !schedulerActionBusy && !(currentInstance?.alive ?? false)
    }

    var canStopScheduler: Bool {
        currentInstance != nil && !schedulerActionBusy && isMainLoopRunning
    }

    var connectionBannerMessage: String? {
        switch phase {
        case .failed(let message):
            return String(localized: LocalizedStringResource("Engine failed: \(message)", locale: appLocale))
        case .idle:
            return String(localized: LocalizedStringResource("Engine is not running.", locale: appLocale))
        case .preparing, .syncingEnvironment, .syncingUpstream, .projectingRuntime, .startingBridge:
            return nil
        case .ready:
            break
        }
        switch connectionState {
        case .connected:
            return nil
        case .connecting:
            return String(localized: LocalizedStringResource("Connecting to live updates…", locale: appLocale))
        case .reconnecting(let attempt, let delay):
            return String(localized: LocalizedStringResource("Live updates disconnected — reconnecting (attempt \(attempt), retrying in \(String(format: "%.1f", delay))s)…",
                locale: appLocale
            ))
        case .offline(let reason):
            return String(localized: LocalizedStringResource("Live updates offline: \(reason)", locale: appLocale))
        }
    }

    var menuBarBrandActive: Bool {
        isMainLoopRunning
    }

    var menuBarStatusTitle: String {
        if phase.isBusy { return phase.localizedMessage(locale: appLocale) }
        if case .failed = phase { return String(localized: LocalizedStringResource("Engine failed", locale: appLocale)) }
        if isMainLoopRunning { return String(localized: LocalizedStringResource("Scheduler running", locale: appLocale)) }
        if isBridgeRunning {
            return bridgeReachable
                ? String(localized: LocalizedStringResource("Engine online", locale: appLocale))
                : String(localized: LocalizedStringResource("Bridge starting", locale: appLocale))
        }
        return String(localized: LocalizedStringResource("Engine stopped", locale: appLocale))
    }

    var ocrBackendLabel: String {
        health?.ocrBackend ?? settings.ocrBackend.rawValue
    }

    var aneModelPath: URL {
        paths.modelsDir.appendingPathComponent("azur_lane/azur_lane_staticn_w640.onnx")
    }

    var aneWeightsAvailable: Bool {
        FileManager.default.fileExists(atPath: aneModelPath.path)
    }

    var effectiveLanguage: String {
        LanguageID.resolveID(stored: settings.language, preferredLanguages: Locale.preferredLanguages)
    }

    /// Locale used for String Catalog lookups in the native shell.
    var appLocale: Locale {
        LanguageID.catalogLocale(for: effectiveLanguage)
    }

    var settingsDataKey: String {
        "\(selectedInstance)|\(runtimeInfo?.pid ?? 0)|\(effectiveLanguage)"
    }

    var patchesApplied: Bool {
        guard let lastGood = syncState.lastGoodSHA, !lastGood.isEmpty else { return false }
        guard let appliedHash = syncState.patchBundleHash, let currentHash = patchManifestHash else { return false }
        return appliedHash == currentHash
    }

    /// True when the active resource root came from `ALAS_RESOURCES_DIR`.
    var resourcesEnvOverrideActive: Bool {
        let value = ProcessInfo.processInfo.environment[AppPaths.resourcesEnvironmentKey] ?? ""
        return !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// True when the enabled developer setting supplied the active resource root.
    var devResourcesSettingActive: Bool {
        guard !resourcesEnvOverrideActive,
              let override = AppPaths.devResourcesOverride(enabled: settings.useDevResources, path: settings.devResourcesPath),
              let active = paths.resourcesRoot
        else { return false }
        return override.path == active.standardizedFileURL.path
    }

    static func isMainLoopFunction(_ function: String?, mod: String?) -> Bool {
        guard let function, !function.isEmpty else { return true }
        let lowered = function.lowercased()
        if lowered == "scheduler" || lowered == "alas" { return true }
        if let mod, lowered == mod.lowercased() { return true }
        return false
    }

    // MARK: Bootstrap & lifecycle

    func applicationDidFinishLaunching() {
        applyCurrentApplicationAppearance()
        activationPolicy.configure(
            hideDockInBackground: settings.hideDockInBackground,
            windowVisible: activationPolicy.isWindowVisible
        )
        startPhase2Services()
        onOverlaySettingsChanged?()
        // SwiftUI's root `.task` can be skipped when macOS restores the main
        // window at launch; bootstrap is idempotent and must run once so the
        // autoStartEngine setting is honored even in that path.
        Task { await bootstrap() }
    }

    func windowVisibilityChanged(_ visible: Bool) {
        activationPolicy.windowVisibilityChanged(visible)
        if !visible {
            stopScreenPreview()
        }
    }

    func showMainWindowRequested() {
        activationPolicy.showMainWindowRequested()
    }

    func presentPreferences() {
        activationPolicy.presentPreferences()
    }

    func bootstrap() async {
        guard !isDuplicateInstance else { return }
        guard !isBootstrapped else { return }
        isBootstrapped = true
        installShellLogSinkIfNeeded()
        ShellLog.shared.info(.lifecycle, "shell started", fields: ["profile": paths.profile.rawValue])

        bannerError = nil
        if !FileManager.default.fileExists(atPath: paths.settingsFile.path) {
            do {
                try settingsStore.save(settings)
            } catch {
                let message = Self.describe(error)
                bannerError = String(localized: LocalizedStringResource("Could not save settings: \(message)", locale: appLocale))
                recordFailure("settings save failed", category: .settings, phase: "settings", error: message)
            }
        }
        if paths.profile == .dev,
           ProcessInfo.processInfo.environment["ALAS_DEV_STRESS_LOGS"] == "1",
           !didInjectDevStressLogs {
            didInjectDevStressLogs = true
            injectSyntheticLogs(count: 5000)
        }
        refreshLocalUpdateInfo()
        refreshActivity()
        startPhase2Services()

        if settings.autoStartEngine {
            await startEngine()
        }
    }

    func startEngine() async {
        if let existing = pipelineTask {
            await existing.value
            return
        }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.runPipeline()
        }
        pipelineTask = task
        await task.value
        pipelineTask = nil
    }

    func restartEngine() async {
        guard !phase.isBusy else { return }
        if phase.isReady || isBridgeRunning {
            await restartBridgeOnly(reason: String(localized: LocalizedStringResource("Restarting engine", locale: appLocale)))
        } else {
            await startEngine()
        }
    }

    private func restartBridgeOnly(reason: String) async {
        sseTask?.cancel()
        sseTask = nil
        client = nil
        recordedOfflineFailure = false
        ShellLog.shared.info(.lifecycle, "bridge restart requested", fields: ["reason": reason])
        phase = .preparing(reason)
        connectionState = .offline(reason: reason)
        refreshActivity()
        await supervisor.shutdown()
        runtimeInfo = nil
        bridgeStatus = BridgeStatus(state: .stopped)
        do {
            try await startBridgeAndConnect()
        } catch {
            handlePipelineFailure(error)
        }
    }

    private func runPipeline() async {
        bannerError = nil
        lastActionError = nil
        sseTask?.cancel()
        sseTask = nil
        client = nil
        recordedOfflineFailure = false
        let pipelineStarted = Date()
        ShellLog.shared.info(.lifecycle, "engine start requested")

        if isBridgeRunning || runtimeInfo != nil {
            phase = .preparing(String(localized: LocalizedStringResource("Stopping previous engine", locale: appLocale)))
            refreshActivity()
            await supervisor.shutdown()
            runtimeInfo = nil
            bridgeStatus = BridgeStatus(state: .stopped)
        }

        do {
            phase = .preparing(String(localized: LocalizedStringResource("Preparing data directories", locale: appLocale)))
            refreshActivity()
            try paths.ensureDirectories()
            if !FileManager.default.fileExists(atPath: paths.settingsFile.path) {
                try settingsStore.save(settings)
            }
            ShellLog.shared.debug(.lifecycle, "data directories ready")

            phase = .syncingEnvironment(String(localized: LocalizedStringResource("Ensuring Python environment (uv)", locale: appLocale)))
            refreshActivity()
            _ = try await uvManager.ensureEnvironment(settings: settings, stateStore: stateStore)
            syncState = stateStore.load()
            ShellLog.shared.info(.lifecycle, "python environment ready")

            if settings.autoUpdateUpstream || !Self.hasUsableUpstream(paths: paths) {
                let patchesDir = try patchesDirectory()
                phase = .syncingUpstream(String(localized: LocalizedStringResource("Syncing upstream and applying patches", locale: appLocale)))
                refreshActivity()
                let engine = makeSyncEngine(patchesDir: patchesDir)
                isSyncing = true
                let progressTask = Task { [weak self] in
                    let stream = await engine.progressUpdates()
                    for await progress in stream {
                        self?.applySyncProgress(progress)
                        if case .finished = progress.phase { break }
                    }
                }
                let result = await engine.sync()
                progressTask.cancel()
                isSyncing = false
                lastSyncResult = result
                lastSyncFinishedAt = Date()
                refreshLocalUpdateInfo()
                ShellLog.shared.info(.lifecycle, "upstream sync finished", fields: [
                    "succeeded": result.succeeded ? "true" : "false"
                ])
                if !result.succeeded {
                    throw PipelineError.syncFailed(result, appLocale)
                }
            } else {
                refreshLocalUpdateInfo()
            }

            try await startBridgeAndConnect()
            ShellLog.shared.info(.lifecycle, "engine pipeline ready", fields: [
                "elapsed_ms": String(Self.elapsedMs(since: pipelineStarted))
            ])
        } catch {
            handlePipelineFailure(error)
        }
    }

    private func startBridgeAndConnect() async throws {
        phase = .projectingRuntime
        refreshActivity()
        _ = try projector.project()

        phase = .startingBridge
        refreshActivity()
        let info = try await supervisor.start(settings: settings)
        runtimeInfo = info
        bridgeStatus = await supervisor.status()

        let newClient = BridgeClient(runtimeInfo: info)
        client = newClient
        connectionState = .connecting
        startedFingerprint = SettingsFingerprint(settings)
        settingsRequireRestart = false
        phase = .ready
        refreshActivity()
        ShellLog.shared.info(.lifecycle, "engine ready", fields: [
            "pid": String(info.pid),
            "port": String(info.port)
        ])

        startSSE(newClient)
        await refreshAll()
    }

    private func handlePipelineFailure(_ error: Error) {
        let message = Self.describe(error)
        let failedPhase = Self.phaseName(phase)
        recordFailure("engine pipeline failed", category: .lifecycle, phase: failedPhase, error: message)
        phase = .failed(message)
        connectionState = .offline(reason: message)
        Task { [weak self] in
            guard let self else { return }
            let status = await self.supervisor.status()
            self.bridgeStatus = status
            self.refreshActivity()
        }
        refreshActivity()
    }

    private func patchesDirectory() throws -> URL {
        guard let dir = paths.patchesResourcesDir,
              FileManager.default.fileExists(atPath: dir.appendingPathComponent("manifest.json").path) else {
            throw PipelineError.missingResources(
                String(localized: LocalizedStringResource("Bundled patches directory not found at \(paths.patchesResourcesDir?.path ?? "—")",
                    locale: appLocale
                ))
            )
        }
        return dir
    }

    /// Sync engine with a fetch budget sized for a cold clone of the upstream
    /// repository over a slow link (the 30s library default is too tight for a
    /// first full fetch; subsequent incremental fetches are fast).
    private func makeSyncEngine(patchesDir: URL) -> UpstreamSyncEngine {
        UpstreamSyncEngine(configuration: UpstreamSyncEngine.Configuration(
            paths: paths,
            patchesDir: patchesDir,
            fetchTimeout: 600,
            gitTimeout: 180
        ))
    }

    private static func hasUsableUpstream(paths: AppPaths) -> Bool {
        let markers = ["module/alas/alas.py", "module/alas/scheduler.py"]
        return markers.contains { FileManager.default.fileExists(atPath: paths.upstreamDir.appendingPathComponent($0).path) }
    }

    /// Stops the bridge (awaits shutdown), cancels streams and releases App Nap.
    func shutdown() async {
        ShellLog.shared.info(.lifecycle, "shell shutdown requested")
        pipelineTask?.cancel()
        pipelineTask = nil
        sseTask?.cancel()
        sseTask = nil
        client = nil
        await supervisor.shutdown()
        if (await supervisor.status()).state == .running {
            try? await Task.sleep(for: .milliseconds(250))
            await supervisor.shutdown()
        }
        runtimeInfo = nil
        bridgeStatus = BridgeStatus(state: .stopped)
        connectionState = .offline(reason: String(localized: LocalizedStringResource("Engine stopped", locale: appLocale)))
        napGuard.stop()
        stopPhase2Services()
        ShellLog.shared.info(.lifecycle, "shell shutdown complete")
    }

    // MARK: Settings

    func updateSettings(_ mutate: (inout AppSettings) -> Void) {
        let previous = settings
        var updated = settings
        mutate(&updated)
        guard updated != previous else { return }
        settings = updated
        if updated.shellLogLevel != previous.shellLogLevel {
            ShellLog.shared.setLevel(updated.shellLogLevel)
            ShellLog.shared.info(.settings, "shell log level changed", fields: [
                "level": updated.shellLogLevel.displayName
            ])
        }
        do {
            try settingsStore.save(updated)
            lastActionError = nil
        } catch {
            let message = Self.describe(error)
            lastActionError = String(localized: LocalizedStringResource("Failed to save settings: \(message)", locale: appLocale))
            recordFailure("settings save failed", category: .settings, phase: "settings", error: message)
        }
        if let started = startedFingerprint, started != SettingsFingerprint(updated) {
            settingsRequireRestart = true
        }
        activationPolicy.setHideDockInBackground(updated.hideDockInBackground)
        if updated.appearanceMode != previous.appearanceMode {
            applyCurrentApplicationAppearance()
        }
        if updated.language != previous.language {
            relayRouter.updateLocale(appLocale)
            Task { await refreshI18n(force: true) }
        }
        settingsBox.set(updated)
        handlePhase2SettingsChanged(previous: previous, updated: updated)
        if updated.appearanceMode != previous.appearanceMode
            || updated.backgroundMaterial != previous.backgroundMaterial
            || updated.glassTranslucency != previous.glassTranslucency
            || updated.rimGlintEnabled != previous.rimGlintEnabled
            || updated.floatingStatusPillEnabled != previous.floatingStatusPillEnabled
            || updated.notchIslandHUDEnabled != previous.notchIslandHUDEnabled
            || updated.notchIslandHoverEnabled != previous.notchIslandHoverEnabled
            || updated.desktopWidgetEnabled != previous.desktopWidgetEnabled {
            onOverlaySettingsChanged?()
        }
    }

    // MARK: SSE

    private func startSSE(_ client: BridgeClient) {
        sseTask?.cancel()
        sseTask = Task { [weak self] in
            let stream = client.events()
            for await update in stream {
                if Task.isCancelled { break }
                guard let self else { break }
                switch update {
                case .connection(let state):
                    self.applyConnectionState(state)
                case .event(let event):
                    self.handleSSEEvent(event)
                }
            }
        }
    }

    private func applyConnectionState(_ state: BridgeConnectionState) {
        connectionState = state
        switch state {
        case .connected:
            recordedOfflineFailure = false
        case .offline(let reason):
            if phase.isReady, !recordedOfflineFailure {
                recordedOfflineFailure = true
                recordFailure(
                    "bridge connection offline",
                    category: .sse,
                    phase: Self.phaseName(phase),
                    error: reason
                )
            }
        case .connecting, .reconnecting:
            break
        }
    }

    private func handleSSEEvent(_ event: SSEEvent) {
        guard let payload = event.data.data(using: .utf8) else { return }
        let decoder = JSONDecoder()
        switch event.event ?? "" {
        case "status":
            if let decoded = try? decoder.decode(BridgeStatusEvent.self, from: payload) {
                applyStatusEvent(decoded)
            }
        case "scheduler":
            if let decoded = try? decoder.decode(BridgeSchedulerEvent.self, from: payload) {
                applySchedulerEvent(decoded)
            }
        case "log":
            if let decoded = try? decoder.decode(BridgeLogEvent.self, from: payload) {
                applyLogEvent(decoded)
            }
        case "heartbeat":
            break
        default:
            break
        }
    }

    private func applyStatusEvent(_ event: BridgeStatusEvent) {
        let name = event.instance ?? selectedInstance
        let state = event.state ?? 2
        let alive = event.alive ?? false
        let existingInstance = instances.first(where: { $0.name == name })
        let existingForName = schedulerByInstance[name]
        let previousAlive = existingInstance?.alive ?? existingForName?.alive ?? false
        let previousState = existingInstance?.state ?? existingForName?.state ?? 2
        let resolvedMod = event.mod ?? existingInstance?.mod ?? existingForName?.mod
        let resolvedRunningFunc = event.runningFunc ?? existingInstance?.runningFunc ?? existingForName?.runningFunc
        let isMainLoop = Self.isMainLoopFunction(resolvedRunningFunc, mod: resolvedMod)

        schedulerRecoveryTracker.recordStatusTransition(
            instance: name,
            previousAlive: previousAlive,
            previousState: previousState,
            newAlive: alive,
            newState: state,
            isMainLoop: isMainLoop,
            now: Date()
        )
        if !alive && state == 3 && (previousAlive || previousState == 1) {
            Task { [weak self] in
                await self?.emulatorFleet.pollSelfHealNow()
            }
        }

        if let index = instances.firstIndex(where: { $0.name == name }) {
            let old = instances[index]
            instances[index] = InstanceSummary(
                name: old.name,
                mod: event.mod ?? old.mod,
                modified: old.modified,
                state: state,
                alive: alive,
                runningFunc: event.runningFunc,
                pid: event.pid
            )
        } else {
            instances.append(InstanceSummary(
                name: name,
                mod: event.mod,
                modified: nil,
                state: state,
                alive: alive,
                runningFunc: event.runningFunc,
                pid: event.pid
            ))
        }
        let updatedSnapshot = SchedulerSnapshot(
            name: name,
            mod: resolvedMod,
            alive: alive,
            state: state,
            runningFunc: event.runningFunc,
            pid: event.pid,
            current: alive ? existingForName?.current : nil,
            pending: existingForName?.pending ?? [],
            waiting: existingForName?.waiting ?? []
        )
        schedulerByInstance[name] = updatedSnapshot
        if state == 3 {
            postIslandEvent(
                title: String(localized: LocalizedStringResource("Instance error (\(name))", locale: appLocale)),
                subtitle: event.runningFunc ?? String(localized: LocalizedStringResource("Check Log Terminal", locale: appLocale)),
                tone: .destructive,
                symbol: "exclamationmark.triangle.fill",
                kind: .error,
                dedupeKey: "instance-error:\(name)",
                instanceName: name,
                opensLogs: true
            )
        }
        if name == selectedInstance {
            scheduler = updatedSnapshot
            syncIslandPersistentActivity()
            Task { [weak self] in
                await self?.observeStatusEventForNotifications(
                    state: state,
                    alive: alive,
                    instanceName: name
                )
            }
        }
        refreshActivity()
    }

    private func applySchedulerEvent(_ event: BridgeSchedulerEvent) {
        let name = event.instance ?? selectedInstance
        let instance = instances.first(where: { $0.name == name })
        let existing = schedulerByInstance[name]
        let resolved = SchedulerSnapshot(
            name: name,
            mod: instance?.mod ?? existing?.mod,
            alive: instance?.alive ?? existing?.alive ?? false,
            state: instance?.state ?? existing?.state ?? 2,
            runningFunc: instance?.runningFunc ?? existing?.runningFunc,
            pid: instance?.pid ?? existing?.pid,
            current: event.current.map { SchedulerTask(command: $0.command, nextRun: $0.nextRun ?? "") },
            pending: (event.pending ?? []).map { SchedulerTask(command: $0.command, nextRun: $0.nextRun ?? "") },
            waiting: (event.waiting ?? []).map { SchedulerTask(command: $0.command, nextRun: $0.nextRun ?? "") }
        )
        schedulerByInstance[name] = resolved
        if name == selectedInstance {
            let previousTask = scheduler?.current?.command
            scheduler = resolved
            syncIslandPersistentActivity()
            if let prev = previousTask, prev != resolved.current?.command, resolved.current == nil {
                postIslandEvent(
                    title: localizedTaskName(prev),
                    subtitle: String(localized: LocalizedStringResource("Task completed (\(name))", locale: appLocale)),
                    tone: .success,
                    symbol: "checkmark.circle.fill",
                    kind: .taskCompleted,
                    dedupeKey: "task-done:\(name):\(prev)",
                    instanceName: name,
                    opensLogs: false
                )
            }
            Task { [weak self] in
                await self?.observeSchedulerForNotifications(resolved)
            }
        }
        refreshActivity()
    }

    private func applyLogEvent(_ event: BridgeLogEvent) {
        let name = event.instance ?? selectedInstance
        guard let ansi = event.ansi else { return }
        let line = LogLine(
            seq: event.seq ?? logStore.nextFallbackSeq(),
            instance: name,
            timestamp: event.ts ?? "",
            ansi: ansi,
            levelRaw: event.level,
            errorDir: event.errorDir
        )
        appendInstanceTailLog(line, instanceName: name)
        if name == selectedInstance {
            logStore.append(line)
        }
    }

    // MARK: Refresh

    func refreshAll() async {
        guard client != nil else { return }
        await refreshInstances()
        await refreshScheduler()
        await refreshHealth()
        await refreshI18n(force: false)
        refreshActivity()
    }

    func refreshInstances() async {
        guard let client else { return }
        do {
            let list = try await client.listInstances()
            instances = list
            if !list.contains(where: { $0.name == selectedInstance }) {
                if let first = list.first {
                    selectedInstance = first.name
                } else {
                    scheduler = nil
                }
            }
        } catch {
            // Keep last known state; the SSE connection state drives the banner.
        }
    }

    func refreshScheduler() async {
        guard let client else { return }
        guard instances.contains(where: { $0.name == selectedInstance }) else {
            scheduler = nil
            schedulerError = nil
            return
        }
        do {
            let snapshot = try await client.schedulerSnapshot(instance: selectedInstance)
            let resolved: SchedulerSnapshot
            if snapshot.alive,
               snapshot.current == nil,
               let existing = scheduler,
               existing.name == snapshot.name,
               existing.alive,
               let liveCurrent = existing.current {
                resolved = SchedulerSnapshot(
                    name: snapshot.name,
                    mod: snapshot.mod,
                    alive: snapshot.alive,
                    state: snapshot.state,
                    runningFunc: snapshot.runningFunc,
                    pid: snapshot.pid,
                    current: liveCurrent,
                    pending: snapshot.pending,
                    waiting: snapshot.waiting
                )
            } else {
                resolved = snapshot
            }
            scheduler = resolved
            schedulerByInstance[resolved.name] = resolved
            schedulerError = nil
            syncIslandPersistentActivity()
            if let index = instances.firstIndex(where: { $0.name == resolved.name }) {
                let old = instances[index]
                instances[index] = InstanceSummary(
                    name: old.name,
                    mod: resolved.mod ?? old.mod,
                    modified: old.modified,
                    state: resolved.state,
                    alive: resolved.alive,
                    runningFunc: resolved.runningFunc,
                    pid: resolved.pid
                )
            }
            Task { [weak self] in
                await self?.observeSchedulerForNotifications(resolved)
            }
        } catch {
            schedulerError = Self.describe(error)
        }
    }

    func refreshHealth() async {
        guard let client else { return }
        do {
            health = try await client.health()
        } catch {
            // Non-fatal; health card shows last known value / offline state.
        }
    }

    func refreshI18n(force: Bool) async {
        guard let client else { return }
        let language = effectiveLanguage
        if !force, i18nLanguage == language, !i18n.isEmpty { return }
        do {
            let table = try await client.i18n(lang: language)
            i18n = table
            i18nLanguage = language
        } catch {
            guard language != "zh-CN" else { return }
            if let fallback = try? await client.i18n(lang: "zh-CN") {
                i18n = fallback
                i18nLanguage = "zh-CN"
            }
        }
    }

    func selectInstance(_ name: String) {
        guard name != selectedInstance else { return }
        selectedInstance = name
        scheduler = schedulerByInstance[name]
        syncIslandPersistentActivity()
        schedulerError = nil
        schema = nil
        schemaError = nil
        configResponse = nil
        configError = nil
        toolActionError = nil
        logStore.clear()
        if let cached = instanceTailLogs[name] {
            for line in cached.filtered(.all) {
                logStore.append(line)
            }
        }
        Task { [weak self] in
            await self?.refreshInstances()
            await self?.refreshScheduler()
        }
    }

    func refreshActivity() {
        let busy = phase.isBusy || isBridgeRunning || instances.contains { $0.alive }
        napGuard.update(active: busy)
        syncIslandPersistentActivity()
    }

    // MARK: Scheduler / tool actions

    func startScheduler() async {
        guard let client else {
            lastActionError = String(localized: LocalizedStringResource("Bridge is offline", locale: appLocale))
            return
        }
        guard !schedulerActionBusy else { return }
        guard !isMainLoopRunning else { return }
        schedulerActionBusy = true
        lastActionError = nil
        defer { schedulerActionBusy = false }
        schedulerRecoveryTracker.markManualStart(instance: selectedInstance)
        do {
            _ = try await client.startInstance(name: selectedInstance, function: "scheduler")
            await refreshAfterAction()
        } catch {
            let message = Self.describe(error)
            lastActionError = message
            recordFailure(
                "scheduler start failed",
                category: .lifecycle,
                phase: "scheduler",
                error: message,
                fields: ["instance": selectedInstance]
            )
            await refreshAfterAction()
        }
    }

    func stopScheduler() async {
        guard let client else {
            lastActionError = String(localized: LocalizedStringResource("Bridge is offline", locale: appLocale))
            return
        }
        guard !schedulerActionBusy else { return }
        guard isMainLoopRunning else {
            lastActionError = String(localized: LocalizedStringResource("Scheduler is not running on `\(selectedInstance)`", locale: appLocale))
            return
        }
        schedulerActionBusy = true
        lastActionError = nil
        defer { schedulerActionBusy = false }
        schedulerRecoveryTracker.markManualStop(instance: selectedInstance)
        do {
            _ = try await client.stopInstance(name: selectedInstance, function: nil)
            await refreshAfterAction()
        } catch {
            let message = Self.describe(error)
            lastActionError = message
            recordFailure(
                "scheduler stop failed",
                category: .lifecycle,
                phase: "scheduler",
                error: message,
                fields: ["instance": selectedInstance]
            )
            await refreshAfterAction()
        }
    }

    func startTool(function: String) async {
        guard let client else {
            toolActionError = String(localized: LocalizedStringResource("Bridge is offline", locale: appLocale))
            return
        }
        guard toolActionInFlight == nil else { return }
        toolActionInFlight = function
        toolActionError = nil
        defer { toolActionInFlight = nil }
        do {
            _ = try await client.startInstance(name: selectedInstance, function: function)
            await refreshAfterAction()
        } catch {
            let message = Self.describe(error)
            toolActionError = message
            recordFailure(
                "tool start failed",
                category: .lifecycle,
                phase: "tool",
                error: message,
                fields: ["instance": selectedInstance, "function": function]
            )
            await refreshAfterAction()
        }
    }

    /// H2 guard: a tool stop is only sent when `running_func` equals the tool,
    /// never blindly, so the main scheduler loop cannot be killed by accident.
    func stopTool(function: String) async {
        guard let client else {
            toolActionError = String(localized: LocalizedStringResource("Bridge is offline", locale: appLocale))
            return
        }
        guard toolActionInFlight == nil else { return }
        let running = currentInstance?.runningFunc
        guard let running, running == function, currentInstance?.alive == true else {
            toolActionError = String(localized: LocalizedStringResource("Refusing to stop `\(function)`: it is not the running function (running_func = \(running ?? "—")).",
                locale: appLocale
            ))
            await refreshAfterAction()
            return
        }
        toolActionInFlight = function
        toolActionError = nil
        defer { toolActionInFlight = nil }
        do {
            _ = try await client.stopInstance(name: selectedInstance, function: function)
            await refreshAfterAction()
        } catch {
            let message = Self.describe(error)
            toolActionError = message
            recordFailure(
                "tool stop failed",
                category: .lifecycle,
                phase: "tool",
                error: message,
                fields: ["instance": selectedInstance, "function": function]
            )
            await refreshAfterAction()
        }
    }

    private func refreshAfterAction() async {
        await refreshInstances()
        await refreshScheduler()
        refreshActivity()
    }

    // MARK: Dynamic settings data

    func loadSchemaAndConfig(force: Bool = true) async {
        guard let client else {
            schemaError = String(localized: LocalizedStringResource("Bridge is offline", locale: appLocale))
            configError = String(localized: LocalizedStringResource("Bridge is offline", locale: appLocale))
            return
        }
        if schemaIsLoading { return }
        schemaIsLoading = true
        schemaError = nil
        defer { schemaIsLoading = false }
        let mod = currentInstance?.mod ?? "alas"
        do {
            schema = try await client.schema(mod: mod, instance: selectedInstance)
        } catch {
            schema = nil
            schemaError = Self.describe(error)
        }
        await loadConfig()
    }

    func loadConfig() async {
        guard let client else {
            configError = String(localized: LocalizedStringResource("Bridge is offline", locale: appLocale))
            return
        }
        if configIsLoading { return }
        configIsLoading = true
        configError = nil
        defer { configIsLoading = false }
        do {
            configResponse = try await client.getConfig(instance: selectedInstance)
        } catch {
            configResponse = nil
            configError = Self.describe(error)
        }
    }

    func patchConfig(_ values: [String: JSONValue]) async throws -> ConfigPatchResponse {
        guard let client else { throw PipelineError.offline(appLocale) }
        let response = try await client.patchConfig(instance: selectedInstance, values: values)
        if response.invalid.isEmpty {
            if let refreshed = try? await client.getConfig(instance: selectedInstance) {
                configResponse = refreshed
            }
        }
        return response
    }

    // MARK: Updates

    func refreshLocalUpdateInfo() {
        syncState = stateStore.load()
        lastSyncStateFileDate = Self.fileModificationDate(paths.syncStateFile)
        Self.loadManifestInfo(paths: paths, into: self)
    }

    private func applySyncProgress(_ progress: SyncProgress) {
        syncProgress = progress
        if case .syncingUpstream = phase {
            switch progress.phase {
            case .checking, .fetching, .resolvingCandidate, .resetting, .applyingPatch, .copyingOverlay, .runningSmoke, .committing, .rollingBack:
                phase = .syncingUpstream(progress.message)
            case .idle, .finished:
                break
            }
            refreshActivity()
        }
    }

    func runManualUpdate() async {
        guard !isSyncing, !phase.isBusy else {
            lastActionError = String(localized: LocalizedStringResource("Wait for the engine to finish its current operation.", locale: appLocale))
            return
        }
        isSyncing = true
        lastActionError = nil
        lastSyncResult = nil
        syncProgress = SyncProgress(
            phase: .idle,
            message: String(localized: LocalizedStringResource("Starting update", locale: appLocale))
        )
        defer {
            isSyncing = false
            refreshActivity()
        }
        do {
            let patchesDir = try patchesDirectory()
            let engine = makeSyncEngine(patchesDir: patchesDir)
            let progressTask = Task { [weak self] in
                let stream = await engine.progressUpdates()
                for await progress in stream {
                    self?.applySyncProgress(progress)
                    if case .finished = progress.phase { break }
                }
            }
            let result = await engine.sync()
            progressTask.cancel()
            lastSyncResult = result
            lastSyncFinishedAt = Date()
            refreshLocalUpdateInfo()
            if result.succeeded, phase.isReady || isBridgeRunning {
                await restartBridgeOnly(reason: String(localized: LocalizedStringResource("Restarting engine after update", locale: appLocale)))
            }
        } catch {
            let message = Self.describe(error)
            lastActionError = message
            recordFailure("manual update failed", category: .lifecycle, phase: "manualUpdate", error: message)
        }
    }

    // MARK: Logs

    func revealErrorDir(_ errorDir: String) {
        guard let directory = LogPathResolver.resolveDirectory(errorDir: errorDir, logsRoot: paths.logsRoot) else {
            lastActionError = String(localized: LocalizedStringResource("Log directory not found under \(paths.logsRoot.path): \(errorDir)",
                locale: appLocale
            ))
            return
        }
        let files = LogPathResolver.contents(of: directory)
        let imageExtensions: Set<String> = ["png", "jpg", "jpeg"]
        let images = files.filter { imageExtensions.contains($0.pathExtension.lowercased()) }
        if !images.isEmpty {
            errorScreenshotPreview = ErrorScreenshotPreview(directory: directory, images: images)
            return
        }
        if let file = files.first {
            NSWorkspace.shared.activateFileViewerSelecting([file])
        } else {
            NSWorkspace.shared.open(directory)
        }
    }

    // MARK: Shell logging / failure snapshot

    private func installShellLogSinkIfNeeded() {
        guard shellLogSinkID == nil else { return }
        shellLogSinkID = ShellLog.shared.addSink { [weak self] record in
            Task { @MainActor [weak self] in
                self?.appendShellLogRecord(record)
            }
        }
    }

    private func appendShellLogRecord(_ record: ShellLogRecord) {
        let line = LogLine(
            seq: record.sequence,
            instance: "shell",
            timestamp: record.timestampText,
            ansi: Self.shellTerminalANSI(record),
            levelRaw: record.level.rawValue,
            errorDir: nil
        )
        shellLogStore.append(line)
    }

    private static func shellTerminalANSI(_ record: ShellLogRecord) -> String {
        let color: String
        switch record.level {
        case .debug: color = "\u{1B}[2m"
        case .info: color = "\u{1B}[32m"
        case .warning: color = "\u{1B}[33m"
        case .error: color = "\u{1B}[1;31m"
        }
        let padded = record.level.displayName.padding(toLength: 7, withPad: " ", startingAt: 0)
        let reset = "\u{1B}[0m"
        let dim = "\u{1B}[2m"
        return "\(dim)\(record.timeOnlyText)\(reset)  \(color)\(padded)\(reset)  \(dim)\(record.category.rawValue)\(reset)  \(record.message)"
    }

    private func recordFailure(
        _ event: String,
        category: ShellLogCategory,
        phase: String,
        error: String,
        fields: [String: String] = [:]
    ) {
        var logFields = fields
        logFields["phase"] = phase
        logFields["error"] = error
        ShellLog.shared.error(category, event, fields: logFields)
        let record = LastFailureRecord(
            timestamp: Date(),
            phase: phase,
            message: error,
            bridgePid: runtimeInfo?.pid,
            bridgePort: runtimeInfo?.port,
            bridgeLogTail: Self.bridgeLogTail(paths: paths, maxBytes: 2048)
        )
        lastFailure = lastFailureStore.save(record)
    }

    private static func bridgeLogTail(paths: AppPaths, maxBytes: Int) -> String {
        guard let handle = try? FileHandle(forReadingFrom: paths.bridgeLogFile) else { return "" }
        defer { try? handle.close() }
        guard let end = try? handle.seekToEnd(), end > 0 else { return "" }
        let length = min(UInt64(maxBytes), end)
        try? handle.seek(toOffset: end - length)
        let data = (try? handle.read(upToCount: Int(length))) ?? Data()
        var text = String(decoding: data, as: UTF8.self)
        if length < end, let newline = text.firstIndex(of: "\n") {
            text = String(text[text.index(after: newline)...])
        }
        return text
    }

    private static func phaseName(_ phase: EnginePhase) -> String {
        switch phase {
        case .idle: return "idle"
        case .preparing: return "preparing"
        case .syncingEnvironment: return "syncingEnvironment"
        case .syncingUpstream: return "syncingUpstream"
        case .projectingRuntime: return "projectingRuntime"
        case .startingBridge: return "startingBridge"
        case .ready: return "ready"
        case .failed: return "failed"
        }
    }

    private static func elapsedMs(since start: Date) -> Int {
        Int((Date().timeIntervalSince(start) * 1000).rounded())
    }

    // MARK: Shell diagnostics actions

    func revealShellLogFile() {
        let file = paths.shellLogFile
        if FileManager.default.fileExists(atPath: file.path) {
            NSWorkspace.shared.activateFileViewerSelecting([file])
        } else {
            NSWorkspace.shared.open(paths.logsRoot)
        }
    }

    func copyShellLogPath() {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(paths.shellLogFile.path, forType: .string)
        shellLogPathCopied = true
        let token = UUID()
        shellLogPathCopyResetToken = token
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard let self, self.shellLogPathCopyResetToken == token else { return }
            self.shellLogPathCopied = false
        }
    }

    func copyLastFailure() {
        guard let failure = lastFailure else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(failure.summaryText, forType: .string)
        lastFailureCopied = true
        let token = UUID()
        lastFailureCopyResetToken = token
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard let self, self.lastFailureCopyResetToken == token else { return }
            self.lastFailureCopied = false
        }
    }

    /// Exports a redacted diagnostic bundle zip via a save panel (observability
    /// phase 2). Runs off the main actor; result surfaces in the Diagnostics page.
    func exportDiagnosticBundle() {
        guard !diagnosticExporting else { return }
        diagnosticExporting = true
        diagnosticExportPath = nil
        diagnosticExportError = nil

        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd-HHmmss"
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.zip]
        panel.nameFieldStringValue = "Alas-diagnostics-\(formatter.string(from: Date())).zip"
        panel.canCreateDirectories = true
        panel.begin { [weak self] response in
            guard let self else { return }
            guard response == .OK, let destination = panel.url else {
                self.diagnosticExporting = false
                return
            }
            let paths = self.paths
            let backend = self.settings.ocrBackend.rawValue
            Task.detached(priority: .userInitiated) {
                let entries = DiagnosticBundle.entries(paths: paths, ocrBackend: backend)
                do {
                    try DiagnosticBundle.writeZip(entries: entries, to: destination)
                    let attrs = try? FileManager.default.attributesOfItem(atPath: destination.path)
                    let bytes = (attrs?[.size] as? Int) ?? 0
                    await MainActor.run {
                        self.diagnosticExporting = false
                        self.diagnosticExportPath = destination.path
                        ShellLog.shared.info(.lifecycle, "diagnostic bundle exported", fields: ["bytes": String(bytes)])
                        NSWorkspace.shared.activateFileViewerSelecting([destination])
                    }
                } catch {
                    let message = String(describing: error)
                    await MainActor.run {
                        self.diagnosticExporting = false
                        self.diagnosticExportError = message
                        ShellLog.shared.error(.lifecycle, "diagnostic bundle export failed", fields: ["error": message])
                    }
                }
            }
        }
    }

    func revealCrashReports() {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/DiagnosticReports", isDirectory: true)
        NSWorkspace.shared.open(dir)
    }

    /// Dev-only: inject synthetic ANSI/CJK log lines to exercise the terminal
    /// ring buffer and batching path. Used by the debug menu item and by the
    /// `ALAS_DEV_STRESS_LOGS=1` environment flag in the dev profile.
    func injectSyntheticLogs(count: Int = 5000) {
        let colors = [
            "\u{1B}[1;31m",
            "\u{1B}[38;5;214m",
            "\u{1B}[38;2;100;200;255m",
            "\u{1B}[32m",
            "\u{1B}[38;5;39m",
        ]
        let timestamp = Self.isoNow()
        let instance = selectedInstance
        for index in 0..<count {
            let color = colors[index % colors.count]
            let level: String
            if index % 97 == 0 {
                level = "ERROR"
            } else if index % 13 == 0 {
                level = "WARNING"
            } else {
                level = "INFO"
            }
            var ansi = "\(color)┌─ [\(String(format: "%05d", index))] 碧蓝航线 调度器 ─ 配置校验 │ 进度 \(index % 100)% ─┐\u{1B}[0m"
            if level == "WARNING" {
                ansi += " \u{1B}[33m重试中\u{1B}[0m"
            }
            if level == "ERROR" {
                ansi += " \u{1B}[1;31m请求人工接管\u{1B}[0m log/error/20261227120000/error.png"
            }
            let errorDir = level == "ERROR" ? "log/error/20261227120000" : nil
            let line = LogLine(
                seq: logStore.nextFallbackSeq(),
                instance: instance,
                timestamp: timestamp,
                ansi: ansi,
                levelRaw: level,
                errorDir: errorDir
            )
            logStore.append(line)
        }
    }

    // MARK: i18n helpers

    func localizedTaskName(_ task: String) -> String {
        if case .object(let taskTable)? = i18n["Task"],
           case .object(let entry)? = taskTable[task],
           case .string(let name)? = entry["name"],
           !name.isEmpty {
            return name
        }
        return task
    }

    func localizedMenuName(_ menu: String) -> String {
        if case .object(let menuTable)? = i18n["Menu"],
           case .object(let entry)? = menuTable[menu],
           case .string(let name)? = entry["name"],
           !name.isEmpty {
            return name
        }
        return menu
    }

    func localizedGroupInfo(_ group: String) -> (name: String?, help: String?) {
        guard case .object(let table)? = i18n[group],
              case .object(let info)? = table["_info"] else {
            return (nil, nil)
        }
        let name: String? = { if case .string(let value)? = info["name"] { return value }; return nil }()
        let help: String? = { if case .string(let value)? = info["help"] { return value }; return nil }()
        return (name, help)
    }

    func localizedField(_ group: String, _ field: String) -> (name: String?, help: String?) {
        guard case .object(let table)? = i18n[group],
              case .object(let entry)? = table[field] else {
            return (nil, nil)
        }
        let name: String? = { if case .string(let value)? = entry["name"] { return value }; return nil }()
        let help: String? = { if case .string(let value)? = entry["help"] { return value }; return nil }()
        return (name, help)
    }

    func localizedOptionLabel(_ key: String) -> String? {
        guard case .object(let translated)? = i18n["True"],
              case .string(let label)? = translated[key] else {
            return nil
        }
        return label
    }

    /// Option display label stored next to `name`/`help` inside a group's
    /// field entry, e.g. `i18n["Emulator"]["PackageName"]["auto"]`.
    func localizedFieldOption(_ group: String, _ field: String, optionKey: String) -> String? {
        guard case .object(let table)? = i18n[group],
              case .object(let entry)? = table[field],
              case .string(let label)? = entry[optionKey],
              !label.isEmpty else {
            return nil
        }
        return label
    }

    // MARK: Helpers

    static func describe(_ error: Error) -> String {
        if let localized = error as? LocalizedError, let message = localized.errorDescription, !message.isEmpty {
            return message
        }
        return String(describing: error)
    }

    static func isoNow() -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: Date())
    }
}
