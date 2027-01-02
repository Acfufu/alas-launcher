import AppKit
import QuartzCore
import SwiftUI
import AlasCore

/// Non-activating overlay panel for the detached L2 Control Center.
/// Allows `canBecomeKey = true` so Escape closes cleanly without activating the app.
private final class IslandControlCenterNSPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        self.level = .statusBar
        self.isFloatingPanel = true
        self.becomesKeyOnlyIfNeeded = true
        self.hidesOnDeactivate = false
        self.isReleasedWhenClosed = false
        self.isOpaque = false
        self.backgroundColor = .clear
        self.hasShadow = true
        self.animationBehavior = .none
        self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
    }
}

/// Controller managing the detached `364pt` L2 Bento Control Center panel anchored
/// centered directly below the physical MacBook notch.
@MainActor
final class IslandControlCenterController {
    private let model: AppModel
    private let panel: IslandControlCenterNSPanel
    private let hostingView: NSHostingView<AnyView>

    private var activeNotch: NotchGeometry?
    private var activeScreen: NSScreen?
    private var preferredHeight: CGFloat = 520
    private var globalMouseMonitor: Any?
    private var localEventMonitor: Any?
    private var dismissGeneration: UInt64 = 0

    private(set) var isPresented: Bool = false
    var onVisibilityChanged: ((Bool) -> Void)?

    init(model: AppModel) {
        self.model = model
        self.panel = IslandControlCenterNSPanel(
            contentRect: NSRect(x: 0, y: 0, width: NotchIslandMetrics.controlCenterWidth, height: 520)
        )
        self.hostingView = NSHostingView(rootView: AnyView(EmptyView()))
        self.hostingView.autoresizingMask = [.width, .height]
        self.panel.contentView = hostingView
    }

    func show(notch: NotchGeometry, screen: NSScreen, appearanceMode: AppAppearanceMode) {
        dismissGeneration &+= 1
        activeNotch = notch
        activeScreen = screen
        panel.appearance = appearanceMode.nsAppearance

        rebuildRootView()
        let finalFrame = computeTargetFrame(notch: notch, screen: screen, height: preferredHeight)

        if !isPresented {
            isPresented = true
            onVisibilityChanged?(true)
            installMonitors()
            Task { await model.refreshFleet() }

            if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                panel.setFrame(finalFrame, display: true)
                panel.alphaValue = 1
                panel.makeKeyAndOrderFront(nil)
            } else {
                let startFrame = finalFrame.offsetBy(dx: 0, dy: 6)
                panel.setFrame(startFrame, display: true)
                panel.alphaValue = 0
                panel.makeKeyAndOrderFront(nil)
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.16
                    ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
                    panel.animator().setFrame(finalFrame, display: true)
                    panel.animator().alphaValue = 1
                }
            }
        } else {
            resize(toHeight: preferredHeight, animated: true)
        }
    }

    func updateAppearance(_ appearanceMode: AppAppearanceMode) {
        panel.appearance = appearanceMode.nsAppearance
    }

    func dismiss(animated: Bool = true) {
        guard isPresented else { return }
        dismissGeneration &+= 1
        let gen = dismissGeneration
        isPresented = false
        removeMonitors()
        onVisibilityChanged?(false)

        let finish: @MainActor () -> Void = { [weak self] in
            guard let self, self.dismissGeneration == gen else { return }
            self.panel.orderOut(nil)
            self.panel.alphaValue = 1
            self.activeNotch = nil
            self.activeScreen = nil
        }

        if !animated || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            finish()
            return
        }

        let retreatFrame = panel.frame.offsetBy(dx: 0, dy: 6)
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.13
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.4, 0.0, 1.0, 1.0)
            panel.animator().setFrame(retreatFrame, display: true)
            panel.animator().alphaValue = 0
        }, completionHandler: {
            Task { @MainActor in
                finish()
            }
        })
    }

    private func resize(toHeight newHeight: CGFloat, animated: Bool) {
        preferredHeight = newHeight
        guard isPresented, let notch = activeNotch, let screen = activeScreen else { return }
        let target = computeTargetFrame(notch: notch, screen: screen, height: newHeight)
        guard abs(panel.frame.height - target.height) > 1 || abs(panel.frame.minY - target.minY) > 1 || abs(panel.frame.minX - target.minX) > 1 else {
            return
        }
        if !animated || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            panel.setFrame(target, display: true)
            return
        }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.14
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
            panel.animator().setFrame(target, display: true)
        }
    }

    private func computeTargetFrame(notch: NotchGeometry, screen: NSScreen, height: CGFloat) -> NSRect {
        NotchIslandMetrics.controlCenterFrame(
            notch: notch,
            contentHeight: height,
            visibleFrame: screen.visibleFrame,
            screenMaxY: screen.frame.maxY
        )
    }

    private func rebuildRootView() {
        let onRequestClose: () -> Void = { [weak self] in
            self?.dismiss(animated: true)
        }
        let onHeightChange: (CGFloat) -> Void = { [weak self] height in
            self?.resize(toHeight: height, animated: true)
        }
        let view = CompanionRootWrapper {
            ControlCenterBentoView(
                presentation: .islandPanel,
                onRequestDismiss: onRequestClose,
                onPreferredHeightChange: onHeightChange
            )
        }
        .environment(model)
        hostingView.rootView = AnyView(view)
    }

    // MARK: Dynamic Event Monitors

    private func installMonitors() {
        removeMonitors()
        globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isPresented else { return }
                let mouse = NSEvent.mouseLocation
                if !self.panel.frame.contains(mouse) {
                    self.dismiss(animated: true)
                }
            }
        }
        localEventMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown]
        ) { [weak self] event in
            guard let self, self.isPresented else { return event }
            if event.type == .keyDown, event.keyCode == 53, self.panel.isKeyWindow {
                self.dismiss(animated: true)
                return nil
            }
            if event.type == .leftMouseDown || event.type == .rightMouseDown || event.type == .otherMouseDown {
                if event.window !== self.panel && !self.panel.frame.contains(NSEvent.mouseLocation) {
                    self.dismiss(animated: true)
                }
            }
            return event
        }
    }

    private func removeMonitors() {
        if let globalMouseMonitor {
            NSEvent.removeMonitor(globalMouseMonitor)
            self.globalMouseMonitor = nil
        }
        if let localEventMonitor {
            NSEvent.removeMonitor(localEventMonitor)
            self.localEventMonitor = nil
        }
    }
}
