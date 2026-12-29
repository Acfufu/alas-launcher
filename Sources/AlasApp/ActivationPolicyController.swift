import AppKit
import Observation

/// Keeps the app's activation policy in sync with window visibility and the
/// `hideDockInBackground` preference:
/// - main window visible => `.regular` (Dock icon + menu bar)
/// - main window hidden in the background + hideDockInBackground => `.accessory`
@MainActor
@Observable
final class ActivationPolicyController {
    private(set) var isWindowVisible: Bool = true
    private(set) var hideDockInBackground: Bool = true
    private(set) var currentPolicy: NSApplication.ActivationPolicy = .regular
    @ObservationIgnored private var configured = false

    func configure(hideDockInBackground: Bool, windowVisible: Bool) {
        self.hideDockInBackground = hideDockInBackground
        self.isWindowVisible = windowVisible
        configured = true
        apply(activateIfRegular: false)
    }

    func setHideDockInBackground(_ hide: Bool) {
        guard hideDockInBackground != hide else { return }
        hideDockInBackground = hide
        apply(activateIfRegular: false)
    }

    func windowVisibilityChanged(_ visible: Bool) {
        guard isWindowVisible != visible else { return }
        isWindowVisible = visible
        apply(activateIfRegular: visible)
    }

    /// Called when the user explicitly asks to bring the main window forward
    /// (menu bar "Open Main Window", Dock/Spotlight reopen, second launch).
    func showMainWindowRequested() {
        isWindowVisible = true
        apply(activateIfRegular: true)
    }

    /// Preferences needs a menu bar / Dock presence even when the main window
    /// is hidden in the background.
    func presentPreferences() {
        if NSApp.activationPolicy() != .regular {
            NSApp.setActivationPolicy(.regular)
        }
        currentPolicy = .regular
        NSApp.activate()
    }

    private func apply(activateIfRegular: Bool) {
        let desired: NSApplication.ActivationPolicy =
            (hideDockInBackground && !isWindowVisible) ? .accessory : .regular
        let changed = NSApp.activationPolicy() != desired
        if changed {
            NSApp.setActivationPolicy(desired)
        }
        currentPolicy = desired
        if desired == .regular, activateIfRegular || changed {
            NSApp.activate()
        }
    }
}
