import AppKit
import SwiftUI
import AlasCore

/// Controller for the top-center / MacBook notch Dynamic Island HUD.
///
/// Automatically detects physical notch geometry via `NSScreen.auxiliaryTopLeftArea`
/// and `auxiliaryTopRightArea`, falling back smoothly to a top-center floating capsule
/// on external / non-notched displays.
@MainActor
final class NotchIslandHUDController {
    private let model: AppModel
    private let panel: NonActivatingGlassPanel
    private let hostingView: NSHostingView<AnyView>
    private var isHovered = false
    private var hasNotch = false

    private static let compactNotchSize = NSSize(width: 248, height: 34)
    private static let compactCapsuleSize = NSSize(width: 232, height: 34)
    private static let expandedSize = NSSize(width: 348, height: 108)

    init(model: AppModel) {
        self.model = model
        self.panel = NonActivatingGlassPanel(
            contentRect: NSRect(origin: .zero, size: Self.compactCapsuleSize),
            level: AlasOverlayLevel.notchIslandHUD,
            movableByBackground: false,
            collectionBehavior: [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        )
        self.hostingView = NSHostingView(rootView: AnyView(EmptyView()))
        self.panel.contentView = hostingView
        rebuildRootView()
        repositionForActiveScreen()
    }

    func show(appearanceMode: AppAppearanceMode) {
        panel.appearance = appearanceMode.nsAppearance
        repositionForActiveScreen()
        panel.orderFrontRegardless()
    }

    func hide() {
        panel.orderOut(nil)
    }

    func repositionForActiveScreen() {
        let screen = NSScreen.main ?? NSScreen.screens.first
        guard let screen else { return }

        let detectedNotch = Self.screenHasNotch(screen)
        hasNotch = detectedNotch
        let expanded = isHovered || (model.activeIslandEvent != nil)
        let targetSize: NSSize
        if expanded {
            targetSize = Self.expandedSize
        } else {
            targetSize = detectedNotch ? Self.compactNotchSize : Self.compactCapsuleSize
        }

        let x = screen.frame.midX - targetSize.width / 2.0
        let y: CGFloat
        if detectedNotch {
            y = screen.frame.maxY - targetSize.height
        } else {
            y = screen.visibleFrame.maxY - targetSize.height - 6
        }
        let targetFrame = NSRect(x: x, y: y, width: targetSize.width, height: targetSize.height)
        if panel.frame != targetFrame {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.22
                ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                panel.animator().setFrame(targetFrame, display: true)
            }
        }
        rebuildRootView()
    }

    private func setHovered(_ hovering: Bool) {
        guard isHovered != hovering else { return }
        isHovered = hovering
        repositionForActiveScreen()
    }

    private static func screenHasNotch(_ screen: NSScreen) -> Bool {
        if let left = screen.auxiliaryTopLeftArea, let right = screen.auxiliaryTopRightArea {
            return left.width > 0 && right.width > 0
        }
        return screen.safeAreaInsets.top > 0
    }

    private func rebuildRootView() {
        let notch = hasNotch
        let hovered = isHovered
        let onHover: (Bool) -> Void = { [weak self] hovering in
            self?.setHovered(hovering)
        }
        let onEventChange: () -> Void = { [weak self] in
            self?.repositionForActiveScreen()
        }
        let view = CompanionRootWrapper {
            NotchIslandHUDView(
                hasNotch: notch,
                isHovered: hovered,
                onHoverChange: onHover,
                onEventPresenceChange: onEventChange
            )
        }
        .environment(model)
        hostingView.rootView = AnyView(view)
    }
}

