import SwiftUI
import AppKit
import AlasCore

struct MenuBarView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    @Environment(\.locale) private var locale

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            Divider()
            engineSection
            Divider()
            emulatorSection
            Divider()
            schedulerSection
            if let error = model.lastActionError {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .lineLimit(3)
                    .textSelection(.enabled)
            }
            Divider()
            footer
        }
        .padding(14)
        .frame(width: 330)
        .task {
            await model.refreshFleet()
        }
    }

    // MARK: Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 9, height: 9)
                Text(statusTitle)
                    .font(.headline)
                Spacer()
                if model.phase.isBusy {
                    ProgressView().controlSize(.small)
                }
            }
            HStack(spacing: 8) {
                badge("OCR \(model.ocrBackendLabel)")
                badge("Port \(model.runtimeInfo?.port ?? model.settings.port)")
                if model.bridgeReachable {
                    badge("Live")
                } else if model.isBridgeRunning {
                    badge("No live stream")
                }
            }
            if let phaseText = phaseDetail {
                Text(phaseText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
    }

    private var statusColor: Color {
        if model.phase.isBusy { return .accentColor }
        if model.phase.isFailed { return .orange }
        if model.isMainLoopRunning { return .green }
        if model.isBridgeRunning && model.bridgeReachable { return .blue }
        return .secondary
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

    private func badge(_ text: LocalizedStringKey) -> some View {
        Text(text)
            .font(.caption2.weight(.medium))
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(Color.primary.opacity(0.07), in: Capsule())
    }

    // MARK: Engine

    private var engineSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !model.isBridgeRunning {
                Button {
                    Task { await model.startEngine() }
                } label: {
                    Label(model.phase.isFailed ? "Retry Engine Start" : "Start Engine", systemImage: "power")
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.glassProminent)
                .disabled(model.phase.isBusy)
            }
            if let health = model.health {
                Text("Upstream \(UIFormat.shaShort(health.upstreamSHA, length: 10)) · bridge \(health.version)")
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }

    // MARK: Scheduler

    private var schedulerSection: some View {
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
                .disabled(!model.canStartScheduler)
            }

            taskSummary
        }
    }

    private var taskSummary: some View {
        VStack(alignment: .leading, spacing: 5) {
            if let current = model.scheduler?.current {
                HStack(spacing: 6) {
                    Image(systemName: "play.circle.fill")
                        .foregroundStyle(.green)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Running: \(model.localizedTaskName(current.command))")
                            .font(.callout.weight(.medium))
                            .lineLimit(1)
                        if !current.nextRun.isEmpty {
                            Text(current.nextRun)
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer(minLength: 0)
                }
            } else {
                Text(model.isBridgeRunning ? "No task running" : "Engine stopped")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            let pending = model.scheduler?.pending ?? []
            if !pending.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Queued (\(pending.count))")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    ForEach(Array(pending.prefix(4).enumerated()), id: \.offset) { _, task in
                        HStack(spacing: 5) {
                            Circle().fill(Color.blue).frame(width: 5, height: 5)
                            Text(model.localizedTaskName(task.command))
                                .font(.caption)
                                .lineLimit(1)
                            Spacer(minLength: 0)
                            if !task.nextRun.isEmpty {
                                Text(task.nextRun)
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.tertiary)
                                    .lineLimit(1)
                            }
                        }
                    }
                    if pending.count > 4 {
                        Text("Show \(pending.count - 4) more")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
            }
            let waitingCount = model.scheduler?.waiting.count ?? 0
            if waitingCount > 0 {
                Text(waitingCount == 1 ? "Waiting: \(waitingCount) task" : "Waiting: \(waitingCount) tasks")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: Emulators

    private var emulatorSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label("Emulators", systemImage: "display")
                    .font(.caption.weight(.semibold))
                Spacer()
                if let snapshot = model.fleetSnapshot {
                    Text("\(snapshot.avds.filter(\.running).count)/\(snapshot.avds.count) running · \(snapshot.tier.rawValue)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            if let snapshot = model.fleetSnapshot {
                if snapshot.avds.isEmpty {
                    Text("No AVDs found")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(snapshot.avds) { avd in
                        HStack(spacing: 6) {
                            Circle()
                                .fill(avd.running ? Color.green : Color.secondary.opacity(0.4))
                                .frame(width: 6, height: 6)
                            Text(avd.name)
                                .font(.caption.weight(.medium))
                                .lineLimit(1)
                            Text(
                                avd.running
                                    ? avdModeText(avd.mode)
                                    : String(localized: LocalizedStringResource("stopped", locale: locale))
                            )
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            if avd.running, let port = avd.effectivePort {
                                Text(verbatim: ":\(port)")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 0)
                            if let blocked = avd.blockedReason, !avd.running {
                                Image(systemName: "lock.fill")
                                    .font(.caption2)
                                    .foregroundStyle(.orange)
                                    .help("Blocked: \(blocked)")
                            }
                        }
                    }
                }
                if snapshot.maaendPresent {
                    Label("MaaEnd running — non-exempt starts blocked", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                }
            } else {
                Text("Scanning emulator processes…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Button {
                model.selectedSection = .emulators
                AppDelegateBridge.showMainWindow()
            } label: {
                Label("Manage Emulators", systemImage: "slider.horizontal.3")
                    .font(.caption)
            }
            .buttonStyle(.glass)
            .controlSize(.small)
        }
    }

    // MARK: Footer

    private var footer: some View {
        VStack(spacing: 4) {
            Button {
                openMainWindow()
            } label: {
                Label("Open Main Window", systemImage: "macwindow")
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.plain)

            Button {
                model.presentPreferences()
                openSettings()
            } label: {
                HStack {
                    Label("Settings…", systemImage: "gearshape")
                    Spacer()
                    Text(verbatim: "⌘,")
                        .foregroundStyle(.secondary)
                }
            }
            .buttonStyle(.plain)

            Divider()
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

    private func openMainWindow() {
        openWindow(id: "main")
        AppDelegateBridge.showMainWindow()
    }

    private func avdModeText(_ mode: EmulatorRunMode?) -> String {
        switch mode {
        case .headless: return String(localized: LocalizedStringResource("headless", locale: locale))
        case .windowed: return String(localized: LocalizedStringResource("windowed", locale: locale))
        case .none: return String(localized: LocalizedStringResource("running", locale: locale))
        }
    }
}
