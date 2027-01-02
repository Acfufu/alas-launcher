import SwiftUI
import AlasCore

// MARK: - Emulators (P2-1)

struct EmulatorSettingsPage: View {
    @Environment(AppModel.self) private var model
    @Environment(\.alasTheme) private var theme
    @Environment(\.locale) private var locale

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SettingsSectionCard("Control tier") {
                SettingsControlRow("Emulator control tier") {
                    Picker("Emulator control tier", selection: Binding(
                        get: { model.settings.emulatorControlTier },
                        set: { newValue in
                            model.updateSettings { $0.emulatorControlTier = newValue }
                        }
                    )) {
                        Text("Read-only").tag(EmulatorControlTier.readonly)
                        Text("Manual").tag(EmulatorControlTier.manual)
                        Text("Self-heal").tag(EmulatorControlTier.selfheal)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 260)
                }
                Text(tierDescription)
                    .font(.caption)
                    .foregroundStyle(theme.secondaryText)
                    .padding(.top, 4)
                if model.settings.emulatorControlTier == .selfheal {
                    let state = model.selfHealActive
                        ? String(localized: LocalizedStringResource("active", locale: locale))
                        : String(localized: LocalizedStringResource("idle/starting", locale: locale))
                    Label(
                        "Self-heal poller: \(state) — crashed AVDs auto-revive after 300s minimum uptime; crash loops halt for manual start.",
                        systemImage: "heart.text.square"
                    )
                    .font(.caption)
                    .foregroundStyle(theme.semanticText(.success))
                    .padding(.top, 6)
                }
            }

