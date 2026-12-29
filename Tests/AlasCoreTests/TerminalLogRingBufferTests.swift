import XCTest
@testable import AlasCore

final class TerminalLogRingBufferTests: XCTestCase {
    private func makeLine(_ seq: Int, text: String? = nil) -> LogLine {
        LogLine(seq: seq, ansi: text ?? "line \(seq)", levelRaw: "INFO")
    }

    // Break-check target: removing the capacity bound in `append` makes this
    // test fail (count grows past capacity / oldest line is not evicted).
    func testCapacityBoundEvictsOldest() {
        var buffer = LogRingBuffer(capacity: 3)
        for seq in 0..<5 {
            buffer.append(makeLine(seq))
        }
        XCTAssertEqual(buffer.count, 3)
        XCTAssertEqual(buffer.capacity, 3)
        XCTAssertTrue(buffer.isFull)
        XCTAssertEqual(buffer.totalAppended, 5)
        XCTAssertEqual(buffer.droppedCount, 2)
        XCTAssertEqual(buffer.snapshot().map(\.seq), [2, 3, 4])
        XCTAssertEqual(buffer.line(at: 0)?.seq, 2)
        XCTAssertEqual(buffer.line(at: 2)?.seq, 4)
        XCTAssertNil(buffer.line(at: 3))
        XCTAssertNil(buffer.line(at: -1))
    }

    func testWrapsRepeatedlyAndKeepsChronologicalOrder() {
        var buffer = LogRingBuffer(capacity: 4)
        for seq in 0..<10 {
            buffer.append(makeLine(seq))
        }
        XCTAssertEqual(buffer.count, 4)
        XCTAssertEqual(buffer.droppedCount, 6)
        XCTAssertEqual(buffer.snapshot().map(\.seq), [6, 7, 8, 9])
        for index in 0..<4 {
            XCTAssertEqual(buffer.line(at: index)?.seq, 6 + index)
        }
        buffer.append(contentsOf: [makeLine(10), makeLine(11)])
        XCTAssertEqual(buffer.snapshot().map(\.seq), [8, 9, 10, 11])
    }

    func testRemoveAllResetsState() {
        var buffer = LogRingBuffer(capacity: 2)
        buffer.append(contentsOf: [makeLine(0), makeLine(1), makeLine(2)])
        buffer.removeAll()
        XCTAssertTrue(buffer.isEmpty)
        XCTAssertEqual(buffer.count, 0)
        XCTAssertEqual(buffer.totalAppended, 0)
        XCTAssertEqual(buffer.snapshot(), [])
        buffer.append(makeLine(99))
        XCTAssertEqual(buffer.snapshot().map(\.seq), [99])
    }

    func testFilterAndSearchUseFilteredIndexSpace() {
        var buffer = LogRingBuffer(capacity: 100)
        buffer.append(LogLine(seq: 0, ansi: "info tick", levelRaw: "INFO"))
        buffer.append(LogLine(seq: 1, ansi: "warning retry tick", levelRaw: "WARNING"))
        buffer.append(LogLine(seq: 2, ansi: "debug tick", levelRaw: "DEBUG"))
        buffer.append(LogLine(seq: 3, ansi: "ERROR boom TICK", levelRaw: "ERROR"))
        buffer.append(LogLine(seq: 4, ansi: "critical tick", levelRaw: "CRITICAL"))

        XCTAssertEqual(buffer.filtered(.all).map(\.seq), [0, 1, 2, 3, 4])
        XCTAssertEqual(buffer.filtered(.info).map(\.seq), [0, 1, 3, 4])
        XCTAssertEqual(buffer.filtered(.warning).map(\.seq), [1, 3, 4])
        XCTAssertEqual(buffer.filtered(.error).map(\.seq), [3, 4])

        let warningMatches = buffer.search("tick", filter: .warning)
        XCTAssertEqual(warningMatches.map(\.lineIndex), [0, 1, 2])
        XCTAssertEqual(warningMatches.map(\.range.location), [14, 11, 9])

        let errorMatches = buffer.search("tick", filter: .error)
        XCTAssertEqual(errorMatches.map(\.lineIndex), [0, 1])
        XCTAssertEqual(errorMatches.map(\.range.location), [11, 9])

        XCTAssertEqual(buffer.search(""), [])
        XCTAssertEqual(buffer.search("nope"), [])
        // Case-insensitive match reports the UTF-16 range of the original text.
        let upper = buffer.search("TICK", filter: .error, limit: 1)
        XCTAssertEqual(upper, [LogSearchMatch(lineIndex: 0, range: NSRange(location: 11, length: 4))])
    }

    func testSearchReportsEveryOccurrenceOnOneLine() {
        var buffer = LogRingBuffer(capacity: 10)
        buffer.append(LogLine(seq: 0, ansi: "x abc x abc abc", levelRaw: "INFO"))
        let matches = buffer.search("abc")
        XCTAssertEqual(matches.map(\.range), [
            NSRange(location: 2, length: 3),
            NSRange(location: 8, length: 3),
            NSRange(location: 12, length: 3),
        ])
        XCTAssertEqual(matches.map(\.lineIndex), [0, 0, 0])
    }

