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
        VStack(spacing: 0) {
            toolbar
            Divider()
            LogTextView(
                store: currentStore,
                filter: currentState.filter,
                paused: currentState.paused,
                stickToBottom: currentState.stickToBottom,
                searchQuery: currentState.searchQuery,
                activeMatchIndex: currentState.activeMatchIndex,
                clearToken: currentState.clearToken,
                matchCount: stateBinding(\.matchCount),
                stats: stateBinding(\.stats),
                onRevealErrorDir: { errorDir in
                    model.revealErrorDir(errorDir)
                }
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            statusBar
        }
        .sheet(item: $model.errorScreenshotPreview) { preview in
            ErrorScreenshotSheet(preview: preview)
        }
        .background(Color(nsColor: .textBackgroundColor))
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

    // MARK: Toolbar

    private var toolbar: some View {
        @Bindable var model = model
        return HStack(spacing: 10) {
            Picker(selection: $model.terminalLogSource) {
                Text(verbatim: "ALAS").tag(TerminalLogSource.alas)
                Text("Shell").tag(TerminalLogSource.shell)
            } label: {
                Text(verbatim: "ALAS | Shell")
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 140)

            Picker("Level", selection: stateBinding(\.filter)) {
                Text("ALL").tag(LogLevelFilter.all)
                Text(verbatim: "INFO").tag(LogLevelFilter.info)
                Text(verbatim: "WARNING").tag(LogLevelFilter.warning)
                Text(verbatim: "ERROR").tag(LogLevelFilter.error)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 250)
            .help("Filter by minimum log level")

            searchField

            Spacer(minLength: 8)

            pauseButton
            followButton

            Button {
                model.clearCurrentLogView()
            } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.glass)
            .help("Clear the log view buffer")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.bar)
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
            .tint(.orange)
            .help("Resume live log output")
        } else {
            Button {
                stateBinding(\.paused).wrappedValue.toggle()
            } label: {
                Label("Pause", systemImage: "pause.fill")
            }
            .buttonStyle(.glass)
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
            .help("Auto-scroll to the newest line (on)")
        } else {
            Button {
                stateBinding(\.stickToBottom).wrappedValue.toggle()
            } label: {
                Label("Follow", systemImage: "arrow.down.to.line")
            }
            .buttonStyle(.glass)
            .help("Auto-scroll to the newest line (off)")
        }
    }

    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField("Search logs (⌘F)", text: stateBinding(\.searchQuery))
                .textFieldStyle(.plain)
                .focused($searchFocused)
                .frame(minWidth: 150, idealWidth: 210, maxWidth: 280)
            if !currentState.searchQuery.isEmpty {
                Text(verbatim: currentState.matchCount == 0
                    ? "0/0"
                    : "\(min(currentState.activeMatchIndex + 1, currentState.matchCount))/\(currentState.matchCount)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(currentState.matchCount == 0 ? .red : .secondary)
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
                        .foregroundStyle(.secondary)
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
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(searchFocused ? Color.accentColor.opacity(0.7) : Color.primary.opacity(0.08))
        )
    }

    private var statusBar: some View {
        HStack(spacing: 12) {
            Text("\(currentState.stats.displayed) shown · \(currentState.stats.ring) buffered · cap 10,000")
                .monospacedDigit()
            if currentState.stats.dropped > 0 {
                Text("· \(currentState.stats.dropped) evicted")
                    .monospacedDigit()
                    .foregroundStyle(.orange)
            }
            if currentState.paused {
                Label("Paused — view frozen, ring keeps buffering", systemImage: "pause.circle.fill")
                    .foregroundStyle(.orange)
            }
            Spacer()
            Text("Click a log/error/<ts> path to preview screenshots")
                .foregroundStyle(.tertiary)
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background(.bar)
    }
}
