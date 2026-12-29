import XCTest
@testable import AlasCore

final class LastFailureStoreTests: XCTestCase {
    func testSaveLoadRoundtripAndRedaction() throws {
        let workspace = try TestWorkspace(label: "lastfailure")
        let paths = workspace.makePaths(profile: .dev, useResources: false)
        let store = LastFailureStore(paths: paths)
        XCTAssertEqual(store.fileURL, paths.lastFailureFile)
        XCTAssertNil(store.load())

        let stamp = Date(timeIntervalSince1970: 1_767_000_000)
        let saved = store.save(LastFailureRecord(
            timestamp: stamp,
            phase: "startingBridge",
            message: "Authorization: Bearer secret-token token=abc123",
            bridgePid: 4242,
            bridgePort: 22367,
            bridgeLogTail: "Traceback...\nALAS_BRIDGE_TOKEN=zzz\n"
        ))
        XCTAssertEqual(saved.message, "Authorization: <redacted> token=<redacted>")
        XCTAssertFalse(saved.bridgeLogTail.contains("zzz"))
        XCTAssertTrue(saved.bridgeLogTail.contains("Traceback"))

        let loaded = try XCTUnwrap(store.load())
        XCTAssertEqual(loaded.phase, "startingBridge")
        XCTAssertEqual(loaded.bridgePid, 4242)
        XCTAssertEqual(loaded.bridgePort, 22367)
        XCTAssertEqual(loaded.timestamp.timeIntervalSince1970, stamp.timeIntervalSince1970, accuracy: 1.0)
        let rawFile = try readText(store.fileURL)
        XCTAssertFalse(rawFile.contains("secret-token"))
        XCTAssertEqual(posixMode(store.fileURL), 0o600)
        XCTAssertTrue(loaded.summaryText.contains("phase: startingBridge"))
        XCTAssertTrue(loaded.summaryText.contains("bridge pid: 4242"))
        XCTAssertTrue(loaded.summaryText.contains("--- bridge.log tail ---"))

        // A newer failure overwrites the snapshot.
        store.save(LastFailureRecord(timestamp: Date(), phase: "settings", message: "disk full"))
        let overwritten = try XCTUnwrap(store.load())
        XCTAssertEqual(overwritten.phase, "settings")
        XCTAssertNil(overwritten.bridgePid)
        XCTAssertTrue(overwritten.summaryText.contains("error: disk full"))

        store.remove()
        XCTAssertNil(store.load())
    }

    func testCorruptFileReturnsNil() throws {
        let workspace = try TestWorkspace(label: "lastfailure-corrupt")
        let store = LastFailureStore(fileURL: workspace.path("state/last_failure.json"))
        try writeFile(store.fileURL, "{not json")
        XCTAssertNil(store.load())
    }
}
