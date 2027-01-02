import Foundation

/// OCR inference backend injected into the bridge via `ALAS_OCR_BACKEND`.
public enum OCRBackend: String, Codable, Sendable, CaseIterable {
    case cpu
    case ane
}

/// Emulator fleet control tier (mirrors Rust `ControlTier`):
/// `readonly` ⊂ `manual` ⊂ `selfheal` — strictly escalating.
public enum EmulatorControlTier: String, Codable, Sendable, CaseIterable {
    /// Monitor only: never start/stop the emulator.
    case readonly
    /// Manual start/stop allowed; MaaEnd mutex auto-blocks starts (default).
    case manual
    /// `manual` plus automatic crash revival/self-heal.
    case selfheal
}

/// Persistent shell/application settings stored atomically at
/// `<dataRoot>/state/settings.json`.
///
/// Decoding is tolerant: a missing file, corrupt JSON or individually invalid
/// fields fall back to defaults instead of failing. Encoding always writes the
/// complete field set.
public struct AppSettings: Codable, Sendable, Equatable {
    /// Shell language ID (`zh-CN`, `zh-TW`, `en-US`, `ja-JP`). `nil` = Follow System
    /// (first supported system preferred language, else `zh-CN`).
    public var language: String?
    /// Start the bridge (and engine) when the app launches.
    public var autoStartEngine: Bool
    /// Register the app as a login item (`SMAppService.mainApp`).
    public var launchAtLogin: Bool
    /// OCR backend (`cpu` default, `ane` = CoreML static-width model).
    public var ocrBackend: OCRBackend
    /// Optional custom `uv` executable path; `nil`/empty = auto-detect.
    public var uvPath: String?
    /// Bridge listen port (default 22267 prod / 22367 dev).
    public var port: Int
    /// Pull + apply upstream updates at launch.
    public var autoUpdateUpstream: Bool
    /// Closing the main window hides to the menu bar instead of quitting.
    public var closeToTray: Bool
    /// Hide the Dock icon while running in the background (`.accessory`).
    public var hideDockInBackground: Bool
    /// Emulator fleet control tier.
    public var emulatorControlTier: EmulatorControlTier
    /// Start emulators headless (`-no-window`) by default.
    public var emulatorDefaultHeadless: Bool
    /// Allow the one-click windowed/headless mode switch.
    public var emulatorQuickSwitch: Bool
    /// Idle auto-restart trigger tier for headless AVDs.
    public var emulatorIdleRestartMode: EmulatorIdleRestartMode
    /// Log retention window in days.
    public var logRetentionDays: Int
    /// Log retention size budget in GB.
    public var logSizeLimitGB: Double
    /// Master notification toggle.
    public var notifyEnabled: Bool
    /// Notify when a scheduler dies unexpectedly.
    public var notifySchedulerDeath: Bool
    /// Notify when a task completes.
    public var notifyTaskComplete: Bool
    /// Notify on emulator fleet events (died/crash revived/halted/stuck).
    public var notifyEmulatorEvents: Bool
    /// Relay notifications through the instance's OnePush config.
    public var notifyOnepush: Bool
    /// Minimum level captured by first-party shell logging (`shell.log` +
    /// Unified Logging + the in-app "Shell" terminal source).
    public var shellLogLevel: ShellLogLevel
    /// Developer: load the runtime resources (`alas_bridge/`, `patches/`,
    /// `python-env/`, `mcp/`) from `devResourcesPath` instead of the app
    /// bundle. Off by default; applies on the next app launch.
    public var useDevResources: Bool
    /// Directory backing `useDevResources`; `nil`/empty = unset.
    public var devResourcesPath: String?

