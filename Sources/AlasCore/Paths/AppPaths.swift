import Foundation

/// Application profile. `prod` and `dev` are fully isolated side by side:
/// distinct bundle IDs, ports, data roots, log roots and Keychain/Defaults
/// identity, so AlasDev never touches a running production install or the
/// legacy `/Applications/AzurLaneAutoScript.app`.
public enum AppProfile: String, Codable, Sendable, CaseIterable {
    case prod
    case dev

    public static let environmentKey = "ALAS_PROFILE"
    public static let infoPlistKey = "AlasProfile"

    /// Compile-time default. Targets compiled with `-D ALAS_DEV` default to the
    /// dev profile; the XcodeGen `AlasDev` target additionally embeds
    /// `AlasProfile = dev` in its Info.plist and uses the dev bundle ID.
    public static var compiledDefault: AppProfile {
        #if ALAS_DEV
        return .dev
        #else
        return .prod
        #endif
    }

    /// Runtime detection order:
    /// 1. `ALAS_PROFILE` environment override (`dev` | `prod`),
    /// 2. Info.plist `AlasProfile` (`dev` | `prod`),
    /// 3. bundle identifier (`moe.taiho.alas.dev` => dev, `moe.taiho.alas` => prod),
    /// 4. compile-time `-D ALAS_DEV` flag, else `.prod`.
    public static func detect(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        bundleIdentifier: String? = Bundle.main.bundleIdentifier,
        infoProfile: String? = Bundle.main.object(forInfoDictionaryKey: AppProfile.infoPlistKey) as? String
    ) -> AppProfile {
        if let raw = environment[environmentKey]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !raw.isEmpty {
            switch raw {
            case "dev", "development": return .dev
            case "prod", "production": return .prod
            default: break
            }
        }
        if let raw = infoProfile?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            switch raw {
            case "dev", "development": return .dev
            case "prod", "production": return .prod
            default: break
            }
        }
        if let bundleIdentifier {
            if bundleIdentifier == AppPaths.devBundleIdentifier { return .dev }
            if bundleIdentifier == AppPaths.prodBundleIdentifier { return .prod }
        }
        return compiledDefault
    }
}

/// All filesystem locations owned by Alas, derived from the active profile.
///
/// Layout (architecture §2.2):
/// - `~/Library/Application Support/Alas(-Dev)/` — data root (upstream, config,
///   models, venv, state, runtime projection)
/// - `~/Library/Logs/Alas(-Dev)/` — logs root
/// - `<bundle>/Contents/Resources/` — immutable packaged resources
///   (`alas_bridge/`, `patches/`, `python-env/`, `mcp/mcp_server.py`)
///
/// Every base directory is injectable so tests never read or write the real
/// home directory.
public struct AppPaths: Sendable, Equatable {
    public static let prodBundleIdentifier = "moe.taiho.alas"
    public static let devBundleIdentifier = "moe.taiho.alas.dev"
    public static let prodDefaultPort = 22267
    public static let devDefaultPort = 22367
    public static let host = "127.0.0.1"

    public let profile: AppProfile
    public let homeDirectory: URL
    public let resourcesRoot: URL?

    public init(
        profile: AppProfile = AppProfile.detect(),
        homeDirectory: URL = AppPaths.defaultHomeDirectory(),
        resourcesRoot: URL? = AppPaths.bundleResourcesRoot()
    ) {
        self.profile = profile
        self.homeDirectory = homeDirectory
        self.resourcesRoot = resourcesRoot
    }

    public static func defaultHomeDirectory() -> URL {
        FileManager.default.homeDirectoryForCurrentUser
    }

    /// Environment override for the resource root (CLI / `scripts/dev_run.sh`).
    public static let resourcesEnvironmentKey = "ALAS_RESOURCES_DIR"

    /// Resource root: `ALAS_RESOURCES_DIR` override (CLI/dev), else the main
    /// bundle's `Contents/Resources`.
    public static func bundleResourcesRoot() -> URL? {
        if let override = ProcessInfo.processInfo.environment[resourcesEnvironmentKey], !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        return Bundle.main.resourceURL
    }

    /// Expected location of `alas_bridge/__main__.py` under a resource root;
    /// the bridge supervisor refuses to start without it.
    public static let bridgeEntryRelativePath = "alas_bridge/__main__.py"

