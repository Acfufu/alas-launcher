import SwiftUI
import AlasCore

struct OverviewView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.alasTheme) private var theme
    @Environment(\.locale) private var locale
    @State private var emulatorsExpanded = true
    @State private var emulatorGridWidth: CGFloat = 0

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: AlasSpacing.inset) {
                if let error = model.bannerError {
                    AlasAlertBanner(symbol: "exclamationmark.triangle.fill", tone: .warning, message: error)
                }
                if let error = model.lastActionError {
                    AlasAlertBanner(symbol: "exclamationmark.octagon.fill", tone: .destructive, message: error)
                }
                if model.settingsRequireRestart {
                    AlasAlertBanner(
                        symbol: "exclamationmark.arrow.triangle.2.circlepath",
                        tone: .warning,
                        message: String(localized: LocalizedStringResource(
                            "Settings changed (port / OCR backend / uv path). Restart the engine to apply them.",
                            locale: locale
                        ))
                    ) {
                        Button("Restart Engine") {
                            Task { await model.restartEngine() }
                        }
                        .buttonStyle(.glass)
                        .controlSize(.small)
                        .disabled(model.phase.isBusy)
                    }
                }
                if let snapshot = model.scheduler, !snapshot.alive, snapshot.state == 3 {
                    AlasAlertBanner(
                        symbol: "exclamationmark.triangle.fill",
                        tone: .warning,
                        message: String(localized: LocalizedStringResource(
                            "The scheduler exited with an error state. Check the Log Terminal for details.",
                            locale: locale
                        ))
                    ) {
                        Button("Log Terminal") {
                            model.selectedSection = .logs
                        }
                        .buttonStyle(.glass)
                        .controlSize(.small)
                    }
                }
                if let error = model.schedulerError {
                    AlasAlertBanner(
                        symbol: "exclamationmark.triangle.fill",
                        tone: .destructive,
                        message: String(localized: LocalizedStringResource("Scheduler refresh failed: \(error)", locale: locale))
                    )
                }

                bentoKPIGrid
                emulatorsCard
                taskBoardSection
            }
            .padding(AlasSpacing.section)
            .frame(maxWidth: 1320, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .scrollEdgeEffectStyle(.soft, for: .top)
        .task {
            if model.isBridgeRunning {
                await model.refreshInstances()
                await model.refreshScheduler()
                await model.refreshHealth()
            }
            await model.refreshFleet()
        }
    }

    // MARK: 3-Card Adaptive Bento KPI Grid

    private var bentoKPIGrid: some View {
        LazyVGrid(
            columns: [GridItem(.adaptive(minimum: 220), spacing: AlasSpacing.related, alignment: .top)],
            alignment: .leading,
            spacing: AlasSpacing.related
        ) {
            engineKPICard
            schedulerKPICard
            queuePulseKPICard
        }
    }

    private var engineKPICard: some View {
        let port = model.runtimeInfo?.port ?? model.settings.port
        let shaShort = model.health?.upstreamSHA.map { String($0.prefix(8)) } ?? "—"
        return AlasKPICard(
            icon: "cpu",
            iconTone: liveTone,
            title: "Engine & Bridge",
            value: liveHeadline,
            valueTone: liveTone,
            subtitle: "OCR \(model.ocrBackendLabel) · :\(port) · \(shaShort)",
            accessory: {
                AlasStatusBadge(liveText, tone: liveTone, showDot: true)
            },
            footer: {
                if model.phase.isBusy {
                    HStack(spacing: 6) {
                        if let ver = model.health?.version, !ver.isEmpty {
                            AlasInfoChip("Ver", ver)
                        }
                        Spacer(minLength: 4)
                        ProgressView().controlSize(.small)
                    }
                } else {
                    let actionButton = Button(model.isBridgeRunning ? "Restart Engine" : "Start Engine") {
                        Task {
                            if model.isBridgeRunning {
                                await model.restartEngine()
                            } else {
                                await model.startEngine()
                            }
                        }
                    }
                    .buttonStyle(.glass)
                    .controlSize(.small)

                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 6) {
                            if let ver = model.health?.version, !ver.isEmpty {
                                AlasInfoChip("Ver", ver)
                            }
                            Spacer(minLength: 4)
                            actionButton
                        }
                        HStack(spacing: 6) {
                            Spacer(minLength: 0)
                            actionButton
                        }
                    }
                }
            }
        )
    }

    private var schedulerKPICard: some View {
        let instance = model.currentInstance
        let stateValue: String = {
            if model.isToolRunning {
                return model.runningFunction ?? String(localized: LocalizedStringResource("Tool", locale: locale))
            }
            if let current = model.scheduler?.current {
                return model.localizedTaskName(current.command)
            }
            if let instance {
                return AlasStatusFormat.stateLabel(instance.state, locale: locale)
            }
            return String(localized: LocalizedStringResource("Offline", locale: locale))
        }()
        let tone: AlasSemanticTone = {
            if model.isToolRunning { return .info }
            if let instance { return AlasStatusFormat.stateTone(instance.state) }
            return .neutral
        }()
        let pidText = (model.scheduler?.pid ?? instance?.pid).map { "PID \($0)" } ?? "—"
        let modText = (instance?.mod).flatMap { $0.isEmpty ? nil : $0 } ?? "alas"
        let sub = "\(model.selectedInstance) · \(modText) · \(pidText)"

        return AlasKPICard(
            icon: "clock.arrow.2.circlepath",
            iconTone: tone,
            title: "Scheduler",
            value: stateValue,
            valueTone: tone,
            subtitle: sub,
            accessory: {
                if model.schedulerActionBusy {
                    ProgressView().controlSize(.small)
                } else if model.isToolRunning {
                    AlasStatusBadge(
                        String(localized: LocalizedStringResource("Tool", locale: locale)),
                        tone: .info,
                        symbol: "wrench.and.screwdriver"
                    )
                } else if let instance {
                    AlasStatusBadge(
                        instance.alive
                            ? String(localized: LocalizedStringResource("Alive", locale: locale))
                            : String(localized: LocalizedStringResource("Idle", locale: locale)),
                        tone: instance.alive ? .success : .neutral,
                        showDot: true
                    )
                }
            },
            footer: {
                AlasGlassControlGroup(spacing: 6) {
                    Button {
                        Task { await model.startScheduler() }
                    } label: {
                        Label("Start", systemImage: "play.fill")
                    }
                    .buttonStyle(.glassProminent)
                    .controlSize(.small)
                    .disabled(!model.canStartScheduler)
                    .help(model.isToolRunning
                          ? "A tool task is running; stop it in Task Settings first."
                          : "Start the main ALAS scheduler loop")

                    Button {
                        Task { await model.stopScheduler() }
                    } label: {
                        Label("Stop", systemImage: "stop.fill")
                    }
                    .buttonStyle(.glass)
                    .controlSize(.small)
                    .disabled(!model.canStopScheduler)

                    Spacer(minLength: 0)
                }
            }
        )
    }

    private var queuePulseKPICard: some View {
        let runningCount = model.scheduler?.current == nil ? 0 : 1
        let queuedCount = model.scheduler?.pending.count ?? 0
        let waitingCount = model.scheduler?.waiting.count ?? 0
        let totalCount = runningCount + queuedCount + waitingCount
        let nextTask = model.scheduler?.pending.first ?? model.scheduler?.waiting.first
        let subtitle: String = {
            if let nextTask {
                let name = model.localizedTaskName(nextTask.command)
                return nextTask.nextRun.isEmpty ? name : "\(name) · \(nextTask.nextRun)"
            }
            return String(localized: LocalizedStringResource("Queue is empty", locale: locale))
        }()

        return AlasKPICard(
            icon: "list.bullet.rectangle",
            iconTone: runningCount > 0 ? .success : .info,
            title: "Task Queue",
            value: "\(runningCount) / \(queuedCount) / \(waitingCount)",
            valueTone: runningCount > 0 ? .success : .neutral,
            subtitle: subtitle,
            accessory: {
                AlasInfoChip("Total", "\(totalCount)")
            },
            footer: {
                AlasSegmentedMeterBar(
                    totalSlots: 12,
                    filledSegments: [
                        AlasMeterSegment(id: "run", value: runningCount, color: .green),
                        AlasMeterSegment(id: "queue", value: queuedCount, color: .blue),
                        AlasMeterSegment(id: "wait", value: waitingCount, color: .purple.opacity(0.75)),
                    ],
                    height: 8
                )
            }
        )
    }

    // MARK: Unified Adaptive Emulators Card

    private var emulatorsCard: some View {
        let snapshot = model.fleetSnapshot
        let total = snapshot?.avds.count ?? 0
        let running = snapshot?.avds.filter(\.running).count ?? 0
        let tier = snapshot?.tier ?? ControlTier(model.settings.emulatorControlTier)
        let headline = snapshot == nil ? "—" : "\(running) / \(total)"
        let tone: AlasSemanticTone = {
            if snapshot?.maaendPresent == true { return .warning }
            if running > 0 { return .success }
            return .neutral
        }()
        let tierTone: AlasSemanticTone = tier == .selfheal ? .success : (tier == .manual ? .accent : .neutral)
        let collapsedSummary: String? = {
            guard !emulatorsExpanded, snapshot?.maaendPresent != true,
                  let firstRunning = snapshot?.avds.first(where: \.running) else {
                return nil
            }
            let portStr = firstRunning.effectivePort.map { ":\($0)" } ?? ""
            return "\(firstRunning.name) · \(AlasStatusFormat.avdModeLabel(firstRunning.mode, locale: locale))\(portStr)"
        }()

        let meterBar = AlasSegmentedMeterBar(
            totalSlots: max(4, min(12, total == 0 ? 6 : total * 2)),
            filledSegments: [
                AlasMeterSegment(id: "online", value: running, color: .green),
            ],
            height: 7
        )

        let titleToggle = Button {
            if theme.reduceMotion {
                emulatorsExpanded.toggle()
            } else {
                withAnimation(.snappy(duration: 0.2)) {
                    emulatorsExpanded.toggle()
                }
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: emulatorsExpanded ? "chevron.down" : "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(theme.secondaryText)
                Image(systemName: "display")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(theme.semanticText(tone))
                Text("Emulators")
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
            }
        }
        .buttonStyle(.plain)

        let headlineText = Text(verbatim: headline)
            .font(.system(size: 16, weight: .semibold, design: .rounded))
            .monospacedDigit()
            .foregroundStyle(tone == .neutral ? .primary : theme.semanticText(tone))
            .lineLimit(1)

        let manageButton = Button("Manage") {
            model.selectedSection = .emulators
        }
        .buttonStyle(.glass)
        .controlSize(.small)

        let tierBadge = AlasStatusBadge(tier.rawValue, tone: tierTone)

        return AlasOpticalCard(cornerRadius: AlasRadius.card, padding: 14) {
            VStack(alignment: .leading, spacing: 10) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) {
                        titleToggle
                        headlineText
                        if let collapsedSummary {
                            Text(collapsedSummary)
                                .font(.caption)
                                .foregroundStyle(theme.secondaryText)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        meterBar
                            .frame(width: 96)
                        Spacer(minLength: 8)
                        if snapshot?.maaendPresent == true {
                            AlasStatusBadge(
                                String(localized: LocalizedStringResource("MaaEnd running", locale: locale)),
                                tone: .warning,
                                symbol: "exclamationmark.triangle.fill"
                            )
                        }
                        tierBadge
                        manageButton
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 8) {
                            titleToggle
                            headlineText
                            Spacer(minLength: 4)
                            manageButton
                        }
                        HStack(spacing: 8) {
                            meterBar
                                .frame(minWidth: 64, maxWidth: 140)
                            if let collapsedSummary {
                                Text(collapsedSummary)
                                    .font(.caption)
                                    .foregroundStyle(theme.secondaryText)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            Spacer(minLength: 4)
                            if snapshot?.maaendPresent == true {
                                AlasStatusBadge(
                                    String(localized: LocalizedStringResource("MaaEnd running", locale: locale)),
                                    tone: .warning,
                                    symbol: "exclamationmark.triangle.fill"
                                )
                            }
                            tierBadge
                        }
                    }
                }

                if emulatorsExpanded {
                    AlasSoftSeparator()
                    if let snapshot {
                        if snapshot.avds.isEmpty {
                            Text("No AVDs found.")
                                .font(.callout)
                                .foregroundStyle(theme.secondaryText)
                        } else {
                            let spacing: CGFloat = 10
                            let columnCount = DesignMath.adaptiveColumnCount(
                                itemCount: snapshot.avds.count,
                                availableWidth: Double(emulatorGridWidth),
                                minimumItemWidth: 260,
                                spacing: Double(spacing)
                            )
                            LazyVGrid(
                                columns: Array(
                                    repeating: GridItem(.flexible(minimum: 0), spacing: spacing, alignment: .top),
                                    count: columnCount
                                ),
                                alignment: .leading,
                                spacing: spacing
                            ) {
                                ForEach(snapshot.avds) { avd in
                                    emulatorTile(avd, snapshot: snapshot, tier: tier)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .onGeometryChange(for: CGFloat.self) { geometry in
                                geometry.size.width
                            } action: { newWidth in
                                emulatorGridWidth = newWidth
                            }
                        }
                        if let error = model.fleetActionError {
                            Text(error)
                                .font(.caption)
                                .foregroundStyle(theme.semanticText(.destructive))
                                .textSelection(.enabled)
                        }
                    } else {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("Scanning emulator processes…")
                                .font(.callout)
                                .foregroundStyle(theme.secondaryText)
                        }
                    }
                }
            }
        }
    }

    private func emulatorTile(_ avd: AvdStatus, snapshot: FleetSnapshot, tier: ControlTier) -> some View {
        let statusDot = Circle()
            .fill(avd.running ? theme.semanticDot(.success) : theme.semanticDot(.neutral))
            .frame(width: 7.5, height: 7.5)

        let infoRow = HStack(spacing: 6) {
            Text(avd.name)
                .font(.callout.weight(.medium))
                .lineLimit(1)
                .truncationMode(.middle)
            Text(
                avd.running
                    ? AlasStatusFormat.avdModeLabel(avd.mode, locale: locale)
                    : String(localized: LocalizedStringResource("stopped", locale: locale))
            )
            .font(.caption)
            .foregroundStyle(theme.secondaryText)
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            if let port = avd.effectivePort {
                Text(verbatim: ":\(port)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(theme.secondaryText)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            if avd.running && avd.ownership == .external {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(theme.semanticText(.warning))
                    .help(String(localized: LocalizedStringResource(
                        "Started outside Alas — quitting its launcher may stop this emulator",
                        locale: locale
                    )))
            }
            if let blocked = avd.blockedReason {
                Image(systemName: "lock.fill")
                    .font(.caption)
                    .foregroundStyle(theme.semanticText(.warning))
                    .help("Blocked: \(blocked)")
            }
        }

        let controls = HStack(spacing: 6) {
            if model.fleetActionInFlight == avd.name {
                ProgressView().controlSize(.mini)
            }
            AlasGlassControlGroup(spacing: 6) {
                if avd.running {
                    if avd.ownership == .external {
                        Button {
                            Task { await model.restartEmulator(avd: avd.name) }
                        } label: {
                            Image(systemName: "arrow.triangle.2.circlepath")
                        }
                        .buttonStyle(.glass)
                        .controlSize(.small)
                        .disabled(!tier.allowsManualControl || avd.blockedReason != nil || model.fleetActionInFlight != nil)
                        .help(String(localized: LocalizedStringResource(
                            "Stop and relaunch \(avd.name) under Alas ownership",
                            locale: locale
                        )))
                    }
                    if snapshot.quickSwitch {
                        Button {
                            Task {
                                await model.switchEmulatorMode(avd: avd.name, to: avd.mode != .headless)
                            }
                        } label: {
                            Image(systemName: "arrow.left.arrow.right")
                        }
                        .buttonStyle(.glass)
                        .controlSize(.small)
                        .disabled(!tier.allowsManualControl || avd.blockedReason != nil || model.fleetActionInFlight != nil)
                        .help("Switch mode")
                    }
                    Button("Stop") {
                        Task { await model.stopEmulator(avd: avd.name) }
                    }
                    .buttonStyle(.glass)
                    .controlSize(.small)
                    .disabled(!tier.allowsManualControl || model.fleetActionInFlight != nil)
                } else {
                    Button(model.settings.emulatorDefaultHeadless ? "Start headless" : "Start") {
                        Task {
                            await model.startEmulator(
                                avd: avd.name,
                                headless: model.settings.emulatorDefaultHeadless
                            )
                        }
                    }
                    .buttonStyle(.glass)
                    .controlSize(.small)
                    .disabled(!tier.allowsManualControl || avd.blockedReason != nil || model.fleetActionInFlight != nil)
                }
            }
        }

        return AlasNestedSurface(outerRadius: AlasRadius.card, inset: 5, padding: 9) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    statusDot
                    infoRow
                    Spacer(minLength: 6)
                    controls
                }

                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 6) {
                        statusDot
                        infoRow
                        Spacer(minLength: 0)
                    }
                    HStack(spacing: 6) {
                        Spacer(minLength: 0)
                        controls
                    }
                }
            }
        }
    }

    // MARK: Adaptive 3-Column Task Board

    private var taskBoardSection: some View {
        LazyVGrid(
            columns: [GridItem(.adaptive(minimum: 270), spacing: AlasSpacing.related, alignment: .top)],
            alignment: .leading,
            spacing: AlasSpacing.related
        ) {
            taskColumn(
                title: "Running",
                systemImage: "play.circle.fill",
                tone: .success,
                tint: .green,
                tasks: model.scheduler?.current.map { [$0] } ?? [],
                emptyText: "Nothing running"
            )
            taskColumn(
                title: "Queued",
                systemImage: "list.bullet.rectangle",
                tone: .info,
                tint: .blue,
                tasks: model.scheduler?.pending ?? [],
                emptyText: "Queue is empty"
            )
            taskColumn(
                title: "Waiting",
                systemImage: "hourglass",
                tone: .accent,
                tint: .purple,
                tasks: model.scheduler?.waiting ?? [],
                emptyText: "No waiting tasks"
            )
        }
    }

    private func taskColumn(
        title: LocalizedStringKey,
        systemImage: String,
        tone: AlasSemanticTone,
        tint: Color,
        tasks: [SchedulerTask],
        emptyText: LocalizedStringKey
    ) -> some View {
        AlasOpticalCard(cornerRadius: AlasRadius.card, padding: 14) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) {
                    Image(systemName: systemImage)
                        .foregroundStyle(tint)
                    Text(title)
                        .font(.headline)
                    Spacer()
                    Text(verbatim: "\(tasks.count)")
                        .font(.caption.monospacedDigit().weight(.semibold))
                        .foregroundStyle(theme.semanticText(tone))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2.5)
                        .background(tint.opacity(theme.isDark ? 0.22 : 0.14), in: Capsule())
                }
                AlasSoftSeparator()
                if tasks.isEmpty {
                    Text(emptyText)
                        .font(.callout)
                        .foregroundStyle(theme.secondaryText)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 12)
                    Spacer(minLength: 0)
                } else {
                    TaskLane(tasks: tasks, tint: tint) { model.localizedTaskName($0) }
                }
            }
            .frame(minHeight: 300, maxHeight: 420, alignment: .topLeading)
        }
    }

    // MARK: Live helpers

    private var liveTone: AlasSemanticTone {
        if model.phase.isFailed { return .warning }
        if !model.isBridgeRunning { return .neutral }
        if model.bridgeReachable { return .success }
        if case .reconnecting = model.connectionState { return .warning }
        return .info
    }

    private var liveHeadline: String {
        if model.phase.isBusy {
            return String(localized: LocalizedStringResource("Starting…", locale: locale))
        }
        if model.phase.isFailed {
            return String(localized: LocalizedStringResource("Error", locale: locale))
        }
        return liveText
    }

    private var liveText: String {
        if !model.isBridgeRunning { return String(localized: LocalizedStringResource("Offline", locale: locale)) }
        switch model.connectionState {
        case .connected: return String(localized: LocalizedStringResource("Live", locale: locale))
        case .connecting: return String(localized: LocalizedStringResource("Connecting…", locale: locale))
        case .reconnecting(let attempt, _):
            return String(localized: LocalizedStringResource("Reconnecting (\(attempt))", locale: locale))
        case .offline: return String(localized: LocalizedStringResource("Offline", locale: locale))
        }
    }
}

