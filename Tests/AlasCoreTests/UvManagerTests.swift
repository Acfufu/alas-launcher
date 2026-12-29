import XCTest
@testable import AlasCore

final class UvManagerTests: XCTestCase {
    private struct Fixture {
        let workspace: TestWorkspace
        let paths: AppPaths
        let environmentDir: URL
        let lockHash: String
    }

    private func makeFixture(label: String, lockContent: String = "version = 1\nname = \"alas\"\n") throws -> Fixture {
        let workspace = try TestWorkspace(label: label)
        let paths = workspace.makePaths(profile: .dev, useResources: true)
        let envDir = try XCTUnwrap(paths.pythonEnvResourcesDir)
        try writeFile(envDir.appendingPathComponent("pyproject.toml"), "[project]\nname = \"alas-env\"\n")
        try writeFile(envDir.appendingPathComponent("uv.lock"), lockContent)
        return Fixture(
            workspace: workspace,
            paths: paths,
            environmentDir: envDir,
            lockHash: Hashing.sha256Hex(lockContent)
        )
    }

    private func makeFakeUv(_ url: URL) throws -> URL {
        try writeScript(url, "#!/bin/sh\necho \"fake uv $@\"\nexit 0\n")
    }

    // MARK: Resolution

    func testResolveUvPrecedenceOverrideFixedHomeAndPATH() throws {
        let fixture = try makeFixture(label: "uv-resolve")
        let ws = fixture.workspace
        let custom = try makeFakeUv(ws.path("custom/uv"))
        let fixed = try makeFakeUv(ws.path("fixed/uv"))
        let homeUv = try makeFakeUv(ws.home.appendingPathComponent(".local/bin/uv"))
        let pathDir = ws.path("pathbin")
        _ = try makeFakeUv(pathDir.appendingPathComponent("uv"))

        // 1. Settings override wins over everything (including fixed candidates).
        let withFixed = UvManager(paths: fixture.paths, fixedCandidates: [fixed.path])
        let override = try withFixed.resolveUv(overridePath: custom.path)
        XCTAssertEqual(override.executable.path, custom.path)
        XCTAssertEqual(override.source, "settings.uvPath")

        // 2. Tilde expansion is relative to the injected home directory.
        let tildeUv = try makeFakeUv(ws.home.appendingPathComponent("bin-tools/uv"))
        let tilde = try UvManager(paths: fixture.paths, fixedCandidates: []).resolveUv(overridePath: "~/bin-tools/uv")
        XCTAssertEqual(tilde.executable.path, tildeUv.path)
        XCTAssertEqual(tilde.source, "settings.uvPath")

        // 3. Invalid overrides fail loudly instead of silently falling back.
        let missingPath = ws.path("nope/uv")
        XCTAssertThrowsError(try withFixed.resolveUv(overridePath: missingPath.path)) { error in
            XCTAssertEqual(error as? UvManager.UvError, .overrideNotFound(missingPath.path))
        }
        let missingTilde = ws.home.appendingPathComponent("missing/uv").path
        XCTAssertThrowsError(try withFixed.resolveUv(overridePath: "~/missing/uv")) { error in
            XCTAssertEqual(error as? UvManager.UvError, .overrideNotFound(missingTilde))
        }
        // A directory or non-executable file is not a valid override.
        let directoryOverride = ws.path("custom")
        XCTAssertThrowsError(try withFixed.resolveUv(overridePath: directoryOverride.path)) { error in
            XCTAssertEqual(error as? UvManager.UvError, .overrideNotFound(directoryOverride.path))
        }
        let nonExecutable = ws.path("fixed/not-executable")
        try writeFile(nonExecutable, "plain text", permissions: 0o644)
        XCTAssertThrowsError(try withFixed.resolveUv(overridePath: nonExecutable.path)) { error in
            XCTAssertEqual(error as? UvManager.UvError, .overrideNotFound(nonExecutable.path))
        }

        // 4. Fixed candidates beat ~/.local/bin/uv.
        let fixedWins = try withFixed.resolveUv()
        XCTAssertEqual(fixedWins.executable.path, fixed.path)
        XCTAssertEqual(fixedWins.source, fixed.path)

        // 5. ~/.local/bin/uv beats PATH when no fixed candidate exists.
        let homeManager = UvManager(
            paths: fixture.paths,
            environment: ["PATH": pathDir.path],
            fixedCandidates: []
        )
        let homeResolution = try homeManager.resolveUv()
        XCTAssertEqual(homeResolution.executable.path, homeUv.path)
        XCTAssertEqual(homeResolution.source, homeUv.path)

        // 6. PATH lookup scans directories left to right.
        try FileManager.default.removeItem(at: homeUv)
        let pathResolution = try homeManager.resolveUv()
        XCTAssertEqual(pathResolution.executable.path, pathDir.appendingPathComponent("uv").path)
        XCTAssertEqual(pathResolution.source, "PATH")

        // 7. Empty override string behaves like nil.
        let blankOverride = try homeManager.resolveUv(overridePath: "   ")
        XCTAssertEqual(blankOverride.source, "PATH")

        // 8. Nothing found => typed uvNotFound listing candidates + PATH.
        try FileManager.default.removeItem(at: pathDir.appendingPathComponent("uv"))
        let emptyManager = UvManager(
            paths: fixture.paths,
            environment: ["PATH": "\(ws.path("empty-a")):\(ws.path("empty-b"))"],
            fixedCandidates: []
        )
        XCTAssertThrowsError(try emptyManager.resolveUv()) { error in
            guard case .uvNotFound(let searched)? = error as? UvManager.UvError else {
                XCTFail("expected uvNotFound, got \(error)")
                return
            }
            XCTAssertEqual(searched.count, 2)
            XCTAssertEqual(searched.first, ws.home.appendingPathComponent(".local/bin/uv").path)
            XCTAssertEqual(searched.last, "PATH")
        }
    }

