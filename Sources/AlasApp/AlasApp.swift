import SwiftUI
import AlasCore

@main
struct AlasApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var model = AppModel.shared

    var body: some Scene {
        Window("Alas", id: "main") {
            MainWindowView()
                .environment(model)
                .environment(\.locale, model.appLocale)
                .task { await model.bootstrap() }
        }
        .defaultSize(width: 1180, height: 760)
        .windowToolbarStyle(.unified)
        .commands { appCommands }

        MenuBarExtra {
            MenuBarView()
                .environment(model)
                .environment(\.locale, model.appLocale)
        } label: {
            Image(nsImage: MenuBarBrandIcon.image(active: model.menuBarBrandActive))
                .accessibilityLabel(model.menuBarStatusTitle)
        }
        .menuBarExtraStyle(.window)

        Settings {
            SettingsView()
                .environment(model)
                .environment(\.locale, model.appLocale)
        }
    }

    @CommandsBuilder
    private var appCommands: some Commands {
        let locale = model.appLocale
        CommandGroup(replacing: .newItem) {}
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
            Button(String(localized: LocalizedStringResource("Emulators", locale: locale))) {
                model.selectedSection = .emulators
            }
            Button(String(localized: LocalizedStringResource("Instances", locale: locale))) {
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
