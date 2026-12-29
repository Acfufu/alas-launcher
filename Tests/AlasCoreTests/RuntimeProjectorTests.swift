import XCTest
@testable import AlasCore

final class RuntimeProjectorTests: XCTestCase {
    private func makeUpstream(_ workspace: TestWorkspace) throws -> (AppPaths, RuntimeProjector) {
        let paths = workspace.makePaths(useResources: false)
        try writeFile(paths.upstreamDir.appendingPathComponent("alas.py"), "# upstream entry\n")
        try writeFile(paths.upstreamDir.appendingPathComponent("assets/a.txt"), "asset-body")
        try writeFile(paths.upstreamDir.appendingPathComponent("module/ocr/al_ocr.py"), "# ocr\n")
        return (paths, RuntimeProjector(paths: paths))
    }

    func testProjectBuildsExpectedLinksIdempotently() throws {
        let workspace = try TestWorkspace(label: "projector-basic")
        let (paths, projector) = try makeUpstream(workspace)

        let first = try projector.project()
        XCTAssertEqual(first.runtimeDir.path, paths.runtimeDir.path)
        XCTAssertEqual(first.upstreamEntries.sorted(), ["alas.py", "assets", "module"])
        XCTAssertEqual(first.createdOrUpdated.sorted(), ["alas.py", "assets", "config", "log", "module"])
        XCTAssertEqual(first.unchanged, [])
        XCTAssertEqual(first.removedStale, [])

        // Symlink targets mirror scripts/phase0_gate.sh.
        XCTAssertEqual(symlinkTarget(paths.runtimeDir.appendingPathComponent("config")), "../config")
        XCTAssertEqual(symlinkTarget(paths.runtimeDir.appendingPathComponent("log")), paths.logsRoot.path)
        XCTAssertEqual(symlinkTarget(paths.runtimeDir.appendingPathComponent("alas.py")), "../upstream/alas.py")
        XCTAssertEqual(symlinkTarget(paths.runtimeDir.appendingPathComponent("assets")), "../upstream/assets")
        XCTAssertEqual(symlinkTarget(paths.runtimeDir.appendingPathComponent("module")), "../upstream/module")
        XCTAssertEqual(
            directoryEntries(paths.runtimeDir),
            ["alas.py", "assets", "config", "log", "module"]
        )

        // Projection resolves and is readable through runtime/.
        XCTAssertEqual(try readText(paths.runtimeDir.appendingPathComponent("assets/a.txt")), "asset-body")
        XCTAssertEqual(
            try readText(paths.runtimeDir.appendingPathComponent("module/ocr/al_ocr.py")),
            "# ocr\n"
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: paths.configDir.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: paths.logsRoot.path))

        // Second run is a no-op (idempotent).
        let second = try projector.project()
        XCTAssertEqual(second.createdOrUpdated, [])
        XCTAssertEqual(second.unchanged.sorted(), ["alas.py", "assets", "config", "log", "module"])
        XCTAssertEqual(second.removedStale, [])
        XCTAssertEqual(second.upstreamEntries.sorted(), ["alas.py", "assets", "module"])
        XCTAssertEqual(
            directoryEntries(paths.runtimeDir),
            ["alas.py", "assets", "config", "log", "module"]
        )