    func testResolveUvPrefersFirstPATHDirectoryWithExecutable() throws {
        let fixture = try makeFixture(label: "uv-path-order")
        let ws = fixture.workspace
        let firstDir = ws.path("first")
        let secondDir = ws.path("second")
        try FileManager.default.createDirectory(at: firstDir, withIntermediateDirectories: true)
        let secondUv = try makeFakeUv(secondDir.appendingPathComponent("uv"))
        let manager = UvManager(
            paths: fixture.paths,
            environment: ["PATH": "\(firstDir.path):\(secondDir.path)"],
            fixedCandidates: []
        )
        let resolution = try manager.resolveUv()
        XCTAssertEqual(resolution.executable.path, secondUv.path)
        XCTAssertEqual(resolution.source, "PATH")
    }

    func testDefaultResolutionOnHostWhenUvIsInstalled() throws {
        let workspace = try TestWorkspace(label: "uv-host")
        let paths = workspace.makePaths(useResources: false)
        let manager = UvManager(paths: paths)
        do {
            let resolution = try manager.resolveUv()
            XCTAssertTrue(FileManager.default.isExecutableFile(atPath: resolution.executable.path))
            XCTAssertTrue(FileManager.default.fileExists(atPath: resolution.executable.path))
        } catch let error as UvManager.UvError {
            if case .uvNotFound = error {
                throw XCTSkip("uv is not installed on this host")
            }
            throw error
        }
    }

    // MARK: Lock hash

    func testLockHashComputationAndMissingLock() throws {
        let fixture = try makeFixture(label: "uv-lock", lockContent: "version = 1\nrevision = 3\n")
        let manager = UvManager(paths: fixture.paths)

        XCTAssertEqual(try manager.lockFileURL().path, fixture.environmentDir.appendingPathComponent("uv.lock").path)
        XCTAssertEqual(try manager.computeLockHash(), fixture.lockHash)
        XCTAssertEqual(fixture.lockHash.count, 64)

        let lockURL = fixture.environmentDir.appendingPathComponent("uv.lock")
        try FileManager.default.removeItem(at: lockURL)
        XCTAssertThrowsError(try manager.computeLockHash()) { error in
            XCTAssertEqual(error as? UvManager.UvError, .lockMissing(lockURL))
        }

        let barePaths = AppPaths(profile: .dev, homeDirectory: fixture.workspace.home, resourcesRoot: nil)
        let bareManager = UvManager(paths: barePaths)
        XCTAssertThrowsError(try bareManager.computeLockHash()) { error in
            guard case .lockMissing? = error as? UvManager.UvError else {
                XCTFail("expected lockMissing, got \(error)")
                return
            }
        }
    }

    // MARK: ensureEnvironment

