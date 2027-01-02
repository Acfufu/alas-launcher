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
    static let notchIslandHUD = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 3)
    static let controlCenterPanel: NSWindow.Level = .statusBar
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

/// Shared coordinator managing the lifecycle, Z-Order, appearance sync,
/// system-transition teardown, and multi-display clamping of all companions
/// plus the detached L2 Control Center.
@MainActor
final class CompanionOverlayCoordinator {
    static let shared = CompanionOverlayCoordinator()

    private weak var model: AppModel?
    private var pillController: FloatingStatusPillController?
    private var islandController: NotchIslandHUDController?
    private var controlCenterController: IslandControlCenterController?
    private var widgetController: DesktopWidgetController?

    private var screenObserver: NSObjectProtocol?
    private var resetObserver: NSObjectProtocol?
    private var spaceObserver: NSObjectProtocol?
    private var willSleepObserver: NSObjectProtocol?
    private var didWakeObserver: NSObjectProtocol?
    private var lockObserver: NSObjectProtocol?

    private init() {}

    func attach(to model: AppModel) {
        self.model = model
        model.onOverlaySettingsChanged = { [weak self] in
            self?.syncWithSettings()
        }
        installObservers()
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

        // 2. Notch Dynamic Island HUD (L0/L1) + Detached L2 Control Center
        if settings.notchIslandHUDEnabled {
            let island = ensureIslandController(model: model)
            island.syncSettings()
            island.show(appearanceMode: settings.appearanceMode)
            controlCenterController?.updateAppearance(settings.appearanceMode)
        } else {
            controlCenterController?.dismiss(animated: false)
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

    func syncIslandPersistentActivity() {
        islandController?.syncPersistentActivity()
    }

    func postIslandTransient(_ event: IslandTransientEvent) {
        guard let model, model.settings.notchIslandHUDEnabled else { return }
        let island = ensureIslandController(model: model)
        island.postTransient(event)
    }

    func dismissIslandControlCenter(animated: Bool = true) {
        controlCenterController?.dismiss(animated: animated)
    }

    func clampAllToVisibleScreens() {
        pillController?.clampToScreen()
        controlCenterController?.dismiss(animated: false)
        islandController?.handleScreenParametersChanged()
        widgetController?.clampToScreen()
    }

    func resetAllPositions() {
        pillController?.resetPosition()
        controlCenterController?.dismiss(animated: false)
        islandController?.handleScreenParametersChanged()
        widgetController?.resetPosition()
    }

    func shutdown() {
        controlCenterController?.dismiss(animated: false)
        pillController?.hide()
        islandController?.hide()
        widgetController?.hide()
        pillController = nil
        islandController = nil
        controlCenterController = nil
        widgetController = nil
        removeObservers()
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

    // MARK: Internals

    private func ensureIslandController(model: AppModel) -> NotchIslandHUDController {
        if let islandController { return islandController }
        let island = NotchIslandHUDController(model: model)
        island.onOpenControlCenter = { [weak self] notch, screen in
            self?.presentIslandControlCenter(notch: notch, screen: screen)
        }
        islandController = island
        return island
    }

    private func ensureControlCenterController(model: AppModel) -> IslandControlCenterController {
        if let controlCenterController { return controlCenterController }
        let cc = IslandControlCenterController(model: model)
        cc.onVisibilityChanged = { [weak self] visible in
            self?.islandController?.setControlCenterPresented(visible)
        }
        controlCenterController = cc
        return cc
    }

    private func presentIslandControlCenter(notch: NotchGeometry, screen: NSScreen) {
        guard let model else { return }
        let cc = ensureControlCenterController(model: model)
        cc.show(notch: notch, screen: screen, appearanceMode: model.settings.appearanceMode)
    }

    private func teardownDynamicSurfaces() {
        controlCenterController?.dismiss(animated: false)
        islandController?.resetInteraction()
    }

    private func installObservers() {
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
        let wsCenter = NSWorkspace.shared.notificationCenter
        if spaceObserver == nil {
            spaceObserver = wsCenter.addObserver(
                forName: NSWorkspace.activeSpaceDidChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.teardownDynamicSurfaces()
                }
            }
        }
        if willSleepObserver == nil {
            willSleepObserver = wsCenter.addObserver(
                forName: NSWorkspace.willSleepNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.teardownDynamicSurfaces()
                }
            }
        }
        if didWakeObserver == nil {
            didWakeObserver = wsCenter.addObserver(
                forName: NSWorkspace.didWakeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.clampAllToVisibleScreens()
                }
            }
        }
        if lockObserver == nil {
            lockObserver = DistributedNotificationCenter.default().addObserver(
                forName: NSNotification.Name("com.apple.screenIsLocked"),
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.teardownDynamicSurfaces()
                }
            }
        }
    }

    private func removeObservers() {
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
            self.screenObserver = nil
        }
        if let resetObserver {
            NotificationCenter.default.removeObserver(resetObserver)
            self.resetObserver = nil
        }
        let wsCenter = NSWorkspace.shared.notificationCenter
        if let spaceObserver {
            wsCenter.removeObserver(spaceObserver)
            self.spaceObserver = nil
        }
        if let willSleepObserver {
            wsCenter.removeObserver(willSleepObserver)
            self.willSleepObserver = nil
        }
        if let didWakeObserver {
            wsCenter.removeObserver(didWakeObserver)
            self.didWakeObserver = nil
        }
        if let lockObserver {
            DistributedNotificationCenter.default().removeObserver(lockObserver)
            self.lockObserver = nil
        }
    }
}