private struct NotchIslandHUDView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.alasTheme) private var theme
    @Environment(\.locale) private var locale

    let hasNotch: Bool
    let isHovered: Bool
    let onHoverChange: (Bool) -> Void
    let onEventPresenceChange: () -> Void

    private var isExpanded: Bool {
        isHovered || model.activeIslandEvent != nil
    }

    var body: some View {
        let shape = UnevenRoundedRectangle(
            topLeadingRadius: hasNotch ? 0 : (isExpanded ? 20 : 17),
            bottomLeadingRadius: isExpanded ? 22 : 17,
            bottomTrailingRadius: isExpanded ? 22 : 17,
            topTrailingRadius: hasNotch ? 0 : (isExpanded ? 20 : 17),
            style: .continuous
        )

        ZStack {
            if hasNotch {
                shape.fill(Color.black.opacity(0.92))
            } else {
                AlasBackdropView(cornerRadius: isExpanded ? 22 : 17, isFloatingSurface: true)
            }

            VStack(alignment: .leading, spacing: 8) {
                compactHeader
                if isExpanded {
                    expandedBody
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, isExpanded ? 10 : 7)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .clipShape(shape)
        .overlay {
            shape.strokeBorder(
                hasNotch ? Color.white.opacity(0.14) : theme.cardBorder,
                lineWidth: 0.9
            )
            .allowsHitTesting(false)
        }
        .foregroundStyle(hasNotch ? Color.white : .primary)
        .onHover { hovering in
            onHoverChange(hovering)
        }
        .onChange(of: model.activeIslandEvent) { _, _ in
            onEventPresenceChange()
        }
    }

    private var compactHeader: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(theme.semanticDot(statusTone))
                .frame(width: 7.5, height: 7.5)
            Text(model.selectedInstance)
                .font(.caption.weight(.semibold))
                .lineLimit(1)
            Spacer(minLength: 4)
            Text(compactStatusLabel)
                .font(.caption2.monospacedDigit())
                .foregroundStyle(hasNotch ? Color.white.opacity(0.76) : theme.secondaryText)
                .lineLimit(1)
        }
    }

    @ViewBuilder
    private var expandedBody: some View {
        if let event = model.activeIslandEvent {
            HStack(spacing: 10) {
                Image(systemName: event.symbol)
                    .font(.title3)
                    .foregroundStyle(theme.semanticDot(event.tone))
                VStack(alignment: .leading, spacing: 2) {
                    Text(event.title)
                        .font(.callout.weight(.semibold))
                        .lineLimit(1)
                    Text(event.subtitle)
                        .font(.caption)
                        .foregroundStyle(hasNotch ? Color.white.opacity(0.76) : theme.secondaryText)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                Button("Open") {
                    model.setWorkspaceSplitMode(.single)
                    model.selectedSection = (event.tone == .destructive) ? .logs : .overview
                    AppDelegateBridge.showMainWindow()
                }
                .buttonStyle(.glass)
                .controlSize(.small)
            }
        } else {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(currentTaskLabel)
                        .font(.callout.weight(.semibold))
                        .lineLimit(1)
                    Text(queueSummaryLabel)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(hasNotch ? Color.white.opacity(0.74) : theme.secondaryText)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                AlasGlassControlGroup(spacing: 6) {
                    if model.isMainLoopRunning {
                        Button {
                            Task { await model.stopScheduler() }
                        } label: {
                            Image(systemName: "stop.fill")
                        }
                        .buttonStyle(.glass)
                        .controlSize(.small)
                        .disabled(!model.canStopScheduler)
                    } else {
                        Button {
                            Task { await model.startScheduler() }
                        } label: {
                            Image(systemName: "play.fill")
                        }
                        .buttonStyle(.glassProminent)
                        .controlSize(.small)
                        .disabled(!model.canStartScheduler)
                    }

                    Button {
                        AppDelegateBridge.showMainWindow()
                    } label: {
                        Image(systemName: "macwindow")
                    }
                    .buttonStyle(.glass)
                    .controlSize(.small)
                }
            }
        }
    }

    private var statusTone: AlasSemanticTone {
        if let event = model.activeIslandEvent { return event.tone }
        if model.phase.isFailed || model.currentInstance?.state == 3 { return .destructive }
        if model.isMainLoopRunning { return .success }
        if model.isBridgeRunning && model.bridgeReachable { return .info }
        return .neutral
    }

    private var compactStatusLabel: String {
        if let event = model.activeIslandEvent { return event.title }
        if let current = model.scheduler?.current {
            return model.localizedTaskName(current.command)
        }
        return model.isBridgeRunning
            ? String(localized: LocalizedStringResource("Idle", locale: locale))
            : String(localized: LocalizedStringResource("Offline", locale: locale))
    }

    private var currentTaskLabel: String {
        if let current = model.scheduler?.current {
            return model.localizedTaskName(current.command)
        }
        return model.isBridgeRunning
            ? String(localized: LocalizedStringResource("No task running", locale: locale))
            : String(localized: LocalizedStringResource("Engine stopped", locale: locale))
    }

    private var queueSummaryLabel: String {
        let q = model.scheduler?.pending.count ?? 0
        let w = model.scheduler?.waiting.count ?? 0
        return String(localized: LocalizedStringResource("Queued \(q) · Waiting \(w)", locale: locale))
    }
}
