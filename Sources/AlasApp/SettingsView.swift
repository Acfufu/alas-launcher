import SwiftUI
import AlasCore

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var selectedTab = 0

    var body: some View {
        TabView(selection: $selectedTab) {
            generalPage
                .tabItem { Label("General", systemImage: "gearshape") }
                .tag(0)
            enginePage
                .tabItem { Label("Engine & OCR", systemImage: "cpu") }
                .tag(1)
            EmulatorSettingsPage()
                .tabItem { Label("Emulators", systemImage: "display") }
                .tag(2)
            MaintenanceSettingsPage()
                .tabItem { Label("Maintenance & Logs", systemImage: "trash") }
                .tag(3)
            NotificationsSettingsPage()
                .tabItem { Label("Notifications & Alerts", systemImage: "bell") }
                .tag(4)
            DiagnosticsSettingsPage()
                .tabItem { Label("MCP & Diagnostics", systemImage: "stethoscope") }
                .tag(5)
        }
        .frame(minWidth: 660, minHeight: 500)
    }

    // MARK: General

    private var generalPage: some View {
        Form {
            Section("Appearance & Language") {
                Picker("Language", selection: Binding(
                    get: { model.settings.language },
                    set: { newValue in
                        model.updateSettings { $0.language = newValue }
                    }
                )) {
                    Text("Follow System").tag(String?.none)
                    Text("Simplified Chinese (zh-CN)").tag(String?.some("zh-CN"))
                    Text("Traditional Chinese (zh-TW)").tag(String?.some("zh-TW"))
                    Text("English (en-US)").tag(String?.some("en-US"))
                    Text("Japanese (ja-JP)").tag(String?.some("ja-JP"))
                }
                Text("Sets the language for the app interface and task/setting labels. Task labels are fetched via GET /api/v1/i18n/{lang}.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Startup") {
                Toggle("Start engine automatically on launch", isOn: Binding(
                    get: { model.settings.autoStartEngine },
                    set: { newValue in
                        model.updateSettings { $0.autoStartEngine = newValue }
                    }
                ))
                Text("When off, the engine stays stopped until you press Start Engine.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Toggle("Automatically update upstream at launch", isOn: Binding(
                    get: { model.settings.autoUpdateUpstream },
                    set: { newValue in
                        model.updateSettings { $0.autoUpdateUpstream = newValue }
                    }
                ))
                Text("When off, upstream is only synced if the local tree is missing.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Background") {
                Toggle("Close window to menu bar (close to tray)", isOn: Binding(
                    get: { model.settings.closeToTray },
                    set: { newValue in
                        model.updateSettings { $0.closeToTray = newValue }
                    }
                ))
                Toggle("Hide Dock icon while running in background", isOn: Binding(
                    get: { model.settings.hideDockInBackground },
                    set: { newValue in
                        model.updateSettings { $0.hideDockInBackground = newValue }
                    }
                ))
                Text("When the main window is hidden and close-to-tray is enabled, the app switches to an accessory (menu-bar only) process. App Nap is suppressed while the bridge/scheduler is active.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Profile") {
                LabeledContent("Profile", value: model.paths.profile.rawValue)
                LabeledContent("Bundle", value: model.paths.bundleIdentifier)
                LabeledContent("Data", value: model.paths.dataRoot.path)
                LabeledContent("Bridge port", value: "\(model.runtimeInfo?.port ?? model.settings.port)")
            }
        }
        .formStyle(.grouped)
        .textSelection(.enabled)
    }

    // MARK: Engine & OCR

    private var enginePage: some View {
        Form {
            Section("Bridge") {
                LabeledContent("Port") {
                    HStack(spacing: 8) {
                        TextField("Port", value: Binding(
                            get: { model.settings.port },
                            set: { newValue in
                                model.updateSettings { $0.port = min(max(newValue, 1024), 65535) }
                            }
                        ), format: .number)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 90)
                        Stepper("", value: Binding(
                            get: { model.settings.port },
                            set: { newValue in
                                model.updateSettings { $0.port = min(max(newValue, 1024), 65535) }
                            }
                        ), in: 1024...65535)
                        .labelsHidden()
                    }
                }
                LabeledContent("uv executable") {
                    TextField("Auto-detect (leave empty)", text: Binding(
                        get: { model.settings.uvPath ?? "" },
                        set: { newValue in
                            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
                            model.updateSettings { $0.uvPath = trimmed.isEmpty ? nil : trimmed }
                        }
                    ))
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 300)
                }
                Text("Settings are persisted immediately to state/settings.json. Port, uv path and OCR backend apply on the next engine start.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("OCR Backend") {
                Picker("OCR backend", selection: Binding(
                    get: { model.settings.ocrBackend },
                    set: { newValue in
                        model.updateSettings { $0.ocrBackend = newValue }
                    }
                )) {
                    Text("CPU (cnocr)").tag(OCRBackend.cpu)
                    Text("ANE (CoreML static width)").tag(OCRBackend.ane)
                }
                .pickerStyle(.segmented)
                Text("Saved immediately; passed to the bridge as ALAS_OCR_BACKEND=\(model.settings.ocrBackend.rawValue) on next/restarted engine.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if model.settings.ocrBackend == .ane {
                    if model.aneWeightsAvailable {
                        Label("ANE model weights found at \(model.aneModelPath.path)", systemImage: "checkmark.seal.fill")
                            .font(.caption)
                            .foregroundStyle(.green)
                            .textSelection(.enabled)
                    } else {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("ANE model weights are missing")
                                    .font(.callout.weight(.semibold))
                                    .foregroundStyle(.orange)
                                Text("Expected \(model.aneModelPath.path). The engine will fall back to CPU OCR until the weights are installed under \(model.paths.modelsDir.path)/azur_lane/.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .textSelection(.enabled)
                            }
                        }
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
                    }
                }
                Text("OCR backend is injected into the bridge via ALAS_OCR_BACKEND.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Restart") {
                if model.settingsRequireRestart {
                    HStack(spacing: 10) {
                        Image(systemName: "exclamationmark.arrow.triangle.2.circlepath")
                            .foregroundStyle(.orange)
                        Text("Engine restart required to apply the changed port / uv path / OCR backend.")
                            .font(.callout)
                        Spacer()
                        Button("Restart Engine") {
                            Task { await model.restartEngine() }
                        }
                        .buttonStyle(.glassProminent)
                        .disabled(model.phase.isBusy)
                    }
                } else {
                    LabeledContent("Engine state", value: model.phase.message)
                    HStack {
                        Spacer()
                        Button("Restart Engine Now") {
                            Task { await model.restartEngine() }
                        }
                        .buttonStyle(.glass)
                        .disabled(model.phase.isBusy || (!model.isBridgeRunning && model.phase.isFailed))
                    }
                }
            }
        }
        .formStyle(.grouped)
        .textSelection(.enabled)
    }
}
