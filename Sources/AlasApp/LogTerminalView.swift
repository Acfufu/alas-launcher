import SwiftUI
import AlasCore

private struct LogSourceState {
    var filter: LogLevelFilter = .all
    var searchQuery = ""
    var paused = false
    var stickToBottom = true
    var activeMatchIndex = 0
    var matchCount = 0
    var stats = LogTerminalStats()
    var clearToken = 0
}

struct LogTerminalView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.alasTheme) private var theme
    @Environment(\.locale) private var locale
    @State private var alasState = LogSourceState()
    @State private var shellState = LogSourceState()
    @FocusState private var searchFocused: Bool

    private var currentState: LogSourceState {
        model.terminalLogSource == .alas ? alasState : shellState
    }

    private var currentStore: LogStore {
        model.terminalLogSource == .alas ? model.logStore : model.shellLogStore
    }

    private func stateBinding<T>(_ keyPath: WritableKeyPath<LogSourceState, T>) -> Binding<T> {
        Binding(
            get: { currentState[keyPath: keyPath] },
            set: { newValue in
                if model.terminalLogSource == .alas {
                    alasState[keyPath: keyPath] = newValue
                } else {
                    shellState[keyPath: keyPath] = newValue
                }
            }
        )
    }

    private func setActiveMatchIndex(_ value: Int) {
        if model.terminalLogSource == .alas {
            alasState.activeMatchIndex = value
        } else {
            shellState.activeMatchIndex = value
        }
    }

    var body: some View {
        @Bindable var model = model
        let canvasShape = RoundedRectangle(cornerRadius: AlasRadius.card, style: .continuous)
        VStack(spacing: 10) {
            controlBar

            LogTextView(
                store: currentStore,
                filter: currentState.filter,
                paused: currentState.paused,
                stickToBottom: currentState.stickToBottom,
                searchQuery: currentState.searchQuery,
                activeMatchIndex: currentState.activeMatchIndex,
                clearToken: currentState.clearToken,
                isDarkSurface: theme.terminalSurfaceIsDark,
                matchCount: stateBinding(\.matchCount),
                stats: stateBinding(\.stats),
                onRevealErrorDir: { errorDir in
                    model.revealErrorDir(errorDir)
                }
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(theme.terminalCanvasColor, in: canvasShape)
            .clipShape(canvasShape)
            .overlay {
                canvasShape.strokeBorder(
                    theme.terminalSurfaceIsDark
                        ? Color.white.opacity(0.12)
                        : theme.cardBorder,
                    lineWidth: 1.0
                )
                .allowsHitTesting(false)
            }
            .shadow(
                color: Color.black.opacity(theme.isDark ? 0.22 : 0.06),
                radius: 6,
                x: 0,
                y: 2
            )

            statusBar
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .sheet(item: $model.errorScreenshotPreview) { preview in
            ErrorScreenshotSheet(preview: preview)
        }
        .onChange(of: currentState.searchQuery) { _, _ in
            setActiveMatchIndex(0)
        }
        .onChange(of: currentState.matchCount) { _, newValue in
            if currentState.activeMatchIndex >= newValue {
                setActiveMatchIndex(0)
            }
        }
        .onChange(of: model.logClearRequestToken) { _, _ in
            if model.terminalLogSource == .alas {
                alasState.clearToken += 1
            } else {
                shellState.clearToken += 1
            }
        }
    }

    // MARK: Floating Optical Control Bar

    private var controlBar: some View {
        @Bindable var model = model
        return AlasOpticalCard(cornerRadius: AlasRadius.card, padding: 10, enablesRimGlint: false) {
            HStack(spacing: 10) {
                AlasSegmentedPillBar(
                    items: [
                        AlasSegmentedPillItem(id: TerminalLogSource.alas, title: "ALAS"),
                        AlasSegmentedPillItem(
                            id: TerminalLogSource.shell,
                            title: String(localized: LocalizedStringResource("Shell", locale: locale))
                        ),
                    ],
                    selection: $model.terminalLogSource
                )

                Picker("Level", selection: stateBinding(\.filter)) {
                    Text("ALL").tag(LogLevelFilter.all)
                    Text(verbatim: "INFO").tag(LogLevelFilter.info)
                    Text(verbatim: "WARNING").tag(LogLevelFilter.warning)
                    Text(verbatim: "ERROR").tag(LogLevelFilter.error)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 224)
                .help("Filter by minimum log level")

                searchField

                Spacer(minLength: 4)

                AlasGlassControlGroup(spacing: 6) {
                    surfaceStyleMenu
                    pauseButton
                    followButton

                    Button {
                        model.clearCurrentLogView()
                    } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.glass)
                    .controlSize(.small)
                    .help("Clear the log view buffer")
                }
            }
        }
    }

    private var surfaceStyleMenu: some View {
        Menu {
            Toggle(
                "Translucent terminal background",
                isOn: Binding(
                    get: { model.settings.terminalTranslucentBackground },
                    set: { newValue in
                        model.updateSettings { $0.terminalTranslucentBackground = newValue }
                    }
                )
            )
            Toggle(
                "Force dark terminal surface",
                isOn: Binding(
                    get: { model.settings.terminalForceDarkSurface },
                    set: { newValue in
                        model.updateSettings { $0.terminalForceDarkSurface = newValue }
                    }
                )
            )
        } label: {
            Image(systemName: theme.terminalSurfaceIsDark ? "rectangle.inset.filled" : "rectangle.on.rectangle")
        }
        .buttonStyle(.glass)
        .controlSize(.small)
        .help("Terminal surface options")
    }

    @ViewBuilder
    private var pauseButton: some View {
        if currentState.paused {
            Button {
                stateBinding(\.paused).wrappedValue.toggle()
            } label: {
                Label("Resume", systemImage: "play.fill")
            }
            .buttonStyle(.glassProminent)
            .controlSize(.small)
            .tint(.orange)
            .help("Resume live log output")
        } else {
            Button {
                stateBinding(\.paused).wrappedValue.toggle()
            } label: {
                Label("Pause", systemImage: "pause.fill")
            }
            .buttonStyle(.glass)
            .controlSize(.small)
            .help("Pause the view (ring buffer keeps collecting)")
        }
    }

    @ViewBuilder
    private var followButton: some View {
        if currentState.stickToBottom {
            Button {
                stateBinding(\.stickToBottom).wrappedValue.toggle()
            } label: {
                Label("Follow", systemImage: "arrow.down.to.line.compact")
            }
            .buttonStyle(.glassProminent)
            .controlSize(.small)
            .help("Auto-scroll to the newest line (on)")
        } else {
            Button {
                stateBinding(\.stickToBottom).wrappedValue.toggle()
            } label: {
                Label("Follow", systemImage: "arrow.down.to.line")
            }
            .buttonStyle(.glass)
            .controlSize(.small)
            .help("Auto-scroll to the newest line (off)")
        }
    }

    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(theme.secondaryText)
            TextField("Search logs (⌘F)", text: stateBinding(\.searchQuery))
                .textFieldStyle(.plain)
                .focused($searchFocused)
                .frame(minWidth: 120, idealWidth: 180, maxWidth: 240)
            if !currentState.searchQuery.isEmpty {
                Text(verbatim: currentState.matchCount == 0
                    ? "0/0"
                    : "\(min(currentState.activeMatchIndex + 1, currentState.matchCount))/\(currentState.matchCount)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(currentState.matchCount == 0 ? theme.semanticText(.destructive) : theme.secondaryText)
                    .fixedSize()
                Button {
                    guard currentState.matchCount > 0 else { return }
                    let next = (currentState.activeMatchIndex - 1 + currentState.matchCount) % currentState.matchCount
                    setActiveMatchIndex(next)
                } label: {
                    Image(systemName: "chevron.up")
                }
                .buttonStyle(.borderless)
                .disabled(currentState.matchCount == 0)
                .help("Previous match")

                Button {
                    guard currentState.matchCount > 0 else { return }
                    let next = (currentState.activeMatchIndex + 1) % currentState.matchCount
                    setActiveMatchIndex(next)
                } label: {
                    Image(systemName: "chevron.down")
                }
                .buttonStyle(.borderless)
                .disabled(currentState.matchCount == 0)
                .help("Next match")

                Button {
                    stateBinding(\.searchQuery).wrappedValue = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(theme.secondaryText)
                }
                .buttonStyle(.borderless)
                .help("Clear search")
            }
            Button("") {
                searchFocused = true
            }
            .keyboardShortcut("f", modifiers: .command)
            .buttonStyle(.plain)
            .frame(width: 0, height: 0)
            .opacity(0)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(theme.nestedSurfaceFill, in: Capsule())
        .overlay(
            Capsule()
                .strokeBorder(searchFocused ? Color.accentColor.opacity(0.75) : theme.cardBorder, lineWidth: 0.75)
        )
    }

    private var statusBar: some View {
        AlasOpticalCard(cornerRadius: AlasRadius.nestedCard, padding: 8, enablesRimGlint: false) {
            HStack(spacing: 12) {
                Text("\(currentState.stats.displayed) shown · \(currentState.stats.ring) buffered · cap 10,000")
                    .monospacedDigit()
                if currentState.stats.dropped > 0 {
                    Text("· \(currentState.stats.dropped) evicted")
                        .monospacedDigit()
                        .foregroundStyle(theme.semanticText(.warning))
                }
                if currentState.paused {
                    Label("Paused — view frozen, ring keeps buffering", systemImage: "pause.circle.fill")
                        .foregroundStyle(theme.semanticText(.warning))
                }
                Spacer()
                Text("Click a log/error/<ts> path to preview screenshots")
                    .foregroundStyle(theme.tertiaryText)
            }
            .font(.caption)
            .foregroundStyle(theme.secondaryText)
        }
    }
}
