import XCTest
@testable import AlasCore

final class SSEParserTests: XCTestCase {
    func testParsesEventFieldsAndJSONPayload() throws {
        var parser = SSEParser()
        let events = parser.feed("id: 1\nevent: status\ndata: {\"instance\":\"alas\",\"alive\":true}\n\n")
        XCTAssertEqual(events.count, 1)
        let event = try XCTUnwrap(events.first)
        XCTAssertEqual(event.id, "1")
        XCTAssertEqual(event.event, "status")
        XCTAssertEqual(event.data, "{\"instance\":\"alas\",\"alive\":true}")
        let json = try XCTUnwrap(event.jsonData())
        let decoded = try JSONDecoder().decode([String: JSONValue].self, from: json)
        XCTAssertEqual(decoded["instance"], .string("alas"))
        XCTAssertEqual(decoded["alive"], .bool(true))
    }

    func testHeartbeatCommentsAreIgnored() {
        var parser = SSEParser()
        XCTAssertEqual(parser.feed(": heartbeat\n\n"), [])
        XCTAssertEqual(parser.feed(": keepalive\n: another\n\n"), [])

        let events = parser.feed(": comment\nid: 2\nevent: heartbeat\ndata: {}\n\n")
        XCTAssertEqual(events, [SSEEvent(id: "2", event: "heartbeat", data: "{}")])
    }

    func testHeartbeatWithoutIDDoesNotProduceIDField() {
        var parser = SSEParser()
        let events = parser.feed("event: heartbeat\ndata: {}\n\nevent: status\nid: 9\ndata: x\n\n")
        XCTAssertEqual(events, [
            SSEEvent(id: nil, event: "heartbeat", data: "{}"),
            SSEEvent(id: "9", event: "status", data: "x"),
        ])
    }

    func testMultipleEventsInOneChunk() {
        var parser = SSEParser()
        let events = parser.feed("id: 1\ndata: one\n\nid: 2\ndata: two\n\nid: 3\nevent: three\ndata: 3\n\n")
        XCTAssertEqual(events, [
            SSEEvent(id: "1", event: nil, data: "one"),
            SSEEvent(id: "2", event: nil, data: "two"),
            SSEEvent(id: "3", event: "three", data: "3"),
        ])
    }

    func testChunkBoundariesByteByByte() {
        let stream = "id: 7\nevent: tick\ndata: hello\n\nid: 8\ndata: line1\ndata: line2\n\n"
        var parser = SSEParser()
        var collected: [SSEEvent] = []
        let bytes = Array(stream.utf8)
        for (index, byte) in bytes.enumerated() {
            let events = parser.feed(Data([byte]))
            if index < bytes.count - 1 {
                // Nothing complete until the second blank line of the first event.
            }
            collected.append(contentsOf: events)
        }
        XCTAssertEqual(collected, [
            SSEEvent(id: "7", event: "tick", data: "hello"),
            SSEEvent(id: "8", event: nil, data: "line1\nline2"),
        ])
        XCTAssertEqual(parser.finish(), [])
    }

    func testNoEventUntilBlankLine() {
        var parser = SSEParser()
        XCTAssertEqual(parser.feed("id: 1\ndata: partial\n"), [])
        XCTAssertEqual(parser.feed("data: more\n"), [])
        let events = parser.feed("\n")
        XCTAssertEqual(events, [SSEEvent(id: "1", event: nil, data: "partial\nmore")])
    }

    func testCRLFAndBareCRLineEndings() {
        var parser = SSEParser()
        let events = parser.feed("data: a\r\n\r\ndata: b\r\rdata: c\n\n")
        XCTAssertEqual(events, [
            SSEEvent(id: nil, event: nil, data: "a"),
            SSEEvent(id: nil, event: nil, data: "b"),
            SSEEvent(id: nil, event: nil, data: "c"),
        ])
    }

    func testCRLFSplitAcrossChunks() {
        var parser = SSEParser()
        XCTAssertEqual(parser.feed("data: ok\r"), [])
        XCTAssertEqual(parser.feed("\n\r"), [])
        let events = parser.feed("\n")
        XCTAssertEqual(events, [SSEEvent(id: nil, event: nil, data: "ok")])
        XCTAssertEqual(parser.feed("data: next\r\n\r\n"), [SSEEvent(id: nil, event: nil, data: "next")])
    }

