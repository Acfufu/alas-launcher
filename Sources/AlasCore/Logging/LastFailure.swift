import Foundation

/// Latest real failure of the shell/engine, persisted to
/// `state/last_failure.json` (overwritten on every new failure).
public struct LastFailureRecord: Codable, Sendable, Equatable {
    public let timestamp: Date
    /// Logical phase where the failure happened (`startingBridge`,
    /// `settings`, `scheduler`, …).
    public let phase: String
    public let message: String
    public let bridgePid: Int32?
    public let bridgePort: Int?
    /// Tail of `bridge.log` (last ~2 KB) captured at failure time.
    public let bridgeLogTail: String

    public init(
        timestamp: Date = Date(),
        phase: String,
        message: String,
        bridgePid: Int32? = nil,
        bridgePort: Int? = nil,
        bridgeLogTail: String = ""
    ) {
        self.timestamp = timestamp
        self.phase = phase
        self.message = message
        self.bridgePid = bridgePid
        self.bridgePort = bridgePort
        self.bridgeLogTail = bridgeLogTail
    }

    /// Readable single-block text shown in Diagnostics and copied to the
    /// pasteboard.
    public var summaryText: String {
        var lines: [String] = []
        lines.append("time: \(ISO8601DateFormatter().string(from: timestamp))")
        lines.append("phase: \(phase)")
        lines.append("error: \(message)")
        if let bridgePid {
            lines.append("bridge pid: \(bridgePid)")
        }
        if let bridgePort {
            lines.append("bridge port: \(bridgePort)")
        }
        let tail = bridgeLogTail.trimmingCharacters(in: .whitespacesAndNewlines)
        if !tail.isEmpty {
            lines.append("--- bridge.log tail ---")
            lines.append(tail)
        }
        return lines.joined(separator: "\n")
    }
}

/// Atomic JSON store for `LastFailureRecord`; redacts credentials on save.
public struct LastFailureStore: Sendable {
    public let fileURL: URL

    public init(paths: AppPaths) {
        self.fileURL = paths.lastFailureFile
    }

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    /// Redact + persist `record`, returning the sanitized copy that was stored.
    @discardableResult
    public func save(_ record: LastFailureRecord) -> LastFailureRecord {
        let sanitized = LastFailureRecord(
            timestamp: record.timestamp,
            phase: ShellLog.redact(record.phase),
            message: ShellLog.redact(record.message),
            bridgePid: record.bridgePid,
            bridgePort: record.bridgePort,
            bridgeLogTail: ShellLog.redact(record.bridgeLogTail)
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(sanitized) {
            try? AtomicFile.write(data, to: fileURL, posixPermissions: 0o600)
        }
        return sanitized
    }

    public func load() -> LastFailureRecord? {
        guard let data = try? Data(contentsOf: fileURL) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(LastFailureRecord.self, from: data)
    }

    public func remove() {
        try? FileManager.default.removeItem(at: fileURL)
    }
}