    public init(
        language: String? = nil,
        autoStartEngine: Bool = true,
        launchAtLogin: Bool = false,
        ocrBackend: OCRBackend = .cpu,
        uvPath: String? = nil,
        port: Int = AppPaths.prodDefaultPort,
        autoUpdateUpstream: Bool = true,
        closeToTray: Bool = true,
        hideDockInBackground: Bool = true,
        emulatorControlTier: EmulatorControlTier = .manual,
        emulatorDefaultHeadless: Bool = false,
        emulatorQuickSwitch: Bool = false,
        emulatorIdleRestartMode: EmulatorIdleRestartMode = .standard,
        logRetentionDays: Int = 14,
        logSizeLimitGB: Double = 5.0,
        notifyEnabled: Bool = true,
        notifySchedulerDeath: Bool = true,
        notifyTaskComplete: Bool = false,
        notifyEmulatorEvents: Bool = true,
        notifyOnepush: Bool = false,
        shellLogLevel: ShellLogLevel = .info,
        useDevResources: Bool = false,
        devResourcesPath: String? = nil
    ) {
        self.language = language
        self.autoStartEngine = autoStartEngine
        self.launchAtLogin = launchAtLogin
        self.ocrBackend = ocrBackend
        self.uvPath = uvPath
        self.port = port
        self.autoUpdateUpstream = autoUpdateUpstream
        self.closeToTray = closeToTray
        self.hideDockInBackground = hideDockInBackground
        self.emulatorControlTier = emulatorControlTier
        self.emulatorDefaultHeadless = emulatorDefaultHeadless
        self.emulatorQuickSwitch = emulatorQuickSwitch
        self.emulatorIdleRestartMode = emulatorIdleRestartMode
        self.logRetentionDays = logRetentionDays
        self.logSizeLimitGB = logSizeLimitGB
        self.notifyEnabled = notifyEnabled
        self.notifySchedulerDeath = notifySchedulerDeath
        self.notifyTaskComplete = notifyTaskComplete
        self.notifyEmulatorEvents = notifyEmulatorEvents
        self.notifyOnepush = notifyOnepush
        self.shellLogLevel = shellLogLevel
        self.useDevResources = useDevResources
        self.devResourcesPath = devResourcesPath
    }

    /// Profile-aware defaults.
    public static func defaults(profile: AppProfile) -> AppSettings {
        let port = profile == .dev ? AppPaths.devDefaultPort : AppPaths.prodDefaultPort
        return AppSettings(port: port)
    }

    // MARK: Codable (tolerant)

    private enum CodingKeys: String, CodingKey {
        case language
        case autoStartEngine
        case launchAtLogin
        case ocrBackend
        case uvPath
        case port
        case autoUpdateUpstream
        case closeToTray
        case hideDockInBackground
        case emulatorControlTier
        case emulatorDefaultHeadless
        case emulatorQuickSwitch
        case emulatorIdleRestartMode
        case logRetentionDays
        case logSizeLimitGB
        case notifyEnabled
        case notifySchedulerDeath
        case notifyTaskComplete
        case notifyEmulatorEvents
        case notifyOnepush
        case shellLogLevel
        case useDevResources
        case devResourcesPath
    }

    /// Pre-tier storage key (`emulatorIdleRestart: Bool`), read-only.
    private enum LegacyCodingKeys: String, CodingKey {
        case emulatorIdleRestart
    }

    public init(from decoder: Decoder) throws {
        let defaults = (decoder.userInfo[.appSettingsDefaults] as? AppSettings)
            ?? AppSettings.defaults(profile: .prod)
        let container = try decoder.container(keyedBy: CodingKeys.self)

        let decodedLanguage = try? container.decodeIfPresent(String.self, forKey: .language)
        self.language = decodedLanguage ?? defaults.language
        self.autoStartEngine = (try? container.decodeIfPresent(Bool.self, forKey: .autoStartEngine)) ?? defaults.autoStartEngine
        self.launchAtLogin = (try? container.decodeIfPresent(Bool.self, forKey: .launchAtLogin)) ?? defaults.launchAtLogin
        self.ocrBackend = (try? container.decodeIfPresent(OCRBackend.self, forKey: .ocrBackend)) ?? defaults.ocrBackend
        let decodedUvPath = try? container.decodeIfPresent(String.self, forKey: .uvPath)
        self.uvPath = decodedUvPath ?? defaults.uvPath
        if let port = try? container.decodeIfPresent(Int.self, forKey: .port), (1...65535).contains(port) {
            self.port = port
        } else {
            self.port = defaults.port
        }
        self.autoUpdateUpstream = (try? container.decodeIfPresent(Bool.self, forKey: .autoUpdateUpstream)) ?? defaults.autoUpdateUpstream
        self.closeToTray = (try? container.decodeIfPresent(Bool.self, forKey: .closeToTray)) ?? defaults.closeToTray
        self.hideDockInBackground = (try? container.decodeIfPresent(Bool.self, forKey: .hideDockInBackground)) ?? defaults.hideDockInBackground
        self.emulatorControlTier = (try? container.decodeIfPresent(EmulatorControlTier.self, forKey: .emulatorControlTier)) ?? defaults.emulatorControlTier
        self.emulatorDefaultHeadless = (try? container.decodeIfPresent(Bool.self, forKey: .emulatorDefaultHeadless)) ?? defaults.emulatorDefaultHeadless
        self.emulatorQuickSwitch = (try? container.decodeIfPresent(Bool.self, forKey: .emulatorQuickSwitch)) ?? defaults.emulatorQuickSwitch
        if let mode = try? container.decodeIfPresent(EmulatorIdleRestartMode.self, forKey: .emulatorIdleRestartMode) {
            self.emulatorIdleRestartMode = mode
        } else if let legacy = try? decoder.container(keyedBy: LegacyCodingKeys.self),
                  let enabled = try? legacy.decodeIfPresent(Bool.self, forKey: .emulatorIdleRestart) {
            self.emulatorIdleRestartMode = enabled ? .conservative : .off
        } else {
            self.emulatorIdleRestartMode = defaults.emulatorIdleRestartMode
        }
        if let days = try? container.decodeIfPresent(Int.self, forKey: .logRetentionDays), days >= 1 {
            self.logRetentionDays = days
        } else {
            self.logRetentionDays = defaults.logRetentionDays
        }
        if let gb = try? container.decodeIfPresent(Double.self, forKey: .logSizeLimitGB), gb > 0 {
            self.logSizeLimitGB = gb
        } else {
            self.logSizeLimitGB = defaults.logSizeLimitGB
        }
        self.notifyEnabled = (try? container.decodeIfPresent(Bool.self, forKey: .notifyEnabled)) ?? defaults.notifyEnabled
        self.notifySchedulerDeath = (try? container.decodeIfPresent(Bool.self, forKey: .notifySchedulerDeath)) ?? defaults.notifySchedulerDeath
        self.notifyTaskComplete = (try? container.decodeIfPresent(Bool.self, forKey: .notifyTaskComplete)) ?? defaults.notifyTaskComplete
        self.notifyEmulatorEvents = (try? container.decodeIfPresent(Bool.self, forKey: .notifyEmulatorEvents)) ?? defaults.notifyEmulatorEvents
        self.notifyOnepush = (try? container.decodeIfPresent(Bool.self, forKey: .notifyOnepush)) ?? defaults.notifyOnepush
        self.shellLogLevel = (try? container.decodeIfPresent(ShellLogLevel.self, forKey: .shellLogLevel)) ?? defaults.shellLogLevel
        self.useDevResources = (try? container.decodeIfPresent(Bool.self, forKey: .useDevResources)) ?? defaults.useDevResources
        let decodedDevResourcesPath = try? container.decodeIfPresent(String.self, forKey: .devResourcesPath)
        self.devResourcesPath = decodedDevResourcesPath ?? defaults.devResourcesPath
    }
}

