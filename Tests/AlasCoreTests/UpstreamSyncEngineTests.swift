import XCTest
@testable import AlasCore

private func replaceText(in url: URL, _ old: String, _ new: String) throws {
    let text = try readText(url)
    guard text.contains(old) else {
        throw TestFailure("expected \(url.lastPathComponent) to contain \(old)")
    }
    try writeFile(url, text.replacingOccurrences(of: old, with: new))
}

private func headSHA(_ repo: URL) throws -> String {
    try GitTest.run(["rev-parse", "HEAD"], cwd: repo).trimmingCharacters(in: .whitespacesAndNewlines)
}

/// Content snapshot of a working tree, excluding `.git`.
private func snapshotTree(_ root: URL) throws -> [String: String] {
    var result: [String: String] = [:]
    let fm = FileManager.default
    guard let enumerator = fm.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey]) else {
        return result
    }
    while let url = enumerator.nextObject() as? URL {
        if url.lastPathComponent == ".git" {
            enumerator.skipDescendants()
            continue
        }
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        if values.isRegularFile == true {
            let relative = String(url.path.dropFirst(root.path.count + 1))
            result[relative] = try readText(url)
        }
    }
    return result
}

private final class SyncFixture {
    let workspace: TestWorkspace
    let paths: AppPaths
    let origin: URL
    let seed: URL
    let patchesDir: URL
    let smoke: FakeSmokeRunner
    let stateStore: SyncStateStore
    let engine: UpstreamSyncEngine
    let initialSHA: String
    let initialBundleHash: String
    let lockHash = "lock-hash-xyz"

    private init(
        workspace: TestWorkspace,
        paths: AppPaths,
        origin: URL,
        seed: URL,
        patchesDir: URL,
        smoke: FakeSmokeRunner,
        stateStore: SyncStateStore,
        engine: UpstreamSyncEngine,
        initialSHA: String,
        initialBundleHash: String
    ) {
        self.workspace = workspace
        self.paths = paths
        self.origin = origin
        self.seed = seed
        self.patchesDir = patchesDir
        self.smoke = smoke
        self.stateStore = stateStore
        self.engine = engine
        self.initialSHA = initialSHA
        self.initialBundleHash = initialBundleHash
    }

    static func make(label: String) throws -> SyncFixture {
        let workspace = try TestWorkspace(label: label)
        let paths = workspace.makePaths(profile: .dev, useResources: false)
        let fm = FileManager.default

        let origin = workspace.path("origin.git")
        try fm.createDirectory(at: origin, withIntermediateDirectories: true)
        _ = try GitTest.run(["init", "--bare", "-q"], cwd: origin)

        let seed = workspace.path("seed")
        try fm.createDirectory(at: seed, withIntermediateDirectories: true)
        _ = try GitTest.run(["init", "-q"], cwd: seed)
        try writeFile(seed.appendingPathComponent("hello.txt"), "alpha\nbeta\ngamma\n")
        try writeFile(seed.appendingPathComponent("other.txt"), "one\ntwo\nthree\n")
        try writeFile(seed.appendingPathComponent("alas.py"), "# stub alas\n")
        try writeFile(seed.appendingPathComponent("module/ocr/al_ocr.py"), "# stub ocr\n")
        try writeFile(seed.appendingPathComponent("assets/base.txt"), "base\n")
        _ = try GitTest.run(["add", "."], cwd: seed)
        _ = try GitTest.run(["commit", "-q", "-m", "initial upstream"], cwd: seed)
        let initialSHA = try headSHA(seed)
        let originURL = URL(fileURLWithPath: origin.path)
        _ = try GitTest.run(["remote", "add", "origin", originURL.absoluteString], cwd: seed)
        _ = try GitTest.run(["push", "-q", "origin", "master"], cwd: seed)

        let patchesDir = workspace.path("patches")
        // Generate the patch (beta -> BETA in hello.txt) from the clean seed tree.
        try replaceText(in: seed.appendingPathComponent("hello.txt"), "beta", "BETA")
        let diff = try GitTest.run(["diff", "--no-color"], cwd: seed)
        _ = try GitTest.run(["checkout", "--", "."], cwd: seed)
        guard !diff.isEmpty else { throw TestFailure("empty patch diff") }
        try writeFile(patchesDir.appendingPathComponent("0001-hello.patch"), diff)
        try writeFile(patchesDir.appendingPathComponent("assets_overlay/assets/overlay.txt"), "overlay-v1\n")
        try writeFile(patchesDir.appendingPathComponent("manifest.json"), manifestJSON(summary: "Rewrite beta to BETA"))
        let bundle = try PatchBundleLoader.load(from: patchesDir)

        let smoke = FakeSmokeRunner(exitCode: 0, stdout: "smoke ok", stderr: "")
        let stateStore = SyncStateStore(paths: paths)
        try stateStore.save(SyncState(lastGoodSHA: nil, patchBundleHash: nil, lockHash: "lock-hash-xyz"))

        let configuration = UpstreamSyncEngine.Configuration(
            paths: paths,
            patchesDir: patchesDir,
            upstreamURL: URL(fileURLWithPath: origin.path),
            upstreamRef: "master",
            pythonExecutable: URL(fileURLWithPath: "/usr/bin/true"),
            smokeRunner: smoke
        )
        let engine = UpstreamSyncEngine(configuration: configuration)
        return SyncFixture(
            workspace: workspace,
            paths: paths,
            origin: origin,
            seed: seed,
            patchesDir: patchesDir,
            smoke: smoke,
            stateStore: stateStore,
            engine: engine,
            initialSHA: initialSHA,
            initialBundleHash: bundle.hash
        )
    }

