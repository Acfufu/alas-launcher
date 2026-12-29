import XCTest
@testable import AlasCore

private func utcDate(_ year: Int64, _ month: Int64, _ day: Int64, hour: Int = 0) -> Date {
    let days = LogRetentionDate.daysFromCivil(year: year, month: month, day: day)
    return Date(timeIntervalSince1970: Double(days) * 86_400 + Double(hour * 3600))
}

private let fixedNow = utcDate(2026, 12, 27, hour: 1)

@discardableResult
private func makeLogFile(_ root: URL, _ relativePath: String, bytes: Int) throws -> URL {
    let url = root.appendingPathComponent(relativePath)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(repeating: 0x41, count: bytes).write(to: url)
    return url
}

private func setMtime(_ url: URL, _ date: Date) throws {
    try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
}

private func entriesByPath(_ entries: [LogRetentionEntry]) -> [String: LogRetentionEntry] {
    Dictionary(uniqueKeysWithValues: entries.map { ($0.relPath, $0) })
}

private func logDaysOld(_ dateString: String, today: Int64 = LogRetentionDate.todayCivilDays(now: fixedNow)) -> UInt64 {
    return UInt64(today - LogRetentionDate.civilDaysFromPrefix(dateString)!)
}

private actor SleepProbe {
    private(set) var intervals: [TimeInterval] = []
    private(set) var fileExistsAtFirstSleep: Bool?
    private(set) var fileExistsAtSecondSleep: Bool?
    private let filePath: String

    init(filePath: String) {
        self.filePath = filePath
    }

    func record(_ seconds: TimeInterval) -> Int {
        let call = intervals.count
        intervals.append(seconds)
        let exists = FileManager.default.fileExists(atPath: filePath)
        if call == 0 { fileExistsAtFirstSleep = exists }
        if call == 1 { fileExistsAtSecondSleep = exists }
        return call
    }

    func snapshot() -> (intervals: [TimeInterval], first: Bool?, second: Bool?) {
        (intervals, fileExistsAtFirstSleep, fileExistsAtSecondSleep)
    }
}

final class LogRetentionServiceTests: XCTestCase {
    // MARK: Pure date parsing

    func testDaysFromCivilKnownDates() {
        XCTAssertEqual(LogRetentionDate.daysFromCivil(year: 1970, month: 1, day: 1), 0)
        XCTAssertEqual(LogRetentionDate.daysFromCivil(year: 1970, month: 1, day: 2), 1)
        XCTAssertEqual(LogRetentionDate.daysFromCivil(year: 1969, month: 12, day: 31), -1)
        XCTAssertEqual(LogRetentionDate.daysFromCivil(year: 2000, month: 1, day: 1), 10957)
        XCTAssertEqual(LogRetentionDate.daysFromCivil(year: 2024, month: 2, day: 29), 19782)
        XCTAssertEqual(LogRetentionDate.daysFromCivil(year: 2024, month: 3, day: 1), 19783)
        XCTAssertEqual(LogRetentionDate.daysFromCivil(year: 2025, month: 1, day: 1), 20089)
    }

    func testCivilDaysFromPrefixValidation() {
        XCTAssertEqual(
            LogRetentionDate.civilDaysFromPrefix("2026-12-27_Alas.txt"),
            LogRetentionDate.daysFromCivil(year: 2026, month: 12, day: 27)
        )
        XCTAssertNotNil(LogRetentionDate.civilDaysFromPrefix("2024-02-29_bisect.txt"))
        XCTAssertNil(LogRetentionDate.civilDaysFromPrefix("2023-02-29_notleap.txt"))
        XCTAssertNil(LogRetentionDate.civilDaysFromPrefix("2024-02-30_bad.txt"))
        XCTAssertNil(LogRetentionDate.civilDaysFromPrefix("2024-13-01_bad.txt"))
        XCTAssertNil(LogRetentionDate.civilDaysFromPrefix("2024-00-10_bad.txt"))
        XCTAssertNil(LogRetentionDate.civilDaysFromPrefix("2024-04-31_bad.txt"))
        XCTAssertNil(LogRetentionDate.civilDaysFromPrefix("2026-12-2_short.txt"))
        XCTAssertNil(LogRetentionDate.civilDaysFromPrefix("2026/12/27_wrongsep.txt"))
        XCTAssertNil(LogRetentionDate.civilDaysFromPrefix("20x6-12-27_letter.txt"))
        // exact 10-byte prefix is valid (no trailing underscore needed)
        XCTAssertNotNil(LogRetentionDate.civilDaysFromPrefix("2026-12-27"))
        XCTAssertNotNil(LogRetentionDate.civilDaysFromPrefix("2026-12-27_日本.txt"))
        XCTAssertEqual(LogRetentionDate.civilDaysFromPrefix("2026-12-27_Alas.txt"), LogRetentionDate.civilDaysFromPrefix("2026-12-27_other.txt"))
    }

