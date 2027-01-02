import XCTest
@testable import AlasCore

final class AppSettingsTests: XCTestCase {
    func testDefaultsPerProfile() throws {
        let prod = AppSettings.defaults(profile: .prod)
        XCTAssertEqual(prod.port, 22267)
        XCTAssertNil(prod.language)
        XCTAssertTrue(prod.autoStartEngine)
        XCTAssertFalse(prod.launchAtLogin)
        XCTAssertEqual(prod.ocrBackend, .cpu)
        XCTAssertNil(prod.uvPath)
        XCTAssertTrue(prod.autoUpdateUpstream)
        XCTAssertTrue(prod.closeToTray)
        XCTAssertTrue(prod.hideDockInBackground)
        XCTAssertTrue(prod.showMenuBarIcon)
        XCTAssertEqual(prod.emulatorControlTier, .manual)
        XCTAssertFalse(prod.emulatorDefaultHeadless)
        XCTAssertFalse(prod.emulatorQuickSwitch)
        XCTAssertEqual(prod.emulatorIdleRestartMode, .standard)
        XCTAssertEqual(prod.logRetentionDays, 14)
        XCTAssertEqual(prod.logSizeLimitGB, 5.0)
        XCTAssertTrue(prod.notifyEnabled)
        XCTAssertTrue(prod.notifySchedulerDeath)
        XCTAssertFalse(prod.notifyTaskComplete)
        XCTAssertTrue(prod.notifyEmulatorEvents)
        XCTAssertFalse(prod.notifyOnepush)
        XCTAssertFalse(prod.useDevResources)
        XCTAssertNil(prod.devResourcesPath)
        XCTAssertEqual(prod.appearanceMode, .system)
        XCTAssertEqual(prod.backgroundMaterial, .liquidGlass)
        XCTAssertEqual(prod.glassTranslucency, DesignMath.defaultTranslucency, accuracy: 0.0001)
        XCTAssertTrue(prod.rimGlintEnabled)
        XCTAssertFalse(prod.terminalTranslucentBackground)
        XCTAssertFalse(prod.terminalForceDarkSurface)
        XCTAssertFalse(prod.floatingStatusPillEnabled)
        XCTAssertFalse(prod.notchIslandHUDEnabled)
        XCTAssertTrue(prod.notchIslandHoverEnabled)
        XCTAssertFalse(prod.desktopWidgetEnabled)
        XCTAssertEqual(prod.workspaceLayout, .default)

        let dev = AppSettings.defaults(profile: .dev)
        XCTAssertEqual(dev.port, 22367)
        XCTAssertEqual(prod, AppSettings(port: AppPaths.prodDefaultPort))
        XCTAssertEqual(dev, AppSettings(port: AppPaths.devDefaultPort))
    }

    func testEnumRawValues() {
        XCTAssertEqual(OCRBackend.cpu.rawValue, "cpu")
        XCTAssertEqual(OCRBackend.ane.rawValue, "ane")
        XCTAssertEqual(OCRBackend.allCases.count, 2)
        XCTAssertEqual(EmulatorControlTier.readonly.rawValue, "readonly")
        XCTAssertEqual(EmulatorControlTier.manual.rawValue, "manual")
        XCTAssertEqual(EmulatorControlTier.selfheal.rawValue, "selfheal")
        XCTAssertEqual(EmulatorControlTier.allCases, [.readonly, .manual, .selfheal])
        XCTAssertEqual(EmulatorIdleRestartMode.allCases, [.off, .conservative, .standard, .aggressive])
        XCTAssertEqual(EmulatorIdleRestartMode.off.rawValue, "off")
        XCTAssertEqual(EmulatorIdleRestartMode.conservative.rawValue, "conservative")
        XCTAssertEqual(EmulatorIdleRestartMode.standard.rawValue, "standard")
        XCTAssertEqual(EmulatorIdleRestartMode.aggressive.rawValue, "aggressive")
        XCTAssertFalse(EmulatorIdleRestartMode.off.isEnabled)
        XCTAssertTrue(EmulatorIdleRestartMode.conservative.isEnabled)
        XCTAssertNil(EmulatorIdleRestartMode.off.activeThreshold)
        XCTAssertNil(EmulatorIdleRestartMode.conservative.activeThreshold)
        XCTAssertEqual(EmulatorIdleRestartMode.standard.activeThreshold, 60 * 60)
        XCTAssertEqual(EmulatorIdleRestartMode.aggressive.activeThreshold, 30 * 60)
    }

