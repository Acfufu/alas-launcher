import Darwin
import XCTest
@testable import AlasCore

private final class SupervisorFixture {
    let workspace: TestWorkspace
    let paths: AppPaths
    let port: Int
    let settings: AppSettings
    let shellLog: ShellLog
    let supervisor: BridgeSupervisor
    let runtimeStore: RuntimeFileStore

    private init(
        workspace: TestWorkspace,
        paths: AppPaths,
        port: Int,
        settings: AppSettings,
        shellLog: ShellLog,
        supervisor: BridgeSupervisor,
        runtimeStore: RuntimeFileStore
    ) {
        self.workspace = workspace
        self.paths = paths
        self.port = port
        self.settings = settings
        self.shellLog = shellLog
        self.supervisor = supervisor
        self.runtimeStore = runtimeStore
    }

    static func make(
        label: String,
        readinessTimeout: TimeInterval = 5,
        stopGracePeriod: TimeInterval = 0.5,
        startTimeout: TimeInterval = 15
    ) throws -> SupervisorFixture {
        let workspace = try TestWorkspace(label: label)
        let paths = workspace.makePaths(profile: .dev, useResources: true)
        try FakeBridgeModule.install(into: workspace)
        _ = try TestRuntime.installVenvPython(venvDir: paths.venvDir)
        try paths.ensureDirectories()
        let port = try TestRuntime.freePort()
        var settings = AppSettings.defaults(profile: .dev)
        settings.port = port
        let shellLog = ShellLog(fileURL: paths.shellLogFile, level: .debug, subsystem: nil)
        let runtimeStore = RuntimeFileStore(paths: paths)
        let supervisor = BridgeSupervisor(
            paths: paths,
            cleaner: StaleProcessCleaner(gracePeriod: 0.3),
            runtimeStore: runtimeStore,
            readinessTimeout: readinessTimeout,
            readinessPollInterval: 0.05,
            stopGracePeriod: stopGracePeriod,
            startTimeout: startTimeout,
            shellLog: shellLog
        )
        return SupervisorFixture(
            workspace: workspace,
            paths: paths,
            port: port,
            settings: settings,
            shellLog: shellLog,
            supervisor: supervisor,
            runtimeStore: runtimeStore
        )
    }

    func writeMode(_ mode: String) throws {
        try writeFile(paths.runtimeDir.appendingPathComponent("fake_bridge_mode"), mode)
    }

    func removeMode() {
        try? FileManager.default.removeItem(at: paths.runtimeDir.appendingPathComponent("fake_bridge_mode"))
    }

    func envDump() throws -> [String: Any] {
        let url = paths.runtimeDir.appendingPathComponent("bridge_env_dump.json")
        let object = try JSONSerialization.jsonObject(with: Data(contentsOf: url))
        guard let dict = object as? [String: Any] else {
            throw TestFailure("env dump is not a dictionary")
        }
        return dict
    }
}

