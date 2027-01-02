import SwiftUI
import AppKit
import AlasCore

/// Shared Bento Control Center surface rendered inside both the detached L2
/// `IslandControlCenterPanel` (`364pt`) and the `MenuBarExtra(.window)` popover (`348pt`).
struct ControlCenterBentoView: View {
    enum Presentation {
        case islandPanel
        case menuBarPopover
    }

    private enum DrillDown: Equatable {
        case none
        case queue
        case emulators
    }

    @Environment(AppModel.self) private var model
    @Environment(\.alasTheme) private var theme
    @Environment(\.openWindow) private var openWindow
    @Environment(\.locale) private var locale

    let presentation: Presentation
    var onRequestDismiss: (() -> Void)? = nil
    var onPreferredHeightChange: ((CGFloat) -> Void)? = nil

    @State private var drillDown: DrillDown = .none

    private var surfaceWidth: CGFloat {
        presentation == .islandPanel ? NotchIslandMetrics.controlCenterWidth : 348
    }

    private var tier: ControlTier {
        ControlTier(model.settings.emulatorControlTier)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            switch drillDown {
            case .none:
                headerCard
                if model.instances.count > 1 {
                    instanceStrip
                }
                schedulerCard
                emulatorCard
                companionsCard
                if let error = model.lastActionError {
                    AlasAlertBanner(symbol: "exclamationmark.triangle.fill", tone: .destructive, message: error)
                }
                footerTiles
            case .queue:
                queueDrillDownCard
            case .emulators:
                emulatorsDrillDownCard
            }
        }
        .padding(12)
        .frame(width: surfaceWidth)
        .background {
            if presentation == .islandPanel {
                AlasBackdropView(cornerRadius: NotchIslandMetrics.controlCenterCornerRadius, isFloatingSurface: true)
                    .overlay {
                        RoundedRectangle(cornerRadius: NotchIslandMetrics.controlCenterCornerRadius, style: .continuous)
                            .strokeBorder(theme.cardBorder, lineWidth: 0.9)
                            .allowsHitTesting(false)
                    }
            } else {
                AlasBackdropView(isFloatingSurface: true)
            }
        }
        .clipShape(
            RoundedRectangle(
                cornerRadius: presentation == .islandPanel ? NotchIslandMetrics.controlCenterCornerRadius : 0,
                style: .continuous
            )
        )
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.height
        } action: { newHeight in
            if newHeight > 0 {
                onPreferredHeightChange?(newHeight.rounded(.up))
            }
        }
        .task {
            await model.refreshFleet()
        }
        .onAppear {
            if presentation == .menuBarPopover {
                CompanionOverlayCoordinator.shared.dismissIslandControlCenter(animated: false)
            }
        }
    }

    // MARK: Header Card

    private var headerCard: some View {
        AlasOpticalCard(cornerRadius: AlasRadius.card, padding: 12, enablesRimGlint: false) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Circle()
                        .fill(theme.semanticDot(statusTone))
                        .frame(width: 8.5, height: 8.5)
                    Text(statusTitle)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    if model.phase.isBusy {
                        ProgressView().controlSize(.mini)
                    }
                    Button {
                        model.cycleAppearanceMode()
                    } label: {
                        Image(systemName: model.settings.appearanceMode.symbolName)
                            .font(.caption)
                    }
                    .buttonStyle(.glass)
                    .controlSize(.mini)
                    .help("Cycle Appearance")
                }

                HStack(spacing: 6) {
                    AlasInfoChip("OCR", model.ocrBackendLabel)
                    AlasInfoChip("Port", "\(model.runtimeInfo?.port ?? model.settings.port)")
                    AlasStatusBadge(
                        model.bridgeReachable
                            ? String(localized: LocalizedStringResource("Live", locale: locale))
                            : (model.isBridgeRunning
                                ? String(localized: LocalizedStringResource("No live stream", locale: locale))
                                : String(localized: LocalizedStringResource("Offline", locale: locale))),
                        tone: model.bridgeReachable ? .success : (model.isBridgeRunning ? .warning : .neutral),
                        showDot: true
                    )
                }

                if let phaseText = phaseDetail {
                    Text(phaseText)
                        .font(.caption2)
                        .foregroundStyle(theme.secondaryText)
                        .lineLimit(2)
                }

                if !model.isBridgeRunning {
                    Button {
                        Task { await model.startEngine() }
                    } label: {
                        Label(model.phase.isFailed ? "Retry Engine Start" : "Start Engine", systemImage: "power")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.glassProminent)
                    .controlSize(.small)
                    .disabled(model.phase.isBusy)
                } else if let health = model.health {
                    Text("Upstream \(UIFormat.shaShort(health.upstreamSHA, length: 10)) · bridge \(health.version)")
                        .font(.caption2.monospaced())
                        .foregroundStyle(theme.tertiaryText)
                        .lineLimit(1)
                }
            }
        }
    }

    private var instanceStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(model.instances, id: \.name) { instance in
                    let selected = instance.name == model.selectedInstance
                    Button {
                        model.selectInstance(instance.name)
                    } label: {
                        HStack(spacing: 5) {
                            Circle()
                                .fill(theme.semanticDot(instance.alive ? .success : AlasStatusFormat.stateTone(instance.state)))
                                .frame(width: 6, height: 6)
                            Text(instance.name)
                                .font(.caption.weight(selected ? .semibold : .medium))
                        }
                        .foregroundStyle(selected ? Color.white : .primary)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(selected ? Color.accentColor : theme.cardFill, in: Capsule())
                        .overlay {
                            Capsule().strokeBorder(selected ? Color.clear : theme.cardBorder, lineWidth: 0.75)
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    // MARK: Scheduler Card (In-Place Entry to Queue Drill-Down)

    private var schedulerCard: some View {
        AlasOpticalCard(cornerRadius: AlasRadius.card, padding: 12, enablesRimGlint: false) {
            VStack(alignment: .leading, spacing: 9) {
                if model.isMainLoopRunning || model.isToolRunning {
                    Button {
                        Task {
                            if model.isMainLoopRunning {
                                await model.stopScheduler()
                            }
                        }
                    } label: {
                        HStack(spacing: 6) {
                            if model.schedulerActionBusy {
                                ProgressView().controlSize(.small)
                            }
                            Label(
                                model.isMainLoopRunning ? "Stop Scheduler" : "Tool Running — Stop in Task Settings",
                                systemImage: "stop.fill"
                            )
                            Spacer()
                        }
                    }
                    .buttonStyle(.glass)
                    .controlSize(.small)
                    .disabled(!model.canStopScheduler || model.isToolRunning)
                } else {
                    Button {
                        Task { await model.startScheduler() }
                    } label: {
                        HStack(spacing: 6) {
                            if model.schedulerActionBusy {
                                ProgressView().controlSize(.small)
                            }
                            Label("Start Scheduler", systemImage: "play.fill")
                            Spacer()
                        }
                    }
                    .buttonStyle(.glassProminent)
                    .controlSize(.small)
                    .disabled(!model.canStartScheduler)
                }

                if let current = model.scheduler?.current {
                    HStack(spacing: 6) {
                        Image(systemName: "play.circle.fill")
                            .foregroundStyle(theme.semanticText(.success))
                        VStack(alignment: .leading, spacing: 1) {
                            Text("Running: \(model.localizedTaskName(current.command))")
                                .font(.callout.weight(.medium))
                                .lineLimit(1)
                            if !current.nextRun.isEmpty {
                                Text(current.nextRun)
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(theme.secondaryText)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                } else {
                    Text(model.isBridgeRunning ? "No task running" : "Engine stopped")
                        .font(.caption)
                        .foregroundStyle(theme.secondaryText)
                }

                let pendingCount = model.scheduler?.pending.count ?? 0
                let waitingCount = model.scheduler?.waiting.count ?? 0
                Button {
                    withAnimation(drillAnimation) { drillDown = .queue }
                } label: {
                    AlasNestedSurface(outerRadius: AlasRadius.card, inset: 5, padding: 8) {
                        HStack(spacing: 6) {
                            Image(systemName: "list.bullet.rectangle")
                                .font(.caption)
                                .foregroundStyle(theme.secondaryText)
                            Text("Queued \(pendingCount) · Waiting \(waitingCount)")
                                .font(.caption.weight(.medium).monospacedDigit())
                                .lineLimit(1)
                            Spacer(minLength: 4)
                            Image(systemName: "chevron.right")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(theme.secondaryText)
                        }
                    }
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: Emulators Card (In-Place Entry to Emulators Drill-Down)

    private var emulatorCard: some View {
        AlasOpticalCard(cornerRadius: AlasRadius.card, padding: 11, enablesRimGlint: false) {
            VStack(alignment: .leading, spacing: 7) {
                Button {
                    withAnimation(drillAnimation) { drillDown = .emulators }
                } label: {
                    HStack(spacing: 6) {
                        Label("Emulators", systemImage: "display")
                            .font(.caption.weight(.semibold))
                        Spacer()
                        if let snapshot = model.fleetSnapshot {
                            Text("\(snapshot.avds.filter(\.running).count)/\(snapshot.avds.count) running · \(snapshot.tier.rawValue)")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(theme.secondaryText)
                        }
                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(theme.secondaryText)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if let snapshot = model.fleetSnapshot {
                    if snapshot.avds.isEmpty {
                        Text("No AVDs found")
                            .font(.caption)
                            .foregroundStyle(theme.secondaryText)
                    } else {
                        ForEach(snapshot.avds.prefix(3)) { avd in
                            HStack(spacing: 6) {
                                Circle()
                                    .fill(avd.running ? theme.semanticDot(.success) : theme.semanticDot(.neutral))
                                    .frame(width: 6, height: 6)
                                Text(avd.name)
                                    .font(.caption.weight(.medium))
                                    .lineLimit(1)
                                Text(
                                    avd.running
                                        ? AlasStatusFormat.avdModeLabel(avd.mode, locale: locale)
                                        : String(localized: LocalizedStringResource("stopped", locale: locale))
                                )
                                .font(.caption)
                                .foregroundStyle(theme.secondaryText)
                                if avd.running, let port = avd.effectivePort {
                                    Text(verbatim: ":\(port)")
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(theme.secondaryText)
                                }
                                Spacer(minLength: 0)
                                if avd.running && avd.ownership == .external {
                                    Image(systemName: "exclamationmark.triangle.fill")
                                        .font(.caption2)
                                        .foregroundStyle(theme.semanticText(.warning))
                                } else if avd.blockedReason != nil && !avd.running {
                                    Image(systemName: "lock.fill")
                                        .font(.caption2)
                                        .foregroundStyle(theme.semanticText(.warning))
                                }
                            }
                        }
                    }
                    if snapshot.maaendPresent {
                        Label("MaaEnd running — non-exempt starts blocked", systemImage: "exclamationmark.triangle.fill")
                            .font(.caption2)
                            .foregroundStyle(theme.semanticText(.warning))
                    }
                } else {
                    Text("Scanning emulator processes…")
                        .font(.caption)
                        .foregroundStyle(theme.secondaryText)
                }
            }
        }
    }

    // MARK: In-Place Drill-Down #1 — Task Queue

    private var queueDrillDownCard: some View {
        let pending = model.scheduler?.pending ?? []
        let waiting = model.scheduler?.waiting ?? []
        return AlasOpticalCard(cornerRadius: AlasRadius.card, padding: 12, enablesRimGlint: false) {
            VStack(alignment: .leading, spacing: 10) {
                drillDownHeader("Task Queue")

                if let current = model.scheduler?.current {
                    AlasNestedSurface(outerRadius: AlasRadius.card, inset: 5, padding: 8) {
                        HStack(spacing: 6) {
                            Image(systemName: "play.circle.fill")
                                .foregroundStyle(theme.semanticText(.success))
                            Text(model.localizedTaskName(current.command))
                                .font(.callout.weight(.semibold))
                                .lineLimit(1)
                            Spacer(minLength: 4)
                            if !current.nextRun.isEmpty {
                                Text(current.nextRun)
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(theme.secondaryText)
                            }
                        }
                    }
                }

                if pending.isEmpty && waiting.isEmpty {
                    Text("No pending or waiting tasks")
                        .font(.caption)
                        .foregroundStyle(theme.secondaryText)
                        .padding(.vertical, 12)
                        .frame(maxWidth: .infinity, alignment: .center)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 8) {
                            if !pending.isEmpty {
                                Text("Queued (\(pending.count))")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(theme.secondaryText)
                                ForEach(pending, id: \.command) { task in
                                    taskRow(task, dotColor: .blue)
                                }
                            }
                            if !waiting.isEmpty {
                                if !pending.isEmpty { AlasSoftSeparator() }
                                Text("Waiting (\(waiting.count))")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(theme.secondaryText)
                                ForEach(waiting, id: \.command) { task in
                                    taskRow(task, dotColor: .purple.opacity(0.8))
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 280)
                }
            }
        }
    }

    private func taskRow(_ task: SchedulerTask, dotColor: Color) -> some View {
        HStack(spacing: 6) {
            Circle().fill(dotColor).frame(width: 5.5, height: 5.5)
            Text(model.localizedTaskName(task.command))
                .font(.caption)
                .lineLimit(1)
            Spacer(minLength: 4)
            if !task.nextRun.isEmpty {
                Text(task.nextRun)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(theme.tertiaryText)
                    .lineLimit(1)
            }
        }
    }

    // MARK: In-Place Drill-Down #2 — Emulators Control

    private var emulatorsDrillDownCard: some View {
        AlasOpticalCard(cornerRadius: AlasRadius.card, padding: 12, enablesRimGlint: false) {
            VStack(alignment: .leading, spacing: 10) {
                drillDownHeader("Emulators")

                if let snapshot = model.fleetSnapshot {
                    if snapshot.avds.isEmpty {
                        Text("No AVDs found")
                            .font(.caption)
                            .foregroundStyle(theme.secondaryText)
                            .padding(.vertical, 10)
                    } else {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 8) {
                                ForEach(snapshot.avds) { avd in
                                    emulatorControlRow(avd)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(maxHeight: 300)
                    }

                    if snapshot.maaendPresent {
                        Label("MaaEnd running — non-exempt starts blocked", systemImage: "exclamationmark.triangle.fill")
                            .font(.caption2)
                            .foregroundStyle(theme.semanticText(.warning))
                    }
                } else {
                    Text("Scanning emulator processes…")
                        .font(.caption)
                        .foregroundStyle(theme.secondaryText)
                }

                if let error = model.fleetActionError {
                    AlasAlertBanner(symbol: "exclamationmark.triangle.fill", tone: .destructive, message: error)
                }

                Button {
                    openMainSection(.emulators)
                } label: {
                    Label("Manage Emulators", systemImage: "slider.horizontal.3")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.glass)
                .controlSize(.small)
            }
        }
    }

    private func emulatorControlRow(_ avd: AvdStatus) -> some View {
        AlasNestedSurface(outerRadius: AlasRadius.card, inset: 5, padding: 9) {
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(avd.running ? theme.semanticDot(.success) : theme.semanticDot(.neutral))
                        .frame(width: 7, height: 7)
                    Text(avd.name)
                        .font(.callout.weight(.semibold))
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    if avd.running && avd.ownership == .external {
                        AlasStatusBadge(
                            String(localized: LocalizedStringResource("External", locale: locale)),
                            tone: .warning,
                            symbol: "exclamationmark.triangle.fill"
                        )
                    }
                    AlasStatusBadge(
                        avd.running
                            ? AlasStatusFormat.avdModeLabel(avd.mode, locale: locale)
                            : String(localized: LocalizedStringResource("Stopped", locale: locale)),
                        tone: avd.running ? .success : .neutral
                    )
                }

                if avd.running {
                    HStack(spacing: 6) {
                        Button(role: .destructive) {
                            Task { await model.stopEmulator(avd: avd.name) }
                        } label: {
                            Label("Stop", systemImage: "stop.fill")
                        }
                        .buttonStyle(.glass)
                        .controlSize(.mini)
                        .disabled(!canStop(avd))

                        if avd.ownership == .external {
                            Button {
                                Task { await model.restartEmulator(avd: avd.name) }
                            } label: {
                                Label("Take over", systemImage: "arrow.triangle.2.circlepath")
                            }
                            .buttonStyle(.glass)
                            .controlSize(.mini)
                            .disabled(!canTakeOver(avd))
                        }

                        Button {
                            Task { await model.switchEmulatorMode(avd: avd.name, to: avd.mode != .headless) }
                        } label: {
                            Label(avd.mode == .headless ? "To windowed" : "To headless", systemImage: "arrow.left.arrow.right")
                        }
                        .buttonStyle(.glass)
                        .controlSize(.mini)
                        .disabled(!canSwitch(avd))
                        Spacer(minLength: 0)
                    }
                } else {
                    HStack(spacing: 6) {
                        Button {
                            Task { await model.startEmulator(avd: avd.name, headless: false) }
                        } label: {
                            Label("windowed", systemImage: "macwindow")
                        }
                        .buttonStyle(.glassProminent)
                        .controlSize(.mini)
                        .disabled(!canStart(avd))

                        Button {
                            Task { await model.startEmulator(avd: avd.name, headless: true) }
                        } label: {
                            Label("headless", systemImage: "moon.zzz")
                        }
                        .buttonStyle(.glass)
                        .controlSize(.mini)
                        .disabled(!canStart(avd))
                        Spacer(minLength: 0)
                    }
                }
            }
        }
    }

    private func drillDownHeader(_ title: LocalizedStringKey) -> some View {
        HStack(spacing: 8) {
            Button {
                withAnimation(drillAnimation) { drillDown = .none }
            } label: {
                Image(systemName: "chevron.left")
                    .font(.caption.weight(.semibold))
                    .frame(width: 24, height: 24)
                    .background(theme.nestedSurfaceFill, in: Circle())
                    .overlay {
                        Circle().strokeBorder(theme.cardBorder, lineWidth: 0.75)
                    }
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Back")

            Text(title)
                .font(.subheadline.weight(.semibold))
            Spacer()
        }
    }

    // MARK: Companion Quick Toggles Card

    private var companionsCard: some View {
        AlasOpticalCard(cornerRadius: AlasRadius.card, padding: 10, enablesRimGlint: false) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Desktop Companions")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(theme.secondaryText)
                LazyVGrid(
                    columns: [
                        GridItem(.flexible(), spacing: 6),
                        GridItem(.flexible(), spacing: 6),
                    ],
                    spacing: 6
                ) {
                    companionPill(
                        title: "HUD Pill",
                        symbol: "capsule",
                        isOn: model.settings.floatingStatusPillEnabled
                    ) {
                        model.updateSettings { $0.floatingStatusPillEnabled.toggle() }
                    }
                    companionPill(
                        title: "Island",
                        symbol: "rectangle.topthird.inset.filled",
                        isOn: model.settings.notchIslandHUDEnabled
                    ) {
                        model.updateSettings { $0.notchIslandHUDEnabled.toggle() }
                    }
                    companionPill(
                        title: "Widget",
                        symbol: "macwindow.on.rectangle",
                        isOn: model.settings.desktopWidgetEnabled
                    ) {
                        model.updateSettings { $0.desktopWidgetEnabled.toggle() }
                    }
                    companionPill(
                        title: "Menu Bar",
                        symbol: "menubar.rectangle",
                        isOn: model.settings.showMenuBarIcon
                    ) {
                        model.updateSettings { $0.showMenuBarIcon.toggle() }
                    }
                }
            }
        }
    }

    private func companionPill(
        title: LocalizedStringKey,
        symbol: String,
        isOn: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: symbol)
                    .font(.caption2)
                Text(title)
                    .font(.caption2.weight(.medium))
                    .lineLimit(1)
            }
            .foregroundStyle(isOn ? Color.white : .primary)
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity)
            .background(isOn ? Color.accentColor : theme.nestedSurfaceFill, in: Capsule())
            .overlay {
                Capsule().strokeBorder(isOn ? Color.clear : theme.cardBorder, lineWidth: 0.5)
            }
        }
        .buttonStyle(.plain)
    }

    // MARK: Footer Quick-Action Tiles (4-tile Bento row matching FinderX)

    private var footerTiles: some View {
        HStack(spacing: 6) {
            footerTile(title: "Main Window", symbol: "macwindow") {
                openMainWindow()
            }
            footerTile(title: "Logs", symbol: "terminal") {
                openMainSection(.logs)
            }
            footerTile(title: "Settings", symbol: "gearshape") {
                onRequestDismiss?()
                model.presentPreferences()
                openWindow(id: "settings")
                NSApp.activate()
            }
            footerTile(title: "Quit", symbol: "power.circle") {
                onRequestDismiss?()
                model.confirmAndQuit()
            }
        }
    }

    private func footerTile(title: LocalizedStringKey, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: symbol)
                    .font(.callout)
                Text(title)
                    .font(.caption2.weight(.medium))
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .background(theme.cardFill, in: RoundedRectangle(cornerRadius: AlasRadius.nestedCard, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: AlasRadius.nestedCard, style: .continuous)
                    .strokeBorder(theme.cardBorder, lineWidth: 0.75)
            }
        }
        .buttonStyle(.plain)
    }

    // MARK: Helpers

    private var drillAnimation: Animation? {
        theme.reduceMotion ? nil : .timingCurve(0.22, 1.0, 0.36, 1.0, duration: 0.16)
    }

    private func canStart(_ avd: AvdStatus) -> Bool {
        tier.allowsManualControl
            && !avd.running
            && avd.blockedReason == nil
            && model.fleetActionInFlight == nil
    }

    private func canStop(_ avd: AvdStatus) -> Bool {
        tier.allowsManualControl
            && avd.running
            && model.fleetActionInFlight == nil
    }

    private func canTakeOver(_ avd: AvdStatus) -> Bool {
        tier.allowsManualControl
            && avd.running
            && avd.blockedReason == nil
            && model.fleetActionInFlight == nil
    }

    private func canSwitch(_ avd: AvdStatus) -> Bool {
        let quick = model.fleetSnapshot?.quickSwitch ?? model.settings.emulatorQuickSwitch
        return tier.allowsManualControl
            && quick
            && avd.running
            && avd.mode != nil
            && avd.blockedReason == nil
            && model.fleetActionInFlight == nil
    }

    private func openMainWindow() {
        onRequestDismiss?()
        openWindow(id: "main")
        AppDelegateBridge.showMainWindow()
    }

    private func openMainSection(_ section: SidebarSection) {
        onRequestDismiss?()
        model.setWorkspaceSplitMode(.single)
        model.selectedSection = section
        openWindow(id: "main")
        AppDelegateBridge.showMainWindow()
    }

    private var statusTone: AlasSemanticTone {
        if model.phase.isBusy { return .accent }
        if model.phase.isFailed { return .warning }
        if model.isMainLoopRunning { return .success }
        if model.isBridgeRunning && model.bridgeReachable { return .info }
        return .neutral
    }

    private var statusTitle: String {
        if let instance = model.currentInstance {
            if instance.alive {
                if model.isMainLoopRunning {
                    return String(localized: LocalizedStringResource("Scheduler running (\(instance.name))", locale: locale))
                }
                return String(localized: LocalizedStringResource("Tool running: \(instance.runningFunc ?? "—")", locale: locale))
            }
            if instance.state == 3 {
                return String(localized: LocalizedStringResource("Instance error (\(instance.name))", locale: locale))
            }
            if model.isBridgeRunning {
                return String(localized: LocalizedStringResource("Engine online — idle", locale: locale))
            }
        }
        return model.menuBarStatusTitle
    }

    private var phaseDetail: String? {
        if model.phase.isBusy { return model.phase.message }
        if case .failed(let message) = model.phase { return message }
        if let pid = model.currentInstance?.pid ?? model.scheduler?.pid {
            return String(localized: LocalizedStringResource("pid \(pid)", locale: locale))
        }
        return nil
    }
}