private struct TaskLane: View {
    @Environment(\.alasTheme) private var theme
    let tasks: [SchedulerTask]
    let tint: Color
    let displayName: (String) -> String

    @State private var rowMinY: [String: CGFloat] = [:]
    @State private var scroll = TaskLaneScrollMetrics()

    private nonisolated static let contentSpace = "task-lane-content"
    private nonisolated static let bottomAnchor = "task-lane-bottom"

    private struct Row: Identifiable {
        let id: String
        let task: SchedulerTask
    }

    private static func makeRows(_ tasks: [SchedulerTask]) -> [Row] {
        var seen: [String: Int] = [:]
        return tasks.map { task in
            let occurrence = seen[task.command, default: 0]
            seen[task.command] = occurrence + 1
            let id = occurrence == 0 ? task.command : "\(task.command)#\(occurrence)"
            return Row(id: id, task: task)
        }
    }

    var body: some View {
        let rows = Self.makeRows(tasks)
        ScrollViewReader { proxy in
            VStack(alignment: .leading, spacing: 8) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 7) {
                        ForEach(rows) { row in
                            taskRow(row.task, tint: tint, displayName: displayName)
                                .onGeometryChange(for: CGFloat.self) { geometry in
                                    geometry.frame(in: .named(Self.contentSpace)).minY
                                } action: { rowMinY[row.id] = $0 }
                        }
                        Color.clear
                            .frame(height: 1)
                            .id(Self.bottomAnchor)
                    }
                }
                .coordinateSpace(name: Self.contentSpace)
                .scrollBounceBehavior(.basedOnSize)
                .onScrollGeometryChange(for: TaskLaneScrollMetrics.self) { geometry in
                    TaskLaneScrollMetrics(
                        offset: geometry.contentOffset.y,
                        viewport: geometry.containerSize.height,
                        content: geometry.contentSize.height
                    )
                } action: { _, metrics in
                    scroll = metrics
                }
                moreButton(proxy)
            }
        }
        .onChange(of: tasks) { _, newTasks in
            let ids = Set(Self.makeRows(newTasks).map(\.id))
            rowMinY = rowMinY.filter { ids.contains($0.key) }
        }
    }

    private var hiddenBelow: Int {
        let bottom = scroll.offset + scroll.viewport
        guard scroll.viewport > 0, scroll.content > scroll.viewport + 1 else { return 0 }
        return rowMinY.values.filter { $0 > bottom + 0.5 }.count
    }

    private func taskRow(_ task: SchedulerTask, tint: Color, displayName: @escaping (String) -> String) -> some View {
        AlasNestedSurface(outerRadius: AlasRadius.card, inset: 5, padding: 8) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(tint)
                        .frame(width: 6, height: 6)
                    Text(displayName(task.command))
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text(task.command)
                        .font(.caption2)
                        .foregroundStyle(theme.tertiaryText)
                        .lineLimit(1)
                }
                if !task.nextRun.isEmpty {
                    Text(task.nextRun)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(theme.secondaryText)
                        .lineLimit(1)
                }
            }
        }
    }

    private func moreButton(_ proxy: ScrollViewProxy) -> some View {
        let hidden = hiddenBelow
        return Button {
            proxy.scrollTo(Self.bottomAnchor, anchor: .bottom)
        } label: {
            Text("Show \(hidden) more")
                .font(.caption.weight(.medium))
                .foregroundStyle(tint)
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.plain)
        .opacity(hidden > 0 ? 1 : 0)
        .disabled(hidden == 0)
        .accessibilityHidden(hidden == 0)
    }
}

private struct TaskLaneScrollMetrics: Equatable {
    var offset: CGFloat = 0
    var viewport: CGFloat = 0
    var content: CGFloat = 0
}