            SettingsSectionCard("Launch defaults") {
                SettingsControlRow(
                    "Default to headless",
                    subtitle: "Used when a start action does not specify a mode. Headless adds -no-window -feature GuestAngle."
                ) {
                    Toggle("", isOn: Binding(
                        get: { model.settings.emulatorDefaultHeadless },
                        set: { newValue in model.updateSettings { $0.emulatorDefaultHeadless = newValue } }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                }
                AlasSoftSeparator().padding(.vertical, 6)
                SettingsControlRow(
                    "Enable quick mode switch",
                    subtitle: "Allows one-click windowed ↔ headless switch from the Emulators page (stop + relaunch)."
                ) {
                    Toggle("", isOn: Binding(
                        get: { model.settings.emulatorQuickSwitch },
                        set: { newValue in model.updateSettings { $0.emulatorQuickSwitch = newValue } }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                }
            }

            SettingsSectionCard("Idle maintenance") {
                SettingsControlRow("Idle restart tier") {
                    Picker("Idle restart tier", selection: Binding(
                        get: { model.settings.emulatorIdleRestartMode },
                        set: { newValue in model.updateSettings { $0.emulatorIdleRestartMode = newValue } }
                    )) {
                        Text("Off").tag(EmulatorIdleRestartMode.off)
                        Text("Conservative").tag(EmulatorIdleRestartMode.conservative)
                        Text("Standard").tag(EmulatorIdleRestartMode.standard)
                        Text("Aggressive").tag(EmulatorIdleRestartMode.aggressive)
                    }
                    .labelsHidden()
                    .frame(width: 200)
                }
                Text(idleRestartDescription)
                    .font(.caption)
                    .foregroundStyle(theme.secondaryText)
                    .padding(.top, 4)
            }

            SettingsSectionCard(
                "Fleet status",
                subtitle: "Changes apply immediately: the fleet reads the live settings store. MoltenVK ICD pinning and the MaaEnd mutex are always enforced."
            ) {
                if let snapshot = model.fleetSnapshot {
                    SettingsKeyValueRow(title: "Tier", value: snapshot.tier.rawValue, mono: true)
                    AlasSoftSeparator().padding(.vertical, 4)
                    SettingsKeyValueRow(
                        title: "MaaEnd",
                        value: snapshot.maaendPresent
                            ? String(localized: LocalizedStringResource("running (mutex active)", locale: locale))
                            : String(localized: LocalizedStringResource("absent", locale: locale))
                    )
                    AlasSoftSeparator().padding(.vertical, 4)
                    SettingsKeyValueRow(
                        title: "AVDs",
                        value: String(localized: LocalizedStringResource(
                            "\(snapshot.avds.filter(\.running).count) running / \(snapshot.avds.count) total",
                            locale: locale
                        ))
                    )
                } else {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Scanning emulator processes…")
                            .foregroundStyle(theme.secondaryText)
                    }
                    .padding(.vertical, 4)
                }
                HStack {
                    Spacer()
                    Button("Refresh now") {
                        Task { await model.refreshFleet() }
                    }
                    .buttonStyle(.glass)
                    .controlSize(.small)
                }
                .padding(.top, 6)
            }
        }
    }

    private var tierDescription: String {
        switch model.settings.emulatorControlTier {
        case .readonly:
            return String(localized: LocalizedStringResource("Monitor only — start, stop and mode switch are refused.", locale: locale))
        case .manual:
            return String(localized: LocalizedStringResource("Manual start/stop allowed; the MaaEnd mutex blocks non-exempt starts while MaaEnd is running.", locale: locale))
        case .selfheal:
            return String(localized: LocalizedStringResource("Manual control plus automatic crash revival (guarded by the 300s crash-loop breaker).", locale: locale))
        }
    }

    private var idleRestartDescription: String {
        switch model.settings.emulatorIdleRestartMode {
        case .off:
            return String(localized: LocalizedStringResource("Idle auto-restart is disabled.", locale: locale))
        case .conservative:
            return String(localized: LocalizedStringResource("Restarts a headless AVD after 6 hours of uptime when no ALAS task is running and the next scheduled task is at least 15 minutes away. Windowed AVDs are never restarted.", locale: locale))
        case .standard:
            return String(localized: LocalizedStringResource("Restarts a headless AVD after 60 minutes of accumulated ALAS activity (or 6 hours of uptime) when no ALAS task is running and the next scheduled task is at least 15 minutes away. Windowed AVDs are never restarted.", locale: locale))
        case .aggressive:
            return String(localized: LocalizedStringResource("Restarts a headless AVD after 30 minutes of accumulated ALAS activity (or 6 hours of uptime) when no ALAS task is running and the next scheduled task is at least 15 minutes away. Windowed AVDs are never restarted.", locale: locale))
        }
    }
}

// MARK: - Maintenance & Logs (P2-2)

struct MaintenanceSettingsPage: View {
    @Environment(AppModel.self) private var model
    @Environment(\.alasTheme) private var theme
    @Environment(\.locale) private var locale

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SettingsSectionCard(
                "Log retention budgets",
                subtitle: "0 disables that dimension. Budgets persist immediately and apply to the next pass and to Clean Now."
            ) {
                SettingsControlRow("Retention days") {
                    HStack(spacing: 8) {
                        TextField("Days", value: Binding(
                            get: { model.settings.logRetentionDays },
                            set: { newValue in
                                model.updateSettings { $0.logRetentionDays = min(max(newValue, 0), 3650) }
                            }
                        ), format: .number)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 80)
                        Stepper("", value: Binding(
                            get: { model.settings.logRetentionDays },
                            set: { newValue in
                                model.updateSettings { $0.logRetentionDays = min(max(newValue, 0), 3650) }
                            }
                        ), in: 0...3650)
                        .labelsHidden()
                    }
                }
                AlasSoftSeparator().padding(.vertical, 6)
                SettingsControlRow("Size limit (GB)") {
                    HStack(spacing: 8) {
                        TextField("GB", value: Binding(
                            get: { model.settings.logSizeLimitGB },
                            set: { newValue in
                                model.updateSettings { $0.logSizeLimitGB = min(max(newValue, 0), 10_000) }
                            }
                        ), format: .number.precision(.fractionLength(0...2)))
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 80)
                        Stepper("", value: Binding(
                            get: { model.settings.logSizeLimitGB },
                            set: { newValue in
                                model.updateSettings { $0.logSizeLimitGB = min(max(newValue, 0), 10_000) }
                            }
                        ), in: 0...500, step: 1)
                        .labelsHidden()
                    }
                }
                HStack {
                    Spacer()
                    Button("Re-read budgets from settings") {
                        model.syncLogRetentionBudgets()
                    }
                    .buttonStyle(.glass)
                    .controlSize(.small)
                }
                .padding(.top, 6)
            }

            SettingsSectionCard(
                "Clean now",
                subtitle: "The retention service starts on launch: first pass 30 s after launch, then every 6 hours."
            ) {
                SettingsKeyValueRow(title: "Logs root", value: model.paths.logsRoot.path, mono: true)
                AlasSoftSeparator().padding(.vertical, 6)
                HStack(spacing: 10) {
                    Button {
                        Task { await model.cleanLogsNow() }
                    } label: {
                        Label("Clean Now", systemImage: "trash")
                    }
                    .buttonStyle(.glassProminent)
                    .controlSize(.small)
                    .disabled(model.logRetentionBusy)
                    if model.logRetentionBusy {
                        ProgressView().controlSize(.small)
                    }
                    Spacer()
                }
                if let error = model.logRetentionError {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(theme.semanticText(.destructive))
                        .padding(.top, 6)
                }
            }

            if let report = model.logRetentionLastReport {
                SettingsSectionCard("Retention report") {
                    SettingsKeyValueRow(
                        title: "Deleted",
                        value: String(localized: LocalizedStringResource("\(report.deletedCount) item(s)", locale: locale))
                    )
                    AlasSoftSeparator().padding(.vertical, 4)
                    SettingsKeyValueRow(title: "Freed", value: AppModel.formatBytes(report.deletedBytes))
                    AlasSoftSeparator().padding(.vertical, 4)
                    SettingsKeyValueRow(title: "Preserved", value: model.logRetentionLastPreservedCount.map(String.init) ?? "—")
                    AlasSoftSeparator().padding(.vertical, 4)
                    SettingsKeyValueRow(
                        title: "Planned",
                        value: String(localized: LocalizedStringResource("\(report.plannedCount) item(s)", locale: locale))
                    )
                    AlasSoftSeparator().padding(.vertical, 4)
                    SettingsKeyValueRow(
                        title: "Failed",
                        value: String(localized: LocalizedStringResource("\(report.failedPaths.count) item(s)", locale: locale))
                    )
                    AlasSoftSeparator().padding(.vertical, 4)
                    SettingsKeyValueRow(
                        title: "Budgets",
                        value: String(localized: LocalizedStringResource(
                            "\(report.budgets.days) days / \(String(format: "%.2f", report.budgets.sizeLimitGB)) GB",
                            locale: locale
                        ))
                    )
                    AlasSoftSeparator().padding(.vertical, 4)
                    SettingsKeyValueRow(title: "Timestamp", value: report.timestamp.formatted(date: .abbreviated, time: .standard))
                    if !report.failedPaths.isEmpty {
                        Text(report.failedPaths.joined(separator: "\n"))
                            .font(.caption.monospaced())
                            .foregroundStyle(theme.semanticText(.destructive))
                            .textSelection(.enabled)
                            .padding(.top, 6)
                    }
                }
            }
        }
    }
}