    func testMultilineDataJoinedWithNewline() {
        var parser = SSEParser()
        let events = parser.feed("data: first\ndata: second\ndata: third\n\n")
        XCTAssertEqual(events, [SSEEvent(id: nil, event: nil, data: "first\nsecond\nthird")])
    }

    func testFieldWithoutColonAndSpaceHandling() {
        var parser = SSEParser()
        XCTAssertEqual(
            parser.feed("data\n\n"),
            [SSEEvent(id: nil, event: nil, data: "")]
        )
        XCTAssertEqual(
            parser.feed("data:no-space\n\n"),
            [SSEEvent(id: nil, event: nil, data: "no-space")]
        )
        XCTAssertEqual(
            parser.feed("data:  two\n\n"),
            [SSEEvent(id: nil, event: nil, data: " two")]
        )
        XCTAssertEqual(
            parser.feed("event:update\ndata: y\n\ndata: z\n\n"),
            [
                SSEEvent(id: nil, event: "update", data: "y"),
                SSEEvent(id: nil, event: nil, data: "z"),
            ]
        )
        // Unknown fields are ignored.
        XCTAssertEqual(
            parser.feed("foo: bar\nretry: 100\ndata: kept\n\n"),
            [SSEEvent(id: nil, event: nil, data: "kept")]
        )
    }

    func testIDContainingNULIsIgnored() {
        var parser = SSEParser()
        let events = parser.feed("id: good\ndata: a\n\nid: bad\u{0}id\ndata: b\n\nid\ndata: c\n\n")
        XCTAssertEqual(events, [
            SSEEvent(id: "good", event: nil, data: "a"),
            SSEEvent(id: nil, event: nil, data: "b"),
            SSEEvent(id: "", event: nil, data: "c"),
        ])
    }

    func testUTF8MultibyteSplitAcrossChunks() {
        let text = "data: 你好，世界\n\n"
        let bytes = Array(text.utf8)
        var parser = SSEParser()
        var events: [SSEEvent] = []
        // Feed 1 byte at a time so multi-byte sequences are split across chunks.
        for byte in bytes {
            events.append(contentsOf: parser.feed(Data([byte])))
        }
        XCTAssertEqual(events, [SSEEvent(id: nil, event: nil, data: "你好，世界")])
        XCTAssertEqual(parser.finish(), [])
    }

    func testFinishFlushesTrailingEventWithoutNewline() {
        var parser = SSEParser()
        XCTAssertEqual(parser.feed("id: 9\ndata: tail"), [])
        XCTAssertEqual(parser.finish(), [SSEEvent(id: "9", event: nil, data: "tail")])
        XCTAssertEqual(parser.finish(), [])
        XCTAssertEqual(parser.feed("\n\n"), [])
    }

    func testEmptyInputProducesNothing() {
        var parser = SSEParser()
        XCTAssertEqual(parser.feed(""), [])
        XCTAssertEqual(parser.feed("\n"), [])
        XCTAssertEqual(parser.feed("\r\n"), [])
        XCTAssertEqual(parser.finish(), [])
    }
}

final class SSEReconnectStateTests: XCTestCase {
    func testDefaultPolicyValues() {
        let policy = SSEReconnectPolicy.default
        XCTAssertEqual(policy.initialDelay, 0.5)
        XCTAssertEqual(policy.maxDelay, 10)
        XCTAssertEqual(policy.multiplier, 2)
        XCTAssertNil(policy.maxAttempts)
    }

