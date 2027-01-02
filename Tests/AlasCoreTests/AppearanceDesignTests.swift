import XCTest
@testable import AlasCore

final class AppearanceDesignTests: XCTestCase {
    func testAppearanceAndMaterialSettingsRoundTripAndClamping() throws {
        let workspace = try TestWorkspace(label: "appearance-settings")
        let store = AppSettingsStore(fileURL: workspace.path("state/settings.json"), profile: .dev)

        var settings = AppSettings.defaults(profile: .dev)
        settings.appearanceMode = .dark
        settings.backgroundMaterial = .frostedGlass
        settings.glassTranslucency = 0.72
        settings.rimGlintEnabled = false
        settings.terminalTranslucentBackground = true
        settings.terminalForceDarkSurface = true
        settings.floatingStatusPillEnabled = true
        settings.notchIslandHUDEnabled = true
        settings.desktopWidgetEnabled = true
        settings.workspaceLayout = WorkspaceLayoutConfig(
            mode: .tripleMasterDetail,
            slots: [
                WorkspacePaneSlot(id: 0, contentKind: .schedulerQueue, instanceName: "alas"),
                WorkspacePaneSlot(id: 1, contentKind: .liveLog, instanceName: "sub1"),
                WorkspacePaneSlot(id: 2, contentKind: .emulatorPreview, avdName: "Pixel_9"),
            ],
            focusedSlotID: 2
        )

        try store.save(settings)
        let loaded = store.load()
        XCTAssertEqual(loaded, settings)
        XCTAssertEqual(loaded.workspaceLayout.slots.count, 4)
        XCTAssertEqual(loaded.workspaceLayout.visibleSlots.count, 3)
        XCTAssertEqual(loaded.workspaceLayout.focusedSlotID, 2)

        // Out-of-range / corrupt values clamp or fall back cleanly without failing decode.
        try writeFile(
            store.fileURL,
            """
            {
              "appearanceMode": "neon",
              "backgroundMaterial": "marble",
              "glassTranslucency": 9.9,
              "rimGlintEnabled": "invalid",
              "workspaceLayout": {
                "mode": "quadGrid",
                "slots": [{"id": 0, "contentKind": "liveLog"}],
                "focusedSlotID": 99
              }
            }
            """
        )
        let recovered = store.loadResult()
        XCTAssertFalse(recovered.recoveredFromCorruption)
        XCTAssertEqual(recovered.settings.appearanceMode, .system)
        XCTAssertEqual(recovered.settings.backgroundMaterial, .liquidGlass)
        XCTAssertEqual(recovered.settings.glassTranslucency, DesignMath.maxTranslucency, accuracy: 0.0001)
        XCTAssertTrue(recovered.settings.rimGlintEnabled)
        XCTAssertEqual(recovered.settings.workspaceLayout.mode, .quadGrid)
        XCTAssertEqual(recovered.settings.workspaceLayout.slots.count, 4)
        XCTAssertEqual(recovered.settings.workspaceLayout.slots[0].contentKind, .liveLog)
        XCTAssertEqual(recovered.settings.workspaceLayout.focusedSlotID, 3)
    }

    func testAppearanceModeCycle() {
        XCTAssertEqual(AppAppearanceMode.system.next, .light)
        XCTAssertEqual(AppAppearanceMode.light.next, .dark)
        XCTAssertEqual(AppAppearanceMode.dark.next, .system)
    }

    func testMainWindowClosePolicyRespectsCloseToTray() {
        XCTAssertEqual(MainWindowClosePolicy.action(closeToTray: true), .hideToMenuBar)
        XCTAssertEqual(MainWindowClosePolicy.action(closeToTray: false), .requestQuit)
    }

    func testConcentricRadiusAndMaterialDegradation() {
        XCTAssertEqual(DesignMath.concentricRadius(outer: 14, inset: 5), 9)
        XCTAssertEqual(DesignMath.concentricRadius(outer: 6, inset: 10, minimum: 4), 4)

        XCTAssertEqual(
            DesignMath.cardVeilAlpha(isDark: false, clarity: 0.85, material: .liquidGlass, reduceTransparency: true),
            1.0
        )
        XCTAssertEqual(
            DesignMath.cardVeilAlpha(isDark: true, clarity: 0.85, material: .solid, reduceTransparency: false),
            0.96
        )
        XCTAssertEqual(
            DesignMath.terminalCanvasAlpha(
                isDark: false,
                translucentEnabled: false,
                clarity: 0.55,
                material: .liquidGlass,
                reduceTransparency: false
            ),
            0.92,
            accuracy: 0.001
        )
        XCTAssertEqual(
            DesignMath.terminalCanvasAlpha(
                isDark: true,
                translucentEnabled: true,
                clarity: 0.85,
                material: .liquidGlass,
                reduceTransparency: true
            ),
            1.0
        )
    }

