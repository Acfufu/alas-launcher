import XCTest
@testable import AlasCore

private let hubNow = Date(timeIntervalSince1970: 1_800_000_000)

private actor FakePresenter: NotificationPresenting {
    private(set) var intents: [NotificationIntent] = []

    func present(_ intent: NotificationIntent) async {
        intents.append(intent)
    }

    func all() -> [NotificationIntent] {
        intents
    }

    func count() -> Int {
        intents.count
    }
}

private actor FakeRelayClient: OnePushRelaySending {
    private(set) var requests: [NotifyRequest] = []
    var response = NotifyResponse(
        ok: true,
        pushed: true,
        configured: true,
        instance: "alas"
    )
    var throwError = false

    func setResponse(_ response: NotifyResponse) {
        self.response = response
    }

    func setThrow(_ value: Bool) {
        throwError = value
    }

    func allRequests() -> [NotifyRequest] {
        requests
    }

    func sendRelay(_ request: NotifyRequest) async throws -> NotifyResponse {
        requests.append(request)
        if throwError {
            throw TestFailure("relay transport down")
        }
        return response
    }
}

private func makeIntent(
    title: String = "ALAS",
    body: String = "hello body",
    event: NotificationEventKind = .taskComplete
) -> NotificationIntent {
    NotificationIntent(
        title: title,
        body: body,
        level: .info,
        viewTarget: .overview,
        event: event,
        createdAt: hubNow
    )
}

private func assertIntent(
    _ intent: NotificationIntent,
    body: String,
    level: NotificationLevel,
    view: NotificationViewTarget,
    event: NotificationEventKind,
    title: String = "ALAS",
    file: StaticString = #filePath,
    line: UInt = #line
) {
    XCTAssertEqual(intent.title, title, file: file, line: line)
    XCTAssertEqual(intent.body, body, file: file, line: line)
    XCTAssertEqual(intent.level, level, file: file, line: line)
    XCTAssertEqual(intent.viewTarget, view, file: file, line: line)
    XCTAssertEqual(intent.event, event, file: file, line: line)
    XCTAssertEqual(intent.createdAt, hubNow, file: file, line: line)
}

private func makeHub(
    stateFile: URL,
    presenter: FakePresenter? = nil,
    relayClient: FakeRelayClient? = nil,
    now: @escaping @Sendable () -> Date = { hubNow }
) -> NotificationHub {
    NotificationHub(
        stateFile: stateFile,
        now: now,
        presenter: presenter,
        relayClient: relayClient
    )
}

final class NotificationHubTests: XCTestCase {
    // MARK: Pure detection logic

    func testLivenessDeathRequiresTwoConsecutiveMisses() {
        var streak = 0
        // Baseline nil never fires and does not seed the streak.
        XCTAssertFalse(NotificationLogic.livenessDeath(previousAlive: nil, nowAlive: false, deadStreak: &streak))
        XCTAssertEqual(streak, 0)
        XCTAssertFalse(NotificationLogic.livenessDeath(previousAlive: nil, nowAlive: nil, deadStreak: &streak))
        XCTAssertEqual(streak, 0)

        // true → false starts a streak at 1, does not fire.
        XCTAssertFalse(NotificationLogic.livenessDeath(previousAlive: true, nowAlive: false, deadStreak: &streak))
        XCTAssertEqual(streak, 1)
        // Second consecutive miss fires.
        XCTAssertTrue(NotificationLogic.livenessDeath(previousAlive: false, nowAlive: false, deadStreak: &streak))
        XCTAssertEqual(streak, 2)
        // Third miss increments but only ==2 fires.
        XCTAssertFalse(NotificationLogic.livenessDeath(previousAlive: false, nowAlive: false, deadStreak: &streak))
        XCTAssertEqual(streak, 3)

        // Alive resets.
        XCTAssertFalse(NotificationLogic.livenessDeath(previousAlive: false, nowAlive: true, deadStreak: &streak))
        XCTAssertEqual(streak, 0)
        // Missing liveness resets too.
        streak = 2
        XCTAssertFalse(NotificationLogic.livenessDeath(previousAlive: false, nowAlive: nil, deadStreak: &streak))
        XCTAssertEqual(streak, 0)

        // A dead scan without a prior false→false chain and streak 0 stays 0.
        streak = 0
        XCTAssertFalse(NotificationLogic.livenessDeath(previousAlive: false, nowAlive: false, deadStreak: &streak))
        XCTAssertEqual(streak, 0)

        // Saturation at 255 never overflows or fires.
        streak = 255
        XCTAssertFalse(NotificationLogic.livenessDeath(previousAlive: false, nowAlive: false, deadStreak: &streak))
        XCTAssertEqual(streak, 255)
        streak = 254
        XCTAssertFalse(NotificationLogic.livenessDeath(previousAlive: false, nowAlive: false, deadStreak: &streak))
        XCTAssertEqual(streak, 255)
    }

    func testDeathByStateOnlyOneToThree() {
        XCTAssertTrue(NotificationLogic.deathByState(previous: 1, current: 3))
        XCTAssertFalse(NotificationLogic.deathByState(previous: 1, current: 1))
        XCTAssertFalse(NotificationLogic.deathByState(previous: 1, current: 2))
        XCTAssertFalse(NotificationLogic.deathByState(previous: 1, current: 4))
        XCTAssertFalse(NotificationLogic.deathByState(previous: 3, current: 3))
        XCTAssertFalse(NotificationLogic.deathByState(previous: 2, current: 3))
        XCTAssertFalse(NotificationLogic.deathByState(previous: nil, current: 3))
        XCTAssertFalse(NotificationLogic.deathByState(previous: 1, current: nil))
    }

    func testDeathNotifyEpisodeLatch() {
        var fired = false
        XCTAssertTrue(NotificationLogic.deathNotifyAllowed(nowAlive: false, backendRunning: true, fired: &fired))
        XCTAssertFalse(fired)

        fired = true
        XCTAssertFalse(NotificationLogic.deathNotifyAllowed(nowAlive: false, backendRunning: true, fired: &fired))
        XCTAssertTrue(fired)
        XCTAssertFalse(NotificationLogic.deathNotifyAllowed(nowAlive: nil, backendRunning: true, fired: &fired))
        XCTAssertTrue(fired)

        // Seeing the scheduler alive disarms the latch (this cycle still false).
        XCTAssertFalse(NotificationLogic.deathNotifyAllowed(nowAlive: true, backendRunning: true, fired: &fired))
        XCTAssertFalse(fired)
        XCTAssertTrue(NotificationLogic.deathNotifyAllowed(nowAlive: true, backendRunning: true, fired: &fired))

        // Backend stopped also disarms.
        fired = true
        XCTAssertFalse(NotificationLogic.deathNotifyAllowed(nowAlive: nil, backendRunning: false, fired: &fired))
        XCTAssertFalse(fired)
        XCTAssertTrue(NotificationLogic.deathNotifyAllowed(nowAlive: nil, backendRunning: true, fired: &fired))
    }

