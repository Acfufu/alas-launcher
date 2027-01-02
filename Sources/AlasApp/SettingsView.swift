import SwiftUI
import AppKit
import AlasCore

// MARK: - Settings Categories & Search Metadata

enum SettingsCategory: String, CaseIterable, Identifiable {
    case general
    case appearance
    case engine
    case emulators
    case maintenance
    case notifications
    case diagnostics

    var id: String { rawValue }

    var symbol: String {
        switch self {
        case .general: return "gearshape"
        case .appearance: return "paintbrush"
        case .engine: return "cpu"
        case .emulators: return "display"
        case .maintenance: return "trash"
        case .notifications: return "bell"
        case .diagnostics: return "stethoscope"
        }
    }

    func title(locale: Locale) -> String {
        switch self {
        case .general: return String(localized: LocalizedStringResource("General", locale: locale))
        case .appearance: return String(localized: LocalizedStringResource("Appearance & Companions", locale: locale))
        case .engine: return String(localized: LocalizedStringResource("Engine & OCR", locale: locale))
        case .emulators: return String(localized: LocalizedStringResource("Emulators", locale: locale))
        case .maintenance: return String(localized: LocalizedStringResource("Maintenance & Logs", locale: locale))
        case .notifications: return String(localized: LocalizedStringResource("Notifications & Alerts", locale: locale))
        case .diagnostics: return String(localized: LocalizedStringResource("MCP & Diagnostics", locale: locale))
        }
    }

    var searchKeywords: String {
        switch self {
        case .general:
            return "language chinese english japanese startup auto update tray dock menu bar menubar profile 语言 启动 托盘 后台 菜单栏"
        case .appearance:
            return "appearance light dark liquid glass frosted solid translucency opacity rim glint terminal floating pill notch island widget 外观 深色 浅色 液态玻璃 毛玻璃 纯色 通透度 微光 透明终端 悬浮胶囊 灵动岛 桌面微件"
        case .engine:
            return "bridge port uv ocr cpu ane coreml restart 引擎 端口 重启"
        case .emulators:
            return "emulator avd tier readonly manual selfheal headless windowed quick switch idle restart maaend 模拟器 自愈 无头 空闲重启"
        case .maintenance:
            return "log retention days size limit gb clean 维护 日志 清理 保留"
        case .notifications:
            return "notification alert onepush scheduler death task complete emulator incident 通知 告警 推送"
        case .diagnostics:
            return "mcp server login smappservice shell log failure diagnostic bundle zip crash developer dev resources shortcuts 诊断 快捷方式 开发者"
        }
    }

    func matches(_ query: String, locale: Locale) -> Bool {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        return title(locale: locale).localizedCaseInsensitiveContains(trimmed)
            || searchKeywords.localizedCaseInsensitiveContains(trimmed)
    }
}

// MARK: - FinderX SettingsUI Reusable Building Blocks

struct SettingsSectionCard<Content: View>: View {
    @Environment(\.alasTheme) private var theme
    let title: LocalizedStringKey
    let subtitle: LocalizedStringKey?
    @ViewBuilder let content: () -> Content

    init(
        _ title: LocalizedStringKey,
        subtitle: LocalizedStringKey? = nil,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.title = title
        self.subtitle = subtitle
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                if let subtitle {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(theme.secondaryText)
                }
            }
            .padding(.horizontal, 4)

            AlasOpticalCard(cornerRadius: AlasRadius.card, padding: 14) {
                VStack(alignment: .leading, spacing: 0) {
                    content()
                }
            }
        }
    }
}

struct SettingsControlRow<Control: View>: View {
    @Environment(\.alasTheme) private var theme
    let title: LocalizedStringKey
    let subtitle: LocalizedStringKey?
    @ViewBuilder let control: () -> Control

    init(
        _ title: LocalizedStringKey,
        subtitle: LocalizedStringKey? = nil,
        @ViewBuilder control: @escaping () -> Control
    ) {
        self.title = title
        self.subtitle = subtitle
        self.control = control
    }

    var body: some View {
        HStack(alignment: .center, spacing: 16) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.callout.weight(.medium))
                if let subtitle {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(theme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            control()
        }
        .padding(.vertical, 6)
    }
}

struct SettingsKeyValueRow: View {
    @Environment(\.alasTheme) private var theme
    let title: LocalizedStringKey
    let value: String
    var mono: Bool = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(title)
                .font(.callout)
                .foregroundStyle(theme.secondaryText)
            Spacer(minLength: 8)
            Text(value)
                .font(mono ? .caption.monospaced() : .callout)
                .multilineTextAlignment(.trailing)
                .textSelection(.enabled)
        }
        .padding(.vertical, 5)
    }
}

