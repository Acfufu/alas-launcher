import AppKit
import Foundation
import UserNotifications
import AlasCore

/// `UNUserNotificationCenter`-backed implementation of the core
/// `NotificationPresenting` protocol.
///
/// Owns the notification-center delegate so clicking a delivered banner
/// focuses the main window and navigates to the intent's `viewTarget`.
/// Authorization is requested lazily (when notifications are enabled or the
/// first intent is presented) and never blocks the main thread.
final class SystemNotificationPresenter: NSObject, NotificationPresenting, UNUserNotificationCenterDelegate, @unchecked Sendable {
    private let center: UNUserNotificationCenter
    private let onTap: @Sendable (NotificationViewTarget) -> Void
    private let lock = NSLock()
    private var storedStatus: UNAuthorizationStatus = .notDetermined

    /// `onTap` is invoked on an arbitrary queue; it should hop to the main
    /// actor to reveal the window / switch sections.
    init(
        center: UNUserNotificationCenter = .current(),
        onTap: @escaping @Sendable (NotificationViewTarget) -> Void
    ) {
        self.center = center
        self.onTap = onTap
        super.init()
        center.delegate = self
    }

    // MARK: Authorization

    var authorizationStatus: UNAuthorizationStatus {
        lock.lock()
        defer { lock.unlock() }
        return storedStatus
    }

    @discardableResult
    func refreshAuthorizationStatus() async -> UNAuthorizationStatus {
        let settings = await center.notificationSettings()
        setStatus(settings.authorizationStatus)
        return settings.authorizationStatus
    }

    /// Request authorization when still undetermined; returns the final status.
    @discardableResult
    func ensureAuthorization() async -> UNAuthorizationStatus {
        let current = await refreshAuthorizationStatus()
        if current == .notDetermined {
            _ = try? await center.requestAuthorization(options: [.alert, .sound, .badge])
            return await refreshAuthorizationStatus()
        }
        return current
    }

    private func setStatus(_ status: UNAuthorizationStatus) {
        lock.lock()
        storedStatus = status
        lock.unlock()
    }

    static func label(for status: UNAuthorizationStatus, locale: Locale = .current) -> String {
        switch status {
        case .notDetermined: return String(localized: LocalizedStringResource("Not requested", locale: locale))
        case .denied: return String(localized: LocalizedStringResource("Denied", locale: locale))
        case .authorized: return String(localized: LocalizedStringResource("Authorized", locale: locale))
        case .provisional: return String(localized: LocalizedStringResource("Provisional", locale: locale))
        @unknown default: return String(localized: LocalizedStringResource("Unknown", locale: locale))
        }
    }

    // MARK: NotificationPresenting

    func present(_ intent: NotificationIntent) async {
        let status = await ensureAuthorization()
        guard status == .authorized || status == .provisional else {
            return
        }
        let content = UNMutableNotificationContent()
        content.title = intent.title
        content.body = intent.body
        content.sound = intent.level == .info ? nil : .default
        content.userInfo = [
            "viewTarget": intent.viewTarget.rawValue,
            "event": intent.event.rawValue,
        ]
        let request = UNNotificationRequest(
            identifier: intent.id.uuidString,
            content: content,
            trigger: nil
        )
        do {
            try await center.add(request)
        } catch {
            // Presentation is best-effort; detector state is already persisted.
            ShellLog.shared.warning(.notify, "notification presentation failed", fields: [
                "event": intent.event.rawValue,
                "error": "\(error)",
            ])
        }
    }

    // MARK: UNUserNotificationCenterDelegate

    /// Show banners even while the app is in the foreground.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .list, .sound])
    }

    /// Clicking a notification focuses the main window and routes to the
    /// intent's view target (overview / emulators).
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let raw = response.notification.request.content.userInfo["viewTarget"] as? String
        let target = raw.flatMap { NotificationViewTarget(rawValue: $0) } ?? .overview
        onTap(target)
        completionHandler()
    }
}