final class BridgeSupervisorTests: XCTestCase {
    func testStartInjectsEnvWritesRuntimeJSONAndHealthWorks() async throws {
        let fixture = try SupervisorFixture.make(label: "sup-start")
        let supervisorForTeardown = fixture.supervisor
        addTeardownBlock { await supervisorForTeardown.shutdown() }

        let info = try await fixture.supervisor.start(settings: fixture.settings)
        XCTAssertEqual(info.port, fixture.port)
        XCTAssertGreaterThan(info.pid, 0)
        XCTAssertEqual(info.token.count, 64)
        XCTAssertTrue(info.token.allSatisfy(\.isHexDigit))

        // runtime.json written atomically with mode 0600 and exact contents.
        XCTAssertEqual(fixture.runtimeStore.load(), info)
        let mode = posixMode(fixture.paths.runtimeFile)
        XCTAssertEqual(mode, 0o600)
        let raw = try JSONSerialization.jsonObject(with: Data(contentsOf: fixture.paths.runtimeFile))
        let rawDict = try XCTUnwrap(raw as? [String: Any])
        XCTAssertEqual(rawDict["port"] as? Int, fixture.port)
        XCTAssertEqual(rawDict["token"] as? String, info.token)
        XCTAssertEqual((rawDict["pid"] as? NSNumber)?.int32Value, info.pid)

        // Status reflects the running child.
        let status = await fixture.supervisor.status()
        XCTAssertEqual(status.state, .running)
        XCTAssertEqual(status.pid, info.pid)
        XCTAssertEqual(status.port, fixture.port)
        XCTAssertNotNil(status.startedAt)

        // ENV contract as observed by the child.
        let env = try fixture.envDump()
        XCTAssertEqual(env["ALAS_BRIDGE_TOKEN"] as? String, info.token)
        XCTAssertEqual(env["ALAS_BRIDGE_PORT"] as? String, String(fixture.port))
        XCTAssertEqual(env["ALAS_BRIDGE_HOST"] as? String, "127.0.0.1")
        XCTAssertEqual(env["ALAS_OCR_BACKEND"] as? String, "cpu")
        XCTAssertEqual(env["ALAS_OCR_MODEL_DIR"] as? String, fixture.paths.modelsDir.path)
        XCTAssertEqual(
            env["PYTHONPATH"] as? String,
            fixture.paths.runtimeDir.path + ":" + fixture.workspace.resources.path
        )
        XCTAssertEqual(env["PYTHONDONTWRITEBYTECODE"] as? String, "1")
        XCTAssertEqual(env["PYTHONUNBUFFERED"] as? String, "1")
        XCTAssertEqual(env["ALAS_PROFILE"] as? String, "dev")

        // CWD = runtime projection, child leads its own process group.
        XCTAssertEqual(try readText(fixture.paths.runtimeDir.appendingPathComponent("bridge_cwd.txt")), fixture.paths.runtimeDir.path)
        XCTAssertEqual(
            try readText(fixture.paths.runtimeDir.appendingPathComponent("bridge_pid.txt")),
            String(info.pid)
        )
        XCTAssertEqual(
            try readText(fixture.paths.runtimeDir.appendingPathComponent("bridge_pgid.txt")),
            String(info.pid)
        )
        XCTAssertTrue(fileExists(fixture.paths.bridgeLogFile))

        // Health via typed client: authorized succeeds, wrong token is 401.
        let client = BridgeClient(port: fixture.port, token: info.token)
        let health = try await client.health()
        XCTAssertEqual(health.status, "ok")
        XCTAssertEqual(health.bridgePID, Int(info.pid))
        XCTAssertEqual(health.port, fixture.port)

        let badClient = BridgeClient(port: fixture.port, token: "{{SECRET_zzzzzzzz}}")
        do {
            _ = try await badClient.health()
            XCTFail("expected unauthorized for wrong token")
        } catch let error as BridgeClientError {
            guard case .unauthorized = error else {
                XCTFail("expected unauthorized, got \(error)")
                return
            }
        }

        // Stop tears down the child and cleans runtime.json.
        try await fixture.supervisor.stop()
        let stopped = await fixture.supervisor.status()
        XCTAssertEqual(stopped.state, .stopped)
        XCTAssertNil(stopped.pid)
        XCTAssertFalse(fileExists(fixture.paths.runtimeFile))
        XCTAssertNil(fixture.runtimeStore.load())
        let gone = await waitUntilProcessGone(info.pid, timeout: 5)
        XCTAssertTrue(gone, "child pid \(info.pid) should be gone (no zombie)")
    }

    func testDoubleStartIsRejectedAndStopIsIdempotent() async throws {
        let fixture = try SupervisorFixture.make(label: "sup-double")
        let supervisorForTeardown = fixture.supervisor
        addTeardownBlock { await supervisorForTeardown.shutdown() }

        let info = try await fixture.supervisor.start(settings: fixture.settings)
        do {
            _ = try await fixture.supervisor.start(settings: fixture.settings)
            XCTFail("expected alreadyRunning")
        } catch let error as BridgeSupervisor.SupervisorError {
            XCTAssertEqual(error, .alreadyRunning)
        }

        try await fixture.supervisor.stop()
        assertTrue(await waitUntilProcessGone(info.pid, timeout: 5))
        XCTAssertFalse(fileExists(fixture.paths.runtimeFile))

        // Second stop is a no-op.
        try await fixture.supervisor.stop()
        let status = await fixture.supervisor.status()
        XCTAssertEqual(status.state, .stopped)
        XCTAssertFalse(fileExists(fixture.paths.runtimeFile))
    }

