import Foundation

/// Safety bounds for automatic ALAS scheduler recovery after an emulator crash
/// is revived under `ControlTier.selfheal`.
public struct SchedulerRecoveryPolicy: Sendable, Equatable {
    /// Maximum age between an instance's unexpected error transition and the
    /// emulator revive/boot check for it to qualify for auto-restart.
    public var recoveryWindow: TimeInterval = 120
    /// Maximum automatic restarts per instance within `breakerWindow`.
    public var maxAutoRestarts: Int = 2
    /// Rolling window for the per-instance circuit breaker.
    public var breakerWindow: TimeInterval = 30 * 60

    public init(
        recoveryWindow: TimeInterval = 120,
        maxAutoRestarts: Int = 2,
        breakerWindow: TimeInterval = 30 * 60
    ) {
        self.recoveryWindow = recoveryWindow
        self.maxAutoRestarts = maxAutoRestarts
        self.breakerWindow = breakerWindow
    }

    public static let `default` = SchedulerRecoveryPolicy()
}

/// Pure, unit-testable state machine tracking which ALAS scheduler instances
/// crashed alongside an emulator death and are eligible for automatic restart
/// once the emulator has been revived and booted.
///
/// Guards enforced by construction:
/// 1. Only acts when `tier == .selfheal`.
/// 2. Only restarts main-loop instances that transitioned from running into
///    error (`state == 3 && !alive`) within `recoveryWindow`.
/// 3. Never restarts an instance the user explicitly stopped.
/// 4. Respects serial binding: an instance pinned to another emulator serial
///    is never restarted when an unrelated AVD revives.
/// 5. Enforces a per-instance rolling circuit breaker (`maxAutoRestarts` per
///    `breakerWindow`) so non-emulator failures cannot loop forever.
public struct SchedulerRecoveryTracker: Sendable {
    public let policy: SchedulerRecoveryPolicy

    private var unexpectedDeaths: [String: Date] = [:]
    private var manualStops: Set<String> = []
    private var autoRestartHistory: [String: [Date]] = [:]

    public init(policy: SchedulerRecoveryPolicy = .default) {
        self.policy = policy
    }

    /// Observe one SSE / poll status transition for an instance.
    public mutating func recordStatusTransition(
        instance: String,
        previousAlive: Bool,
        previousState: Int,
        newAlive: Bool,
        newState: Int,
        isMainLoop: Bool,
        now: Date
    ) {
        if newAlive && newState == 1 {
            manualStops.remove(instance)
            unexpectedDeaths.removeValue(forKey: instance)
            return
        }
        guard !newAlive else { return }
        if newState == 3 {
            guard isMainLoop else { return }
            guard !manualStops.contains(instance) else { return }
            if previousAlive || previousState == 1 {
                unexpectedDeaths[instance] = now
            }
        } else if newState == 2 {
            // Clean/idle stop is never treated as an unexpected crash.
            unexpectedDeaths.removeValue(forKey: instance)
        }
    }

    /// Suppress recovery for an instance explicitly stopped by the user.
    public mutating func markManualStop(instance: String) {
        manualStops.insert(instance)
        unexpectedDeaths.removeValue(forKey: instance)
    }

    /// Clear manual-stop suppression and reset the circuit breaker when the
    /// user explicitly starts the instance.
    public mutating func markManualStart(instance: String) {
        manualStops.remove(instance)
        unexpectedDeaths.removeValue(forKey: instance)
        autoRestartHistory.removeValue(forKey: instance)
    }

    /// Whether a configured `Alas.Emulator.Serial` matches the revived AVD.
    /// `"auto"` or empty/nil matches any AVD; an explicit serial must match
    /// either the observed `avdSerial` or the AVD's pinned console port serial.
    public static func serialMatches(
        configured: String?,
        avdSerial: String?,
        revivedAVD: String
    ) -> Bool {
        let trimmed = (configured ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed.caseInsensitiveCompare("auto") == .orderedSame {
            return true
        }
        if let avdSerial = avdSerial?.trimmingCharacters(in: .whitespacesAndNewlines),
           !avdSerial.isEmpty,
           trimmed.caseInsensitiveCompare(avdSerial) == .orderedSame {
            return true
        }
        if let port = pinnedPort(for: revivedAVD),
           trimmed.caseInsensitiveCompare("emulator-\(port)") == .orderedSame {
            return true
        }
        return false
    }

    /// Compute and consume the instances eligible to auto-restart after
    /// `revivedAVD` came back online.
    public mutating func instancesToRestart(
        revivedAVD: String,
        avdSerial: String?,
        instances: [InstanceSummary],
        instanceSerials: [String: String],
        tier: ControlTier,
        now: Date
    ) -> [String] {
        guard tier == .selfheal else { return [] }
        var eligible: [String] = []
        for instance in instances {
            let name = instance.name
            guard !instance.alive, instance.state == 3 else { continue }
            guard !manualStops.contains(name) else { continue }
            guard let diedAt = unexpectedDeaths[name] else { continue }
            let elapsed = now.timeIntervalSince(diedAt)
            guard elapsed >= 0, elapsed <= policy.recoveryWindow else {
                unexpectedDeaths.removeValue(forKey: name)
                continue
            }
            guard Self.serialMatches(
                configured: instanceSerials[name],
                avdSerial: avdSerial,
                revivedAVD: revivedAVD
            ) else {
                continue
            }
            let cutoff = now.addingTimeInterval(-policy.breakerWindow)
            let recent = (autoRestartHistory[name] ?? []).filter { $0 >= cutoff }
            autoRestartHistory[name] = recent
            guard recent.count < policy.maxAutoRestarts else { continue }

            autoRestartHistory[name] = recent + [now]
            unexpectedDeaths.removeValue(forKey: name)
            eligible.append(name)
        }
        return eligible
    }
}
