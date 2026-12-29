import Foundation
import Observation

/// Suppresses App Nap while the engine/bridge or any scheduler is active so
/// SSE heartbeats, timers and log ingestion are not throttled when the main
/// window is hidden (architecture §6.2: `.userInitiatedAllowingIdleSystemSleep`
/// + `.suddenTerminationDisabled`).
@MainActor
@Observable
final class AppNapGuard {
    private(set) var isActive = false
    @ObservationIgnored private var token: NSObjectProtocol?

    static let activityOptions: ProcessInfo.ActivityOptions = [
        .userInitiatedAllowingIdleSystemSleep,
        .suddenTerminationDisabled,
    ]
    static let activityReason = "ALAS scheduler active"

    func update(active: Bool) {
        guard active != isActive else { return }
        isActive = active
        if active {
            token = ProcessInfo.processInfo.beginActivity(
                options: Self.activityOptions,
                reason: Self.activityReason
            )
        } else {
            if let token {
                ProcessInfo.processInfo.endActivity(token)
            }
            token = nil
        }
    }

    func stop() {
        update(active: false)
    }
}