    func testSearchUTF16RangesWithCJKAndEmoji() {
        var buffer = LogRingBuffer(capacity: 10)
        buffer.append(LogLine(seq: 0, ansi: "前缀😀 target 后缀 target", levelRaw: "INFO"))
        let matches = buffer.search("target")
        XCTAssertEqual(matches.count, 2)
        // "前"(1) + "缀"(1) + "😀"(2) + " "(1) = 5 UTF-16 units.
        XCTAssertEqual(matches[0].range, NSRange(location: 5, length: 6))
        let text = buffer.line(at: 0)!.plainText as NSString
        XCTAssertEqual(text.substring(with: matches[0].range), "target")
        XCTAssertEqual(text.substring(with: matches[1].range), "target")
    }

    func testStress5000LinesWithANSIColorsAndCJK() {
        let capacity = LogRingBuffer.defaultCapacity
        XCTAssertEqual(capacity, 10_000)
        var buffer = LogRingBuffer(capacity: capacity)
        let lineCount = 5_000

        let ansiPalette = [
            "\u{1B}[1;31m",
            "\u{1B}[38;5;214m",
            "\u{1B}[38;2;100;200;255m",
            "\u{1B}[32;44m",
            "\u{1B}[0m",
        ]
        var lines: [LogLine] = []
        lines.reserveCapacity(lineCount)
        let clock = ContinuousClock()
        var parseElapsed: Duration = .zero
        for index in 0..<lineCount {
            let color = ansiPalette[index % ansiPalette.count]
            let token = index % 500 == 0 ? " NEEDLE_\(index)" : ""
            let text = "\(color)┌─ \(String(format: "%04d", index)) 碧蓝航线 配置 完成 │ 进度 \(index % 100)% ─┐\(token)\u{1B}[0m ━━"
            let start = clock.now
            let line = LogLine(seq: index, ansi: text, levelRaw: index % 7 == 0 ? "ERROR" : "INFO")
            parseElapsed += clock.now - start
            lines.append(line)
        }

        let appendStart = clock.now
        buffer.append(contentsOf: lines)
        let appendElapsed = clock.now - appendStart
        let totalElapsed = parseElapsed + appendElapsed
        print("[stress] parsed+appended \(lineCount) ANSI/CJK lines in \(totalElapsed) (parse \(parseElapsed), append \(appendElapsed))")

        XCTAssertEqual(buffer.count, lineCount)
        XCTAssertEqual(buffer.totalAppended, lineCount)
        XCTAssertEqual(buffer.droppedCount, 0)
        XCTAssertLessThanOrEqual(buffer.count, capacity)
        XCTAssertLessThan(totalElapsed, .seconds(10), "5k ANSI+CJK line parse/append should stay well under 10s")

        // Every line was parsed into spans and stripped of escape bytes.
        let first = buffer.line(at: 0)!
        XCTAssertFalse(first.plainText.contains("\u{1B}"))
        XCTAssertTrue(first.plainText.contains("碧蓝航线"))
        XCTAssertTrue(first.plainText.contains("┌─ 0000"))
        XCTAssertEqual(first.spans.map(\.text).joined(), first.plainText)
        XCTAssertEqual(first.level, .error)
        XCTAssertEqual(buffer.line(at: 1)?.level, .info)

        // Search correctness: unique token at a known line.
        let searchStart = clock.now
        let needle = buffer.search("needle_4500")
        let searchElapsed = clock.now - searchStart
        print("[stress] search for unique token across \(buffer.count) lines took \(searchElapsed)")
        XCTAssertLessThan(searchElapsed, .seconds(3), "search should stay well under 3s")
        XCTAssertEqual(needle.count, 1)
        let hit = try! XCTUnwrap(needle.first)
        XCTAssertEqual(hit.lineIndex, 4_500)
        let hitLine = buffer.line(at: 4_500)!
        XCTAssertEqual((hitLine.plainText as NSString).substring(with: hit.range), "NEEDLE_4500")

        // Search across CJK text: every line contains 碧蓝航线.
        let cjkStart = clock.now
        let cjk = buffer.search("碧蓝航线", limit: 10_000)
        let cjkElapsed = clock.now - cjkStart
        print("[stress] CJK search across \(buffer.count) lines took \(cjkElapsed) (\(cjk.count) matches)")
        XCTAssertEqual(cjk.count, lineCount)
        XCTAssertEqual(cjk.first?.lineIndex, 0)
        XCTAssertEqual(cjk.last?.lineIndex, lineCount - 1)
        XCTAssertLessThan(cjkElapsed, .seconds(3))

        // Bounded growth beyond the 10,000-line capacity.
        for index in lineCount..<(lineCount + 5_000) {
            buffer.append(LogLine(seq: index, ansi: "overflow line \(index)", levelRaw: "INFO"))
        }
        XCTAssertEqual(buffer.count, capacity)
        XCTAssertEqual(buffer.totalAppended, 10_000)
        XCTAssertEqual(buffer.droppedCount, 0)
        for index in 10_000..<15_000 {
            buffer.append(LogLine(seq: index, ansi: "overflow line \(index)", levelRaw: "INFO"))
        }
        XCTAssertEqual(buffer.count, capacity)
        XCTAssertEqual(buffer.totalAppended, 15_000)
        XCTAssertEqual(buffer.droppedCount, 5_000)
        XCTAssertEqual(buffer.line(at: 0)?.seq, 5_000)
        XCTAssertEqual(buffer.line(at: capacity - 1)?.seq, 14_999)
    }
}