    func testCivilDaysFromPrefixAcceptsExactlyTenBytes() {
        XCTAssertNotNil(LogRetentionDate.civilDaysFromPrefix("2026-12-27"))
        XCTAssertNil(LogRetentionDate.civilDaysFromPrefix("2026-12-2"))
        XCTAssertNotNil(LogRetentionDate.civilDaysFromPrefix("2026-12-27日"))
    }

    func testTodayCivilDaysAndDaysOld() {
        XCTAssertEqual(LogRetentionDate.todayCivilDays(now: Date(timeIntervalSince1970: 0)), 0)
        XCTAssertEqual(LogRetentionDate.todayCivilDays(now: Date(timeIntervalSince1970: 86_399)), 0)
        XCTAssertEqual(LogRetentionDate.todayCivilDays(now: Date(timeIntervalSince1970: 86_400)), 1)
        XCTAssertEqual(LogRetentionDate.todayCivilDays(now: Date(timeIntervalSince1970: -5)), 0)
        let today = LogRetentionDate.todayCivilDays(now: fixedNow)
        XCTAssertEqual(LogRetentionDate.daysOldFromPrefix("2026-12-27_x.txt", today: today), 0)
        XCTAssertEqual(LogRetentionDate.daysOldFromPrefix("2026-12-26_x.txt", today: today), 1)
        XCTAssertEqual(LogRetentionDate.daysOldFromPrefix("2026-12-20_x.txt", today: today), 7)
        XCTAssertNil(LogRetentionDate.daysOldFromPrefix("2026-12-28_future.txt", today: today))
        XCTAssertNil(LogRetentionDate.daysOldFromPrefix("not-a-date_x.txt", today: today))
    }

    // MARK: Pure prune policy

    func testPrunePlanAgeBoundaryAndZeroDisables() {
        let entries = [
            LogRetentionEntry(relPath: "zero.txt", daysOld: 0, sizeBytes: 10, isDir: false),
            LogRetentionEntry(relPath: "day14.txt", daysOld: 14, sizeBytes: 10, isDir: false),
            LogRetentionEntry(relPath: "day15.txt", daysOld: 15, sizeBytes: 10, isDir: false),
            LogRetentionEntry(relPath: "day200.txt", daysOld: 200, sizeBytes: 10, isDir: false),
        ]
        let planned = prunePlan(entries: entries, retentionDays: 14, sizeLimitGB: 0)
        XCTAssertEqual(planned.map(\.relPath), ["day15.txt", "day200.txt"])
        XCTAssertEqual(prunePlan(entries: entries, retentionDays: 15, sizeLimitGB: 0).map(\.relPath), ["day200.txt"])

        // 0 days disables the age pass; 0 GB disables the size pass.
        XCTAssertEqual(prunePlan(entries: entries, retentionDays: 0, sizeLimitGB: 0), [])
        XCTAssertEqual(prunePlan(entries: entries, retentionDays: 14, sizeLimitGB: -1), [
            entries[2], entries[3],
        ])
    }

