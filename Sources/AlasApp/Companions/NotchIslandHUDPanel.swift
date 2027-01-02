import AppKit
import CoreGraphics
import QuartzCore
import SwiftUI
import AlasCore

/// AppKit root view driving the pure-black concave-ear notch silhouette.
/// Hover enter/exit is driven by `NotchIslandHUDController`'s global + local
/// `.mouseMoved` monitors (matching FinderX) so WindowServer alpha/menu-bar
/// culling can never swallow hover entry on the physical camera housing.
private final class IslandHoverRootView: NSView {
    let silhouetteLayer = CAShapeLayer()
    let hostingView: NSHostingView<AnyView>

    var notch: NotchGeometry?
    var isHiddenIdle: Bool = true
    var onClickEarOrNotch: ((_ inCameraGap: Bool) -> Void)?

    override init(frame frameRect: NSRect) {
        self.hostingView = NSHostingView(rootView: AnyView(EmptyView()))
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor

        silhouetteLayer.fillColor = NSColor.black.cgColor
        silhouetteLayer.strokeColor = nil
        silhouetteLayer.lineWidth = 0
        silhouetteLayer.shadowOpacity = 0
        layer?.addSublayer(silhouetteLayer)

        hostingView.appearance = NSAppearance(named: .darkAqua)
        hostingView.autoresizingMask = [.width, .height]
        hostingView.layer?.backgroundColor = NSColor.clear.cgColor
        addSubview(hostingView)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        hostingView.frame = bounds
        updateSilhouettePath()
    }

    func updateSilhouettePath() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        silhouetteLayer.frame = bounds
        if isHiddenIdle || notch == nil {
            silhouetteLayer.path = nil
        } else if let notch {
            silhouetteLayer.path = notch.silhouettePath(in: bounds)
        }
        CATransaction.commit()
    }

    override func mouseUp(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        let inGap = isPointInCameraGap(local)
        onClickEarOrNotch?(inGap)
    }

    func isPointInCameraGap(_ local: NSPoint) -> Bool {
        guard let notch else { return true }
        let gapMinX = bounds.midX - notch.gap / 2
        let gapMaxX = bounds.midX + notch.gap / 2
        return local.x >= gapMinX && local.x <= gapMaxX
    }
}

/// Controller for the built-in MacBook physical-notch Dynamic Island HUD (L0 / L1).
///
/// Mirrors FinderX's geometry, event monitoring, and state machine:
/// - Built-in notched displays only (hides cleanly on external non-notched displays).
/// - Pure-black concave-ear `CAShapeLayer` at `mainMenu + 3` with zero glass/border/shadow.
/// - Calm L0 idle (`orderOut` completely; zero invisible window blocking the notch).
/// - Global + local `.mouseMoved` / `.leftMouseDown` monitors with zero-cost early exit
///   outside the top notch band, `0.20s` dwell, `0.24s` exit grace, and two-slot arbitration.
/// - Clicking shoulders or L1 control-center button hides L1 and opens detached L2.
@MainActor
final class NotchIslandHUDController {
    private let model: AppModel
    private let panel: NonActivatingGlassPanel
    private let rootView: IslandHoverRootView
    private var stateMachine: IslandStateMachine
    private var lastNotches: [CGDirectDisplayID: NotchGeometry] = [:]
    private var presentationDisplayID: CGDirectDisplayID?
    private var activeNotch: NotchGeometry?
    private var activeScreen: NSScreen?
    private var isEnabled: Bool = false
    private var blockedUntilExit: Bool = false
    private var lastAnimationGroup: String = "hiddenIdle"

    private var globalEventMonitor: Any?
    private var localEventMonitor: Any?
    private var hoverDwellTask: Task<Void, Never>?
    private var peekExpandTask: Task<Void, Never>?
    private var hoverExitTask: Task<Void, Never>?
    private var transientDismissTask: Task<Void, Never>?

    var onOpenControlCenter: ((NotchGeometry, NSScreen) -> Void)?

