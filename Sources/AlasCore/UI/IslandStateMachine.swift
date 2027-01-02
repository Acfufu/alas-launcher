import Foundation

/// Pure semantic tone mirrored by `AlasSemanticTone` in the UI target.
public enum IslandTone: String, Sendable, Equatable {
    case neutral
    case accent
    case info
    case success
    case warning
    case destructive
}

/// Priority-ordered transient event categories for the notch island.
public enum IslandTransientKind: Int, Comparable, Sendable, Equatable {
    case taskCompleted = 1
    case lifecycle = 2
    case error = 3

    public static func < (lhs: IslandTransientKind, rhs: IslandTransientKind) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    public var defaultDuration: TimeInterval {
        switch self {
        case .taskCompleted: return IslandTiming.taskCompletedDuration
        case .lifecycle: return IslandTiming.lifecycleDuration
        case .error: return IslandTiming.errorDuration
        }
    }
}

/// Timing constants matching FinderX's dwell/grace hysteresis and dismiss policy.
public enum IslandTiming {
    public static let hoverDwell: TimeInterval = 0.20
    public static let peekExpandDelay: TimeInterval = 0.045
    public static let hoverExitGrace: TimeInterval = 0.24
    public static let hoverResumeMinimum: TimeInterval = 0.60
    public static let errorDuration: TimeInterval = 6.0
    public static let lifecycleDuration: TimeInterval = 3.5
    public static let taskCompletedDuration: TimeInterval = 2.5
}

/// Ephemeral event shown in the L1 transient slot.
public struct IslandTransientEvent: Sendable, Equatable, Identifiable {
    public let id: UUID
    public let dedupeKey: String
    public let kind: IslandTransientKind
    public let title: String
    public let subtitle: String
    public let symbol: String
    public let tone: IslandTone
    public let instanceName: String?
    public let opensLogs: Bool

    public init(
        id: UUID = UUID(),
        dedupeKey: String,
        kind: IslandTransientKind,
        title: String,
        subtitle: String,
        symbol: String,
        tone: IslandTone,
        instanceName: String? = nil,
        opensLogs: Bool = false
    ) {
        self.id = id
        self.dedupeKey = dedupeKey
        self.kind = kind
        self.title = title
        self.subtitle = subtitle
        self.symbol = symbol
        self.tone = tone
        self.instanceName = instanceName
        self.opensLogs = opensLogs
    }
}

/// Persistent background activity shown in L0 shoulders and L1 peek.
public struct IslandPersistentActivity: Sendable, Equatable {
    public var instanceName: String
    public var taskCommand: String?
    public var queuedCount: Int
    public var waitingCount: Int
    public var isRunning: Bool
    public var isErrorState: Bool
    public var isBridgeOnline: Bool

    public static let idle = IslandPersistentActivity(
        instanceName: "alas",
        taskCommand: nil,
        queuedCount: 0,
        waitingCount: 0,
        isRunning: false,
        isErrorState: false,
        isBridgeOnline: false
    )

    public init(
        instanceName: String,
        taskCommand: String?,
        queuedCount: Int,
        waitingCount: Int,
        isRunning: Bool,
        isErrorState: Bool,
        isBridgeOnline: Bool
    ) {
        self.instanceName = instanceName
        self.taskCommand = taskCommand
        self.queuedCount = queuedCount
        self.waitingCount = waitingCount
        self.isRunning = isRunning
        self.isErrorState = isErrorState
        self.isBridgeOnline = isBridgeOnline
    }

    /// True when L0 should extend the left/right `40pt` ears while idle of transients.
    public var hasVisibleShoulderActivity: Bool {
        isRunning || isErrorState || taskCommand != nil
    }
}

/// Active visual state of the L0/L1 notch island panel.
public enum IslandDisplayMode: Sendable, Equatable {
    case hiddenIdle
    case shoulders
    case peek(expanded: Bool)
    case transient(IslandTransientEvent)
    case suppressedForControlCenter

    /// Modes sharing the same key animate frame changes; cross-mode switches snap.
    public var animationGroup: String {
        switch self {
        case .hiddenIdle: return "hiddenIdle"
        case .shoulders: return "shoulders"
        case .peek: return "peek"
        case .transient: return "transient"
        case .suppressedForControlCenter: return "suppressed"
        }
    }

    public var isInteractive: Bool {
        switch self {
        case .hiddenIdle, .suppressedForControlCenter: return false
        case .shoulders, .peek, .transient: return true
        }
    }
}

/// Side-effect instructions emitted by `IslandStateMachine` for the AppKit host.
public enum IslandTimerEffect: Sendable, Equatable {
    case cancelHoverTimers
    case cancelTransientTimer
    case scheduleHoverDwell(generation: UInt64, delay: TimeInterval)
    case schedulePeekExpand(generation: UInt64, delay: TimeInterval)
    case scheduleHoverExit(generation: UInt64, delay: TimeInterval)
    case scheduleTransientDismiss(epoch: UInt64, delay: TimeInterval)
}

