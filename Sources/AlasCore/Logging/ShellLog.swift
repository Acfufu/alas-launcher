import Foundation
import os

/// Severity for first-party shell logging. Raw values are the lowercase
/// settings wire format; `displayName` is the uppercase log-line token
/// (`DEBUG` / `INFO` / `WARNING` / `ERROR`).
public enum ShellLogLevel: String, Codable, Sendable, CaseIterable, Comparable {
    case debug
    case info
    case warning
    case error

    public var displayName: String {
        rawValue.uppercased()
    }

    public var rank: Int {
        switch self {
        case .debug: return 0
        case .info: return 1
        case .warning: return 2
        case .error: return 3
        }
    }

    public static func < (lhs: ShellLogLevel, rhs: ShellLogLevel) -> Bool {
        lhs.rank < rhs.rank
    }

    var osLogType: OSLogType {
        switch self {
        case .debug: return .debug
        case .info: return .info
        case .warning: return .default
        case .error: return .error
        }
    }
}

/// Coarse subsystem tags for shell log lines.
public enum ShellLogCategory: String, Codable, Sendable, CaseIterable {
    case lifecycle
    case bridge
    case sse
    case settings
    case notify
}

/// One shell log event after level gating, redaction and formatting.
public struct ShellLogRecord: Sendable, Equatable {
    public let sequence: Int
    public let timestamp: Date
    /// Local-time `YYYY-MM-DD HH:MM:SS.SSS`.
    public let timestampText: String
    public let level: ShellLogLevel
    public let category: ShellLogCategory
    /// Redacted single-line message, including any `key=value` fields.
    public let message: String

    public init(
        sequence: Int,
        timestamp: Date,
        timestampText: String,
        level: ShellLogLevel,
        category: ShellLogCategory,
        message: String
    ) {
        self.sequence = sequence
        self.timestamp = timestamp
        self.timestampText = timestampText
        self.level = level
        self.category = category
        self.message = message
    }

    /// `HH:MM:SS.SSS` slice used by the in-app log terminal.
    public var timeOnlyText: String {
        guard timestampText.count >= 12 else { return timestampText }
        return String(timestampText.suffix(12))
    }

    /// Persisted `shell.log` line (no trailing newline).
    public var formattedFileLine: String {
        "\(timestampText)  \(level.displayName)  \(category.rawValue)  \(message)"
    }
}

/// First-party shell observability façade (Swift launcher only).
///
/// Dual sink: Apple Unified Logging (`os.Logger`, subsystem = bundle id,
/// category = `ShellLogCategory`) and an append-only plain-text file
/// (`shell.log`, 5 MB × 3 files, local-time timestamps). An optional live sink
/// feeds the in-app "Shell" log terminal. Everything passes through
/// `ShellLog.redact` before leaving the process; the bridge session token is
/// never logged.
public final class ShellLog: @unchecked Sendable {
    public static let shared = ShellLog()
    public static let maxFileBytes = LogFileRotator.defaultMaxBytes
    public static let maxFileCount = LogFileRotator.defaultMaxFiles
    public static let maxMessageCharacters = 4_000

    private let lock = NSLock()
    private let maxFileBytes: Int
    private let maxFileCount: Int
    private let formatter: DateFormatter

    private var configuredFileURL: URL?
    private var configuredLevel: ShellLogLevel = .info
    private var subsystem: String?
    private var osLoggers: [ShellLogCategory: Logger] = [:]
    private var fileHandle: FileHandle?
    private var currentFileSize: UInt64 = 0
    private var sequence = 0
    private var sinks: [UUID: @Sendable (ShellLogRecord) -> Void] = [:]

    public init(
        fileURL: URL? = nil,
        level: ShellLogLevel = .info,
        subsystem: String? = nil,
        maxFileBytes: Int = ShellLog.maxFileBytes,
        maxFileCount: Int = ShellLog.maxFileCount
    ) {
        self.maxFileBytes = maxFileBytes
        self.maxFileCount = maxFileCount
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        formatter.timeZone = .current
        self.formatter = formatter
        configure(fileURL: fileURL, level: level, subsystem: subsystem)
    }

    // MARK: Configuration

    /// Point the façade at the profile's `shell.log` and set the initial
    /// runtime level. Safe to call again (tests / profile switches).
    public func configure(fileURL: URL?, level: ShellLogLevel, subsystem: String?) {
        lock.lock()
        defer { lock.unlock() }
        closeFileLocked()
        configuredFileURL = fileURL
        configuredLevel = level
        self.subsystem = subsystem
        osLoggers.removeAll()
        guard let fileURL else { return }
        try? FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try? LogFileRotator.rotateIfNeeded(
            fileURL: fileURL,
            maxBytes: maxFileBytes,
            maxFiles: maxFileCount
        )
    }

    public var level: ShellLogLevel {
        lock.lock()
        defer { lock.unlock() }
        return configuredLevel
    }

    public func setLevel(_ level: ShellLogLevel) {
        lock.lock()
        configuredLevel = level
        lock.unlock()
    }

    // MARK: Live sink

    @discardableResult
    public func addSink(_ handler: @escaping @Sendable (ShellLogRecord) -> Void) -> UUID {
        lock.lock()
        defer { lock.unlock() }
        let id = UUID()
        sinks[id] = handler
        return id
    }

    public func removeSink(_ id: UUID) {
        lock.lock()
        sinks.removeValue(forKey: id)
        lock.unlock()
    }

    // MARK: Logging

