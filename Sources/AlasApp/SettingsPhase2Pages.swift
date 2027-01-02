import SwiftUI
import AlasCore

// MARK: - 模拟器 (P2-1)

struct EmulatorSettingsPage: View {
    @Environment(AppModel.self) private var model
    @Environment(\.locale) private var locale

    var body: some View {
        Form {
            Section("Control tier") {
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
                Text(tierDescription)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if model.settings.emulatorControlTier == .selfheal {
                    let state = model.selfHealActive
                        ? String(localized: LocalizedStringResource("active", locale: locale))
                        : String(localized: LocalizedStringResource("idle/starting", locale: locale))
                    Label(
                        "Self-heal poller: \(state) — crashed AVDs auto-revive after 300s minimum uptime; crash loops halt for manual start.",
                        systemImage: "heart.text.square"
                    )
                    .font(.caption)
                    .foregroundStyle(.green)
                }
            }

            Section("Launch defaults") {
                Toggle("Default to headless", isOn: Binding(
                    get: { model.settings.emulatorDefaultHeadless },
                    set: { newValue in
                        model.updateSettings { $0.emulatorDefaultHeadless = newValue }
                    }
                ))
                Text("Used when a start action does not specify a mode. Headless adds -no-window -feature GuestAngle.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Toggle("Enable quick mode switch", isOn: Binding(
                    get: { model.settings.emulatorQuickSwitch },
                    set: { newValue in
                        model.updateSettings { $0.emulatorQuickSwitch = newValue }
                    }
                ))
                Text("Allows one-click windowed ↔ headless switch from the Emulators page (stop + relaunch).")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Idle maintenance") {
                Picker("Idle restart tier", selection: Binding(
                    get: { model.settings.emulatorIdleRestartMode },
                    set: { newValue in
                        model.updateSettings { $0.emulatorIdleRestartMode = newValue }
                    }
                )) {
                    Text("Off").tag(EmulatorIdleRestartMode.off)
                    Text("Conservative").tag(EmulatorIdleRestartMode.conservative)
                    Text("Standard").tag(EmulatorIdleRestartMode.standard)
                    Text("Aggressive").tag(EmulatorIdleRestartMode.aggressive)
                }
                Text(idleRestartDescription)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Fleet status") {
                if let snapshot = model.fleetSnapshot {
                    LabeledContent("Tier", value: snapshot.tier.rawValue)
                    LabeledContent(
                        "MaaEnd",
                        value: snapshot.maaendPresent
                            ? String(localized: LocalizedStringResource("running (mutex active)", locale: locale))
                            : String(localized: LocalizedStringResource("absent", locale: locale))
                    )
                    LabeledContent(
                        "AVDs",
                        value: String(localized: LocalizedStringResource("\(snapshot.avds.filter(\.running).count) running / \(snapshot.avds.count) total",
                            locale: locale
                        ))
                    )
                } else {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Scanning emulator processes…")
                            .foregroundStyle(.secondary)
                    }
                }
                Button("Refresh now") {
                    Task { await model.refreshFleet() }
                }
                Text("Changes apply immediately: the fleet reads the live settings store. MoltenVK ICD pinning and the MaaEnd mutex are always enforced.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    private var tierDescription: String {
        switch model.settings.emulatorControlTier {
        case .readonly:
            return String(localized: LocalizedStringResource("Monitor only — start, stop and mode switch are refused.", locale: locale))
        case .manual:
            return String(localized: LocalizedStringResource("Manual start/stop allowed; the MaaEnd mutex blocks non-exempt starts while MaaEnd is running.",
                locale: locale
            ))
        case .selfheal:
            return String(localized: LocalizedStringResource("Manual control plus automatic crash revival (guarded by the 300s crash-loop breaker).",
                locale: locale
            ))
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

// MARK: - 维护与日志 (P2-2)

struct MaintenanceSettingsPage: View {
    @Environment(AppModel.self) private var model
    @Environment(\.locale) private var locale

    var body: some View {
        Form {
            Section("Log retention budgets") {
                LabeledContent("Retention days") {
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
                LabeledContent("Size limit (GB)") {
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
                Text("0 disables that dimension. Budgets persist immediately and apply to the next pass and to Clean Now.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button("Re-read budgets from settings") {
                    model.syncLogRetentionBudgets()
                }
            }

            Section("Clean now") {
                HStack(spacing: 10) {
                    Button {
                        Task { await model.cleanLogsNow() }
                    } label: {
                        Label("Clean Now", systemImage: "trash")
                    }
                    .buttonStyle(.glassProminent)
                    .disabled(model.logRetentionBusy)
                    if model.logRetentionBusy {
                        ProgressView().controlSize(.small)
                    }
                }
                LabeledContent("Logs root", value: model.paths.logsRoot.path)
                Text("The retention service starts on launch: first pass 30 s after launch, then every 6 hours.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let error = model.logRetentionError {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }

            if let report = model.logRetentionLastReport {
                Section("Retention report") {
                    LabeledContent(
                        "Deleted",
                        value: String(localized: LocalizedStringResource("\(report.deletedCount) item(s)", locale: locale))
                    )
                    LabeledContent(
                        "Freed",
                        value: AppModel.formatBytes(report.deletedBytes)
                    )
                    LabeledContent(
                        "Preserved",
                        value: model.logRetentionLastPreservedCount.map(String.init) ?? "—"
                    )
                    LabeledContent(
                        "Planned",
                        value: String(localized: LocalizedStringResource("\(report.plannedCount) item(s)", locale: locale))
                    )
                    LabeledContent(
                        "Failed",
                        value: String(localized: LocalizedStringResource("\(report.failedPaths.count) item(s)", locale: locale))
                    )
                    LabeledContent(
                        "Budgets",
                        value: String(localized: LocalizedStringResource("\(report.budgets.days) days / \(String(format: "%.2f", report.budgets.sizeLimitGB)) GB",
                            locale: locale
                        ))
                    )
                    LabeledContent("Timestamp", value: report.timestamp.formatted(date: .abbreviated, time: .standard))
                    if !report.failedPaths.isEmpty {
                        Text(report.failedPaths.joined(separator: "\n"))
                            .font(.caption.monospaced())
                            .foregroundStyle(.red)
                            .textSelection(.enabled)
                    }
                }
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - 通知与告警 (P2-3)

struct NotificationsSettingsPage: View {
    @Environment(AppModel.self) private var model
    @Environment(\.locale) private var locale

    var body: some View {
        Form {
            Section("Local notifications") {
                Toggle("Enable notifications", isOn: Binding(
                    get: { model.settings.notifyEnabled },
                    set: { newValue in
                        model.updateSettings { $0.notifyEnabled = newValue }
                    }
                ))
                Toggle("Scheduler death", isOn: Binding(
                    get: { model.settings.notifySchedulerDeath },
                    set: { newValue in
                        model.updateSettings { $0.notifySchedulerDeath = newValue }
                    }
                ))
                .disabled(!model.settings.notifyEnabled)
                Toggle("Task completion", isOn: Binding(
                    get: { model.settings.notifyTaskComplete },
                    set: { newValue in
                        model.updateSettings { $0.notifyTaskComplete = newValue }
                    }
                ))
                .disabled(!model.settings.notifyEnabled)
                Toggle("Emulator incidents", isOn: Binding(
                    get: { model.settings.notifyEmulatorEvents },
                    set: { newValue in
                        model.updateSettings { $0.notifyEmulatorEvents = newValue }
                    }
                ))
                .disabled(!model.settings.notifyEnabled)
                LabeledContent("Authorization", value: model.notificationAuthorization)
                HStack(spacing: 8) {
                    Button("Request authorization") {
                        Task { await model.refreshNotificationAuthorization(requestIfNeeded: true) }
                    }
                    Button("Refresh status") {
                        Task { await model.refreshNotificationAuthorization(requestIfNeeded: false) }
                    }
                }
                Text("Enabling notifications requests macOS authorization. Clicking a banner focuses the window and navigates to Overview or Emulators.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("OnePush relay") {
                Toggle("Relay notifications via OnePush", isOn: Binding(
                    get: { model.settings.notifyOnepush },
                    set: { newValue in
                        model.updateSettings { $0.notifyOnepush = newValue }
                    }
                ))
                .disabled(!model.settings.notifyEnabled)
                Text("Relays intents through POST /api/v1/notify using the selected instance's Alas.Error.OnePushConfig. An empty or unconfigured provider is reported as skipped, never as an error.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if model.lastRelayDeliveries.isEmpty {
                    Text("No relay attempts yet.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(Array(model.lastRelayDeliveries.enumerated()), id: \.offset) { _, delivery in
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: delivery.outcome.ok ? "checkmark.circle" : "xmark.octagon")
                                .foregroundStyle(delivery.outcome.ok ? .green : .red)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(delivery.payload.content)
                                    .font(.caption)
                                    .lineLimit(2)
                                Text(outcomeLabel(delivery.outcome, locale: locale))
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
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

// MARK: - MCP 与诊断 (P2-5)

struct DiagnosticsSettingsPage: View {
    @Environment(AppModel.self) private var model
    @Environment(\.locale) private var locale

    private var crashReportsDir: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/DiagnosticReports", isDirectory: true)
    }

    var body: some View {
        Form {
            Section("Local MCP server") {
                LabeledContent("Bundled server") {
                    Text(model.bundledMCPServerPath ?? String(localized: LocalizedStringResource("Resources/mcp/mcp_server.py missing from bundle",
                        locale: locale
                    )))
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                        .foregroundStyle(model.bundledMCPServerPath == nil ? .red : .primary)
                }
                LabeledContent("Runtime file") {
                    Text(model.paths.runtimeFile.path)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                }
                HStack(spacing: 8) {
                    Button {
                        model.copyMCPConfigToPasteboard()
                    } label: {
                        Label(model.mcpConfigCopied ? "Copied!" : "Copy client config JSON", systemImage: "doc.on.doc")
                    }
                    .buttonStyle(.glassProminent)
                    Button("Refresh") { model.refreshMCPConfig() }
                        .buttonStyle(.glass)
                }
                Text(model.mcpConfigText)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10))
                Text("Stable path note: the server lives inside the installed app bundle (dev: /Applications/AlasDev.app/Contents/Resources/mcp/mcp_server.py, prod: /Applications/Alas.app/Contents/Resources/mcp/mcp_server.py) and the runtime file lives in the profile's Application Support state directory. Both paths stay stable across rebuilds, and mcp_server.py re-reads runtime.json on every call, so port/token rotation needs no client change.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Section("Launch at login (SMAppService)") {
                Toggle("Launch Alas at login", isOn: Binding(
                    get: { model.settings.launchAtLogin },
                    set: { newValue in model.setLaunchAtLogin(newValue) }
                ))
                LabeledContent("Service status", value: model.loginItemStatus)
                if let error = model.loginItemError {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                }
                Text("Uses SMAppService.mainApp. macOS may require approval in System Settings → General → Login Items.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Shell logging") {
                Picker("Log level", selection: Binding(
                    get: { model.settings.shellLogLevel },
                    set: { newValue in model.updateSettings { $0.shellLogLevel = newValue } }
                )) {
                    ForEach(ShellLogLevel.allCases, id: \.self) { level in
                        Text(verbatim: level.displayName).tag(level)
                    }
                }
                .pickerStyle(.segmented)
                LabeledContent("Shell log file") {
                    HStack(spacing: 8) {
                        Text(model.paths.shellLogFile.path)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                            .multilineTextAlignment(.trailing)
                        Button {
                            model.revealShellLogFile()
                        } label: {
                            Label("Reveal in Finder", systemImage: "folder")
                        }
                        .buttonStyle(.glass)
                        Button {
                            model.copyShellLogPath()
                        } label: {
                            Label(model.shellLogPathCopied ? "Copied!" : "Copy path", systemImage: "doc.on.doc")
                        }
                        .buttonStyle(.glass)
                    }
                }
                LabeledContent("Last failure") {
                    if model.lastFailure != nil {
                        Button {
                            model.copyLastFailure()
                        } label: {
                            Label(model.lastFailureCopied ? "Copied!" : "Copy", systemImage: "doc.on.doc")
                        }
                        .buttonStyle(.glass)
                    } else {
                        Text("No failure recorded")
                            .foregroundStyle(.secondary)
                    }
                }
                if let failure = model.lastFailure {
                    Text(failure.summaryText)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10))
                }
                HStack(spacing: 8) {
                    Button {
                        model.exportDiagnosticBundle()
                    } label: {
                        Label(model.diagnosticExporting ? "Exporting…" : "Export diagnostic bundle (zip)", systemImage: "doc.zipper")
                    }
                    .buttonStyle(.glassProminent)
                    .disabled(model.diagnosticExporting)
                }
                if let path = model.diagnosticExportPath {
                    Text("Saved: \(path)")
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                        .foregroundStyle(.secondary)
                }
                if let error = model.diagnosticExportError {
                    Text("Export failed: \(error)")
                        .font(.caption)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                }
            }

            Section("Diagnostics") {
                LabeledContent("Profile", value: model.paths.profile.rawValue)
                LabeledContent("Bundle", value: model.paths.bundleIdentifier)
                LabeledContent("Binary", value: Bundle.main.bundlePath)
                LabeledContent("Data root", value: model.paths.dataRoot.path)
                LabeledContent("Logs root", value: model.paths.logsRoot.path)
                LabeledContent("Resources root", value: model.paths.resourcesRoot?.path ?? "—")
                LabeledContent("Settings file", value: model.paths.settingsFile.path)
                LabeledContent(
                    "Notification state",
                    value: model.paths.stateDir.appendingPathComponent(NotificationHub.stateFileName).path
                )
                LabeledContent("OCR backend", value: model.ocrBackendLabel)
                LabeledContent(
                    "ANE weights",
                    value: model.aneWeightsAvailable
                        ? String(localized: LocalizedStringResource("present", locale: locale))
                        : String(localized: LocalizedStringResource("missing", locale: locale))
                )
                LabeledContent("Crash reports", value: crashReportsDir.path)
                Button {
                    model.revealCrashReports()
                } label: {
                    Label("Reveal in Finder", systemImage: "folder")
                }
                .buttonStyle(.glass)
                Text("Crash report contents are listed in the diagnostic bundle; attach them manually only if asked.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Developer") {
                Toggle("Use development resources directory", isOn: Binding(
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
                TextField("Resources directory", text: Binding(
                    get: { model.settings.devResourcesPath ?? "" },
                    set: { newValue in
                        let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
                        model.updateSettings { $0.devResourcesPath = trimmed.isEmpty ? nil : trimmed }
                    }
                ))
                .font(.caption.monospaced())
                .disabled(!model.settings.useDevResources)
                developerResourcesStatus
                Text("Layout mirrors Contents/Resources (alas_bridge/, patches/, python-env/, mcp/); the directory must contain alas_bridge/__main__.py. Off by default and applies on the next launch. ALAS_RESOURCES_DIR in the environment overrides this setting. scripts/dev_run.sh builds the directory and launches AlasDev against the working tree.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Section("Keyboard shortcuts") {
                shortcutRow("Refresh everything", "⌘R")
                shortcutRow("Clear current log view", "⌘K")
                shortcutRow("Hide window to menu bar", "⌘W")
                shortcutRow("Quit (confirm + stop bridge)", "⌘Q")
                shortcutRow("Settings", "⌘,")
            }
        }
        .formStyle(.grouped)
    }

    private func shortcutRow(_ title: LocalizedStringKey, _ keys: String) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(keys)
                .font(.callout.monospaced())
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 6))
        }
    }

    @ViewBuilder
    private var developerResourcesStatus: some View {
        if model.resourcesEnvOverrideActive {
            Text("ALAS_RESOURCES_DIR is set and overrides this setting.")
                .font(.caption)
                .foregroundStyle(.secondary)
        } else if model.settings.useDevResources {
            let path = (model.settings.devResourcesPath ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if path.isEmpty {
                Text("Set a directory that contains alas_bridge/__main__.py.")
                    .font(.caption)
                    .foregroundStyle(.orange)
            } else if AppPaths.devResourcesOverride(enabled: true, path: path) == nil {
                Text("No alas_bridge/__main__.py found at this path.")
                    .font(.caption)
                    .foregroundStyle(.red)
            } else if model.devResourcesSettingActive {
                Text("Active: resources are loaded from this directory.")
                    .font(.caption)
                    .foregroundStyle(.green)
            } else {
                Text("Saved — relaunch Alas to load resources from this directory.")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
    }
}
