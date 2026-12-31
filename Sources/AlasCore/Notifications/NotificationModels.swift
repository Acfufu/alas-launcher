import Foundation

// MARK: - Notification intent model

/// Severity carried by a local notification intent for
/// `UNUserNotificationCenter` presentation.
public enum NotificationLevel: String, Codable, Sendable, Equatable {
    case info
    case warning
    case error
}

/// Where clicking the notification should take the user.
public enum NotificationViewTarget: String, Codable, Sendable, Equatable {
    case overview
    case emulators
}

/// Which detector produced the notification (also the settings gate key).
public enum NotificationEventKind: String, Codable, Sendable, Equatable {
    case schedulerDeath
    case taskComplete
    case emulatorIncident
}

/// A platform-neutral notification intent. `NotificationHub` produces these;
/// the app layer translates them into `UNUserNotificationCenter` requests
/// (title / body / level / view target) and optionally relays them through
/// OnePush.
public struct NotificationIntent: Sendable, Equatable, Identifiable, Codable {
    public static let defaultTitle = "ALAS"

    public let id: UUID
    public let title: String
    public let body: String
    public let level: NotificationLevel
    public let viewTarget: NotificationViewTarget
    public let event: NotificationEventKind
    public let createdAt: Date

    public init(
        id: UUID = UUID(),
        title: String = NotificationIntent.defaultTitle,
        body: String,
        level: NotificationLevel,
        viewTarget: NotificationViewTarget,
        event: NotificationEventKind,
        createdAt: Date
    ) {
        self.id = id
        self.title = title
        self.body = body
        self.level = level
        self.viewTarget = viewTarget
        self.event = event
        self.createdAt = createdAt
    }
}

// MARK: - Task tracking / persisted state

/// Minimal task identity persisted between polls for NextRun diffing.
public struct NotificationTaskState: Codable, Sendable, Equatable {
    public let name: String
    public let command: String
    /// `Scheduler.NextRun`; `nil` mirrors Rust `Option<String>` (`None`).
    public let nextRun: String?

    public init(name: String, command: String, nextRun: String?) {
        self.name = name
        self.command = command
        self.nextRun = nextRun
    }

    public init(name: String, task: SchedulerTask) {
        self.name = name
        self.command = task.command
        self.nextRun = task.nextRun
    }
}

/// Durable detector state, written atomically to
/// `<stateDir>/notification_state.json` (or an injected path).
public struct NotificationHubState: Codable, Sendable, Equatable {
    /// Consecutive dead liveness scans (Rust `u8`, saturated at 255).
    public var deadStreak: Int
    /// Episode latch: a death alert fired and has not yet been disarmed by
    /// observing the scheduler alive again or the backend stopping.
    public var deathNotified: Bool
    /// Previous scheduler liveness (`nil` = no observation).
    public var lastAlive: Bool?
    /// Previous scheduler lifecycle state (`1` running → `3` abnormal).
    public var lastLifecycleState: Int?
    /// Previous task list snapshot for NextRun diffing.
    public var lastTasks: [NotificationTaskState]?

    public init(
        deadStreak: Int = 0,
        deathNotified: Bool = false,
        lastAlive: Bool? = nil,
        lastLifecycleState: Int? = nil,
        lastTasks: [NotificationTaskState]? = nil
    ) {
        self.deadStreak = deadStreak
        self.deathNotified = deathNotified
        self.lastAlive = lastAlive
        self.lastLifecycleState = lastLifecycleState
        self.lastTasks = lastTasks
    }

    private enum CodingKeys: String, CodingKey {
        case deadStreak
        case deathNotified
        case lastAlive
        case lastLifecycleState
        case lastTasks
    }

    /// Tolerant decode: missing keys fall back to defaults so a partially
    /// written/older state file never crashes launch.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let rawStreak = try container.decodeIfPresent(Int.self, forKey: .deadStreak) ?? 0
        self.deadStreak = max(0, min(255, rawStreak))
        self.deathNotified = try container.decodeIfPresent(Bool.self, forKey: .deathNotified) ?? false
        self.lastAlive = try container.decodeIfPresent(Bool.self, forKey: .lastAlive)
        self.lastLifecycleState = try container.decodeIfPresent(Int.self, forKey: .lastLifecycleState)
        self.lastTasks = try container.decodeIfPresent([NotificationTaskState].self, forKey: .lastTasks)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(deadStreak, forKey: .deadStreak)
        try container.encode(deathNotified, forKey: .deathNotified)
        try container.encodeIfPresent(lastAlive, forKey: .lastAlive)
        try container.encodeIfPresent(lastLifecycleState, forKey: .lastLifecycleState)
        try container.encodeIfPresent(lastTasks, forKey: .lastTasks)
    }
}

// MARK: - Scheduler observation input

/// One scheduler poll's facts, supplied by the app wiring layer.
public struct SchedulerObservation: Sendable, Equatable {
    /// Process-tree liveness result; `nil` = no signal (conservative).
    public let alive: Bool?
    /// Upstream scheduler lifecycle state (`1` running, `3` abnormal, ...).
    public let lifecycleState: Int?
    /// Backend ourselves reachable/running.
    public let backendRunning: Bool
    /// Additional gates (e.g. instance selected) that should suppress
    /// liveness-flip alerts.
    public let gatesOK: Bool
    /// Instance name inserted into the death notification body.
    public let instanceName: String

    public init(
        alive: Bool? = nil,
        lifecycleState: Int? = nil,
        backendRunning: Bool = true,
        gatesOK: Bool = true,
        instanceName: String = "alas"
    ) {
        self.alive = alive
        self.lifecycleState = lifecycleState
        self.backendRunning = backendRunning
        self.gatesOK = gatesOK
        self.instanceName = instanceName
    }
}

