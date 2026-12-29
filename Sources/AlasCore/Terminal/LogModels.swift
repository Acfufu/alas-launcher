import Foundation

/// Log severity normalized from the bridge `level` field / line text.
/// Mirrors `bridge/alas_bridge/ansi.py` (`WARN` -> WARNING, `FATAL` -> CRITICAL).
public enum LogLevel: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
    case trace
    case debug
    case info
    case warning
    case error
    case critical
    case unknown

    public init(raw: String?) {
        switch (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines).uppercased() {
        case "TRACE": self = .trace
        case "DEBUG": self = .debug
        case "INFO": self = .info
        case "WARNING", "WARN": self = .warning
        case "ERROR": self = .error
        case "CRITICAL", "FATAL": self = .critical
        default: self = .unknown
        }
    }

    public var displayName: String {
        rawValue.uppercased()
    }

    /// Severity ordering used by `LogLevelFilter`. `unknown` is treated as
    /// informational so un-tagged output stays visible under INFO/ALL.
    public var severity: Int {
        switch self {
        case .trace: return 0
        case .debug: return 1
        case .unknown, .info: return 2
        case .warning: return 3
        case .error: return 4
        case .critical: return 5
        }
    }
}

/// Level filter exposed by the log terminal: ALL / INFO / WARNING / ERROR.
/// Filters are minimum-severity filters:
/// - `all`     — every level (incl. DEBUG/TRACE/unknown)
/// - `info`    — INFO and above (hides DEBUG/TRACE)
/// - `warning` — WARNING, ERROR, CRITICAL
/// - `error`   — ERROR, CRITICAL
public enum LogLevelFilter: String, Sendable, Equatable, Hashable, CaseIterable, Identifiable {
    case all
    case info
    case warning
    case error

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .all: return "ALL"
        case .info: return "INFO"
        case .warning: return "WARNING"
        case .error: return "ERROR"
        }
    }

    public var minimumSeverity: Int? {
        switch self {
        case .all: return nil
        case .info: return 2
        case .warning: return 3
        case .error: return 4
        }
    }

    public func matches(_ level: LogLevel) -> Bool {
        guard let minimum = minimumSeverity else { return true }
        return level.severity >= minimum
    }
}

/// One rendered log line with parsed ANSI spans and bridge metadata.
public struct LogLine: Sendable, Equatable, Identifiable {
    public let seq: Int
    public let instance: String
    public let timestamp: String
    public let ansi: String
    public let spans: [ANSISpan]
    public let plainText: String
    public let level: LogLevel
    public let errorDir: String?

    public var id: Int { seq }

    public init(
        seq: Int,
        instance: String = "alas",
        timestamp: String = "",
        ansi: String,
        levelRaw: String? = nil,
        errorDir: String? = nil
    ) {
        self.seq = seq
        self.instance = instance
        self.timestamp = timestamp
        self.ansi = ansi
        let parsed = ANSIParser.parse(ansi)
        let plain = parsed.map(\.text).joined()
        self.spans = parsed
        self.plainText = plain
        let fromEvent = LogLevel(raw: levelRaw)
        self.level = fromEvent == .unknown ? LogLine.detectLevel(plain) : fromEvent
        let normalized = LogLine.normalizeErrorDir(errorDir)
        self.errorDir = normalized ?? LogLine.detectErrorDir(plain)
    }

    // MARK: Metadata extraction (mirrors bridge/alas_bridge/ansi.py)

    public static func normalizeErrorDir(_ raw: String?) -> String? {
        guard let raw else { return nil }
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while let last = text.last, ".,;:".contains(last) {
            text.removeLast()
        }
        return text.isEmpty ? nil : text
    }

    /// Find `level` keywords as whole ASCII words, preferring the first 200
    /// characters (same heuristic as the bridge parser).
    public static func detectLevel(_ plain: String) -> LogLevel {
        let head = String(plain.prefix(200))
        if let found = scanLevel(in: head) { return found }
        if head.count == plain.count { return .unknown }
        return scanLevel(in: plain) ?? .unknown
    }

    private static func scanLevel(in text: String) -> LogLevel? {
        var word: [UInt8] = []
        func resolve(_ bytes: [UInt8]) -> LogLevel? {
            guard !bytes.isEmpty else { return nil }
            switch String(decoding: bytes, as: UTF8.self) {
            case "CRITICAL", "FATAL": return .critical
            case "ERROR": return .error
            case "WARNING", "WARN": return .warning
            case "INFO": return .info
            case "DEBUG": return .debug
            case "TRACE": return .trace
            default: return nil
            }
        }
        for byte in text.utf8 {
            let isUpper = byte >= 65 && byte <= 90
            let isLower = byte >= 97 && byte <= 122
            if isUpper || isLower {
                word.append(isLower ? byte - 32 : byte)
            } else if !word.isEmpty {
                if let level = resolve(word) { return level }
                word.removeAll(keepingCapacity: true)
            }
        }
        if !word.isEmpty, let level = resolve(word) { return level }
        return nil
    }