    private static let notchWindowLevel = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 3)

    init(model: AppModel) {
        self.model = model
        self.stateMachine = IslandStateMachine(hoverEnabled: model.settings.notchIslandHoverEnabled)
        self.panel = NonActivatingGlassPanel(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 34),
            level: Self.notchWindowLevel,
            movableByBackground: false,
            collectionBehavior: [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        )
        self.panel.hasShadow = false
        self.panel.animationBehavior = .none
        self.panel.isFloatingPanel = true

        self.rootView = IslandHoverRootView(frame: NSRect(x: 0, y: 0, width: 200, height: 34))
        self.panel.contentView = rootView

        rootView.onClickEarOrNotch = { [weak self] inCameraGap in
            self?.handleClick(inCameraGap: inCameraGap)
        }
    }

    func show(appearanceMode: AppAppearanceMode) {
        isEnabled = true
        panel.appearance = NSAppearance(named: .darkAqua)
        applyEffects(stateMachine.setHoverEnabled(model.settings.notchIslandHoverEnabled, now: Self.now()))
        syncPersistentActivity()
        refreshGeometryAndRender(forceSnap: true)
        syncPointerMonitors()
    }

    func hide() {
        isEnabled = false
        blockedUntilExit = false
        removePointerMonitors()
        cancelAllTimers()
        presentationDisplayID = nil
        activeNotch = nil
        activeScreen = nil
        panel.orderOut(nil)
    }

    func syncSettings() {
        applyEffects(stateMachine.setHoverEnabled(model.settings.notchIslandHoverEnabled, now: Self.now()))
        if isEnabled {
            refreshGeometryAndRender(forceSnap: false)
            syncPointerMonitors()
        }
    }

    func syncPersistentActivity() {
        let activity = buildPersistentActivity()
        stateMachine.updatePersistent(activity)
        if isEnabled {
            refreshGeometryAndRender(forceSnap: false)
        }
    }

    func postTransient(_ event: IslandTransientEvent) {
        let effects = stateMachine.postTransient(event, now: Self.now())
        applyEffects(effects)
        if isEnabled {
            refreshGeometryAndRender(forceSnap: false)
        }
    }

    func setControlCenterPresented(_ presented: Bool) {
        if presented {
            blockedUntilExit = true
        }
        let effects = stateMachine.setControlCenterPresented(presented, now: Self.now())
        applyEffects(effects)
        if isEnabled {
            refreshGeometryAndRender(forceSnap: true)
            syncPointerMonitors()
        } else if presented {
            removePointerMonitors()
            panel.orderOut(nil)
        }
    }

    func resetInteraction() {
        let effects = stateMachine.resetInteraction(now: Self.now())
        applyEffects(effects)
        if isEnabled {
            refreshGeometryAndRender(forceSnap: true)
            syncPointerMonitors()
        }
    }

    func handleScreenParametersChanged() {
        guard isEnabled else { return }
        presentationDisplayID = nil
        blockedUntilExit = false
        applyEffects(stateMachine.resetInteraction(now: Self.now()))
        refreshGeometryAndRender(forceSnap: true)
        syncPointerMonitors()
    }

    /// Resolves the built-in notched screen currently hosting (or eligible to host) the island.
    func resolveCurrentNotchAndScreen() -> (NotchGeometry, NSScreen)? {
        if let pinnedID = presentationDisplayID,
           let screen = NSScreen.screens.first(where: { Self.displayID(for: $0) == pinnedID }),
           let notch = resolveBuiltInNotch(for: screen) {
            return (notch, screen)
        }

        let mouse = NSEvent.mouseLocation
        let candidates: [NSScreen] = {
            var list: [NSScreen] = []
            if let underMouse = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) {
                list.append(underMouse)
            }
            if let main = NSScreen.main, !list.contains(main) {
                list.append(main)
            }
            for s in NSScreen.screens where !list.contains(s) {
                list.append(s)
            }
            return list
        }()

        for screen in candidates {
            if let notch = resolveBuiltInNotch(for: screen) {
                return (notch, screen)
            }
        }
        return nil
    }

    // MARK: Global + Local Pointer Monitors (FinderX pattern)

    private func syncPointerMonitors() {
        let shouldMonitor = isEnabled
            && !stateMachine.isControlCenterPresented
            && resolveCurrentNotchAndScreen() != nil
        if !shouldMonitor {
            removePointerMonitors()
            return
        }
        guard globalEventMonitor == nil, localEventMonitor == nil else { return }

        let mask: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDown]
        globalEventMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] event in
            let type = event.type
            MainActor.assumeIsolated {
                self?.handlePointerEvent(type: type)
            }
        }
        localEventMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            let type = event.type
            MainActor.assumeIsolated {
                self?.handlePointerEvent(type: type)
            }
            return event
        }
    }

    private func removePointerMonitors() {
        if let globalEventMonitor {
            NSEvent.removeMonitor(globalEventMonitor)
            self.globalEventMonitor = nil
        }
        if let localEventMonitor {
            NSEvent.removeMonitor(localEventMonitor)
            self.localEventMonitor = nil
        }
    }

    private func handlePointerEvent(type: NSEvent.EventType) {
        guard isEnabled, !stateMachine.isControlCenterPresented else { return }
        let point = NSEvent.mouseLocation
        guard let (notch, screen) = resolveCurrentNotchAndScreen() else { return }

        if type == .leftMouseDown {
            // When hover is disabled and L0 is invisible, allow clicking directly on the notch to open L2.
            if stateMachine.displayMode == .hiddenIdle,
               !stateMachine.isHoverEnabled,
               notch.hitRectContains(point, screenMaxY: screen.frame.maxY) {
                openControlCenter()
            }
            return
        }

        // Fast zero-cost exit when cursor is far from the top notch band and nothing is hovered/open.
        let insideNotch = notch.hitRectContains(point, screenMaxY: screen.frame.maxY)
        if !insideNotch {
            blockedUntilExit = false
        }

        let insidePanel = panel.isVisible && paddedContains(panel.frame, point: point)
        let isInside = insideNotch || insidePanel

        if !stateMachine.isHovered && !isInside {
            return
        }

        if isInside {
            guard !blockedUntilExit || stateMachine.activeTransient != nil || stateMachine.isHovered else {
                return
            }
            if NSEvent.pressedMouseButtons != 0 && !stateMachine.isHovered {
                return
            }
            if !stateMachine.isHovered || hoverExitTask != nil {
                applyEffects(stateMachine.pointerEntered(now: Self.now()))
            }
        } else if stateMachine.isHovered {
            applyEffects(stateMachine.pointerExited(now: Self.now()))
        }
    }

    private func paddedContains(_ frame: NSRect, point: NSPoint) -> Bool {
        let rect = frame.insetBy(dx: -NotchIslandMetrics.trackingSlopX, dy: -NotchIslandMetrics.trackingSlopY)
        return point.x >= rect.minX && point.x <= rect.maxX
            && point.y >= rect.minY && point.y <= rect.maxY
    }

    private func isPointerInsideHoverZone() -> Bool {
        let point = NSEvent.mouseLocation
        if panel.isVisible && paddedContains(panel.frame, point: point) { return true }
        if let (notch, screen) = resolveCurrentNotchAndScreen() {
            return notch.hitRectContains(point, screenMaxY: screen.frame.maxY)
        }
        return false
    }

    // MARK: Interaction Handlers

    private func handleClick(inCameraGap: Bool) {
        guard isEnabled else { return }
        switch stateMachine.displayMode {
        case .hiddenIdle:
            if !stateMachine.isHoverEnabled {
                openControlCenter()
            }
        case .shoulders, .peek, .transient:
            // Physical camera housing is never an interactive target.
            if !inCameraGap {
                openControlCenter()
            }
        case .suppressedForControlCenter:
            break
        }
    }

    private func openControlCenter() {
        guard let (notch, screen) = resolveCurrentNotchAndScreen() else { return }
        blockedUntilExit = true
        onOpenControlCenter?(notch, screen)
    }

    private func openMainLogsOrOverview(for event: IslandTransientEvent) {
        _ = stateMachine.dismissTransientNow()
        cancelTransientTimer()
        if let inst = event.instanceName,
           inst != model.selectedInstance,
           model.instances.contains(where: { $0.name == inst }) {
            model.selectInstance(inst)
        }
        model.setWorkspaceSplitMode(.single)
        model.selectedSection = event.opensLogs ? .logs : .overview
        AppDelegateBridge.showMainWindow()
        refreshGeometryAndRender(forceSnap: true)
    }

    // MARK: Geometry & Rendering

    private func refreshGeometryAndRender(forceSnap: Bool) {
        guard isEnabled else {
            panel.orderOut(nil)
            return
        }
        let mode = stateMachine.displayMode
        if mode == .suppressedForControlCenter || mode == .hiddenIdle {
            lastAnimationGroup = mode.animationGroup
            rootView.isHiddenIdle = true
            rootView.updateSilhouettePath()
            if mode == .hiddenIdle {
                presentationDisplayID = nil
            }
            panel.orderOut(nil)
            return
        }
        guard let (notch, screen) = resolveCurrentNotchAndScreen() else {
            presentationDisplayID = nil
            activeNotch = nil
            activeScreen = nil
            panel.orderOut(nil)
            return
        }

        let displayID = Self.displayID(for: screen)
        activeNotch = notch
        activeScreen = screen
        presentationDisplayID = displayID

        let targetFrame: NSRect
        switch mode {
        case .shoulders, .peek(expanded: false):
            targetFrame = notch.windowFrame(bodySize: nil, screenMaxY: screen.frame.maxY)
        case .peek(expanded: true):
            let body = stateMachine.persistent.hasVisibleShoulderActivity
                ? NotchIslandMetrics.peekActiveBodySize
                : NotchIslandMetrics.peekIdleBodySize
            targetFrame = notch.windowFrame(bodySize: body, screenMaxY: screen.frame.maxY)
        case .transient:
            targetFrame = notch.windowFrame(bodySize: NotchIslandMetrics.transientBodySize, screenMaxY: screen.frame.maxY)
        case .hiddenIdle, .suppressedForControlCenter:
            panel.orderOut(nil)
            return
        }

        rootView.notch = notch
        rootView.isHiddenIdle = false
        rebuildRootView(notch: notch, mode: mode)

        let group = mode.animationGroup
        let animateSameGroup = !forceSnap
            && group == lastAnimationGroup
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            && panel.isVisible
            && panel.frame != targetFrame
        lastAnimationGroup = group

        if animateSameGroup {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.20
                ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
                ctx.allowsImplicitAnimation = true
                panel.animator().setFrame(targetFrame, display: true)
            }
        } else {
            if panel.frame != targetFrame {
                panel.setFrame(targetFrame, display: true)
            }
            rootView.updateSilhouettePath()
        }

        if !panel.isVisible {
            panel.orderFrontRegardless()
        }
    }

    private func rebuildRootView(notch: NotchGeometry, mode: IslandDisplayMode) {
        let persistent = stateMachine.persistent
        let onOpenCC: () -> Void = { [weak self] in
            self?.openControlCenter()
        }
        let onOpenEventTarget: (IslandTransientEvent) -> Void = { [weak self] event in
            self?.openMainLogsOrOverview(for: event)
        }
        let onDismissEvent: () -> Void = { [weak self] in
            guard let self else { return }
            self.applyEffects(self.stateMachine.dismissTransientNow())
            self.refreshGeometryAndRender(forceSnap: true)
        }

        let view = CompanionRootWrapper {
            NotchIslandContentView(
                notch: notch,
                mode: mode,
                persistent: persistent,
                onOpenControlCenter: onOpenCC,
                onOpenEventTarget: onOpenEventTarget,
                onDismissEvent: onDismissEvent
            )
            .preferredColorScheme(.dark)
        }
        .environment(model)
        rootView.hostingView.rootView = AnyView(view)
    }

    // MARK: Timer Effects

    private func applyEffects(_ effects: [IslandTimerEffect]) {
        for effect in effects {
            switch effect {
            case .cancelHoverTimers:
                hoverDwellTask?.cancel()
                peekExpandTask?.cancel()
                hoverExitTask?.cancel()
                hoverDwellTask = nil
                peekExpandTask = nil
                hoverExitTask = nil
            case .cancelTransientTimer:
                cancelTransientTimer()
            case .scheduleHoverDwell(let gen, let delay):
                hoverDwellTask?.cancel()
                hoverDwellTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(delay))
                    guard !Task.isCancelled, let self else { return }
                    guard self.isPointerInsideHoverZone() else {
                        self.applyEffects(self.stateMachine.pointerExited(now: Self.now()))
                        return
                    }
                    let follow = self.stateMachine.hoverDwellFired(generation: gen)
                    self.applyEffects(follow)
                    self.refreshGeometryAndRender(forceSnap: true)
                }
            case .schedulePeekExpand(let gen, let delay):
                peekExpandTask?.cancel()
                peekExpandTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(delay))
                    guard !Task.isCancelled, let self else { return }
                    let follow = self.stateMachine.peekExpandFired(generation: gen)
                    self.applyEffects(follow)
                    self.refreshGeometryAndRender(forceSnap: false)
                }
            case .scheduleHoverExit(let gen, let delay):
                hoverExitTask?.cancel()
                hoverExitTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(delay))
                    guard !Task.isCancelled, let self else { return }
                    if self.isPointerInsideHoverZone() {
                        let reenter = self.stateMachine.pointerEntered(now: Self.now())
                        self.applyEffects(reenter)
                        return
                    }
                    let follow = self.stateMachine.hoverExitFired(generation: gen)
                    self.applyEffects(follow)
                    self.refreshGeometryAndRender(forceSnap: true)
                }
            case .scheduleTransientDismiss(let epoch, let delay):
                cancelTransientTimer()
                transientDismissTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(delay))
                    guard !Task.isCancelled, let self else { return }
                    let follow = self.stateMachine.transientDismissFired(epoch: epoch)
                    self.applyEffects(follow)
                    self.refreshGeometryAndRender(forceSnap: true)
                }
            }
        }
    }

    private func cancelAllTimers() {
        hoverDwellTask?.cancel()
        peekExpandTask?.cancel()
        hoverExitTask?.cancel()
        hoverDwellTask = nil
        peekExpandTask = nil
        hoverExitTask = nil
        cancelTransientTimer()
    }

    private func cancelTransientTimer() {
        transientDismissTask?.cancel()
        transientDismissTask = nil
    }

    // MARK: Screen / Notch Helpers

    private func resolveBuiltInNotch(for screen: NSScreen) -> NotchGeometry? {
        guard let displayID = Self.displayID(for: screen),
              CGDisplayIsBuiltin(displayID) != 0 else {
            return nil
        }
        if let valid = NotchGeometry(
            frame: screen.frame,
            safeTop: screen.safeAreaInsets.top,
            auxiliaryTopLeft: screen.auxiliaryTopLeftArea,
            auxiliaryTopRight: screen.auxiliaryTopRightArea
        ) {
            lastNotches[displayID] = valid
            return valid
        }
        return NotchGeometry.resolveCached(
            lastNotches[displayID],
            frame: screen.frame,
            safeTop: screen.safeAreaInsets.top
        )
    }

    private static func displayID(for screen: NSScreen) -> CGDirectDisplayID? {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)
            .map { CGDirectDisplayID($0.uint32Value) }
    }

    private func buildPersistentActivity() -> IslandPersistentActivity {
        IslandPersistentActivity(
            instanceName: model.selectedInstance,
            taskCommand: model.scheduler?.current?.command,
            queuedCount: model.scheduler?.pending.count ?? 0,
            waitingCount: model.scheduler?.waiting.count ?? 0,
            isRunning: model.isMainLoopRunning || model.isToolRunning,
            isErrorState: model.phase.isFailed || model.currentInstance?.state == 3,
            isBridgeOnline: model.isBridgeRunning && model.bridgeReachable
        )
    }

    private static func now() -> TimeInterval {
        ProcessInfo.processInfo.systemUptime
    }
}

