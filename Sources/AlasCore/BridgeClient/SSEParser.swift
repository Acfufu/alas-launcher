import Foundation

/// One Server-Sent Event frame (`event:`, `id:`, `data:` fields).
public struct SSEEvent: Sendable, Equatable {
    public let id: String?
    public let event: String?
    public let data: String

    public init(id: String? = nil, event: String? = nil, data: String) {
        self.id = id
        self.event = event
        self.data = data
    }

    /// Decode the JSON payload carried in `data` (bridge events are JSON objects).
    public func jsonData() -> Data? {
        data.data(using: .utf8)
    }
}

/// Incremental Server-Sent Events line parser.
///
/// Handles arbitrary chunk boundaries (including multi-byte UTF-8 split across
/// chunks), LF / CRLF / CR line endings (CRLF split across chunks), multiline
/// `data:` fields (joined with `\n`), comments (`:`), and fields without a
/// value. A blank line dispatches the accumulated event.
public struct SSEParser: Sendable {
    private var buffer: [UInt8] = []
    private var eventID: String?
    private var eventName: String?
    private var dataLines: [String] = []

    public init() {}

    /// Feed raw bytes; returns every event completed by this chunk.
    public mutating func feed(_ data: Data) -> [SSEEvent] {
        buffer.append(contentsOf: data)
        return drain()
    }

    /// Convenience for tests: feed UTF-8 text.
    public mutating func feed(_ text: String) -> [SSEEvent] {
        feed(Data(text.utf8))
    }

    /// Flush a trailing unterminated line/event at end of stream.
    public mutating func finish() -> [SSEEvent] {
        var events: [SSEEvent] = []
        if !buffer.isEmpty {
            let line = String(decoding: buffer, as: UTF8.self)
            buffer.removeAll(keepingCapacity: false)
            process(line: line, into: &events)
        }
        dispatch(into: &events)
        return events
    }

    private mutating func drain() -> [SSEEvent] {
        var events: [SSEEvent] = []
        var lineStart = 0
        var index = 0
        while index < buffer.count {
            let byte = buffer[index]
            if byte == 0x0A { // LF
                let line = String(decoding: buffer[lineStart..<index], as: UTF8.self)
                process(line: line, into: &events)
                index += 1
                lineStart = index
            } else if byte == 0x0D { // CR (maybe CRLF split across chunks)
                if index == buffer.count - 1 {
                    // Hold until next chunk reveals whether LF follows.
                    break
                }
                let line = String(decoding: buffer[lineStart..<index], as: UTF8.self)
                process(line: line, into: &events)
                if buffer[index + 1] == 0x0A {
                    index += 2
                } else {
                    index += 1
                }
                lineStart = index
            } else {
                index += 1
            }
        }
        if lineStart > 0 {
            buffer.removeFirst(lineStart)
        }
        return events
    }

    private mutating func process(line: String, into events: inout [SSEEvent]) {
        if line.isEmpty {
            dispatch(into: &events)
            return
        }
        if line.hasPrefix(":") {
            return // comment / heartbeat comment
        }
        let field: String
        let value: String
        if let colonIndex = line.firstIndex(of: ":") {
            field = String(line[..<colonIndex])
            var rest = line[line.index(after: colonIndex)...]
            if rest.hasPrefix(" ") {
                rest = rest.dropFirst()
            }
            value = String(rest)
        } else {
            field = line
            value = ""
        }
        switch field {
        case "data":
            dataLines.append(value)
        case "event":
            eventName = value
        case "id":
            if !value.contains("\0") {
                eventID = value
            }
        case "retry":
            break
        default:
            break
        }
    }

    private mutating func dispatch(into events: inout [SSEEvent]) {
        if dataLines.isEmpty && eventName == nil && eventID == nil {
            return
        }
        let data = dataLines.joined(separator: "\n")
        events.append(SSEEvent(id: eventID, event: eventName, data: data))
        eventID = nil
        eventName = nil
        dataLines = []
    }
}

// MARK: - Reconnect policy / cursor state

public struct SSEReconnectPolicy: Sendable, Equatable {
    public var initialDelay: TimeInterval
    public var maxDelay: TimeInterval
    public var multiplier: Double
    /// Maximum number of reconnect attempts after failures; `nil` = unlimited.
    public var maxAttempts: Int?

    public static let `default` = SSEReconnectPolicy()

    public init(
        initialDelay: TimeInterval = 0.5,
        maxDelay: TimeInterval = 10,
        multiplier: Double = 2,
        maxAttempts: Int? = nil
    ) {
        self.initialDelay = initialDelay
        self.maxDelay = maxDelay
        self.multiplier = multiplier
        self.maxAttempts = maxAttempts
    }
}

/// Pure reconnect/cursor state machine for the SSE client, kept separate from
/// networking so it can be unit tested deterministically.
public struct SSEReconnectState: Sendable, Equatable {
    public let policy: SSEReconnectPolicy
    /// Last real event id seen (heartbeats carry no id and do not move it).
    public private(set) var lastEventID: String?
    /// Consecutive failed connection attempts since the last successful connect.
    public private(set) var attempt: Int = 0

    public init(policy: SSEReconnectPolicy = .default, lastEventID: String? = nil) {
        self.policy = policy
        self.lastEventID = lastEventID
    }

    /// Record an incoming event. Only non-empty ids move the cursor.
    public mutating func recordEvent(id: String?) {
        if let id, !id.isEmpty {
            lastEventID = id
        }
    }

    /// Called after a 200 response is received: resets the backoff.
    public mutating func connectionSucceeded() {
        attempt = 0
    }

    /// Record a disconnect/failure; returns the backoff delay before the next
    /// attempt (and increments `attempt`), or `nil` when retries are exhausted.
    public mutating func connectionFailed() -> TimeInterval? {
        if let maxAttempts = policy.maxAttempts, attempt >= maxAttempts {
            return nil
        }
        let delay = min(policy.maxDelay, policy.initialDelay * pow(policy.multiplier, Double(attempt)))
        attempt += 1
        return delay
    }

    /// Reset cursor + backoff (e.g. when pointing at a brand-new bridge).
    public mutating func reset() {
        lastEventID = nil
        attempt = 0
    }
}

/// Connection state reported alongside SSE events (offline state for the UI).
public enum BridgeConnectionState: Sendable, Equatable {
    case connecting
    case connected
    case reconnecting(attempt: Int, delay: TimeInterval)
    case offline(reason: String)
}

public enum BridgeStreamUpdate: Sendable, Equatable {
    case connection(BridgeConnectionState)
    case event(SSEEvent)
}
