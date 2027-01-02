import XCTest
@testable import AlasCore

final class IslandStateMachineTests: XCTestCase {
    private let activeTask = IslandPersistentActivity(
        instanceName: "alas",
        taskCommand: "Opsi",
        queuedCount: 2,
        waitingCount: 1,
        isRunning: true,
        isErrorState: false,
        isBridgeOnline: true
    )

    private func makeEvent(
        key: String,
        kind: IslandTransientKind,
        title: String = "Title"
    ) -> IslandTransientEvent {
        IslandTransientEvent(
            dedupeKey: key,
            kind: kind,
            title: title,
            subtitle: "Subtitle",
            symbol: "exclamationmark.triangle.fill",
            tone: kind == .error ? .destructive : .info
        )
    }

    func testCalmIdleAndShouldersTransition() {
        var sm = IslandStateMachine()
        XCTAssertEqual(sm.displayMode, .hiddenIdle)
        sm.updatePersistent(activeTask)
        XCTAssertEqual(sm.displayMode, .shoulders)
        sm.updatePersistent(.idle)
        XCTAssertEqual(sm.displayMode, .hiddenIdle)
    }

    func testHoverDwellExpandAndExitGrace() {
        var sm = IslandStateMachine()
        sm.updatePersistent(activeTask)

        let enterEffects = sm.pointerEntered(now: 0)
        guard case .scheduleHoverDwell(let dwellGen, let dwellDelay) = enterEffects.last else {
            return XCTFail("Expected scheduleHoverDwell, got \(enterEffects)")
        }
        XCTAssertEqual(dwellDelay, IslandTiming.hoverDwell, accuracy: 0.0001)
        XCTAssertEqual(sm.displayMode, .shoulders)

        // Stale generation is ignored.
        _ = sm.hoverDwellFired(generation: dwellGen + 99)
        XCTAssertEqual(sm.displayMode, .shoulders)

        let dwellEffects = sm.hoverDwellFired(generation: dwellGen)
        XCTAssertEqual(sm.displayMode, .peek(expanded: false))
        guard case .schedulePeekExpand(let expandGen, let expandDelay) = dwellEffects.last else {
            return XCTFail("Expected schedulePeekExpand, got \(dwellEffects)")
        }
        XCTAssertEqual(expandDelay, IslandTiming.peekExpandDelay, accuracy: 0.0001)

        _ = sm.peekExpandFired(generation: expandGen)
        XCTAssertEqual(sm.displayMode, .peek(expanded: true))

        let exitEffects = sm.pointerExited(now: 1.0)
        guard case .scheduleHoverExit(let exitGen, let exitDelay) = exitEffects.last else {
            return XCTFail("Expected scheduleHoverExit, got \(exitEffects)")
        }
        XCTAssertEqual(exitDelay, IslandTiming.hoverExitGrace, accuracy: 0.0001)
        // Still expanded during grace window.
        XCTAssertEqual(sm.displayMode, .peek(expanded: true))

        // Re-entering before grace fires cancels exit without collapsing.
        let reenter = sm.pointerEntered(now: 1.1)
        XCTAssertEqual(reenter, [.cancelHoverTimers])
        _ = sm.hoverExitFired(generation: exitGen)
        XCTAssertEqual(sm.displayMode, .peek(expanded: true))

        // Real exit folds back to shoulders because activeTask is running.
        let exit2 = sm.pointerExited(now: 2.0)
        guard case .scheduleHoverExit(let exitGen2, _) = exit2.last else {
            return XCTFail("Expected scheduleHoverExit")
        }
        _ = sm.hoverExitFired(generation: exitGen2)
        XCTAssertEqual(sm.displayMode, .shoulders)
    }

    func testPriorityPreemptionDedupeAndRestoration() {
        var sm = IslandStateMachine()
        sm.updatePersistent(activeTask)

        let error = makeEvent(key: "err:alas", kind: .error, title: "Error 1")
        let e1 = sm.postTransient(error, now: 0)
        XCTAssertEqual(sm.displayMode, .transient(error))
        let genAfterError = sm.presentationGeneration
        guard case .scheduleTransientDismiss(let epoch1, let dur1) = e1.last else {
            return XCTFail("Expected scheduleTransientDismiss")
        }
        XCTAssertEqual(dur1, 6.0, accuracy: 0.0001)

        // Lower-priority taskCompleted must NOT preempt error.
        let done = makeEvent(key: "done:alas:Opsi", kind: .taskCompleted, title: "Done")
        XCTAssertEqual(sm.postTransient(done, now: 1.0), [])
        XCTAssertEqual(sm.activeTransient?.dedupeKey, "err:alas")

        // Same dedupe key refreshes deadline & bumps timer epoch without bumping visual generation.
        let errorRefreshed = makeEvent(key: "err:alas", kind: .error, title: "Error 2")
        let eRefresh = sm.postTransient(errorRefreshed, now: 2.0)
        XCTAssertEqual(sm.presentationGeneration, genAfterError)
        XCTAssertEqual(sm.activeTransient?.title, "Error 2")
        guard case .scheduleTransientDismiss(let epoch2, _) = eRefresh.last else {
            return XCTFail("Expected refreshed scheduleTransientDismiss")
        }
        XCTAssertNotEqual(epoch1, epoch2)

        // Stale epoch is ignored.
        _ = sm.transientDismissFired(epoch: epoch1)
        XCTAssertNotNil(sm.activeTransient)

        // Matching epoch dismisses and restores persistent shoulders.
        _ = sm.transientDismissFired(epoch: epoch2)
        XCTAssertNil(sm.activeTransient)
        XCTAssertEqual(sm.displayMode, .shoulders)
    }

