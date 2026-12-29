import SwiftUI
import AlasCore

// MARK: - Schema model

struct SchemaMenuGroup: Identifiable {
    let key: String
    let page: String?
    let tasks: [String]
    var id: String { key }
}

struct SchemaFieldSpec: Identifiable {
    let task: String
    let group: String
    let field: String
    let type: String
    let defaultValue: JSONValue
    let options: [JSONValue]
    let valuetype: String?
    let display: String?
    let validate: String?
    let mode: String?

    var key: String { "\(task).\(group).\(field)" }
    var id: String { key }

    var isHidden: Bool { display == "hide" }

    var isReadOnly: Bool {
        if display == "disabled" { return true }
        switch type {
        case "lock", "state", "storage":
            return true
        default:
            return false
        }
    }
}

struct SchemaModel {
    let menus: [SchemaMenuGroup]
    let args: JSONValue

    private static let menuOrder = ["Alas", "Farm", "Event", "EventDaily", "Reward", "DailyMission", "Opsi", "Island", "Tool"]

    init(response: SchemaResponse) {
        var built: [SchemaMenuGroup] = []
        if let menuObject = response.menu.objectValue {
            let known = menuObject.keys.filter { Self.menuOrder.contains($0) }.sorted {
                let lhs = Self.menuOrder.firstIndex(of: $0) ?? Int.max
                let rhs = Self.menuOrder.firstIndex(of: $1) ?? Int.max
                return lhs < rhs
            }
            let unknown = menuObject.keys.filter { !Self.menuOrder.contains($0) }.sorted()
            for key in known + unknown {
                guard let entry = menuObject[key] else { continue }
                let tasks = (entry["tasks"]?.arrayValue ?? []).compactMap { $0.stringValue }
                built.append(SchemaMenuGroup(key: key, page: entry["page"]?.stringValue, tasks: tasks))
            }
        }
        self.menus = built
        self.args = response.args
    }

    func groups(task: String) -> [String] {
        guard let taskObject = args[task]?.objectValue else { return [] }
        return taskObject.keys.sorted()
    }

    func fields(task: String, group: String) -> [SchemaFieldSpec] {
        guard let groupObject = args[task]?[group]?.objectValue else { return [] }
        return groupObject.keys.sorted().compactMap { fieldName in
            guard let spec = groupObject[fieldName]?.objectValue else { return nil }
            let defaultValue = spec["value"] ?? .null
            let options = (spec["option"]?.arrayValue ?? []).filter { !$0.isNull }
            return SchemaFieldSpec(
                task: task,
                group: group,
                field: fieldName,
                type: (spec["type"]?.stringValue ?? "input").lowercased(),
                defaultValue: defaultValue,
                options: options,
                valuetype: spec["valuetype"]?.stringValue,
                display: spec["display"]?.stringValue,
                validate: spec["validate"]?.stringValue,
                mode: spec["mode"]?.stringValue
            )
        }
    }

    func visibleGroups(task: String) -> [String] {
        groups(task: task).filter { group in
            fields(task: task, group: group).contains { !$0.isHidden }
        }
    }
}

enum InputKind {
    case integer
    case float
    case string
}

struct SelectOption: Identifiable {
    let key: String
    let value: JSONValue
    let label: String
    var id: String { key }
}

// MARK: - DynamicSettingsView