        // Third run after adding an upstream entry only creates the new link.
        try writeFile(paths.upstreamDir.appendingPathComponent("newdir/file.txt"), "new")
        let third = try projector.project()
        XCTAssertEqual(third.createdOrUpdated, ["newdir"])
        XCTAssertEqual(third.removedStale, [])
        XCTAssertEqual(symlinkTarget(paths.runtimeDir.appendingPathComponent("newdir")), "../upstream/newdir")
    }

    func testRepairsWrongLinksAndRemovesStaleUpstreamLinks() throws {
        let workspace = try TestWorkspace(label: "projector-repair")
        let (paths, projector) = try makeUpstream(workspace)
        let fm = FileManager.default

        try fm.createDirectory(at: paths.runtimeDir, withIntermediateDirectories: true)
        // Wrong targets for desired links.
        try fm.createSymbolicLink(
            atPath: paths.runtimeDir.appendingPathComponent("config").path,
            withDestinationPath: "/tmp/alas-swift-work/does-not-exist"
        )
        try fm.createSymbolicLink(
            atPath: paths.runtimeDir.appendingPathComponent("log").path,
            withDestinationPath: "../somewhere-else"
        )
        try fm.createSymbolicLink(
            atPath: paths.runtimeDir.appendingPathComponent("alas.py").path,
            withDestinationPath: "../upstream/old-alas.py"
        )
        // Stale upstream link (entry no longer exists upstream).
        try fm.createSymbolicLink(
            atPath: paths.runtimeDir.appendingPathComponent("gone").path,
            withDestinationPath: "../upstream/gone"
        )
        // Symlink that does not point at upstream must be left alone.
        try writeFile(workspace.path("outside/keep-target.txt"), "outside")
        try fm.createSymbolicLink(
            atPath: paths.runtimeDir.appendingPathComponent("keepme").path,
            withDestinationPath: workspace.path("outside/keep-target.txt").path
        )
        // Stray regular file must not be deleted.
        try writeFile(paths.runtimeDir.appendingPathComponent("user-note.txt"), "note")

        let report = try projector.project()
        XCTAssertEqual(report.removedStale, ["gone"])
        XCTAssertEqual(report.createdOrUpdated.sorted(), ["alas.py", "assets", "config", "log", "module"])
        XCTAssertEqual(report.unchanged, [])

        XCTAssertEqual(symlinkTarget(paths.runtimeDir.appendingPathComponent("config")), "../config")
        XCTAssertEqual(symlinkTarget(paths.runtimeDir.appendingPathComponent("log")), paths.logsRoot.path)
        XCTAssertEqual(symlinkTarget(paths.runtimeDir.appendingPathComponent("alas.py")), "../upstream/alas.py")
        XCTAssertEqual(symlinkTarget(paths.runtimeDir.appendingPathComponent("assets")), "../upstream/assets")
        XCTAssertEqual(symlinkTarget(paths.runtimeDir.appendingPathComponent("module")), "../upstream/module")

        // Untouched foreign entries.
        XCTAssertEqual(
            symlinkTarget(paths.runtimeDir.appendingPathComponent("keepme")),
            workspace.path("outside/keep-target.txt").path
        )
        XCTAssertEqual(try readText(paths.runtimeDir.appendingPathComponent("user-note.txt")), "note")
        XCTAssertEqual(try readText(workspace.path("outside/keep-target.txt")), "outside")
        XCTAssertFalse(fileExists(paths.runtimeDir.appendingPathComponent("gone")))

        // Repaired links resolve.
        XCTAssertEqual(try readText(paths.runtimeDir.appendingPathComponent("assets/a.txt")), "asset-body")
    }

    func testRefusesWhenUpstreamMissingOrEmpty() throws {
        let workspace = try TestWorkspace(label: "projector-missing")
        let paths = workspace.makePaths(useResources: false)
        let projector = RuntimeProjector(paths: paths)

        XCTAssertThrowsError(try projector.project()) { error in
            XCTAssertEqual(error as? RuntimeProjector.ProjectionError, .upstreamMissing(paths.upstreamDir))
        }
        XCTAssertFalse(fileExists(paths.runtimeDir))
        XCTAssertFalse(fileExists(paths.configDir))

        try FileManager.default.createDirectory(at: paths.upstreamDir, withIntermediateDirectories: true)
        XCTAssertThrowsError(try projector.project()) { error in
            XCTAssertEqual(error as? RuntimeProjector.ProjectionError, .upstreamEmpty(paths.upstreamDir))
        }
        XCTAssertFalse(fileExists(paths.runtimeDir))
    }

    func testDanglingUpstreamEntryThrows() throws {
        let workspace = try TestWorkspace(label: "projector-dangling")
        let paths = workspace.makePaths(useResources: false)
        try writeFile(paths.upstreamDir.appendingPathComponent("good.py"), "ok")
        try FileManager.default.createSymbolicLink(
            atPath: paths.upstreamDir.appendingPathComponent("broken").path,
            withDestinationPath: "does-not-exist"
        )
        let projector = RuntimeProjector(paths: paths)
        XCTAssertThrowsError(try projector.project()) { error in
            XCTAssertEqual(
                error as? RuntimeProjector.ProjectionError,
                .danglingTarget(entry: "broken", target: "../upstream/broken")
            )
        }
    }

    func testReservedEntriesAreNotProjectedFromUpstream() throws {
        let workspace = try TestWorkspace(label: "projector-reserved")
        let paths = workspace.makePaths(useResources: false)
        try writeFile(paths.upstreamDir.appendingPathComponent("config/upstream-secret.txt"), "upstream-config")
        try writeFile(paths.upstreamDir.appendingPathComponent("log/upstream-log.txt"), "upstream-log")
        try writeFile(paths.upstreamDir.appendingPathComponent(".DS_Store"), "junk")
        try writeFile(paths.upstreamDir.appendingPathComponent("data/file.txt"), "data")

        let projector = RuntimeProjector(paths: paths)
        let report = try projector.project()
        XCTAssertEqual(report.upstreamEntries, ["data"])
        XCTAssertEqual(report.createdOrUpdated.sorted(), ["config", "data", "log"])

        XCTAssertEqual(symlinkTarget(paths.runtimeDir.appendingPathComponent("config")), "../config")
        XCTAssertEqual(symlinkTarget(paths.runtimeDir.appendingPathComponent("log")), paths.logsRoot.path)
        XCTAssertEqual(symlinkTarget(paths.runtimeDir.appendingPathComponent("data")), "../upstream/data")
        XCTAssertFalse(fileExists(paths.runtimeDir.appendingPathComponent("config/upstream-secret.txt")))
        XCTAssertFalse(fileExists(paths.runtimeDir.appendingPathComponent("log/upstream-log.txt")))
        XCTAssertFalse(fileExists(paths.runtimeDir.appendingPathComponent(".DS_Store")))
    }

    func testGitWorktreeProjectsTrackedHeadEntriesOnly() throws {
        let workspace = try TestWorkspace(label: "projector-git")
        let paths = workspace.makePaths(useResources: false)
        try writeFile(paths.upstreamDir.appendingPathComponent("alas.py"), "v1")
        try writeFile(paths.upstreamDir.appendingPathComponent("module/ocr.py"), "v1")
        _ = try GitTest.run(["init", "-q"], cwd: paths.upstreamDir)
        _ = try GitTest.run(["add", "."], cwd: paths.upstreamDir)
        _ = try GitTest.run(["commit", "-q", "-m", "init"], cwd: paths.upstreamDir)
        // Untracked entries are not part of the git HEAD tree.
        try writeFile(paths.upstreamDir.appendingPathComponent("untracked.txt"), "stray")
        try writeFile(paths.upstreamDir.appendingPathComponent("untracked_dir/file.txt"), "stray")

        let projector = RuntimeProjector(paths: paths)
        let report = try projector.project()
        XCTAssertEqual(report.upstreamEntries.sorted(), ["alas.py", "module"])
        XCTAssertEqual(report.createdOrUpdated.sorted(), ["alas.py", "config", "log", "module"])
        XCTAssertFalse(fileExists(paths.runtimeDir.appendingPathComponent("untracked.txt")))
        XCTAssertFalse(fileExists(paths.runtimeDir.appendingPathComponent("untracked_dir")))
    }

    func testNoWritesOutsideDataRootAndLogsRoot() throws {
        let workspace = try TestWorkspace(label: "projector-sandbox")
        let (paths, projector) = try makeUpstream(workspace)
        try writeFile(workspace.path("outside/canary.txt"), "canary")
        let outsideBefore = directoryEntries(workspace.path("outside"))

        _ = try projector.project()

        XCTAssertEqual(directoryEntries(workspace.path("outside")), outsideBefore)
        XCTAssertEqual(try readText(workspace.path("outside/canary.txt")), "canary")
        XCTAssertEqual(directoryEntries(workspace.resources), [])

        let home = workspace.home.resolvingSymlinksInPath()
        let enumerator = FileManager.default.enumerator(at: workspace.home, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        var inspected = 0
        let allowedRoots = [paths.dataRoot, paths.logsRoot].map {
            $0.resolvingSymlinksInPath().standardizedFileURL.path
        }
        let logsRootPaths = [paths.logsRoot.path, paths.logsRoot.resolvingSymlinksInPath().path]
        let libraryRoot = home.appendingPathComponent("Library").standardizedFileURL.path
        while let item = enumerator?.nextObject() as? URL {
            inspected += 1
            let itemPath = item.resolvingSymlinksInPath().standardizedFileURL.path
            let rawItemPath = item.standardizedFileURL.path
            let values = try item.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            let isSymlink = values.isSymbolicLink ?? false
            let isDirectory = values.isDirectory ?? false
            if isSymlink || !isDirectory {
                let allowed = allowedRoots.contains { itemPath == $0 || itemPath.hasPrefix($0 + "/") }
                XCTAssertTrue(allowed, "unexpected write outside data/log roots: \(itemPath)")
            } else {
                // Directories are either under Library or the Library ancestors themselves.
                let matches = [home.path, home.standardizedFileURL.path, rawItemPath].contains(itemPath)
                    || [home.path, home.standardizedFileURL.path].contains(rawItemPath)
                    || itemPath == libraryRoot
                    || itemPath.hasPrefix(libraryRoot + "/")
                XCTAssertTrue(matches, "unexpected directory outside injected Library: \(itemPath)")
            }
            if isSymlink {
                let destination = symlinkTarget(item) ?? ""
                XCTAssertTrue(
                    destination == "../config"
                        || logsRootPaths.contains(destination)
                        || destination.hasPrefix("../upstream/"),
                    "unexpected symlink destination \(destination) at \(itemPath)"
                )
            }
        }
        XCTAssertGreaterThan(inspected, 0)

        // Runtime/config maps into our injected config dir, never the host's.
        try writeFile(paths.runtimeDir.appendingPathComponent("config/probe.json"), "{}")
        XCTAssertEqual(try readText(paths.configDir.appendingPathComponent("probe.json")), "{}")
    }

    func testSafeEntryNameValidation() {
        XCTAssertTrue(RuntimeProjector.isSafeEntryName("assets"))
        XCTAssertTrue(RuntimeProjector.isSafeEntryName("module"))
        XCTAssertTrue(RuntimeProjector.isSafeEntryName(".hidden"))
        XCTAssertFalse(RuntimeProjector.isSafeEntryName(""))
        XCTAssertFalse(RuntimeProjector.isSafeEntryName("."))
        XCTAssertFalse(RuntimeProjector.isSafeEntryName(".."))
        XCTAssertFalse(RuntimeProjector.isSafeEntryName("a/b"))
        XCTAssertFalse(RuntimeProjector.isSafeEntryName("a\0b"))
        XCTAssertEqual(RuntimeProjector.configLinkTarget, "../config")
        XCTAssertTrue(RuntimeProjector.reservedEntryNames.contains(".git"))
        XCTAssertTrue(RuntimeProjector.reservedEntryNames.contains("config"))
        XCTAssertTrue(RuntimeProjector.reservedEntryNames.contains("log"))
    }
}