/// Deterministic two-slot arbitration state machine for the notch Dynamic Island.
public struct IslandStateMachine: Sendable, Equatable {
    public private(set) var persistent: IslandPersistentActivity = .idle
    public private(set) var activeTransient: IslandTransientEvent?
    public private(set) var displayMode: IslandDisplayMode = .hiddenIdle
    public private(set) var isHovered: Bool = false
    public private(set) var isHoverEnabled: Bool = true
    public private(set) var isControlCenterPresented: Bool = false
    public private(set) var presentationGeneration: UInt64 = 0
    public private(set) var transientTimerEpoch: UInt64 = 0

    private var transientDeadline: TimeInterval?
    private var pausedTransientRemaining: TimeInterval?
    private var hoverPendingGeneration: UInt64 = 0

    public init(hoverEnabled: Bool = true) {
        self.isHoverEnabled = hoverEnabled
    }

    public mutating func updatePersistent(_ activity: IslandPersistentActivity) {
        guard persistent != activity else { return }
        persistent = activity
        guard !isControlCenterPresented, activeTransient == nil else { return }
        if case .peek = displayMode { return }
        setDisplayMode(restingMode)
    }

    @discardableResult
    public mutating func setHoverEnabled(_ enabled: Bool, now: TimeInterval) -> [IslandTimerEffect] {
        guard isHoverEnabled != enabled else { return [] }
        isHoverEnabled = enabled
        guard !enabled else { return [] }
        hoverPendingGeneration &+= 1
        var effects: [IslandTimerEffect] = [.cancelHoverTimers]
        if isHovered {
            isHovered = false
            if activeTransient != nil, pausedTransientRemaining != nil {
                effects.append(resumeTransientTimer(now: now))
            }
        }
        if case .peek = displayMode {
            setDisplayMode(restingMode)
        }
        return effects
    }

    @discardableResult
    public mutating func pointerEntered(now: TimeInterval) -> [IslandTimerEffect] {
        guard !isControlCenterPresented else { return [] }
        if isHovered {
            // Re-entered before exit grace elapsed; cancel pending exit only.
            hoverPendingGeneration &+= 1
            return [.cancelHoverTimers]
        }
        isHovered = true
        hoverPendingGeneration &+= 1
        var effects: [IslandTimerEffect] = [.cancelHoverTimers]

        if activeTransient != nil {
            pauseTransientTimer(now: now)
            effects.append(.cancelTransientTimer)
            return effects
        }

        // Re-entering during the exit grace window keeps peek open without re-dwelling.
        if case .peek(let expanded) = displayMode {
            if !expanded, isHoverEnabled {
                effects.append(.schedulePeekExpand(generation: hoverPendingGeneration, delay: IslandTiming.peekExpandDelay))
            }
            return effects
        }

        guard isHoverEnabled else { return effects }
        let gen = hoverPendingGeneration
        effects.append(.scheduleHoverDwell(generation: gen, delay: IslandTiming.hoverDwell))
        return effects
    }

    @discardableResult
    public mutating func hoverDwellFired(generation: UInt64) -> [IslandTimerEffect] {
        guard generation == hoverPendingGeneration,
              isHovered,
              isHoverEnabled,
              !isControlCenterPresented,
              activeTransient == nil else {
            return []
        }
        setDisplayMode(.peek(expanded: false))
        hoverPendingGeneration &+= 1
        return [.schedulePeekExpand(generation: hoverPendingGeneration, delay: IslandTiming.peekExpandDelay)]
    }

    @discardableResult
    public mutating func peekExpandFired(generation: UInt64) -> [IslandTimerEffect] {
        guard generation == hoverPendingGeneration,
              isHovered,
              isHoverEnabled,
              !isControlCenterPresented,
              activeTransient == nil else {
            return []
        }
        setDisplayMode(.peek(expanded: true))
        return []
    }

    @discardableResult
    public mutating func pointerExited(now: TimeInterval) -> [IslandTimerEffect] {
        guard isHovered else { return [] }
        isHovered = false
        hoverPendingGeneration &+= 1
        var effects: [IslandTimerEffect] = [.cancelHoverTimers]

        if activeTransient != nil {
            effects.append(resumeTransientTimer(now: now))
            return effects
        }

        if case .peek = displayMode {
            let gen = hoverPendingGeneration
            effects.append(.scheduleHoverExit(generation: gen, delay: IslandTiming.hoverExitGrace))
        }
        return effects
    }

    @discardableResult
    public mutating func hoverExitFired(generation: UInt64) -> [IslandTimerEffect] {
        guard generation == hoverPendingGeneration,
              !isHovered,
              !isControlCenterPresented,
              activeTransient == nil else {
            return []
        }
        if case .peek = displayMode {
            setDisplayMode(restingMode)
        }
        return []
    }