// MARK: - SettingsView (Fixed Sidebar Split + Live Search + Translucent Backdrop)

struct SettingsView: View {
    private static let sidebarWidth: CGFloat = 215
    private static let headerHeight: CGFloat = 34

    @Environment(AppModel.self) private var model
    @Environment(\.alasTheme) private var theme
    @Environment(\.locale) private var locale

    @State private var selectedCategory: SettingsCategory? = .general
    @State private var searchQuery = ""
    @State private var settingsWindow: NSWindow?

    private var visibleCategories: [SettingsCategory] {
        SettingsCategory.allCases.filter { $0.matches(searchQuery, locale: locale) }
    }

    private var activeCategory: SettingsCategory {
        selectedCategory ?? visibleCategories.first ?? .general
    }

    private var activeCategoryTitle: String {
        activeCategory.title(locale: locale)
    }

    private var sidebarBackdropTint: Color {
        if !theme.isTranslucentBackdrop {
            return theme.isDark
                ? Color.white.opacity(0.03)
                : Color.black.opacity(0.025)
        }
        return theme.isDark
            ? Color.black.opacity(0.16)
            : Color.white.opacity(0.22)
    }

    var body: some View {
        ZStack {
            AlasBackdropView()
                .ignoresSafeArea()

            HStack(spacing: 0) {
                sidebarPane
                    .frame(width: Self.sidebarWidth)
                    .frame(maxHeight: .infinity)
                    .background(sidebarBackdropTint)

                Rectangle()
                    .fill(theme.cardBorder)
                    .frame(width: 1)

                detailPane
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .ignoresSafeArea(.container, edges: .top)
        }
        .navigationTitle(activeCategoryTitle)
        .frame(minWidth: 760, minHeight: 540)
        .background(
            WindowAccessor { window in
                settingsWindow = window
                configureSettingsWindow(window)
            }
        )
        .onChange(of: model.settings.appearanceMode) { _, _ in
            if let settingsWindow { configureSettingsWindow(settingsWindow) }
        }
        .onChange(of: model.settings.backgroundMaterial) { _, _ in
            if let settingsWindow { configureSettingsWindow(settingsWindow) }
        }
        .onChange(of: activeCategory) { _, _ in
            settingsWindow?.title = activeCategoryTitle
        }
        .onChange(of: locale) { _, _ in
            settingsWindow?.title = activeCategoryTitle
        }
        .onChange(of: searchQuery) { _, _ in
            if let current = selectedCategory, !visibleCategories.contains(current) {
                selectedCategory = visibleCategories.first
            } else if selectedCategory == nil {
                selectedCategory = visibleCategories.first
            }
        }
    }

    private var sidebarPane: some View {
        VStack(spacing: 8) {
            Color.clear
                .frame(height: Self.headerHeight)
                .allowsHitTesting(false)

            searchBar
                .padding(.horizontal, 12)

            List(selection: $selectedCategory) {
                ForEach(visibleCategories) { category in
                    Label(category.title(locale: locale), systemImage: category.symbol)
                        .tag(category)
                }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
        }
    }

    private var detailPane: some View {
        VStack(spacing: 0) {
            Text(activeCategoryTitle)
                .font(.headline)
                .lineLimit(1)
                .frame(maxWidth: .infinity)
                .frame(height: Self.headerHeight)
                .allowsHitTesting(false)

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    detailPage
                }
                .padding(.horizontal, 20)
                .padding(.top, 10)
                .padding(.bottom, 20)
                .frame(maxWidth: 740, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .topLeading)
            }
            .scrollEdgeEffectStyle(.soft, for: .top)
        }
    }

    private func configureSettingsWindow(_ window: NSWindow) {
        AlasWindowChromeConfigurator.apply(
            to: window,
            appearanceMode: model.settings.appearanceMode,
            material: model.settings.backgroundMaterial
        )
        if window.titleVisibility != .hidden {
            window.titleVisibility = .hidden
        }
        if window.toolbar != nil {
            window.toolbar = nil
        }
        if window.minSize != NSSize(width: 760, height: 540) {
            window.minSize = NSSize(width: 760, height: 540)
        }
        if window.frameAutosaveName != "AlasSettingsWindow" {
            window.setFrameAutosaveName("AlasSettingsWindow")
        }
        if window.isReleasedWhenClosed {
            window.isReleasedWhenClosed = false
        }
        if window.title != activeCategoryTitle {
            window.title = activeCategoryTitle
        }
    }

