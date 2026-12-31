import Foundation

/// Idle-window criteria for the headless-AVD uptime guardian. Conservative by
/// construction: anything uncertain (unparsable `next_run`) counts as busy.
public enum EmulatorIdlePolicy {
    /// Minimum distance from now to the nearest scheduled task.
    public static let scheduleHeadroom: TimeInterval = 15 * 60
    /// Consecutive quiet refresh ticks (~15s each) required before acting.
    public static let requiredQuietTicks = 2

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
