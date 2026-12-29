import Foundation
import AlasCore

/// Which log stream the terminal is showing: ALAS bridge/backend logs or
/// first-party shell logs.
enum TerminalLogSource: String, CaseIterable, Hashable {
    case alas
    case shell
}

/// Main-actor buffer connecting SSE log ingestion to the AppKit terminal.
///
/// Lines are appended into the bounded 10,000-line `LogRingBuffer`; the
/// `NSTextView` coordinator drains `pending` every 50ms (batched flush).
@MainActor
final class LogStore {
    private(set) var ring = LogRingBuffer(capacity: LogRingBuffer.defaultCapacity)
    private var pending: [LogLine] = []
    private var fallbackSequence = -1

    var count: Int { ring.count }
    var droppedCount: Int { ring.droppedCount }
    var isPaused = false

    func append(_ line: LogLine) {
        ring.append(line)
        pending.append(line)
        if pending.count > LogRingBuffer.defaultCapacity {
            pending.removeFirst(pending.count - LogRingBuffer.defaultCapacity)
        }
    }

    func drainPending() -> [LogLine] {
        guard !pending.isEmpty else { return [] }
        let lines = pending
        pending.removeAll(keepingCapacity: true)
        return lines
    }

    func clear() {
        ring.removeAll()
        pending.removeAll()
    }

    func snapshot(_ filter: LogLevelFilter) -> [LogLine] {
        ring.filtered(filter)
    }

    func nextFallbackSeq() -> Int {
        fallbackSequence -= 1
        return fallbackSequence
    }
}