    private var searchBar: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.caption)
                .foregroundStyle(theme.secondaryText)
            TextField("Search settings…", text: $searchQuery)
                .textFieldStyle(.plain)
                .font(.callout)
            if !searchQuery.isEmpty {
                Button {
                    searchQuery = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(theme.secondaryText)
                }
                .buttonStyle(.borderless)
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5.5)
        .background(theme.nestedSurfaceFill, in: Capsule())
        .overlay {
            Capsule().strokeBorder(theme.cardBorder, lineWidth: 0.75)
        }
    }

    @ViewBuilder
    private var detailPage: some View {
        switch activeCategory {
        case .general:
            generalPage
        case .appearance:
            appearancePage
        case .engine:
            enginePage
        case .emulators:
            EmulatorSettingsPage()
        case .maintenance:
            MaintenanceSettingsPage()
        case .notifications:
            NotificationsSettingsPage()
        case .diagnostics:
            DiagnosticsSettingsPage()
        }
    }

    // MARK: General

    private var generalPage: some View {
        VStack(alignment: .leading, spacing: 18) {
            SettingsSectionCard("Appearance & Language") {
                SettingsControlRow(
                    "Language",
                    subtitle: "Sets the language for the app interface and task/setting labels. Task labels are fetched via GET /api/v1/i18n/{lang}."
                ) {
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
                    .labelsHidden()
                    .frame(width: 230)
                }
            }

            SettingsSectionCard("Startup") {
                SettingsControlRow(
                    "Start engine automatically on launch",
                    subtitle: "When off, the engine stays stopped until you press Start Engine."
                ) {
                    Toggle("", isOn: Binding(
                        get: { model.settings.autoStartEngine },
                        set: { newValue in model.updateSettings { $0.autoStartEngine = newValue } }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                }
                AlasSoftSeparator().padding(.vertical, 6)
                SettingsControlRow(
                    "Automatically update upstream at launch",
                    subtitle: "When off, upstream is only synced if the local tree is missing."
                ) {
                    Toggle("", isOn: Binding(
                        get: { model.settings.autoUpdateUpstream },
                        set: { newValue in model.updateSettings { $0.autoUpdateUpstream = newValue } }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                }
            }

            SettingsSectionCard(
                "Background",
                subtitle: "When the main window is hidden and close-to-tray is enabled, the app switches to an accessory (menu-bar only) process. App Nap is suppressed while the bridge/scheduler is active."
            ) {
                SettingsControlRow("Close window to menu bar (close to tray)") {
                    Toggle("", isOn: Binding(
                        get: { model.settings.closeToTray },
                        set: { newValue in model.updateSettings { $0.closeToTray = newValue } }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                }
                AlasSoftSeparator().padding(.vertical, 6)
                SettingsControlRow("Hide Dock icon while running in background") {
                    Toggle("", isOn: Binding(
                        get: { model.settings.hideDockInBackground },
                        set: { newValue in model.updateSettings { $0.hideDockInBackground = newValue } }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                }
                AlasSoftSeparator().padding(.vertical, 6)
                SettingsControlRow(
                    "Show menu bar icon",
                    subtitle: "Hide the menu bar icon when using the Dynamic Island. Re-enable it in Settings via the Dynamic Island Control Center or by reopening Alas."
                ) {
                    Toggle("", isOn: Binding(
                        get: { model.settings.showMenuBarIcon },
                        set: { newValue in model.updateSettings { $0.showMenuBarIcon = newValue } }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                }
                if !model.settings.showMenuBarIcon && !model.settings.notchIslandHUDEnabled {
                    AlasAlertBanner(
                        symbol: "info.circle.fill",
                        tone: .warning,
                        message: String(localized: LocalizedStringResource(
                            "Dynamic Island is off. Reopen Alas from Applications or Spotlight to show the main window and access Settings.",
                            locale: locale
                        ))
                    )
                    .padding(.top, 6)
                }
            }

            SettingsSectionCard("Profile") {
                SettingsKeyValueRow(title: "Profile", value: model.paths.profile.rawValue, mono: true)
                AlasSoftSeparator().padding(.vertical, 4)
                SettingsKeyValueRow(title: "Bundle", value: model.paths.bundleIdentifier, mono: true)
                AlasSoftSeparator().padding(.vertical, 4)
                SettingsKeyValueRow(title: "Data", value: model.paths.dataRoot.path, mono: true)
                AlasSoftSeparator().padding(.vertical, 4)
                SettingsKeyValueRow(title: "Bridge port", value: "\(model.runtimeInfo?.port ?? model.settings.port)", mono: true)
            }
        }
    }

    // MARK: Appearance & Companions

    private var appearancePage: some View {
        VStack(alignment: .leading, spacing: 18) {
            SettingsSectionCard("Theme & Material") {
                SettingsControlRow("Appearance") {
                    Picker("Appearance", selection: Binding(
                        get: { model.settings.appearanceMode },
                        set: { model.setAppearanceMode($0) }
                    )) {
                        ForEach(AppAppearanceMode.allCases, id: \.self) { mode in
                            Text(mode.localizedTitle(locale: locale)).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 260)
                }

                AlasSoftSeparator().padding(.vertical, 6)

                SettingsControlRow(
                    "Window backdrop material",
                    subtitle: "Automatically falls back to Solid when macOS Reduce Transparency is enabled."
                ) {
                    Picker("Window backdrop material", selection: Binding(
                        get: { model.settings.backgroundMaterial },
                        set: { model.setBackgroundMaterial($0) }
                    )) {
                        ForEach(AppBackgroundMaterial.allCases, id: \.self) { material in
                            Text(material.localizedTitle(locale: locale)).tag(material)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 280)
                }

                AlasSoftSeparator().padding(.vertical, 6)

                SettingsControlRow(
                    "Glass translucency",
                    subtitle: "Adjusts how strongly desktop wallpaper color breathes through Liquid Glass and Frosted Glass backdrops."
                ) {
                    HStack(spacing: 8) {
                        Slider(
                            value: Binding(
                                get: { model.settings.glassTranslucency },
                                set: { newValue in
                                    model.updateSettings { $0.glassTranslucency = DesignMath.clampTranslucency(newValue) }
                                }
                            ),
                            in: DesignMath.minTranslucency...DesignMath.maxTranslucency
                        )
                        .frame(width: 150)
                        .disabled(model.settings.backgroundMaterial == .solid)
                        Text(verbatim: "\(Int((model.settings.glassTranslucency * 100).rounded()))%")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(theme.secondaryText)
                            .frame(width: 36, alignment: .trailing)
                    }
                }

                AlasSoftSeparator().padding(.vertical, 6)

                SettingsControlRow(
                    "Specular rim glint",
                    subtitle: "Subtle radial highlight following the pointer near card rims. Automatically sleeps on idle, resize, inactive windows, or Reduce Motion."
                ) {
                    Toggle("", isOn: Binding(
                        get: { model.settings.rimGlintEnabled },
                        set: { newValue in model.updateSettings { $0.rimGlintEnabled = newValue } }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .disabled(model.settings.backgroundMaterial == .solid)
                }
            }

            SettingsSectionCard("Log Terminal Canvas") {
                SettingsControlRow(
                    "Translucent terminal background",
                    subtitle: "Lets the Log Terminal canvas blend subtly with the window backdrop instead of using a high-opacity surface."
                ) {
                    Toggle("", isOn: Binding(
                        get: { model.settings.terminalTranslucentBackground },
                        set: { newValue in model.updateSettings { $0.terminalTranslucentBackground = newValue } }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .disabled(model.settings.backgroundMaterial == .solid)
                }
                AlasSoftSeparator().padding(.vertical, 6)
                SettingsControlRow(
                    "Force dark terminal surface",
                    subtitle: "Keeps the Log Terminal on a dark canvas in Light mode for stronger ANSI color contrast."
                ) {
                    Toggle("", isOn: Binding(
                        get: { model.settings.terminalForceDarkSurface },
                        set: { newValue in model.updateSettings { $0.terminalForceDarkSurface = newValue } }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                }
            }

            SettingsSectionCard(
                "Desktop Companions",
                subtitle: "Independent non-activating floating panels with layered Z-Order. All start off by default and work across multiple displays without stealing focus."
            ) {
                SettingsControlRow(
                    "Floating Status Pill (HUD)",
                    subtitle: "Draggable always-on-top glass pill showing live task state; hover or click to expand mini controls and 1 fps emulator preview."
                ) {
                    Toggle("", isOn: Binding(
                        get: { model.settings.floatingStatusPillEnabled },
                        set: { newValue in model.updateSettings { $0.floatingStatusPillEnabled = newValue } }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                }
                AlasSoftSeparator().padding(.vertical, 6)
                SettingsControlRow(
                    "Notch Dynamic Island HUD",
                    subtitle: "Built-in MacBook notch HUD that stays invisible when idle, extends ears on activity, peeks on hover, and opens a detached Control Center on click."
                ) {
                    Toggle("", isOn: Binding(
                        get: { model.settings.notchIslandHUDEnabled },
                        set: { newValue in model.updateSettings { $0.notchIslandHUDEnabled = newValue } }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                }
                if model.settings.notchIslandHUDEnabled {
                    AlasSoftSeparator().padding(.vertical, 6)
                    SettingsControlRow(
                        "Expand on notch hover",
                        subtitle: "Dwell 0.20s over the built-in MacBook notch to peek status. When off, click the notch or wait for alerts."
                    ) {
                        Toggle("", isOn: Binding(
                            get: { model.settings.notchIslandHoverEnabled },
                            set: { newValue in model.updateSettings { $0.notchIslandHoverEnabled = newValue } }
                        ))
                        .labelsHidden()
                        .toggleStyle(.switch)
                    }
                }
                AlasSoftSeparator().padding(.vertical, 6)
                SettingsControlRow(
                    "Desktop Glass Widget",
                    subtitle: "Wallpaper-layer translucent status card beneath normal app windows showing progress and upcoming tasks."
                ) {
                    Toggle("", isOn: Binding(
                        get: { model.settings.desktopWidgetEnabled },
                        set: { newValue in model.updateSettings { $0.desktopWidgetEnabled = newValue } }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                }
                AlasSoftSeparator().padding(.vertical, 6)
                HStack {
                    Spacer()
                    Button("Reset Panel Positions") {
                        NotificationCenter.default.post(name: .alasResetCompanionPositions, object: nil)
                    }
                    .buttonStyle(.glass)
                    .controlSize(.small)
                }
                .padding(.top, 4)
            }
        }
    }

    // MARK: Engine & OCR

    private var enginePage: some View {
        VStack(alignment: .leading, spacing: 18) {
            SettingsSectionCard(
                "Bridge",
                subtitle: "Settings are persisted immediately to state/settings.json. Port, uv path and OCR backend apply on the next engine start."
            ) {
                SettingsControlRow("Port") {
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
                AlasSoftSeparator().padding(.vertical, 6)
                SettingsControlRow("uv executable") {
                    TextField("Auto-detect (leave empty)", text: Binding(
                        get: { model.settings.uvPath ?? "" },
                        set: { newValue in
                            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
                            model.updateSettings { $0.uvPath = trimmed.isEmpty ? nil : trimmed }
                        }
                    ))
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 280)
                }
            }

            SettingsSectionCard(
                "OCR Backend",
                subtitle: "OCR backend is injected into the bridge via ALAS_OCR_BACKEND."
            ) {
                SettingsControlRow("OCR backend") {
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
                    .labelsHidden()
                    .frame(width: 280)
                }
                Text("Saved immediately; passed to the bridge as ALAS_OCR_BACKEND=\(model.settings.ocrBackend.rawValue) on next/restarted engine.")
                    .font(.caption)
                    .foregroundStyle(theme.secondaryText)
                    .padding(.top, 4)

                if model.settings.ocrBackend == .ane {
                    if model.aneWeightsAvailable {
                        Label("ANE model weights found at \(model.aneModelPath.path)", systemImage: "checkmark.seal.fill")
                            .font(.caption)
                            .foregroundStyle(theme.semanticText(.success))
                            .textSelection(.enabled)
                            .padding(.top, 6)
                    } else {
                        AlasAlertBanner(
                            symbol: "exclamationmark.triangle.fill",
                            tone: .warning,
                            message: String(localized: LocalizedStringResource(
                                "ANE model weights are missing — Expected \(model.aneModelPath.path). The engine will fall back to CPU OCR until the weights are installed under \(model.paths.modelsDir.path)/azur_lane/.",
                                locale: locale
                            ))
                        )
                        .padding(.top, 8)
                    }
                }
            }

            SettingsSectionCard("Restart") {
                if model.settingsRequireRestart {
                    AlasAlertBanner(
                        symbol: "exclamationmark.arrow.triangle.2.circlepath",
                        tone: .warning,
                        message: String(localized: LocalizedStringResource(
                            "Engine restart required to apply the changed port / uv path / OCR backend.",
                            locale: locale
                        ))
                    ) {
                        Button("Restart Engine") {
                            Task { await model.restartEngine() }
                        }
                        .buttonStyle(.glassProminent)
                        .controlSize(.small)
                        .disabled(model.phase.isBusy)
                    }
                } else {
                    SettingsKeyValueRow(title: "Engine state", value: model.phase.message)
                    HStack {
                        Spacer()
                        Button("Restart Engine Now") {
                            Task { await model.restartEngine() }
                        }
                        .buttonStyle(.glass)
                        .controlSize(.small)
                        .disabled(model.phase.isBusy || (!model.isBridgeRunning && model.phase.isFailed))
                    }
                    .padding(.top, 6)
                }
            }
        }
    }
}

extension Notification.Name {
    static let alasResetCompanionPositions = Notification.Name("moe.taiho.alas.resetCompanionPositions")
}