extension CodingUserInfoKey {
    /// Profile-aware defaults handed to `AppSettings.init(from:)`.
    static let appSettingsDefaults = CodingUserInfoKey(rawValue: "moe.taiho.alas.settingsDefaults")!
}

/// Outcome of loading settings, including recovery diagnostics.
public struct AppSettingsLoadResult: Sendable, Equatable {
    public let settings: AppSettings
    /// Whether a settings file existed on disk.
    public let existed: Bool
    /// True when the file existed but could not be decoded and defaults were used.
    public let recoveredFromCorruption: Bool
    public let recoveryMessage: String?

    public var needsSave: Bool { recoveredFromCorruption }
}

/// Atomic persistence helper for `AppSettings`.
public struct AppSettingsStore: Sendable {
    public let fileURL: URL
    public let profile: AppProfile

    public init(paths: AppPaths) {
        self.fileURL = paths.settingsFile
        self.profile = paths.profile
    }

    public init(fileURL: URL, profile: AppProfile) {
        self.fileURL = fileURL
        self.profile = profile
    }

    public var defaults: AppSettings {
        AppSettings.defaults(profile: profile)
    }

    /// Load settings with diagnostics. Missing or corrupt files yield defaults.
    public func loadResult() -> AppSettingsLoadResult {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: fileURL.path) else {
            return AppSettingsLoadResult(
                settings: defaults,
                existed: false,
                recoveredFromCorruption: false,
                recoveryMessage: nil
            )
        }
        let data: Data
        do {
            data = try Data(contentsOf: fileURL)
        } catch {
            return AppSettingsLoadResult(
                settings: defaults,
                existed: true,
                recoveredFromCorruption: true,
                recoveryMessage: "read failed: \(error)"
            )
        }
        let decoder = JSONDecoder()
        decoder.userInfo[.appSettingsDefaults] = defaults
        do {
            let settings = try decoder.decode(AppSettings.self, from: data)
            return AppSettingsLoadResult(
                settings: settings,
                existed: true,
                recoveredFromCorruption: false,
                recoveryMessage: nil
            )
        } catch {
            return AppSettingsLoadResult(
                settings: defaults,
                existed: true,
                recoveredFromCorruption: true,
                recoveryMessage: "decode failed: \(error)"
            )
        }
    }

    /// Convenience: the effective settings (defaults on missing/corrupt).
    public func load() -> AppSettings {
        loadResult().settings
    }

    /// Atomically persist settings (`tmp + fsync + rename`).
    public func save(_ settings: AppSettings) throws {
        try AtomicFile.writeJSON(settings, to: fileURL)
    }
}
