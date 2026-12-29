import XCTest
@testable import AlasCore

final class TerminalANSIParserTests: XCTestCase {
    func testPlainTextIsSinglePlainSpan() {
        let spans = ANSIParser.parse("hello world")
        XCTAssertEqual(spans, [ANSISpan(text: "hello world", style: .plain)])
        XCTAssertEqual(ANSIParser.parse(""), [])
    }

    func testStandardColorsAndBoldWithReset() {
        let spans = ANSIParser.parse("\u{1B}[1;31mbold red\u{1B}[0m normal")
        XCTAssertEqual(spans.count, 2)
        XCTAssertEqual(spans[0].text, "bold red")
        XCTAssertTrue(spans[0].style.bold)
        XCTAssertEqual(spans[0].style.foreground, ANSIColor.palette16[1])
        XCTAssertEqual(spans[1], ANSISpan(text: " normal", style: .plain))
    }

    func testBrightAndBackgroundColors() {
        let spans = ANSIParser.parse("\u{1B}[92mA\u{1B}[44mB\u{1B}[49;39mC")
        XCTAssertEqual(spans.count, 3)
        XCTAssertEqual(spans[0].style.foreground, ANSIColor.palette16[10])
        XCTAssertEqual(spans[1].style.foreground, ANSIColor.palette16[10])
        XCTAssertEqual(spans[1].style.background, ANSIColor.palette16[4])
        XCTAssertEqual(spans[2], ANSISpan(text: "C", style: .plain))
    }

    func test256Color() {
        let spans = ANSIParser.parse("\u{1B}[38;5;208mX\u{1B}[48;5;21mY")
        XCTAssertEqual(spans.count, 2)
        XCTAssertEqual(spans[0].style.foreground, ANSIColor.indexed(208))
        XCTAssertEqual(spans[1].style.foreground, ANSIColor.indexed(208))
        XCTAssertEqual(spans[1].style.background, ANSIColor.indexed(21))
        XCTAssertEqual(ANSIColor.indexed(0), ANSIColor.palette16[0])
        XCTAssertEqual(ANSIColor.indexed(15), ANSIColor.palette16[15])
        XCTAssertEqual(ANSIColor.indexed(16), ANSIColor(red: 0, green: 0, blue: 0))
        XCTAssertEqual(ANSIColor.indexed(231), ANSIColor(red: 255, green: 255, blue: 255))
        XCTAssertEqual(ANSIColor.indexed(232), ANSIColor(red: 8, green: 8, blue: 8))
        XCTAssertEqual(ANSIColor.indexed(255), ANSIColor(red: 238, green: 238, blue: 238))
        XCTAssertNil(ANSIColor.indexed(256))
        XCTAssertNil(ANSIColor.indexed(-1))
    }

    func testTrueColorSemicolonAndColonForms() {
        let spans = ANSIParser.parse(
            "\u{1B}[38;2;12;34;56mA\u{1B}[48;2;255;128;0mB\u{1B}[38:2::1:2:3mC\u{1B}[38:2:4:5:6mD\u{1B}[38:5:100mE"
        )
        XCTAssertEqual(spans.count, 5)
        XCTAssertEqual(spans[0].style.foreground, ANSIColor(red: 12, green: 34, blue: 56))
        XCTAssertEqual(spans[1].style.background, ANSIColor(red: 255, green: 128, blue: 0))
        XCTAssertEqual(spans[2].style.foreground, ANSIColor(red: 1, green: 2, blue: 3))
        XCTAssertEqual(spans[3].style.foreground, ANSIColor(red: 4, green: 5, blue: 6))
        XCTAssertEqual(spans[4].style.foreground, ANSIColor.indexed(100))
    }

    func testAttributesAndIndividualResets() {
        let spans = ANSIParser.parse("\u{1B}[1;2;3;4;7;9mA\u{1B}[22mB\u{1B}[23mC\u{1B}[24mD\u{1B}[27mE\u{1B}[29mF")
        XCTAssertEqual(spans.count, 6)
        let first = spans[0].style
        XCTAssertTrue(first.bold && first.dim && first.italic && first.underline && first.inverse && first.strikethrough)
        XCTAssertFalse(spans[1].style.bold)
        XCTAssertFalse(spans[1].style.dim)
        XCTAssertTrue(spans[1].style.italic)
        XCTAssertFalse(spans[2].style.italic)
        XCTAssertTrue(spans[2].style.underline)
        XCTAssertFalse(spans[3].style.underline)
        XCTAssertTrue(spans[3].style.inverse)
        XCTAssertFalse(spans[4].style.inverse)
        XCTAssertTrue(spans[4].style.strikethrough)
        XCTAssertFalse(spans[5].style.strikethrough)
        XCTAssertTrue(spans[5].style.isPlain)
    }

    func testNonSGRSequencesAreStripped() {
        XCTAssertEqual(ANSIParser.strip("\u{1B}[2J\u{1B}[Hclean"), "clean")
        XCTAssertEqual(ANSIParser.strip("\u{1B}]0;window title\u{07}ok"), "ok")
        XCTAssertEqual(ANSIParser.strip("\u{1B}]8;;https://example.com\u{1B}\\linked"), "linked")
        XCTAssertEqual(ANSIParser.strip("\u{1B}(Bcharset"), "charset")
        XCTAssertEqual(ANSIParser.strip("a\u{1B}[1mb\u{1B}[0mc"), "abc")
    }

    func testAdjacentSameStyleSpansAreMerged() {
        let spans = ANSIParser.parse("a\u{1B}[0mb")
        XCTAssertEqual(spans, [ANSISpan(text: "ab", style: .plain)])
        let colored = ANSIParser.parse("\u{1B}[31mred\u{1B}[39mafter")
        XCTAssertEqual(colored.count, 2)
        XCTAssertEqual(colored[0].text, "red")
        XCTAssertEqual(colored[1].text, "after")
    }

    func testCJKBoxDrawingAndEmojiPreserved() {
        let text = "┌── 碧蓝航线 ──┐\n│ 配置完成 ✅ │\n└──────────────┘"
        let ansi = "\u{1B}[38;2;100;200;50m\(text)\u{1B}[0m"
        let spans = ANSIParser.parse(ansi)
        XCTAssertEqual(spans.count, 1)
        XCTAssertEqual(spans[0].text, text)
        XCTAssertEqual(spans[0].style.foreground, ANSIColor(red: 100, green: 200, blue: 50))
        XCTAssertEqual(ANSIParser.strip(ansi), text)
    }

    func testMalformedAndOutOfRangeValuesAreTolerated() {
        // Out-of-range channels clamp; incomplete sequences at end are dropped.
        let spans = ANSIParser.parse("\u{1B}[38;2;300;0;0mX")
        XCTAssertEqual(spans.first?.style.foreground, ANSIColor(red: 255, green: 0, blue: 0))
        let truncated = ANSIParser.parse("ok\u{1B}[")
        XCTAssertEqual(truncated, [ANSISpan(text: "ok", style: .plain)])
        let unknown = ANSIParser.parse("\u{1B}[999mtext")
        XCTAssertEqual(unknown, [ANSISpan(text: "text", style: .plain)])
        // Empty SGR parameter is treated as reset.
        let empty = ANSIParser.parse("\u{1B}[1m\u{1B}[mX")
        XCTAssertEqual(empty, [ANSISpan(text: "X", style: .plain)])
    }
}