    func testDeathNotifyDecisionComposition() {
        // Two-miss liveness path sets the latch.
        var streak = 0
        var fired = false
        XCTAssertFalse(NotificationLogic.deathNotifyDecision(
            previousAlive: true, nowAlive: false, gatesOK: true, backendRunning: true,
            stateDied: false, deadStreak: &streak, deathNotified: &fired
        ))
        XCTAssertEqual(streak, 1)
        XCTAssertFalse(fired)
        XCTAssertTrue(NotificationLogic.deathNotifyDecision(
            previousAlive: false, nowAlive: false, gatesOK: true, backendRunning: true,
            stateDied: false, deadStreak: &streak, deathNotified: &fired
        ))
        XCTAssertEqual(streak, 2)
        XCTAssertTrue(fired)

        // Episode latch suppresses even another state 1→3 without a reset.
        XCTAssertFalse(NotificationLogic.deathNotifyDecision(
            previousAlive: false, nowAlive: false, gatesOK: true, backendRunning: true,
            stateDied: true, deadStreak: &streak, deathNotified: &fired
        ))
        XCTAssertTrue(fired)
        XCTAssertEqual(streak, 2) // short-circuited when disallowed

        // Alive resets latch.
        XCTAssertFalse(NotificationLogic.deathNotifyDecision(
            previousAlive: false, nowAlive: true, gatesOK: true, backendRunning: true,
            stateDied: false, deadStreak: &streak, deathNotified: &fired
        ))
        XCTAssertFalse(fired)
        XCTAssertEqual(streak, 2) // liveness skipped while latch was disarmed

        // gatesOK false blocks liveness and does not advance the streak.
        var gatedStreak = 0
        var gatedFired = false
        XCTAssertFalse(NotificationLogic.deathNotifyDecision(
            previousAlive: true, nowAlive: false, gatesOK: false, backendRunning: true,
            stateDied: false, deadStreak: &gatedStreak, deathNotified: &gatedFired
        ))
        XCTAssertEqual(gatedStreak, 0)
        XCTAssertFalse(gatedFired)

        // State 1→3 is authoritative and fires even with gatesOK false.
        var stateStreak = 0
        var stateFired = false
        XCTAssertTrue(NotificationLogic.deathNotifyDecision(
            previousAlive: true, nowAlive: true, gatesOK: false, backendRunning: true,
            stateDied: true, deadStreak: &stateStreak, deathNotified: &stateFired
        ))
        XCTAssertTrue(stateFired)
        XCTAssertEqual(stateStreak, 0)
    }

    func testDiffTasksOnlyForwardNextRun() {
        let previous = [
            NotificationTaskState(name: "Daily", command: "Alas", nextRun: "2026-12-27 20:00:00"),
            NotificationTaskState(name: "Weekly", command: "Weekly", nextRun: "2026-12-28 01:00:00"),
            NotificationTaskState(name: "NoNext", command: "NoNext", nextRun: nil),
        ]
        let unchanged = [
            NotificationTaskState(name: "Daily", command: "Alas", nextRun: "2026-12-27 20:00:00"),
            NotificationTaskState(name: "Weekly", command: "Weekly", nextRun: "2026-12-28 01:00:00"),
            NotificationTaskState(name: "NoNext", command: "NoNext", nextRun: "2026-12-29 01:00:00"),
        ]
        XCTAssertEqual(NotificationLogic.diffTasks(previous: previous, current: unchanged), [])

        let advanced = [
            NotificationTaskState(name: "Daily", command: "Alas", nextRun: "2026-12-28 04:00:00"),
            NotificationTaskState(name: "Weekly", command: "Weekly", nextRun: "2026-12-28 01:00:00"),
            NotificationTaskState(name: "NoNext", command: "NoNext", nextRun: "2026-12-29 01:00:00"),
        ]
        let completed = NotificationLogic.diffTasks(previous: previous, current: advanced)
        XCTAssertEqual(completed, [
            NotificationTaskState(name: "Daily", command: "Alas", nextRun: "2026-12-28 04:00:00"),
        ])

        // Backwards NextRun never counts.
        let backwards = [
            NotificationTaskState(name: "Daily", command: "Alas", nextRun: "2026-12-26 04:00:00"),
            NotificationTaskState(name: "Weekly", command: "Weekly", nextRun: "2026-12-28 01:00:00"),
            NotificationTaskState(name: "NoNext", command: "NoNext", nextRun: nil),
        ]
        XCTAssertEqual(NotificationLogic.diffTasks(previous: previous, current: backwards), [])

        // Current missing or current next nil never counts.
        let missing = [NotificationTaskState(name: "Weekly", command: "Weekly", nextRun: nil)]
        XCTAssertEqual(NotificationLogic.diffTasks(previous: previous, current: missing), [])

        // Uses the current task's display name; multiple events keep prev order.
        let renamed = [
            NotificationTaskState(name: "Daily Renamed", command: "Alas", nextRun: "2026-12-29 04:00:00"),
            NotificationTaskState(name: "Weekly Renamed", command: "Weekly", nextRun: "2026-12-29 01:00:00"),
        ]
        let multi = NotificationLogic.diffTasks(previous: previous, current: renamed)
        XCTAssertEqual(multi, [
            NotificationTaskState(name: "Daily Renamed", command: "Alas", nextRun: "2026-12-29 04:00:00"),
            NotificationTaskState(name: "Weekly Renamed", command: "Weekly", nextRun: "2026-12-29 01:00:00"),
        ])
    }

    func testShouldNotifySettingsMatrix() {
        let base = AppSettings()
        XCTAssertTrue(NotificationLogic.shouldNotify(.schedulerDeath, settings: base))
        XCTAssertFalse(NotificationLogic.shouldNotify(.taskComplete, settings: base))
        XCTAssertTrue(NotificationLogic.shouldNotify(.emulatorIncident, settings: base))

        let allOff = AppSettings(notifyEnabled: false, notifySchedulerDeath: true, notifyTaskComplete: true, notifyEmulatorEvents: true)
        for kind in [NotificationEventKind.schedulerDeath, .taskComplete, .emulatorIncident] {
            XCTAssertFalse(NotificationLogic.shouldNotify(kind, settings: allOff))
        }
        let selective = AppSettings(
            notifyEnabled: true,
            notifySchedulerDeath: false,
            notifyTaskComplete: true,
            notifyEmulatorEvents: false
        )
        XCTAssertFalse(NotificationLogic.shouldNotify(.schedulerDeath, settings: selective))
        XCTAssertTrue(NotificationLogic.shouldNotify(.taskComplete, settings: selective))
        XCTAssertFalse(NotificationLogic.shouldNotify(.emulatorIncident, settings: selective))
        let emuOnly = AppSettings(notifyEnabled: true, notifySchedulerDeath: false, notifyTaskComplete: false, notifyEmulatorEvents: true)
        XCTAssertTrue(NotificationLogic.shouldNotify(.emulatorIncident, settings: emuOnly))
        XCTAssertFalse(NotificationLogic.shouldNotify(.schedulerDeath, settings: emuOnly))
        XCTAssertFalse(NotificationLogic.shouldNotify(.taskComplete, settings: emuOnly))
    }