    public func log(
        _ level: ShellLogLevel,
        _ category: ShellLogCategory,
        _ message: String,
        fields: [String: String] = [:]
    ) {
        lock.lock()
        guard level >= configuredLevel else {
            lock.unlock()
            return
        }
        sequence += 1
        let now = Date()
        let record = ShellLogRecord(
            sequence: sequence,
            timestamp: now,
            timestampText: formatter.string(from: now),
            level: level,
            category: category,
            message: Self.composeMessage(message, fields: fields)
        )
        if let fileURL = configuredFileURL {
            appendLocked(record, fileURL: fileURL)
        }
        let logger = loggerLocked(for: category)
        let handlers = Array(sinks.values)
        lock.unlock()

        if let logger {
            logger.log(level: level.osLogType, "\(record.formattedFileLine, privacy: .public)")
        }
        for handler in handlers {
            handler(record)
        }
    }

    public func debug(_ category: ShellLogCategory, _ message: String, fields: [String: String] = [:]) {
        log(.debug, category, message, fields: fields)
    }

    public func info(_ category: ShellLogCategory, _ message: String, fields: [String: String] = [:]) {
        log(.info, category, message, fields: fields)
    }

    public func warning(_ category: ShellLogCategory, _ message: String, fields: [String: String] = [:]) {
        log(.warning, category, message, fields: fields)
    }

    public func error(_ category: ShellLogCategory, _ message: String, fields: [String: String] = [:]) {
        log(.error, category, message, fields: fields)
    }

    // MARK: Redaction

    /// Strip credentials from free-form text before it is logged or persisted:
    /// `Authorization` headers, `Bearer` tokens, `token`/`secret`-style
    /// `key=value` (including JSON `"token":"…"`) pairs and long hex secrets.
    public static func redact(_ text: String) -> String {
        guard !text.isEmpty else { return text }
        let patterns = RedactionPatterns.shared
        var result = text
        result = patterns.replace(patterns.authorization, in: result, with: "Authorization: <redacted>")
        result = patterns.replace(patterns.bearer, in: result, with: "Bearer <redacted>")
        result = patterns.replace(patterns.assignment, in: result, with: "$1<redacted>")
        result = patterns.replace(patterns.longHex, in: result, with: "<redacted>")
        return result
    }

    // MARK: Formatting

    static func composeMessage(_ message: String, fields: [String: String]) -> String {
        var text = singleLine(redact(message))
        if !fields.isEmpty {
            for key in fields.keys.sorted() {
                let value = singleLine(redact(fields[key] ?? ""))
                text += " \(key)=\(formatValue(value))"
            }
        }
        if text.count > maxMessageCharacters {
            text = String(text.prefix(maxMessageCharacters - 1)) + "…"
        }
        return text
    }

    private static func singleLine(_ text: String) -> String {
        var result = text
        result = result.replacingOccurrences(of: "\r\n", with: " ")
        result = result.replacingOccurrences(of: "\n", with: " ")
        result = result.replacingOccurrences(of: "\r", with: " ")
        result = result.replacingOccurrences(of: "\t", with: " ")
        return result
    }

    private static func formatValue(_ value: String) -> String {
        let needsQuotes = value.isEmpty || value.contains(" ") || value.contains("\"") || value.contains("\\")
        guard needsQuotes else { return value }
        let escaped = value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }

    // MARK: File sink

    private func appendLocked(_ record: ShellLogRecord, fileURL: URL) {
        let data = Data((record.formattedFileLine + "\n").utf8)
        do {
            if fileHandle == nil {
                try openFileLocked(fileURL)
            }
            if currentFileSize > 0, Int(currentFileSize) + data.count > maxFileBytes {
                closeFileLocked()
                LogFileRotator.rotate(fileURL: fileURL, maxFiles: maxFileCount)
                try openFileLocked(fileURL)
            }
            if let fileHandle {
                try fileHandle.write(contentsOf: data)
                currentFileSize += UInt64(data.count)
            }
        } catch {
            closeFileLocked()
        }
    }

    private func openFileLocked(_ fileURL: URL) throws {
        let fileManager = FileManager.default
        try fileManager.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        if !fileManager.fileExists(atPath: fileURL.path) {
            fileManager.createFile(atPath: fileURL.path, contents: nil)
        }
        let handle = try FileHandle(forWritingTo: fileURL)
        currentFileSize = try handle.seekToEnd()
        fileHandle = handle
    }

    private func closeFileLocked() {
        try? fileHandle?.close()
        fileHandle = nil
        currentFileSize = 0
    }

    private func loggerLocked(for category: ShellLogCategory) -> Logger? {
        guard let subsystem else { return nil }
        if let existing = osLoggers[category] { return existing }
        let logger = Logger(subsystem: subsystem, category: category.rawValue)
        osLoggers[category] = logger
        return logger
    }
}

private final class RedactionPatterns: @unchecked Sendable {
    static let shared = RedactionPatterns()

    let authorization: NSRegularExpression
    let bearer: NSRegularExpression
    let assignment: NSRegularExpression
    let longHex: NSRegularExpression

    private init() {
        // swiftlint:disable:next force_try
        authorization = try! NSRegularExpression(
            pattern: #"(?i)\b(?:proxy-)?authorization\s*[:=]\s*(?:bearer\s+)?(?:<redacted>|[^\s,;"']+)"#
        )
        bearer = try! NSRegularExpression(
            pattern: #"(?i)\bBearer\s+[^\s,;"'<>]+"#
        )
        assignment = try! NSRegularExpression(
            pattern: #"(?i)("?\b(?:ALAS_BRIDGE_TOKEN|access_token|refresh_token|auth_token|token|password|secret|api_key)\b"?\s*[:=]\s*"?)([^\s&,"'}\]<>]+)"#
        )
        longHex = try! NSRegularExpression(
            pattern: #"\b[0-9a-fA-F]{48,}\b"#
        )
    }

    func replace(_ regex: NSRegularExpression, in text: String, with template: String) -> String {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: template)
    }
}
