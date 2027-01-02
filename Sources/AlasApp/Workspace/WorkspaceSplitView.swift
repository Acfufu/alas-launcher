import SwiftUI
import AppKit
import AlasCore

/// FinderX-inspired 2 / 3 / 4-pane split workspace.
///
/// Each slot independently picks a content module (`Scheduler & Queue`, `Live Logs`,
/// `Emulator Preview`, `Instance Summary`) and either follows the active instance
/// or pins to a specific instance. Clicking a pane illuminates its 1.5pt accent focus ring.
struct WorkspaceSplitView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.alasTheme) private var theme

    private var layout: WorkspaceLayoutConfig {
        model.settings.workspaceLayout
    }

    var body: some View {
        let slots = layout.slots
        Group {
            switch layout.mode {
            case .single:
                OverviewView()
            case .dualHorizontal:
                HStack(spacing: AlasSpacing.related) {
                    paneView(slots[0])
                    paneView(slots[1])
                }
            case .tripleMasterDetail:
                HStack(spacing: AlasSpacing.related) {
                    VStack(spacing: AlasSpacing.related) {
                        paneView(slots[0])
                        paneView(slots[2])
                    }
                    .frame(minWidth: 320, maxWidth: 460)
                    paneView(slots[1])
                }
            case .quadGrid:
                VStack(spacing: AlasSpacing.related) {
                    HStack(spacing: AlasSpacing.related) {
                        paneView(slots[0])
                        paneView(slots[1])
                    }
                    HStack(spacing: AlasSpacing.related) {
                        paneView(slots[2])
                        paneView(slots[3])
                    }
                }
            }
        }
        .padding(AlasSpacing.inset)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task {
            await model.refreshAllWorkspaceSchedulers()
            await model.refreshFleet()
            model.syncSplitScreenPreview()
        }
        .onChange(of: layout.mode) { _, _ in
            Task {
                await model.refreshAllWorkspaceSchedulers()
                model.syncSplitScreenPreview()
            }
        }
        .onDisappear {
            if model.selectedSection != .emulators {
                model.stopScreenPreview()
            }
        }
    }

    private func paneView(_ slot: WorkspacePaneSlot) -> some View {
        WorkspacePaneCard(
            slot: slot,
            isFocused: layout.focusedSlotID == slot.id
        )
    }
}

private struct WorkspacePaneCard: View {
    @Environment(AppModel.self) private var model
    @Environment(\.alasTheme) private var theme
    @Environment(\.locale) private var locale

    let slot: WorkspacePaneSlot
    let isFocused: Bool

    private var boundInstanceName: String {
        model.resolvedInstanceName(for: slot)
    }

    private var boundInstance: InstanceSummary? {
        model.instanceSummary(named: boundInstanceName)
    }

    private var boundScheduler: SchedulerSnapshot? {
        model.schedulerSnapshot(for: boundInstanceName)
    }