    func testEnsureEnvironmentSkipsWhenLockMatchesAndVenvPythonExists() async throws {
        let fixture = try makeFixture(label: "uv-skip")
        let runner = RecordingCommandRunner { _ in
            CommandOutput(exitCode: 99, stdout: "", stderr: "must not run")
        }
        let manager = UvManager(paths: fixture.paths, runner: runner)
        let stateStore = SyncStateStore(paths: fixture.paths)
        let existing = SyncState(lastGoodSHA: "sha-1", patchBundleHash: "bundle-1", lockHash: fixture.lockHash)
        try stateStore.save(existing)
        try writeFile(fixture.paths.venvDir.appendingPathComponent("bin/python"), "#!/bin/sh\n")

        var settings = AppSettings.defaults(profile: .dev)
        // Even an invalid override must not be consulted when the venv is current.
        settings.uvPath = "/nonexistent/uv"
        let outcome = try await manager.ensureEnvironment(settings: settings, stateStore: stateStore)
        XCTAssertFalse(outcome.ranSync)
        XCTAssertEqual(outcome.lockHash, fixture.lockHash)
        XCTAssertEqual(outcome.output, "")
        XCTAssertEqual(outcome.state, existing)
        let invocations = await runner.invocations()
        XCTAssertTrue(invocations.isEmpty)
        XCTAssertEqual(stateStore.load(), existing)
    }

    func testEnsureEnvironmentRunsUvSyncAndPreservesSyncFields() async throws {
        let fixture = try makeFixture(label: "uv-run")
        let ws = fixture.workspace
        let fakeUv = try makeFakeUv(ws.path("tools/uv"))
        let runner = RecordingCommandRunner { _ in
            CommandOutput(exitCode: 0, stdout: "Resolved 42 packages\nInstalled 42 packages", stderr: "")
        }
        let manager = UvManager(paths: fixture.paths, runner: runner, timeout: 12)
        let stateStore = SyncStateStore(paths: fixture.paths)
        try stateStore.save(SyncState(lastGoodSHA: "sha-1", patchBundleHash: "bundle-1", lockHash: "old-lock-hash"))

        var settings = AppSettings.defaults(profile: .dev)
        settings.uvPath = fakeUv.path
        let outcome = try await manager.ensureEnvironment(settings: settings, stateStore: stateStore)

        XCTAssertTrue(outcome.ranSync)
        XCTAssertEqual(outcome.lockHash, fixture.lockHash)
        XCTAssertTrue(outcome.output.contains("Resolved 42 packages"))
        XCTAssertEqual(outcome.state.lockHash, fixture.lockHash)
        XCTAssertEqual(outcome.state.lastGoodSHA, "sha-1")
        XCTAssertEqual(outcome.state.patchBundleHash, "bundle-1")
        XCTAssertEqual(stateStore.load(), outcome.state)

        let invocations = await runner.invocations()
        XCTAssertEqual(invocations.count, 1)
        let invocation = try XCTUnwrap(invocations.first)
        XCTAssertEqual(invocation.executable.path, fakeUv.path)
        XCTAssertEqual(invocation.arguments, ["sync", "--frozen", "--project", fixture.environmentDir.path])
        XCTAssertEqual(invocation.workingDirectory?.path, fixture.paths.dataRoot.path)
        XCTAssertEqual(invocation.environment?["UV_PROJECT_ENVIRONMENT"], fixture.paths.venvDir.path)
        XCTAssertEqual(invocation.environment?["UV_LINK_MODE"], "copy")
        XCTAssertEqual(invocation.timeout, 12)

        // On-disk sync_state.json uses snake_case keys.
        let rawData = try Data(contentsOf: fixture.paths.syncStateFile)
        let raw = try XCTUnwrap(JSONSerialization.jsonObject(with: rawData) as? [String: Any])
        XCTAssertEqual(raw["lock_hash"] as? String, fixture.lockHash)
        XCTAssertEqual(raw["last_good_sha"] as? String, "sha-1")
        XCTAssertEqual(raw["patch_bundle_hash"] as? String, "bundle-1")
    }

    func testEnsureEnvironmentRunsWhenVenvPythonMissingDespiteMatchingLock() async throws {
        let fixture = try makeFixture(label: "uv-venv-missing")
        let fakeUv = try makeFakeUv(fixture.workspace.path("tools/uv"))
        let runner = RecordingCommandRunner { _ in
            CommandOutput(exitCode: 0, stdout: "Installed", stderr: "")
        }
        let manager = UvManager(paths: fixture.paths, runner: runner)
        let stateStore = SyncStateStore(paths: fixture.paths)
        try stateStore.save(SyncState(lastGoodSHA: "sha-1", patchBundleHash: "bundle-1", lockHash: fixture.lockHash))

        var settings = AppSettings.defaults(profile: .dev)
        settings.uvPath = fakeUv.path
        let outcome = try await manager.ensureEnvironment(settings: settings, stateStore: stateStore)
        XCTAssertTrue(outcome.ranSync)
        assertEqual(await runner.invocations().count, 1)
        XCTAssertEqual(outcome.state.lockHash, fixture.lockHash)
        XCTAssertEqual(outcome.state.lastGoodSHA, "sha-1")
        XCTAssertEqual(outcome.state.patchBundleHash, "bundle-1")
    }