    func testHoverPausesAndResumesTransientCountdown() {
        var sm = IslandStateMachine()
        let event = makeEvent(key: "err:emu", kind: .error)
        _ = sm.postTransient(event, now: 0.0)

        // Hover at t=2.0 -> 4.0s remain.
        let hoverEffects = sm.pointerEntered(now: 2.0)
        XCTAssertTrue(hoverEffects.contains(.cancelTransientTimer))

        // Exit at t=10.0 -> resumes with 4.0s remaining.
        let exitEffects = sm.pointerExited(now: 10.0)
        guard case .scheduleTransientDismiss(let epoch, let remaining) = exitEffects.last else {
            return XCTFail("Expected resumed timer, got \(exitEffects)")
        }
        XCTAssertEqual(remaining, 4.0, accuracy: 0.0001)
        _ = sm.transientDismissFired(epoch: epoch)
        XCTAssertEqual(sm.displayMode, .hiddenIdle)

        // If elapsed beyond deadline while hovering, enforce minimum 0.6s grace on exit.
        let shortEvent = makeEvent(key: "done:a", kind: .taskCompleted)
        _ = sm.postTransient(shortEvent, now: 20.0) // deadline 22.5
        _ = sm.pointerEntered(now: 22.4) // 0.1s left
        let exitShort = sm.pointerExited(now: 25.0)
        guard case .scheduleTransientDismiss(_, let clamped) = exitShort.last else {
            return XCTFail("Expected clamped resumed timer")
        }
        XCTAssertEqual(clamped, IslandTiming.hoverResumeMinimum, accuracy: 0.0001)
    }

    func testControlCenterSuppressesAndRestoresState() {
        var sm = IslandStateMachine()
        sm.updatePersistent(activeTask)
        let event = makeEvent(key: "emu:revived", kind: .lifecycle)
        _ = sm.postTransient(event, now: 0.0) // deadline 3.5

        let openEffects = sm.setControlCenterPresented(true, now: 1.0)
        XCTAssertEqual(sm.displayMode, .suppressedForControlCenter)
        XCTAssertTrue(openEffects.contains(.cancelTransientTimer))

        let closeEffects = sm.setControlCenterPresented(false, now: 5.0)
        XCTAssertEqual(sm.displayMode, .transient(event))
        guard case .scheduleTransientDismiss(let epoch, let remaining) = closeEffects.last else {
            return XCTFail("Expected resumed transient after L2 closes")
        }
        XCTAssertEqual(remaining, 2.5, accuracy: 0.0001)
        _ = sm.transientDismissFired(epoch: epoch)
        XCTAssertEqual(sm.displayMode, .shoulders)
    }

    func testDisablingHoverFoldsPeekWithoutBreakingTransients() {
        var sm = IslandStateMachine()
        sm.updatePersistent(activeTask)
        let enter = sm.pointerEntered(now: 0)
        guard case .scheduleHoverDwell(let gen, _) = enter.last else { return XCTFail() }
        let dwell = sm.hoverDwellFired(generation: gen)
        guard case .schedulePeekExpand(let expandGen, _) = dwell.last else { return XCTFail() }
        _ = sm.peekExpandFired(generation: expandGen)
        XCTAssertEqual(sm.displayMode, .peek(expanded: true))

        _ = sm.setHoverEnabled(false, now: 1.0)
        XCTAssertEqual(sm.displayMode, .shoulders)
        // Pointer entry no longer schedules hover dwell when disabled.
        XCTAssertEqual(sm.pointerEntered(now: 2.0), [.cancelHoverTimers])
        // Transients still display normally.
        let alert = makeEvent(key: "err:1", kind: .error)
        _ = sm.postTransient(alert, now: 3.0)
        XCTAssertEqual(sm.displayMode, .transient(alert))
    }
}
