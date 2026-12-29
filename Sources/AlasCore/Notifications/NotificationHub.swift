import Foundation

/// Dual-channel notification hub (parity with `src/notify.rs` + tray wiring):
///
/// - **Scheduler death**: primary signal is the liveness flip with 2-scan
///   persistence (`2` consecutive dead scans), plus the authoritative state
///   `1 → 3` transition. An episode latch prevents re-firing for the same
///   episode until the scheduler is observed alive again or the backend stops.
/// - **Task completion**: `Scheduler.NextRun` moved forward between polls.
/// - **Emulator incidents**: Died / CrashRevived / CrashHalt / Stuck from
///   `EmulatorFleet`.
///
/// Detector state (dead streak, latch, previous liveness/state/tasks) is
/// persisted atomically to `<AppPaths.stateDir>/notification_state.json` (or
/// an injected path) so restart blips never lose a death episode. The hub
/// publishes platform-neutral `NotificationIntent`s to an injectable
/// presenter and can relay them via `POST /api/v1/notify` (OnePush).
public actor NotificationHub {
    public static let stateFileName = "notification_state.json"

    public let stateFile: URL
    private let now: @Sendable () -> Date
    private let presenter: (any NotificationPresenting)?
    private let relayClient: (any OnePushRelaySending)?
    private var state: NotificationHubState

    public init(
        paths: AppPaths = AppPaths(),
        stateFile: URL? = nil,
        now: @escaping @Sendable () -> Date = { Date() },
        presenter: (any NotificationPresenting)? = nil,
        relayClient: (any OnePushRelaySending)? = nil
    ) {
        self.stateFile = stateFile ?? paths.stateDir.appendingPathComponent(Self.stateFileName)
        self.now = now
        self.presenter = presenter
        self.relayClient = relayClient
        self.state = Self.loadState(from: stateFile ?? paths.stateDir.appendingPathComponent(Self.stateFileName))
    }

    public static func defaultStateFile(paths: AppPaths = AppPaths()) -> URL {
        paths.stateDir.appendingPathComponent(stateFileName)
    }

    // MARK: State persistence / inspection

    private static func loadState(from url: URL) -> NotificationHubState {
        guard let loaded = try? AtomicFile.readJSON(NotificationHubState.self, from: url) else {
            return NotificationHubState()
        }
        var normalized = loaded
        normalized.deadStreak = max(0, min(255, normalized.deadStreak))
        return normalized
    }

    private func persistState() {
        // Best effort: a disk failure must not break notification detection
        // or crash the poller (matching Rust's warn-and-continue persistence).
        _ = try? AtomicFile.writeJSON(state, to: stateFile)
    }

    public func currentState() -> NotificationHubState {
        state
    }

    /// Force a reload from disk (useful after external edits/tests).
    public func reloadState() {
        state = Self.loadState(from: stateFile)
    }

    // MARK: Delivery helpers

    private func makeIntent(
        body: String,
        level: NotificationLevel,
        viewTarget: NotificationViewTarget,
        event: NotificationEventKind
    ) -> NotificationIntent {
        NotificationIntent(
            title: NotificationIntent.defaultTitle,
            body: body,
            level: level,
            viewTarget: viewTarget,
            event: event,
            createdAt: now()
        )
    }

    private func deliver(_ intents: [NotificationIntent]) async -> [NotificationIntent] {
        guard let presenter else { return intents }
        for intent in intents {
            await presenter.present(intent)
        }
        return intents
    }

    // MARK: Scheduler death detection

    /// Feed one scheduler poll. Persists detector state and returns (and
    /// presents) at most one death notification per episode.
    @discardableResult
    public func observeScheduler(
        _ observation: SchedulerObservation,
        settings: AppSettings
    ) async -> [NotificationIntent] {
        let stateDied = NotificationLogic.deathByState(
            previous: state.lastLifecycleState,
            current: observation.lifecycleState
        )
        var deadStreak = state.deadStreak
        var deathNotified = state.deathNotified
        let died = NotificationLogic.deathNotifyDecision(
            previousAlive: state.lastAlive,
            nowAlive: observation.alive,
            gatesOK: observation.gatesOK,
            backendRunning: observation.backendRunning,
            stateDied: stateDied,
            deadStreak: &deadStreak,
            deathNotified: &deathNotified
        )
        state.deadStreak = deadStreak
        state.deathNotified = deathNotified
        state.lastAlive = observation.alive
        state.lastLifecycleState = observation.lifecycleState
        persistState()

        guard died, NotificationLogic.shouldNotify(.schedulerDeath, settings: settings) else {
            return []
        }
        let body = NotificationTemplates.schedulerDeathBody(
            name: observation.instanceName,
            language: settings.language
        )
        let intent = makeIntent(
            body: body,
            level: .error,
            viewTarget: .overview,
            event: .schedulerDeath
        )
        return await deliver([intent])
    }

    // MARK: Task completion detection

    /// Feed the current task list. First observation establishes a baseline
    /// (no events). Persists the snapshot.
    @discardableResult
    public func observeTasks(
        _ tasks: [NotificationTaskState],
        settings: AppSettings
    ) async -> [NotificationIntent] {
        let previous = state.lastTasks
        state.lastTasks = tasks
        persistState()
        guard let previous else { return [] }
        let completed = NotificationLogic.diffTasks(previous: previous, current: tasks)
        guard NotificationLogic.shouldNotify(.taskComplete, settings: settings) else {
            return []
        }
        var intents: [NotificationIntent] = []
        for task in completed {
            let body = NotificationTemplates.taskCompleteBody(
                name: task.name,
                nextRun: task.nextRun ?? "",
                language: settings.language
            )
            intents.append(makeIntent(
                body: body,
                level: .info,
                viewTarget: .overview,
                event: .taskComplete
            ))
        }
        return await deliver(intents)
    }

    // MARK: Emulator incident notifications

    /// Feed one fleet event (`Died` / `CrashRevived` / `CrashHalt` / `Stuck`).
    @discardableResult
    public func handleEmulatorEvent(
        _ event: EmuEvent,
        settings: AppSettings
    ) async -> [NotificationIntent] {
        await handleEmulatorIncident(avd: event.avd, incident: event.incident, settings: settings)
    }

    @discardableResult
    public func handleEmulatorIncident(
        avd: String,
        incident: EmuIncident,
        settings: AppSettings
    ) async -> [NotificationIntent] {
        guard NotificationLogic.shouldNotify(.emulatorIncident, settings: settings) else {
            return []
        }
        let body = NotificationTemplates.emulatorBody(
            name: avd,
            incident: incident.asStr,
            language: settings.language
        )
        let intent = makeIntent(
            body: body,
            level: NotificationTemplates.level(for: incident),
            viewTarget: .emulators,
            event: .emulatorIncident
        )
        return await deliver([intent])
    }

    // MARK: OnePush relay

    /// Relay intents through the bridge (`POST /api/v1/notify`). Honest
    /// no-op when disabled or when the OnePush config has no provider: no
    /// network call is made and the outcome reports `pushed=false,
    /// configured=false`.
    public func relay(
        intents: [NotificationIntent],
        settings: AppSettings,
        onepushConfigText: String?,
        instance: String? = nil
    ) async -> [OnePushRelayDelivery] {
        var deliveries: [OnePushRelayDelivery] = []
        let enabled = settings.notifyEnabled && settings.notifyOnepush
        let configured = OnePushConfig.isConfigured(onepushConfigText)
        for intent in intents {
            let payload = OnePushRelay.payload(for: intent, instance: instance)
            let outcome: OnePushRelayOutcome
            if !enabled {
                outcome = .skippedDisabled
            } else if !configured {
                outcome = .skippedUnconfigured
            } else if intent.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                outcome = .skippedEmptyContent
            } else if let relayClient {
                do {
                    let response = try await relayClient.sendRelay(payload.request)
                    if response.ok {
                        outcome = .sent(OnePushSendResult(
                            pushed: response.pushed,
                            configured: response.configured,
                            instance: response.instance
                        ))
                    } else {
                        outcome = .failed("bridge-not-ok")
                    }
                } catch {
                    outcome = .failed(String(describing: error))
                }
            } else {
                outcome = .failed("relay-client-unavailable")
            }
            deliveries.append(OnePushRelayDelivery(payload: payload, outcome: outcome))
        }
        return deliveries
    }
}
