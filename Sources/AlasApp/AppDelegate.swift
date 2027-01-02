import AppKit
import Foundation

extension Notification.Name {
    /// Internal request to reveal the main window (menu bar item, reopen).
    static let alasShowMainWindow = Notification.Name("moe.taiho.alas.showMainWindow")
    /// Cross-process request posted by a duplicate launch before it exits.
    static let alasShowMainWindowDistributed = Notification.Name("moe.taiho.alas.showMainWindow.distributed")
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let model = AppModel.shared
    private var terminationReplied = false
    private var observers: [NSObjectProtocol] = []

    // MARK: Launch

    func applicationWillFinishLaunching(_ notification: Notification) {
        let bundleID = Bundle.main.bundleIdentifier ?? model.paths.bundleIdentifier
        let currentPID = ProcessInfo.processInfo.processIdentifier
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .filter { $0.processIdentifier != currentPID }
        if let existing = others.first {
            // Single-instance: bring the existing instance forward and exit.
            model.isDuplicateInstance = true
            DistributedNotificationCenter.default().postNotificationName(
                .alasShowMainWindowDistributed,
                object: nil,
                userInfo: nil,
                deliverImmediately: true
            )
            existing.activate()
            NSApp.terminate(nil)
            return
        }

        let center = DistributedNotificationCenter.default()
        let observer = center.addObserver(
            forName: .alasShowMainWindowDistributed,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.showMainWindow()
            }
        }
        observers.append(observer)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard !model.isDuplicateInstance else { return }
        CompanionOverlayCoordinator.shared.attach(to: model)
        model.applicationDidFinishLaunching()
    }

    // MARK: Reopen / window lifecycle

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard !model.isDuplicateInstance else { return false }
        showMainWindow()
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        !model.settings.closeToTray
    }

    func showMainWindow() {
        guard !model.isDuplicateInstance else { return }
        model.showMainWindowRequested()
        NSApp.activate()
        NotificationCenter.default.post(name: .alasShowMainWindow, object: nil)
    }

    // MARK: Termination

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if model.isDuplicateInstance { return .terminateNow }
        if terminationReplied { return .terminateNow }
        terminationReplied = false

        Task { @MainActor [weak self] in
            guard let self else { return }
            let timeoutTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(6))
                guard let self, !self.terminationReplied else { return }
                self.terminationReplied = true
                NSApp.reply(toApplicationShouldTerminate: true)
            }
            await self.model.shutdown()
            timeoutTask.cancel()
            if !self.terminationReplied {
                self.terminationReplied = true
                NSApp.reply(toApplicationShouldTerminate: true)
            }
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        CompanionOverlayCoordinator.shared.shutdown()
        DistributedNotificationCenter.default().removeObserver(self)
    }
}
