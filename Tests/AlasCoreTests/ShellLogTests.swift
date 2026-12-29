import XCTest
@testable import AlasCore

final class ShellLogTests: XCTestCase {
    private final class Collector: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [ShellLogRecord] = []

        func append(_ record: ShellLogRecord) {
            lock.lock()
            storage.append(record)
            lock.unlock()
        }

        var records: [ShellLogRecord] {
            lock.lock()
            defer { lock.unlock() }
            return storage
        }
    }

    func testLevelGatingAndRuntimeChange() throws {
        let workspace = try TestWorkspace(label: "shelllog-gating")
        let fileURL = workspace.path("logs/shell.log")
        let log = ShellLog(fileURL: fileURL, level: .info, subsystem: nil)

        log.debug(.lifecycle, "debug hidden")
        log.info(.lifecycle, "info visible")
        log.warning(.bridge, "warn visible")
        log.error(.notify, "error visible")

        var text = try readText(fileURL)
        XCTAssertFalse(text.contains("debug hidden"))
        XCTAssertTrue(text.contains("INFO  lifecycle  info visible"))
        XCTAssertTrue(text.contains("WARNING  bridge  warn visible"))
        XCTAssertTrue(text.contains("ERROR  notify  error visible"))
        XCTAssertEqual(text.split(separator: "\n").count, 3)

        log.setLevel(.debug)
        log.debug(.lifecycle, "debug now visible")
        text = try readText(fileURL)
        XCTAssertTrue(text.contains("DEBUG  lifecycle  debug now visible"))

        log.setLevel(.error)
        log.warning(.bridge, "warn hidden after raise")
        text = try readText(fileURL)
        XCTAssertFalse(text.contains("warn hidden after raise"))
    }

    func testFileLineFormatFieldsAndSingleLine() throws {
        let workspace = try TestWorkspace(label: "shelllog-format")
        let fileURL = workspace.path("logs/shell.log")
        let log = ShellLog(fileURL: fileURL, level: .debug, subsystem: nil)

        log.info(.bridge, "bridge ready", fields: ["port": "22267", "pid": "42", "note": "two words"])
        let text = try readText(fileURL)
        let line = try XCTUnwrap(text.split(separator: "\n").first.map(String.init))
        let pattern = #"^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}\.\d{3}  INFO  bridge  bridge ready note="two words" pid=42 port=22267$"#
        XCTAssertNotNil(line.range(of: pattern, options: .regularExpression), line)

        log.warning(.sse, "line one\nline two", fields: ["detail": "a\tb"])
        let lines = try readText(fileURL).split(separator: "\n")
        XCTAssertEqual(lines.count, 2)
        XCTAssertTrue(lines[1].hasSuffix("WARNING  sse  line one line two detail=\"a b\""))
    }

    func testMessageTruncation() throws {
        let workspace = try TestWorkspace(label: "shelllog-truncate")
        let fileURL = workspace.path("logs/shell.log")
        let log = ShellLog(fileURL: fileURL, level: .info, subsystem: nil)
        log.info(.lifecycle, String(repeating: "x", count: ShellLog.maxMessageCharacters + 500))
        let line = try XCTUnwrap(try readText(fileURL).split(separator: "\n").first.map(String.init))
        let message = String(line.dropFirst("2026-01-01 00:00:00.000  INFO  lifecycle  ".count))
        XCTAssertEqual(message.count, ShellLog.maxMessageCharacters)
        XCTAssertTrue(message.hasSuffix("…"))
    }

    func testRedaction() {
        let cases: [(String, String)] = [
            ("Authorization: Bearer abc123", "Authorization: <redacted>"),
            ("header Bearer abc_123-XYZ done", "header Bearer <redacted> done"),
            ("token=supersecret&x=1", "token=<redacted>&x=1"),
            ("{\"token\": \"abc123\", \"port\": 22267}", "{\"token\": \"<redacted>\", \"port\": 22267}"),
            ("ALAS_BRIDGE_TOKEN=deadbeef", "ALAS_BRIDGE_TOKEN=<redacted>"),
            ("password: hunter2", "password: <redacted>"),
        ]
        for (input, expected) in cases {
            XCTAssertEqual(ShellLog.redact(input), expected)
        }
        let hex = String(repeating: "ab", count: 32)
        XCTAssertEqual(ShellLog.redact("raw \(hex) tail"), "raw <redacted> tail")
        // Short hex (e.g. upstream SHA-1) is preserved.
        let sha = "0123456789abcdef0123456789abcdef01234567"
        XCTAssertEqual(ShellLog.redact("sha \(sha)"), "sha \(sha)")
        // Idempotent.
        let redacted = ShellLog.redact("Authorization: Bearer abc token=xyz")
        XCTAssertEqual(ShellLog.redact(redacted), redacted)
    }

    func testSinkReceivesRecordsLiveOnly() throws {
        let workspace = try TestWorkspace(label: "shelllog-sink")
        _ = workspace
        let log = ShellLog(fileURL: nil, level: .info, subsystem: nil)
        let collector = Collector()
        let id = log.addSink { collector.append($0) }
        log.info(.lifecycle, "before")
        log.debug(.lifecycle, "filtered")
        log.removeSink(id)
        log.info(.lifecycle, "after")

        XCTAssertEqual(collector.records.count, 1)
        let record = try XCTUnwrap(collector.records.first)
        XCTAssertEqual(record.level, .info)
        XCTAssertEqual(record.category, .lifecycle)
        XCTAssertEqual(record.message, "before")
        XCTAssertEqual(record.sequence, 1)
        XCTAssertEqual(record.timeOnlyText.count, 12)
        XCTAssertNotNil(record.timeOnlyText.range(of: #"^\d{2}:\d{2}:\d{2}\.\d{3}$"#, options: .regularExpression))
        XCTAssertEqual(record.formattedFileLine, "\(record.timestampText)  INFO  lifecycle  before")
    }

    func testRotationKeepsConfiguredFileCount() throws {
        let workspace = try TestWorkspace(label: "shelllog-rotate")
        let fileURL = workspace.path("logs/shell.log")
        let log = ShellLog(fileURL: fileURL, level: .info, subsystem: nil, maxFileBytes: 220, maxFileCount: 3)
        for index in 0..<40 {
            log.info(.lifecycle, "message \(index)")
        }

        let fm = FileManager.default
        XCTAssertTrue(fm.fileExists(atPath: fileURL.path))
        XCTAssertTrue(fm.fileExists(atPath: fileURL.path + ".1"))
        XCTAssertTrue(fm.fileExists(atPath: fileURL.path + ".2"))
        XCTAssertFalse(fm.fileExists(atPath: fileURL.path + ".3"))

        let active = try readText(fileURL)
        XCTAssertLessThanOrEqual(active.utf8.count, 220)
        XCTAssertTrue(active.contains("message 39"))
        let older = try readText(URL(fileURLWithPath: fileURL.path + ".2"))
        XCTAssertFalse(older.contains("message 39"))
        XCTAssertTrue(older.contains("message 2"))
    }
}