    func testPrunePlanSizeOldestFirstAndPathTieBreak() {
        let entries = [
            LogRetentionEntry(relPath: "a", daysOld: 5, sizeBytes: 400, isDir: false),
            LogRetentionEntry(relPath: "b", daysOld: 5, sizeBytes: 400, isDir: false),
            LogRetentionEntry(relPath: "c", daysOld: 5, sizeBytes: 400, isDir: false),
        ]
        let tinyLimitGB = 800.0 / (1024.0 * 1024.0 * 1024.0)
        // All equal age: deterministic tie order deletes path-ascending.
        let tieDeleted = prunePlan(entries: entries, retentionDays: 0, sizeLimitGB: tinyLimitGB)
        XCTAssertEqual(tieDeleted.map(\.relPath), ["a"])

        let sameAge = [
            LogRetentionEntry(relPath: "day1.txt", daysOld: 1, sizeBytes: 400, isDir: false),
            LogRetentionEntry(relPath: "day2.txt", daysOld: 2, sizeBytes: 400, isDir: false),
            LogRetentionEntry(relPath: "day3.txt", daysOld: 3, sizeBytes: 400, isDir: false),
        ]
        // 1024-byte limit: 1200 total → oldest (day3) removed → 800 fits.
        let oneGB = 1024.0 / (1024.0 * 1024.0 * 1024.0)
        let oldestDeleted = prunePlan(entries: sameAge, retentionDays: 0, sizeLimitGB: oneGB)
        XCTAssertEqual(oldestDeleted.map(\.relPath), ["day3.txt"])

        // 500-byte limit → day3 then day2; day1 stays.
        let halfKBLimit = 500.0 / (1024.0 * 1024.0 * 1024.0)
        let twoDeleted = prunePlan(entries: sameAge, retentionDays: 0, sizeLimitGB: halfKBLimit)
        XCTAssertEqual(twoDeleted.map(\.relPath), ["day3.txt", "day2.txt"])

        // Age-deleted entries come first and do not count toward the kept total.
        let combined = [
            LogRetentionEntry(relPath: "old.txt", daysOld: 30, sizeBytes: 5000, isDir: false),
            LogRetentionEntry(relPath: "recent-older.txt", daysOld: 5, sizeBytes: 600, isDir: false),
            LogRetentionEntry(relPath: "recent-newer.txt", daysOld: 1, sizeBytes: 600, isDir: false),
        ]
        let limit600 = 600.0 / (1024.0 * 1024.0 * 1024.0)
        let planned = prunePlan(entries: combined, retentionDays: 14, sizeLimitGB: limit600)
        XCTAssertEqual(planned.map(\.relPath), ["old.txt", "recent-older.txt"])
    }

    func testPrunePlanSizeAllZeroBytesTerminatesAndLimitBelowTotalEmptiesKept() {
        let zeroEntries = [
            LogRetentionEntry(relPath: "a", daysOld: 1, sizeBytes: 0, isDir: false),
            LogRetentionEntry(relPath: "b", daysOld: 2, sizeBytes: 0, isDir: false),
        ]
        XCTAssertEqual(prunePlan(entries: zeroEntries, retentionDays: 0, sizeLimitGB: 1024.0 / 1_073_741_824.0), [])
        let entries = [
            LogRetentionEntry(relPath: "new", daysOld: 1, sizeBytes: 1000, isDir: false),
            LogRetentionEntry(relPath: "old", daysOld: 2, sizeBytes: 1000, isDir: false),
        ]
        let tiny = 1.0 / (1024.0 * 1024.0 * 1024.0)
        let deleted = prunePlan(entries: entries, retentionDays: 0, sizeLimitGB: tiny)
        XCTAssertEqual(deleted.map(\.relPath), ["old", "new"])
    }

    // MARK: Scanner