    var body: some View {
        AlasOpticalCard(
            cornerRadius: AlasRadius.card,
            padding: 12,
            isFocused: isFocused
        ) {
            VStack(alignment: .leading, spacing: 10) {
                paneHeader
                AlasSoftSeparator()
                paneBody
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(RoundedRectangle(cornerRadius: AlasRadius.card, style: .continuous))
        .onTapGesture {
            model.focusWorkspaceSlot(slot.id, syncInstance: true)
        }
    }

    // MARK: Pane Header

    private var paneHeader: some View {
        let dotTone: AlasSemanticTone = {
            if slot.contentKind == .emulatorPreview {
                let anyRunning = model.fleetSnapshot?.avds.contains(where: \.running) ?? false
                return anyRunning ? .success : .neutral
            }
            guard let inst = boundInstance else { return .neutral }
            return inst.alive ? .success : AlasStatusFormat.stateTone(inst.state)
        }()

        return HStack(spacing: 8) {
            Circle()
                .fill(theme.semanticDot(dotTone))
                .frame(width: 7.5, height: 7.5)

            if slot.contentKind == .emulatorPreview {
                avdPickerMenu
            } else {
                instancePickerMenu
            }

            contentKindMenu

            Spacer(minLength: 4)

            if slot.contentKind != .emulatorPreview {
                quickStartStopButton
            }
        }
    }

    private var instancePickerMenu: some View {
        Menu {
            Button {
                model.updateWorkspaceSlot(slot.id) { $0.instanceName = nil }
            } label: {
                Text("Follow Active (\(model.selectedInstance))")
            }
            if !model.instances.isEmpty {
                Divider()
                ForEach(model.instances, id: \.name) { instance in
                    Button {
                        model.updateWorkspaceSlot(slot.id) { $0.instanceName = instance.name }
                    } label: {
                        Text(instance.name)
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Text(boundInstanceName)
                    .font(.callout.weight(.semibold))
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.caption2)
                    .foregroundStyle(theme.secondaryText)
            }
        }
        .buttonStyle(.plain)
    }

    private var avdPickerMenu: some View {
        let avds = model.fleetSnapshot?.avds ?? []
        let activeName = resolvedAVD?.name ?? String(localized: LocalizedStringResource("Emulators", locale: locale))
        return Menu {
            Button("Auto (first running)") {
                model.updateWorkspaceSlot(slot.id) { $0.avdName = nil }
            }
            if !avds.isEmpty {
                Divider()
                ForEach(avds) { avd in
                    Button(avd.name) {
                        model.updateWorkspaceSlot(slot.id) { $0.avdName = avd.name }
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Text(activeName)
                    .font(.callout.weight(.semibold))
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.caption2)
                    .foregroundStyle(theme.secondaryText)
            }
        }
        .buttonStyle(.plain)
    }

    private var contentKindMenu: some View {
        Menu {
            ForEach(WorkspacePaneContentKind.allCases, id: \.self) { kind in
                Button {
                    model.updateWorkspaceSlot(slot.id) { $0.contentKind = kind }
                } label: {
                    Label(contentTitle(kind), systemImage: contentSymbol(kind))
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: contentSymbol(slot.contentKind))
                    .font(.caption2)
                Text(contentTitle(slot.contentKind))
                    .font(.caption.weight(.medium))
            }
            .foregroundStyle(theme.secondaryText)
            .padding(.horizontal, 8)
            .padding(.vertical, 3.5)
            .background(theme.nestedSurfaceFill, in: Capsule())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var quickStartStopButton: some View {
        let alive = boundInstance?.alive ?? false
        if alive {
            Button {
                Task { await model.stopScheduler(for: boundInstanceName) }
            } label: {
                Image(systemName: "stop.fill")
            }
            .buttonStyle(.glass)
            .controlSize(.mini)
            .disabled(model.schedulerActionBusy)
            .help("Stop Scheduler")
        } else {
            Button {
                Task { await model.startScheduler(for: boundInstanceName) }
            } label: {
                Image(systemName: "play.fill")
            }
            .buttonStyle(.glassProminent)
            .controlSize(.mini)
            .disabled(model.schedulerActionBusy || !model.isBridgeRunning || boundInstance == nil)
            .help("Start Scheduler")
        }
    }

    // MARK: Pane Body Modules

    @ViewBuilder
    private var paneBody: some View {
        switch slot.contentKind {
        case .schedulerQueue:
            schedulerQueueModule
        case .liveLog:
            liveLogModule
        case .emulatorPreview:
            emulatorPreviewModule
        case .instanceSummary:
            instanceSummaryModule
        }
    }

    private var schedulerQueueModule: some View {
        let snap = boundScheduler
        let pending = snap?.pending ?? []
        let waiting = snap?.waiting ?? []
        return ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                if let current = snap?.current {
                    AlasNestedSurface(outerRadius: AlasRadius.card, inset: 5, padding: 9) {
                        HStack(spacing: 8) {
                            Image(systemName: "play.circle.fill")
                                .foregroundStyle(theme.semanticText(.success))
                            VStack(alignment: .leading, spacing: 2) {
                                Text(model.localizedTaskName(current.command))
                                    .font(.callout.weight(.semibold))
                                    .lineLimit(1)
                                Text(current.command)
                                    .font(.caption2)
                                    .foregroundStyle(theme.secondaryText)
                            }
                            Spacer()
                            AlasStatusBadge(
                                String(localized: LocalizedStringResource("Running", locale: locale)),
                                tone: .success,
                                showDot: true
                            )
                        }
                    }
                } else {
                    Text(boundInstance?.alive == true ? "Scheduler running — waiting for next task" : "Nothing running")
                        .font(.caption)
                        .foregroundStyle(theme.secondaryText)
                }

                if !pending.isEmpty {
                    Text("Queued (\(pending.count))")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(theme.secondaryText)
                    ForEach(Array(pending.prefix(8).enumerated()), id: \.offset) { _, task in
                        compactTaskRow(task, dotColor: .blue)
                    }
                }

                if !waiting.isEmpty {
                    Text("Waiting (\(waiting.count))")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(theme.secondaryText)
                        .padding(.top, 2)
                    ForEach(Array(waiting.prefix(6).enumerated()), id: \.offset) { _, task in
                        compactTaskRow(task, dotColor: .purple)
                    }
                }
            }
        }
    }

    private func compactTaskRow(_ task: SchedulerTask, dotColor: Color) -> some View {
        HStack(spacing: 6) {
            Circle().fill(dotColor).frame(width: 5.5, height: 5.5)
            Text(model.localizedTaskName(task.command))
                .font(.caption.weight(.medium))
                .lineLimit(1)
            Spacer(minLength: 4)
            if !task.nextRun.isEmpty {
                Text(task.nextRun)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(theme.secondaryText)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(theme.nestedSurfaceFill, in: RoundedRectangle(cornerRadius: AlasRadius.chip, style: .continuous))
    }

    private var liveLogModule: some View {
        let lines = model.tailLines(for: boundInstanceName, limit: 120)
        let innerRadius = AlasRadius.concentric(outer: AlasRadius.card, inset: 4)
        let shape = RoundedRectangle(cornerRadius: innerRadius, style: .continuous)
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    if lines.isEmpty {
                        Text("No log lines captured yet for \(boundInstanceName).")
                            .font(.caption.monospaced())
                            .foregroundStyle(theme.terminalSurfaceIsDark ? Color.white.opacity(0.6) : theme.secondaryText)
                            .padding(8)
                    } else {
                        ForEach(lines, id: \.seq) { line in
                            Text(line.plainText)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(tailLineColor(line))
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .textSelection(.enabled)
                                .onTapGesture {
                                    if let dir = line.errorDir {
                                        model.revealErrorDir(dir)
                                    }
                                }
                                .id(line.seq)
                        }
                    }
                }
                .padding(8)
            }
            .onChange(of: lines.last?.seq) { _, lastSeq in
                if let lastSeq {
                    proxy.scrollTo(lastSeq, anchor: .bottom)
                }
            }
        }
        .background(theme.terminalCanvasColor, in: shape)
        .clipShape(shape)
        .overlay {
            shape.strokeBorder(
                theme.terminalSurfaceIsDark ? Color.white.opacity(0.10) : theme.cardBorder,
                lineWidth: 0.75
            )
        }
    }

    private func tailLineColor(_ line: LogLine) -> Color {
        switch line.level {
        case .error, .critical:
            return theme.terminalSurfaceIsDark
                ? Color(.sRGB, red: 1.0, green: 0.54, blue: 0.52, opacity: 1.0)
                : theme.semanticText(.destructive)
        case .warning:
            return theme.terminalSurfaceIsDark
                ? Color(.sRGB, red: 1.0, green: 0.76, blue: 0.36, opacity: 1.0)
                : theme.semanticText(.warning)
        case .info, .unknown:
            return theme.terminalSurfaceIsDark
                ? Color.white.opacity(0.90)
                : Color(.sRGB, red: 0.12, green: 0.14, blue: 0.18, opacity: 1.0)
        case .debug, .trace:
            return theme.terminalSurfaceIsDark
                ? Color.white.opacity(0.62)
                : theme.secondaryText
        }
    }

    private var resolvedAVD: AvdStatus? {
        guard let avds = model.fleetSnapshot?.avds else { return nil }
        if let wanted = slot.avdName, let found = avds.first(where: { $0.name == wanted }) {
            return found
        }
        return avds.first(where: \.running) ?? avds.first
    }

    private var emulatorPreviewModule: some View {
        let avd = resolvedAVD
        let state = model.screenCaptureState
        let isActiveCapture = avd != nil && state.avd == avd?.name
        let innerRadius = AlasRadius.concentric(outer: AlasRadius.card, inset: 4)
        let shape = RoundedRectangle(cornerRadius: innerRadius, style: .continuous)

        return VStack(alignment: .leading, spacing: 8) {
            ZStack {
                shape.fill(Color(.sRGB, red: 0.043, green: 0.051, blue: 0.067, opacity: 1.0))
                if isActiveCapture, let frame = state.frame, let image = NSImage(data: frame) {
                    Image(nsImage: image)
                        .resizable()
                        .interpolation(.high)
                        .aspectRatio(contentMode: .fit)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let avd, avd.running {
                    VStack(spacing: 8) {
                        ProgressView().controlSize(.small).colorScheme(.dark)
                        Text("Connecting to \(avd.name)…")
                            .font(.caption)
                            .foregroundStyle(Color.white.opacity(0.75))
                    }
                } else {
                    VStack(spacing: 6) {
                        Image(systemName: "display.trianglebadge.exclamationmark")
                            .font(.title2)
                            .foregroundStyle(Color.white.opacity(0.55))
                        Text(avd == nil ? "No AVDs found" : "Emulator stopped")
                            .font(.caption)
                            .foregroundStyle(Color.white.opacity(0.7))
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipShape(shape)
            .overlay {
                shape.strokeBorder(Color.white.opacity(0.12), lineWidth: 0.75)
            }

            if let avd {
                HStack(spacing: 8) {
                    Text(avd.running ? AlasStatusFormat.avdModeLabel(avd.mode, locale: locale) : String(localized: LocalizedStringResource("stopped", locale: locale)))
                        .font(.caption)
                        .foregroundStyle(theme.secondaryText)
                    if let port = avd.effectivePort {
                        Text(verbatim: ":\(port)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(theme.secondaryText)
                    }
                    Spacer()
                    if avd.running, !isActiveCapture {
                        Button("Preview") {
                            Task { await model.startScreenPreviewIfNeeded(for: avd) }
                        }
                        .buttonStyle(.glass)
                        .controlSize(.mini)
                    } else if isActiveCapture {
                        Text("1 fps · read-only")
                            .font(.caption2)
                            .foregroundStyle(theme.tertiaryText)
                    }
                }
            }
        }
    }

    private var instanceSummaryModule: some View {
        let inst = boundInstance
        let snap = boundScheduler
        let runCount = snap?.current == nil ? 0 : 1
        let queueCount = snap?.pending.count ?? 0
        let waitCount = snap?.waiting.count ?? 0
        return VStack(alignment: .leading, spacing: 10) {
            if let inst {
                HStack {
                    AlasStatusBadge(
                        AlasStatusFormat.stateLabel(inst.state, locale: locale),
                        tone: AlasStatusFormat.stateTone(inst.state),
                        showDot: true
                    )
                    if let mod = inst.mod, !mod.isEmpty {
                        AlasInfoChip("Mod", mod)
                    }
                    if let pid = inst.pid {
                        AlasInfoChip("PID", "\(pid)")
                    }
                    Spacer()
                }

                Text(inst.runningFunc ?? (inst.alive ? String(localized: LocalizedStringResource("scheduler (booting)", locale: locale)) : "—"))
                    .font(.title3.weight(.semibold))
                    .lineLimit(1)

                AlasSegmentedMeterBar(
                    totalSlots: 10,
                    filledSegments: [
                        AlasMeterSegment(id: "run", value: runCount, color: .green),
                        AlasMeterSegment(id: "queue", value: queueCount, color: .blue),
                        AlasMeterSegment(id: "wait", value: waitCount, color: .purple.opacity(0.75)),
                    ],
                    height: 8
                )

                HStack(spacing: 8) {
                    AlasInfoChip("Running", "\(runCount)")
                    AlasInfoChip("Queued", "\(queueCount)")
                    AlasInfoChip("Waiting", "\(waitCount)")
                }
            } else {
                Text("Instance unavailable")
                    .font(.callout)
                    .foregroundStyle(theme.secondaryText)
            }
            Spacer(minLength: 0)
        }
    }

    private func contentTitle(_ kind: WorkspacePaneContentKind) -> String {
        switch kind {
        case .schedulerQueue: return String(localized: LocalizedStringResource("Queue & Control", locale: locale))
        case .liveLog: return String(localized: LocalizedStringResource("Live Logs", locale: locale))
        case .emulatorPreview: return String(localized: LocalizedStringResource("Emulator Preview", locale: locale))
        case .instanceSummary: return String(localized: LocalizedStringResource("Summary", locale: locale))
        }
    }

    private func contentSymbol(_ kind: WorkspacePaneContentKind) -> String {
        switch kind {
        case .schedulerQueue: return "list.bullet.rectangle"
        case .liveLog: return "terminal"
        case .emulatorPreview: return "play.rectangle"
        case .instanceSummary: return "gauge.with.dots.needle.33percent"
        }
    }
}
