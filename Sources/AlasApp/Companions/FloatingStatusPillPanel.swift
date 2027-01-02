import AppKit
import SwiftUI
import AlasCore

/// Controller for the draggable always-on-top Floating Status Pill HUD.
@MainActor
final class FloatingStatusPillController: NSObject, NSWindowDelegate {
    private let model: AppModel
    private let panel: NonActivatingGlassPanel
    private let hostingView: NSHostingView<AnyView>
    private let positionDefaultsKey: String
    private var isExpanded = false

    private static let compactSize = NSSize(width: 236, height: 42)
    private static let expandedSize = NSSize(width: 300, height: 244)

    init(model: AppModel) {
        self.model = model
        self.positionDefaultsKey = "Alas.FloatingPillOrigin.\(model.paths.profile.rawValue)"

        let initialRect = NSRect(origin: .zero, size: Self.compactSize)
        self.panel = NonActivatingGlassPanel(
            contentRect: initialRect,
            level: AlasOverlayLevel.floatingStatusPill,
            movableByBackground: true,
            collectionBehavior: [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        )
        self.hostingView = NSHostingView(rootView: AnyView(EmptyView()))
        super.init()

        self.panel.delegate = self
        self.panel.contentView = hostingView
        rebuildRootView()
        restoreOrDefaultPosition()
    }

    func show(appearanceMode: AppAppearanceMode) {
        panel.appearance = appearanceMode.nsAppearance
        clampToScreen()
        panel.orderFront(nil)
    }

    func hide() {
        panel.orderOut(nil)
    }

    func setExpanded(_ expanded: Bool) {
        guard isExpanded != expanded else { return }
        isExpanded = expanded
        let targetSize = expanded ? Self.expandedSize : Self.compactSize
        let oldFrame = panel.frame
        // Anchor top-left corner so expanding grows cleanly downward.
        let newOrigin = NSPoint(
            x: oldFrame.origin.x,
            y: oldFrame.maxY - targetSize.height
        )
        let clamped = CompanionOverlayCoordinator.clampedFrame(NSRect(origin: newOrigin, size: targetSize))
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.2
            ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            panel.animator().setFrame(clamped, display: true)
        }
        rebuildRootView()
    }

    func clampToScreen() {
        let clamped = CompanionOverlayCoordinator.clampedFrame(panel.frame)
        if clamped != panel.frame {
            panel.setFrame(clamped, display: true)
        }
    }

    func resetPosition() {
        UserDefaults.standard.removeObject(forKey: positionDefaultsKey)
        isExpanded = false
        rebuildRootView()
        restoreOrDefaultPosition()
    }

    func windowDidMove(_ notification: Notification) {
        let origin = NSPoint(x: panel.frame.origin.x, y: panel.frame.maxY)
        UserDefaults.standard.set(NSStringFromPoint(origin), forKey: positionDefaultsKey)
    }

    private func restoreOrDefaultPosition() {
        let size = isExpanded ? Self.expandedSize : Self.compactSize
        let visible = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        let origin: NSPoint
        if let saved = UserDefaults.standard.string(forKey: positionDefaultsKey) {
            let topLeft = NSPointFromString(saved)
            origin = NSPoint(x: topLeft.x, y: topLeft.y - size.height)
        } else {
            origin = NSPoint(x: visible.maxX - size.width - 24, y: visible.maxY - size.height - 24)
        }
        let clamped = CompanionOverlayCoordinator.clampedFrame(NSRect(origin: origin, size: size))
        panel.setFrame(clamped, display: true)
    }

    private func rebuildRootView() {
        let expanded = isExpanded
        let onToggle: () -> Void = { [weak self] in
            guard let self else { return }
            self.setExpanded(!self.isExpanded)
        }
        let onClose: () -> Void = { [weak self] in
            self?.model.updateSettings { $0.floatingStatusPillEnabled = false }
        }
        let view = CompanionRootWrapper {
            FloatingStatusPillView(
                isExpanded: expanded,
                onToggleExpand: onToggle,
                onClose: onClose
            )
        }
        .environment(model)
        hostingView.rootView = AnyView(view)
    }
}