    /// Posts a transient event with priority preemption, dedupe refresh, and hover pause.
    @discardableResult
    public mutating func postTransient(_ event: IslandTransientEvent, now: TimeInterval) -> [IslandTimerEffect] {
        if let current = activeTransient {
            // Same dedupe key refreshes deadline without flickering presentation generation.
            if current.dedupeKey == event.dedupeKey {
                activeTransient = event
                if isControlCenterPresented || isHovered {
                    pausedTransientRemaining = event.kind.defaultDuration
                    transientDeadline = nil
                    return [.cancelTransientTimer]
                }
                transientTimerEpoch &+= 1
                let duration = event.kind.defaultDuration
                transientDeadline = now + duration
                pausedTransientRemaining = nil
                return [.cancelTransientTimer, .scheduleTransientDismiss(epoch: transientTimerEpoch, delay: duration)]
            }
            // Lower priority never preempts an active higher-priority transient.
            if event.kind < current.kind {
                return []
            }
        }

        activeTransient = event
        hoverPendingGeneration &+= 1
        var effects: [IslandTimerEffect] = [.cancelHoverTimers, .cancelTransientTimer]
        let duration = event.kind.defaultDuration

        if isControlCenterPresented {
            pausedTransientRemaining = duration
            transientDeadline = nil
            return effects
        }

        setDisplayMode(.transient(event))
        if isHovered {
            pausedTransientRemaining = duration
            transientDeadline = nil
        } else {
            transientTimerEpoch &+= 1
            transientDeadline = now + duration
            pausedTransientRemaining = nil
            effects.append(.scheduleTransientDismiss(epoch: transientTimerEpoch, delay: duration))
        }
        return effects
    }

    @discardableResult
    public mutating func transientDismissFired(epoch: UInt64) -> [IslandTimerEffect] {
        guard epoch == transientTimerEpoch,
              activeTransient != nil,
              !isHovered,
              !isControlCenterPresented else {
            return []
        }
        activeTransient = nil
        transientDeadline = nil
        pausedTransientRemaining = nil
        setDisplayMode(restingMode)
        return []
    }

    @discardableResult
    public mutating func dismissTransientNow() -> [IslandTimerEffect] {
        guard activeTransient != nil else { return [] }
        transientTimerEpoch &+= 1
        activeTransient = nil
        transientDeadline = nil
        pausedTransientRemaining = nil
        if !isControlCenterPresented {
            setDisplayMode(isHovered && isHoverEnabled ? .peek(expanded: true) : restingMode)
        }
        return [.cancelTransientTimer]
    }

    @discardableResult
    public mutating func setControlCenterPresented(_ presented: Bool, now: TimeInterval) -> [IslandTimerEffect] {
        guard isControlCenterPresented != presented else { return [] }
        isControlCenterPresented = presented
        hoverPendingGeneration &+= 1
        var effects: [IslandTimerEffect] = [.cancelHoverTimers]

        if presented {
            isHovered = false
            if activeTransient != nil {
                pauseTransientTimer(now: now)
                effects.append(.cancelTransientTimer)
            }
            setDisplayMode(.suppressedForControlCenter)
            return effects
        }

        if let event = activeTransient {
            setDisplayMode(.transient(event))
            effects.append(resumeTransientTimer(now: now))
        } else {
            setDisplayMode(restingMode)
        }
        return effects
    }

    /// Forces collapse of any hover/peek state (Space switch, lock, sleep, display change).
    @discardableResult
    public mutating func resetInteraction(now: TimeInterval) -> [IslandTimerEffect] {
        hoverPendingGeneration &+= 1
        isHovered = false
        var effects: [IslandTimerEffect] = [.cancelHoverTimers]
        guard !isControlCenterPresented else { return effects }
        if activeTransient != nil {
            if pausedTransientRemaining != nil {
                effects.append(resumeTransientTimer(now: now))
            }
            return effects
        }
        setDisplayMode(restingMode)
        return effects
    }

    // MARK: Internals

    private var restingMode: IslandDisplayMode {
        persistent.hasVisibleShoulderActivity ? .shoulders : .hiddenIdle
    }

    private mutating func setDisplayMode(_ newMode: IslandDisplayMode) {
        guard displayMode != newMode else { return }
        displayMode = newMode
        presentationGeneration &+= 1
    }

    private mutating func pauseTransientTimer(now: TimeInterval) {
        if let deadline = transientDeadline {
            pausedTransientRemaining = max(0, deadline - now)
            transientDeadline = nil
        } else if pausedTransientRemaining == nil, let event = activeTransient {
            pausedTransientRemaining = event.kind.defaultDuration
        }
        transientTimerEpoch &+= 1
    }

    private mutating func resumeTransientTimer(now: TimeInterval) -> IslandTimerEffect {
        let base = pausedTransientRemaining ?? activeTransient?.kind.defaultDuration ?? IslandTiming.lifecycleDuration
        let delay = max(IslandTiming.hoverResumeMinimum, base)
        pausedTransientRemaining = nil
        transientDeadline = now + delay
        transientTimerEpoch &+= 1
        return .scheduleTransientDismiss(epoch: transientTimerEpoch, delay: delay)
    }
}