// MARK: - Notifications & Alerts (P2-3)

struct NotificationsSettingsPage: View {
    @Environment(AppModel.self) private var model
    @Environment(\.alasTheme) private var theme
    @Environment(\.locale) private var locale

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SettingsSectionCard(
                "Local notifications",
                subtitle: "Enabling notifications requests macOS authorization. Clicking a banner focuses the window and navigates to Overview or Emulators."
            ) {
                SettingsControlRow("Enable notifications") {
                    Toggle("", isOn: Binding(
                        get: { model.settings.notifyEnabled },
                        set: { newValue in model.updateSettings { $0.notifyEnabled = newValue } }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                }
                AlasSoftSeparator().padding(.vertical, 6)
                SettingsControlRow("Scheduler death") {
                    Toggle("", isOn: Binding(
                        get: { model.settings.notifySchedulerDeath },
                        set: { newValue in model.updateSettings { $0.notifySchedulerDeath = newValue } }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .disabled(!model.settings.notifyEnabled)
                }
                AlasSoftSeparator().padding(.vertical, 6)
                SettingsControlRow("Task completion") {
                    Toggle("", isOn: Binding(
                        get: { model.settings.notifyTaskComplete },
                        set: { newValue in model.updateSettings { $0.notifyTaskComplete = newValue } }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .disabled(!model.settings.notifyEnabled)
                }
                AlasSoftSeparator().padding(.vertical, 6)
                SettingsControlRow("Emulator incidents") {
                    Toggle("", isOn: Binding(
                        get: { model.settings.notifyEmulatorEvents },
                        set: { newValue in model.updateSettings { $0.notifyEmulatorEvents = newValue } }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .disabled(!model.settings.notifyEnabled)
                }
                AlasSoftSeparator().padding(.vertical, 6)
                SettingsKeyValueRow(title: "Authorization", value: model.notificationAuthorization)
                HStack(spacing: 8) {
                    Spacer()
                    AlasGlassControlGroup(spacing: 6) {
                        Button("Request authorization") {
                            Task { await model.refreshNotificationAuthorization(requestIfNeeded: true) }
                        }
                        .buttonStyle(.glass)
                        .controlSize(.small)
                        Button("Refresh status") {
                            Task { await model.refreshNotificationAuthorization(requestIfNeeded: false) }
                        }
                        .buttonStyle(.glass)
                        .controlSize(.small)
                    }
                }
                .padding(.top, 6)
            }

            SettingsSectionCard(
                "OnePush relay",
                subtitle: "Relays intents through POST /api/v1/notify using the selected instance's Alas.Error.OnePushConfig. An empty or unconfigured provider is reported as skipped, never as an error."
            ) {
                SettingsControlRow("Relay notifications via OnePush") {
                    Toggle("", isOn: Binding(
                        get: { model.settings.notifyOnepush },
                        set: { newValue in model.updateSettings { $0.notifyOnepush = newValue } }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .disabled(!model.settings.notifyEnabled)
                }
                AlasSoftSeparator().padding(.vertical, 6)
                if model.lastRelayDeliveries.isEmpty {
                    Text("No relay attempts yet.")
                        .font(.caption)
                        .foregroundStyle(theme.secondaryText)
                        .padding(.vertical, 4)
                } else {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(Array(model.lastRelayDeliveries.enumerated()), id: \.offset) { _, delivery in
                            HStack(alignment: .top, spacing: 8) {
                                Image(systemName: delivery.outcome.ok ? "checkmark.circle" : "xmark.octagon")
                                    .foregroundStyle(theme.semanticText(delivery.outcome.ok ? .success : .destructive))
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(delivery.payload.content)
                                        .font(.caption)
                                        .lineLimit(2)
                                    Text(outcomeLabel(delivery.outcome, locale: locale))
                                        .font(.caption2)
                                        .foregroundStyle(theme.secondaryText)
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private func outcomeLabel(_ outcome: OnePushRelayOutcome, locale: Locale) -> String {
        switch outcome {
        case .skippedDisabled:
            return String(localized: LocalizedStringResource("skipped: relay disabled", locale: locale))
        case .skippedUnconfigured:
            return String(localized: LocalizedStringResource("skipped: OnePush provider not configured", locale: locale))
        case .skippedEmptyContent:
            return String(localized: LocalizedStringResource("skipped: empty content", locale: locale))
        case .sent(let result):
            if result.pushed { return String(localized: LocalizedStringResource("sent via OnePush", locale: locale)) }
            return result.configured
                ? String(localized: LocalizedStringResource("sent (not pushed)", locale: locale))
                : String(localized: LocalizedStringResource("skipped: OnePush not configured", locale: locale))
        case .failed(let message):
            return String(localized: LocalizedStringResource("failed: \(message)", locale: locale))
        }
    }
}

// MARK: - MCP & Diagnostics (P2-5)

struct DiagnosticsSettingsPage: View {
    @Environment(AppModel.self) private var model
    @Environment(\.alasTheme) private var theme
    @Environment(\.locale) private var locale

    private var crashReportsDir: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/DiagnosticReports", isDirectory: true)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SettingsSectionCard(
                "Local MCP server",
                subtitle: "Stable path note: the server lives inside the installed app bundle (dev: /Applications/AlasDev.app/Contents/Resources/mcp/mcp_server.py, prod: /Applications/Alas.app/Contents/Resources/mcp/mcp_server.py) and the runtime file lives in the profile's Application Support state directory. Both paths stay stable across rebuilds, and mcp_server.py re-reads runtime.json on every call, so port/token rotation needs no client change."
            ) {
                SettingsKeyValueRow(
                    title: "Bundled server",
                    value: model.bundledMCPServerPath ?? String(localized: LocalizedStringResource("Resources/mcp/mcp_server.py missing from bundle", locale: locale)),
                    mono: true
                )
                AlasSoftSeparator().padding(.vertical, 4)
                SettingsKeyValueRow(title: "Runtime file", value: model.paths.runtimeFile.path, mono: true)
                AlasSoftSeparator().padding(.vertical, 6)
                AlasGlassControlGroup(spacing: 8) {
                    Button {
                        model.copyMCPConfigToPasteboard()
                    } label: {
                        Label(model.mcpConfigCopied ? "Copied!" : "Copy client config JSON", systemImage: "doc.on.doc")
                    }
                    .buttonStyle(.glassProminent)
                    .controlSize(.small)
                    Button("Refresh") { model.refreshMCPConfig() }
                        .buttonStyle(.glass)
                        .controlSize(.small)
                }
                .padding(.bottom, 8)
                AlasNestedSurface(cornerRadius: AlasRadius.nestedCard, padding: 10) {
                    Text(model.mcpConfigText)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                }
            }

            SettingsSectionCard(
                "Launch at login (SMAppService)",
                subtitle: "Uses SMAppService.mainApp. macOS may require approval in System Settings → General → Login Items."
            ) {
                SettingsControlRow("Launch Alas at login") {
                    Toggle("", isOn: Binding(
                        get: { model.settings.launchAtLogin },
                        set: { newValue in model.setLaunchAtLogin(newValue) }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                }
                AlasSoftSeparator().padding(.vertical, 4)
                SettingsKeyValueRow(title: "Service status", value: model.loginItemStatus)
                if let error = model.loginItemError {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(theme.semanticText(.destructive))
                        .textSelection(.enabled)
                        .padding(.top, 4)
                }
            }

            SettingsSectionCard("Shell logging") {
                SettingsControlRow("Log level") {
                    Picker("Log level", selection: Binding(
                        get: { model.settings.shellLogLevel },
                        set: { newValue in model.updateSettings { $0.shellLogLevel = newValue } }
                    )) {
                        ForEach(ShellLogLevel.allCases, id: \.self) { level in
                            Text(verbatim: level.displayName).tag(level)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 260)
                }
                AlasSoftSeparator().padding(.vertical, 6)
                SettingsKeyValueRow(title: "Shell log file", value: model.paths.shellLogFile.path, mono: true)
                HStack(spacing: 8) {
                    Spacer()
                    AlasGlassControlGroup(spacing: 6) {
                        Button {
                            model.revealShellLogFile()
                        } label: {
                            Label("Reveal in Finder", systemImage: "folder")
                        }
                        .buttonStyle(.glass)
                        .controlSize(.small)
                        Button {
                            model.copyShellLogPath()
                        } label: {
                            Label(model.shellLogPathCopied ? "Copied!" : "Copy path", systemImage: "doc.on.doc")
                        }
                        .buttonStyle(.glass)
                        .controlSize(.small)
                    }
                }
                .padding(.vertical, 4)
                AlasSoftSeparator().padding(.vertical, 6)
                HStack {
                    Text("Last failure")
                        .font(.callout)
                        .foregroundStyle(theme.secondaryText)
                    Spacer()
                    if model.lastFailure != nil {
                        Button {
                            model.copyLastFailure()
                        } label: {
                            Label(model.lastFailureCopied ? "Copied!" : "Copy", systemImage: "doc.on.doc")
                        }
                        .buttonStyle(.glass)
                        .controlSize(.small)
                    } else {
                        Text("No failure recorded")
                            .font(.callout)
                            .foregroundStyle(theme.secondaryText)
                    }
                }
                if let failure = model.lastFailure {
                    AlasNestedSurface(cornerRadius: AlasRadius.nestedCard, padding: 10) {
                        Text(failure.summaryText)
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                    }
                    .padding(.top, 6)
                }
                AlasSoftSeparator().padding(.vertical, 6)
                HStack(spacing: 8) {
                    Button {
                        model.exportDiagnosticBundle()
                    } label: {
                        Label(model.diagnosticExporting ? "Exporting…" : "Export diagnostic bundle (zip)", systemImage: "doc.zipper")
                    }
                    .buttonStyle(.glassProminent)
                    .controlSize(.small)
                    .disabled(model.diagnosticExporting)
                    Spacer()
                }
                if let path = model.diagnosticExportPath {
                    Text("Saved: \(path)")
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                        .foregroundStyle(theme.secondaryText)
                        .padding(.top, 4)
                }
                if let error = model.diagnosticExportError {
                    Text("Export failed: \(error)")
                        .font(.caption)
                        .foregroundStyle(theme.semanticText(.destructive))
                        .textSelection(.enabled)
                        .padding(.top, 4)
                }
            }

            SettingsSectionCard(
                "Diagnostics",
                subtitle: "Crash report contents are listed in the diagnostic bundle; attach them manually only if asked."
            ) {
                SettingsKeyValueRow(title: "Profile", value: model.paths.profile.rawValue, mono: true)
                AlasSoftSeparator().padding(.vertical, 4)
                SettingsKeyValueRow(title: "Bundle", value: model.paths.bundleIdentifier, mono: true)
                AlasSoftSeparator().padding(.vertical, 4)
                SettingsKeyValueRow(title: "Binary", value: Bundle.main.bundlePath, mono: true)
                AlasSoftSeparator().padding(.vertical, 4)
                SettingsKeyValueRow(title: "Data root", value: model.paths.dataRoot.path, mono: true)
                AlasSoftSeparator().padding(.vertical, 4)
                SettingsKeyValueRow(title: "Logs root", value: model.paths.logsRoot.path, mono: true)
                AlasSoftSeparator().padding(.vertical, 4)
                SettingsKeyValueRow(title: "Resources root", value: model.paths.resourcesRoot?.path ?? "—", mono: true)
                AlasSoftSeparator().padding(.vertical, 4)
                SettingsKeyValueRow(title: "Settings file", value: model.paths.settingsFile.path, mono: true)
                AlasSoftSeparator().padding(.vertical, 4)
                SettingsKeyValueRow(
                    title: "Notification state",
                    value: model.paths.stateDir.appendingPathComponent(NotificationHub.stateFileName).path,
                    mono: true
                )
                AlasSoftSeparator().padding(.vertical, 4)
                SettingsKeyValueRow(title: "OCR backend", value: model.ocrBackendLabel, mono: true)
                AlasSoftSeparator().padding(.vertical, 4)
                SettingsKeyValueRow(
                    title: "ANE weights",
                    value: model.aneWeightsAvailable
                        ? String(localized: LocalizedStringResource("present", locale: locale))
                        : String(localized: LocalizedStringResource("missing", locale: locale))
                )
                AlasSoftSeparator().padding(.vertical, 4)
                SettingsKeyValueRow(title: "Crash reports", value: crashReportsDir.path, mono: true)
                HStack {
                    Spacer()
                    Button {
                        model.revealCrashReports()
                    } label: {
                        Label("Reveal in Finder", systemImage: "folder")
                    }
                    .buttonStyle(.glass)
                    .controlSize(.small)
                }
                .padding(.top, 6)
            }

            SettingsSectionCard(
                "Developer",
                subtitle: "Layout mirrors Contents/Resources (alas_bridge/, patches/, python-env/, mcp/); the directory must contain alas_bridge/__main__.py. Off by default and applies on the next launch. ALAS_RESOURCES_DIR in the environment overrides this setting. scripts/dev_run.sh builds the directory and launches AlasDev against the working tree."
            ) {
                SettingsControlRow("Use development resources directory") {
                    Toggle("", isOn: Binding(
                        get: { model.settings.useDevResources },
                        set: { newValue in
                            model.updateSettings { settings in
                                settings.useDevResources = newValue
                                let current = (settings.devResourcesPath ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                                if newValue, current.isEmpty {
                                    settings.devResourcesPath = model.paths.devResourcesDefaultDir.path
                                }
                            }
                        }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                }
                TextField("Resources directory", text: Binding(
                    get: { model.settings.devResourcesPath ?? "" },
                    set: { newValue in
                        let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
                        model.updateSettings { $0.devResourcesPath = trimmed.isEmpty ? nil : trimmed }
                    }
                ))
                .textFieldStyle(.roundedBorder)
                .font(.caption.monospaced())
                .disabled(!model.settings.useDevResources)
                .padding(.top, 4)
                developerResourcesStatus
                    .padding(.top, 4)
            }

            SettingsSectionCard("Keyboard shortcuts") {
                shortcutRow("Refresh everything", "⌘R")
                AlasSoftSeparator().padding(.vertical, 4)
                shortcutRow("Clear current log view", "⌘K")
                AlasSoftSeparator().padding(.vertical, 4)
                shortcutRow("Hide window to menu bar", "⌘W")
                AlasSoftSeparator().padding(.vertical, 4)
                shortcutRow("Quit (confirm + stop bridge)", "⌘Q")
                AlasSoftSeparator().padding(.vertical, 4)
                shortcutRow("Settings", "⌘,")
            }
        }
    }

    private func shortcutRow(_ title: LocalizedStringKey, _ keys: String) -> some View {
        HStack {
            Text(title).font(.callout)
            Spacer()
            Text(keys)
                .font(.caption.monospaced().weight(.medium))
                .padding(.horizontal, 7)
                .padding(.vertical, 2.5)
                .background(theme.nestedSurfaceFill, in: RoundedRectangle(cornerRadius: AlasRadius.control, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: AlasRadius.control, style: .continuous)
                        .strokeBorder(theme.cardBorder, lineWidth: 0.5)
                }
        }
        .padding(.vertical, 3)
    }

    @ViewBuilder
    private var developerResourcesStatus: some View {
        if model.resourcesEnvOverrideActive {
            Text("ALAS_RESOURCES_DIR is set and overrides this setting.")
                .font(.caption)
                .foregroundStyle(theme.secondaryText)
        } else if model.settings.useDevResources {
            let path = (model.settings.devResourcesPath ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if path.isEmpty {
                Text("Set a directory that contains alas_bridge/__main__.py.")
                    .font(.caption)
                    .foregroundStyle(theme.semanticText(.warning))
            } else if AppPaths.devResourcesOverride(enabled: true, path: path) == nil {
                Text("No alas_bridge/__main__.py found at this path.")
                    .font(.caption)
                    .foregroundStyle(theme.semanticText(.destructive))
            } else if model.devResourcesSettingActive {
                Text("Active: resources are loaded from this directory.")
                    .font(.caption)
                    .foregroundStyle(theme.semanticText(.success))
            } else {
                Text("Saved — relaunch Alas to load resources from this directory.")
                    .font(.caption)
                    .foregroundStyle(theme.semanticText(.warning))
            }
        }
    }
}