// MARK: - Pure detection logic (parity with src/notify.rs)

public enum NotificationLogic {
    /// Two consecutive dead liveness scans are required to call it a death.
    public static let persistScans = 2

    /// Authoritative abnormal-death signal: running (1) → abnormal (3).
    public static func deathByState(previous: Int?, current: Int?) -> Bool {
        previous == 1 && current == 3
    }

    /// Liveness-flip death with 2-scan persistence.
    public static func livenessDeath(previousAlive: Bool?, nowAlive: Bool?, deadStreak: inout Int) -> Bool {
        if previousAlive == true, nowAlive == false {
            deadStreak = 1
        } else if previousAlive == false, nowAlive == false {
            if deadStreak > 0 {
                deadStreak = min(deadStreak + 1, 255)
            } else {
                deadStreak = 0
            }
        } else {
            deadStreak = 0
        }
        return deadStreak == persistScans
    }

    /// Episode latch: once fired, suppress until the scheduler is observed
    /// alive again or the backend is stopped; returns whether firing is
    /// currently allowed.
    public static func deathNotifyAllowed(
        nowAlive: Bool?,
        backendRunning: Bool,
        fired: inout Bool
    ) -> Bool {
        if fired {
            if nowAlive == true || !backendRunning {
                fired = false
            }
            return false
        }
        return true
    }

    /// Full death decision: latch + liveness persistence + state 1→3.
    public static func deathNotifyDecision(
        previousAlive: Bool?,
        nowAlive: Bool?,
        gatesOK: Bool,
        backendRunning: Bool,
        stateDied: Bool,
        deadStreak: inout Int,
        deathNotified: inout Bool
    ) -> Bool {
        let allowed = deathNotifyAllowed(
            nowAlive: nowAlive,
            backendRunning: backendRunning,
            fired: &deathNotified
        )
        var livenessDied = false
        if allowed && gatesOK {
            livenessDied = livenessDeath(previousAlive: previousAlive, nowAlive: nowAlive, deadStreak: &deadStreak)
        }
        let died = livenessDied || (allowed && stateDied)
        if died {
            deathNotified = true
        }
        return died
    }

    /// Task completion = `NextRun` moved forward (lexicographically, matching
    /// the `"YYYY-MM-DD HH:MM:SS"` format) for the same command between polls.
    public static func diffTasks(
        previous: [NotificationTaskState],
        current: [NotificationTaskState]
    ) -> [NotificationTaskState] {
        var completed: [NotificationTaskState] = []
        for previousTask in previous {
            guard let oldNext = previousTask.nextRun else { continue }
            guard let currentTask = current.first(where: { $0.command == previousTask.command }) else {
                continue
            }
            guard let newNext = currentTask.nextRun else { continue }
            if newNext > oldNext {
                completed.append(NotificationTaskState(
                    name: currentTask.name,
                    command: currentTask.command,
                    nextRun: newNext
                ))
            }
        }
        return completed
    }

    /// Settings gate matrix (master switch + per-event switch).
    public static func shouldNotify(_ kind: NotificationEventKind, settings: AppSettings) -> Bool {
        guard settings.notifyEnabled else { return false }
        switch kind {
        case .schedulerDeath:
            return settings.notifySchedulerDeath
        case .taskComplete:
            return settings.notifyTaskComplete
        case .emulatorIncident:
            return settings.notifyEmulatorEvents
        }
    }
}

// MARK: - Localized templates (parity with menu_model.rs)

public enum NotificationTemplates {
    public static let supportedLanguages = ["zh-CN", "zh-TW", "en-US", "ja-JP"]

    /// Unknown / `nil` language falls back to zh-CN, matching upstream.
    public static func resolvedLanguage(_ raw: String?) -> String {
        guard let raw, supportedLanguages.contains(raw) else { return "zh-CN" }
        return raw
    }

    public static func taskCompleteBody(name: String, nextRun: String, language: String?) -> String {
        let template: String
        switch resolvedLanguage(language) {
        case "zh-TW": template = "{name} 完成 · 下次 {next_time}"
        case "en-US": template = "{name} done · next {next_time}"
        case "ja-JP": template = "{name} 完了 · 次回 {next_time}"
        default: template = "{name} 完成 · 下次 {next_time}"
        }
        return template
            .replacingOccurrences(of: "{name}", with: name)
            .replacingOccurrences(of: "{next_time}", with: nextRun)
    }

    public static func schedulerDeathBody(name: String, language: String?) -> String {
        let template: String
        switch resolvedLanguage(language) {
        case "zh-TW": template = "調度器異常退出（{name}）"
        case "en-US": template = "Scheduler exited abnormally ({name})"
        case "ja-JP": template = "スケジューラーが異常終了しました（{name}）"
        default: template = "调度器异常退出（{name}）"
        }
        return template.replacingOccurrences(of: "{name}", with: name)
    }

    public static func emulatorBody(name: String, incident: String, language: String?) -> String {
        let template: String
        switch resolvedLanguage(language) {
        case "zh-TW": template = "模擬器事件（{name}）：{incident}"
        case "en-US": template = "Emulator incident ({name}): {incident}"
        case "ja-JP": template = "エミュレーターイベント（{name}）：{incident}"
        default: template = "模拟器事件（{name}）：{incident}"
        }
        return template
            .replacingOccurrences(of: "{name}", with: name)
            .replacingOccurrences(of: "{incident}", with: incident)
    }

    public static func level(for incident: EmuIncident) -> NotificationLevel {
        switch incident {
        case .crashHalt:
            return .error
        case .died, .stuck:
            return .warning
        case .crashRevived, .idleRestarted:
            return .info
        }
    }
}
