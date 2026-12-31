import XCTest
@testable import AlasCore

final class EmulatorIdlePolicyTests: XCTestCase {
    private let base = Date(timeIntervalSince1970: 1_800_000_000)

    private func stamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter.string(from: date)
    }

    private func snapshot(
        current: SchedulerTask? = nil,
        pending: [SchedulerTask] = [],
        waiting: [SchedulerTask] = []
    ) -> SchedulerSnapshot {
        SchedulerSnapshot(
            name: "alas",
            alive: true,
            state: 1,
            current: current,
            pending: pending,
            waiting: waiting
        )
    }

    func testNilSnapshotCountsAsQuiet() {
        XCTAssertTrue(EmulatorIdlePolicy.isScheduleQuiet(scheduler: nil, now: base))
    }

    func testCurrentOrPendingBlocks() {
        let task = SchedulerTask(command: "Commission", nextRun: stamp(base.addingTimeInterval(3600)))
        XCTAssertFalse(EmulatorIdlePolicy.isScheduleQuiet(scheduler: snapshot(current: task), now: base))
        XCTAssertFalse(EmulatorIdlePolicy.isScheduleQuiet(scheduler: snapshot(pending: [task]), now: base))
    }

    func testWaitingHeadroomBoundary() {
        let atHeadroom = SchedulerTask(command: "Commission", nextRun: stamp(base.addingTimeInterval(15 * 60)))
        let inside = SchedulerTask(command: "Commission", nextRun: stamp(base.addingTimeInterval(14 * 60 + 59)))
        let far = SchedulerTask(command: "Commission", nextRun: stamp(base.addingTimeInterval(3 * 3600)))
        XCTAssertTrue(EmulatorIdlePolicy.isScheduleQuiet(scheduler: snapshot(waiting: [far, atHeadroom]), now: base))
        XCTAssertFalse(EmulatorIdlePolicy.isScheduleQuiet(scheduler: snapshot(waiting: [far, inside]), now: base))
        XCTAssertTrue(EmulatorIdlePolicy.isScheduleQuiet(scheduler: snapshot(waiting: []), now: base))
    }

    func testUnparsableNextRunIsBusy() {
        for raw in ["", "not-a-date", "2027-01-01T04:00:00", "2027-13-99 25:61:61"] {
            let task = SchedulerTask(command: "Commission", nextRun: raw)
            XCTAssertFalse(
                EmulatorIdlePolicy.isScheduleQuiet(scheduler: snapshot(waiting: [task]), now: base),
                "expected busy for \(raw)"
            )
        }
        let padded = SchedulerTask(
            command: "Commission",
            nextRun: "  \(stamp(base.addingTimeInterval(3600)))  "
        )
        XCTAssertTrue(EmulatorIdlePolicy.isScheduleQuiet(scheduler: snapshot(waiting: [padded]), now: base))
    }

    func testIdleIncidentWordingAndLevel() {
        XCTAssertEqual(EmuIncident.idleRestarted.asStr, "idle auto-restart (maintenance)")
        XCTAssertEqual(NotificationTemplates.level(for: .idleRestarted), .info)
        XCTAssertEqual(EmulatorFleetPolicy.default.idleRestartThreshold, 6 * 3600)
    }
}