    func testEnsureEnvironmentResolvesHostIndependentUv() async throws {
        let fixture = try makeFixture(label: "uv-resolved")
        let ws = fixture.workspace
        let homeUv = try makeFakeUv(ws.home.appendingPathComponent(".local/bin/uv"))
        let runner = RecordingCommandRunner { _ in
            CommandOutput(exitCode: 0, stdout: "ok", stderr: "")
        }
        let manager = UvManager(paths: fixture.paths, runner: runner, environment: ["PATH": ""], fixedCandidates: [])
        let stateStore = SyncStateStore(paths: fixture.paths)

        let outcome = try await manager.ensureEnvironment(
            settings: AppSettings.defaults(profile: .dev),
            stateStore: stateStore
        )
        XCTAssertTrue(outcome.ranSync)
        let invocations = await runner.invocations()
        let invocation = try XCTUnwrap(invocations.first)
        XCTAssertEqual(invocation.executable.path, homeUv.path)
    }

    func testEnsureEnvironmentFailureTimeoutAndLaunchErrors() async throws {
        let fixture = try makeFixture(label: "uv-errors")
        let fakeUv = try makeFakeUv(fixture.workspace.path("tools/uv"))
        let stateStore = SyncStateStore(paths: fixture.paths)
        let initialState = SyncState(lastGoodSHA: "sha-1", patchBundleHash: "bundle-1", lockHash: "old-lock-hash")
        try stateStore.save(initialState)

        var settings = AppSettings.defaults(profile: .dev)
        settings.uvPath = fakeUv.path
        settings.port = 22367

        // Non-zero exit => syncFailed with captured output.
        let failingRunner = RecordingCommandRunner { _ in
            CommandOutput(exitCode: 65, stdout: "Resolving dependencies", stderr: "error: lockfile changed")
        }
        let failingManager = UvManager(paths: fixture.paths, runner: failingRunner)
        do {
            _ = try await failingManager.ensureEnvironment(settings: settings, stateStore: stateStore)
            XCTFail("expected syncFailed")
        } catch let error as UvManager.UvError {
            guard case .syncFailed(let exitCode, let output) = error else {
                XCTFail("unexpected error \(error)")
                return
            }
            XCTAssertEqual(exitCode, 65)
            XCTAssertTrue(output.contains("error: lockfile changed"))
            XCTAssertTrue(output.contains("Resolving dependencies"))
        }
        XCTAssertEqual(stateStore.load(), initialState, "failed sync must not touch state")

        // Timeout => timedOut with partial output.
        let timeoutRunner = RecordingCommandRunner { _ in
            throw CommandRunnerError.timedOut(seconds: 3, output: "partial output")
        }
        let timeoutManager = UvManager(paths: fixture.paths, runner: timeoutRunner)
        do {
            _ = try await timeoutManager.ensureEnvironment(settings: settings, stateStore: stateStore)
            XCTFail("expected timedOut")
        } catch let error as UvManager.UvError {
            guard case .timedOut(let output) = error else {
                XCTFail("unexpected error \(error)")
                return
            }
            XCTAssertTrue(output.contains("partial output"))
        }
        XCTAssertEqual(stateStore.load(), initialState)

        // Launch failure => syncFailed(-1, message).
        let launchRunner = RecordingCommandRunner { _ in
            throw CommandRunnerError.launchFailed("exec format error")
        }
        let launchManager = UvManager(paths: fixture.paths, runner: launchRunner)
        do {
            _ = try await launchManager.ensureEnvironment(settings: settings, stateStore: stateStore)
            XCTFail("expected syncFailed")
        } catch let error as UvManager.UvError {
            guard case .syncFailed(let exitCode, let output) = error else {
                XCTFail("unexpected error \(error)")
                return
            }
            XCTAssertEqual(exitCode, -1)
            XCTAssertTrue(output.contains("exec format error"))
        }
        XCTAssertEqual(stateStore.load(), initialState)

        // Missing lock aborts before running uv.
        try FileManager.default.removeItem(at: fixture.environmentDir.appendingPathComponent("uv.lock"))
        do {
            _ = try await failingManager.ensureEnvironment(settings: settings, stateStore: stateStore)
            XCTFail("expected lockMissing")
        } catch let error as UvManager.UvError {
            guard case .lockMissing = error else {
                XCTFail("unexpected error \(error)")
                return
            }
        }
    }
}
