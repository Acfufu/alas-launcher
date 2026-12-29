import SwiftUI
import AppKit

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
    @Environment(\.openWindow) private var openWindow
    @Environment(\.locale) private var locale
    @State private var windowCoordinator = WindowCoordinator()

    private var selectionBinding: Binding<SidebarSection?> {
        Binding(
            get: { model.selectedSection },
            set: { newValue in
                if let newValue {
                    if model.selectedSection == .emulators, newValue != .emulators {
                        model.stopScreenPreview()
                    }
                    model.selectedSection = newValue
                }
            }
        )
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
            detailContent
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(nsColor: .windowBackgroundColor))
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                SettingsLink {
                    Image(systemName: "gearshape")
                }
                .accessibilityLabel("Settings")
                .help("Settings")
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            offlineBanner
        }
        .background(
            WindowAccessor { window in
                windowCoordinator.attach(window: window, model: model)
            }
        )
        .onReceive(NotificationCenter.default.publisher(for: .alasShowMainWindow)) { _ in
            revealWindow()
        }
        .onAppear {
            model.windowVisibilityChanged(true)
        }
    }

    @ViewBuilder
    private var detailContent: some View {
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

    private var sidebarFooter: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 7) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 8, height: 8)
                Text(model.menuBarStatusTitle)
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                Spacer(minLength: 0)
                if model.phase.isBusy {
                    ProgressView()
                        .controlSize(.mini)
                }
            }
            Text("OCR: \(model.ocrBackendLabel) · port \(model.runtimeInfo?.port ?? model.settings.port)")
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(model.paths.dataRoot.path)
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(model.paths.dataRoot.path)
        }
        .padding(12)
        .glassEffect(.regular, in: .rect(cornerRadius: 14))
        .padding(10)
    }

    private var statusColor: Color {
        if model.phase.isBusy { return .accentColor }
        if model.phase.isFailed { return .orange }
        if model.isMainLoopRunning { return .green }
        if model.isBridgeRunning && model.bridgeReachable { return .blue }
        return .secondary
    }

    @ViewBuilder
    private var offlineBanner: some View {
        if let message = model.connectionBannerMessage {
            HStack(spacing: 10) {
                Image(systemName: bannerSymbol)
                    .foregroundStyle(bannerTint)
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
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(bannerTint.opacity(0.13))
            .overlay(alignment: .bottom) {
                Divider()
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

    private var bannerTint: Color {
        if model.phase.isFailed { return .orange }
        if model.isBridgeRunning { return .yellow }
        return .secondary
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
        model.windowVisibilityChanged(window.isVisible)
    }
}

@MainActor
final class MainWindowDelegate: NSObject, NSWindowDelegate {
    weak var model: AppModel?

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard let model else { return true }
        // ⌘W always hides the window to the menu bar (never tears down the
        // bridge or the SwiftUI scene); quit is ⌘Q with safe shutdown.
        sender.orderOut(nil)
        model.windowVisibilityChanged(false)
        return false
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
