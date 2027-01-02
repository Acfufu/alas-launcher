import SwiftUI
import AppKit
import AlasCore

struct MenuBarView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.alasTheme) private var theme
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    @Environment(\.locale) private var locale

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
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
            footerBar
        }
        .padding(12)
        .frame(width: 348)
        .background(AlasBackdropView(isFloatingSurface: true))
        .task {
            await model.refreshFleet()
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

    // MARK: Scheduler Card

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

                taskSummary
            }
        }
    }

    private var taskSummary: some View {
        VStack(alignment: .leading, spacing: 6) {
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

            let pending = model.scheduler?.pending ?? []
            if !pending.isEmpty {
                AlasNestedSurface(outerRadius: AlasRadius.card, inset: 5, padding: 8) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Queued (\(pending.count))")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(theme.secondaryText)
                        ForEach(pending.prefix(4), id: \.command) { task in
                            HStack(spacing: 5) {
                                Circle().fill(Color.blue).frame(width: 5, height: 5)
                                Text(model.localizedTaskName(task.command))
                                    .font(.caption)
                                    .lineLimit(1)
                                Spacer(minLength: 0)
                                if !task.nextRun.isEmpty {
                                    Text(task.nextRun)
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(theme.tertiaryText)
                                        .lineLimit(1)
                                }
                            }
                        }
                        if pending.count > 4 {
                            Text("Show \(pending.count - 4) more")
                                .font(.caption2)
                                .foregroundStyle(theme.secondaryText)
                        }
                    }
                }
            }
            let waitingCount = model.scheduler?.waiting.count ?? 0
            if waitingCount > 0 {
                Text(waitingCount == 1 ? "Waiting: \(waitingCount) task" : "Waiting: \(waitingCount) tasks")
                    .font(.caption2)
                    .foregroundStyle(theme.secondaryText)
            }
        }
    }

    // MARK: Emulators Card

    private var emulatorCard: some View {
        AlasOpticalCard(cornerRadius: AlasRadius.card, padding: 11, enablesRimGlint: false) {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Label("Emulators", systemImage: "display")
                        .font(.caption.weight(.semibold))
                    Spacer()
                    if let snapshot = model.fleetSnapshot {
                        Text("\(snapshot.avds.filter(\.running).count)/\(snapshot.avds.count) running · \(snapshot.tier.rawValue)")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(theme.secondaryText)
                    }
                }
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
                                if let blocked = avd.blockedReason, !avd.running {
                                    Image(systemName: "lock.fill")
                                        .font(.caption2)
                                        .foregroundStyle(theme.semanticText(.warning))
                                        .help("Blocked: \(blocked)")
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
                Button {
                    model.setWorkspaceSplitMode(.single)
                    model.selectedSection = .emulators
                    AppDelegateBridge.showMainWindow()
                } label: {
                    Label("Manage Emulators", systemImage: "slider.horizontal.3")
                        .font(.caption)
                }
                .buttonStyle(.glass)
                .controlSize(.mini)
            }
        }
    }

    // MARK: Companion Quick Toggles Card

    private var companionsCard: some View {
        AlasOpticalCard(cornerRadius: AlasRadius.card, padding: 10, enablesRimGlint: false) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Desktop Companions")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(theme.secondaryText)
                HStack(spacing: 6) {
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

    // MARK: Footer

    private var footerBar: some View {
        AlasOpticalCard(cornerRadius: AlasRadius.nestedCard, padding: 8, enablesRimGlint: false) {
            VStack(spacing: 5) {
                Button {
                    openMainWindow()
                } label: {
                    Label("Open Main Window", systemImage: "macwindow")
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.plain)

                AlasSoftSeparator()

                Button {
                    model.presentPreferences()
                    openSettings()
                } label: {
                    HStack {
                        Label("Settings…", systemImage: "gearshape")
                        Spacer()
                        Text(verbatim: "⌘,")
                            .font(.caption.monospaced())
                            .foregroundStyle(theme.secondaryText)
                    }
                }
                .buttonStyle(.plain)

                AlasSoftSeparator()

                Button {
                    model.confirmAndQuit()
                } label: {
                    Label("Quit Alas", systemImage: "power.circle")
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.plain)
            }
            .font(.callout)
        }
    }

    // MARK: Status Helpers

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
            if model.isBridgeRunning { return String(localized: LocalizedStringResource("Engine online — idle", locale: locale)) }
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

    private func openMainWindow() {
        openWindow(id: "main")
        AppDelegateBridge.showMainWindow()
    }
}
