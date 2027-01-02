import AppKit
import SwiftUI
import CoreGraphics
import AlasCore

/// Explicit Z-Order ladder preventing companion surfaces from fighting each other
/// or obstructing system dialogs (modeled after FinderX's overlay level ladder).
enum AlasOverlayLevel {
    static var desktopWidget: NSWindow.Level {
        NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopIconWindow)) + 1)
    }
    static let floatingStatusPill = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 1)
    static let notchIslandHUD: NSWindow.Level = .statusBar
}

/// Borderless, non-activating glass NSPanel that never steals keyboard focus
/// or triggers Dock activation when `hideDockInBackground` is enabled.
final class NonActivatingGlassPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init(
        contentRect: NSRect,
        level: NSWindow.Level,
        movableByBackground: Bool,
        collectionBehavior: NSWindow.CollectionBehavior
    ) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        self.level = level
        self.isFloatingPanel = (level != AlasOverlayLevel.desktopWidget)
        self.becomesKeyOnlyIfNeeded = true
        self.hidesOnDeactivate = false
        self.isReleasedWhenClosed = false
        self.isOpaque = false
        self.backgroundColor = .clear
        self.hasShadow = true
        self.isMovableByWindowBackground = movableByBackground
        self.collectionBehavior = collectionBehavior
        self.ignoresMouseEvents = false
    }
}

/// Reactive SwiftUI root wrapper for companion `NSHostingView` panels so live
/// changes to `model.settings` (material, translucency, rim glint, appearance,
/// language) propagate into every floating panel immediately.
struct CompanionRootWrapper<Content: View>: View {
    @Environment(AppModel.self) private var model
    @ViewBuilder let content: () -> Content

    var body: some View {
        content()
            .environment(\.locale, model.appLocale)
            .alasThemed(model.settings)
    }
}

/// Shared coordinator managing the lifecycle, Z-Order, appearance sync, and
/// multi-display clamping of all three independent floating desktop companions.
@MainActor
final class CompanionOverlayCoordinator {
    static let shared = CompanionOverlayCoordinator()

    private weak var model: AppModel?
    private var pillController: FloatingStatusPillController?
    private var islandController: NotchIslandHUDController?
    private var widgetController: DesktopWidgetController?
    private var screenObserver: NSObjectProtocol?
    private var resetObserver: NSObjectProtocol?

    private init() {}

    func attach(to model: AppModel) {
        self.model = model
        model.onOverlaySettingsChanged = { [weak self] in
            self?.syncWithSettings()
        }

        if screenObserver == nil {
            screenObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.clampAllToVisibleScreens()
                }
            }
        }
        if resetObserver == nil {
            resetObserver = NotificationCenter.default.addObserver(
                forName: .alasResetCompanionPositions,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.resetAllPositions()
                }
            }
        }
        syncWithSettings()
    }

    func syncWithSettings() {
        guard let model else { return }
        let settings = model.settings

        // 1. Floating Status Pill
        if settings.floatingStatusPillEnabled {
            if pillController == nil {
                pillController = FloatingStatusPillController(model: model)
            }
            pillController?.show(appearanceMode: settings.appearanceMode)
        } else {
            pillController?.hide()
        }

        // 2. Notch Dynamic Island HUD
        if settings.notchIslandHUDEnabled {
            if islandController == nil {
                islandController = NotchIslandHUDController(model: model)
            }
            islandController?.show(appearanceMode: settings.appearanceMode)
        } else {
            islandController?.hide()
        }

        // 3. Desktop Glass Widget
        if settings.desktopWidgetEnabled {
            if widgetController == nil {
                widgetController = DesktopWidgetController(model: model)
            }
            widgetController?.show(appearanceMode: settings.appearanceMode)
        } else {
            widgetController?.hide()
        }
    }

    func clampAllToVisibleScreens() {
        pillController?.clampToScreen()
        islandController?.repositionForActiveScreen()
        widgetController?.clampToScreen()
    }

    func resetAllPositions() {
        pillController?.resetPosition()
        islandController?.repositionForActiveScreen()
        widgetController?.resetPosition()
    }

    func shutdown() {
        pillController?.hide()
        islandController?.hide()
        widgetController?.hide()
        pillController = nil
        islandController = nil
        widgetController = nil
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
            self.screenObserver = nil
        }
        if let resetObserver {
            NotificationCenter.default.removeObserver(resetObserver)
            self.resetObserver = nil
        }
    }

    /// Clamps `frame` so at least its full rect stays inside the nearest available screen's visible frame.
    static func clampedFrame(_ frame: NSRect, preferredScreen: NSScreen? = nil) -> NSRect {
        let screens = NSScreen.screens
        guard !screens.isEmpty else { return frame }
        let center = NSPoint(x: frame.midX, y: frame.midY)
        let targetScreen = preferredScreen
            ?? screens.first(where: { $0.frame.contains(center) })
            ?? NSScreen.main
            ?? screens[0]
        let visible = targetScreen.visibleFrame.insetBy(dx: 8, dy: 8)
        var result = frame
        result.origin.x = min(max(result.origin.x, visible.minX), max(visible.minX, visible.maxX - result.width))
        result.origin.y = min(max(result.origin.y, visible.minY), max(visible.minY, visible.maxY - result.height))
        return result
    }
}