    static func manifestJSON(summary: String) -> String {
        """
        {
          "format_version": 1,
          "upstream_ref": "master",
          "patches": [
            {
              "id": "hello-beta",
              "file": "0001-hello.patch",
              "summary": "\(summary)",
              "assets_overlay": ["assets/overlay.txt"]
            }
          ]
        }
        """
    }

    /// Commit `modifications` in the seed repository (which is upstream's
    /// origin) and push to master; returns the new upstream SHA.
    func pushCommit(modifications: [String: String], message: String) throws -> String {
        for (relative, content) in modifications {
            try writeFile(seed.appendingPathComponent(relative), content)
        }
        _ = try GitTest.run(["add", "-A"], cwd: seed)
        _ = try GitTest.run(["commit", "-q", "-m", message], cwd: seed)
        _ = try GitTest.run(["push", "-q", "origin", "master"], cwd: seed)
        return try headSHA(seed)
    }

    /// Rewrite the patch so it changes both hello.txt and other.txt and update
    /// the manifest; returns the new bundle hash.
    @discardableResult
    func replaceBundleWithBothFilesPatch() throws -> String {
        try replaceText(in: seed.appendingPathComponent("hello.txt"), "beta", "BETA")
        try replaceText(in: seed.appendingPathComponent("other.txt"), "two", "TWO")
        let diff = try GitTest.run(["diff", "--no-color"], cwd: seed)
        _ = try GitTest.run(["checkout", "--", "."], cwd: seed)
        try writeFile(patchesDir.appendingPathComponent("0001-hello.patch"), diff)
        try writeFile(
            patchesDir.appendingPathComponent("manifest.json"),
            Self.manifestJSON(summary: "Rewrite beta to BETA and two to TWO")
        )
        return try PatchBundleLoader.load(from: patchesDir).hash
    }
}

final class UpstreamSyncEngineTests: XCTestCase {
    func testSymlinkedPatchesRootProducesSameBundleAndRealSnapshot() async throws {
        let fixture = try SyncFixture.make(label: "sync-symlink")
        let fm = FileManager.default
        let linkRoot = fixture.workspace.path("dev-resources")
        try fm.createDirectory(at: linkRoot, withIntermediateDirectories: true)
        let linkedPatches = linkRoot.appendingPathComponent("patches")
        try fm.createSymbolicLink(at: linkedPatches, withDestinationURL: fixture.patchesDir)

        let linked = try PatchBundleLoader.load(from: linkedPatches)
        XCTAssertEqual(linked.hash, fixture.initialBundleHash)
        XCTAssertEqual(
            try PatchBundleLoader.listRegularFiles(under: linkedPatches.appendingPathComponent("assets_overlay")),
            ["assets/overlay.txt"]
        )

        let configuration = UpstreamSyncEngine.Configuration(
            paths: fixture.paths,
            patchesDir: linkedPatches,
            upstreamURL: URL(fileURLWithPath: fixture.origin.path),
            upstreamRef: "master",
            pythonExecutable: URL(fileURLWithPath: "/usr/bin/true"),
            smokeRunner: fixture.smoke
        )
        let engine = UpstreamSyncEngine(configuration: configuration)
        let result = await engine.sync()
        XCTAssertEqual(result.status, .updated)
        XCTAssertEqual(result.appliedPatches, ["0001-hello.patch"])

        let snapshot = fixture.paths.lastGoodPatchBundleDir
        let values = try snapshot.resourceValues(forKeys: [.isSymbolicLinkKey])
        XCTAssertNotEqual(values.isSymbolicLink, true)
        let snapshotBundle = try PatchBundleLoader.load(from: snapshot)
        XCTAssertEqual(snapshotBundle.hash, fixture.initialBundleHash)
        XCTAssertEqual(try readText(snapshot.appendingPathComponent("assets_overlay/assets/overlay.txt")), "overlay-v1\n")
    }

