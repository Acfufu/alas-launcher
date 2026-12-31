import XCTest
@testable import AlasCore

final class DiagnosticBundleTests: XCTestCase {
    private let fakeToken = "Sup3rSecretTokenValue-XYZ"

    func testSummaryStructurallyRedactsRuntimeTokenAndHomePaths() throws {
        let workspace = try TestWorkspace(label: "diag-redact")
        let paths = workspace.makePaths()
        try writeFile(
            paths.runtimeFile,
            "{\"port\": 22367, \"token\": \"\(fakeToken)\", \"pid\": 4242}")

        let entries = DiagnosticBundle.entries(paths: paths, home: workspace.home.path)
        guard let summary = entries.first(where: { $0.name == "summary.json" }),
              let obj = try JSONSerialization.jsonObject(with: summary.data) as? [String: Any] else {
            return XCTFail("summary.json missing")
        }
        let bridge = obj["bridge"] as? [String: Any]
        assertEqual(bridge?["token"] as? String, "<redacted>")
        assertEqual(bridge?["port"] as? Int, 22367)

        for entry in entries {
            let text = String(decoding: entry.data, as: UTF8.self)
            XCTAssertFalse(
                text.contains(workspace.home.path),
                "entry \(entry.name) leaks synthetic home path")
            XCTAssertFalse(
                text.contains(fakeToken),
                "entry \(entry.name) leaks runtime token")
        }
    }

    func testFreeFormLogsStripSecretsAndHome() throws {
        let workspace = try TestWorkspace(label: "diag-logs")
        let paths = workspace.makePaths()
        try writeFile(
            paths.shellLogFile,
            "request Authorization: Bearer \(fakeToken) at \(workspace.home.path)/secret\n")
        let bigTail = String(repeating: "filler line 0123456789 abcdef\n", count: 500)
        try writeFile(
            paths.bridgeLogFile,
            "OLD-TOP\n" + bigTail + "uvicorn 127.0.0.1 token=\(fakeToken)\n")

        let entries = DiagnosticBundle.entries(paths: paths, home: workspace.home.path)
        guard let shell = entries.first(where: { $0.name == "shell.log" }),
              let bridge = entries.first(where: { $0.name == "bridge.tail.log" }) else {
            return XCTFail("shell.log / bridge.tail.log entries missing")
        }
        let shellText = String(decoding: shell.data, as: UTF8.self)
        XCTAssertFalse(shellText.contains(fakeToken))
        XCTAssertFalse(shellText.contains(workspace.home.path))
        let bridgeText = String(decoding: bridge.data, as: UTF8.self)
        XCTAssertFalse(bridgeText.contains(fakeToken))
        XCTAssertLessThanOrEqual(bridge.data.count, DiagnosticBundle.bridgeTailBytes)
    }

    func testStructuredStateKeepsHashesButRewritesHome() throws {
        let workspace = try TestWorkspace(label: "diag-state")
        let paths = workspace.makePaths()
        let hash = String(repeating: "ab", count: 20)
        try writeFile(
            paths.syncStateFile,
            "{\"appliedHash\": \"\(hash)\", \"bridgePath\": \"\(workspace.home.path)/upstream/alas_bridge\"}")
        try writeFile(
            paths.lastFailureFile,
            "{\"phase\": \"sync\", \"path\": \"\(workspace.home.path)/logs\"}")

        let entries = DiagnosticBundle.entries(paths: paths, home: workspace.home.path)
        guard let sync = entries.first(where: { $0.name == "sync_state.json" }),
              let failure = entries.first(where: { $0.name == "last_failure.json" }) else {
            return XCTFail("state entries missing")
        }
        let syncText = String(decoding: sync.data, as: UTF8.self)
        XCTAssert(syncText.contains(hash), "diagnostically useful hash must survive redaction")
        XCTAssertFalse(syncText.contains(workspace.home.path))
        XCTAssertFalse(String(decoding: failure.data, as: UTF8.self).contains(workspace.home.path))
    }

    func testMissingFilesYieldOnlySyntheticEntries() throws {
        let workspace = try TestWorkspace(label: "diag-empty")
        let paths = workspace.makePaths(useResources: false)
        let names = DiagnosticBundle.entries(paths: paths, home: workspace.home.path)
            .map(\.name)
        assertEqual(Set(names), ["summary.json", "error_index.txt", "crash_index.txt"])
    }

    func testWriteZipRoundtrip() throws {
        let workspace = try TestWorkspace(label: "diag-zip")
        let entries = [
            DiagnosticBundle.Entry(name: "summary.json", data: Data("{\"a\":1}".utf8)),
            DiagnosticBundle.Entry(name: "shell.log", data: Data("hello zip\n".utf8)),
        ]
        let destination = workspace.path("out.zip")
        try DiagnosticBundle.writeZip(entries: entries, to: destination)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        process.arguments = ["-l", destination.path]
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        process.waitUntilExit()
        assertEqual(process.terminationStatus, 0)
        let listing = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        XCTAssert(listing.contains("summary.json"), listing)
        XCTAssert(listing.contains("shell.log"), listing)
    }

    func testWriteZipReplacesExistingFileAndCleansStaging() throws {
        let workspace = try TestWorkspace(label: "diag-zip-overwrite")
        let destination = workspace.path("out.zip")
        try writeFile(destination, "stale garbage that must not survive")
        try DiagnosticBundle.writeZip(
            entries: [DiagnosticBundle.Entry(name: "a.txt", data: Data("ok".utf8))],
            to: destination)
        // A stale non-zip destination must be replaced, not appended into.
        let magic = try Data(contentsOf: destination).prefix(2)
        assertEqual(String(decoding: magic, as: UTF8.self), "PK")
    }
}
