import SwiftUI
import AppKit
import UniformTypeIdentifiers
import AlasCore

private struct ImportDraft: Identifiable {
    let id = UUID()
    let suggestedName: String
    let config: [String: JSONValue]
    let sourceURL: URL
}

private struct RenameDraft: Identifiable {
    let id = UUID()
    let target: InstanceSummary
}

struct InstancesView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.locale) private var locale

    @State private var showCreate = false
    @State private var createName = ""
    @State private var createError: String?
    @State private var renameTarget: RenameDraft?
    @State private var renameName = ""
    @State private var renameError: String?
    @State private var deleteTarget: InstanceSummary?
    @State private var importDraft: ImportDraft?
    @State private var importTargetName = ""
    @State private var importOverwrite = false
    @State private var importClearSerial = true
    @State private var importError: String?
    @State private var statusMessage: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                header
                if let message = statusMessage ?? model.instancesActionMessage {
                    infoBanner(message)
                }
                if let error = model.instancesError {
                    errorBanner(error)
                }
                if model.instances.isEmpty {
                    emptyCard
                } else {
                    VStack(spacing: 12) {
                        ForEach(model.instances, id: \.name) { instance in
                            instanceRow(instance)
                        }
                    }
                }
                hintCard
            }
            .padding(20)
            .frame(maxWidth: 1100, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .task {
            await model.refreshInstances()
        }
        .sheet(isPresented: $showCreate) {
            createSheet
        }
        .sheet(item: $renameTarget) { draft in
            renameSheet(draft.target)
        }
        .sheet(item: $importDraft) { draft in
            importSheet(draft)
        }
        .alert(
            "Delete instance \"\(deleteTarget?.name ?? "")\"?",
            isPresented: Binding(
                get: { deleteTarget != nil },
                set: { if !$0 { deleteTarget = nil } }
            ),
            presenting: deleteTarget
        ) { target in
            Button("Delete", role: .destructive) {
                Task {
                    let error = await model.deleteInstance(target.name)
                    if let error {
                        model.instancesError = error
                        statusMessage = nil
                    } else {
                        model.instancesError = nil
                        statusMessage = model.instancesActionMessage
                    }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { target in
            Text("Deletes config/\(target.name).json from the data root. This cannot be undone.")
        }
    }

    // MARK: Header

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Instances")
                    .font(.largeTitle.weight(.semibold))
                Text("Create, rename, delete, import and export instance configs tracked by the bridge")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            HStack(spacing: 8) {
                if model.instancesBusy {
                    ProgressView().controlSize(.small)
                }
                Button {
                    Task {
                        await model.refreshInstances()
                        if let error = model.schedulerError {
                            model.instancesError = error
                        }
                    }
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.glass)
                .help("Reload the instance list from the bridge")

                Button {
                    openImportPanel()
                } label: {
                    Label("Import…", systemImage: "square.and.arrow.down")
                }
                .buttonStyle(.glass)
                .disabled(!model.isBridgeRunning)
                .help("Import a config JSON exported from another install")

                Button {
                    createName = ""
                    createError = nil
                    showCreate = true
                } label: {
                    Label("New Instance", systemImage: "plus")
                }
                .buttonStyle(.glassProminent)
                .disabled(!model.isBridgeRunning)
            }
        }
    }

    // MARK: Rows

    private func instanceRow(_ instance: InstanceSummary) -> some View {
        let isSelected = instance.name == model.selectedInstance
        let isProtected = InstanceNameValidator.isProtected(instance.name)
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Circle()
                    .fill(instance.alive ? Color.green : stateColor(instance.state).opacity(0.55))
                    .frame(width: 9, height: 9)
                Text(instance.name)
                    .font(.title3.weight(.semibold))
                if isSelected {
                    badge("Selected", tint: .accentColor)
                }
                if isProtected {
                    badge("Protected", tint: .orange)
                }
                if let mod = instance.mod, !mod.isEmpty {
                    badge("mod: \(mod)", tint: .secondary)
                }
                Spacer()
                Text(stateLabel(instance.state))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(stateColor(instance.state))
            }

            HStack(alignment: .top, spacing: 18) {
                field(
                    "Alive",
                    instance.alive
                        ? String(localized: LocalizedStringResource("yes", locale: locale))
                        : String(localized: LocalizedStringResource("no", locale: locale))
                )
                field("Running func", instance.runningFunc ?? "—")
                field("PID", instance.pid.map(String.init) ?? "—")
                field("Modified", instance.modified ?? "—", truncate: true)
                Spacer(minLength: 0)
            }

            HStack(spacing: 8) {
                Button {
                    model.selectedInstance = instance.name
                    model.instancesActionMessage = String(localized: LocalizedStringResource("Selected instance \(instance.name)", locale: locale))
                } label: {
                    Label("Use", systemImage: "checkmark.circle")
                }
                .buttonStyle(.glass)
                .disabled(isSelected)

                Button {
                    renameName = instance.name
                    renameError = nil
                    renameTarget = RenameDraft(target: instance)
                } label: {
                    Label("Rename", systemImage: "pencil")
                }
                .buttonStyle(.glass)
                .disabled(isProtected || model.instancesBusy)

                Button {
                    Task {
                        statusMessage = await model.exportInstance(instance.name)
                    }
                } label: {
                    Label("Export…", systemImage: "square.and.arrow.up")
                }
                .buttonStyle(.glass)
                .disabled(!model.isBridgeRunning || model.instancesBusy)

                Button(role: .destructive) {
                    deleteTarget = instance
                } label: {
                    Label("Delete", systemImage: "trash")
                }
                .buttonStyle(.glass)
                .disabled(isProtected || model.instancesBusy)
                .help(isProtected ? "template is hard-protected and cannot be deleted" : "Delete this instance")

                Spacer(minLength: 0)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(.regular, in: .rect(cornerRadius: 18))
        .overlay(
            RoundedRectangle(cornerRadius: 18)
                .strokeBorder(isSelected ? Color.accentColor.opacity(0.45) : Color.clear, lineWidth: 1.5)
        )
    }

    private func badge(_ text: LocalizedStringKey, tint: Color) -> some View {
        Text(text)
            .font(.caption2.weight(.medium))
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(tint.opacity(0.14), in: Capsule())
            .foregroundStyle(tint)
    }

    private func field(_ title: LocalizedStringKey, _ value: String, truncate: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .textCase(.uppercase)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.callout.monospacedDigit())
                .lineLimit(1)
                .truncationMode(truncate ? .middle : .tail)
                .textSelection(.enabled)
        }
    }

    // MARK: Sheets

    private var createSheet: some View {
        let trimmed = InstanceNameValidator.normalized(createName)
        let validation = InstanceNameValidator.issue(in: trimmed)
        return VStack(alignment: .leading, spacing: 14) {
            Text("New Instance")
                .font(.title2.weight(.semibold))
            Text("Creates config/\(trimmed.isEmpty ? "<name>" : trimmed).json from the template config.")
                .font(.caption)
                .foregroundStyle(.secondary)
            TextField("Instance name", text: $createName)
                .textFieldStyle(.roundedBorder)
                .onSubmit { submitCreate() }
            if !trimmed.isEmpty, let validation {
                Label(localizedInstanceNameIssue(validation, locale: locale), systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text(localizedInstanceNameHint(locale: locale))
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let createError {
                errorBanner(createError)
            }
            HStack {
                Spacer()
                Button("Cancel") { showCreate = false }
                    .keyboardShortcut(.cancelAction)
                Button("Create") { submitCreate() }
                    .buttonStyle(.glassProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(trimmed.isEmpty || validation != nil || model.instancesBusy || !model.isBridgeRunning)
            }
        }
        .padding(22)
        .frame(width: 460)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func submitCreate() {
        let trimmed = InstanceNameValidator.normalized(createName)
        if let validation = InstanceNameValidator.issue(in: trimmed) {
            createError = localizedInstanceNameIssue(validation, locale: locale)
            return
        }
        Task {
            let error = await model.createInstance(name: trimmed)
            if let error {
                createError = error
            } else {
                model.instancesError = nil
                statusMessage = model.instancesActionMessage
                showCreate = false
            }
        }
    }

    private func renameSheet(_ target: InstanceSummary) -> some View {
        let trimmed = InstanceNameValidator.normalized(renameName)
        let validation = InstanceNameValidator.issue(in: trimmed)
        return VStack(alignment: .leading, spacing: 14) {
            Text("Rename \"\(target.name)\"")
                .font(.title2.weight(.semibold))
            Text("The engine is stopped and bookkeeping under the old name is dropped.")
                .font(.caption)
                .foregroundStyle(.secondary)
            TextField("New name", text: $renameName)
                .textFieldStyle(.roundedBorder)
                .onSubmit { submitRename(target) }
            if !trimmed.isEmpty, let validation {
                Label(localizedInstanceNameIssue(validation, locale: locale), systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text(localizedInstanceNameHint(locale: locale))
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let renameError {
                errorBanner(renameError)
            }
            HStack {
                Spacer()
                Button("Cancel") { renameTarget = nil }
                    .keyboardShortcut(.cancelAction)
                Button("Rename") { submitRename(target) }
                    .buttonStyle(.glassProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(
                        trimmed.isEmpty || trimmed == target.name || validation != nil
                            || model.instancesBusy || !model.isBridgeRunning
                    )
            }
        }
        .padding(22)
        .frame(width: 460)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func submitRename(_ target: InstanceSummary) {
        let trimmed = InstanceNameValidator.normalized(renameName)
        if let validation = InstanceNameValidator.issue(in: trimmed) {
            renameError = localizedInstanceNameIssue(validation, locale: locale)
            return
        }
        Task {
            let error = await model.renameInstance(target.name, to: trimmed)
            if let error {
                renameError = error
            } else {
                model.instancesError = nil
                statusMessage = model.instancesActionMessage
                renameTarget = nil
            }
        }
    }

    private func importSheet(_ draft: ImportDraft) -> some View {
        let trimmed = InstanceNameValidator.normalized(importTargetName)
        let validation = InstanceNameValidator.issue(in: trimmed)
        return VStack(alignment: .leading, spacing: 14) {
            Text("Import Instance")
                .font(.title2.weight(.semibold))
            Text("Source: \(draft.sourceURL.lastPathComponent) (\(draft.config.count) top-level keys)")
                .font(.caption)
                .foregroundStyle(.secondary)
            TextField("Target instance name", text: $importTargetName)
                .textFieldStyle(.roundedBorder)
            if !trimmed.isEmpty, let validation {
                Label(localizedInstanceNameIssue(validation, locale: locale), systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text(localizedInstanceNameHint(locale: locale))
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Toggle("Overwrite existing instance config", isOn: $importOverwrite)
            Toggle("Clear exported emulator serial (recommended)", isOn: $importClearSerial)
            Text("Clearing the serial prevents the imported config from binding to another machine's emulator.")
                .font(.caption2)
                .foregroundStyle(.secondary)
            if let importError {
                errorBanner(importError)
            }
            HStack {
                Spacer()
                Button("Cancel") { importDraft = nil }
                    .keyboardShortcut(.cancelAction)
                Button("Import") { submitImport(draft) }
                    .buttonStyle(.glassProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(trimmed.isEmpty || validation != nil || model.instancesBusy || !model.isBridgeRunning)
            }
        }
        .padding(22)
        .frame(width: 460)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func submitImport(_ draft: ImportDraft) {
        let trimmed = InstanceNameValidator.normalized(importTargetName)
        if let validation = InstanceNameValidator.issue(in: trimmed) {
            importError = localizedInstanceNameIssue(validation, locale: locale)
            return
        }
        let overwrite = importOverwrite
        let clearSerial = importClearSerial
        Task {
            let error = await model.importInstance(
                name: trimmed,
                config: draft.config,
                overwrite: overwrite,
                clearSerial: clearSerial
            )
            if let error {
                importError = error
            } else {
                model.instancesError = nil
                statusMessage = model.instancesActionMessage
                importDraft = nil
            }
        }
    }

    private func openImportPanel() {
        let panel = NSOpenPanel()
        panel.title = String(localized: LocalizedStringResource("Import instance config JSON", locale: locale))
        panel.allowedContentTypes = [UTType.json]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canCreateDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let data = try Data(contentsOf: url)
            let config = try JSONDecoder().decode([String: JSONValue].self, from: data)
            let stem = url.deletingPathExtension().lastPathComponent
            let suggested = InstanceNameValidator.isProtected(stem) ? "" : stem
            importTargetName = suggested
            importOverwrite = false
            importClearSerial = true
            importError = nil
            importDraft = ImportDraft(suggestedName: suggested, config: config, sourceURL: url)
        } catch {
            model.instancesError =
                String(localized: LocalizedStringResource("Import failed: \(url.lastPathComponent) is not a JSON object config (\(error.localizedDescription))",
                    locale: locale
                ))
        }
    }

    // MARK: Cards & helpers

    private var emptyCard: some View {
        VStack(spacing: 8) {
            Image(systemName: "square.stack.3d.up.slash")
                .font(.largeTitle)
                .foregroundStyle(.secondary)
            Text(model.isBridgeRunning ? "No instances found" : "Bridge offline")
                .font(.headline)
            Text(
                model.isBridgeRunning
                    ? "The bridge did not report any instance configs under config/."
                    : "Start the engine to manage instances; actions are disabled while offline."
            )
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(36)
        .glassEffect(.regular, in: .rect(cornerRadius: 18))
    }

    private var hintCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Instance rules", systemImage: "info.circle")
                .font(.callout.weight(.medium))
            Text(localizedInstanceNameHint(locale: locale))
                .font(.caption)
                .foregroundStyle(.secondary)
            Text("`template` is read-only and hard-protected by both this UI and the bridge (rename/delete are refused with HTTP 403). Export/import round-trips config JSON; import clears the emulator serial by default.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 14))
    }

    private func infoBanner(_ message: String) -> some View {
        Label(message, systemImage: "checkmark.circle.fill")
            .font(.callout)
            .foregroundStyle(.green)
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.green.opacity(0.1), in: RoundedRectangle(cornerRadius: 12))
            .textSelection(.enabled)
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

    private func stateLabel(_ state: Int) -> String {
        switch state {
        case 1: return String(localized: LocalizedStringResource("RUNNING", locale: locale))
        case 2: return String(localized: LocalizedStringResource("IDLE", locale: locale))
        case 3: return String(localized: LocalizedStringResource("ERROR", locale: locale))
        case 4: return String(localized: LocalizedStringResource("UPDATE", locale: locale))
        default: return String(localized: LocalizedStringResource("STATE \(state)", locale: locale))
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


func localizedInstanceNameHint(locale: Locale) -> String {
    String(localized: LocalizedStringResource(
        "Use letters, digits, CJK characters, spaces, - or _. Forbidden: \\ / : * ? \" < > | . and control characters. Max 64 characters; names starting with \"template\" are reserved.",
        locale: locale
    ))
}

func localizedInstanceNameIssue(_ issue: InstanceNameValidator.Issue, locale: Locale) -> String {
    switch issue {
    case .empty:
        return String(localized: LocalizedStringResource("Empty name", locale: locale))
    case .surroundingWhitespace:
        return String(localized: LocalizedStringResource("Name must not have leading or trailing whitespace", locale: locale))
    case .invalidCharacter(let name):
        return String(localized: LocalizedStringResource("Invalid characters in name: \(name)", locale: locale))
    case .invalidName(let name):
        return String(localized: LocalizedStringResource("Invalid instance name: \(name)", locale: locale))
    case .reserved:
        return String(localized: LocalizedStringResource("Reserved name: template", locale: locale))
    case .tooLong:
        return String(localized: LocalizedStringResource("Name too long (max \(InstanceNameValidator.maxNameLength) characters)", locale: locale))
    }
}
