import Foundation

// MARK: - Models

/// One prunable item, already resolved to an age and a size.
public struct LogRetentionEntry: Sendable, Equatable, Codable {
    /// Display/delete key (`file.txt` or `error/<ts>`).
    public let relPath: String
    /// Days old per the entry's own FILENAME date (never mtime).
    public let daysOld: UInt64
    public let sizeBytes: UInt64
    /// Error-screenshot dirs are removed recursively; txt files are unlinked.
    public let isDir: Bool

    public init(relPath: String, daysOld: UInt64, sizeBytes: UInt64, isDir: Bool) {
        self.relPath = relPath
        self.daysOld = daysOld
        self.sizeBytes = sizeBytes
        self.isDir = isDir
    }
}

/// User-settable retention budget: days AND gigabytes; `0` disables that
/// dimension (matches Rust `log_retention_days` / `log_size_limit_gb`).
public struct LogRetentionBudgets: Sendable, Equatable, Codable {
    public var days: Int
    public var sizeLimitGB: Double

    public init(days: Int = 14, sizeLimitGB: Double = 5.0) {
        self.days = days
        self.sizeLimitGB = sizeLimitGB
    }

    public init(settings: AppSettings) {
        self.days = max(0, settings.logRetentionDays)
        self.sizeLimitGB = settings.logSizeLimitGB > 0 ? settings.logSizeLimitGB : 0
    }

    public var ageDisabled: Bool { days <= 0 }
    public var sizeDisabled: Bool { sizeLimitGB <= 0 }
    public var bothDisabled: Bool { ageDisabled && sizeDisabled }
}

/// Dry-run plan: all matching entries + which ones would be deleted.
public struct LogRetentionPlan: Sendable, Equatable {
    public let budgets: LogRetentionBudgets
    /// Entries the policy selects for deletion, in deletion order.
    public let entries: [LogRetentionEntry]
    /// All matching entries found by the scan (before pruning).
    public let scannedEntries: [LogRetentionEntry]
    public let plannedBytes: UInt64
    public let scannedBytes: UInt64

    public var plannedCount: Int { entries.count }
    public var scannedCount: Int { scannedEntries.count }

    public init(
        budgets: LogRetentionBudgets,
        entries: [LogRetentionEntry],
        scannedEntries: [LogRetentionEntry],
        plannedBytes: UInt64,
        scannedBytes: UInt64
    ) {
        self.budgets = budgets
        self.entries = entries
        self.scannedEntries = scannedEntries
        self.plannedBytes = plannedBytes
        self.scannedBytes = scannedBytes
    }
}

/// Result of one pass: planned vs actually deleted items and bytes.
public struct LogCleanupReport: Sendable, Equatable {
    public let budgets: LogRetentionBudgets
    public let planned: [LogRetentionEntry]
    public let plannedBytes: UInt64
    public let deleted: [LogRetentionEntry]
    public let deletedBytes: UInt64
    public let failedPaths: [String]
    public let timestamp: Date
    public let dryRun: Bool

    public var plannedCount: Int { planned.count }
    public var deletedCount: Int { deleted.count }

    public init(
        budgets: LogRetentionBudgets,
        planned: [LogRetentionEntry],
        plannedBytes: UInt64,
        deleted: [LogRetentionEntry],
        deletedBytes: UInt64,
        failedPaths: [String],
        timestamp: Date,
        dryRun: Bool
    ) {
        self.budgets = budgets
        self.planned = planned
        self.plannedBytes = plannedBytes
        self.deleted = deleted
        self.deletedBytes = deletedBytes
        self.failedPaths = failedPaths
        self.timestamp = timestamp
        self.dryRun = dryRun
    }
}

// MARK: - Filename-date parsing (pure)

public enum LogRetentionDate {
    /// Days since 1970-01-01 for a civil date (Howard Hinnant's algorithm).
    public static func daysFromCivil(year: Int64, month: Int64, day: Int64) -> Int64 {
        let y = year - (month <= 2 ? 1 : 0)
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let mp = (month + 9) % 12
        let doy = (153 * mp + 2) / 5 + day - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        return era * 146097 + doe - 719468
    }

