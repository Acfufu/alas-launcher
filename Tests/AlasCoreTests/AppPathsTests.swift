import XCTest
@testable import AlasCore

final class AppPathsTests: XCTestCase {
    func testProdIdentityAndRootsWithInjectedHome() throws {
        let workspace = try TestWorkspace(label: "paths-prod")
        let paths = AppPaths(profile: .prod, homeDirectory: workspace.home, resourcesRoot: nil)

        XCTAssertEqual(paths.profile, .prod)
        XCTAssertEqual(paths.bundleIdentifier, "moe.taiho.alas")
        XCTAssertEqual(AppPaths.prodBundleIdentifier, "moe.taiho.alas")
        XCTAssertEqual(paths.displayName, "Alas")
        XCTAssertEqual(paths.appName, "Alas")
        XCTAssertEqual(paths.profileDirectoryName, "Alas")
        XCTAssertEqual(paths.defaultPort, 22267)
        XCTAssertEqual(AppPaths.prodDefaultPort, 22267)
        XCTAssertEqual(paths.host, "127.0.0.1")
        XCTAssertEqual(AppPaths.host, "127.0.0.1")

        XCTAssertEqual(paths.dataRoot.path, workspace.home.appendingPathComponent("Library/Application Support/Alas").path)
        XCTAssertEqual(paths.logsRoot.path, workspace.home.appendingPathComponent("Library/Logs/Alas").path)
        XCTAssertEqual(paths.upstreamDir.path, paths.dataRoot.appendingPathComponent("upstream").path)
        XCTAssertEqual(paths.configDir.path, paths.dataRoot.appendingPathComponent("config").path)
        XCTAssertEqual(paths.modelsDir.path, paths.dataRoot.appendingPathComponent("models").path)
        XCTAssertEqual(paths.venvDir.path, paths.dataRoot.appendingPathComponent("venv").path)
        XCTAssertEqual(paths.stateDir.path, paths.dataRoot.appendingPathComponent("state").path)
        XCTAssertEqual(paths.runtimeDir.path, paths.dataRoot.appendingPathComponent("runtime").path)
        XCTAssertEqual(paths.settingsFile.path, paths.stateDir.appendingPathComponent("settings.json").path)
        XCTAssertEqual(paths.syncStateFile.path, paths.stateDir.appendingPathComponent("sync_state.json").path)
        XCTAssertEqual(paths.runtimeFile.path, paths.stateDir.appendingPathComponent("runtime.json").path)
        XCTAssertEqual(
            paths.lastGoodPatchBundleDir.path,
            paths.stateDir.appendingPathComponent("last_good_patch_bundle").path
        )
        XCTAssertEqual(paths.bridgeLogFile.path, paths.logsRoot.appendingPathComponent("bridge.log").path)

        // Injected base dirs: nothing resolves into the real home directory.
        XCTAssertFalse(paths.dataRoot.path.hasPrefix(NSHomeDirectory()))
        XCTAssertTrue(paths.dataRoot.path.hasPrefix(workspace.home.path))
        XCTAssertTrue(paths.logsRoot.path.hasPrefix(workspace.home.path))
    }

    func testDevIdentityAndRoots() throws {
        let workspace = try TestWorkspace(label: "paths-dev")
        let paths = AppPaths(profile: .dev, homeDirectory: workspace.home, resourcesRoot: nil)

        XCTAssertEqual(paths.bundleIdentifier, "moe.taiho.alas.dev")
        XCTAssertEqual(AppPaths.devBundleIdentifier, "moe.taiho.alas.dev")
        XCTAssertEqual(paths.displayName, "Alas Dev")
        XCTAssertEqual(paths.appName, "AlasDev")
        XCTAssertEqual(paths.profileDirectoryName, "Alas-Dev")
        XCTAssertEqual(paths.defaultPort, 22367)
        XCTAssertEqual(AppPaths.devDefaultPort, 22367)

        XCTAssertEqual(
            paths.dataRoot.path,
            workspace.home.appendingPathComponent("Library/Application Support/Alas-Dev").path
        )
        XCTAssertEqual(
            paths.logsRoot.path,
            workspace.home.appendingPathComponent("Library/Logs/Alas-Dev").path
        )
        XCTAssertFalse(paths.dataRoot.path == paths.homeDirectory.appendingPathComponent("Library/Application Support/Alas").path)
    }