    func testAtomicSaveLoadRoundTripAndPermissions() throws {
        let workspace = try TestWorkspace(label: "settings-roundtrip")
        let store = AppSettingsStore(fileURL: workspace.path("state/settings.json"), profile: .dev)

        var settings = AppSettings.defaults(profile: .dev)
        settings.language = "zh-CN"
        settings.autoStartEngine = false
        settings.launchAtLogin = true
        settings.ocrBackend = .ane
        settings.uvPath = "/opt/custom/uv"
        settings.port = 24001
        settings.autoUpdateUpstream = false
        settings.closeToTray = false
        settings.hideDockInBackground = false
        settings.showMenuBarIcon = false
        settings.emulatorControlTier = .selfheal
        settings.emulatorDefaultHeadless = true
        settings.emulatorQuickSwitch = true
        settings.emulatorIdleRestartMode = .aggressive
        settings.logRetentionDays = 30
        settings.logSizeLimitGB = 12.5
        settings.notifyEnabled = false
        settings.notifySchedulerDeath = false
        settings.notifyTaskComplete = true
        settings.notifyEmulatorEvents = false
        settings.notifyOnepush = true
        settings.useDevResources = true
        settings.devResourcesPath = "/opt/alas/dev-resources"

        try store.save(settings)

        let result = store.loadResult()
        XCTAssertTrue(result.existed)
        XCTAssertFalse(result.recoveredFromCorruption)
        XCTAssertNil(result.recoveryMessage)
        XCTAssertFalse(result.needsSave)
        XCTAssertEqual(result.settings, settings)
        XCTAssertEqual(store.load(), settings)

        // Atomic write leaves no temp files behind.
        XCTAssertEqual(directoryEntries(store.fileURL.deletingLastPathComponent()), ["settings.json"])

        // Overwrite keeps the directory clean and reflects the latest value.
        var updated = settings
        updated.port = 24002
        updated.language = nil
        try store.save(updated)
        XCTAssertEqual(store.load(), updated)
        XCTAssertEqual(directoryEntries(store.fileURL.deletingLastPathComponent()), ["settings.json"])
    }

    func testEncodedJSONContainsCompleteFieldSet() throws {
        let workspace = try TestWorkspace(label: "settings-keys")
        let store = AppSettingsStore(fileURL: workspace.path("state/settings.json"), profile: .dev)

        var settings = AppSettings.defaults(profile: .dev)
        settings.language = "en-US"
        settings.uvPath = "/opt/custom/uv"
        settings.devResourcesPath = "/opt/alas/dev-resources"
        try store.save(settings)

        let data = try Data(contentsOf: store.fileURL)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let expectedKeys: Set<String> = [
            "language", "autoStartEngine", "launchAtLogin", "ocrBackend", "uvPath", "port",
            "autoUpdateUpstream", "closeToTray", "hideDockInBackground", "showMenuBarIcon", "emulatorControlTier",
            "emulatorDefaultHeadless", "emulatorQuickSwitch", "emulatorIdleRestartMode",
            "logRetentionDays", "logSizeLimitGB",
            "notifyEnabled", "notifySchedulerDeath", "notifyTaskComplete", "notifyEmulatorEvents",
            "notifyOnepush", "shellLogLevel", "useDevResources", "devResourcesPath",
            "appearanceMode", "backgroundMaterial", "glassTranslucency", "rimGlintEnabled",
            "terminalTranslucentBackground", "terminalForceDarkSurface",
            "floatingStatusPillEnabled", "notchIslandHUDEnabled", "notchIslandHoverEnabled",
            "desktopWidgetEnabled",
            "workspaceLayout",
        ]
        XCTAssertEqual(Set(object.keys), expectedKeys)
        XCTAssertEqual(object["language"] as? String, "en-US")
        XCTAssertEqual(object["shellLogLevel"] as? String, "info")
        XCTAssertEqual(object["port"] as? Int, 22367)
        XCTAssertEqual(object["ocrBackend"] as? String, "cpu")
        XCTAssertEqual(object["emulatorControlTier"] as? String, "manual")
        XCTAssertEqual(object["emulatorIdleRestartMode"] as? String, "standard")
        XCTAssertEqual(object["logSizeLimitGB"] as? Double, 5.0)
        XCTAssertEqual(object["autoStartEngine"] as? Bool, true)
        XCTAssertEqual(object["useDevResources"] as? Bool, false)
        XCTAssertEqual(object["devResourcesPath"] as? String, "/opt/alas/dev-resources")
    }

