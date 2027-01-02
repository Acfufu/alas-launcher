import SwiftUI
import AlasCore

@main
struct AlasApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @Environment(\.openWindow) private var openWindow
    @State private var model = AppModel.shared

    var body: some Scene {
        Window("Alas", id: "main") {
            MainWindowView()
                .environment(model)
                .environment(\.locale, model.appLocale)
                .alasThemed(model.settings)
                .task { await model.bootstrap() }
        }
        .defaultSize(width: 1180, height: 760)
        .windowToolbarStyle(.unified)
        .commands { appCommands }

        MenuBarExtra(isInserted: Binding(
            get: { model.settings.showMenuBarIcon },
            set: { newValue in
                guard model.settings.showMenuBarIcon != newValue else { return }
                model.updateSettings { $0.showMenuBarIcon = newValue }
            }
        )) {
            MenuBarView()
                .environment(model)
                .environment(\.locale, model.appLocale)
                .alasThemed(model.settings)
        } label: {
            Image(nsImage: MenuBarBrandIcon.image(active: model.menuBarBrandActive))
                .accessibilityLabel(model.menuBarStatusTitle)
        }
        .menuBarExtraStyle(.window)

        Window("Settings", id: "settings") {
            SettingsView()
                .environment(model)
                .environment(\.locale, model.appLocale)
                .alasThemed(model.settings)
        }
        .defaultSize(width: 820, height: 600)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
    }

    @CommandsBuilder
    private var appCommands: some Commands {
        let locale = model.appLocale
        CommandGroup(replacing: .newItem) {}
        CommandGroup(replacing: .appSettings) {
            Button(String(localized: LocalizedStringResource("Settings…", locale: locale))) {
                openSettingsWindow()
            }
            .keyboardShortcut(",", modifiers: .command)
        }
        CommandGroup(replacing: .appTermination) {
            Button(String(localized: LocalizedStringResource("Quit Alas", locale: locale))) {
                model.confirmAndQuit()
            }
            .keyboardShortcut("q", modifiers: .command)
        }
        CommandGroup(after: .windowList) {
            Button(String(localized: LocalizedStringResource("Show Main Window", locale: locale))) {
                AppDelegateBridge.showMainWindow()
            }
            .keyboardShortcut("0", modifiers: .command)
        }
        CommandMenu(String(localized: LocalizedStringResource("View", locale: locale))) {
            Button(String(localized: LocalizedStringResource("Refresh", locale: locale))) {
                Task { await model.manualRefresh() }
            }
            .keyboardShortcut("r", modifiers: .command)
            Button(String(localized: LocalizedStringResource("Clear Log View", locale: locale))) {
                model.clearCurrentLogView()
            }
            .keyboardShortcut("k", modifiers: .command)
            Divider()
            Button(String(localized: LocalizedStringResource("Cycle Appearance", locale: locale))) {
                model.cycleAppearanceMode()
            }
            Divider()
            Button(String(localized: LocalizedStringResource("Single Pane", locale: locale))) {
                model.setWorkspaceSplitMode(.single)
            }
            .keyboardShortcut("1", modifiers: [.command, .option])
            Button(String(localized: LocalizedStringResource("2-Pane Split", locale: locale))) {
                model.setWorkspaceSplitMode(.dualHorizontal)
            }
            .keyboardShortcut("2", modifiers: [.command, .option])
            Button(String(localized: LocalizedStringResource("3-Pane Workspace", locale: locale))) {
                model.setWorkspaceSplitMode(.tripleMasterDetail)
            }
            .keyboardShortcut("3", modifiers: [.command, .option])
            Button(String(localized: LocalizedStringResource("4-Pane Grid", locale: locale))) {
                model.setWorkspaceSplitMode(.quadGrid)
            }
            .keyboardShortcut("4", modifiers: [.command, .option])
            Divider()
            Button(String(localized: LocalizedStringResource("Emulators", locale: locale))) {
                model.setWorkspaceSplitMode(.single)
                model.selectedSection = .emulators
            }
            Button(String(localized: LocalizedStringResource("Instances", locale: locale))) {
                model.setWorkspaceSplitMode(.single)
                model.selectedSection = .instances
            }
        }
        CommandMenu(String(localized: LocalizedStringResource("Engine", locale: locale))) {
            Button(String(localized: LocalizedStringResource("Start Engine", locale: locale))) {
                Task { await model.startEngine() }
            }
            .disabled(model.phase.isBusy || model.isBridgeRunning)
            Button(String(localized: LocalizedStringResource("Restart Engine", locale: locale))) {
                Task { await model.restartEngine() }
            }
            .disabled(model.phase.isBusy)
            Divider()
            Button(String(localized: LocalizedStringResource("Start Scheduler", locale: locale))) {
                Task { await model.startScheduler() }
            }
            .disabled(!model.canStartScheduler)
            Button(String(localized: LocalizedStringResource("Stop Scheduler", locale: locale))) {
                Task { await model.stopScheduler() }
            }
            .disabled(!model.canStopScheduler)
        }
        #if ALAS_DEV
        CommandMenu(String(localized: LocalizedStringResource("Developer", locale: locale))) {
            Button(String(localized: LocalizedStringResource("Inject 5,000 Stress Log Lines", locale: locale))) {
                model.injectSyntheticLogs(count: 5000)
            }
        }
        #endif
    }

    private func openSettingsWindow() {
        model.presentPreferences()
        openWindow(id: "settings")
        NSApp.activate()
    }
}

/// Small helper so menu commands can ask the running app delegate to reveal
/// the window (respecting activation policy + close-to-tray).
@MainActor
enum AppDelegateBridge {
    static func showMainWindow() {
        if let delegate = NSApp.delegate as? AppDelegate {
            delegate.showMainWindow()
        } else {
            AppModel.shared.showMainWindowRequested()
            NSApp.activate()
            NotificationCenter.default.post(name: .alasShowMainWindow, object: nil)
        }
    }
}