    func testFirstSyncAppliesPatchesOverlayAndCommitsState() async throws {
        let fixture = try SyncFixture.make(label: "sync-first")
        let upstream = fixture.paths.upstreamDir

        // Progress stream starts with the current idle state.
        let stream = await fixture.engine.progressUpdates()
        var initialPhase: SyncPhase?
        for await update in stream {
            initialPhase = update.phase
            break
        }
        XCTAssertEqual(initialPhase, .idle)

        let result = await fixture.engine.sync()
        XCTAssertEqual(result.status, .updated)
        XCTAssertEqual(result.candidateSHA, fixture.initialSHA)
        XCTAssertEqual(result.lastGoodSHA, fixture.initialSHA)
        XCTAssertEqual(result.appliedPatches, ["0001-hello.patch"])
        XCTAssertNil(result.failedPatch)
        XCTAssertNil(result.error)
        XCTAssertEqual(result.rollback, .notNeeded)
        XCTAssertTrue(result.succeeded)
        XCTAssertTrue(result.message.contains(String(fixture.initialSHA.prefix(12))))

        // Patches + overlay applied, HEAD stays at candidate (uncommitted worktree patch).
        XCTAssertEqual(try headSHA(upstream), fixture.initialSHA)
        XCTAssertEqual(try readText(upstream.appendingPathComponent("hello.txt")), "alpha\nBETA\ngamma\n")
        XCTAssertEqual(try readText(upstream.appendingPathComponent("assets/overlay.txt")), "overlay-v1\n")
        XCTAssertEqual(try readText(upstream.appendingPathComponent("other.txt")), "one\ntwo\nthree\n")
        let status = try GitTest.run(["status", "--porcelain"], cwd: upstream)
        XCTAssertTrue(status.contains("hello.txt"))

        // State committed atomically with preserved lock_hash.
        let state = fixture.stateStore.load()
        XCTAssertEqual(state.lastGoodSHA, fixture.initialSHA)
        XCTAssertEqual(state.patchBundleHash, fixture.initialBundleHash)
        XCTAssertEqual(state.lockHash, fixture.lockHash)

        // Last-good patch bundle snapshot captured for rollback.
        let snapshotManifest = fixture.paths.lastGoodPatchBundleDir.appendingPathComponent("manifest.json")
        let snapshotPatch = fixture.paths.lastGoodPatchBundleDir.appendingPathComponent("0001-hello.patch")
        XCTAssertEqual(
            try readText(snapshotManifest),
            try readText(fixture.patchesDir.appendingPathComponent("manifest.json"))
        )
        XCTAssertEqual(
            try readText(snapshotPatch),
            try readText(fixture.patchesDir.appendingPathComponent("0001-hello.patch"))
        )
        XCTAssertEqual(try PatchBundleLoader.load(from: fixture.paths.lastGoodPatchBundleDir).hash, fixture.initialBundleHash)

        // Smoke ran once with the venv python path.
        let smokeCalls = await fixture.smoke.callCount()
        XCTAssertEqual(smokeCalls, 1)

        // Final progress reports the finished result.
        let progress = await fixture.engine.currentProgress()
        if case .finished(let finished) = progress.phase {
            XCTAssertEqual(finished, result)
        } else {
            XCTFail("expected finished phase, got \(progress.phase)")
        }
    }