    func testLocalizedTemplatesMatchUpstream() {
        XCTAssertEqual(NotificationTemplates.resolvedLanguage(nil), "zh-CN")
        XCTAssertEqual(NotificationTemplates.resolvedLanguage("unknown"), "zh-CN")
        XCTAssertEqual(NotificationTemplates.resolvedLanguage("en-US"), "en-US")

        XCTAssertEqual(
            NotificationTemplates.taskCompleteBody(name: "Daily", nextRun: "2026-12-28 04:00:00", language: nil),
            "Daily 完成 · 下次 2026-12-28 04:00:00"
        )
        XCTAssertEqual(
            NotificationTemplates.taskCompleteBody(name: "Daily", nextRun: "2026-12-28 04:00:00", language: "zh-TW"),
            "Daily 完成 · 下次 2026-12-28 04:00:00"
        )
        XCTAssertEqual(
            NotificationTemplates.taskCompleteBody(name: "Daily", nextRun: "2026-12-28 04:00:00", language: "en-US"),
            "Daily done · next 2026-12-28 04:00:00"
        )
        XCTAssertEqual(
            NotificationTemplates.taskCompleteBody(name: "Daily", nextRun: "2026-12-28 04:00:00", language: "ja-JP"),
            "Daily 完了 · 次回 2026-12-28 04:00:00"
        )

        XCTAssertEqual(
            NotificationTemplates.schedulerDeathBody(name: "alas", language: "zh-CN"),
            "调度器异常退出（alas）"
        )
        XCTAssertEqual(
            NotificationTemplates.schedulerDeathBody(name: "alas", language: "zh-TW"),
            "調度器異常退出（alas）"
        )
        XCTAssertEqual(
            NotificationTemplates.schedulerDeathBody(name: "alas", language: "en-US"),
            "Scheduler exited abnormally (alas)"
        )
        XCTAssertEqual(
            NotificationTemplates.schedulerDeathBody(name: "alas", language: "ja-JP"),
            "スケジューラーが異常終了しました（alas）"
        )

        let incident = EmuIncident.crashHalt.asStr
        XCTAssertEqual(incident, "crash-loop halt, manual start required")
        XCTAssertEqual(
            NotificationTemplates.emulatorBody(name: "Azurelane", incident: incident, language: "zh-CN"),
            "模拟器事件（Azurelane）：crash-loop halt, manual start required"
        )
        XCTAssertEqual(
            NotificationTemplates.emulatorBody(name: "Azurelane", incident: incident, language: "zh-TW"),
            "模擬器事件（Azurelane）：crash-loop halt, manual start required"
        )
        XCTAssertEqual(
            NotificationTemplates.emulatorBody(name: "Azurelane", incident: incident, language: "en-US"),
            "Emulator incident (Azurelane): crash-loop halt, manual start required"
        )
        XCTAssertEqual(
            NotificationTemplates.emulatorBody(name: "Azurelane", incident: incident, language: "ja-JP"),
            "エミュレーターイベント（Azurelane）：crash-loop halt, manual start required"
        )
        XCTAssertEqual(
            NotificationTemplates.emulatorBody(name: "Azurelane", incident: incident, language: "fr-FR"),
            "模拟器事件（Azurelane）：crash-loop halt, manual start required"
        )

        XCTAssertEqual(EmuIncident.died.asStr, "crashed, no auto-revive (restart manually if unintended)")
        XCTAssertEqual(EmuIncident.crashRevived.asStr, "crashed, auto-revived")
        XCTAssertEqual(EmuIncident.stuck.asStr, "guest stuck (adb unresponsive)")
        XCTAssertEqual(NotificationTemplates.level(for: .crashHalt), .error)
        XCTAssertEqual(NotificationTemplates.level(for: .died), .warning)
        XCTAssertEqual(NotificationTemplates.level(for: .stuck), .warning)
        XCTAssertEqual(NotificationTemplates.level(for: .crashRevived), .info)
    }

    // MARK: OnePush config / payload

    func testOnePushConfigDetectionMatchesBridge() {
        XCTAssertFalse(OnePushConfig.isConfigured(nil))
        XCTAssertFalse(OnePushConfig.isConfigured(""))
        XCTAssertFalse(OnePushConfig.isConfigured("   \n\t "))
        XCTAssertFalse(OnePushConfig.isConfigured("bark_key: abc"))
        XCTAssertFalse(OnePushConfig.isConfigured("provider: null"))
        XCTAssertFalse(OnePushConfig.isConfigured("provider: NULL"))
        XCTAssertFalse(OnePushConfig.isConfigured("provider: none"))
        XCTAssertFalse(OnePushConfig.isConfigured("provider: ~"))
        XCTAssertFalse(OnePushConfig.isConfigured("provider:"))
        XCTAssertFalse(OnePushConfig.isConfigured("provider: ''"))
        XCTAssertFalse(OnePushConfig.isConfigured("provider: \"\""))
        XCTAssertFalse(OnePushConfig.isConfigured("provider: # comment"))
        XCTAssertFalse(OnePushConfig.isConfigured("providers: bark"))

        XCTAssertTrue(OnePushConfig.isConfigured("provider: bark"))
        XCTAssertTrue(OnePushConfig.isConfigured("provider: bark # comment"))
        XCTAssertTrue(OnePushConfig.isConfigured("provider: 'bark'"))
        XCTAssertTrue(OnePushConfig.isConfigured("provider: \"bark\""))
        XCTAssertTrue(OnePushConfig.isConfigured("  provider :  wxpusher  "))
        XCTAssertTrue(OnePushConfig.isConfigured("provider: bark\nbark_key: abc"))

        // Last provider line wins.
        XCTAssertFalse(OnePushConfig.isConfigured("provider: bark\nprovider: null"))
        XCTAssertTrue(OnePushConfig.isConfigured("provider: null\nprovider: bark"))
        XCTAssertFalse(OnePushConfig.isConfigured("provider: bark\n  provider : \"\""))
    }