    func testStopEscalatesToSIGKILLWhenSIGTERMIgnored() async throws {
        let fixture = try SupervisorFixture.make(
            label: "sup-ignoreterm",
            readinessTimeout: 5,
            stopGracePeriod: 0.4
        )
        let supervisorForTeardown = fixture.supervisor
        addTeardownBlock { await supervisorForTeardown.shutdown() }
        try fixture.writeMode("ignore_term")

        let info = try await fixture.supervisor.start(settings: fixture.settings)
        XCTAssertGreaterThan(info.pid, 0)

        let started = Date()
        try await fixture.supervisor.stop()
        let elapsed = Date().timeIntervalSince(started)
        XCTAssertGreaterThanOrEqual(elapsed, 0.3, "should have waited the SIGTERM grace period")
        XCTAssertLessThan(elapsed, 5.0, "should escalate to SIGKILL after grace")

        assertTrue(await waitUntilProcessGone(info.pid, timeout: 5))
        XCTAssertFalse(fileExists(fixture.paths.runtimeFile))
        let status = await fixture.supervisor.status()
        XCTAssertEqual(status.state, .stopped)
    }

    func testEarlyExitSurfacesLogTailAndCleansRuntimeFile() async throws {
        let fixture = try SupervisorFixture.make(label: "sup-early")
        let supervisorForTeardown = fixture.supervisor
        addTeardownBlock { await supervisorForTeardown.shutdown() }
        try fixture.writeMode("exit_early")

        do {
            _ = try await fixture.supervisor.start(settings: fixture.settings)
            XCTFail("expected exitedEarly")
        } catch let error as BridgeSupervisor.SupervisorError {
            guard case .exitedEarly(let exitCode, let logTail) = error else {
                XCTFail("expected exitedEarly, got \(error)")
                return
            }
            XCTAssertEqual(exitCode, 3)
            XCTAssertTrue(logTail.contains("fake bridge exiting early"), "log tail: \(logTail)")
            XCTAssertTrue(logTail.contains("fake bridge error detail on stderr"), "log tail: \(logTail)")
        }
        XCTAssertFalse(fileExists(fixture.paths.runtimeFile))
        let status = await fixture.supervisor.status()
        XCTAssertEqual(status.state, .stopped)
        XCTAssertNil(status.pid)

        // A healthy start works afterwards.
        fixture.removeMode()
        let info = try await fixture.supervisor.start(settings: fixture.settings)
        XCTAssertEqual(info.port, fixture.port)
        try await fixture.supervisor.stop()
        assertTrue(await waitUntilProcessGone(info.pid, timeout: 5))
    }

    func testReadinessTimeoutKillsChildAndCleansRuntimeFile() async throws {
        let fixture = try SupervisorFixture.make(label: "sup-nohealth", readinessTimeout: 0.4)
        let supervisorForTeardown = fixture.supervisor
        addTeardownBlock { await supervisorForTeardown.shutdown() }
        try fixture.writeMode("no_health")

        let started = Date()
        do {
            _ = try await fixture.supervisor.start(settings: fixture.settings)
            XCTFail("expected readinessTimeout")
        } catch let error as BridgeSupervisor.SupervisorError {
            guard case .readinessTimeout(let seconds, let logTail) = error else {
                XCTFail("expected readinessTimeout, got \(error)")
                return
            }
            XCTAssertEqual(seconds, 0.4, accuracy: 0.0001)
            XCTAssertTrue(logTail.contains("fake bridge"), "log tail: \(logTail)")
        }
        let elapsed = Date().timeIntervalSince(started)
        XCTAssertGreaterThanOrEqual(elapsed, 0.35)
        XCTAssertLessThan(elapsed, 10)

        XCTAssertFalse(fileExists(fixture.paths.runtimeFile))
        let status = await fixture.supervisor.status()
        XCTAssertEqual(status.state, .stopped)
        XCTAssertNil(status.pid)

        // The non-healthy child was killed and reaped: find its pid from the dump.
        let pidText = try readText(fixture.paths.runtimeDir.appendingPathComponent("bridge_pid.txt"))
        let pid = try XCTUnwrap(Int32(pidText))
        assertTrue(await waitUntilProcessGone(pid, timeout: 5), "timed-out child \(pid) should be killed")
    }