    func testSecondSyncWithSameCandidateAndBundleIsUpToDate() async throws {
        let fixture = try SyncFixture.make(label: "sync-uptodate")
        let first = await fixture.engine.sync()
        XCTAssertEqual(first.status, .updated)
        let treeAfterFirst = try snapshotTree(fixture.paths.upstreamDir)
        let stateAfterFirst = fixture.stateStore.load()

        let second = await fixture.engine.sync()
        XCTAssertEqual(second.status, .upToDate)
        XCTAssertEqual(second.candidateSHA, fixture.initialSHA)
        XCTAssertEqual(second.lastGoodSHA, fixture.initialSHA)
        XCTAssertEqual(second.appliedPatches, [])
        XCTAssertNil(second.failedPatch)
        XCTAssertNil(second.error)
        XCTAssertEqual(second.rollback, .notNeeded)
        XCTAssertTrue(second.succeeded)

        XCTAssertEqual(try snapshotTree(fixture.paths.upstreamDir), treeAfterFirst)
        XCTAssertEqual(try headSHA(fixture.paths.upstreamDir), fixture.initialSHA)
        XCTAssertEqual(fixture.stateStore.load(), stateAfterFirst)
        let smokeCalls = await fixture.smoke.callCount()
        XCTAssertEqual(smokeCalls, 1, "up-to-date sync must not re-run smoke")
    }

    func testUpstreamAdvanceUpdatesAndReappliesPatches() async throws {
        let fixture = try SyncFixture.make(label: "sync-advance")
        let first = await fixture.engine.sync()
        XCTAssertEqual(first.status, .updated)

        let newSHA = try fixture.pushCommit(
            modifications: [
                "new.txt": "new upstream file\n",
                "assets/base.txt": "base-v2\n",
            ],
            message: "upstream advance"
        )
        XCTAssertNotEqual(newSHA, fixture.initialSHA)

        let result = await fixture.engine.sync()
        XCTAssertEqual(result.status, .updated)
        XCTAssertEqual(result.candidateSHA, newSHA)
        XCTAssertEqual(result.lastGoodSHA, newSHA)
        XCTAssertEqual(result.appliedPatches, ["0001-hello.patch"])
        XCTAssertNil(result.error)
        XCTAssertEqual(result.rollback, .notNeeded)

        XCTAssertEqual(try headSHA(fixture.paths.upstreamDir), newSHA)
        XCTAssertEqual(try readText(fixture.paths.upstreamDir.appendingPathComponent("new.txt")), "new upstream file\n")
        XCTAssertEqual(try readText(fixture.paths.upstreamDir.appendingPathComponent("assets/base.txt")), "base-v2\n")
        XCTAssertEqual(try readText(fixture.paths.upstreamDir.appendingPathComponent("hello.txt")), "alpha\nBETA\ngamma\n")
        XCTAssertEqual(try readText(fixture.paths.upstreamDir.appendingPathComponent("assets/overlay.txt")), "overlay-v1\n")

        let state = fixture.stateStore.load()
        XCTAssertEqual(state.lastGoodSHA, newSHA)
        XCTAssertEqual(state.patchBundleHash, fixture.initialBundleHash)
        XCTAssertEqual(state.lockHash, fixture.lockHash)
        let smokeCalls = await fixture.smoke.callCount()
        XCTAssertEqual(smokeCalls, 2)
    }