    func testOnePushPayloadBuilderAndEncodedBody() throws {
        let intent = NotificationIntent(
            title: "ALAS",
            body: "Daily done",
            level: .info,
            viewTarget: .overview,
            event: .taskComplete,
            createdAt: hubNow
        )
        let payload = OnePushRelay.payload(for: intent, instance: "alas")
        XCTAssertEqual(OnePushRelay.endpointPath, "/api/v1/notify")
        XCTAssertEqual(OnePushRelayPayload.endpointPath, "/api/v1/notify")
        XCTAssertEqual(OnePushRelayPayload.httpMethod, "POST")
        XCTAssertEqual(payload.title, "ALAS")
        XCTAssertEqual(payload.content, "Daily done")
        XCTAssertEqual(payload.instance, "alas")
        XCTAssertEqual(payload.request, NotifyRequest(title: "ALAS", content: "Daily done", instance: "alas"))

        let data = try payload.encodedBody()
        let decoded = try JSONDecoder().decode(NotifyRequest.self, from: data)
        XCTAssertEqual(decoded, payload.request)
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(object["title"] as? String, "ALAS")
        XCTAssertEqual(object["content"] as? String, "Daily done")
        XCTAssertEqual(object["instance"] as? String, "alas")

        let noInstance = OnePushRelay.payload(for: intent)
        XCTAssertNil(noInstance.instance)
        XCTAssertEqual(OnePushRelay.payloads(for: [intent, intent], instance: "alas").count, 2)
    }

    func testOnePushOutcomeHonestyProperties() {
        XCTAssertTrue(OnePushRelayOutcome.skippedUnconfigured.ok)
        XCTAssertFalse(OnePushRelayOutcome.skippedUnconfigured.pushed)
        XCTAssertFalse(OnePushRelayOutcome.skippedUnconfigured.configured)

        XCTAssertTrue(OnePushRelayOutcome.skippedDisabled.ok)
        XCTAssertFalse(OnePushRelayOutcome.skippedDisabled.pushed)
        XCTAssertFalse(OnePushRelayOutcome.skippedDisabled.configured)

        XCTAssertTrue(OnePushRelayOutcome.skippedEmptyContent.ok)
        XCTAssertFalse(OnePushRelayOutcome.skippedEmptyContent.pushed)

        let sentTrue = OnePushRelayOutcome.sent(OnePushSendResult(pushed: true, configured: true, instance: "alas"))
        XCTAssertTrue(sentTrue.ok)
        XCTAssertTrue(sentTrue.pushed)
        XCTAssertTrue(sentTrue.configured)

        let sentFalse = OnePushRelayOutcome.sent(OnePushSendResult(pushed: false, configured: false, instance: nil))
        XCTAssertTrue(sentFalse.ok)
        XCTAssertFalse(sentFalse.pushed)
        XCTAssertFalse(sentFalse.configured)

        let failed = OnePushRelayOutcome.failed("boom")
        XCTAssertFalse(failed.ok)
        XCTAssertFalse(failed.pushed)
        XCTAssertFalse(failed.configured)
    }

    // MARK: Hub: scheduler death

    func testTwoConsecutiveMissesPersistAcrossInstancesAndLatchPreventsRefire() async throws {
        let workspace = try TestWorkspace(label: "hub-death")
        let stateFile = workspace.path("state/notification_state.json")
        let settings = AppSettings(language: "zh-CN", notifyEnabled: true, notifySchedulerDeath: true)
        let presenter = FakePresenter()

        // Hub instance #1: baseline alive, then first miss.
        let hub1 = makeHub(stateFile: stateFile, presenter: presenter)
        let baseline = await hub1.observeScheduler(
            SchedulerObservation(alive: true, lifecycleState: 1, backendRunning: true, instanceName: "alas"),
            settings: settings
        )
        XCTAssertEqual(baseline, [])
        let firstMiss = await hub1.observeScheduler(
            SchedulerObservation(alive: false, lifecycleState: 2, backendRunning: true, instanceName: "alas"),
            settings: settings
        )
        XCTAssertEqual(firstMiss, [])
        let stateAfterFirstMiss = await hub1.currentState()
        XCTAssertEqual(stateAfterFirstMiss.deadStreak, 1)
        XCTAssertEqual(stateAfterFirstMiss.lastAlive, false)
        XCTAssertEqual(stateAfterFirstMiss.lastLifecycleState, 2)
        XCTAssertFalse(stateAfterFirstMiss.deathNotified)
        // State persisted atomically to the injected path.
        let persisted1 = try XCTUnwrap(try AtomicFile.readJSON(NotificationHubState.self, from: stateFile))
        XCTAssertEqual(persisted1, stateAfterFirstMiss)

        // Hub instance #2 (restart) loads the streak and the second miss fires.
        let hub2 = makeHub(stateFile: stateFile, presenter: presenter)
        let loaded = await hub2.currentState()
        XCTAssertEqual(loaded.deadStreak, 1)
        let secondMiss = await hub2.observeScheduler(
            SchedulerObservation(alive: false, lifecycleState: 2, backendRunning: true, instanceName: "alas"),
            settings: settings
        )
        XCTAssertEqual(secondMiss.count, 1)
        let deathIntent = try XCTUnwrap(secondMiss.first)
        assertIntent(
            deathIntent,
            body: "调度器异常退出（alas）",
            level: .error,
            view: .overview,
            event: .schedulerDeath
        )
        let presentedAfterDeath = await presenter.all()
        XCTAssertEqual(presentedAfterDeath.count, 1)
        XCTAssertEqual(presentedAfterDeath.first?.body, "调度器异常退出（alas）")
        let stateAfterDeath = await hub2.currentState()
        XCTAssertEqual(stateAfterDeath.deadStreak, 2)
        XCTAssertTrue(stateAfterDeath.deathNotified)
        let persisted2 = try XCTUnwrap(try AtomicFile.readJSON(NotificationHubState.self, from: stateFile))
        XCTAssertEqual(persisted2, stateAfterDeath)

        // Hub instance #3 (restart again): latch + counters survive; no re-fire.
        let hub3 = makeHub(stateFile: stateFile, presenter: presenter)
        let latched = await hub3.currentState()
        XCTAssertTrue(latched.deathNotified)
        XCTAssertEqual(latched.deadStreak, 2)
        let stillDead = await hub3.observeScheduler(
            SchedulerObservation(alive: false, lifecycleState: 2, backendRunning: true, instanceName: "alas"),
            settings: settings
        )
        XCTAssertEqual(stillDead, [])
        let presentedAfterLatch = await presenter.count()
        XCTAssertEqual(presentedAfterLatch, 1)
        let stateAfterLatch = await hub3.currentState()
        XCTAssertEqual(stateAfterLatch.deadStreak, 2) // short-circuited while disarmed
        XCTAssertTrue(stateAfterLatch.deathNotified)

        // Seeing it alive disarms; a fresh death episode fires again.
        let aliveAgain = await hub3.observeScheduler(
            SchedulerObservation(alive: true, lifecycleState: 1, backendRunning: true, instanceName: "alas"),
            settings: settings
        )
        XCTAssertEqual(aliveAgain, [])
        let stateAfterAlive = await hub3.currentState()
        XCTAssertFalse(stateAfterAlive.deathNotified)
        // Disarming the latch short-circuits liveness, so the old streak stays
        // persisted until the next true→false transition resets it to 1.
        XCTAssertEqual(stateAfterAlive.deadStreak, 2)

        let newMiss = await hub3.observeScheduler(
            SchedulerObservation(alive: false, lifecycleState: 2, backendRunning: true, instanceName: "alas"),
            settings: settings
        )
        XCTAssertEqual(newMiss, [])
        let newDeath = await hub3.observeScheduler(
            SchedulerObservation(alive: false, lifecycleState: 2, backendRunning: true, instanceName: "alas"),
            settings: settings
        )
        XCTAssertEqual(newDeath.count, 1)
        let presentedFinal = await presenter.count()
        XCTAssertEqual(presentedFinal, 2)
    }

