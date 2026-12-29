import XCTest
@testable import AlasCore

final class ShellLogSettingsTests: XCTestCase {
    func testDefaultMigrationInvalidValueAndRoundtrip() throws {
        let workspace = try TestWorkspace(label: "settings-shelllog")
        let store = AppSettingsStore(fileURL: workspace.path("state/settings.json"), profile: .dev)
        XCTAssertEqual(store.load().shellLogLevel, .info)

        try writeFile(store.fileURL, "{\"port\": 22367, \"shellLogLevel\": \"debug\"}")
        XCTAssertEqual(store.load().shellLogLevel, .debug)

        try writeFile(store.fileURL, "{\"port\": 22367, \"shellLogLevel\": \"verbose\"}")
        XCTAssertEqual(store.load().shellLogLevel, .info)

        var settings = AppSettings.defaults(profile: .dev)
        settings.shellLogLevel = .warning
        try store.save(settings)
        XCTAssertEqual(store.load().shellLogLevel, .warning)
        XCTAssertEqual(store.load(), settings)
    }
}
