import Foundation

/// Fixed-capacity FIFO ring buffer of `LogLine`s with bounded memory,
/// chronological access and case-insensitive search.
///
/// When full, the oldest line is overwritten (O(1)) so the newest `capacity`
/// lines are always retained. `capacity` defaults to 10,000 lines.
public struct LogRingBuffer: Sendable, Equatable {
    public static let defaultCapacity = 10_000

    public let capacity: Int
    private var storage: [LogLine] = []
    /// Index in `storage` of the oldest element once the buffer has wrapped.
    private var head: Int = 0
    public private(set) var count: Int = 0
    public private(set) var totalAppended: Int = 0

    public init(capacity: Int = LogRingBuffer.defaultCapacity) {
        self.capacity = max(1, capacity)
        self.storage.reserveCapacity(min(self.capacity, 1024))
    }

    public var isEmpty: Bool { count == 0 }
    public var isFull: Bool { count == capacity }
    /// Number of lines evicted because the capacity bound was exceeded.
    public var droppedCount: Int { max(0, totalAppended - count) }

    public mutating func append(_ line: LogLine) {
        totalAppended += 1
        if storage.count < capacity {
            storage.append(line)
            count = storage.count
        } else {
            storage[head] = line
            head = (head + 1) % capacity
        }
    }

    public mutating func append(contentsOf lines: [LogLine]) {
        for line in lines { append(line) }
    }

    public mutating func removeAll(keepingCapacity: Bool = true) {
        storage.removeAll(keepingCapacity: keepingCapacity)
        head = 0
        count = 0
        totalAppended = 0
    }

    /// Chronological element at `index` (0 = oldest retained line).
    public func line(at index: Int) -> LogLine? {
        guard index >= 0, index < count else { return nil }
        let slot = storage.count < capacity ? index : (head + index) % capacity
        return storage[slot]
    }

    /// All retained lines, oldest first.
    public func snapshot() -> [LogLine] {
        var result: [LogLine] = []
        result.reserveCapacity(count)
        guard count > 0 else { return result }
        if storage.count < capacity {
            result.append(contentsOf: storage)
        } else {
            for offset in 0..<count {
                result.append(storage[(head + offset) % capacity])
            }
        }
        return result
    }

    /// Retained lines passing the level filter, oldest first.
    public func filtered(_ filter: LogLevelFilter) -> [LogLine] {
        guard filter != .all else { return snapshot() }
        return snapshot().filter { filter.matches($0.level) }
    }

    /// Case-insensitive substring search across the filtered view.
    ///
    /// `lineIndex` is the index inside the filtered chronological snapshot
    /// (what the terminal displays under the same filter); `range` is the
    /// UTF-16 match range within that line's `plainText`.
    public func search(
        _ query: String,
        filter: LogLevelFilter = .all,
        limit: Int = Int.max
    ) -> [LogSearchMatch] {
        guard !query.isEmpty, limit > 0, count > 0 else { return [] }
        return LogSearch.matches(in: filtered(filter), query: query, limit: limit)
    }
}
