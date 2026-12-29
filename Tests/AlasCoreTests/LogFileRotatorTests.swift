import XCTest
@testable import AlasCore

final class LogFileRotatorTests: XCTestCase {
    func testRotateIfNeededOnlyAtThreshold() throws {
        let workspace = try TestWorkspace(label: "rotator")
        let url = workspace.path("bridge.log")
        try writeFile(url, String(repeating: "a", count: 99))
        try LogFileRotator.rotateIfNeeded(fileURL: url, maxBytes: 100, maxFiles: 3)
        XCTAssertTrue(fileExists(url))
        XCTAssertFalse(fileExists(URL(fileURLWithPath: url.path + ".1")))

        try writeFile(url, String(repeating: "b", count: 100))
        try LogFileRotator.rotateIfNeeded(fileURL: url, maxBytes: 100, maxFiles: 3)
        XCTAssertFalse(fileExists(url))
        XCTAssertEqual(try readText(URL(fileURLWithPath: url.path + ".1")).count, 100)
    }

    func testRotateShiftsChainAndDropsOldest() throws {
        let workspace = try TestWorkspace(label: "rotator-chain")
        let url = workspace.path("shell.log")
        let base = url.path
        try writeFile(url, "current")
        try writeFile(URL(fileURLWithPath: base + ".1"), "one")
        try writeFile(URL(fileURLWithPath: base + ".2"), "two")

        LogFileRotator.rotate(fileURL: url, maxFiles: 3)
        XCTAssertFalse(fileExists(url))
        XCTAssertEqual(try readText(URL(fileURLWithPath: base + ".1")), "current")
        XCTAssertEqual(try readText(URL(fileURLWithPath: base + ".2")), "one")
    }

    func testShellLogRotatesOversizedFileOnConfigure() throws {
        let workspace = try TestWorkspace(label: "rotator-configure")
        let url = workspace.path("logs/shell.log")
        try writeFile(url, String(repeating: "x", count: 512))
        let log = ShellLog(fileURL: url, level: .info, subsystem: nil, maxFileBytes: 256, maxFileCount: 3)
        XCTAssertFalse(fileExists(url))
        XCTAssertEqual(try readText(URL(fileURLWithPath: url.path + ".1")).count, 512)
        log.info(.lifecycle, "fresh session")
        XCTAssertTrue(try readText(url).contains("fresh session"))
    }
}