    /// Extract a `.../log/error/<digits>` path from plain text (mirrors the
    /// bridge regex, minus the regex dependency).
    public static func detectErrorDir(_ plain: String) -> String? {
        guard let needle = plain.range(of: "log/error/") else { return nil }
        var cursor = needle.upperBound
        var digits = 0
        while cursor < plain.endIndex {
            guard let ascii = plain[cursor].asciiValue, ascii >= 48, ascii <= 57 else { break }
            digits += 1
            cursor = plain.index(after: cursor)
        }
        guard digits > 0 else { return nil }
        let disallowed: Set<Character> = [
            " ", "\t", "\n", "\r", "'", "\"", "`", "<", ">", "(", ")", "[", "]", "{", "}",
        ]
        var start = needle.lowerBound
        while start > plain.startIndex {
            let previous = plain.index(before: start)
            if disallowed.contains(plain[previous]) { break }
            start = previous
        }
        var result = String(plain[start..<cursor])
        while let last = result.last, ".,;:".contains(last) {
            result.removeLast()
        }
        return result.isEmpty ? nil : result
    }
}

/// A search hit: `lineIndex` indexes the filtered chronological snapshot and
/// `range` is a UTF-16 range (directly usable as `NSRange`).
public struct LogSearchMatch: Sendable, Equatable {
    public let lineIndex: Int
    public let range: NSRange

    public init(lineIndex: Int, range: NSRange) {
        self.lineIndex = lineIndex
        self.range = range
    }
}

/// Case-insensitive substring search over an ordered list of lines.
public enum LogSearch {
    public static func matches(
        in lines: [LogLine],
        query: String,
        limit: Int = Int.max
    ) -> [LogSearchMatch] {
        guard !query.isEmpty, limit > 0, !lines.isEmpty else { return [] }
        var matches: [LogSearchMatch] = []
        for (lineIndex, line) in lines.enumerated() {
            let text = line.plainText as NSString
            let length = text.length
            guard length > 0 else { continue }
            var searchStart = 0
            while searchStart < length {
                let searchRange = NSRange(location: searchStart, length: length - searchStart)
                let found = text.range(of: query, options: [.caseInsensitive], range: searchRange)
                if found.location == NSNotFound { break }
                matches.append(LogSearchMatch(lineIndex: lineIndex, range: found))
                if matches.count >= limit { return matches }
                let next = found.location + max(1, found.length)
                if next <= searchStart { break }
                searchStart = next
            }
        }
        return matches
    }
}

/// Resolves `log/error/<ts>` metadata to a real directory under the profile's
/// logs root (the `runtime/log` symlink points at `logsRoot`).
public enum LogPathResolver {
    /// Extract the numeric timestamp component of `.../log/error/<ts>`.
    public static func errorTimestamp(from errorDir: String) -> String? {
        guard let needle = errorDir.range(of: "log/error/") else { return nil }
        var cursor = needle.upperBound
        var end = cursor
        while cursor < errorDir.endIndex {
            guard let ascii = errorDir[cursor].asciiValue, ascii >= 48, ascii <= 57 else { break }
            cursor = errorDir.index(after: cursor)
            end = cursor
        }
        guard end > needle.upperBound else { return nil }
        return String(errorDir[needle.upperBound..<end])
    }

    /// Map `errorDir` to `<logsRoot>/error/<ts>` when that directory exists.
    public static func resolveDirectory(errorDir: String, logsRoot: URL) -> URL? {
        guard let timestamp = errorTimestamp(from: errorDir) else { return nil }
        let candidate = logsRoot
            .appendingPathComponent("error", isDirectory: true)
            .appendingPathComponent(timestamp, isDirectory: true)
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: candidate.path, isDirectory: &isDirectory),
           isDirectory.boolValue {
            return candidate
        }
        let direct = URL(fileURLWithPath: errorDir, isDirectory: true)
        if FileManager.default.fileExists(atPath: direct.path, isDirectory: &isDirectory),
           isDirectory.boolValue {
            return direct
        }
        return nil
    }

    /// Sorted regular files (e.g. screenshots) directly inside `directory`.
    public static func contents(of directory: URL) -> [URL] {
        let manager = FileManager.default
        guard let urls = try? manager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        return urls.filter { url in
            (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }
}
