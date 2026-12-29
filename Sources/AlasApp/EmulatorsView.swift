import SwiftUI
import AppKit
import AlasCore

struct EmulatorsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.locale) private var locale

    private var snapshot: FleetSnapshot? { model.fleetSnapshot }
    private var tier: ControlTier { snapshot?.tier ?? ControlTier(model.settings.emulatorControlTier) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                header
                tierBanner
                if let snapshot {
                    if snapshot.maaendPresent { maaendBanner }
                    fleetSummary(snapshot)
                    if snapshot.avds.isEmpty { emptyCard } else { avdGrid(snapshot.avds) }
                } else {
                    loadingCard
                }
                if let error = model.fleetActionError { errorBanner(error) }
                if let event = model.lastFleetEvent { lastEventCard(event) }
            }
            .padding(20)
            .frame(maxWidth: 1280, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .task {
            await model.refreshFleet()
            if model.selfHealActive != (tier == .selfheal) {
                await model.syncSelfHealWithTier()
            }
        }
        .onDisappear {
            model.stopScreenPreview()
        }
    }

    // MARK: Header

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Emulators")
                    .font(.largeTitle.weight(.semibold))
                Text("Android emulator fleet — read-only monitoring, manual control and gated self-heal")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            HStack(spacing: 8) {
                if let snapshot {
                    chip("Tier \(snapshot.tier.rawValue)")
                    chip(snapshot.maaendPresent ? "MaaEnd running" : "MaaEnd absent")
                }
                Button {
                    Task { await model.refreshFleet() }
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.glass)
                .help("Rescan emulator processes and adb state (read-only)")
            }
        }
    }

    private func chip(_ text: LocalizedStringKey) -> some View {
        Text(text)
            .font(.caption.weight(.medium))
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Color.primary.opacity(0.07), in: Capsule())
    }

    // MARK: Banners

    private var tierBanner: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: tierIcon)
                .foregroundStyle(
                    tier == .readonly
                        ? Color.secondary
                        : (tier == .selfheal ? Color.green : Color.accentColor)
                )
                .font(.title3)
            VStack(alignment: .leading, spacing: 2) {
                Text(tierTitle)
                    .font(.callout.weight(.medium))
                Text(tierDetail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if tier == .selfheal {
                Label(
                    model.selfHealActive ? "Self-heal poller active" : "Self-heal idle",
                    systemImage: "heart.text.square"
                )
                .font(.caption)
                .foregroundStyle(model.selfHealActive ? .green : .secondary)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 14))
    }

    private var tierIcon: String {
        switch tier {
        case .readonly: return "eye"
        case .manual: return "hand.raised"
        case .selfheal: return "heart.text.square"
        }
    }

    private var tierTitle: String {
        switch tier {
        case .readonly: return String(localized: LocalizedStringResource("Read-only tier — monitoring only", locale: locale))
        case .manual: return String(localized: LocalizedStringResource("Manual tier — start/stop permitted", locale: locale))
        case .selfheal: return String(localized: LocalizedStringResource("Self-heal tier — manual control + automatic revival", locale: locale))
        }
    }

    private var tierDetail: String {
        switch tier {
        case .readonly:
            return String(localized: LocalizedStringResource("Start, stop and mode switch are disabled. Change the tier in Settings → Emulators.",
                locale: locale
            ))
        case .manual:
            return String(localized: LocalizedStringResource("Manual start/stop is allowed; the MaaEnd mutex blocks starts while MaaEnd is running.",
                locale: locale
            ))
        case .selfheal:
            return String(localized: LocalizedStringResource("Crashed AVDs auto-revive after 300s minimum uptime; crash loops halt for manual start.",
                locale: locale
            ))
        }
    }

    private var maaendBanner: some View {
        Label(
            "MaaEnd is running — starts of non-exempt AVDs are blocked (maaend-mutex). Only Endfield is exempt.",
            systemImage: "exclamationmark.triangle.fill"
        )
        .font(.callout)
        .foregroundStyle(.orange)
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 14))
    }

    // MARK: Summary

    private func fleetSummary(_ snapshot: FleetSnapshot) -> some View {
        HStack(spacing: 10) {
            infoChip("AVDs", "\(snapshot.avds.count)")
            infoChip("Running", "\(snapshot.avds.filter(\.running).count)")
            infoChip(
                "Default",
                snapshot.defaultHeadless
                    ? String(localized: LocalizedStringResource("headless", locale: locale))
                    : String(localized: LocalizedStringResource("windowed", locale: locale))
            )
            infoChip(
                "Quick switch",
                snapshot.quickSwitch
                    ? String(localized: LocalizedStringResource("on", locale: locale))
                    : String(localized: LocalizedStringResource("off", locale: locale))
            )
            infoChip(
                "Self-heal",
                snapshot.tier == .selfheal
                    ? (model.selfHealActive
                        ? String(localized: LocalizedStringResource("active", locale: locale))
                        : String(localized: LocalizedStringResource("idle", locale: locale)))
                    : String(localized: LocalizedStringResource("off", locale: locale))
            )
            Spacer()
        }
    }

    private func infoChip(_ title: LocalizedStringKey, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).textCase(.uppercase)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.callout.weight(.medium))
                .monospacedDigit()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10))
    }

    // MARK: AVD cards

    private func avdGrid(_ avds: [AvdStatus]) -> some View {
        LazyVGrid(
            columns: [GridItem(.adaptive(minimum: 420), spacing: 14, alignment: .top)],
            alignment: .leading,
            spacing: 14
        ) {
            ForEach(avds) { avd in
                avdCard(avd)
            }
        }
    }

    private func avdCard(_ avd: AvdStatus) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Circle()
                    .fill(avd.running ? Color.green : Color.secondary.opacity(0.4))
                    .frame(width: 9, height: 9)
                Text(avd.name)
                    .font(.title3.weight(.semibold))
                    .lineLimit(1)
                Spacer()
                Text(avd.running ? "Running" : "Stopped")
                    .font(.caption.weight(.medium))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(
                        (avd.running ? Color.green : Color.secondary).opacity(0.14),
                        in: Capsule()
                    )
            }

            HStack(alignment: .top, spacing: 16) {
                statusField(
                    "Mode",
                    avd.running
                        ? avdModeText(avd.mode, locale: locale)
                        : "—"
                )
                statusField("Port", avd.effectivePort.map(String.init) ?? "—")
                statusField("PID", avd.pid.map(String.init) ?? "—")
                statusField("Serial", avd.serial ?? "—", truncate: true)
            }

            if let blocked = avd.blockedReason {
                Label(blockReasonText(blocked, locale: locale), systemImage: "lock.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 8) {
                Button {
                    Task { await model.startEmulator(avd: avd.name, headless: false) }
                } label: {
                    Label("Windowed", systemImage: "macwindow")
                }
                .buttonStyle(.glass)
                .disabled(!canStart(avd))
                .help("Launch \(avd.name) with a window")

                Button {
                    Task { await model.startEmulator(avd: avd.name, headless: true) }
                } label: {
                    Label("Headless", systemImage: "terminal")
                }
                .buttonStyle(.glass)
                .disabled(!canStart(avd))
                .help("Launch \(avd.name) with -no-window -feature GuestAngle")

                Button(role: .destructive) {
                    Task { await model.stopEmulator(avd: avd.name) }
                } label: {
                    Label("Stop", systemImage: "stop.fill")
                }
                .buttonStyle(.glass)
                .disabled(!canStop(avd))
                .help("Graceful stop via adb emu kill")

                if avd.running {
                    Button {
                        Task {
                            await model.switchEmulatorMode(avd: avd.name, to: avd.mode != .headless)
                        }
                    } label: {
                        Label(
                            avd.mode == .headless ? "To windowed" : "To headless",
                            systemImage: "arrow.left.arrow.right"
                        )
                    }
                    .buttonStyle(.glass)
                    .disabled(!canSwitch(avd))
                    .help(switchHelp(avd, locale: locale))
                }

                Button {
                    Task { await model.toggleScreenPreview(for: avd) }
                } label: {
                    Label {
                        Text(isPreviewing(avd)
                            ? String(localized: LocalizedStringResource("Hide Preview", locale: locale))
                            : String(localized: LocalizedStringResource("Preview", locale: locale)))
                    } icon: {
                        Image(systemName: "play.rectangle")
                    }
                }
                .buttonStyle(.glass)
                .disabled(!avd.running)
                .help(previewHelp(isPreviewing: isPreviewing(avd)))

                Spacer(minLength: 0)

                if model.fleetActionInFlight == avd.name {
                    ProgressView().controlSize(.small)
                }
            }

            if isPreviewing(avd) {
                previewPanel
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(.regular, in: .rect(cornerRadius: 18))
    }

    // MARK: Screen preview

    private static let previewTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    private func isPreviewing(_ avd: AvdStatus) -> Bool {
        model.screenCaptureState.avd == avd.name
    }

    private func previewHelp(isPreviewing: Bool) -> String {
        if isPreviewing {
            return String(localized: LocalizedStringResource("Hide live screen preview", locale: locale))
        }
        return String(localized: LocalizedStringResource("Show live screen preview (1 fps, read-only)", locale: locale))
    }

    private var previewPanel: some View {
        let state = model.screenCaptureState
        return VStack(alignment: .leading, spacing: 8) {
            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.black)
                if let frame = state.frame, let image = NSImage(data: frame) {
                    Image(nsImage: image)
                        .resizable()
                        .interpolation(.high)
                        .aspectRatio(contentMode: .fit)
                        .frame(maxWidth: .infinity, maxHeight: 220)
                        .accessibilityLabel(Text("Screenshot"))
                } else {
                    ProgressView()
                        .controlSize(.small)
                        .colorScheme(.dark)
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: 220)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))

            previewFooter(state)
        }
    }

    @ViewBuilder
    private func previewFooter(_ state: ScreenCaptureState) -> some View {
        HStack(spacing: 8) {
            if state.isStale, let error = state.error {
                Text("Stale")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.orange.opacity(0.15), in: Capsule())
                if let last = state.lastFrameAt {
                    Text(Self.lastFrameText(last, locale: locale))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Text(captureFailureText(error))
                    .font(.caption)
                    .foregroundStyle(.orange)
            } else if let error = state.error {
                Text(captureFailureText(error))
                    .font(.caption)
                    .foregroundStyle(.orange)
            } else if let last = state.lastFrameAt {
                Text(Self.updatedText(last, locale: locale))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if state.serial == nil {
                Text("Waiting for adb serial…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Text("Waiting for first frame…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            Text("1 fps · read-only")
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
    }

    private func captureFailureText(_ failure: ScreenCaptureFailure) -> String {
        switch failure {
        case .timedOut:
            return String(localized: LocalizedStringResource("Capture timed out", locale: locale))
        case .emptyImage:
            return String(localized: LocalizedStringResource("Capture returned no image", locale: locale))
        case .invalidImage:
            return String(localized: LocalizedStringResource("Capture returned an invalid image", locale: locale))
        case .launchFailed, .commandFailed:
            return String(localized: LocalizedStringResource("Capture failed", locale: locale))
        }
    }

    private static func updatedText(_ date: Date, locale: Locale) -> String {
        String(
            format: String(localized: LocalizedStringResource("Updated %@", locale: locale)),
            previewTimeFormatter.string(from: date)
        )
    }

    private static func lastFrameText(_ date: Date, locale: Locale) -> String {
        String(
            format: String(localized: LocalizedStringResource("Last frame %@", locale: locale)),
            previewTimeFormatter.string(from: date)
        )
    }

    private func statusField(_ title: LocalizedStringKey, _ value: String, truncate: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).textCase(.uppercase)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.callout.monospacedDigit())
                .lineLimit(1)
                .truncationMode(truncate ? .middle : .tail)
                .textSelection(.enabled)
        }
    }

    private func blockReasonText(_ code: String, locale: Locale) -> String {
        switch code {
        case StartBlockReason.readOnly:
            return String(localized: LocalizedStringResource("Blocked: read-only tier (switch to Manual or Self-heal in Settings)", locale: locale))
        case StartBlockReason.maaendMutex:
            return String(localized: LocalizedStringResource("Blocked: MaaEnd is running (maaend-mutex)", locale: locale))
        default:
            return String(localized: LocalizedStringResource("Blocked: \(code)", locale: locale))
        }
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

    private func canSwitch(_ avd: AvdStatus) -> Bool {
        let quick = snapshot?.quickSwitch ?? model.settings.emulatorQuickSwitch
        return tier.allowsManualControl
            && quick
            && avd.running
            && avd.mode != nil
            && avd.blockedReason == nil
            && model.fleetActionInFlight == nil
    }

    private func switchHelp(_ avd: AvdStatus, locale: Locale) -> String {
        let quick = snapshot?.quickSwitch ?? model.settings.emulatorQuickSwitch
        if !quick { return String(localized: LocalizedStringResource("Enable emulatorQuickSwitch in Settings → Emulators", locale: locale)) }
        if avd.blockedReason != nil { return String(localized: LocalizedStringResource("Blocked by tier/MaaEnd mutex", locale: locale)) }
        return String(localized: LocalizedStringResource("Stop and relaunch \(avd.name) in the other mode", locale: locale))
    }

    private func avdModeText(_ mode: EmulatorRunMode?, locale: Locale) -> String {
        switch mode {
        case .headless: return String(localized: LocalizedStringResource("headless", locale: locale))
        case .windowed: return String(localized: LocalizedStringResource("windowed", locale: locale))
        case .none: return String(localized: LocalizedStringResource("unknown", locale: locale))
        }
    }

    // MARK: Empty / loading / error

    private var emptyCard: some View {
        VStack(spacing: 8) {
            Image(systemName: "display.trianglebadge.exclamationmark")
                .font(.largeTitle)
                .foregroundStyle(.secondary)
            Text("No AVDs found")
                .font(.headline)
            Text("No emulator AVDs were discovered under ~/.android/avd.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(36)
        .glassEffect(.regular, in: .rect(cornerRadius: 18))
    }

    private var loadingCard: some View {
        HStack(spacing: 10) {
            ProgressView().controlSize(.small)
            Text("Scanning emulator processes…")
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(20)
        .glassEffect(.regular, in: .rect(cornerRadius: 18))
    }

    private func errorBanner(_ message: String) -> some View {
        Label(message, systemImage: "exclamationmark.triangle.fill")
            .font(.callout)
            .foregroundStyle(.red)
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.red.opacity(0.1), in: RoundedRectangle(cornerRadius: 12))
            .textSelection(.enabled)
    }

    private func lastEventCard(_ event: EmuEvent) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "bell.badge")
                .foregroundStyle(.secondary)
            Text("Last incident: \(event.avd) — \(event.incident.asStr)")
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 12))
    }
}
