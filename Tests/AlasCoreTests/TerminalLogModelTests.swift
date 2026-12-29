import XCTest
@testable import AlasCore

final class TerminalLogModelTests: XCTestCase {
    func testLevelNormalizationAliases() {
        XCTAssertEqual(LogLevel(raw: "WARN"), .warning)
        XCTAssertEqual(LogLevel(raw: "warning"), .warning)
        XCTAssertEqual(LogLevel(raw: "FATAL"), .critical)
        XCTAssertEqual(LogLevel(raw: "CRITICAL"), .critical)
        XCTAssertEqual(LogLevel(raw: "ERROR"), .error)
        XCTAssertEqual(LogLevel(raw: "INFO"), .info)
        XCTAssertEqual(LogLevel(raw: "DEBUG"), .debug)
        XCTAssertEqual(LogLevel(raw: "TRACE"), .trace)
        XCTAssertEqual(LogLevel(raw: nil), .unknown)
        XCTAssertEqual(LogLevel(raw: "verbose"), .unknown)
    }

    func testLevelFilterSemantics() {
        let all: [LogLevel] = [.trace, .debug, .info, .unknown, .warning, .error, .critical]
        XCTAssertEqual(all.filter { LogLevelFilter.all.matches($0) }, all)
        XCTAssertEqual(all.filter { LogLevelFilter.info.matches($0) }, [.info, .unknown, .warning, .error, .critical])
        XCTAssertEqual(all.filter { LogLevelFilter.warning.matches($0) }, [.warning, .error, .critical])
        XCTAssertEqual(all.filter { LogLevelFilter.error.matches($0) }, [.error, .critical])
        XCTAssertEqual(LogLevelFilter.all.minimumSeverity, nil)
        XCTAssertEqual(LogLevelFilter.info.title, "INFO")
    }

    func testDetectsLevelFromPlainText() {
        XCTAssertEqual(LogLine.detectLevel("2026-01-01 12:00:00 | INFO | task started"), .info)
        XCTAssertEqual(LogLine.detectLevel("[WARNING] retrying"), .warning)
        XCTAssertEqual(LogLine.detectLevel("WARN something"), .warning)
        XCTAssertEqual(LogLine.detectLevel("FATAL crash"), .critical)
        XCTAssertEqual(LogLine.detectLevel("ERROR: boom"), .error)
        XCTAssertEqual(LogLine.detectLevel("no markers here"), .unknown)
        XCTAssertEqual(LogLine.detectLevel("information retrieval"), .unknown)
        // First 200 chars win; a later marker is used when the head has none.
        let prefix = String(repeating: "x", count: 250)
        XCTAssertEqual(LogLine.detectLevel(prefix + " ERROR"), .error)
    }

    func testDetectsErrorDirectory() {
        XCTAssertEqual(
            LogLine.detectErrorDir("Screenshot saved: ./log/error/20261227120000/error.png"),
            "./log/error/20261227120000"
        )
        XCTAssertEqual(LogLine.detectErrorDir("see log/error/123."), "log/error/123")
        XCTAssertEqual(LogLine.detectErrorDir("log/error/notdigits"), nil)
        XCTAssertEqual(LogLine.detectErrorDir("nothing to see"), nil)
    }

    func testLogLineParsesANSIAndMetadata() {
        let line = LogLine(
            seq: 7,
            instance: "alas",
            timestamp: "2026-12-27T12:00:00",
            ansi: "\u{1B}[1;31mERROR\u{1B}[0m failed, see log/error/20261227120000/error.png",
            levelRaw: nil,
            errorDir: nil
        )
        XCTAssertEqual(line.seq, 7)
        XCTAssertEqual(line.id, 7)
        XCTAssertEqual(line.level, .error)
        XCTAssertEqual(line.errorDir, "log/error/20261227120000")
        XCTAssertEqual(line.spans.first?.text, "ERROR")
        XCTAssertTrue(line.spans.first?.style.bold ?? false)
        XCTAssertEqual(line.spans.map(\.text).joined(), line.plainText)
        XCTAssertFalse(line.plainText.contains("\u{1B}"))
    }

    func testEventLevelAndErrorDirOverrideDetection() {
        let line = LogLine(
            seq: 1,
            ansi: "no marker",
            levelRaw: "WARNING",
            errorDir: "./log/error/42."
        )
        XCTAssertEqual(line.level, .warning)
        XCTAssertEqual(line.errorDir, "./log/error/42")
    }

    func testLogPathResolverMapsErrorDirIntoLogsRoot() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("alas-terminal-tests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let errorDir = root.appendingPathComponent("error", isDirectory: true)
            .appendingPathComponent("20261227120000", isDirectory: true)
        try FileManager.default.createDirectory(at: errorDir, withIntermediateDirectories: true)
        try Data([0x89, 0x50]).write(to: errorDir.appendingPathComponent("error.png"))
        try Data([0x89, 0x50]).write(to: errorDir.appendingPathComponent("a_first.png"))

        XCTAssertEqual(LogPathResolver.errorTimestamp(from: "./log/error/20261227120000/error.png"), "20261227120000")
        XCTAssertNil(LogPathResolver.errorTimestamp(from: "log/error/abc"))
        let resolved = try XCTUnwrap(LogPathResolver.resolveDirectory(
            errorDir: "./log/error/20261227120000/error.png",
            logsRoot: root
        ))
        XCTAssertEqual(resolved.standardizedFileURL.path, errorDir.standardizedFileURL.path)
        XCTAssertNil(LogPathResolver.resolveDirectory(errorDir: "log/error/999", logsRoot: root))
        XCTAssertNil(LogPathResolver.resolveDirectory(errorDir: "garbage", logsRoot: root))
        XCTAssertEqual(
            LogPathResolver.contents(of: resolved).map(\.lastPathComponent),
            ["a_first.png", "error.png"]
        )
    }
}