    func testScannerStrictMatchPreservesNonMatchingAndUsesFilenameDateNotMtime() throws {
        let workspace = try TestWorkspace(label: "log-scan")
        let root = workspace.root.appendingPathComponent("logs", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        // Deliberately mismatch mtime vs filename date.
        let oldNameFreshMtime = try makeLogFile(root, "2026-12-10_Alas.txt", bytes: 120)
        try setMtime(oldNameFreshMtime, fixedNow)
        let freshNameOldMtime = try makeLogFile(root, "2026-12-27_Alas.txt", bytes: 130)
        try setMtime(freshNameOldMtime, utcDate(2026, 1, 1))

        // Boundary: 15-byte name `2026-12-10_.txt` is NOT matched (suffix not > 5);
        // 16-byte `2026-12-10_x.txt` matches.
        _ = try makeLogFile(root, "2026-12-10_.txt", bytes: 10)
        _ = try makeLogFile(root, "2026-12-10_x.txt", bytes: 11)

        // Non-matching files that must never be scanned or deleted.
        let preservedNames = [
            "notes.txt",
            "2026-12-10_Alas.log",
            "2026-12-10_Alas.txt.bak",
            "2026-02-30_impossible.txt",
            "not-a-date_Alas.txt",
            "2026-12-10_Other.TXT",
            "2026-12-28_future.txt",
            "random_2026-12-10_Alas.txt",
        ]
        for (index, name) in preservedNames.enumerated() {
            let url = try makeLogFile(root, name, bytes: 20 + index)
            try setMtime(url, utcDate(2020, 1, 1))
        }
        // Non-matching directory with dated-looking content must be preserved whole.
        _ = try makeLogFile(root, "backup/2020-01-01_old.txt", bytes: 50)
        // Non-error nested dirs are out of scope.
        _ = try makeLogFile(root, "nested/2026-12-10_Alas.txt", bytes: 60)

        // error/<ts> dir: dated by inner filename, measured recursively.
        let errorRoot = root.appendingPathComponent("error", isDirectory: true)
        let datedErrorDir = errorRoot.appendingPathComponent("2026-12-01_120000", isDirectory: true)
        try FileManager.default.createDirectory(at: datedErrorDir, withIntermediateDirectories: true)
        try Data(repeating: 1, count: 500).write(to: datedErrorDir.appendingPathComponent("2026-12-01_120000.png"))
        try Data(repeating: 2, count: 300).write(to: datedErrorDir.appendingPathComponent("shot.png"))
        let nested = datedErrorDir.appendingPathComponent("nested")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try Data(repeating: 3, count: 200).write(to: nested.appendingPathComponent("extra.bin"))
        try setMtime(datedErrorDir, fixedNow)

        // Undated error dir with old mtime: preserved (NO mtime fallback).
        let undatedErrorDir = errorRoot.appendingPathComponent("manual-capture", isDirectory: true)
        try FileManager.default.createDirectory(at: undatedErrorDir, withIntermediateDirectories: true)
        try Data(repeating: 4, count: 40).write(to: undatedErrorDir.appendingPathComponent("plain.png"))
        try setMtime(undatedErrorDir, utcDate(2020, 1, 1))

        // Empty error dir: preserved.
        try FileManager.default.createDirectory(at: errorRoot.appendingPathComponent("empty-dir"), withIntermediateDirectories: true)

        // File directly under error/: ignored (not a dir).
        let errorFlatFile = try makeLogFile(root, "error/2026-12-01_flat.txt", bytes: 33)
        try setMtime(errorFlatFile, utcDate(2020, 1, 1))

        // Fresh-named error dir with old mtime: filename decides age.
        let freshErrorDir = errorRoot.appendingPathComponent("2026-12-26_010203", isDirectory: true)
        try FileManager.default.createDirectory(at: freshErrorDir, withIntermediateDirectories: true)
        try Data(repeating: 5, count: 70).write(to: freshErrorDir.appendingPathComponent("2026-12-26_010203_shot.png"))
        try setMtime(freshErrorDir, utcDate(2020, 1, 1))

        let scanned = LogRetentionScanner.scan(logRoot: root, now: fixedNow)
        let map = entriesByPath(scanned)

        // Matched files.
        XCTAssertEqual(map["2026-12-10_Alas.txt"]?.daysOld, logDaysOld("2026-12-10"))
        XCTAssertEqual(map["2026-12-10_Alas.txt"]?.sizeBytes, 120)
        XCTAssertEqual(map["2026-12-10_Alas.txt"]?.isDir, false)
        XCTAssertEqual(map["2026-12-27_Alas.txt"]?.daysOld, 0)
        XCTAssertEqual(map["2026-12-27_Alas.txt"]?.sizeBytes, 130)
        XCTAssertEqual(map["2026-12-10_x.txt"]?.daysOld, logDaysOld("2026-12-10"))
        XCTAssertEqual(map["2026-12-10_x.txt"]?.sizeBytes, 11)

        // Non-matching preserved entries absent from scan.
        XCTAssertNil(map["2026-12-10_.txt"]) // boundary: total length 15 not > 15
        for name in preservedNames {
            XCTAssertNil(map[name], "must preserve \(name)")
        }
        XCTAssertNil(map["error/2026-12-01_flat.txt"])

        // Error dirs.
        XCTAssertEqual(map["error/2026-12-01_120000"]?.daysOld, logDaysOld("2026-12-01"))
        XCTAssertEqual(map["error/2026-12-01_120000"]?.sizeBytes, 1000)
        XCTAssertEqual(map["error/2026-12-01_120000"]?.isDir, true)
        XCTAssertEqual(map["error/2026-12-26_010203"]?.daysOld, logDaysOld("2026-12-26"))
        XCTAssertEqual(map["error/2026-12-26_010203"]?.sizeBytes, 70)
        XCTAssertNil(map["error/manual-capture"]) // no mtime fallback → preserved
        XCTAssertNil(map["error/empty-dir"])
        XCTAssertEqual(Set(map.keys), [
            "2026-12-10_Alas.txt",
            "2026-12-27_Alas.txt",
            "2026-12-10_x.txt",
            "error/2026-12-01_120000",
            "error/2026-12-26_010203",
        ])
    }

    func testScannerSkipsSymlinksAndMissingRoot() throws {
        let workspace = try TestWorkspace(label: "log-scan-symlink")
        let root = workspace.root.appendingPathComponent("logs", isDirectory: true)
        let outside = workspace.root.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try Data(repeating: 7, count: 99).write(to: outside.appendingPathComponent("2020-01-01_keep.txt"))
        let symlink = root.appendingPathComponent("2020-01-01_link.txt")
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: outside.appendingPathComponent("2020-01-01_keep.txt"))

        let scanned = LogRetentionScanner.scan(logRoot: root, now: fixedNow)
        XCTAssertEqual(scanned, [])
        XCTAssertTrue(FileManager.default.fileExists(atPath: outside.appendingPathComponent("2020-01-01_keep.txt").path))

        let missingRoot = workspace.root.appendingPathComponent("does-not-exist", isDirectory: true)
        XCTAssertEqual(LogRetentionScanner.scan(logRoot: missingRoot, now: fixedNow), [])
    }

