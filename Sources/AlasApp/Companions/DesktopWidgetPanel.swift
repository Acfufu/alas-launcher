import AppKit
import SwiftUI
import AlasCore

/// Controller for the desktop-layer translucent glass status widget.
/// Sits directly above desktop icons (`desktopIconWindow + 1`) and beneath normal app windows.
@MainActor
final class DesktopWidgetController: NSObject, NSWindowDelegate {
    private let model: AppModel
    private let panel: NonActivatingGlassPanel
    private let hostingView: NSHostingView<AnyView>
    private let positionDefaultsKey: String

    private static let widgetSize = NSSize(width: 288, height: 224)

    init(model: AppModel) {
        self.model = model
        self.positionDefaultsKey = "Alas.DesktopWidgetOrigin.\(model.paths.profile.rawValue)"

        self.panel = NonActivatingGlassPanel(
            contentRect: NSRect(origin: .zero, size: Self.widgetSize),
            level: AlasOverlayLevel.desktopWidget,
            movableByBackground: true,
            collectionBehavior: [.canJoinAllSpaces, .stationary, .ignoresCycle]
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

    func clampToScreen() {
        let clamped = CompanionOverlayCoordinator.clampedFrame(panel.frame)
        if clamped != panel.frame {
            panel.setFrame(clamped, display: true)
        }
    }

    func resetPosition() {
        UserDefaults.standard.removeObject(forKey: positionDefaultsKey)
        restoreOrDefaultPosition()
    }

    func windowDidMove(_ notification: Notification) {
        UserDefaults.standard.set(NSStringFromPoint(panel.frame.origin), forKey: positionDefaultsKey)
    }

    private func restoreOrDefaultPosition() {
        let visible = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        let origin: NSPoint
        if let saved = UserDefaults.standard.string(forKey: positionDefaultsKey) {
            origin = NSPointFromString(saved)
        } else {
            origin = NSPoint(x: visible.maxX - Self.widgetSize.width - 28, y: visible.minY + 32)
        }
        let clamped = CompanionOverlayCoordinator.clampedFrame(NSRect(origin: origin, size: Self.widgetSize))
        panel.setFrame(clamped, display: true)
    }

    private func rebuildRootView() {
        let onReset: () -> Void = { [weak self] in self?.resetPosition() }
        let onHide: () -> Void = { [weak self] in
            self?.model.updateSettings { $0.desktopWidgetEnabled = false }
        }
        let view = CompanionRootWrapper {
            DesktopGlassWidgetView(
                onResetPosition: onReset,
                onHideWidget: onHide
            )
        }
        .environment(model)
        hostingView.rootView = AnyView(view)
    }
}

private struct DesktopGlassWidgetView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.alasTheme) private var theme
    @Environment(\.locale) private var locale

    let onResetPosition: () -> Void
    let onHideWidget: () -> Void

    var body: some View {
        let radius: CGFloat = 18
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        let runningCount = model.scheduler?.current == nil ? 0 : 1
        let queuedCount = model.scheduler?.pending.count ?? 0
        let waitingCount = model.scheduler?.waiting.count ?? 0

        ZStack {
            AlasBackdropView(cornerRadius: radius, isFloatingSurface: true)

            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 7) {
                    Circle()
                        .fill(theme.semanticDot(statusTone))
                        .frame(width: 8, height: 8)
                    Text("Alas · \(model.selectedInstance)")
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                    Spacer()
                    AlasStatusBadge(statusLabel, tone: statusTone)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(currentTaskLabel)
                        .font(.headline)
                        .lineLimit(1)
                    Text(emulatorSummaryText)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(theme.secondaryText)
                        .lineLimit(1)
                }

                AlasSegmentedMeterBar(
                    totalSlots: 12,
                    filledSegments: [
                        AlasMeterSegment(id: "run", value: runningCount, color: .green),
                        AlasMeterSegment(id: "queue", value: queuedCount, color: .blue),
                        AlasMeterSegment(id: "wait", value: waitingCount, color: .purple.opacity(0.75)),
                    ],
                    height: 7
                )

                AlasSoftSeparator()

                let upcoming = Array((model.scheduler?.pending ?? []).prefix(3))
                if upcoming.isEmpty {
                    Text("Queue is empty")
                        .font(.caption)
                        .foregroundStyle(theme.secondaryText)
                } else {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(upcoming, id: \.command) { task in
                            HStack(spacing: 5) {
                                Circle().fill(Color.blue).frame(width: 5, height: 5)
                                Text(model.localizedTaskName(task.command))
                                    .font(.caption)
                                    .lineLimit(1)
                                Spacer(minLength: 4)
                                if !task.nextRun.isEmpty {
                                    Text(task.nextRun)
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(theme.secondaryText)
                                        .lineLimit(1)
                                }
                            }
                        }
                    }
                }

                Spacer(minLength: 0)

                HStack(spacing: 6) {
                    if model.isMainLoopRunning {
                        Button("Stop") {
                            Task { await model.stopScheduler() }
                        }
                        .buttonStyle(.glass)
                        .controlSize(.mini)
                        .disabled(!model.canStopScheduler)
                    } else {
                        Button("Start") {
                            Task { await model.startScheduler() }
                        }
                        .buttonStyle(.glassProminent)
                        .controlSize(.mini)
                        .disabled(!model.canStartScheduler)
                    }
                    Spacer()
                    Button("Open Main Window") {
                        AppDelegateBridge.showMainWindow()
                    }
                    .buttonStyle(.glass)
                    .controlSize(.mini)
                }
            }
            .padding(14)
        }
        .clipShape(shape)
        .overlay {
            shape.strokeBorder(theme.cardBorder, lineWidth: 1.0)
                .allowsHitTesting(false)
        }
        .overlay {
            if theme.effectiveRimGlintEnabled {
                AlasRimGlintOverlay(
                    cornerRadius: radius,
                    lineWidth: 1.4,
                    glowRadius: 120,
                    isEnabled: true,
                    allowsNonKeyTracking: true
                )
                .allowsHitTesting(false)
            }
        }
        .contextMenu {
            Button("Open Main Window") { AppDelegateBridge.showMainWindow() }
            Button("Reset Panel Positions", action: onResetPosition)
            Divider()
            Button("Hide Desktop Widget", action: onHideWidget)
        }
    }

    private var statusTone: AlasSemanticTone {
        if model.phase.isFailed || model.currentInstance?.state == 3 { return .destructive }
        if model.isMainLoopRunning { return .success }
        if model.isBridgeRunning && model.bridgeReachable { return .info }
        return .neutral
    }

    private var statusLabel: String {
        if model.isMainLoopRunning { return String(localized: LocalizedStringResource("Running", locale: locale)) }
        if model.isBridgeRunning { return String(localized: LocalizedStringResource("Idle", locale: locale)) }
        return String(localized: LocalizedStringResource("Offline", locale: locale))
    }

    private var currentTaskLabel: String {
        if let current = model.scheduler?.current {
            return model.localizedTaskName(current.command)
        }
        return model.isBridgeRunning
            ? String(localized: LocalizedStringResource("No task running", locale: locale))
            : String(localized: LocalizedStringResource("Engine stopped", locale: locale))
    }

    private var emulatorSummaryText: String {
        guard let snap = model.fleetSnapshot else {
            return "OCR \(model.ocrBackendLabel)"
        }
        let running = snap.avds.filter(\.running).count
        return String(localized: LocalizedStringResource("AVDs \(running)/\(snap.avds.count) · OCR \(model.ocrBackendLabel)", locale: locale))
    }
}