    func testStartWithoutVenvPythonFailsWithMissingResource() async throws {
        let fixture = try SupervisorFixture.make(label: "sup-missing")
        let supervisorForTeardown = fixture.supervisor
        addTeardownBlock { await supervisorForTeardown.shutdown() }
        let python = fixture.paths.venvDir.appendingPathComponent("bin/python")
        try FileManager.default.removeItem(at: python)

        do {
            _ = try await fixture.supervisor.start(settings: fixture.settings)
            XCTFail("expected missingResource")
        } catch let error as BridgeSupervisor.SupervisorError {
            guard case .missingResource(let message) = error else {
                XCTFail("expected missingResource, got \(error)")
                return
            }
            XCTAssertTrue(message.contains("venv python"), "message: \(message)")
        }
        XCTAssertFalse(fileExists(fixture.paths.runtimeFile))
    }

    func testShellLogRecordsStartReadyStopWithoutToken() async throws {
        let fixture = try SupervisorFixture.make(label: "sup-log")
        let supervisorForTeardown = fixture.supervisor
        addTeardownBlock { await supervisorForTeardown.shutdown() }

        let info = try await fixture.supervisor.start(settings: fixture.settings)
        try await fixture.supervisor.stop()

        let log = try readText(fixture.paths.shellLogFile)
        XCTAssertTrue(log.contains("INFO  bridge  bridge spawned"), "log: \(log)")
        XCTAssertTrue(log.contains("INFO  bridge  bridge ready"), "log: \(log)")
        XCTAssertTrue(log.contains("bridge stop requested"), "log: \(log)")
        XCTAssertTrue(log.contains("INFO  bridge  bridge stopped"), "log: \(log)")
        XCTAssertTrue(log.contains("pid=\(info.pid)"), "log: \(log)")
        XCTAssertFalse(log.contains(info.token), "token leaked into shell.log: \(log)")
        XCTAssertFalse(log.contains("Bearer"), "authorization leaked into shell.log: \(log)")
    }

    func testUnexpectedExitAfterReadyIsLoggedAndClearsRuntime() async throws {
        let fixture = try SupervisorFixture.make(label: "sup-exit")
        let supervisorForTeardown = fixture.supervisor
        addTeardownBlock { await supervisorForTeardown.shutdown() }

        let info = try await fixture.supervisor.start(settings: fixture.settings)
        XCTAssertEqual(kill(info.pid, SIGKILL), 0)

        let logPath = fixture.paths.shellLogFile
        let logged = await waitUntil(timeout: 5) {
            (try? readText(logPath))?.contains("bridge exited unexpectedly") == true
        }
        XCTAssertTrue(logged, "log: \((try? readText(logPath)) ?? "<unreadable>")")
        let log = try readText(logPath)
        XCTAssertTrue(log.contains("ERROR  bridge  bridge exited unexpectedly"), "log: \(log)")
        XCTAssertTrue(log.contains("exit_code=137"), "log: \(log)")
        XCTAssertTrue(log.contains("signal=9"), "log: \(log)")
        XCTAssertTrue(log.contains("port=\(fixture.port)"), "log: \(log)")
        XCTAssertFalse(log.contains(info.token), "token leaked into shell.log: \(log)")

        let removed = await waitUntil(timeout: 5) { !fileExists(fixture.paths.runtimeFile) }
        XCTAssertTrue(removed, "runtime.json should be removed after unexpected exit")
        let status = await fixture.supervisor.status()
        XCTAssertEqual(status.state, .stopped)
    }

    func testStartFailureLogsSummary() async throws {
        let fixture = try SupervisorFixture.make(label: "sup-start-log")
        let supervisorForTeardown = fixture.supervisor
        addTeardownBlock { await supervisorForTeardown.shutdown() }
        try fixture.writeMode("exit_early")

        _ = try? await fixture.supervisor.start(settings: fixture.settings)

        let log = try readText(fixture.paths.shellLogFile)
        XCTAssertTrue(log.contains("ERROR  bridge  bridge start failed"), "log: \(log)")
        XCTAssertTrue(log.contains("exited before ready (exit_code=3)"), "log: \(log)")
    }
}
