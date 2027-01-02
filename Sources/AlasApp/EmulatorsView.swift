import SwiftUI
import AppKit
import AlasCore

struct EmulatorsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.alasTheme) private var theme
    @Environment(\.locale) private var locale

    private var snapshot: FleetSnapshot? { model.fleetSnapshot }
    private var tier: ControlTier { snapshot?.tier ?? ControlTier(model.settings.emulatorControlTier) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: AlasSpacing.inset) {
                tierBanner
                if let snapshot {
                    if snapshot.maaendPresent { maaendBanner }
                    fleetSummary(snapshot)
                    if snapshot.avds.isEmpty { emptyCard } else { avdGrid(snapshot.avds) }
                } else {
                    loadingCard
                }
                if let error = model.fleetActionError {
                    AlasAlertBanner(symbol: "exclamationmark.triangle.fill", tone: .destructive, message: error)
                }
                if let event = model.lastFleetEvent { lastEventCard(event) }
            }
            .padding(AlasSpacing.section)
            .frame(maxWidth: 1320, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .scrollEdgeEffectStyle(.soft, for: .top)
        .task {
            await model.refreshFleet()
            if model.selfHealActive != (tier == .selfheal) {
                await model.syncSelfHealWithTier()
            }
        }
        .onDisappear {
            if !model.workspaceSplitMode.isSplit {
                model.stopScreenPreview()
            }
        }
    }

    // MARK: Banners

    private var tierBanner: some View {
        AlasOpticalCard(cornerRadius: AlasRadius.card, padding: 14) {
            HStack(alignment: .center, spacing: 12) {
                Image(systemName: tierIcon)
                    .foregroundStyle(
                        tier == .readonly
                            ? theme.secondaryText
                            : (tier == .selfheal ? theme.semanticText(.success) : Color.accentColor)
                    )
                    .font(.title3)
                VStack(alignment: .leading, spacing: 2) {
                    Text(tierTitle)
                        .font(.callout.weight(.semibold))
                    Text(tierDetail)
                        .font(.caption)
                        .foregroundStyle(theme.secondaryText)
                }
                Spacer(minLength: 8)
                HStack(spacing: 6) {
                    if let snapshot {
                        AlasStatusBadge(
                            snapshot.maaendPresent
                                ? String(localized: LocalizedStringResource("MaaEnd running", locale: locale))
                                : String(localized: LocalizedStringResource("MaaEnd absent", locale: locale)),
                            tone: snapshot.maaendPresent ? .warning : .neutral,
                            showDot: true
                        )
                    }
                    if tier == .selfheal {
                        AlasStatusBadge(
                            model.selfHealActive
                                ? String(localized: LocalizedStringResource("Self-heal poller active", locale: locale))
                                : String(localized: LocalizedStringResource("Self-heal idle", locale: locale)),
                            tone: model.selfHealActive ? .success : .neutral,
                            symbol: "heart.text.square"
                        )
                    }
                }
            }
        }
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
            return String(localized: LocalizedStringResource(
                "Start, stop and mode switch are disabled. Change the tier in Settings → Emulators.",
                locale: locale
            ))
        case .manual:
            return String(localized: LocalizedStringResource(
                "Manual start/stop is allowed; the MaaEnd mutex blocks starts while MaaEnd is running.",
                locale: locale
            ))
        case .selfheal:
            return String(localized: LocalizedStringResource(
                "Crashed AVDs auto-revive after 300s minimum uptime; crash loops halt for manual start.",
                locale: locale
            ))
        }
    }

    private var maaendBanner: some View {
        AlasAlertBanner(
            symbol: "exclamationmark.triangle.fill",
            tone: .warning,
            message: String(localized: LocalizedStringResource(
                "MaaEnd is running — starts of non-exempt AVDs are blocked (maaend-mutex). Only Endfield is exempt.",
                locale: locale
            ))
        )
    }

    // MARK: Summary

    private func fleetSummary(_ snapshot: FleetSnapshot) -> some View {
        LazyVGrid(
            columns: [GridItem(.adaptive(minimum: 135), spacing: 10, alignment: .leading)],
            alignment: .leading,
            spacing: 10
        ) {
            summaryChip("AVDs", "\(snapshot.avds.count)")
            summaryChip("Running", "\(snapshot.avds.filter(\.running).count)")
            summaryChip(
                "Default",
                snapshot.defaultHeadless
                    ? String(localized: LocalizedStringResource("headless", locale: locale))
                    : String(localized: LocalizedStringResource("windowed", locale: locale))
            )
            summaryChip(
                "Quick switch",
                snapshot.quickSwitch
                    ? String(localized: LocalizedStringResource("on", locale: locale))
                    : String(localized: LocalizedStringResource("off", locale: locale))
            )
            summaryChip(
                "Self-heal",
                snapshot.tier == .selfheal
                    ? (model.selfHealActive
                        ? String(localized: LocalizedStringResource("active", locale: locale))
                        : String(localized: LocalizedStringResource("idle", locale: locale)))
                    : String(localized: LocalizedStringResource("off", locale: locale))
            )
        }
    }

    private func summaryChip(_ title: LocalizedStringKey, _ value: String) -> some View {
        AlasOpticalCard(cornerRadius: AlasRadius.nestedCard, padding: 10, enablesRimGlint: false) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).textCase(.uppercase)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(theme.secondaryText)
                Text(value)
                    .font(.callout.weight(.semibold))
                    .monospacedDigit()
            }
        }
    }

    // MARK: AVD cards

    private func avdGrid(_ avds: [AvdStatus]) -> some View {
        LazyVGrid(
            columns: [GridItem(.adaptive(minimum: 380), spacing: 14, alignment: .top)],
            alignment: .leading,
            spacing: 14
        ) {
            ForEach(avds) { avd in
                avdCard(avd)
            }
        }
    }

    private func avdCard(_ avd: AvdStatus) -> some View {
        AlasOpticalCard(
            cornerRadius: AlasRadius.card,
            padding: 16,
            isFocused: isPreviewing(avd)
        ) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .center, spacing: 8) {
                    Circle()
                        .fill(avd.running ? theme.semanticDot(.success) : theme.semanticDot(.neutral))
                        .frame(width: 9, height: 9)
                    Text(avd.name)
                        .font(.title3.weight(.semibold))
                        .lineLimit(1)
                    Spacer()
                    if avd.running && avd.ownership == .external {
                        AlasStatusBadge(
                            String(localized: LocalizedStringResource("External", locale: locale)),
                            tone: .warning,
                            symbol: "exclamationmark.triangle.fill"
                        )
                        .help(String(localized: LocalizedStringResource(
                            "Started outside Alas — quitting its launcher may stop this emulator",
                            locale: locale
                        )))
                    }
                    AlasStatusBadge(
                        avd.running
                            ? String(localized: LocalizedStringResource("Running", locale: locale))
                            : String(localized: LocalizedStringResource("Stopped", locale: locale)),
                        tone: avd.running ? .success : .neutral,
                        showDot: true
                    )
                }

                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: 84), spacing: 12, alignment: .leading)],
                    alignment: .leading,
                    spacing: 8
                ) {
                    statusField("Mode", avd.running ? avdModeText(avd.mode, locale: locale) : "—")
                    statusField("Port", avd.effectivePort.map(String.init) ?? "—")
                    statusField("PID", avd.pid.map(String.init) ?? "—")
                    statusField("Serial", avd.serial ?? "—", truncate: true)
                }

                if let blocked = avd.blockedReason {
                    Label(blockReasonText(blocked, locale: locale), systemImage: "lock.fill")
                        .font(.caption)
                        .foregroundStyle(theme.semanticText(.warning))
                        .fixedSize(horizontal: false, vertical: true)
                }

                AlasSoftSeparator()

                HStack(spacing: 8) {
                    AlasGlassControlGroup(spacing: 6) {
                        if avd.running {
                            Button(role: .destructive) {
                                Task { await model.stopEmulator(avd: avd.name) }
                            } label: {
                                Label("Stop", systemImage: "stop.fill")
                            }
                            .buttonStyle(.glass)
                            .controlSize(.small)
                            .disabled(!canStop(avd))
                            .help("Graceful stop via adb emu kill")

                            if avd.ownership == .external {
                                Button {
                                    Task { await model.restartEmulator(avd: avd.name) }
                                } label: {
                                    Label("Take over", systemImage: "arrow.triangle.2.circlepath")
                                }
                                .buttonStyle(.glass)
                                .controlSize(.small)
                                .disabled(!canTakeOver(avd))
                                .help(String(localized: LocalizedStringResource(
                                    "Stop and relaunch \(avd.name) under Alas ownership",
                                    locale: locale
                                )))
                            }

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
                            .controlSize(.small)
                            .disabled(!canSwitch(avd))
                            .help(switchHelp(avd, locale: locale))

                            Button {
                                Task { await model.toggleScreenPreview(for: avd) }
                            } label: {
                                Label {
                                    Text(isPreviewing(avd)
                                        ? String(localized: LocalizedStringResource("Hide Preview", locale: locale))
                                        : String(localized: LocalizedStringResource("Preview", locale: locale)))
                                } icon: {
                                    Image(systemName: isPreviewing(avd) ? "eye.slash" : "play.rectangle")
                                }
                            }
                            .buttonStyle(.glass)
                            .controlSize(.small)
                            .help(previewHelp(isPreviewing: isPreviewing(avd)))
                        } else {
                            Button {
                                Task { await model.startEmulator(avd: avd.name, headless: false) }
                            } label: {
                                Label("Windowed", systemImage: "macwindow")
                            }
                            .buttonStyle(.glass)
                            .controlSize(.small)
                            .disabled(!canStart(avd))
                            .help("Launch \(avd.name) with a window")

                            Button {
                                Task { await model.startEmulator(avd: avd.name, headless: true) }
                            } label: {
                                Label("Headless", systemImage: "terminal")
                            }
                            .buttonStyle(.glass)
                            .controlSize(.small)
                            .disabled(!canStart(avd))
                            .help("Launch \(avd.name) with -no-window -feature GuestAngle")
                        }
                    }

                    Spacer(minLength: 0)

                    if model.fleetActionInFlight == avd.name {
                        ProgressView().controlSize(.small)
                    }
                }

                if isPreviewing(avd) {
                    previewPanel
                }
            }
        }
    }

    // MARK: Screen preview (crisp pure-dark concentric canvas)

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
        let innerRadius = AlasRadius.concentric(outer: AlasRadius.card, inset: 4)
        let canvasShape = RoundedRectangle(cornerRadius: innerRadius, style: .continuous)
        return VStack(alignment: .leading, spacing: 8) {
            ZStack {
                canvasShape
                    .fill(Color(.sRGB, red: 0.043, green: 0.051, blue: 0.067, opacity: 1.0))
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
            .clipShape(canvasShape)
            .overlay {
                canvasShape.strokeBorder(Color.white.opacity(0.12), lineWidth: 0.75)
            }

            previewFooter(state)
        }
    }

    @ViewBuilder
    private func previewFooter(_ state: ScreenCaptureState) -> some View {
        HStack(spacing: 8) {
            if state.isStale, let error = state.error {
                AlasStatusBadge(
                    String(localized: LocalizedStringResource("Stale", locale: locale)),
                    tone: .warning
                )
                if let last = state.lastFrameAt {
                    Text(Self.lastFrameText(last, locale: locale))
                        .font(.caption)
                        .foregroundStyle(theme.secondaryText)
                }
                Text(captureFailureText(error))
                    .font(.caption)
                    .foregroundStyle(theme.semanticText(.warning))
            } else if let error = state.error {
                Text(captureFailureText(error))
                    .font(.caption)
                    .foregroundStyle(theme.semanticText(.warning))
            } else if let last = state.lastFrameAt {
                Text(Self.updatedText(last, locale: locale))
                    .font(.caption)
                    .foregroundStyle(theme.secondaryText)
            } else if state.serial == nil {
                Text("Waiting for adb serial…")
                    .font(.caption)
                    .foregroundStyle(theme.secondaryText)
            } else {
                Text("Waiting for first frame…")
                    .font(.caption)
                    .foregroundStyle(theme.secondaryText)
            }
            Spacer(minLength: 0)
            Text("1 fps · read-only")
                .font(.caption2)
                .foregroundStyle(theme.tertiaryText)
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
                .foregroundStyle(theme.secondaryText)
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

    private func canTakeOver(_ avd: AvdStatus) -> Bool {
        tier.allowsManualControl
            && avd.running
            && avd.blockedReason == nil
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

    // MARK: Empty / loading / incident

    private var emptyCard: some View {
        AlasOpticalCard(cornerRadius: AlasRadius.card, padding: 36) {
            VStack(spacing: 8) {
                Image(systemName: "display.trianglebadge.exclamationmark")
                    .font(.largeTitle)
                    .foregroundStyle(theme.secondaryText)
                Text("No AVDs found")
                    .font(.headline)
                Text("No emulator AVDs were discovered under ~/.android/avd.")
                    .font(.caption)
                    .foregroundStyle(theme.secondaryText)
            }
            .frame(maxWidth: .infinity)
        }
    }

    private var loadingCard: some View {
        AlasOpticalCard(cornerRadius: AlasRadius.card, padding: 20) {
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text("Scanning emulator processes…")
                    .foregroundStyle(theme.secondaryText)
            }
        }
    }

    private func lastEventCard(_ event: EmuEvent) -> some View {
        AlasNestedSurface(cornerRadius: AlasRadius.nestedCard, padding: 10) {
            HStack(spacing: 8) {
                Image(systemName: "bell.badge")
                    .foregroundStyle(theme.secondaryText)
                Text("Last incident: \(event.avd) — \(event.incident.asStr)")
                    .font(.caption)
                    .foregroundStyle(theme.secondaryText)
                Spacer()
            }
        }
    }
}