// MARK: - SwiftUI Content Layer (strictly avoids the camera gap)

private struct NotchIslandContentView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.locale) private var locale

    let notch: NotchGeometry
    let mode: IslandDisplayMode
    let persistent: IslandPersistentActivity
    let onOpenControlCenter: () -> Void
    let onOpenEventTarget: (IslandTransientEvent) -> Void
    let onDismissEvent: () -> Void

    var body: some View {
        switch mode {
        case .hiddenIdle, .suppressedForControlCenter:
            Color.clear
        case .shoulders, .peek(expanded: false):
            headerRow
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        case .peek(expanded: true):
            VStack(spacing: 0) {
                headerRow
                peekBody
                    .padding(.horizontal, 16)
                    .padding(.top, 4)
                    .padding(.bottom, 10)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            }
            .foregroundStyle(Color.white)
        case .transient(let event):
            VStack(spacing: 0) {
                headerRow(eventOverride: event)
                transientBody(event)
                    .padding(.horizontal, 16)
                    .padding(.top, 4)
                    .padding(.bottom, 10)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            }
            .foregroundStyle(Color.white)
        }
    }

    private var headerRow: some View {
        headerRow(eventOverride: nil)
    }

    private func headerRow(eventOverride: IslandTransientEvent?) -> some View {
        let tone = eventOverride?.tone ?? defaultTone
        return HStack(spacing: 0) {
            // Left ear (40pt)
            HStack(spacing: 4) {
                if let event = eventOverride {
                    Image(systemName: event.symbol)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(dotColor(event.tone))
                } else if persistent.isErrorState {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(dotColor(.destructive))
                } else if persistent.isRunning {
                    Circle()
                        .fill(dotColor(.success))
                        .frame(width: 7.5, height: 7.5)
                } else {
                    Circle()
                        .fill(dotColor(tone))
                        .frame(width: 6.5, height: 6.5)
                }
            }
            .frame(width: NotchGeometry.shoulderWidth, height: notch.height)

            // Physical camera housing — strictly empty & non-interactive.
            Color.clear
                .frame(width: notch.gap, height: notch.height)
                .allowsHitTesting(false)

            // Right ear (40pt)
            HStack(spacing: 3) {
                if let event = eventOverride {
                    Circle()
                        .fill(dotColor(event.tone))
                        .frame(width: 6, height: 6)
                } else if persistent.isErrorState {
                    Text(verbatim: "!")
                        .font(.system(size: 11, weight: .bold, design: .rounded))
                        .foregroundStyle(dotColor(.destructive))
                } else if persistent.queuedCount > 0 {
                    Text(verbatim: "\(persistent.queuedCount)")
                        .font(.system(size: 11, weight: .semibold).monospacedDigit())
                        .foregroundStyle(Color.white.opacity(0.86))
                } else if persistent.isRunning {
                    Image(systemName: "waveform")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(dotColor(.success))
                }
            }
            .frame(width: NotchGeometry.shoulderWidth, height: notch.height)
        }
        .frame(width: notch.headerWidth, height: notch.height)
    }

    @ViewBuilder
    private var peekBody: some View {
        if persistent.hasVisibleShoulderActivity {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(currentTaskLabel)
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(Color.white)
                        .lineLimit(1)
                    Text(queueSummaryLabel)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(Color.white.opacity(0.76))
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                if model.isMainLoopRunning {
                    Button {
                        Task { await model.stopScheduler() }
                    } label: {
                        Image(systemName: "stop.fill")
                    }
                    .buttonStyle(.glass)
                    .controlSize(.small)
                    .disabled(!model.canStopScheduler)
                    .help("Stop Scheduler")
                } else {
                    Button {
                        Task { await model.startScheduler() }
                    } label: {
                        Image(systemName: "play.fill")
                    }
                    .buttonStyle(.glassProminent)
                    .controlSize(.small)
                    .disabled(!model.canStartScheduler)
                    .help("Start Scheduler")
                }
                controlCenterButton
            }
        } else {
            HStack(spacing: 12) {
                idleStat(label: "Instance", value: persistent.instanceName)
                idleDivider
                idleStat(label: "Queued", value: "\(persistent.queuedCount)")
                idleDivider
                idleStat(label: "AVDs", value: avdCountLabel)
                Spacer(minLength: 4)
                controlCenterButton
            }
        }
    }

    private func transientBody(_ event: IslandTransientEvent) -> some View {
        HStack(spacing: 10) {
            Image(systemName: event.symbol)
                .font(.title3)
                .foregroundStyle(dotColor(event.tone))
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(event.title)
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(Color.white)
                    .lineLimit(1)
                Text(event.subtitle)
                    .font(.caption)
                    .foregroundStyle(Color.white.opacity(0.76))
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            if event.opensLogs {
                Button("Logs") {
                    onOpenEventTarget(event)
                }
                .buttonStyle(.glass)
                .controlSize(.small)
            } else {
                controlCenterButton
            }
            Button(action: onDismissEvent) {
                Image(systemName: "xmark")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(Color.white.opacity(0.72))
                    .frame(width: 20, height: 20)
            }
            .buttonStyle(.plain)
            .help("Dismiss")
        }
    }

    private var controlCenterButton: some View {
        Button(action: onOpenControlCenter) {
            Image(systemName: "slider.horizontal.3")
        }
        .buttonStyle(.glass)
        .controlSize(.small)
        .help("Control Center")
    }

    private func idleStat(label: LocalizedStringKey, value: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(Color.white.opacity(0.68))
                .lineLimit(1)
            Text(value)
                .font(.caption.weight(.semibold).monospacedDigit())
                .foregroundStyle(Color.white)
                .lineLimit(1)
        }
    }

    private var idleDivider: some View {
        Rectangle()
            .fill(Color.white.opacity(0.16))
            .frame(width: 1, height: 24)
    }

    private var avdCountLabel: String {
        guard let snap = model.fleetSnapshot else { return "—" }
        return "\(snap.avds.filter(\.running).count)/\(snap.avds.count)"
    }

    private var currentTaskLabel: String {
        if let cmd = persistent.taskCommand {
            return model.localizedTaskName(cmd)
        }
        return persistent.isBridgeOnline
            ? String(localized: LocalizedStringResource("No task running", locale: locale))
            : String(localized: LocalizedStringResource("Engine stopped", locale: locale))
    }

    private var queueSummaryLabel: String {
        String(localized: LocalizedStringResource("Queued \(persistent.queuedCount) · Waiting \(persistent.waitingCount)", locale: locale))
    }

    private var defaultTone: IslandTone {
        if persistent.isErrorState { return .destructive }
        if persistent.isRunning { return .success }
        if persistent.isBridgeOnline { return .info }
        return .neutral
    }

    private func dotColor(_ tone: IslandTone) -> Color {
        switch tone {
        case .neutral: return Color.white.opacity(0.58)
        case .accent: return Color.accentColor
        case .info: return AlasInkPalette.color(AlasInkPalette.infoDark)
        case .success: return AlasInkPalette.color(AlasInkPalette.successDark)
        case .warning: return AlasInkPalette.color(AlasInkPalette.warningDark)
        case .destructive: return AlasInkPalette.color(AlasInkPalette.destructiveDark)
        }
    }
}