    /// Parse `YYYY-MM-DD` (10 ASCII bytes) at the start of a name → civil day.
    public static func civilDaysFromPrefix(_ name: String) -> Int64? {
        let bytes = Array(name.utf8)
        guard bytes.count >= 10 else { return nil }
        guard bytes[4] == 45, bytes[7] == 45 else { return nil } // '-'
        for index in 0..<10 where index != 4 && index != 7 {
            guard bytes[index] >= 48, bytes[index] <= 57 else { return nil }
        }
        func digit(_ index: Int) -> Int64 {
            Int64(bytes[index] - 48)
        }
        let year = digit(0) * 1000 + digit(1) * 100 + digit(2) * 10 + digit(3)
        let month = digit(5) * 10 + digit(6)
        let day = digit(8) * 10 + digit(9)
        let monthDays: Int64
        switch month {
        case 2:
            let leap = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)
            monthDays = leap ? 29 : 28
        case 4, 6, 9, 11:
            monthDays = 30
        case 1, 3, 5, 7, 8, 10, 12:
            monthDays = 31
        default:
            return nil
        }
        guard day >= 1, day <= monthDays else { return nil }
        return daysFromCivil(year: year, month: month, day: day)
    }

    public static func todayCivilDays(now: Date) -> Int64 {
        let interval = now.timeIntervalSince1970
        guard interval >= 0 else { return 0 }
        return Int64(interval / 86_400)
    }

    /// Age in whole days from the filename date; future-dated names → `nil`.
    public static func daysOldFromPrefix(_ name: String, today: Int64) -> UInt64? {
        guard let days = civilDaysFromPrefix(name) else { return nil }
        let delta = today - days
        guard delta >= 0 else { return nil }
        return UInt64(delta)
    }
}

// MARK: - Pure policy

/// Which entries the policy deletes. Pure. Exact parity with `prune_plan`:
/// - Age pass: `days_old > retention_days` (0 disables).
/// - Size pass: after the age pass, delete oldest-first until the remaining
///   total fits the budget (0 disables); ties break by path deterministically.
public func prunePlan(
    entries: [LogRetentionEntry],
    retentionDays: UInt64,
    sizeLimitGB: Double
) -> [LogRetentionEntry] {
    var deleted: [LogRetentionEntry] = []
    var kept: [LogRetentionEntry] = []
    for entry in entries {
        if retentionDays != 0 && entry.daysOld > retentionDays {
            deleted.append(entry)
        } else {
            kept.append(entry)
        }
    }
    if sizeLimitGB > 0 {
        let limitBytes = sizeLimitGB * 1024.0 * 1024.0 * 1024.0
        var total = kept.reduce(0.0) { $0 + Double($1.sizeBytes) }
        if total > limitBytes {
            kept.sort { lhs, rhs in
                if lhs.daysOld != rhs.daysOld { return lhs.daysOld < rhs.daysOld }
                return lhs.relPath > rhs.relPath
            }
            while total > limitBytes {
                guard let victim = kept.popLast() else { break }
                total -= Double(victim.sizeBytes)
                deleted.append(victim)
            }
        }
    }
    return deleted
}

// MARK: - Scanner

