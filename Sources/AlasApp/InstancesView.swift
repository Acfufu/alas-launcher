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
    @Environment(\.alasTheme) private var theme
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
            VStack(alignment: .leading, spacing: AlasSpacing.inset) {
                if let message = statusMessage ?? model.instancesActionMessage {
                    AlasAlertBanner(symbol: "checkmark.circle.fill", tone: .success, message: message)
                }
                if let error = model.instancesError {
                    AlasAlertBanner(symbol: "exclamationmark.triangle.fill", tone: .destructive, message: error)
                }
                if model.instances.isEmpty {
                    emptyCard
                } else {
                    VStack(spacing: AlasSpacing.related) {
                        ForEach(model.instances, id: \.name) { instance in
                            instanceRow(instance)
                        }
                    }
                }
                hintCard
            }
            .padding(AlasSpacing.section)
            .frame(maxWidth: 1120, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .scrollEdgeEffectStyle(.soft, for: .top)
        .task {
            await model.refreshInstances()
            consumePendingToolbarRequests()
        }
        .onChange(of: model.requestCreateInstanceSheet) { _, pending in
            if pending { consumePendingToolbarRequests() }
        }
        .onChange(of: model.requestImportInstancePanel) { _, pending in
            if pending { consumePendingToolbarRequests() }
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

    private func consumePendingToolbarRequests() {
        if model.requestCreateInstanceSheet {
            model.requestCreateInstanceSheet = false
            createName = ""
            createError = nil
            showCreate = true
        }
        if model.requestImportInstancePanel {
            model.requestImportInstancePanel = false
            openImportPanel()
        }
    }

    // MARK: Rows

    private func instanceRow(_ instance: InstanceSummary) -> some View {
        let isSelected = instance.name == model.selectedInstance
        let isProtected = InstanceNameValidator.isProtected(instance.name)
        let stateTone = AlasStatusFormat.stateTone(instance.state)
        return AlasOpticalCard(
            cornerRadius: AlasRadius.card,
            padding: 16,
            isFocused: isSelected
        ) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .center, spacing: 10) {
                    Circle()
                        .fill(instance.alive ? theme.semanticDot(.success) : theme.semanticDot(stateTone))
                        .frame(width: 9, height: 9)
                    Text(instance.name)
                        .font(.title3.weight(.semibold))
                    if isSelected {
                        AlasStatusBadge(
                            String(localized: LocalizedStringResource("Selected", locale: locale)),
                            tone: .accent
                        )
                    }
                    if isProtected {
                        AlasStatusBadge(
                            String(localized: LocalizedStringResource("Protected", locale: locale)),
                            tone: .warning,
                            symbol: "lock.fill"
                        )
                    }
                    if let mod = instance.mod, !mod.isEmpty {
                        AlasStatusBadge("mod: \(mod)", tone: .neutral)
                    }
                    Spacer()
                    AlasStatusBadge(
                        AlasStatusFormat.stateLabel(instance.state, locale: locale),
                        tone: stateTone,
                        showDot: true
                    )
                }

                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: 130), spacing: 14, alignment: .leading)],
                    alignment: .leading,
                    spacing: 8
                ) {
                    field(
                        "Alive",
                        instance.alive
                            ? String(localized: LocalizedStringResource("yes", locale: locale))
                            : String(localized: LocalizedStringResource("no", locale: locale))
                    )
                    field("Running func", instance.runningFunc ?? "—")
                    field("PID", instance.pid.map(String.init) ?? "—")
                    field("Modified", instance.modified ?? "—", truncate: true)
                }

                AlasSoftSeparator()

                HStack(spacing: 8) {
                    AlasGlassControlGroup(spacing: 6) {
                        Button {
                            model.selectInstance(instance.name)
                            model.instancesActionMessage = String(localized: LocalizedStringResource("Selected instance \(instance.name)", locale: locale))
                        } label: {
                            Label("Use", systemImage: "checkmark.circle")
                        }
                        .buttonStyle(.glass)
                        .controlSize(.small)
                        .disabled(isSelected)

                        Button {
                            renameName = instance.name
                            renameError = nil
                            renameTarget = RenameDraft(target: instance)
                        } label: {
                            Label("Rename", systemImage: "pencil")
                        }
                        .buttonStyle(.glass)
                        .controlSize(.small)
                        .disabled(isProtected || model.instancesBusy)

                        Button {
                            Task {
                                statusMessage = await model.exportInstance(instance.name)
                            }
                        } label: {
                            Label("Export…", systemImage: "square.and.arrow.up")
                        }
                        .buttonStyle(.glass)
                        .controlSize(.small)
                        .disabled(!model.isBridgeRunning || model.instancesBusy)

                        Button(role: .destructive) {
                            deleteTarget = instance
                        } label: {
                            Label("Delete", systemImage: "trash")
                        }
                        .buttonStyle(.glass)
                        .controlSize(.small)
                        .disabled(isProtected || model.instancesBusy)
                        .help(isProtected ? "template is hard-protected and cannot be deleted" : "Delete this instance")
                    }

                    Spacer(minLength: 0)
                }
            }
        }
    }

    private func field(_ title: LocalizedStringKey, _ value: String, truncate: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .textCase(.uppercase)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(theme.secondaryText)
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
                .foregroundStyle(theme.secondaryText)
            TextField("Instance name", text: $createName)
                .textFieldStyle(.roundedBorder)
                .onSubmit { submitCreate() }
            if !trimmed.isEmpty, let validation {
                Label(localizedInstanceNameIssue(validation, locale: locale), systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(theme.semanticText(.warning))
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text(localizedInstanceNameHint(locale: locale))
                .font(.caption2)
                .foregroundStyle(theme.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
            if let createError {
                AlasAlertBanner(symbol: "exclamationmark.triangle.fill", tone: .destructive, message: createError)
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
        .background(AlasBackdropView(isFloatingSurface: true))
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
                .foregroundStyle(theme.secondaryText)
            TextField("New name", text: $renameName)
                .textFieldStyle(.roundedBorder)
                .onSubmit { submitRename(target) }
            if !trimmed.isEmpty, let validation {
                Label(localizedInstanceNameIssue(validation, locale: locale), systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(theme.semanticText(.warning))
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text(localizedInstanceNameHint(locale: locale))
                .font(.caption2)
                .foregroundStyle(theme.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
            if let renameError {
                AlasAlertBanner(symbol: "exclamationmark.triangle.fill", tone: .destructive, message: renameError)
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
        .background(AlasBackdropView(isFloatingSurface: true))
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
                .foregroundStyle(theme.secondaryText)
            TextField("Target instance name", text: $importTargetName)
                .textFieldStyle(.roundedBorder)
            if !trimmed.isEmpty, let validation {
                Label(localizedInstanceNameIssue(validation, locale: locale), systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(theme.semanticText(.warning))
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text(localizedInstanceNameHint(locale: locale))
                .font(.caption2)
                .foregroundStyle(theme.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
            Toggle("Overwrite existing instance config", isOn: $importOverwrite)
            Toggle("Clear exported emulator serial (recommended)", isOn: $importClearSerial)
            Text("Clearing the serial prevents the imported config from binding to another machine's emulator.")
                .font(.caption2)
                .foregroundStyle(theme.secondaryText)
            if let importError {
                AlasAlertBanner(symbol: "exclamationmark.triangle.fill", tone: .destructive, message: importError)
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
        .background(AlasBackdropView(isFloatingSurface: true))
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
                String(localized: LocalizedStringResource(
                    "Import failed: \(url.lastPathComponent) is not a JSON object config (\(error.localizedDescription))",
                    locale: locale
                ))
        }
    }

    // MARK: Cards

    private var emptyCard: some View {
        AlasOpticalCard(cornerRadius: AlasRadius.card, padding: 36) {
            VStack(spacing: 8) {
                Image(systemName: "square.stack.3d.up.slash")
                    .font(.largeTitle)
                    .foregroundStyle(theme.secondaryText)
                Text(model.isBridgeRunning ? "No instances found" : "Bridge offline")
                    .font(.headline)
                Text(
                    model.isBridgeRunning
                        ? "The bridge did not report any instance configs under config/."
                        : "Start the engine to manage instances; actions are disabled while offline."
                )
                .font(.caption)
                .foregroundStyle(theme.secondaryText)
            }
            .frame(maxWidth: .infinity)
        }
    }

    private var hintCard: some View {
        AlasOpticalCard(cornerRadius: AlasRadius.card, padding: 14, enablesRimGlint: false) {
            VStack(alignment: .leading, spacing: 6) {
                Label("Instance rules", systemImage: "info.circle")
                    .font(.callout.weight(.semibold))
                Text(localizedInstanceNameHint(locale: locale))
                    .font(.caption)
                    .foregroundStyle(theme.secondaryText)
                Text("`template` is read-only and hard-protected by both this UI and the bridge (rename/delete are refused with HTTP 403). Export/import round-trips config JSON; import clears the emulator serial by default.")
                    .font(.caption)
                    .foregroundStyle(theme.secondaryText)
            }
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
