import Foundation

/// Log/error-screenshot retention service (parity with `src/log_cleanup.rs`,
/// architecture §6.1/§6.2): scans `~/Library/Logs/Alas(-Dev)/` via `AppPaths`,
/// enforces the days-then-GB budget, and schedules a first pass 30s after
/// launch followed by one pass every 6 hours.
///
/// Pure scanning/policy lives in `LogRetentionCore.swift`; this actor owns the
/// injectable clock/sleeper, dynamic budgets and the background loop.
public actor LogRetentionService {
    /// First pass delay after start.
    public static let startupDelay: TimeInterval = 30
    /// Interval between enforcement passes.
    public static let interval: TimeInterval = 6 * 3600

    public let logRoot: URL
    private let settingsProvider: (@Sendable () -> AppSettings)?
    private let now: @Sendable () -> Date
    private let sleeper: @Sendable (TimeInterval) async throws -> Void

    private var budgets: LogRetentionBudgets
    private var runTask: Task<Void, Never>?
    private var runGeneration: UUID?
    public private(set) var lastReport: LogCleanupReport?

    /// `logRoot` defaults to `paths.logsRoot` (`~/Library/Logs/Alas(-Dev)/`).
    /// Budgets default from `AppSettings` (`logRetentionDays` /
    /// `logSizeLimitGB`) read through `settingsProvider` (re-read each
    /// scheduled pass, so settings edits apply within one cycle).
    public init(
        paths: AppPaths = AppPaths(),
        logRoot: URL? = nil,
        settingsProvider: (@Sendable () -> AppSettings)? = nil,
        budgets: LogRetentionBudgets? = nil,
        now: @escaping @Sendable () -> Date = { Date() },
        sleeper: @escaping @Sendable (TimeInterval) async throws -> Void = { seconds in
            try await LogRetentionService.defaultSleeper(seconds)
        }
    ) {
        self.logRoot = logRoot ?? paths.logsRoot
        let provider: (@Sendable () -> AppSettings)?
        if let settingsProvider {
            provider = settingsProvider
        } else if budgets == nil {
            let store = AppSettingsStore(paths: paths)
            provider = { store.load() }
        } else {
            provider = nil
        }
        self.settingsProvider = provider
        if let budgets {
            self.budgets = budgets
        } else {
            let settings = provider?() ?? AppSettings.defaults(profile: paths.profile)
            self.budgets = LogRetentionBudgets(settings: settings)
        }
        self.now = now
        self.sleeper = sleeper
    }

    public static func defaultSleeper(_ seconds: TimeInterval) async throws {
        guard seconds > 0 else { return }
        try await Task.sleep(nanoseconds: UInt64(min(seconds, 86_400 * 30) * 1_000_000_000))
    }

    // MARK: Budgets

    public func currentBudgets() -> LogRetentionBudgets {
        budgets
    }

    /// Update the active budget (Settings UI). `0` disables that dimension.
    public func updateBudgets(days: Int, sizeLimitGB: Double) {
        budgets = LogRetentionBudgets(days: max(0, days), sizeLimitGB: sizeLimitGB > 0 ? sizeLimitGB : 0)
    }

    public func updateBudgets(_ budgets: LogRetentionBudgets) {
        updateBudgets(days: budgets.days, sizeLimitGB: budgets.sizeLimitGB)
    }

    /// Re-read `logRetentionDays` / `logSizeLimitGB` from `AppSettings`.
    public func reloadBudgetsFromSettings() {
        guard let settingsProvider else { return }
        budgets = LogRetentionBudgets(settings: settingsProvider())
    }

    // MARK: Dry-run plan / execute

    /// Scan + apply the pure prune policy without deleting anything.
    public func plan() -> LogRetentionPlan {
        let active = budgets
        let timestamp = now()
        guard !active.bothDisabled else {
            return LogRetentionPlan(
                budgets: active,
                entries: [],
                scannedEntries: [],
                plannedBytes: 0,
                scannedBytes: 0
            )
        }
        let entries = LogRetentionScanner.scan(logRoot: logRoot, now: timestamp)
        let planned = prunePlan(
            entries: entries,
            retentionDays: UInt64(max(0, active.days)),
            sizeLimitGB: active.sizeLimitGB > 0 ? active.sizeLimitGB : 0
        )
        return LogRetentionPlan(
            budgets: active,
            entries: planned,
            scannedEntries: entries,
            plannedBytes: planned.reduce(0) { $0 + $1.sizeBytes },
            scannedBytes: entries.reduce(0) { $0 + $1.sizeBytes }
        )
    }

    /// Dry-run report (same shape as `cleanNow`, `deleted` always empty).
    public func dryRun() -> LogCleanupReport {
        let plan = plan()
        return LogCleanupReport(
            budgets: plan.budgets,
            planned: plan.entries,
            plannedBytes: plan.plannedBytes,
            deleted: [],
            deletedBytes: 0,
            failedPaths: [],
            timestamp: now(),
            dryRun: true
        )
    }

    /// One enforcement pass. Returns planned vs actually deleted items/bytes.
    /// A failed removal is skipped (the next cycle retries); matching entries
    /// are removed whole (error dirs recursively, flat logs unlinked) and no
    /// non-matching path is ever touched.
    @discardableResult
    public func cleanNow() -> LogCleanupReport {
        let active = budgets
        let timestamp = now()
        guard !active.bothDisabled else {
            let report = LogCleanupReport(
                budgets: active,
                planned: [],
                plannedBytes: 0,
                deleted: [],
                deletedBytes: 0,
                failedPaths: [],
                timestamp: timestamp,
                dryRun: false
            )
            lastReport = report
            return report
        }
        let entries = LogRetentionScanner.scan(logRoot: logRoot, now: timestamp)
        let planned = prunePlan(
            entries: entries,
            retentionDays: UInt64(max(0, active.days)),
            sizeLimitGB: active.sizeLimitGB > 0 ? active.sizeLimitGB : 0
        )
        let fileManager = FileManager.default
        var deleted: [LogRetentionEntry] = []
        var failed: [String] = []
        for entry in planned {
            let url = LogRetentionScanner.resolvedPath(for: entry, in: logRoot)
            do {
                try fileManager.removeItem(at: url)
                deleted.append(entry)
            } catch {
                failed.append(entry.relPath)
            }
        }
        let report = LogCleanupReport(
            budgets: active,
            planned: planned,
            plannedBytes: planned.reduce(0) { $0 + $1.sizeBytes },
            deleted: deleted,
            deletedBytes: deleted.reduce(0) { $0 + $1.sizeBytes },
            failedPaths: failed,
            timestamp: timestamp,
            dryRun: false
        )
        lastReport = report
        return report
    }

    // MARK: Scheduling

    public var isRunning: Bool { runTask != nil }

    /// Start the background loop: first pass after `startupDelay` (30s), then
    /// one pass every `interval` (6h). Idempotent while already running.
    public func start() {
        guard runTask == nil else { return }
        let id = UUID()
        runGeneration = id
        let startup = Self.startupDelay
        let interval = Self.interval
        let sleeper = self.sleeper
        runTask = Task { [weak self] in
            do {
                try await sleeper(startup)
            } catch {
                await self?.loopFinished(id)
                return
            }
            while !Task.isCancelled {
                guard let self else { break }
                await self.runScheduledPass()
                if Task.isCancelled { break }
                do {
                    try await sleeper(interval)
                } catch {
                    break
                }
            }
            await self?.loopFinished(id)
        }
    }

    public func stop() {
        runTask?.cancel()
        runTask = nil
        runGeneration = nil
    }

    private func loopFinished(_ id: UUID) {
        if runGeneration == id {
            runTask = nil
            runGeneration = nil
        }
    }

    private func runScheduledPass() {
        if let settingsProvider {
            budgets = LogRetentionBudgets(settings: settingsProvider())
        }
        _ = cleanNow()
    }
}