    // MARK: Service plan / dry-run / execute

    func testPlanDryRunAndCleanNowReportPlannedVsDeleted() async throws {
        let workspace = try TestWorkspace(label: "log-service-plan")
        let root = workspace.root.appendingPathComponent("logs", isDirectory: true)
        let oldFile = try makeLogFile(root, "2026-12-01_Alas.txt", bytes: 200)
        let keptFile = try makeLogFile(root, "2026-12-26_Alas.txt", bytes: 50)
        let preserved = try makeLogFile(root, "notes.txt", bytes: 30)
        _ = try makeLogFile(root, "error/2026-12-01_090000/2026-12-01_090000_shot.png", bytes: 300)

        let service = LogRetentionService(
            logRoot: root,
            budgets: LogRetentionBudgets(days: 14, sizeLimitGB: 0),
            now: { fixedNow }
        )
        let plan = await service.plan()
        XCTAssertEqual(plan.budgets, LogRetentionBudgets(days: 14, sizeLimitGB: 0))
        XCTAssertEqual(Set(plan.entries.map(\.relPath)), [
            "2026-12-01_Alas.txt",
            "error/2026-12-01_090000",
        ])
        XCTAssertEqual(plan.plannedBytes, 500)
        XCTAssertEqual(plan.scannedCount, 3)
        XCTAssertEqual(plan.scannedBytes, 550)
        // Dry-run plan and dryRun() never delete.
        let dry = await service.dryRun()
        XCTAssertTrue(dry.dryRun)
        XCTAssertEqual(dry.planned, plan.entries)
        XCTAssertEqual(dry.plannedBytes, 500)
        XCTAssertEqual(dry.deleted, [])
        XCTAssertEqual(dry.deletedBytes, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: oldFile.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("error/2026-12-01_090000").path))