    func testBundleResourceLocations() throws {
        let workspace = try TestWorkspace(label: "paths-res")
        let resources = workspace.resources
        let paths = AppPaths(profile: .dev, homeDirectory: workspace.home, resourcesRoot: resources)

        XCTAssertEqual(paths.bridgeResourcesDir?.path, resources.appendingPathComponent("alas_bridge").path)
        XCTAssertEqual(paths.patchesResourcesDir?.path, resources.appendingPathComponent("patches").path)
        XCTAssertEqual(paths.pythonEnvResourcesDir?.path, resources.appendingPathComponent("python-env").path)
        XCTAssertEqual(paths.mcpResourcesDir?.path, resources.appendingPathComponent("mcp").path)
        XCTAssertEqual(
            paths.mcpServerFile?.path,
            resources.appendingPathComponent("mcp/mcp_server.py").path
        )

        let bare = AppPaths(profile: .dev, homeDirectory: workspace.home, resourcesRoot: nil)
        XCTAssertNil(bare.bridgeResourcesDir)
        XCTAssertNil(bare.patchesResourcesDir)
        XCTAssertNil(bare.pythonEnvResourcesDir)
        XCTAssertNil(bare.mcpResourcesDir)
        XCTAssertNil(bare.mcpServerFile)
    }

    func testEnsureDirectoriesCreatesAllWritableRootsIdempotently() throws {
        let workspace = try TestWorkspace(label: "paths-dirs")
        let paths = workspace.makePaths(profile: .dev, useResources: false)

        try paths.ensureDirectories()
        let directories = [
            paths.dataRoot, paths.logsRoot, paths.upstreamDir, paths.configDir,
            paths.modelsDir, paths.venvDir, paths.stateDir, paths.runtimeDir,
        ]
        for directory in directories {
            var isDirectory: ObjCBool = false
            XCTAssertTrue(
                FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory),
                "missing \(directory.path)"
            )
            XCTAssertTrue(isDirectory.boolValue)
        }

        // Idempotent second call.
        XCTAssertNoThrow(try paths.ensureDirectories())

        // Only Library/... exists under the injected home.
        XCTAssertEqual(directoryEntries(workspace.home), ["Library"])
        XCTAssertFalse(fileExists(paths.dataRoot.appendingPathComponent("settings.json")))
    }

    func testProfileDetectionOrder() {
        // Environment wins over Info.plist + bundle id.
        XCTAssertEqual(
            AppProfile.detect(environment: ["ALAS_PROFILE": "dev"], bundleIdentifier: "moe.taiho.alas", infoProfile: "prod"),
            .dev
        )
        XCTAssertEqual(
            AppProfile.detect(environment: ["ALAS_PROFILE": " PROD "], bundleIdentifier: "moe.taiho.alas.dev", infoProfile: "dev"),
            .prod
        )
        // Invalid env value falls through to Info.plist.
        XCTAssertEqual(
            AppProfile.detect(environment: ["ALAS_PROFILE": "staging"], bundleIdentifier: "moe.taiho.alas", infoProfile: "dev"),
            .dev
        )
        XCTAssertEqual(
            AppProfile.detect(environment: ["ALAS_PROFILE": "development"], bundleIdentifier: nil, infoProfile: nil),
            .dev
        )
        // Info.plist wins over bundle id.
        XCTAssertEqual(
            AppProfile.detect(environment: [:], bundleIdentifier: "moe.taiho.alas", infoProfile: "dev"),
            .dev
        )
        XCTAssertEqual(
            AppProfile.detect(environment: [:], bundleIdentifier: "moe.taiho.alas.dev", infoProfile: "production"),
            .prod
        )
        // Bundle identifier fallback.
        XCTAssertEqual(
            AppProfile.detect(environment: [:], bundleIdentifier: "moe.taiho.alas.dev", infoProfile: "garbage"),
            .dev
        )
        XCTAssertEqual(
            AppProfile.detect(environment: [:], bundleIdentifier: "moe.taiho.alas", infoProfile: nil),
            .prod
        )
        // Unknown bundle id falls to compiled default (prod in test build).
        XCTAssertEqual(
            AppProfile.detect(environment: [:], bundleIdentifier: "com.example.other", infoProfile: nil),
            AppProfile.compiledDefault
        )
        #if ALAS_DEV
        XCTAssertEqual(AppProfile.compiledDefault, .dev)
        #else
        XCTAssertEqual(AppProfile.compiledDefault, .prod)
        #endif
    }

    func testProfileConstants() {
        XCTAssertEqual(AppProfile.environmentKey, "ALAS_PROFILE")
        XCTAssertEqual(AppProfile.infoPlistKey, "AlasProfile")
        XCTAssertEqual(AppProfile.allCases, [.prod, .dev])
        XCTAssertEqual(AppPaths.bundleResourcesRoot()?.path, Bundle.main.resourceURL?.path)
    }
}