private struct FloatingStatusPillView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.alasTheme) private var theme
    @Environment(\.locale) private var locale

    let isExpanded: Bool
    let onToggleExpand: () -> Void
    let onClose: () -> Void

    private var cornerRadius: CGFloat { isExpanded ? 18 : 21 }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        ZStack {
            AlasBackdropView(cornerRadius: cornerRadius, isFloatingSurface: true)

            VStack(alignment: .leading, spacing: 10) {
                compactRow
                if isExpanded {
                    AlasSoftSeparator()
                    expandedContent
                }
            }
            .padding(.horizontal, isExpanded ? 14 : 12)
            .padding(.vertical, isExpanded ? 12 : 8)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .clipShape(shape)
        .overlay {
            shape.strokeBorder(theme.cardBorder, lineWidth: 1.0)
                .allowsHitTesting(false)
        }
        .overlay {
            if theme.effectiveRimGlintEnabled {
                AlasRimGlintOverlay(
                    cornerRadius: cornerRadius,
                    lineWidth: 1.5,
                    glowRadius: 110,
                    isEnabled: true,
                    allowsNonKeyTracking: true
                )
                .allowsHitTesting(false)
            }
        }
    }

    private var compactRow: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(theme.semanticDot(statusTone))
                .frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 1) {
                Text(primaryTitle)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                if !isExpanded {
                    Text(model.selectedInstance)
                        .font(.caption2)
                        .foregroundStyle(theme.secondaryText)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            if model.currentInstance?.state == 3 {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(theme.semanticText(.destructive))
            }
            Button(action: onToggleExpand) {
                Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                    .font(.caption2.weight(.semibold))
                    .frame(width: 20, height: 20)
                    .background(theme.nestedSurfaceFill, in: Circle())
            }
            .buttonStyle(.plain)
            .help(isExpanded ? "Collapse" : "Expand")
        }
    }

    private var expandedContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                AlasStatusBadge(model.selectedInstance, tone: statusTone, showDot: true)
                if let pending = model.scheduler?.pending.count {
                    AlasInfoChip("Queued", "\(pending)")
                }
                Spacer(minLength: 0)
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.caption2)
                        .foregroundStyle(theme.secondaryText)
                }
                .buttonStyle(.plain)
                .help("Hide HUD Pill")
            }

            if let next = model.scheduler?.pending.first {
                AlasNestedSurface(cornerRadius: AlasRadius.chip, padding: 8) {
                    HStack(spacing: 6) {
                        Image(systemName: "clock")
                            .font(.caption2)
                            .foregroundStyle(theme.secondaryText)
                        Text(model.localizedTaskName(next.command))
                            .font(.caption.weight(.medium))
                            .lineLimit(1)
                        Spacer()
                        if !next.nextRun.isEmpty {
                            Text(next.nextRun)
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(theme.secondaryText)
                        }
                    }
                }
            }

            if let frame = model.screenCaptureState.frame, let img = NSImage(data: frame) {
                Image(nsImage: img)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(maxWidth: .infinity, maxHeight: 54)
                    .clipShape(RoundedRectangle(cornerRadius: AlasRadius.chip, style: .continuous))
            }

            Spacer(minLength: 0)

            HStack(spacing: 6) {
                AlasGlassControlGroup(spacing: 6) {
                    if model.isMainLoopRunning {
                        Button {
                            Task { await model.stopScheduler() }
                        } label: {
                            Label("Stop", systemImage: "stop.fill")
                        }
                        .buttonStyle(.glass)
                        .controlSize(.small)
                        .disabled(!model.canStopScheduler)
                    } else {
                        Button {
                            Task { await model.startScheduler() }
                        } label: {
                            Label("Start", systemImage: "play.fill")
                        }
                        .buttonStyle(.glassProminent)
                        .controlSize(.small)
                        .disabled(!model.canStartScheduler)
                    }

                    Button {
                        model.setWorkspaceSplitMode(.single)
                        model.selectedSection = .logs
                        AppDelegateBridge.showMainWindow()
                    } label: {
                        Image(systemName: "terminal")
                    }
                    .buttonStyle(.glass)
                    .controlSize(.small)
                    .help("Log Terminal")

                    Button {
                        AppDelegateBridge.showMainWindow()
                    } label: {
                        Image(systemName: "macwindow")
                    }
                    .buttonStyle(.glass)
                    .controlSize(.small)
                    .help("Open Main Window")
                }
                Spacer(minLength: 0)
            }
        }
    }

    private var statusTone: AlasSemanticTone {
        if model.phase.isFailed || model.currentInstance?.state == 3 { return .destructive }
        if model.isMainLoopRunning { return .success }
        if model.isBridgeRunning && model.bridgeReachable { return .info }
        return .neutral
    }

    private var primaryTitle: String {
        if let current = model.scheduler?.current {
            return model.localizedTaskName(current.command)
        }
        if let inst = model.currentInstance, inst.alive {
            return inst.runningFunc ?? String(localized: LocalizedStringResource("Running", locale: locale))
        }
        return model.isBridgeRunning
            ? String(localized: LocalizedStringResource("Engine idle", locale: locale))
            : String(localized: LocalizedStringResource("Offline", locale: locale))
    }
}
