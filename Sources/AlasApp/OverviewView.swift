import SwiftUI
import AlasCore

struct OverviewView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.locale) private var locale

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                header
                if let error = model.bannerError {
                    errorBanner(error)
                }
                statusCard
                emulatorCard
                schedulerCard
                taskColumns
                if let error = model.lastActionError {
                    errorBanner(error)
                }
            }
            .padding(20)
            .frame(maxWidth: 1280, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .task {
            if model.isBridgeRunning {
                await model.refreshInstances()
                await model.refreshScheduler()
                await model.refreshHealth()
            }
            await model.refreshFleet()
        }
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Overview")
                    .font(.largeTitle.weight(.semibold))
                Text("Native control plane for AzurLaneAutoScript")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            enginePhaseBadge
        }
    }

    private var enginePhaseBadge: some View {
        HStack(spacing: 8) {
            if model.phase.isBusy {
                ProgressView().controlSize(.small)
            } else {
                Image(systemName: model.phase.isFailed ? "exclamationmark.triangle.fill" : "circle.fill")
                    .font(.system(size: 9))
                    .foregroundStyle(model.phase.isFailed ? Color.orange : (model.phase.isReady ? Color.green : Color.secondary))
            }
            Text(model.phase.message)
                .font(.callout.weight(.medium))
                .lineLimit(2)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .glassEffect(.regular, in: .capsule)
    }

    // MARK: Status card

    private var statusCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Instance Status", systemImage: "cpu")
                    .font(.headline)
                Spacer()
                liveBadge
            }
            if model.instances.isEmpty {
                if model.phase.isBusy {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(model.phase.message).foregroundStyle(.secondary)
                    }
                } else {
                    Text(model.isBridgeRunning ? "No instances found in \(model.paths.configDir.path)." : "Engine is not running.")
                        .foregroundStyle(.secondary)
                }
            } else {
                if model.instances.count > 1 {
                    Picker("Instance", selection: Binding(
                        get: { model.selectedInstance },
                        set: { model.selectInstance($0) }
                    )) {
                        ForEach(model.instances, id: \.name) { instance in
                            Text(instance.name).tag(instance.name)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 320)
                }
                if let instance = model.currentInstance {
                    HStack(alignment: .top, spacing: 24) {
                        statusField("Instance", instance.name)
                        statusField("State", stateLabel(instance.state, locale: locale), tint: stateColor(instance.state))
                        statusField(
                            "Alive",
                            instance.alive
                                ? String(localized: LocalizedStringResource("Yes", locale: locale))
                                : String(localized: LocalizedStringResource("No", locale: locale)),
                            tint: instance.alive ? .green : .secondary
                        )
                        statusField(
                            "Running Function",
                            instance.runningFunc ?? (instance.alive
                                ? String(localized: LocalizedStringResource("scheduler (booting)", locale: locale))
                                : "—")
                        )
                        statusField("PID", instance.pid.map(String.init) ?? "—")
                        if let mod = instance.mod, !mod.isEmpty {
                            statusField("Mod", mod)
                        }
                    }
                }
            }
            Divider()
            HStack(spacing: 16) {
                infoChip(
                    "Bridge",
                    model.isBridgeRunning
                        ? String(localized: LocalizedStringResource("running", locale: locale))
                        : String(localized: LocalizedStringResource("stopped", locale: locale))
                )
                infoChip("Port", "\(model.runtimeInfo?.port ?? model.settings.port)")
                infoChip("OCR", model.ocrBackendLabel)
                if let sha = model.health?.upstreamSHA, !sha.isEmpty {
                    infoChip("Upstream", String(sha.prefix(10)))
                }
                if let version = model.health?.version, !version.isEmpty {
                    infoChip("Bridge ver", version)
                }
                Spacer()
                if !model.phase.isBusy {
                    Button(model.isBridgeRunning ? "Restart Engine" : "Start Engine") {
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
                }
            }
            if model.settingsRequireRestart {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.arrow.triangle.2.circlepath")
                        .foregroundStyle(.orange)
                    Text("Settings changed (port / OCR backend / uv path). Restart the engine to apply them.")
                        .font(.callout)
                    Spacer()
                    Button("Restart Engine") {
                        Task { await model.restartEngine() }
                    }
                    .buttonStyle(.glass)
                    .controlSize(.small)
                    .disabled(model.phase.isBusy)
                }
                .padding(10)
                .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(.regular, in: .rect(cornerRadius: 18))
    }

    private var liveBadge: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(liveColor)
                .frame(width: 8, height: 8)
            Text(liveText)
                .font(.caption.weight(.medium))
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(liveColor.opacity(0.14), in: Capsule())
    }

    private var liveColor: Color {
        if !model.isBridgeRunning { return .secondary }
        if model.bridgeReachable { return .green }
        if case .reconnecting = model.connectionState { return .orange }
        return .yellow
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

    // MARK: Emulator quick card

    private var emulatorCard: some View {
        let snapshot = model.fleetSnapshot
        let tier = snapshot?.tier ?? ControlTier(model.settings.emulatorControlTier)
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Emulators", systemImage: "display")
                    .font(.headline)
                Spacer()
                if let snapshot {
                    Text("tier \(snapshot.tier.rawValue)")
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.accentColor.opacity(0.14), in: Capsule())
                    if snapshot.maaendPresent {
                        Text("MaaEnd running")
                            .font(.caption.weight(.medium))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Color.orange.opacity(0.14), in: Capsule())
                    }
                }
                Button("Open") {
                    model.selectedSection = .emulators
                }
                .buttonStyle(.glass)
                .controlSize(.small)
            }
            if let snapshot {
                if snapshot.avds.isEmpty {
                    Text("No AVDs found.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(snapshot.avds) { avd in
                        HStack(spacing: 10) {
                            Circle()
                                .fill(avd.running ? Color.green : Color.secondary.opacity(0.4))
                                .frame(width: 8, height: 8)
                            Text(avd.name)
                                .font(.callout.weight(.medium))
                            Text(
                                avd.running
                                    ? avdModeLabel(avd.mode, locale: locale)
                                    : String(localized: LocalizedStringResource("stopped", locale: locale))
                            )
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            if let port = avd.effectivePort {
                                Text(verbatim: ":\(port)")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            if let blocked = avd.blockedReason {
                                Image(systemName: "lock.fill")
                                    .foregroundStyle(.orange)
                                    .help("Blocked: \(blocked)")
                            }
                            Spacer()
                            if avd.running {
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
                                    .disabled(
                                        !tier.allowsManualControl
                                            || avd.blockedReason != nil
                                            || model.fleetActionInFlight != nil
                                    )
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
                                .disabled(
                                    !tier.allowsManualControl
                                        || avd.blockedReason != nil
                                        || model.fleetActionInFlight != nil
                                )
                            }
                        }
                    }
                }
                if let error = model.fleetActionError {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                }
            } else {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Scanning emulator processes…")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(.regular, in: .rect(cornerRadius: 18))
    }

    // MARK: Scheduler card

    private var schedulerCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Scheduler", systemImage: "clock.arrow.2.circlepath")
                    .font(.headline)
                Spacer()
                if model.isToolRunning, let funcName = model.runningFunction {
                    Text("Tool task running: \(funcName)")
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.accentColor.opacity(0.15), in: Capsule())
                }
            }
            HStack(spacing: 12) {
                Button {
                    Task { await model.startScheduler() }
                } label: {
                    Label("Start Scheduler", systemImage: "play.fill")
                }
                .buttonStyle(.glassProminent)
                .disabled(!model.canStartScheduler)
                .help(model.isToolRunning
                      ? "A tool task is running; stop it in Task Settings first."
                      : "Start the main ALAS scheduler loop")

                Button {
                    Task { await model.stopScheduler() }
                } label: {
                    Label("Stop Scheduler", systemImage: "stop.fill")
                }
                .buttonStyle(.glass)
                .disabled(!model.canStopScheduler)

                if model.schedulerActionBusy {
                    ProgressView().controlSize(.small)
                    Text("Working…").font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                if let pid = model.scheduler?.pid ?? model.currentInstance?.pid {
                    Text("pid \(pid)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            if let snapshot = model.scheduler, !snapshot.alive, snapshot.state == 3 {
                Text("The scheduler exited with an error state. Check the Log Terminal for details.")
                    .font(.callout)
                    .foregroundStyle(.orange)
            }
            if let error = model.schedulerError {
                Text("Scheduler refresh failed: \(error)")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            }
            if let error = model.lastActionError {
                Text(error)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(.regular, in: .rect(cornerRadius: 18))
    }

    // MARK: Task columns

    private var taskColumns: some View {
        HStack(alignment: .top, spacing: 14) {
            taskColumn(
                title: "Running",
                systemImage: "play.circle.fill",
                tint: .green,
                tasks: model.scheduler?.current.map { [$0] } ?? [],
                emptyText: "Nothing running"
            )
            taskColumn(
                title: "Queued",
                systemImage: "list.bullet.rectangle",
                tint: .blue,
                tasks: model.scheduler?.pending ?? [],
                emptyText: "Queue is empty"
            )
            taskColumn(
                title: "Waiting",
                systemImage: "hourglass",
                tint: .purple,
                tasks: model.scheduler?.waiting ?? [],
                emptyText: "No waiting tasks"
            )
        }
        .frame(height: 370)
    }

    private func taskColumn(
        title: LocalizedStringKey,
        systemImage: String,
        tint: Color,
        tasks: [SchedulerTask],
        emptyText: LocalizedStringKey
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: systemImage)
                    .foregroundStyle(tint)
                Text(title)
                    .font(.headline)
                Spacer()
                Text(verbatim: "\(tasks.count)")
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(tint.opacity(0.16), in: Capsule())
            }
            if tasks.isEmpty {
                Text(emptyText)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 8)
                Spacer(minLength: 0)
            } else {
                TaskLane(tasks: tasks, tint: tint) { model.localizedTaskName($0) }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .glassEffect(.regular, in: .rect(cornerRadius: 16))
    }

    // MARK: Helpers

    private func statusField(_ title: LocalizedStringKey, _ value: String, tint: Color = .primary) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.callout.weight(.medium))
                .foregroundStyle(tint)
                .lineLimit(1)
                .textSelection(.enabled)
        }
    }

    private func infoChip(_ title: LocalizedStringKey, _ value: String) -> some View {
        HStack(spacing: 5) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.caption.monospacedDigit().weight(.medium))
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(Color.primary.opacity(0.06), in: Capsule())
    }

    private func errorBanner(_ message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Text(message)
                .font(.callout)
                .textSelection(.enabled)
            Spacer()
        }
        .padding(12)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
    }

    private func stateLabel(_ state: Int, locale: Locale) -> String {
        switch state {
        case 1: return String(localized: LocalizedStringResource("RUNNING", locale: locale))
        case 2: return String(localized: LocalizedStringResource("IDLE", locale: locale))
        case 3: return String(localized: LocalizedStringResource("ERROR", locale: locale))
        case 4: return String(localized: LocalizedStringResource("UPDATE", locale: locale))
        default: return String(localized: LocalizedStringResource("STATE \(state)", locale: locale))
        }
    }

    private func avdModeLabel(_ mode: EmulatorRunMode?, locale: Locale) -> String {
        switch mode {
        case .headless: return String(localized: LocalizedStringResource("headless", locale: locale))
        case .windowed: return String(localized: LocalizedStringResource("windowed", locale: locale))
        case .none: return String(localized: LocalizedStringResource("running", locale: locale))
        }
    }

    private func stateColor(_ state: Int) -> Color {
        switch state {
        case 1: return .green
        case 2: return .secondary
        case 3: return .red
        case 4: return .blue
        default: return .primary
        }
    }
}

private struct TaskLane: View {
    let tasks: [SchedulerTask]
    let tint: Color
    let displayName: (String) -> String

    @State private var rowMinY: [String: CGFloat] = [:]
    @State private var scroll = TaskLaneScrollMetrics()

    private static let contentSpace = "task-lane-content"
    private static let bottomAnchor = "task-lane-bottom"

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
            VStack(alignment: .leading, spacing: 10) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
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

    private func taskRow(_ task: SchedulerTask, tint: Color, displayName: (String) -> String) -> some View {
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
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
            if !task.nextRun.isEmpty {
                Text(task.nextRun)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 9))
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
