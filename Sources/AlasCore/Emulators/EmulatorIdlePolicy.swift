import Foundation

/// Trigger tier for the headless-AVD idle-restart guardian.
public enum EmulatorIdleRestartMode: String, Codable, Sendable, CaseIterable {
    /// Never auto-restart.
    case off
    /// Uptime-only: restart after `EmulatorFleetPolicy.idleRestartThreshold` (6h).
    case conservative
    /// Cumulative ALAS-active ≥ 60 min, with the 6h uptime fallback.
    case standard
    /// Cumulative ALAS-active ≥ 30 min, with the 6h uptime fallback.
    case aggressive

    public var isEnabled: Bool { self != .off }

    /// Cumulative ALAS-active seconds required before an idle restart;
    /// `nil` = uptime-only mode.
    public var activeThreshold: TimeInterval? {
        switch self {
        case .off, .conservative: return nil
        case .standard: return 60 * 60
        case .aggressive: return 30 * 60
        }
    }
}

/// Idle-window criteria for the headless-AVD uptime guardian. Conservative by
/// construction: anything uncertain (unparsable `next_run`) counts as busy.
public enum EmulatorIdlePolicy {
    /// Minimum distance from now to the nearest scheduled task.
    public static let scheduleHeadroom: TimeInterval = 15 * 60
    /// Consecutive quiet refresh ticks (~15s each) required before acting.
    public static let requiredQuietTicks = 2
    /// Cap on wall-clock delta credited to one activity sample (guards against
    /// sleep/wake or stalled-tick gaps being counted as ALAS activity).
    public static let activitySampleCap: TimeInterval = 60

    /// Whether the scheduler has nothing running, nothing due, and no task
    /// starting within `headroom`. A `nil` snapshot (no scheduler data, e.g.
    /// engine offline) counts as quiet. `next_run` uses ALAS's local-naive
    /// `%Y-%m-%d %H:%M:%S` format; an unparsable value is treated as busy.
    public static func isScheduleQuiet(
        scheduler: SchedulerSnapshot?,
        now: Date,
        headroom: TimeInterval = scheduleHeadroom
    ) -> Bool {
        guard let scheduler else { return true }
        if scheduler.current != nil { return false }
        if !scheduler.pending.isEmpty { return false }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        for task in scheduler.waiting {
            let text = task.nextRun.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let date = formatter.date(from: text) else { return false }
            if date.timeIntervalSince(now) < headroom { return false }
        }
        return true
    }
}