    func testPatchBundleChangeTriggersReapplyWithoutUpstreamChange() async throws {
        let fixture = try SyncFixture.make(label: "sync-bundle")
        let first = await fixture.engine.sync()
        XCTAssertEqual(first.status, .updated)
        let firstHash = try XCTUnwrap(fixture.stateStore.load().patchBundleHash)
        XCTAssertEqual(firstHash, fixture.initialBundleHash)

        let newHash = try fixture.replaceBundleWithBothFilesPatch()
        XCTAssertNotEqual(newHash, firstHash)

        let result = await fixture.engine.sync()
        XCTAssertEqual(result.status, .updated)
        XCTAssertEqual(result.candidateSHA, fixture.initialSHA)
        XCTAssertEqual(result.lastGoodSHA, fixture.initialSHA)
        XCTAssertEqual(result.appliedPatches, ["0001-hello.patch"])
        XCTAssertNil(result.error)
        XCTAssertEqual(result.rollback, .notNeeded)

        XCTAssertEqual(try readText(fixture.paths.upstreamDir.appendingPathComponent("hello.txt")), "alpha\nBETA\ngamma\n")
        XCTAssertEqual(try readText(fixture.paths.upstreamDir.appendingPathComponent("other.txt")), "one\nTWO\nthree\n")
        XCTAssertEqual(try readText(fixture.paths.upstreamDir.appendingPathComponent("assets/overlay.txt")), "overlay-v1\n")

        let state = fixture.stateStore.load()
        XCTAssertEqual(state.patchBundleHash, newHash)
        XCTAssertEqual(state.lastGoodSHA, fixture.initialSHA)
        XCTAssertEqual(state.lockHash, fixture.lockHash)
        XCTAssertEqual(try PatchBundleLoader.load(from: fixture.paths.lastGoodPatchBundleDir).hash, newHash)

        // Third run with the new bundle hash and same candidate is a no-op.
        let third = await fixture.engine.sync()
        XCTAssertEqual(third.status, .upToDate)
        XCTAssertEqual(third.candidateSHA, fixture.initialSHA)
        let smokeCalls = await fixture.smoke.callCount()
        XCTAssertEqual(smokeCalls, 2)
    }

    /// BREAK CHECK target: disabling rollback in a scratch copy must make this
    /// test fail (tree would remain at the conflicting candidate with conflict
    /// markers instead of matching the last-good tree).
    func testPatchConflictRollsBackToLastGoodAndNamesPatch() async throws {
        let fixture = try SyncFixture.make(label: "sync-conflict")
        let upstream = fixture.paths.upstreamDir
        let first = await fixture.engine.sync()
        XCTAssertEqual(first.status, .updated)
        let lastGoodSHA = try XCTUnwrap(first.lastGoodSHA)
        XCTAssertEqual(lastGoodSHA, fixture.initialSHA)
        let lastGoodTree = try snapshotTree(upstream)
        let lastGoodStatus = try GitTest.run(["status", "--porcelain"], cwd: upstream)
        let stateBefore = fixture.stateStore.load()
        let hashBefore = try XCTUnwrap(stateBefore.patchBundleHash)

        let candidateSHA = try fixture.pushCommit(
            modifications: ["hello.txt": "alpha\nupstream-beta\ngamma\n"],
            message: "upstream edits the patched line"
        )
        XCTAssertNotEqual(candidateSHA, lastGoodSHA)

        let result = await fixture.engine.sync()
        XCTAssertEqual(result.status, .failed)
        XCTAssertFalse(result.succeeded)
        XCTAssertEqual(result.candidateSHA, candidateSHA)
        XCTAssertEqual(result.lastGoodSHA, lastGoodSHA)
        XCTAssertEqual(result.failedPatch, "0001-hello.patch")
        XCTAssertTrue(result.appliedPatches.isEmpty)
        guard let error = result.error, case .patchConflict(let patch, let diagnostics) = error else {
            XCTFail("expected patchConflict, got \(String(describing: result.error))")
            return
        }
        XCTAssertEqual(patch, "0001-hello.patch")
        XCTAssertFalse(diagnostics.isEmpty)
        XCTAssertTrue(result.message.contains("0001-hello.patch"))
        XCTAssertEqual(
            result.rollback,
            .restored(sha: lastGoodSHA, patchesApplied: ["0001-hello.patch"], bundleSource: "snapshot")
        )

        // State and last-good bundle snapshot are unchanged.
        XCTAssertEqual(fixture.stateStore.load(), stateBefore)
        XCTAssertEqual(fixture.stateStore.load().lastGoodSHA, lastGoodSHA)
        XCTAssertEqual(fixture.stateStore.load().patchBundleHash, hashBefore)
        XCTAssertEqual(fixture.stateStore.load().lockHash, fixture.lockHash)
        XCTAssertEqual(try PatchBundleLoader.load(from: fixture.paths.lastGoodPatchBundleDir).hash, hashBefore)

        // Tree is byte-for-byte identical to the last-good state.
        XCTAssertEqual(try headSHA(upstream), lastGoodSHA)
        XCTAssertEqual(try snapshotTree(upstream), lastGoodTree)
        XCTAssertEqual(try GitTest.run(["status", "--porcelain"], cwd: upstream), lastGoodStatus)
        let hello = try readText(upstream.appendingPathComponent("hello.txt"))
        XCTAssertEqual(hello, "alpha\nBETA\ngamma\n")
        XCTAssertFalse(hello.contains("<<<<<<<"))
        XCTAssertFalse(hello.contains(">>>>>>>"))
        XCTAssertFalse(hello.contains("upstream-beta"))
        XCTAssertEqual(try readText(upstream.appendingPathComponent("assets/overlay.txt")), "overlay-v1\n")
        XCTAssertFalse(fileExists(upstream.appendingPathComponent("conflict.txt")))
    }

