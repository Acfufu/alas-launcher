import SwiftUI
import AppKit
import AlasCore

enum SidebarSection: String, CaseIterable, Identifiable {
    case overview
    case emulators
    case logs
    case taskSettings
    case instances
    case updates

    var id: String { rawValue }

    func title(locale: Locale) -> String {
        switch self {
        case .overview: return String(localized: LocalizedStringResource("Overview", locale: locale))
        case .emulators: return String(localized: LocalizedStringResource("Emulators", locale: locale))
        case .logs: return String(localized: LocalizedStringResource("Log Terminal", locale: locale))
        case .taskSettings: return String(localized: LocalizedStringResource("Task Settings", locale: locale))
        case .instances: return String(localized: LocalizedStringResource("Instances", locale: locale))
        case .updates: return String(localized: LocalizedStringResource("Updates", locale: locale))
        }
    }

    var systemImage: String {
        switch self {
        case .overview: return "gauge.with.dots.needle.33percent"
        case .emulators: return "display"
        case .logs: return "terminal"
        case .taskSettings: return "slider.horizontal.3"
        case .instances: return "square.stack.3d.up"
        case .updates: return "arrow.triangle.2.circlepath"
        }
    }
}

struct MainWindowView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.alasTheme) private var theme
    @Environment(\.openWindow) private var openWindow
    @Environment(\.locale) private var locale
    @State private var windowCoordinator = WindowCoordinator()

    private var selectionBinding: Binding<SidebarSection?> {
        Binding(
            get: { model.workspaceSplitMode.isSplit ? nil : model.selectedSection },
            set: { newValue in
                if let newValue {
                    if model.workspaceSplitMode.isSplit {
                        model.setWorkspaceSplitMode(.single)
                    }
                    if model.selectedSection == .emulators, newValue != .emulators {
                        model.stopScreenPreview()
                    }
                    model.selectedSection = newValue
                }
            }
        )
    }

    private var activeWindowTitle: String {
        if model.workspaceSplitMode.isSplit {
            return String(localized: LocalizedStringResource("Workspace", locale: locale))
        }
        return model.selectedSection.title(locale: locale)
    }

    var body: some View {
        NavigationSplitView {
            List(selection: selectionBinding) {
                Section("Alas") {
                    ForEach(SidebarSection.allCases) { section in
                        Label(section.title(locale: locale), systemImage: section.systemImage)
                            .tag(section)
                    }
                }
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 190, ideal: 215, max: 260)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                sidebarFooter
            }
        } detail: {
            ZStack {
                AlasBackdropView()
                    .ignoresSafeArea()

                detailContent
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .safeAreaInset(edge: .top, spacing: 0) {
                VStack(spacing: 0) {
                    if model.instances.count > 1 {
                        instanceTabStrip
                    }
                    offlineBanner
                }
            }
        }
        .navigationTitle(activeWindowTitle)
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                contextualToolbarActions
            }
            ToolbarItemGroup(placement: .primaryAction) {
                layoutSwitcherMenu
                appearanceToggleButton
                Button {
                    model.presentPreferences()
                    openWindow(id: "settings")
                    NSApp.activate()
                } label: {
                    Image(systemName: "gearshape")
                }
                .accessibilityLabel("Settings")
                .help("Settings")
            }
        }
        .background(
            WindowAccessor { window in
                windowCoordinator.attach(window: window, model: model)
                windowCoordinator.syncChrome(settings: model.settings)
            }
        )
        .onChange(of: model.settings.appearanceMode) { _, _ in
            windowCoordinator.syncChrome(settings: model.settings)
        }
        .onChange(of: model.settings.backgroundMaterial) { _, _ in
            windowCoordinator.syncChrome(settings: model.settings)
        }
        .onReceive(NotificationCenter.default.publisher(for: .alasShowMainWindow)) { _ in
            revealWindow()
        }
        .onAppear {
            model.windowVisibilityChanged(true)
            windowCoordinator.syncChrome(settings: model.settings)
        }
    }

    // MARK: Detail Content

    @ViewBuilder
    private var detailContent: some View {
        if model.workspaceSplitMode.isSplit {
            WorkspaceSplitView()
        } else {
            switch model.selectedSection {
            case .overview:
                OverviewView()
            case .emulators:
                EmulatorsView()
            case .logs:
                LogTerminalView()
            case .taskSettings:
                DynamicSettingsView()
            case .instances:
                InstancesView()
            case .updates:
                UpdatesView()
            }
        }
    }

    // MARK: FinderX-Style Toolbar Platters

    @ViewBuilder
    private var contextualToolbarActions: some View {
        if model.workspaceSplitMode.isSplit {
            Button {
                Task { await model.manualRefresh() }
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .help("Refresh")
        } else {
            switch model.selectedSection {
            case .overview:
                Button {
                    Task { await model.manualRefresh() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .help("Refresh")

            case .emulators:
                Button {
                    Task { await model.refreshFleet() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .help("Rescan emulator processes and adb state (read-only)")

            case .logs:
                Button {
                    model.clearCurrentLogView()
                } label: {
                    Image(systemName: "trash")
                }
                .help("Clear the log view buffer")

            case .instances:
                Button {
                    Task { await model.refreshInstances() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .help("Reload the instance list from the bridge")

                Button {
                    model.requestImportInstancePanel = true
                } label: {
                    Image(systemName: "square.and.arrow.down")
                }
                .disabled(!model.isBridgeRunning)
                .help("Import a config JSON exported from another install")

                Button {
                    model.requestCreateInstanceSheet = true
                } label: {
                    Image(systemName: "plus")
                }
                .disabled(!model.isBridgeRunning)
                .help("New Instance")

            case .updates:
                Button {
                    Task { await model.runManualUpdate() }
                } label: {
                    if model.isSyncing {
                        ProgressView().controlSize(.small)
                    } else {
                        Label("Update Now", systemImage: "arrow.triangle.2.circlepath")
                    }
                }
                .disabled(model.isSyncing || model.phase.isBusy)
                .help(model.phase.isBusy ? "Wait for the engine to finish starting" : "Pull upstream, apply patches and restart the bridge")

            case .taskSettings:
                Button {
                    Task {
                        await model.refreshInstances()
                        await model.loadSchemaAndConfig(force: true)
                    }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .disabled(!model.isBridgeRunning)
                .help("Refresh")
            }
        }
    }

    private var layoutSwitcherMenu: some View {
        Menu {
            ForEach(WorkspaceSplitMode.allCases, id: \.self) { mode in
                Button {
                    model.setWorkspaceSplitMode(mode)
                } label: {
                    Label(splitModeTitle(mode), systemImage: splitModeSymbol(mode))
                }
            }
        } label: {
            Image(systemName: splitModeSymbol(model.workspaceSplitMode))
        }
        .help("Workspace Layout")
    }

    private var appearanceToggleButton: some View {
        Button {
            model.cycleAppearanceMode()
        } label: {
            Image(systemName: model.settings.appearanceMode.symbolName)
        }
        .help(
            String(
                format: String(localized: LocalizedStringResource("Appearance: %@", locale: locale)),
                model.settings.appearanceMode.localizedTitle(locale: locale)
            )
        )
    }

    private func splitModeTitle(_ mode: WorkspaceSplitMode) -> String {
        switch mode {
        case .single: return String(localized: LocalizedStringResource("Single Pane", locale: locale))
        case .dualHorizontal: return String(localized: LocalizedStringResource("2-Pane Split", locale: locale))
        case .tripleMasterDetail: return String(localized: LocalizedStringResource("3-Pane Workspace", locale: locale))
        case .quadGrid: return String(localized: LocalizedStringResource("4-Pane Grid", locale: locale))
        }
    }

    private func splitModeSymbol(_ mode: WorkspaceSplitMode) -> String {
        switch mode {
        case .single: return "rectangle"
        case .dualHorizontal: return "rectangle.split.2x1"
        case .tripleMasterDetail: return "rectangle.split.3x1"
        case .quadGrid: return "square.grid.2x2"
        }
    }

    // MARK: FinderX-Style Horizontal Instance Tab Strip

    private var instanceTabStrip: some View {
        HStack(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(model.instances, id: \.name) { instance in
                        let isSelected = instance.name == model.selectedInstance
                        let dotTone: AlasSemanticTone = instance.alive
                            ? .success
                            : AlasStatusFormat.stateTone(instance.state)
                        Button {
                            model.selectInstance(instance.name)
                        } label: {
                            HStack(spacing: 6) {
                                Circle()
                                    .fill(theme.semanticDot(dotTone))
                                    .frame(width: 7, height: 7)
                                Text(instance.name)
                                    .font(.caption.weight(isSelected ? .semibold : .medium))
                                    .lineLimit(1)
                                if let running = instance.runningFunc, instance.alive, !running.isEmpty {
                                    Text(running)
                                        .font(.caption2)
                                        .foregroundStyle(isSelected ? Color.white.opacity(0.85) : theme.secondaryText)
                                        .lineLimit(1)
                                }
                            }
                            .foregroundStyle(isSelected ? Color.white : .primary)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 5)
                            .background(
                                isSelected ? Color.accentColor : theme.cardFill,
                                in: Capsule()
                            )
                            .overlay {
                                Capsule().strokeBorder(
                                    isSelected ? Color.accentColor.opacity(0.35) : theme.cardBorder,
                                    lineWidth: 0.75
                                )
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            Button {
                model.setWorkspaceSplitMode(.single)
                model.selectedSection = .instances
                model.requestCreateInstanceSheet = true
            } label: {
                Image(systemName: "plus")
                    .font(.caption.weight(.semibold))
                    .frame(width: 24, height: 24)
                    .background(theme.cardFill, in: Circle())
                    .overlay {
                        Circle().strokeBorder(theme.cardBorder, lineWidth: 0.75)
                    }
            }
            .buttonStyle(.plain)
            .disabled(!model.isBridgeRunning)
            .help("New Instance")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 7)
        .overlay(alignment: .bottom) {
            AlasSoftSeparator()
        }
    }

    // MARK: Sidebar Footer

    private var sidebarFooter: some View {
        AlasOpticalCard(cornerRadius: AlasRadius.card, padding: 11, enablesRimGlint: false) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 7) {
                    Circle()
                        .fill(theme.semanticDot(statusTone))
                        .frame(width: 7.5, height: 7.5)
                    Text(model.menuBarStatusTitle)
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    if model.phase.isBusy {
                        ProgressView()
                            .controlSize(.mini)
                    }
                }
                Text("OCR: \(model.ocrBackendLabel) · port \(model.runtimeInfo?.port ?? model.settings.port)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(theme.secondaryText)
                Text(model.paths.dataRoot.path)
                    .font(.caption2)
                    .foregroundStyle(theme.tertiaryText)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(model.paths.dataRoot.path)
            }
        }
        .padding(10)
    }

    private var statusTone: AlasSemanticTone {
        if model.phase.isBusy { return .accent }
        if model.phase.isFailed { return .warning }
        if model.isMainLoopRunning { return .success }
        if model.isBridgeRunning && model.bridgeReachable { return .info }
        return .neutral
    }

    // MARK: Offline / Connection Banner

    @ViewBuilder
    private var offlineBanner: some View {
        if let message = model.connectionBannerMessage {
            HStack(spacing: 10) {
                Image(systemName: bannerSymbol)
                    .foregroundStyle(theme.semanticText(bannerTone))
                Text(message)
                    .font(.callout)
                    .lineLimit(2)
                    .textSelection(.enabled)
                Spacer(minLength: 8)
                if model.phase.isBusy {
                    ProgressView()
                        .controlSize(.small)
                } else if !model.isBridgeRunning {
                    Button(model.phase.isFailed ? "Retry" : "Start Engine") {
                        Task { await model.startEngine() }
                    }
                    .buttonStyle(.glassProminent)
                    .controlSize(.small)
                    .disabled(model.phase.isBusy)
                } else if model.settingsRequireRestart {
                    Button("Restart Engine") {
                        Task { await model.restartEngine() }
                    }
                    .buttonStyle(.glass)
                    .controlSize(.small)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(theme.semanticFill(bannerTone))
            .overlay(alignment: .bottom) {
                AlasSoftSeparator()
            }
        }
    }

    private var bannerSymbol: String {
        if model.phase.isBusy { return "hourglass" }
        if model.phase.isFailed { return "exclamationmark.triangle.fill" }
        if model.isBridgeRunning, case .reconnecting = model.connectionState { return "wifi.exclamationmark" }
        if model.isBridgeRunning, case .connecting = model.connectionState { return "wifi" }
        if model.isBridgeRunning { return "wifi.slash" }
        return "info.circle"
    }

    private var bannerTone: AlasSemanticTone {
        if model.phase.isFailed { return .warning }
        if model.isBridgeRunning { return .warning }
        return .neutral
    }

    private func revealWindow() {
        if let window = windowCoordinator.window {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate()
        } else {
            openWindow(id: "main")
        }
    }
}

// MARK: - Window access / delegate

@MainActor
final class WindowCoordinator {
    weak var window: NSWindow?
    private var attached = false
    private let delegate = MainWindowDelegate()

    func attach(window: NSWindow, model: AppModel) {
        guard !attached || self.window !== window else { return }
        attached = true
        self.window = window
        delegate.model = model
        window.delegate = delegate
        window.title = "Alas"
        window.setFrameAutosaveName("AlasMainWindow")
        window.minSize = NSSize(width: 920, height: 600)
        window.isReleasedWhenClosed = false
        syncChrome(settings: model.settings)
        model.windowVisibilityChanged(window.isVisible)
    }

    func syncChrome(settings: AppSettings) {
        guard let window else { return }
        AlasWindowChromeConfigurator.apply(
            to: window,
            appearanceMode: settings.appearanceMode,
            material: settings.backgroundMaterial
        )
    }
}

@MainActor
final class MainWindowDelegate: NSObject, NSWindowDelegate {
    weak var model: AppModel?

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard let model else { return true }
        switch MainWindowClosePolicy.action(closeToTray: model.settings.closeToTray) {
        case .hideToMenuBar:
            sender.orderOut(nil)
            model.windowVisibilityChanged(false)
            return false
        case .requestQuit:
            // Run the controlled quit path directly so floating companion
            // panels do not prevent termination when closeToTray is disabled.
            Task { @MainActor in
                model.confirmAndQuit()
            }
            return false
        }
    }

    func windowDidBecomeKey(_ notification: Notification) {
        model?.windowVisibilityChanged(true)
    }

    func windowDidBecomeMain(_ notification: Notification) {
        model?.windowVisibilityChanged(true)
    }

    func windowDidDeminiaturize(_ notification: Notification) {
        model?.windowVisibilityChanged(true)
    }

    func windowDidMiniaturize(_ notification: Notification) {
        model?.windowVisibilityChanged(false)
    }
}

// MARK: - NSViewRepresentable bridge to the hosting NSWindow

final class WindowProbeView: NSView {
    var onWindow: (@MainActor (NSWindow) -> Void)?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window else { return }
        onWindow?(window)
    }
}

struct WindowAccessor: NSViewRepresentable {
    let onWindow: @MainActor (NSWindow) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = WindowProbeView(frame: .zero)
        view.onWindow = onWindow
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        guard let probe = nsView as? WindowProbeView else { return }
        probe.onWindow = onWindow
        if let window = probe.window {
            onWindow(window)
        }
    }
}