public enum LogRetentionScanner {
    /// Recursive byte size; unreadable entries count 0, symlinks are not
    /// followed. An unmeasurable dir must not block pruning the rest.
    public static func directorySize(at url: URL, fileManager: FileManager = .default) -> UInt64 {
        guard
            let values = try? url.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey]),
            values.isSymbolicLink != true,
            values.isDirectory == true
        else {
            return 0
        }
        guard let names = try? fileManager.contentsOfDirectory(atPath: url.path) else { return 0 }
        var total: UInt64 = 0
        for name in names {
            let child = url.appendingPathComponent(name)
            guard let childValues = try? child.resourceValues(forKeys: [
                .isSymbolicLinkKey,
                .isDirectoryKey,
                .isRegularFileKey,
                .fileSizeKey,
            ]), childValues.isSymbolicLink != true else {
                continue
            }
            if childValues.isDirectory == true {
                total &+= directorySize(at: child, fileManager: fileManager)
            } else if childValues.isRegularFile == true {
                total &+= UInt64(max(0, childValues.fileSize ?? 0))
            }
        }
        return total
    }

    /// Scan `logRoot` and build the entry set. Strictly matches:
    /// - flat files `YYYY-MM-DD_<instance>.txt` dated by filename prefix;
    /// - directories `error/<ts>/` dated by the first dated inner filename.
    /// Everything else (and any entry whose filename carries no valid date)
    /// is preserved absolutely. mtime is NEVER consulted.
    public static func scan(logRoot: URL, now: Date, fileManager: FileManager = .default) -> [LogRetentionEntry] {
        let today = LogRetentionDate.todayCivilDays(now: now)
        var entries: [LogRetentionEntry] = []
        guard let rootEntries = try? fileManager.contentsOfDirectory(atPath: logRoot.path) else {
            return entries
        }
        for name in rootEntries.sorted() {
            let url = logRoot.appendingPathComponent(name)
            guard let values = try? url.resourceValues(forKeys: [
                .isSymbolicLinkKey,
                .isDirectoryKey,
                .isRegularFileKey,
                .fileSizeKey,
            ]), values.isSymbolicLink != true else {
                continue
            }
            if values.isDirectory == true {
                guard name == "error" else { continue }
                guard let errorNames = try? fileManager.contentsOfDirectory(atPath: url.path) else {
                    continue
                }
                for dirName in errorNames.sorted() {
                    let errorDir = url.appendingPathComponent(dirName)
                    guard let dirValues = try? errorDir.resourceValues(forKeys: [
                        .isSymbolicLinkKey,
                        .isDirectoryKey,
                    ]), dirValues.isSymbolicLink != true, dirValues.isDirectory == true else {
                        continue
                    }
                    guard let innerNames = try? fileManager.contentsOfDirectory(atPath: errorDir.path) else {
                        continue
                    }
                    // Date from the first dated inner filename. No mtime
                    // fallback: an undatable error dir is preserved.
                    var daysOld: UInt64?
                    for inner in innerNames.sorted() {
                        if let age = LogRetentionDate.daysOldFromPrefix(inner, today: today) {
                            daysOld = age
                            break
                        }
                    }
                    guard let daysOld else { continue }
                    entries.append(LogRetentionEntry(
                        relPath: "error/\(dirName)",
                        daysOld: daysOld,
                        sizeBytes: directorySize(at: errorDir, fileManager: fileManager),
                        isDir: true
                    ))
                }
            } else if values.isRegularFile == true {
                let bytes = Array(name.utf8)
                guard bytes.count > 15 else { continue }
                guard bytes[10] == 95 else { continue } // '_'
                guard
                    bytes[bytes.count - 4] == 46, // '.'
                    bytes[bytes.count - 3] == 116, // 't'
                    bytes[bytes.count - 2] == 120, // 'x'
                    bytes[bytes.count - 1] == 116 // 't'
                else {
                    continue
                }
                guard let daysOld = LogRetentionDate.daysOldFromPrefix(name, today: today) else {
                    continue
                }
                entries.append(LogRetentionEntry(
                    relPath: name,
                    daysOld: daysOld,
                    sizeBytes: UInt64(max(0, values.fileSize ?? 0)),
                    isDir: false
                ))
            }
        }
        return entries
    }

    /// Resolve a scanned entry's delete path under `logRoot`.
    public static func resolvedPath(for entry: LogRetentionEntry, in logRoot: URL) -> URL {
        if entry.isDir {
            let prefix = "error/"
            let dirName = entry.relPath.hasPrefix(prefix)
                ? String(entry.relPath.dropFirst(prefix.count))
                : entry.relPath
            return logRoot
                .appendingPathComponent("error", isDirectory: true)
                .appendingPathComponent(dirName, isDirectory: true)
        }
        return logRoot.appendingPathComponent(entry.relPath)
    }
}