    func testAdaptiveColumnCountBalancesRows() {
        XCTAssertEqual(DesignMath.adaptiveColumnCount(itemCount: 0, availableWidth: 900, minimumItemWidth: 260, spacing: 10), 1)
        XCTAssertEqual(DesignMath.adaptiveColumnCount(itemCount: 1, availableWidth: 900, minimumItemWidth: 260, spacing: 10), 1)
        XCTAssertEqual(DesignMath.adaptiveColumnCount(itemCount: 2, availableWidth: 900, minimumItemWidth: 260, spacing: 10), 2)
        XCTAssertEqual(DesignMath.adaptiveColumnCount(itemCount: 2, availableWidth: 480, minimumItemWidth: 260, spacing: 10), 1)
        XCTAssertEqual(DesignMath.adaptiveColumnCount(itemCount: 3, availableWidth: 900, minimumItemWidth: 260, spacing: 10), 3)
        XCTAssertEqual(DesignMath.adaptiveColumnCount(itemCount: 3, availableWidth: 660, minimumItemWidth: 260, spacing: 10), 2)
        // 4 items at 3-col width balance into 2x2; at 4-col width they span a single row.
        XCTAssertEqual(DesignMath.adaptiveColumnCount(itemCount: 4, availableWidth: 900, minimumItemWidth: 260, spacing: 10), 2)
        XCTAssertEqual(DesignMath.adaptiveColumnCount(itemCount: 4, availableWidth: 1252, minimumItemWidth: 260, spacing: 10), 4)
        XCTAssertEqual(DesignMath.adaptiveColumnCount(itemCount: 5, availableWidth: 900, minimumItemWidth: 260, spacing: 10), 3)
        XCTAssertEqual(DesignMath.adaptiveColumnCount(itemCount: 6, availableWidth: 900, minimumItemWidth: 260, spacing: 10), 3)
        // Degenerate dimensions fall back safely to 1 column.
        XCTAssertEqual(DesignMath.adaptiveColumnCount(itemCount: 3, availableWidth: 0, minimumItemWidth: 260, spacing: 10), 1)
        XCTAssertEqual(DesignMath.adaptiveColumnCount(itemCount: 3, availableWidth: .nan, minimumItemWidth: 260, spacing: 10), 1)
        XCTAssertEqual(DesignMath.adaptiveColumnCount(itemCount: 3, availableWidth: 900, minimumItemWidth: 0, spacing: 10), 1)
        XCTAssertEqual(DesignMath.adaptiveColumnCount(itemCount: 3, availableWidth: 900, minimumItemWidth: 260, spacing: -4), 1)
    }

    func testCalibratedSecondaryAndSemanticInksMeetWCAG45() {
        // Light mode over frosted/pearl card surface (~0.93 luminance).
        let lightSurface = DesignMath.compositeOver(
            veil: (1.0, 1.0, 1.0),
            alpha: 0.34,
            backdrop: (0.86, 0.89, 0.94)
        )
        let darkSurface = DesignMath.compositeOver(
            veil: (1.0, 1.0, 1.0),
            alpha: 0.08,
            backdrop: (0.11, 0.12, 0.15)
        )

        // Calibrated secondary inks (matching AlasInkPalette).
        XCTAssertGreaterThanOrEqual(DesignMath.contrastRatio(fg: (0.26, 0.28, 0.33), bg: lightSurface), 7.0)
        XCTAssertGreaterThanOrEqual(DesignMath.contrastRatio(fg: (0.82, 0.84, 0.88), bg: darkSurface), 7.0)

        // Calibrated semantic inks (success, warning, destructive, info) in both light & dark modes.
        let lightSemantic: [(String, (Double, Double, Double))] = [
            ("success", (0.08, 0.38, 0.18)),
            ("warning", (0.56, 0.26, 0.02)),
            ("destructive", (0.64, 0.09, 0.09)),
            ("info", (0.07, 0.31, 0.64)),
        ]
        for (name, ink) in lightSemantic {
            let ratio = DesignMath.contrastRatio(fg: ink, bg: lightSurface)
            XCTAssertGreaterThanOrEqual(ratio, 4.5, "light \(name) contrast \(ratio) < 4.5")
        }

        let darkSemantic: [(String, (Double, Double, Double))] = [
            ("success", (0.44, 0.88, 0.56)),
            ("warning", (1.00, 0.70, 0.32)),
            ("destructive", (1.00, 0.58, 0.55)),
            ("info", (0.50, 0.76, 1.00)),
        ]
        for (name, ink) in darkSemantic {
            let ratio = DesignMath.contrastRatio(fg: ink, bg: darkSurface)
            XCTAssertGreaterThanOrEqual(ratio, 4.5, "dark \(name) contrast \(ratio) < 4.5")
        }
    }
}