    /// Resolves a developer resources override from settings. `nil` unless
    /// enabled and the directory looks like a resources root
    /// (`alas_bridge/__main__.py` present).
    public static func devResourcesOverride(
        enabled: Bool,
        path: String?,
        fileManager: FileManager = .default
    ) -> URL? {
        guard enabled else { return nil }
        let trimmed = (path ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let url = URL(fileURLWithPath: (trimmed as NSString).expandingTildeInPath, isDirectory: true)
        let entry = url.appendingPathComponent(bridgeEntryRelativePath).path
        guard fileManager.fileExists(atPath: entry) else { return nil }
        return url.standardizedFileURL
    }

    /// Launch-time resource root precedence: `ALAS_RESOURCES_DIR` environment
    /// override > enabled developer setting > the bundle `Resources` directory.
    /// The setting points elsewhere only when the env override is absent and
    /// the configured directory is valid; otherwise `base` is returned as-is.
    public static func resolveActive(
        base: AppPaths,
        settings: AppSettings,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> AppPaths {
        let envOverride = (environment[resourcesEnvironmentKey] ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard envOverride.isEmpty else { return base }
        guard let override = devResourcesOverride(
            enabled: settings.useDevResources,
            path: settings.devResourcesPath
        ) else {
            return base
        }
        return AppPaths(profile: base.profile, homeDirectory: base.homeDirectory, resourcesRoot: override)
    }

    // MARK: Identity

    public var bundleIdentifier: String {
        switch profile {
        case .prod: return Self.prodBundleIdentifier
        case .dev: return Self.devBundleIdentifier
        }
    }

    public var displayName: String {
        switch profile {
        case .prod: return "Alas"
        case .dev: return "Alas Dev"
        }
    }

    public var appName: String {
        switch profile {
        case .prod: return "Alas"
        case .dev: return "AlasDev"
        }
    }

    public var profileDirectoryName: String {
        switch profile {
        case .prod: return "Alas"
        case .dev: return "Alas-Dev"
        }
    }

    public var defaultPort: Int {
        switch profile {
        case .prod: return Self.prodDefaultPort
        case .dev: return Self.devDefaultPort
        }
    }

    public var host: String { Self.host }

    // MARK: Roots

    private var libraryDirectory: URL {
        homeDirectory.appendingPathComponent("Library", isDirectory: true)
    }

    /// `~/Library/Application Support/Alas(-Dev)/`
    public var dataRoot: URL {
        libraryDirectory
            .appendingPathComponent("Application Support", isDirectory: true)
            .appendingPathComponent(profileDirectoryName, isDirectory: true)
    }

    /// `~/Library/Logs/Alas(-Dev)/`
    public var logsRoot: URL {
        libraryDirectory
            .appendingPathComponent("Logs", isDirectory: true)
            .appendingPathComponent(profileDirectoryName, isDirectory: true)
    }

    // MARK: Data subdirectories

    public var upstreamDir: URL { dataRoot.appendingPathComponent("upstream", isDirectory: true) }
    public var configDir: URL { dataRoot.appendingPathComponent("config", isDirectory: true) }
    public var modelsDir: URL { dataRoot.appendingPathComponent("models", isDirectory: true) }
    public var venvDir: URL { dataRoot.appendingPathComponent("venv", isDirectory: true) }
    public var stateDir: URL { dataRoot.appendingPathComponent("state", isDirectory: true) }
    public var runtimeDir: URL { dataRoot.appendingPathComponent("runtime", isDirectory: true) }

    // MARK: State files

    public var settingsFile: URL { stateDir.appendingPathComponent("settings.json") }
    public var syncStateFile: URL { stateDir.appendingPathComponent("sync_state.json") }
    public var runtimeFile: URL { stateDir.appendingPathComponent("runtime.json") }
    /// Persisted mapping of AVD name -> PID spawned by this Alas profile.
    public var emulatorOwnershipFile: URL { stateDir.appendingPathComponent("emulator_ownership.json") }
    /// Local launcher control-plane metadata (`socket`, `token`, `pid`, mode 0600).
    public var shellControlFile: URL { stateDir.appendingPathComponent("shell_control.json") }
    /// Local Unix-domain socket for launcher-owned control actions (mode 0600).
    public var shellControlSocketFile: URL { stateDir.appendingPathComponent("shell_control.sock") }
    /// Latest real shell/engine failure snapshot (overwritten per failure).
    public var lastFailureFile: URL { stateDir.appendingPathComponent("last_failure.json") }
    /// Snapshot of the last known-good patch bundle used for rollback.
    public var lastGoodPatchBundleDir: URL { stateDir.appendingPathComponent("last_good_patch_bundle", isDirectory: true) }

    // MARK: Logs

    public var bridgeLogFile: URL { logsRoot.appendingPathComponent("bridge.log") }
    /// First-party shell log (`ShellLog` file sink, 5 MB × 3 rotation).
    public var shellLogFile: URL { logsRoot.appendingPathComponent("shell.log") }

    // MARK: Bundle resources

    public var bridgeResourcesDir: URL? {
        resourcesRoot?.appendingPathComponent("alas_bridge", isDirectory: true)
    }

    public var patchesResourcesDir: URL? {
        resourcesRoot?.appendingPathComponent("patches", isDirectory: true)
    }

    public var pythonEnvResourcesDir: URL? {
        resourcesRoot?.appendingPathComponent("python-env", isDirectory: true)
    }

    public var mcpResourcesDir: URL? {
        resourcesRoot?.appendingPathComponent("mcp", isDirectory: true)
    }

    public var mcpServerFile: URL? {
        mcpResourcesDir?.appendingPathComponent("mcp_server.py")
    }

    /// `mcp/mcp_server.py` only when it actually exists on disk.
    public var existingMCPServerFile: URL? {
        guard let file = mcpServerFile, FileManager.default.fileExists(atPath: file.path) else { return nil }
        return file
    }

    /// Conventional developer resources directory: `<dataRoot>/dev_resources`
    /// (the symlink farm built by `scripts/dev_run.sh`).
    public var devResourcesDefaultDir: URL {
        dataRoot.appendingPathComponent("dev_resources", isDirectory: true)
    }

    // MARK: Directory creation

    /// Create all writable directories (idempotent). Never touches the bundle.
    public func ensureDirectories(fileManager: FileManager = .default) throws {
        let directories = [dataRoot, logsRoot, upstreamDir, configDir, modelsDir, venvDir, stateDir, runtimeDir]
        for directory in directories {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        }
    }
}