        let report = await service.cleanNow()
        XCTAssertFalse(report.dryRun)
        XCTAssertEqual(report.planned, plan.entries)
        XCTAssertEqual(report.plannedBytes, 500)
        XCTAssertEqual(report.deleted, plan.entries)
        XCTAssertEqual(report.deletedBytes, 500)
        XCTAssertEqual(report.deletedCount, 2)
        XCTAssertEqual(report.failedPaths, [])
        XCTAssertEqual(report.timestamp, fixedNow)
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldFile.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("error/2026-12-01_090000").path))
        // Non-matching file and fresh-named file survive.
        XCTAssertTrue(FileManager.default.fileExists(atPath: keptFile.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: preserved.path))

        let last = await service.cleanNow()
        XCTAssertEqual(last.deletedCount, 0)
        XCTAssertEqual(last.deletedBytes, 0)
        let storedLast = await service.lastReport
        XCTAssertEqual(storedLast, last)
    }

    func testDualBudgetDaysFirstThenGBOldestFirstIntegration() async throws {
        let workspace = try TestWorkspace(label: "log-service-budget")
        let root = workspace.root.appendingPathComponent("logs", isDirectory: true)

        // Age-deleted (56 days old) even though size budget alone would keep it.
        let ageOld = try makeLogFile(root, "2026-11-01_Alas.txt", bytes: 100)
        // Remaining kept by age: 12, 10, 5, 1 days old.
        let errorDir = root.appendingPathComponent("error/2026-12-15_000000", isDirectory: true)
        try FileManager.default.createDirectory(at: errorDir, withIntermediateDirectories: true)
        try Data(repeating: 9, count: 3000).write(to: errorDir.appendingPathComponent("2026-12-15_000000.png"))
        let day10 = try makeLogFile(root, "2026-12-17_Alas.txt", bytes: 1000)
        let day5 = try makeLogFile(root, "2026-12-22_Alas.txt", bytes: 1000)
        let day1 = try makeLogFile(root, "2026-12-26_Alas.txt", bytes: 1000)

        // Limit 1500 bytes: age pass removes 11-01; kept total = 3000 + 1000*3 = 6000.
        // Oldest-first size pass: error (12d, 3000) → day10 (10d, 1000) → day5 (5d, 1000);
        // remaining 1000 ≤ 1500 so day1 stays.
        let limitGB = 1500.0 / (1024.0 * 1024.0 * 1024.0)
        let service = LogRetentionService(
            logRoot: root,
            budgets: LogRetentionBudgets(days: 14, sizeLimitGB: limitGB),
            now: { fixedNow }
        )
        let report = await service.cleanNow()
        XCTAssertEqual(report.planned.map(\.relPath), [
            "2026-11-01_Alas.txt",
            "error/2026-12-15_000000",
            "2026-12-17_Alas.txt",
            "2026-12-22_Alas.txt",
        ])
        XCTAssertEqual(report.deleted, report.planned)
        XCTAssertEqual(report.deletedBytes, 100 + 3000 + 1000 + 1000)
        XCTAssertFalse(FileManager.default.fileExists(atPath: ageOld.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: errorDir.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: day10.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: day5.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: day1.path))
    }

    func testBothBudgetsZeroNoOp() async throws {
        let workspace = try TestWorkspace(label: "log-service-zero")
        let root = workspace.root.appendingPathComponent("logs", isDirectory: true)
        let old = try makeLogFile(root, "2020-01-01_Alas.txt", bytes: 100)
        let service = LogRetentionService(
            logRoot: root,
            budgets: LogRetentionBudgets(days: 0, sizeLimitGB: 0),
            now: { fixedNow }
        )
        let plan = await service.plan()
        XCTAssertEqual(plan.entries, [])
        XCTAssertEqual(plan.scannedEntries, [])
        XCTAssertEqual(plan.plannedBytes, 0)
        let report = await service.cleanNow()
        XCTAssertEqual(report.planned, [])
        XCTAssertEqual(report.deleted, [])
        XCTAssertEqual(report.deletedBytes, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: old.path))
    }

    func testSettingsDrivenBudgetsAndUpdateBudgets() async throws {
        let workspace = try TestWorkspace(label: "log-service-settings")
        let root = workspace.root.appendingPathComponent("logs", isDirectory: true)
        _ = try makeLogFile(root, "2026-12-20_Alas.txt", bytes: 100) // 7 days old
        let box = SettingsBox(AppSettings(logRetentionDays: 5, logSizeLimitGB: 0))
        let service = LogRetentionService(
            logRoot: root,
            settingsProvider: box.provider(),
            now: { fixedNow }
        )
        var budgets = await service.currentBudgets()
        XCTAssertEqual(budgets, LogRetentionBudgets(days: 5, sizeLimitGB: 0))
        var plan = await service.plan()
        XCTAssertEqual(plan.entries.map(\.relPath), ["2026-12-20_Alas.txt"])

        // Settings change applies on reload.
        box.update {
            $0.logRetentionDays = 30
            $0.logSizeLimitGB = 0
        }
        await service.reloadBudgetsFromSettings()
        budgets = await service.currentBudgets()
        XCTAssertEqual(budgets.days, 30)
        plan = await service.plan()
        XCTAssertEqual(plan.entries, [])

        // Explicit update clamps negatives to disabled.
        await service.updateBudgets(days: -3, sizeLimitGB: -1)
        budgets = await service.currentBudgets()
        XCTAssertEqual(budgets, LogRetentionBudgets(days: 0, sizeLimitGB: 0))
        plan = await service.plan()
        XCTAssertEqual(plan.entries, [])

        await service.updateBudgets(days: 6, sizeLimitGB: 2.5)
        budgets = await service.currentBudgets()
        XCTAssertEqual(budgets, LogRetentionBudgets(days: 6, sizeLimitGB: 2.5))
        // Reload goes back to settings provider values (30 days).
        await service.reloadBudgetsFromSettings()
        budgets = await service.currentBudgets()
        XCTAssertEqual(budgets.days, 30)
    }

    // MARK: Scheduling

    func testScheduledLoopFirstPassAfter30sThenEvery6Hours() async throws {
        let workspace = try TestWorkspace(label: "log-service-loop")
        let root = workspace.root.appendingPathComponent("logs", isDirectory: true)
        let oldFile = try makeLogFile(root, "2026-12-20_Alas.txt", bytes: 123)
        let probe = SleepProbe(filePath: oldFile.path)
        let sleeper: @Sendable (TimeInterval) async throws -> Void = { seconds in
            let call = await probe.record(seconds)
            if call >= 1 { throw CancellationError() }
        }
        let service = LogRetentionService(
            logRoot: root,
            budgets: LogRetentionBudgets(days: 5, sizeLimitGB: 0),
            now: { fixedNow },
            sleeper: sleeper
        )
        await service.start()
        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline {
            let snapshot = await probe.snapshot()
            if snapshot.intervals.count >= 2 { break }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        let snapshot = await probe.snapshot()
        XCTAssertEqual(snapshot.intervals, [30, 6 * 3600])
        XCTAssertEqual(snapshot.first, true) // not cleaned before the 30s delay
        XCTAssertEqual(snapshot.second, false) // cleaned after the first pass
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldFile.path))
        // Loop exits after the sleeper throws; service becomes idle.
        let stopDeadline = Date().addingTimeInterval(1)
        while Date() < stopDeadline {
            let runningNow = await service.isRunning
            if !runningNow { break }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        let running = await service.isRunning
        XCTAssertFalse(running)
        await service.stop()
    }

    func testStartStopIdempotenceAndCancellation() async throws {
        let workspace = try TestWorkspace(label: "log-service-stop")
        let root = workspace.root.appendingPathComponent("logs", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let service = LogRetentionService(
            logRoot: root,
            budgets: LogRetentionBudgets(days: 5, sizeLimitGB: 0),
            now: { fixedNow },
            sleeper: { _ in
                try await Task.sleep(nanoseconds: 60_000_000_000)
            }
        )
        let initiallyRunning = await service.isRunning
        XCTAssertFalse(initiallyRunning)
        await service.start()
        await service.start() // idempotent while running
        let running = await service.isRunning
        XCTAssertTrue(running)
        await service.stop()
        let stopped = await service.isRunning
        XCTAssertFalse(stopped)
        await service.stop() // idempotent
    }
}