    func testSchedulerState1To3TransitionIsAuthoritative() async throws {
        let workspace = try TestWorkspace(label: "hub-state13")
        let stateFile = workspace.path("state/notification_state.json")
        let settings = AppSettings(language: "en-US", notifySchedulerDeath: true)
        let presenter = FakePresenter()
        let hub = makeHub(stateFile: stateFile, presenter: presenter)

        // Baseline nil → 1: no alert.
        let initial = await hub.observeScheduler(
            SchedulerObservation(alive: true, lifecycleState: 1, backendRunning: true, instanceName: "alas"),
            settings: settings
        )
        XCTAssertEqual(initial, [])

        // 1 → 3 with liveness still "alive": authoritative death fires.
        let transition = await hub.observeScheduler(
            SchedulerObservation(alive: true, lifecycleState: 3, backendRunning: true, instanceName: "alas"),
            settings: settings
        )
        XCTAssertEqual(transition.count, 1)
        let intent = try XCTUnwrap(transition.first)
        assertIntent(
            intent,
            body: "Scheduler exited abnormally (alas)",
            level: .error,
            view: .overview,
            event: .schedulerDeath
        )

        // Same episode dead scan: latch suppresses.
        let sameEpisode = await hub.observeScheduler(
            SchedulerObservation(alive: false, lifecycleState: 3, backendRunning: true, instanceName: "alas"),
            settings: settings
        )
        XCTAssertEqual(sameEpisode, [])

        // Recover to 1 (alive), then 1 → 3 fires a new episode.
        let recovered = await hub.observeScheduler(
            SchedulerObservation(alive: true, lifecycleState: 1, backendRunning: true, instanceName: "alas"),
            settings: settings
        )
        XCTAssertEqual(recovered, [])
        let transition2 = await hub.observeScheduler(
            SchedulerObservation(alive: true, lifecycleState: 3, backendRunning: false, instanceName: "alas"),
            settings: settings
        )
        XCTAssertEqual(transition2.count, 1)
        let presented = await presenter.count()
        XCTAssertEqual(presented, 2)
    }

    func testSchedulerGatesAndSettingsGateDetection() async throws {
        let workspace = try TestWorkspace(label: "hub-gates")
        let stateFile = workspace.path("state/notification_state.json")
        let presenter = FakePresenter()
        let hub = makeHub(stateFile: stateFile, presenter: presenter)

        // gatesOK false blocks liveness streak advancement.
        let gatedSettings = AppSettings(notifySchedulerDeath: true)
        _ = await hub.observeScheduler(
            SchedulerObservation(alive: true, lifecycleState: 1, backendRunning: true, gatesOK: true),
            settings: gatedSettings
        )
        let gated = await hub.observeScheduler(
            SchedulerObservation(alive: false, lifecycleState: 2, backendRunning: true, gatesOK: false),
            settings: gatedSettings
        )
        XCTAssertEqual(gated, [])
        let gatedState = await hub.currentState()
        XCTAssertEqual(gatedState.deadStreak, 0)
        XCTAssertFalse(gatedState.deathNotified)
        XCTAssertEqual(gatedState.lastAlive, false)
        XCTAssertEqual(gatedState.lastLifecycleState, 2)

        // Even with gatesOK false, 1 → 3 is authoritative when allowed.
        let workspace2 = try TestWorkspace(label: "hub-gates-state")
        let hub2 = makeHub(stateFile: workspace2.path("state/notification_state.json"), presenter: presenter)
        _ = await hub2.observeScheduler(
            SchedulerObservation(alive: true, lifecycleState: 1, backendRunning: true, gatesOK: true),
            settings: gatedSettings
        )
        let stateTransition = await hub2.observeScheduler(
            SchedulerObservation(alive: false, lifecycleState: 3, backendRunning: true, gatesOK: false),
            settings: gatedSettings
        )
        XCTAssertEqual(stateTransition.count, 1)

        // Master switch off: detection + latch still run/persist, nothing presented.
        let workspace3 = try TestWorkspace(label: "hub-gates-settings")
        let presenter3 = FakePresenter()
        let hub3 = makeHub(stateFile: workspace3.path("state/notification_state.json"), presenter: presenter3)
        let offSettings = AppSettings(notifyEnabled: false, notifySchedulerDeath: true)
        _ = await hub3.observeScheduler(
            SchedulerObservation(alive: true, lifecycleState: 1, backendRunning: true),
            settings: offSettings
        )
        _ = await hub3.observeScheduler(
            SchedulerObservation(alive: false, lifecycleState: 2, backendRunning: true),
            settings: offSettings
        )
        let suppressedByMaster = await hub3.observeScheduler(
            SchedulerObservation(alive: false, lifecycleState: 2, backendRunning: true),
            settings: offSettings
        )
        XCTAssertEqual(suppressedByMaster, [])
        let masterState = await hub3.currentState()
        XCTAssertTrue(masterState.deathNotified) // latch consumed even though silent
        let masterPresented = await presenter3.count()
        XCTAssertEqual(masterPresented, 0)

        // Per-event switch off with master on: silent, latch still consumed.
        _ = await hub3.observeScheduler(
            SchedulerObservation(alive: true, lifecycleState: 1, backendRunning: true),
            settings: offSettings
        )
        let offEventSettings = AppSettings(notifyEnabled: true, notifySchedulerDeath: false)
        _ = await hub3.observeScheduler(
            SchedulerObservation(alive: false, lifecycleState: 2, backendRunning: true),
            settings: offEventSettings
        )
        let suppressedByEvent = await hub3.observeScheduler(
            SchedulerObservation(alive: false, lifecycleState: 2, backendRunning: true),
            settings: offEventSettings
        )
        XCTAssertEqual(suppressedByEvent, [])
        let eventPresented = await presenter3.count()
        XCTAssertEqual(eventPresented, 0)
    }