struct DynamicSettingsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.locale) private var locale
    @State private var selectedMenuKey: String?
    @State private var selectedTask: String?
    @State private var edits: [String: JSONValue] = [:]
    @State private var textDrafts: [String: String] = [:]
    @State private var parseErrors: [String: String] = [:]
    @State private var validation: ConfigPatchResponse?
    @State private var saveError: String?
    @State private var saveMessage: String?
    @State private var isSaving = false

    private var parsedSchema: SchemaModel? {
        guard let schema = model.schema else { return nil }
        return SchemaModel(response: schema)
    }

    private var isReadOnly: Bool {
        (model.configResponse?.readOnly ?? false) || (model.schema?.readOnly ?? false)
    }

    private var selectedMenu: SchemaMenuGroup? {
        parsedSchema?.menus.first(where: { $0.key == selectedMenuKey })
    }

    private var isToolPage: Bool {
        selectedMenu?.page == "tool" || selectedMenuKey == "Tool"
    }

    var body: some View {
        Group {
            if let schemaModel = parsedSchema {
                if model.instances.isEmpty {
                    missingInstanceState
                } else {
                    content(schemaModel)
                }
            } else if let error = model.schemaError {
                errorState(title: "Could not load task settings", message: error)
            } else if !model.isBridgeRunning {
                offlineState
            } else if model.instances.isEmpty {
                missingInstanceState
            } else {
                loadingState
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: model.settingsDataKey) {
            guard model.isBridgeRunning else { return }
            await model.loadSchemaAndConfig(force: true)
            syncSelection()
        }
        .onChange(of: model.selectedInstance) { _, _ in
            edits.removeAll()
            textDrafts.removeAll()
            parseErrors.removeAll()
            validation = nil
            saveError = nil
            saveMessage = nil
            selectedMenuKey = nil
            selectedTask = nil
        }
    }

    // MARK: Header + columns

    private func content(_ schemaModel: SchemaModel) -> some View {
        VStack(spacing: 0) {
            headerBar(schemaModel)
            Divider()
            if isReadOnly {
                bannerRow(
                    icon: "lock.fill",
                    tint: .orange,
                    message: String(localized: LocalizedStringResource("This instance is read-only (X-Alas-Read-Only). Config edits are disabled.", locale: locale))
                )
            }
            if let saveMessage {
                bannerRow(icon: "checkmark.circle.fill", tint: .green, message: saveMessage)
            }
            if let saveError {
                bannerRow(icon: "exclamationmark.triangle.fill", tint: .red, message: saveError)
            }
            if let validation {
                validationBanner(validation)
            }
            if let configError = model.configError {
                bannerRow(
                    icon: "exclamationmark.triangle.fill",
                    tint: .yellow,
                    message: String(localized: LocalizedStringResource("Config refresh failed: \(configError). Showing schema defaults where values are missing.", locale: locale))
                )
            }
            if model.configIsLoading || model.schemaIsLoading {
                ProgressView()
                    .progressViewStyle(.linear)
                    .controlSize(.small)
            }
            HStack(spacing: 0) {
                taskListColumn(schemaModel)
                Divider()
                formArea(schemaModel)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func headerBar(_ schemaModel: SchemaModel) -> some View {
        HStack(spacing: 12) {
            Picker("Menu", selection: Binding(
                get: { selectedMenuKey ?? "" },
                set: { newKey in
                    selectedMenuKey = newKey
                    selectedTask = schemaModel.menus.first(where: { $0.key == newKey })?.tasks.first
                }
            )) {
                ForEach(schemaModel.menus) { menu in
                    Text(model.localizedMenuName(menu.key)).tag(menu.key)
                }
            }
            .pickerStyle(.menu)
            .frame(width: 180)
            .labelsHidden()

            Text("Instance: \(model.selectedInstance)")
                .font(.callout)
                .foregroundStyle(.secondary)
            if let server = model.schema?.server, !server.isEmpty {
                Text("Server: \(server)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Color.primary.opacity(0.06), in: Capsule())
            }
            Spacer(minLength: 8)
            if !edits.isEmpty {
                Text(edits.count == 1 ? "\(edits.count) unsaved change" : "\(edits.count) unsaved changes")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.orange)
            }
            Button("Revert") {
                edits.removeAll()
                textDrafts.removeAll()
                parseErrors.removeAll()
                validation = nil
                saveError = nil
                saveMessage = nil
            }
            .buttonStyle(.glass)
            .disabled((edits.isEmpty && textDrafts.isEmpty) || isSaving)

            Button {
                Task { await save() }
            } label: {
                HStack(spacing: 6) {
                    if isSaving {
                        ProgressView().controlSize(.small)
                    }
                    Text("Save Changes")
                }
            }
            .buttonStyle(.glassProminent)
            .disabled(edits.isEmpty || !parseErrors.isEmpty || isSaving || isReadOnly)
            .help(saveDisabledReason)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.bar)
    }

    private var saveDisabledReason: String {
        if isReadOnly { return String(localized: LocalizedStringResource("Instance is read-only", locale: locale)) }
        if isSaving { return String(localized: LocalizedStringResource("Saving…", locale: locale)) }
        if !parseErrors.isEmpty { return String(localized: LocalizedStringResource("Fix invalid numeric values first", locale: locale)) }
        if edits.isEmpty { return String(localized: LocalizedStringResource("No changes to save", locale: locale)) }
        return String(localized: LocalizedStringResource("PATCH changed fields to /api/v1/instances/\(model.selectedInstance)/config", locale: locale))
    }

    private func taskListColumn(_ schemaModel: SchemaModel) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if let menu = selectedMenu {
                Text(model.localizedMenuName(menu.key))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 12)
                    .padding(.top, 10)
                    .padding(.bottom, 4)
                if menu.tasks.isEmpty {
                    Text("No tasks in this menu")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .padding(12)
                } else {
                    List(selection: Binding(
                        get: { selectedTask ?? "" },
                        set: { selectedTask = $0 }
                    )) {
                        ForEach(menu.tasks, id: \.self) { task in
                            HStack(spacing: 6) {
                                Text(model.localizedTaskName(task))
                                    .lineLimit(1)
                                Spacer(minLength: 2)
                                if isTaskRunning(task) {
                                    Circle()
                                        .fill(Color.green)
                                        .frame(width: 6, height: 6)
                                        .help("Running")
                                }
                            }
                            .tag(task)
                        }
                    }
                    .listStyle(.sidebar)
                }
            } else {
                Text("No menu entries in schema")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(12)
            }
        }
        .frame(width: 230)
        .frame(maxHeight: .infinity, alignment: .topLeading)
        .background(Color(nsColor: .controlBackgroundColor))
    }

    private func formArea(_ schemaModel: SchemaModel) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 16) {
                if isToolPage, let task = selectedTask {
                    toolControls(task: task)
                }
                if let task = selectedTask {
                    let groups = schemaModel.visibleGroups(task: task)
                    if groups.isEmpty {
                        Text("No configurable fields for \(model.localizedTaskName(task)).")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .padding(.vertical, 24)
                    } else {
                        ForEach(groups, id: \.self) { group in
                            groupSection(schemaModel, task: task, group: group)
                        }
                    }
                } else {
                    Text("Select a task on the left.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 24)
                }
            }
            .padding(18)
            .frame(maxWidth: 1040, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
    }

    private func isTaskRunning(_ task: String) -> Bool {
        guard let instance = model.currentInstance, instance.alive else { return false }
        if let running = instance.runningFunc {
            return running == task
        }
        return task == "Alas" || task == (instance.mod ?? "alas")
    }

    // MARK: Group / field sections

    private func groupSection(_ schemaModel: SchemaModel, task: String, group: String) -> some View {
        let fields = schemaModel.fields(task: task, group: group).filter { !$0.isHidden }
        let info = model.localizedGroupInfo(group)
        let title = info.name ?? group
        return VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.headline)
                if let help = info.help, !help.isEmpty {
                    Text(help)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            VStack(alignment: .leading, spacing: 4) {
                ForEach(fields) { item in
                    fieldRow(item)
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .glassEffect(.regular, in: .rect(cornerRadius: 16))
        }
    }

    @ViewBuilder
    private func fieldRow(_ item: SchemaFieldSpec) -> some View {
        let fieldInfo = model.localizedField(item.group, item.field)
        let label = fieldInfo.name ?? item.field
        let help = fieldInfo.help
        let editable = !isReadOnly && !item.isReadOnly
        let error = fieldError(item)
        VStack(alignment: .leading, spacing: 6) {
            if item.type == "textarea" {
                fieldLabel(label, original: item.field, help: help, locked: !editable, edited: isEdited(item))
                textEditorControl(item, editable: editable)
            } else {
                HStack(alignment: .top, spacing: 16) {
                    fieldLabel(label, original: item.field, help: help, locked: !editable, edited: isEdited(item))
                        .frame(maxWidth: .infinity, alignment: .leading)
                    VStack(alignment: .trailing, spacing: 4) {
                        control(for: item, editable: editable)
                        if item.type == "lock" || item.type == "state" {
                            Text("Managed by ALAS runtime (read-only)")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .frame(minWidth: 220, alignment: .trailing)
                }
            }
            if let error {
                Label(error, systemImage: "exclamationmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            }
        }
        .padding(.vertical, 6)
    }

    @ViewBuilder
    private func fieldLabel(_ label: String, original: String, help: String?, locked: Bool, edited: Bool) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text(label)
                    .font(.callout.weight(.medium))
                if edited {
                    Circle()
                        .fill(Color.orange)
                        .frame(width: 6, height: 6)
                        .help("Modified — not saved yet")
                }
                if locked {
                    Image(systemName: "lock.fill")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .help("Read-only")
                }
            }
            if label != original {
                Text(original)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            if let help, !help.isEmpty {
                Text(help)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(6)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder
    private func control(for item: SchemaFieldSpec, editable: Bool) -> some View {
        switch item.type {
        case "checkbox":
            Toggle("", isOn: Binding(
                get: { currentValue(for: item).boolValue ?? false },
                set: { setEdit(item.key, .bool($0)) }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            .disabled(!editable)
        case "select":
            selectControl(item, editable: editable)
        case "input", "datetime":
            inputControl(item, editable: editable)
        default:
            Text(currentValue(for: item).displayText.isEmpty ? "—" : currentValue(for: item).displayText(locale: locale))
                .font(.callout.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: 320, alignment: .trailing)
        }
    }

    private func selectControl(_ item: SchemaFieldSpec, editable: Bool) -> some View {
        let options = selectOptions(for: item)
        let selectionKey = optionKey(currentValue(for: item))
        return Picker("", selection: Binding(
            get: { selectionKey },
            set: { newKey in
                if let option = options.first(where: { $0.key == newKey }) {
                    setEdit(item.key, option.value)
                }
            }
        )) {
            ForEach(options) { option in
                Text(option.label).tag(option.key)
            }
        }
        .labelsHidden()
        .pickerStyle(.menu)
        .frame(maxWidth: 320)
        .disabled(!editable)
    }

    private func inputControl(_ item: SchemaFieldSpec, editable: Bool) -> some View {
        let kind = inputKind(for: item)
        return HStack(spacing: 6) {
            TextField("", text: textBinding(for: item, kind: kind))
                .textFieldStyle(.roundedBorder)
                .font(.callout.monospaced())
                .frame(width: kind == .string ? 280 : 140)
                .disabled(!editable)
                .help(placeholder(for: item))
            if kind != .string {
                Stepper("", value: stepperBinding(for: item, kind: kind), step: kind == .integer ? 1 : 0.1)
                    .labelsHidden()
                    .disabled(!editable)
            }
        }
    }

    private func textEditorControl(_ item: SchemaFieldSpec, editable: Bool) -> some View {
        TextEditor(text: textBinding(for: item, kind: .string))
            .font(.callout.monospaced())
            .frame(minHeight: 72, maxHeight: 150)
            .padding(2)
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(Color.primary.opacity(0.14))
            )
            .disabled(!editable)
    }

    // MARK: Tool task controls (H2 guard)

    private func toolControls(task: String) -> some View {
        let alive = model.currentInstance?.alive ?? false
        let running = model.runningFunction
        let isThisToolRunning = alive && running == task
        let busy = model.toolActionInFlight != nil
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Label("Tool Task Control", systemImage: "wrench.and.screwdriver")
                    .font(.headline)
                Spacer()
                if let inFlight = model.toolActionInFlight {
                    ProgressView().controlSize(.small)
                    Text(inFlight).font(.caption).foregroundStyle(.secondary)
                }
            }
            HStack(spacing: 10) {
                Text(verbatim: "running_func: \(running ?? "nil")")
                    .font(.callout.monospaced())
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    Task { await model.startTool(function: task) }
                } label: {
                    Label("Start \(task)", systemImage: "play.fill")
                }
                .buttonStyle(.glassProminent)
                .disabled(alive || !model.bridgeReachable || busy)
                .help(alive
                      ? "Another function is already running (running_func = \(running ?? "—")). Stop it first."
                      : "Start tool task \(task)")

                Button {
                    Task { await model.stopTool(function: task) }
                } label: {
                    Label("Stop \(task)", systemImage: "stop.fill")
                }
                .buttonStyle(.glass)
                .disabled(!isThisToolRunning || busy)
                .help(isThisToolRunning
                      ? "Stop tool task \(task)"
                      : "Disabled: running_func is not \(task). Tool stops are guarded so the main scheduler loop is never killed.")
            }
            if let error = model.toolActionError {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            }
            Text("Tool tasks are separate from the main scheduler loop. Stop only sends a func-scoped request when running_func equals this tool; starting the scheduler is blocked while a tool is running.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(.regular, in: .rect(cornerRadius: 16))
    }

    // MARK: Value helpers

    private func baseValue(for item: SchemaFieldSpec) -> JSONValue {
        if let value = model.configResponse?.config[item.task]?[item.group]?[item.field] {
            return value
        }
        return item.defaultValue
    }

    private func currentValue(for item: SchemaFieldSpec) -> JSONValue {
        if let edit = edits[item.key] { return edit }
        return baseValue(for: item)
    }

    private func isEdited(_ item: SchemaFieldSpec) -> Bool {
        edits[item.key] != nil
    }

    private func setEdit(_ key: String, _ value: JSONValue) {
        edits[key] = value
        parseErrors.removeValue(forKey: key)
        validation = nil
        saveError = nil
        saveMessage = nil
    }

    private func fieldError(_ item: SchemaFieldSpec) -> String? {
        if let parse = parseErrors[item.key] { return parse }
        if let response = validation {
            if let message = response.errors[item.key] { return message }
            if response.invalid.contains(item.key) { return String(localized: LocalizedStringResource("Invalid value", locale: locale)) }
        }
        return nil
    }

    private func inputKind(for item: SchemaFieldSpec) -> InputKind {
        if let valuetype = item.valuetype?.lowercased() {
            switch valuetype {
            case "int": return .integer
            case "float": return .float
            case "str", "string": return .string
            default: break
            }
        }
        switch baseValue(for: item) {
        case .int: return .integer
        case .double: return .float
        default: return .string
        }
    }

    private func placeholder(for item: SchemaFieldSpec) -> String {
        if item.type == "datetime" { return item.validate ?? "YYYY-MM-DD HH:MM:SS" }
        if let validate = item.validate, !validate.isEmpty { return validate }
        return ""
    }

    private func displayString(_ value: JSONValue, kind: InputKind) -> String {
        switch value {
        case .null: return ""
        case .string(let text): return text
        case .int(let number): return String(number)
        case .double(let number):
            if kind == .integer { return String(Int(number.rounded())) }
            return String(number)
        case .bool(let flag): return flag ? "true" : "false"
        default: return value.displayText(locale: locale)
        }
    }

    private func textBinding(for item: SchemaFieldSpec, kind: InputKind) -> Binding<String> {
        Binding(
            get: {
                if let draft = textDrafts[item.key] { return draft }
                return displayString(currentValue(for: item), kind: kind)
            },
            set: { newValue in
                handleTextChange(item, kind: kind, newValue: newValue)
            }
        )
    }

    private func handleTextChange(_ item: SchemaFieldSpec, kind: InputKind, newValue: String) {
        textDrafts[item.key] = newValue
        validation = nil
        saveError = nil
        saveMessage = nil
        switch kind {
        case .string:
            if newValue.isEmpty, baseValue(for: item).isNull {
                edits.removeValue(forKey: item.key)
                if textDrafts[item.key] == displayString(baseValue(for: item), kind: kind) {
                    textDrafts.removeValue(forKey: item.key)
                }
            } else {
                edits[item.key] = .string(newValue)
            }
            parseErrors.removeValue(forKey: item.key)
        case .integer:
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                if baseValue(for: item).isNull {
                    edits.removeValue(forKey: item.key)
                    parseErrors.removeValue(forKey: item.key)
                } else {
                    parseErrors[item.key] = String(localized: LocalizedStringResource("Expected an integer", locale: locale))
                }
            } else if let parsed = Int(trimmed) {
                edits[item.key] = .int(parsed)
                parseErrors.removeValue(forKey: item.key)
            } else {
                parseErrors[item.key] = String(localized: LocalizedStringResource("Expected an integer (got \"\(newValue)\")", locale: locale))
            }
        case .float:
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                if baseValue(for: item).isNull {
                    edits.removeValue(forKey: item.key)
                    parseErrors.removeValue(forKey: item.key)
                } else {
                    parseErrors[item.key] = String(localized: LocalizedStringResource("Expected a number", locale: locale))
                }
            } else if let parsed = Double(trimmed) {
                edits[item.key] = .double(parsed)
                parseErrors.removeValue(forKey: item.key)
            } else {
                parseErrors[item.key] = String(localized: LocalizedStringResource("Expected a number (got \"\(newValue)\")", locale: locale))
            }
        }
    }

    private func stepperBinding(for item: SchemaFieldSpec, kind: InputKind) -> Binding<Double> {
        Binding(
            get: {
                let value = currentValue(for: item)
                if kind == .integer { return Double(value.intValue ?? 0) }
                return value.doubleValue ?? 0
            },
            set: { newValue in
                if kind == .integer {
                    edits[item.key] = .int(Int(newValue.rounded()))
                } else {
                    edits[item.key] = .double((newValue * 1000).rounded() / 1000)
                }
                textDrafts.removeValue(forKey: item.key)
                parseErrors.removeValue(forKey: item.key)
                validation = nil
                saveError = nil
                saveMessage = nil
            }
        )
    }

    // MARK: Select helpers

    private func optionKey(_ value: JSONValue) -> String {
        switch value {
        case .string(let text): return "s:\(text)"
        case .int(let number): return "i:\(number)"
        case .double(let number): return "d:\(number)"
        case .bool(let flag): return "b:\(flag ? 1 : 0)"
        case .null: return "n:"
        default: return "j:\(value.displayText)"
        }
    }

    private func selectOptions(for item: SchemaFieldSpec) -> [SelectOption] {
        var seen = Set<String>()
        var result: [SelectOption] = []
        for option in item.options {
            let key = optionKey(option)
            guard !seen.contains(key) else { continue }
            seen.insert(key)
            result.append(SelectOption(key: key, value: option, label: optionLabel(item, option)))
        }
        let current = currentValue(for: item)
        let currentKey = optionKey(current)
        if !seen.contains(currentKey) {
            let label = current.isNull ? String(localized: LocalizedStringResource("(none)", locale: locale)) : optionLabel(item, current)
            result.append(SelectOption(key: currentKey, value: current, label: label))
        }
        return result
    }

    private func optionLabel(_ item: SchemaFieldSpec, _ value: JSONValue) -> String {
        if value.isNull { return String(localized: LocalizedStringResource("(none)", locale: locale)) }
        let candidates: [String]
        switch value {
        case .string(let text): candidates = [text]
        case .int(let number): candidates = [String(number)]
        case .double(let number): candidates = [String(number)]
        case .bool(let flag): candidates = flag ? ["true", "True"] : ["false", "False"]
        default: candidates = []
        }
        for key in candidates {
            if let label = model.localizedFieldOption(item.group, item.field, optionKey: key), !label.isEmpty {
                return label
            }
        }
        if case .bool(let flag) = value {
            return flag ? String(localized: LocalizedStringResource("True", locale: locale)) : String(localized: LocalizedStringResource("False", locale: locale))
        }
        return value.displayText(locale: locale)
    }

    // MARK: Save

    private func save() async {
        guard !isSaving else { return }
        if !parseErrors.isEmpty {
            saveError = String(localized: LocalizedStringResource("Fix invalid numeric values before saving.", locale: locale))
            return
        }
        guard !edits.isEmpty else { return }
        let payload = edits
        isSaving = true
        saveError = nil
        saveMessage = nil
        do {
            let response = try await model.patchConfig(payload)
            validation = response
            await model.loadConfig()
            await model.refreshScheduler()
            if response.invalid.isEmpty && response.errors.isEmpty {
                edits.removeAll()
                textDrafts.removeAll()
                parseErrors.removeAll()
                saveMessage = response.valid.count == 1
                    ? String(localized: LocalizedStringResource("Saved \(response.valid.count) field.", locale: locale))
                    : String(localized: LocalizedStringResource("Saved \(response.valid.count) fields.", locale: locale))
            } else {
                for key in response.valid {
                    edits.removeValue(forKey: key)
                    textDrafts.removeValue(forKey: key)
                    parseErrors.removeValue(forKey: key)
                }
                saveMessage = nil
            }
        } catch {
            saveError = AppModel.describe(error)
        }
        isSaving = false
    }

    private func syncSelection() {
        guard let schemaModel = parsedSchema else { return }
        let menus = schemaModel.menus
        if selectedMenuKey == nil || !menus.contains(where: { $0.key == selectedMenuKey }) {
            selectedMenuKey = menus.first(where: { $0.key == "Alas" })?.key ?? menus.first?.key
            selectedTask = nil
        }
        if let menu = menus.first(where: { $0.key == selectedMenuKey }) {
            if selectedTask == nil || !menu.tasks.contains(selectedTask ?? "") {
                selectedTask = menu.tasks.first
            }
        }
    }

    // MARK: Banners & states

    private func bannerRow(icon: String, tint: Color, message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .foregroundStyle(tint)
            Text(message)
                .font(.callout)
                .textSelection(.enabled)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tint.opacity(0.1))
        .overlay(alignment: .bottom) { Divider() }
    }

    private func validationBanner(_ response: ConfigPatchResponse) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if !response.valid.isEmpty {
                Label(response.valid.count == 1 ? "Accepted \(response.valid.count) field." : "Accepted \(response.valid.count) fields.", systemImage: "checkmark.circle.fill")
                    .font(.callout)
                    .foregroundStyle(.green)
            }
            if !response.invalid.isEmpty || !response.errors.isEmpty {
                Label(
                    response.invalid.count == 1 ? "Rejected \(response.invalid.count) field" : "Rejected \(response.invalid.count) fields",
                    systemImage: "xmark.octagon.fill"
                )
                .font(.callout)
                .foregroundStyle(.red)
                let keys = Array(Set(response.invalid).union(response.errors.keys)).sorted()
                ForEach(keys, id: \.self) { key in
                    Text(verbatim: "\(key): \(response.errors[key] ?? String(localized: LocalizedStringResource("invalid value", locale: locale)))")
                        .font(.caption.monospaced())
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background((response.invalid.isEmpty && response.errors.isEmpty ? Color.green : Color.red).opacity(0.08))
        .overlay(alignment: .bottom) { Divider() }
    }

    private var loadingState: some View {
        VStack(spacing: 10) {
            ProgressView()
            Text("Loading schema and config for `\(model.selectedInstance)`…")
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var offlineState: some View {
        VStack(spacing: 12) {
            Image(systemName: "bolt.horizontal.circle")
                .font(.system(size: 40))
                .foregroundStyle(.secondary)
            Text("Engine is not running")
                .font(.title3.weight(.semibold))
            Text("Task settings come from the live bridge (schema + i18n + config). Start the engine to load them.")
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)
            Button {
                Task { await model.startEngine() }
            } label: {
                Label("Start Engine", systemImage: "play.fill")
            }
            .buttonStyle(.glassProminent)
            .disabled(model.phase.isBusy)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var missingInstanceState: some View {
        VStack(spacing: 12) {
            Image(systemName: "tray")
                .font(.system(size: 40))
                .foregroundStyle(.secondary)
            Text("No instance `\(model.selectedInstance)` found")
                .font(.title3.weight(.semibold))
            Text("The bridge reports no configured instances under \(model.paths.configDir.path). Create or import an instance, then refresh.")
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 460)
            HStack(spacing: 10) {
                Button("Refresh") {
                    Task {
                        await model.refreshInstances()
                        await model.loadSchemaAndConfig(force: true)
                    }
                }
                .buttonStyle(.glassProminent)
                Button("Restart Engine") {
                    Task { await model.restartEngine() }
                }
                .buttonStyle(.glass)
                .disabled(model.phase.isBusy)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func errorState(title: LocalizedStringKey, message: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 40))
                .foregroundStyle(.orange)
            Text(title)
                .font(.title3.weight(.semibold))
            Text(message)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .textSelection(.enabled)
                .frame(maxWidth: 480)
            HStack(spacing: 10) {
                Button("Retry") {
                    Task {
                        await model.refreshInstances()
                        await model.loadSchemaAndConfig(force: true)
                        syncSelection()
                    }
                }
                .buttonStyle(.glassProminent)
                if !model.isBridgeRunning {
                    Button("Start Engine") {
                        Task { await model.startEngine() }
                    }
                    .buttonStyle(.glass)
                    .disabled(model.phase.isBusy)
                }
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