    func testMissingFileFallsBackToProfileDefaults() throws {
        let workspace = try TestWorkspace(label: "settings-missing")
        let store = AppSettingsStore(fileURL: workspace.path("state/settings.json"), profile: .dev)

        let result = store.loadResult()
        XCTAssertFalse(result.existed)
        XCTAssertFalse(result.recoveredFromCorruption)
        XCTAssertNil(result.recoveryMessage)
        XCTAssertEqual(result.settings, AppSettings.defaults(profile: .dev))
        XCTAssertEqual(result.settings.port, 22367)
        XCTAssertEqual(store.load(), AppSettings.defaults(profile: .dev))
        XCTAssertFalse(fileExists(store.fileURL))
    }

    func testCorruptJSONFallsBackToDefaultsWithRecoveryFlag() throws {
        let workspace = try TestWorkspace(label: "settings-corrupt")
        let store = AppSettingsStore(fileURL: workspace.path("state/settings.json"), profile: .dev)
        try writeFile(store.fileURL, "{ this is : not valid json")

        let result = store.loadResult()
        XCTAssertTrue(result.existed)
        XCTAssertTrue(result.recoveredFromCorruption)
        XCTAssertNotNil(result.recoveryMessage)
        XCTAssertTrue(result.needsSave)
        XCTAssertEqual(result.settings, AppSettings.defaults(profile: .dev))
        XCTAssertEqual(store.load(), AppSettings.defaults(profile: .dev))

        // Truncated JSON is also treated as corrupt.
        try writeFile(store.fileURL, "{\"port\": 24000, \"autoStartEngine\": ")
        let truncated = store.loadResult()
        XCTAssertTrue(truncated.existed)
        XCTAssertTrue(truncated.recoveredFromCorruption)
        XCTAssertEqual(truncated.settings, AppSettings.defaults(profile: .dev))
    }

    func testPartialJSONIsToleratedPerField() throws {
        let workspace = try TestWorkspace(label: "settings-partial")
        let store = AppSettingsStore(fileURL: workspace.path("state/settings.json"), profile: .dev)
        try writeFile(
            store.fileURL,
            """
            {
              "autoStartEngine": false,
              "ocrBackend": "ane",
              "language": "zh-CN",
              "emulatorControlTier": "selfheal",
              "logSizeLimitGB": 12.5,
              "unknownKey": {"nested": true}
            }
            """
        )

        let result = store.loadResult()
        XCTAssertTrue(result.existed)
        XCTAssertFalse(result.recoveredFromCorruption)
        let settings = result.settings
        XCTAssertFalse(settings.autoStartEngine)
        XCTAssertEqual(settings.ocrBackend, .ane)
        XCTAssertEqual(settings.language, "zh-CN")
        XCTAssertEqual(settings.emulatorControlTier, .selfheal)
        XCTAssertEqual(settings.logSizeLimitGB, 12.5)
        // Fields absent from the file use profile-aware defaults.
        XCTAssertEqual(settings.port, 22367)
        XCTAssertEqual(settings.logRetentionDays, 14)
        XCTAssertTrue(settings.notifyEnabled)
        XCTAssertTrue(settings.closeToTray)
        XCTAssertTrue(settings.showMenuBarIcon)
        XCTAssertEqual(settings.emulatorDefaultHeadless, false)
        // Developer resources override is off unless explicitly enabled.
        XCTAssertFalse(settings.useDevResources)
        XCTAssertNil(settings.devResourcesPath)

        // Wrong-typed developer fields fall back to defaults too.
        let badTypes = AppSettingsStore(fileURL: workspace.path("state/bad-types.json"), profile: .dev)
        try writeFile(badTypes.fileURL, "{\"useDevResources\": \"yes\", \"devResourcesPath\": 42, \"notchIslandHoverEnabled\": \"nope\", \"showMenuBarIcon\": \"no\"}")
        let badResult = badTypes.loadResult()
        XCTAssertFalse(badResult.recoveredFromCorruption)
        XCTAssertFalse(badResult.settings.useDevResources)
        XCTAssertNil(badResult.settings.devResourcesPath)
        XCTAssertTrue(badResult.settings.notchIslandHoverEnabled)
        XCTAssertTrue(badResult.settings.showMenuBarIcon)

        // Same partial file on the prod profile gets port 22267.
        let prodStore = AppSettingsStore(fileURL: workspace.path("state/prod-settings.json"), profile: .prod)
        try writeFile(prodStore.fileURL, "{\"autoStartEngine\": false}")
        let prodResult = prodStore.loadResult()
        XCTAssertEqual(prodResult.settings.port, 22267)
        XCTAssertFalse(prodResult.settings.autoStartEngine)
        XCTAssertFalse(prodResult.recoveredFromCorruption)
    }