    func testBackendStoppedResetsEpisodeLatch() async throws {
        let workspace = try TestWorkspace(label: "hub-backend-stop")
        let stateFile = workspace.path("state/notification_state.json")
        let presenter = FakePresenter()
        let hub = makeHub(stateFile: stateFile, presenter: presenter)
        let settings = AppSettings(notifySchedulerDeath: true)

        _ = await hub.observeScheduler(
            SchedulerObservation(alive: true, lifecycleState: 1, backendRunning: true),
            settings: settings
        )
        let death = await hub.observeScheduler(
            SchedulerObservation(alive: true, lifecycleState: 3, backendRunning: true),
            settings: settings
        )
        XCTAssertEqual(death.count, 1)

        // Backend stops: latch disarms; still no presentation.
        let stopped = await hub.observeScheduler(
            SchedulerObservation(alive: false, lifecycleState: 3, backendRunning: false),
            settings: settings
        )
        XCTAssertEqual(stopped, [])
        let stateAfterStop = await hub.currentState()
        XCTAssertFalse(stateAfterStop.deathNotified)
        let presented = await presenter.count()
        XCTAssertEqual(presented, 1)
    }

    func testHubUsesInjectedClockAndLanguageForSchedulerDeath() async throws {
        let workspace = try TestWorkspace(label: "hub-clock-lang")
        var clockNow = Date(timeIntervalSince1970: 1_700_000_000)
        let counter = FakeClock(clockNow)
        let presenter = FakePresenter()
        let hub = NotificationHub(
            stateFile: workspace.path("state/notification_state.json"),
            now: counter.provider(),
            presenter: presenter
        )
        let settings = AppSettings(language: "ja-JP", notifySchedulerDeath: true)
        _ = await hub.observeScheduler(
            SchedulerObservation(alive: true, lifecycleState: 1, instanceName: "alas"),
            settings: settings
        )
        clockNow = Date(timeIntervalSince1970: 1_700_000_900)
        counter.set(clockNow)
        let result = await hub.observeScheduler(
            SchedulerObservation(alive: true, lifecycleState: 3, instanceName: "alas"),
            settings: settings
        )
        let intent = try XCTUnwrap(result.first)
        XCTAssertEqual(intent.createdAt, clockNow)
        XCTAssertEqual(intent.body, "スケジューラーが異常終了しました（alas）")
    }

    // MARK: Hub: tasks

    func testTaskBaselineThenNextRunAdvancePersistsAcrossRestart() async throws {
        let workspace = try TestWorkspace(label: "hub-tasks")
        let stateFile = workspace.path("state/notification_state.json")
        let settings = AppSettings(language: "en-US", notifyTaskComplete: true)
        let presenter = FakePresenter()

        let baseline = [
            NotificationTaskState(name: "Daily", command: "Alas", nextRun: "2026-12-27 20:00:00"),
            NotificationTaskState(name: "Weekly", command: "Weekly", nextRun: nil),
        ]
        // First observation is baseline only.
        let hub1 = makeHub(stateFile: stateFile, presenter: presenter)
        let first = await hub1.observeTasks(baseline, settings: settings)
        XCTAssertEqual(first, [])
        let state1 = await hub1.currentState()
        XCTAssertEqual(state1.lastTasks, baseline)
        let persisted = try XCTUnwrap(try AtomicFile.readJSON(NotificationHubState.self, from: stateFile))
        XCTAssertEqual(persisted.lastTasks, baseline)

        // Restart: loaded baseline; unchanged/nil→date/new tasks produce nothing.
        let hub2 = makeHub(stateFile: stateFile, presenter: presenter)
        let noChange = await hub2.observeTasks([
            NotificationTaskState(name: "Daily", command: "Alas", nextRun: "2026-12-27 20:00:00"),
            NotificationTaskState(name: "Weekly", command: "Weekly", nextRun: "2026-12-28 01:00:00"),
            NotificationTaskState(name: "Brand New", command: "New", nextRun: "2026-12-28 02:00:00"),
        ], settings: settings)
        XCTAssertEqual(noChange, [])

        // NextRun moved forward for Daily → completion alert uses new name/time.
        let advanced = await hub2.observeTasks([
            NotificationTaskState(name: "Daily", command: "Alas", nextRun: "2026-12-28 04:00:00"),
            NotificationTaskState(name: "Weekly", command: "Weekly", nextRun: "2026-12-28 01:00:00"),
            NotificationTaskState(name: "Brand New", command: "New", nextRun: "2026-12-28 02:00:00"),
        ], settings: settings)
        XCTAssertEqual(advanced.count, 1)
        let intent = try XCTUnwrap(advanced.first)
        assertIntent(
            intent,
            body: "Daily done · next 2026-12-28 04:00:00",
            level: .info,
            view: .overview,
            event: .taskComplete
        )
        let presented = await presenter.all()
        XCTAssertEqual(presented.count, 1)

        // Same snapshot again: no duplicate alert.
        let repeatSnapshot = await hub2.observeTasks([
            NotificationTaskState(name: "Daily", command: "Alas", nextRun: "2026-12-28 04:00:00"),
            NotificationTaskState(name: "Weekly", command: "Weekly", nextRun: "2026-12-28 01:00:00"),
            NotificationTaskState(name: "Brand New", command: "New", nextRun: "2026-12-28 02:00:00"),
        ], settings: settings)
        XCTAssertEqual(repeatSnapshot, [])

        // Backwards NextRun: no alert.
        let backwards = await hub2.observeTasks([
            NotificationTaskState(name: "Daily", command: "Alas", nextRun: "2026-12-27 04:00:00"),
            NotificationTaskState(name: "Weekly", command: "Weekly", nextRun: "2026-12-28 01:00:00"),
            NotificationTaskState(name: "Brand New", command: "New", nextRun: "2026-12-28 02:00:00"),
        ], settings: settings)
        XCTAssertEqual(backwards, [])
    }

    func testTaskCompletionGatingAndRenamedTaskUsesCurrentName() async throws {
        let workspace = try TestWorkspace(label: "hub-tasks-gate")
        let stateFile = workspace.path("state/notification_state.json")
        let presenter = FakePresenter()
        let hub = makeHub(stateFile: stateFile, presenter: presenter)

        let off = AppSettings(notifyEnabled: true, notifyTaskComplete: false)
        _ = await hub.observeTasks([
            NotificationTaskState(name: "Old Name", command: "Alas", nextRun: "2026-12-27 20:00:00"),
        ], settings: off)
        let gated = await hub.observeTasks([
            NotificationTaskState(name: "New Name", command: "Alas", nextRun: "2026-12-28 20:00:00"),
        ], settings: off)
        XCTAssertEqual(gated, [])
        let presentedOff = await presenter.count()
        XCTAssertEqual(presentedOff, 0)

        // Baseline updated while gated: re-enabling with same snapshot won't alert.
        let on = AppSettings(language: "zh-CN", notifyEnabled: true, notifyTaskComplete: true)
        let stale = await hub.observeTasks([
            NotificationTaskState(name: "New Name", command: "Alas", nextRun: "2026-12-28 20:00:00"),
        ], settings: on)
        XCTAssertEqual(stale, [])

        // Next forward movement alerts with the current display name.
        let fired = await hub.observeTasks([
            NotificationTaskState(name: "New Name 2", command: "Alas", nextRun: "2026-12-29 20:00:00"),
        ], settings: on)
        XCTAssertEqual(fired.count, 1)
        let intent = try XCTUnwrap(fired.first)
        assertIntent(
            intent,
            body: "New Name 2 完成 · 下次 2026-12-29 20:00:00",
            level: .info,
            view: .overview,
            event: .taskComplete
        )

        // Master switch off also gates tasks.
        _ = await hub.observeTasks([
            NotificationTaskState(name: "New Name 2", command: "Alas", nextRun: "2026-12-30 20:00:00"),
        ], settings: AppSettings(notifyEnabled: false, notifyTaskComplete: true))
        let presentedAfterMasterOff = await presenter.count()
        XCTAssertEqual(presentedAfterMasterOff, 1)
    }