    func testSmokeFailureRollsBackAndRetrySucceeds() async throws {
        let fixture = try SyncFixture.make(label: "sync-smoke")
        let upstream = fixture.paths.upstreamDir
        let first = await fixture.engine.sync()
        XCTAssertEqual(first.status, .updated)
        let lastGoodSHA = try XCTUnwrap(first.lastGoodSHA)
        let lastGoodTree = try snapshotTree(upstream)
        let stateBefore = fixture.stateStore.load()

        let candidateSHA = try fixture.pushCommit(
            modifications: ["new.txt": "new upstream file\n"],
            message: "safe upstream advance"
        )
        XCTAssertNotEqual(candidateSHA, lastGoodSHA)

        await fixture.smoke.setOutput(exitCode: 1, stdout: "", stderr: "Traceback: ImportError: boom")
        let result = await fixture.engine.sync()
        XCTAssertEqual(result.status, .failed)
        XCTAssertEqual(result.candidateSHA, candidateSHA)
        XCTAssertEqual(result.lastGoodSHA, lastGoodSHA)
        XCTAssertNil(result.failedPatch)
        XCTAssertTrue(result.appliedPatches.isEmpty)
        guard let error = result.error, case .smokeFailed(let output) = error else {
            XCTFail("expected smokeFailed, got \(String(describing: result.error))")
            return
        }
        XCTAssertTrue(output.contains("ImportError: boom"))
        XCTAssertEqual(
            result.rollback,
            .restored(sha: lastGoodSHA, patchesApplied: ["0001-hello.patch"], bundleSource: "snapshot")
        )

        XCTAssertEqual(fixture.stateStore.load(), stateBefore)
        XCTAssertEqual(fixture.stateStore.load().lastGoodSHA, lastGoodSHA)
        XCTAssertEqual(try headSHA(upstream), lastGoodSHA)
        XCTAssertEqual(try snapshotTree(upstream), lastGoodTree)
        XCTAssertFalse(fileExists(upstream.appendingPathComponent("new.txt")))
        XCTAssertEqual(try readText(upstream.appendingPathComponent("hello.txt")), "alpha\nBETA\ngamma\n")
        XCTAssertEqual(try readText(upstream.appendingPathComponent("assets/overlay.txt")), "overlay-v1\n")

        // Retry with a healthy smoke runner succeeds.
        await fixture.smoke.setOutput(exitCode: 0, stdout: "smoke ok", stderr: "")
        let retry = await fixture.engine.sync()
        XCTAssertEqual(retry.status, .updated)
        XCTAssertEqual(retry.candidateSHA, candidateSHA)
        XCTAssertEqual(retry.lastGoodSHA, candidateSHA)
        XCTAssertEqual(retry.appliedPatches, ["0001-hello.patch"])
        XCTAssertNil(retry.error)
        XCTAssertEqual(try headSHA(upstream), candidateSHA)
        XCTAssertEqual(try readText(upstream.appendingPathComponent("new.txt")), "new upstream file\n")
        XCTAssertEqual(try readText(upstream.appendingPathComponent("hello.txt")), "alpha\nBETA\ngamma\n")
        XCTAssertEqual(fixture.stateStore.load().lastGoodSHA, candidateSHA)
        XCTAssertEqual(fixture.stateStore.load().lockHash, fixture.lockHash)
        let smokeCalls = await fixture.smoke.callCount()
        XCTAssertEqual(smokeCalls, 3)
    }