    func testCursorUpdatesOnlyOnNonEmptyID() {
        var state = SSEReconnectState()
        XCTAssertNil(state.lastEventID)

        state.recordEvent(id: nil)
        XCTAssertNil(state.lastEventID)
        state.recordEvent(id: "")
        XCTAssertNil(state.lastEventID)
        state.recordEvent(id: "5")
        XCTAssertEqual(state.lastEventID, "5")
        // Heartbeats carry no id and must not clear/move the cursor.
        state.recordEvent(id: nil)
        XCTAssertEqual(state.lastEventID, "5")
        state.recordEvent(id: "")
        XCTAssertEqual(state.lastEventID, "5")
        state.recordEvent(id: "6")
        XCTAssertEqual(state.lastEventID, "6")

        let seeded = SSEReconnectState(lastEventID: "42")
        XCTAssertEqual(seeded.lastEventID, "42")
    }

    func testBackoffProgressionCappedAndResetOnSuccess() {
        let policy = SSEReconnectPolicy(initialDelay: 0.5, maxDelay: 4, multiplier: 2, maxAttempts: nil)
        var state = SSEReconnectState(policy: policy)
        XCTAssertEqual(state.attempt, 0)

        XCTAssertEqual(state.connectionFailed(), 0.5)
        XCTAssertEqual(state.attempt, 1)
        XCTAssertEqual(state.connectionFailed(), 1.0)
        XCTAssertEqual(state.attempt, 2)
        XCTAssertEqual(state.connectionFailed(), 2.0)
        XCTAssertEqual(state.attempt, 3)
        XCTAssertEqual(state.connectionFailed(), 4.0)
        XCTAssertEqual(state.attempt, 4)
        XCTAssertEqual(state.connectionFailed(), 4.0)
        XCTAssertEqual(state.attempt, 5)
        XCTAssertEqual(state.connectionFailed(), 4.0)
        XCTAssertEqual(state.attempt, 6)

        state.recordEvent(id: "77")
        state.connectionSucceeded()
        XCTAssertEqual(state.attempt, 0)
        XCTAssertEqual(state.lastEventID, "77", "cursor survives a successful reconnect")
        XCTAssertEqual(state.connectionFailed(), 0.5)
        XCTAssertEqual(state.attempt, 1)
    }

    func testMaxAttemptsExhaustion() {
        let policy = SSEReconnectPolicy(initialDelay: 0.5, maxDelay: 10, multiplier: 2, maxAttempts: 2)
        var state = SSEReconnectState(policy: policy, lastEventID: "3")
        XCTAssertEqual(state.connectionFailed(), 0.5)
        XCTAssertEqual(state.attempt, 1)
        XCTAssertEqual(state.connectionFailed(), 1.0)
        XCTAssertEqual(state.attempt, 2)
        XCTAssertNil(state.connectionFailed())
        XCTAssertEqual(state.attempt, 2)
        XCTAssertEqual(state.lastEventID, "3")

        // A successful connection restores the attempt budget.
        state.connectionSucceeded()
        XCTAssertEqual(state.attempt, 0)
        XCTAssertEqual(state.connectionFailed(), 0.5)
        XCTAssertEqual(state.attempt, 1)
    }

    func testZeroMaxAttemptsNeverRetries() {
        let policy = SSEReconnectPolicy(initialDelay: 0.5, maxDelay: 10, multiplier: 2, maxAttempts: 0)
        var state = SSEReconnectState(policy: policy)
        XCTAssertNil(state.connectionFailed())
        XCTAssertEqual(state.attempt, 0)
    }

    func testResetClearsCursorAndBackoff() {
        var state = SSEReconnectState(lastEventID: "10")
        _ = state.connectionFailed()
        _ = state.connectionFailed()
        XCTAssertEqual(state.attempt, 2)
        state.reset()
        XCTAssertNil(state.lastEventID)
        XCTAssertEqual(state.attempt, 0)
        XCTAssertEqual(state.connectionFailed(), 0.5)
    }

    func testConnectionStateRepresentations() {
        let states: [BridgeConnectionState] = [
            .connecting,
            .connected,
            .reconnecting(attempt: 2, delay: 1.5),
            .offline(reason: "connection refused"),
        ]
        XCTAssertEqual(states[0], .connecting)
        XCTAssertEqual(states[1], .connected)
        XCTAssertEqual(states[2], .reconnecting(attempt: 2, delay: 1.5))
        XCTAssertEqual(states[3], .offline(reason: "connection refused"))
        XCTAssertNotEqual(states[1], states[0])
    }
}