    // MARK: Hub: emulator incidents

    func testEmulatorIncidentNotificationsForAllFourKinds() async throws {
        let workspace = try TestWorkspace(label: "hub-emu")
        let presenter = FakePresenter()
        let hub = makeHub(stateFile: workspace.path("state/notification_state.json"), presenter: presenter)
        let settings = AppSettings(language: "zh-CN", notifyEmulatorEvents: true)

        let died = await hub.handleEmulatorEvent(
            EmuEvent(avd: "Azurelane", incident: .died),
            settings: settings
        )
        XCTAssertEqual(died.count, 1)
        assertIntent(
            try XCTUnwrap(died.first),
            body: "模拟器事件（Azurelane）：crashed, no auto-revive (restart manually if unintended)",
            level: .warning,
            view: .emulators,
            event: .emulatorIncident
        )

        let revived = await hub.handleEmulatorIncident(
            avd: "Azurelane",
            incident: .crashRevived,
            settings: settings
        )
        XCTAssertEqual(revived.count, 1)
        assertIntent(
            try XCTUnwrap(revived.first),
            body: "模拟器事件（Azurelane）：crashed, auto-revived",
            level: .info,
            view: .emulators,
            event: .emulatorIncident
        )

        let halt = await hub.handleEmulatorEvent(
            EmuEvent(avd: "Arknight", incident: .crashHalt),
            settings: settings
        )
        XCTAssertEqual(halt.count, 1)
        assertIntent(
            try XCTUnwrap(halt.first),
            body: "模拟器事件（Arknight）：crash-loop halt, manual start required",
            level: .error,
            view: .emulators,
            event: .emulatorIncident
        )

        let stuck = await hub.handleEmulatorEvent(
            EmuEvent(avd: "Endfield", incident: .stuck),
            settings: settings
        )
        XCTAssertEqual(stuck.count, 1)
        assertIntent(
            try XCTUnwrap(stuck.first),
            body: "模拟器事件（Endfield）：guest stuck (adb unresponsive)",
            level: .warning,
            view: .emulators,
            event: .emulatorIncident
        )

        let all = await presenter.all()
        XCTAssertEqual(all.count, 4)
        XCTAssertEqual(all.map(\.body), [
            "模拟器事件（Azurelane）：crashed, no auto-revive (restart manually if unintended)",
            "模拟器事件（Azurelane）：crashed, auto-revived",
            "模拟器事件（Arknight）：crash-loop halt, manual start required",
            "模拟器事件（Endfield）：guest stuck (adb unresponsive)",
        ])
        XCTAssertTrue(all.allSatisfy { $0.viewTarget == .emulators })
    }

    func testEmulatorNotificationSettingsGatingAndLocalization() async throws {
        let workspace = try TestWorkspace(label: "hub-emu-gate")
        let presenter = FakePresenter()
        let hub = makeHub(stateFile: workspace.path("state/notification_state.json"), presenter: presenter)

        let masterOff = AppSettings(notifyEnabled: false, notifyEmulatorEvents: true)
        let suppressed1 = await hub.handleEmulatorEvent(EmuEvent(avd: "Azurelane", incident: .died), settings: masterOff)
        XCTAssertEqual(suppressed1, [])

        let eventOff = AppSettings(notifyEnabled: true, notifyEmulatorEvents: false)
        let suppressed2 = await hub.handleEmulatorEvent(EmuEvent(avd: "Azurelane", incident: .died), settings: eventOff)
        XCTAssertEqual(suppressed2, [])
        let presentedNone = await presenter.count()
        XCTAssertEqual(presentedNone, 0)

        let en = AppSettings(language: "en-US", notifyEnabled: true, notifyEmulatorEvents: true)
        let english = await hub.handleEmulatorEvent(EmuEvent(avd: "Azurelane", incident: .died), settings: en)
        XCTAssertEqual(english.first?.body, "Emulator incident (Azurelane): crashed, no auto-revive (restart manually if unintended)")
        let ja = AppSettings(language: "ja-JP", notifyEnabled: true, notifyEmulatorEvents: true)
        let japanese = await hub.handleEmulatorEvent(EmuEvent(avd: "Azurelane", incident: .stuck), settings: ja)
        XCTAssertEqual(japanese.first?.body, "エミュレーターイベント（Azurelane）：guest stuck (adb unresponsive)")
    }

    // MARK: Hub: OnePush relay

    func testRelayHonestNoOpWhenUnconfiguredOrDisabled() async throws {
        let workspace = try TestWorkspace(label: "hub-relay-nop")
        let relay = FakeRelayClient()
        let hub = makeHub(stateFile: workspace.path("state/notification_state.json"), relayClient: relay)
        let intent = makeIntent(body: "hello")
        let enabled = AppSettings(notifyEnabled: true, notifyOnepush: true)

        for config in [nil, "", "   \n", "provider: null", "provider: none", "provider: ~", "bark_key: abc"] as [String?] {
            let deliveries = await hub.relay(
                intents: [intent],
                settings: enabled,
                onepushConfigText: config,
                instance: "alas"
            )
            XCTAssertEqual(deliveries.count, 1)
            XCTAssertEqual(deliveries.first?.outcome, .skippedUnconfigured)
            XCTAssertEqual(deliveries.first?.outcome.ok, true)
            XCTAssertEqual(deliveries.first?.outcome.pushed, false)
            XCTAssertEqual(deliveries.first?.outcome.configured, false)
            XCTAssertEqual(deliveries.first?.payload.content, "hello")
        }
        let callsAfterUnconfigured = await relay.allRequests()
        XCTAssertEqual(callsAfterUnconfigured.count, 0)

        // notifyOnepush off → skippedDisabled, never calls the transport.
        let disabled = AppSettings(notifyEnabled: true, notifyOnepush: false)
        let disabledDeliveries = await hub.relay(
            intents: [intent],
            settings: disabled,
            onepushConfigText: "provider: bark"
        )
        XCTAssertEqual(disabledDeliveries.map(\.outcome), [.skippedDisabled])
        XCTAssertEqual(disabledDeliveries.first?.outcome.ok, true)
        XCTAssertEqual(disabledDeliveries.first?.outcome.pushed, false)
        let callsAfterDisabled = await relay.allRequests()
        XCTAssertEqual(callsAfterDisabled.count, 0)

        // Master switch off → skippedDisabled even with notifyOnepush on + config.
        let masterOff = AppSettings(notifyEnabled: false, notifyOnepush: true)
        let masterDeliveries = await hub.relay(
            intents: [intent],
            settings: masterOff,
            onepushConfigText: "provider: bark"
        )
        XCTAssertEqual(masterDeliveries.map(\.outcome), [.skippedDisabled])
        let callsAfterMaster = await relay.allRequests()
        XCTAssertEqual(callsAfterMaster.count, 0)
    }