    func testInvalidFieldValuesFallBackToDefaults() throws {
        let workspace = try TestWorkspace(label: "settings-invalid")
        let store = AppSettingsStore(fileURL: workspace.path("state/settings.json"), profile: .dev)
        try writeFile(
            store.fileURL,
            """
            {
              "port": 99999,
              "logRetentionDays": 0,
              "logSizeLimitGB": -3.0,
              "ocrBackend": "gpu",
              "emulatorControlTier": "yolo",
              "autoStartEngine": "not-a-bool",
              "launchAtLogin": 123,
              "randomUnknown": [1, 2, 3]
            }
            """
        )
        let settings = store.load()
        XCTAssertEqual(settings.port, 22367)
        XCTAssertEqual(settings.logRetentionDays, 14)
        XCTAssertEqual(settings.logSizeLimitGB, 5.0)
        XCTAssertEqual(settings.ocrBackend, .cpu)
        XCTAssertEqual(settings.emulatorControlTier, .manual)
        XCTAssertTrue(settings.autoStartEngine)
        XCTAssertFalse(settings.launchAtLogin)
        XCTAssertEqual(store.loadResult().settings, AppSettings.defaults(profile: .dev))

        // Negative port and zero budget are also rejected; boundaries accepted.
        try writeFile(store.fileURL, "{\"port\": -5, \"logSizeLimitGB\": 0}")
        XCTAssertEqual(store.load().port, 22367)
        XCTAssertEqual(store.load().logSizeLimitGB, 5.0)
        try writeFile(store.fileURL, "{\"port\": 65535, \"logRetentionDays\": 1, \"logSizeLimitGB\": 0.5}")
        let boundary = store.load()
        XCTAssertEqual(boundary.port, 65535)
        XCTAssertEqual(boundary.logRetentionDays, 1)
        XCTAssertEqual(boundary.logSizeLimitGB, 0.5)
    }

    func testLegacyIdleRestartBoolMigratesToTier() throws {
        let workspace = try TestWorkspace(label: "settings-idle-tier")
        let store = AppSettingsStore(fileURL: workspace.path("state/settings.json"), profile: .dev)

        // Legacy `emulatorIdleRestart: true` → conservative (6h uptime).
        try writeFile(store.fileURL, "{\"emulatorIdleRestart\": true}")
        XCTAssertEqual(store.load().emulatorIdleRestartMode, .conservative)

        // Legacy `emulatorIdleRestart: false` → off.
        try writeFile(store.fileURL, "{\"emulatorIdleRestart\": false}")
        XCTAssertEqual(store.load().emulatorIdleRestartMode, .off)

        // Explicit tier wins over the legacy key.
        try writeFile(store.fileURL, "{\"emulatorIdleRestartMode\": \"aggressive\", \"emulatorIdleRestart\": true}")
        XCTAssertEqual(store.load().emulatorIdleRestartMode, .aggressive)

        // Unknown tier without legacy key falls back to the default.
        try writeFile(store.fileURL, "{\"emulatorIdleRestartMode\": \"turbo\"}")
        XCTAssertEqual(store.load().emulatorIdleRestartMode, .standard)

        // Wrong-typed legacy value falls back to the default too.
        try writeFile(store.fileURL, "{\"emulatorIdleRestart\": \"yes\"}")
        XCTAssertEqual(store.load().emulatorIdleRestartMode, .standard)
    }

    func testStoreFromPathsUsesProfileSettingsFile() throws {
        let workspace = try TestWorkspace(label: "settings-paths")
        let paths = workspace.makePaths(profile: .dev, useResources: false)
        let store = AppSettingsStore(paths: paths)
        XCTAssertEqual(store.fileURL.path, paths.settingsFile.path)
        XCTAssertEqual(store.profile, .dev)
        try store.save(AppSettings.defaults(profile: .dev))
        XCTAssertTrue(fileExists(paths.settingsFile))
    }
}