    func testGitCleanRemovesStrayFiles() async throws {
        let fixture = try SyncFixture.make(label: "sync-clean")
        let upstream = fixture.paths.upstreamDir
        let first = await fixture.engine.sync()
        XCTAssertEqual(first.status, .updated)

        try writeFile(upstream.appendingPathComponent("stray.txt"), "stray")
        try writeFile(upstream.appendingPathComponent("nested/dir/stray2.txt"), "stray2")
        try writeFile(upstream.appendingPathComponent("hello.txt.bak"), "backup")

        let newSHA = try fixture.pushCommit(modifications: ["clean.txt": "clean\n"], message: "add clean file")
        let result = await fixture.engine.sync()
        XCTAssertEqual(result.status, .updated)
        XCTAssertEqual(result.candidateSHA, newSHA)

        XCTAssertFalse(fileExists(upstream.appendingPathComponent("stray.txt")))
        XCTAssertFalse(fileExists(upstream.appendingPathComponent("nested/dir/stray2.txt")))
        XCTAssertFalse(fileExists(upstream.appendingPathComponent("nested")))
        XCTAssertFalse(fileExists(upstream.appendingPathComponent("hello.txt.bak")))
        XCTAssertTrue(fileExists(upstream.appendingPathComponent("clean.txt")))
        XCTAssertEqual(try readText(upstream.appendingPathComponent("hello.txt")), "alpha\nBETA\ngamma\n")
        XCTAssertEqual(try readText(upstream.appendingPathComponent("assets/overlay.txt")), "overlay-v1\n")
    }

    func testInvalidPatchBundleFailsWithoutTouchingUpstreamOrState() async throws {
        let fixture = try SyncFixture.make(label: "sync-invalid")
        try FileManager.default.removeItem(at: fixture.patchesDir.appendingPathComponent("manifest.json"))

        let result = await fixture.engine.sync()
        XCTAssertEqual(result.status, .failed)
        XCTAssertNil(result.candidateSHA)
        XCTAssertNil(result.lastGoodSHA)
        XCTAssertNil(result.failedPatch)
        XCTAssertTrue(result.appliedPatches.isEmpty)
        guard let error = result.error, case .patchBundleInvalid(let message) = error else {
            XCTFail("expected patchBundleInvalid, got \(String(describing: result.error))")
            return
        }
        XCTAssertTrue(message.contains("manifest.json"))
        XCTAssertEqual(result.rollback, .notNeeded)
        XCTAssertFalse(fileExists(fixture.paths.upstreamDir.appendingPathComponent(".git")))
        XCTAssertEqual(
            fixture.stateStore.load(),
            SyncState(lastGoodSHA: nil, patchBundleHash: nil, lockHash: fixture.lockHash)
        )
    }

    func testFirstSyncFailureRollsBackToPristineCandidateWithoutState() async throws {
        let fixture = try SyncFixture.make(label: "sync-first-fail")
        // Move upstream to a completely different content so the first sync's
        // patch conflicts before any last_good_sha exists.
        let candidateSHA = try fixture.pushCommit(
            modifications: ["hello.txt": "alpha\nomega\ngamma\n"],
            message: "upstream diverges before first sync"
        )

        let result = await fixture.engine.sync()
        XCTAssertEqual(result.status, .failed)
        XCTAssertEqual(result.candidateSHA, candidateSHA)
        XCTAssertNil(result.lastGoodSHA)
        XCTAssertEqual(result.failedPatch, "0001-hello.patch")
        XCTAssertEqual(result.rollback, .notNeeded)
        guard let error = result.error, case .patchConflict = error else {
            XCTFail("expected patchConflict, got \(String(describing: result.error))")
            return
        }

        // Tree is pristine at the candidate (reset + clean, no half-applied patch).
        let upstream = fixture.paths.upstreamDir
        XCTAssertEqual(try headSHA(upstream), candidateSHA)
        XCTAssertEqual(try readText(upstream.appendingPathComponent("hello.txt")), "alpha\nomega\ngamma\n")
        XCTAssertFalse(fileExists(upstream.appendingPathComponent("assets/overlay.txt")))
        let state = fixture.stateStore.load()
        XCTAssertNil(state.lastGoodSHA)
        XCTAssertNil(state.patchBundleHash)
        XCTAssertEqual(state.lockHash, fixture.lockHash)
    }
}