    func testRelayConfiguredSendsPayloadAndSurfacesBridgeFlags() async throws {
        let workspace = try TestWorkspace(label: "hub-relay-send")
        let relay = FakeRelayClient()
        let hub = makeHub(stateFile: workspace.path("state/notification_state.json"), relayClient: relay)
        let settings = AppSettings(notifyEnabled: true, notifyOnepush: true)
        let intent = makeIntent(body: "hello relay")

        let delivered = await hub.relay(
            intents: [intent],
            settings: settings,
            onepushConfigText: "provider: bark\nbark_key: secret",
            instance: "alas"
        )
        XCTAssertEqual(delivered.count, 1)
        let outcome = try XCTUnwrap(delivered.first?.outcome)
        XCTAssertEqual(outcome, .sent(OnePushSendResult(pushed: true, configured: true, instance: "alas")))
        XCTAssertTrue(outcome.ok)
        XCTAssertTrue(outcome.pushed)
        XCTAssertTrue(outcome.configured)
        XCTAssertEqual(delivered.first?.payload.request, NotifyRequest(title: "ALAS", content: "hello relay", instance: "alas"))
        let requests = await relay.allRequests()
        XCTAssertEqual(requests, [NotifyRequest(title: "ALAS", content: "hello relay", instance: "alas")])

        // Bridge honest configured=false/pushed=false is preserved verbatim.
        await relay.setResponse(NotifyResponse(ok: true, pushed: false, configured: false, instance: "alas"))
        let unconfiguredResponse = await hub.relay(
            intents: [intent],
            settings: settings,
            onepushConfigText: "provider: bark"
        )
        XCTAssertEqual(
            unconfiguredResponse.first?.outcome,
            .sent(OnePushSendResult(pushed: false, configured: false, instance: "alas"))
        )
        XCTAssertEqual(unconfiguredResponse.first?.outcome.pushed, false)
        XCTAssertEqual(unconfiguredResponse.first?.outcome.configured, false)

        // Empty body: skipped locally without hitting bridge (400 guard).
        await relay.setResponse(NotifyResponse(ok: true, pushed: true, configured: true, instance: "alas"))
        let callsBeforeEmpty = await relay.allRequests()
        let emptyBody = await hub.relay(
            intents: [makeIntent(body: "   ")],
            settings: settings,
            onepushConfigText: "provider: bark"
        )
        XCTAssertEqual(emptyBody.map(\.outcome), [.skippedEmptyContent])
        let callsAfterEmpty = await relay.allRequests()
        XCTAssertEqual(callsAfterEmpty.count, callsBeforeEmpty.count)

        // Transport failure → failed outcome, never a fake sent.
        await relay.setThrow(true)
        let failed = await hub.relay(
            intents: [intent],
            settings: settings,
            onepushConfigText: "provider: bark"
        )
        let failedOutcome = try XCTUnwrap(failed.first?.outcome)
        XCTAssertFalse(failedOutcome.ok)
        XCTAssertFalse(failedOutcome.pushed)
        XCTAssertFalse(failedOutcome.configured)
        if case .failed(let detail) = failedOutcome {
            XCTAssertTrue(detail.contains("relay transport down"))
        } else {
            XCTFail("expected failed outcome")
        }

        // No relay client wired: configured push fails honestly.
        let noClientHub = makeHub(stateFile: workspace.path("state/other_state.json"))
        let missingClient = await noClientHub.relay(
            intents: [intent],
            settings: settings,
            onepushConfigText: "provider: bark"
        )
        XCTAssertEqual(missingClient.map(\.outcome), [.failed("relay-client-unavailable")])
    }

    // MARK: Persistence

    func testStateFileAtomicUnderStateDirAndCorruptFileTolerant() async throws {
        let workspace = try TestWorkspace(label: "hub-persist")
        let paths = workspace.makePaths(profile: .dev)
        let stateFile = NotificationHub.defaultStateFile(paths: paths)
        XCTAssertTrue(stateFile.path.hasPrefix(paths.stateDir.path))
        XCTAssertEqual(stateFile.lastPathComponent, "notification_state.json")

        let presenter = FakePresenter()
        let hub = NotificationHub(paths: paths, now: { hubNow }, presenter: presenter)
        let settings = AppSettings(notifySchedulerDeath: true)
        _ = await hub.observeScheduler(
            SchedulerObservation(alive: true, lifecycleState: 1, backendRunning: true),
            settings: settings
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: stateFile.path))
        let directoryEntries = try FileManager.default.contentsOfDirectory(atPath: paths.stateDir.path)
        XCTAssertEqual(directoryEntries, ["notification_state.json"]) // no temp leftovers

        // Corrupt file: hub loads defaults silently and recovers by rewriting.
        try Data("{not json".utf8).write(to: stateFile)
        let recovered = NotificationHub(paths: paths, now: { hubNow }, presenter: presenter)
        let recoveredState = await recovered.currentState()
        XCTAssertEqual(recoveredState, NotificationHubState())
        let aliveBaseline = await recovered.observeScheduler(
            SchedulerObservation(alive: true, lifecycleState: 1, backendRunning: true),
            settings: settings
        )
        XCTAssertEqual(aliveBaseline, [])
        let rewritten = try XCTUnwrap(try AtomicFile.readJSON(NotificationHubState.self, from: stateFile))
        XCTAssertEqual(rewritten.lastAlive, true)
        XCTAssertEqual(rewritten.lastLifecycleState, 1)

        // Partial JSON (older/missing keys) decodes tolerantly.
        try Data("{\"deadStreak\": 7}".utf8).write(to: stateFile)
        let partial = NotificationHub(paths: paths, now: { hubNow })
        let partialState = await partial.currentState()
        XCTAssertEqual(partialState.deadStreak, 7)
        XCTAssertFalse(partialState.deathNotified)
        XCTAssertNil(partialState.lastAlive)
        XCTAssertNil(partialState.lastTasks)
    }
}
