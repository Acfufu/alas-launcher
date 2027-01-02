import Foundation

// MARK: - Control tier

/// Emulator fleet control tier (mirrors Rust `ControlTier`):
/// `readonly` ⊂ `manual` ⊂ `selfheal` — ONE strictly escalating enum so
/// "mutex off + auto-revive on" cannot be configured by construction.
public enum ControlTier: String, Codable, Sendable, CaseIterable, Comparable {
    /// Monitor only: never start/stop the emulator.
    case readonly
    /// Manual start/stop allowed; the MaaEnd mutex auto-blocks starts (default).
    case manual
    /// `manual` plus automatic crash revival guarded by the 300s breaker.
    case selfheal

    public init(_ tier: EmulatorControlTier) {
        switch tier {
        case .readonly: self = .readonly
        case .manual: self = .manual
        case .selfheal: self = .selfheal
        }
    }

    /// Bridge to the persisted `AppSettings` field.
    public var settingsTier: EmulatorControlTier {
        switch self {
        case .readonly: return .readonly
        case .manual: return .manual
        case .selfheal: return .selfheal
        }
    }

    /// Stable settings/menu id (`readonly` | `manual` | `selfheal`).
    public var id: String { rawValue }

    public init?(id: String) {
        self.init(rawValue: id)
    }

    private var rank: Int {
        switch self {
        case .readonly: return 0
        case .manual: return 1
        case .selfheal: return 2
        }
    }

    public static func < (lhs: ControlTier, rhs: ControlTier) -> Bool {
        lhs.rank < rhs.rank
    }

    /// Whether explicit start/stop/switch actions are permitted.
    public var allowsManualControl: Bool { rank >= ControlTier.manual.rank }

    /// Whether the self-heal poller may auto-revive dead AVDs.
    public var allowsSelfHeal: Bool { self == .selfheal }
}

// MARK: - Incidents

/// Emulator incident kinds surfaced to the notification pipeline. Detection
/// is passive and tier-independent; only crash HANDLING varies by tier.
public enum EmuIncident: String, Codable, Sendable, CaseIterable, Equatable {
    /// AVD died and the current disposition will not auto-revive.
    case died
    /// AVD died and the self-heal poller relaunched it.
    case crashRevived
    /// Death inside the crash-loop window — auto-revive halted until manual start.
    case crashHalt
    /// Serial present but `adb shell` unresponsive twice in a row.
    case stuck
    /// Headless AVD relaunched after long idle uptime (maintenance).
    case idleRestarted

    /// Wording for the notification body `{incident}` placeholder. Exact
    /// parity with Rust `EmuIncident::as_str`.
    public var asStr: String {
        switch self {
        case .died: return "crashed, no auto-revive (restart manually if unintended)"
        case .crashRevived: return "crashed, auto-revived"
        case .crashHalt: return "crash-loop halt, manual start required"
        case .stuck: return "guest stuck (adb unresponsive)"
        case .idleRestarted: return "idle auto-restart (maintenance)"
        }
    }
}

/// One incident for one AVD, delivered through the event stream / notification hub.
public struct EmuEvent: Sendable, Equatable, Codable {
    public let avd: String
    public let incident: EmuIncident

    public init(avd: String, incident: EmuIncident) {
        self.avd = avd
        self.incident = incident
    }
}

// MARK: - Run mode / process metadata

public enum EmulatorRunMode: String, Codable, Sendable, Equatable {
    case windowed
    case headless

    public var headless: Bool { self == .headless }
}

/// Whether a running emulator process was spawned by this Alas profile
/// (`managed`) or originated externally (e.g. an IDE terminal / script).
public enum EmulatorOwnership: String, Codable, Sendable, Equatable {
    case managed
    case external
}

/// Atomic persistence for `<dataRoot>/state/emulator_ownership.json`
/// (`[avdName: qemuPID]`) so Alas recognizes emulators it spawned even across
/// launcher restarts.
public struct EmulatorOwnershipStore: Sendable {
    public let fileURL: URL

    public init(paths: AppPaths) {
        self.fileURL = paths.emulatorOwnershipFile
    }

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    /// Load persisted AVD -> PID map; missing or corrupt files return `[:]`.
    public func load() -> [String: Int32] {
        guard FileManager.default.fileExists(atPath: fileURL.path),
              let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode([String: Int32].self, from: data) else {
            return [:]
        }
        return decoded.filter { !$0.key.isEmpty && $0.value > 0 }
    }

    /// Atomically persist the AVD -> PID map.
    public func save(_ map: [String: Int32]) {
        let sanitized = map.filter { !$0.key.isEmpty && $0.value > 0 }
        _ = try? AtomicFile.writeJSON(sanitized, to: fileURL)
    }
}

/// Running qemu metadata parsed from one `ps` command line.
public struct QemuProcessInfo: Sendable, Equatable, Codable {
    public let port: UInt16?
    public let headless: Bool
    public let pid: Int32?

    public init(port: UInt16?, headless: Bool, pid: Int32? = nil) {
        self.port = port
        self.headless = headless
        self.pid = pid
    }

    public var mode: EmulatorRunMode { headless ? .headless : .windowed }
}

public struct QemuLineMatch: Sendable, Equatable {
    public let avd: String
    public let process: QemuProcessInfo

    public init(avd: String, process: QemuProcessInfo) {
        self.avd = avd
        self.process = process
    }
}

/// Result of ONE `ps` scan: MaaEnd presence + running qemu map.
public struct EmulatorProcessScan: Sendable, Equatable {
    public let maaendPresent: Bool
    public let running: [String: QemuProcessInfo]

    public static let empty = EmulatorProcessScan(maaendPresent: false, running: [:])

    public init(maaendPresent: Bool, running: [String: QemuProcessInfo]) {
        self.maaendPresent = maaendPresent
        self.running = running
    }
}

// MARK: - Environment / policy / errors

/// Resolved Android SDK layout. Injected so tests never read the real SDK/AVD
/// directories and production honours GUI launches (no PATH dependency).
public struct EmulatorEnvironment: Sendable, Equatable {
    public let sdkRoot: URL
    public let avdHome: URL

    public init(sdkRoot: URL, avdHome: URL) {
        self.sdkRoot = sdkRoot
        self.avdHome = avdHome
    }

    /// `ANDROID_HOME` → `ANDROID_SDK_ROOT` → `~/Library/Android/sdk`;
    /// `ANDROID_AVD_HOME` → `~/.android/avd`.
    public static func detect(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> EmulatorEnvironment {
        let home: URL
        if let raw = environment["HOME"], !raw.isEmpty {
            home = URL(fileURLWithPath: raw, isDirectory: true)
        } else {
            home = homeDirectory
        }
        let sdk: URL
        if let raw = environment["ANDROID_HOME"], !raw.isEmpty {
            sdk = URL(fileURLWithPath: raw, isDirectory: true)
        } else if let raw = environment["ANDROID_SDK_ROOT"], !raw.isEmpty {
            sdk = URL(fileURLWithPath: raw, isDirectory: true)
        } else {
            sdk = home.appendingPathComponent("Library/Android/sdk", isDirectory: true)
        }
        let avd: URL
        if let raw = environment["ANDROID_AVD_HOME"], !raw.isEmpty {
            avd = URL(fileURLWithPath: raw, isDirectory: true)
        } else {
            avd = home.appendingPathComponent(".android/avd", isDirectory: true)
        }
        return EmulatorEnvironment(sdkRoot: sdk, avdHome: avd)
    }

    public var adbURL: URL { sdkRoot.appendingPathComponent("platform-tools/adb") }
    public var emulatorURL: URL { sdkRoot.appendingPathComponent("emulator/emulator") }
    public var moltenVKICDURL: URL {
        sdkRoot.appendingPathComponent(EmulatorLaunch.moltenVKICDRelativePath)
    }
}

/// Timing constants / tunables (defaults mirror `src/emulators.rs`).
public struct EmulatorFleetPolicy: Sendable, Equatable {
    /// Minimum uptime before a self-heal revive is allowed (crash-loop breaker).
    public var minUptime: TimeInterval = 300
    /// Self-heal poller cycle.
    public var pollInterval: TimeInterval = 15
    /// Uptime before stuck probing starts (boot grace).
    public var stuckBootGrace: TimeInterval = 120
    /// `adb shell echo ok` probe budget.
    public var stuckProbeTimeout: TimeInterval = 5
    /// `ps` / `adb devices` / `adb emu avd name` probe budget.
    public var probeTimeout: TimeInterval = 5
    /// `adb emu kill` budget.
    public var emuKillTimeout: TimeInterval = 10
    /// Purposeful-stop marker freshness window.
    public var expectedStopTTL: TimeInterval = 60
    /// `switchMode`: wait budget for the old emulator to exit.
    public var switchStopTimeout: TimeInterval = 20
    /// `switchMode`: exit-poll interval.
    public var switchStopPoll: TimeInterval = 0.3
    /// `switchMode`: settle delay after exit before relaunch.
    public var switchPostExitSettle: TimeInterval = 0.3
    /// Uptime before the idle-restart guardian relaunches a headless AVD:
    /// the sole trigger for `.conservative` and the fallback for the
    /// active-time tiers.
    public var idleRestartThreshold: TimeInterval = 6 * 3600

    public init() {}

    public static let `default` = EmulatorFleetPolicy()
}

public enum EmulatorFleetError: Error, Equatable, Sendable, LocalizedError {
    case busy
    case readOnly
    case maaendMutex
    case noSuchAVD
    case emulatorBinaryMissing
    case alreadyRunning
    case notRunning
    case notReady
    case alreadyInMode
    case quickSwitchDisabled
    case idleRestartDisabled
    case notHeadless
    case adbFailed
    case stopTimeout
    case spawnFailed(String)

    /// Stable code strings matching `src/emulators.rs` `Result<_, String>` errors.
    public var code: String {
        switch self {
        case .busy: return "busy"
        case .readOnly: return "read-only"
        case .maaendMutex: return "maaend-mutex"
        case .noSuchAVD: return "no-such-avd"
        case .emulatorBinaryMissing: return "emulator-binary-missing"
        case .alreadyRunning: return "already-running"
        case .notRunning: return "not-running"
        case .notReady: return "not-ready"
        case .alreadyInMode: return "already-in-mode"
        case .quickSwitchDisabled: return "quick-switch-disabled"
        case .idleRestartDisabled: return "idle-restart-disabled"
        case .notHeadless: return "not-headless"
        case .adbFailed: return "adb-failed"
        case .stopTimeout: return "stop-timeout"
        case .spawnFailed: return "spawn-failed"
        }
    }

    public var errorDescription: String? {
        switch self {
        case .spawnFailed(let detail):
            return detail.isEmpty ? "spawn-failed" : "spawn-failed: \(detail)"
        default:
            return code
        }
    }

    static func fromBlockReason(_ reason: String) -> EmulatorFleetError? {
        switch reason {
        case "read-only": return .readOnly
        case "maaend-mutex": return .maaendMutex
        default: return nil
        }
    }
}

// MARK: - Fleet snapshot

public struct AvdStatus: Sendable, Equatable, Codable, Identifiable {
    public let name: String
    public let running: Bool
    /// Observed display mode (`nil` = stopped or not determinable from ps).
    public let mode: EmulatorRunMode?
    /// Console port observed on the qemu command line (`-port N`).
    public let port: UInt16?
    /// Fixed fleet port convention for this AVD, if any.
    public let pinnedPort: UInt16?
    /// qemu process id when observed in the ps scan.
    public let pid: Int32?
    /// adb serial (probed map first, else derived from the observed port).
    public let serial: String?
    /// Block code for a manual start: `read-only` | `maaend-mutex`.
    public let blockedReason: String?
    /// Process ownership when running (`managed` = spawned by this Alas profile;
    /// `external` = started outside Alas; `nil` = stopped).
    public let ownership: EmulatorOwnership?

    public var id: String { name }
    public var headless: Bool? { mode.map { $0 == .headless } }
    public var effectivePort: UInt16? { port ?? pinnedPort }

    public init(
        name: String,
        running: Bool,
        mode: EmulatorRunMode?,
        port: UInt16?,
        pinnedPort: UInt16?,
        pid: Int32?,
        serial: String?,
        blockedReason: String?,
        ownership: EmulatorOwnership? = nil
    ) {
        self.name = name
        self.running = running
        self.mode = mode
        self.port = port
        self.pinnedPort = pinnedPort
        self.pid = pid
        self.serial = serial
        self.blockedReason = blockedReason
        self.ownership = ownership
    }
}

public struct FleetSnapshot: Sendable, Equatable, Codable {
    public let tier: ControlTier
    public let maaendPresent: Bool
    public let defaultHeadless: Bool
    public let quickSwitch: Bool
    public let avds: [AvdStatus]

    public init(
        tier: ControlTier,
        maaendPresent: Bool,
        defaultHeadless: Bool,
        quickSwitch: Bool,
        avds: [AvdStatus]
    ) {
        self.tier = tier
        self.maaendPresent = maaendPresent
        self.defaultHeadless = defaultHeadless
        self.quickSwitch = quickSwitch
        self.avds = avds
    }
}

// MARK: - Pure decision core

public enum StartBlockReason {
    public static let readOnly = "read-only"
    public static let maaendMutex = "maaend-mutex"
}

/// AVDs that may run while MaaEnd is present (Endfield survives the vid probe).
public let maaEndExemptAVDs: [String] = ["Endfield"]

/// Fleet port convention (console ports; adb follows at port+1).
public func pinnedPort(for name: String) -> UInt16? {
    switch name {
    case "Azurelane": return 5554
    case "Arknight": return 5556
    case "Endfield": return 5558
    default: return nil
    }
}

/// Why a manual start of `name` is refused; `nil` = allowed. Pure. Single
/// source of truth for manual starts, switchMode and the self-heal poller.
public func startBlockReason(
    tier: ControlTier,
    name: String,
    maaendPresent: Bool
) -> String? {
    switch tier {
    case .readonly:
        return StartBlockReason.readOnly
    case .manual, .selfheal:
        if maaendPresent && !maaEndExemptAVDs.contains(name) {
            return StartBlockReason.maaendMutex
        }
        return nil
    }
}

/// Self-heal revive decision for a running→dead transition. Pure.
public enum ReviveDecision: Sendable, Equatable {
    /// Tier + mutex + uptime all satisfied.
    case revive
    /// Not our call this cycle (tier below selfheal / MaaEnd present).
    case skip
    /// Death inside the crash-loop window — halt auto-revive until manual start.
    case halt
}

public func reviveDecision(
    tier: ControlTier,
    maaendPresent: Bool,
    uptimeBeforeDeath: TimeInterval,
    minUptime: TimeInterval = EmulatorFleetPolicy.default.minUptime
) -> ReviveDecision {
    if tier != .selfheal { return .skip }
    if maaendPresent { return .skip }
    if uptimeBeforeDeath < minUptime { return .halt }
    return .revive
}

// MARK: - Launch args / environment

/// Build emulator CLI arguments for `name` in windowed or headless mode. Pure.
/// Headless adds `-no-window -feature GuestAngle`; windowed has neither.
public func buildLaunchArgs(name: String, headless: Bool) -> [String] {
    var args: [String] = [
        "-avd", name,
        "-netdelay", "none",
        "-netspeed", "full",
        "-no-snapstorage",
    ]
    if headless {
        args.append(contentsOf: ["-no-window", "-feature", "GuestAngle"])
    }
    if let port = pinnedPort(for: name) {
        args.append(contentsOf: ["-port", String(port)])
    }
    return args
}

/// MoltenVK ICD pinning (37.3.10 defaults host Vulkan to KosmicKrisp on
/// macOS 26+, corrupting texture uploads on M5).
///
/// `ANDROID_EMU_VK_SELECT_ICD=moltenvk` is the exact env var the 37.3.10
/// selection path reads (`src/emulators.rs` 45d002c — legacy
/// `ANDROID_EMU_VK_ICD` is ignored). When the bundled MoltenVK ICD manifest
/// exists we also pin the standard loader override `VK_ICD_FILENAMES` to it.
public enum EmulatorLaunch {
    public static let moltenVKSelectionKey = "ANDROID_EMU_VK_SELECT_ICD"
    public static let moltenVKSelectionValue = "moltenvk"
    public static let icdFilenamesKey = "VK_ICD_FILENAMES"
    public static let moltenVKICDRelativePath = "emulator/lib64/vulkan/MoltenVK_icd.json"

    public static func environment(
        for environment: EmulatorEnvironment,
        fileExists: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }
    ) -> [String: String] {
        var env: [String: String] = [
            moltenVKSelectionKey: moltenVKSelectionValue,
        ]
        let icd = environment.moltenVKICDURL
        if fileExists(icd) {
            env[icdFilenamesKey] = icd.path
        }
        return env
    }

    public static func arguments(name: String, headless: Bool) -> [String] {
        buildLaunchArgs(name: name, headless: headless)
    }
}

// MARK: - Parsing / detection (pure)

/// MaaEnd presence predicate for a `ps axww -o command=` command line:
/// path-prefix match on the app bundle.
public func isMaaEndLine(_ line: String) -> Bool {
    line.hasPrefix("/Applications/MaaEnd.app/")
}

/// Split an optional leading numeric PID from a `ps -o pid=,command=` line.
public func splitPIDAndCommand(_ line: String) -> (pid: Int32?, command: String) {
    let trimmed = line.trimmingCharacters(in: .whitespaces)
    guard !trimmed.isEmpty else { return (nil, "") }
    let parts = trimmed.split(maxSplits: 1, whereSeparator: { $0 == " " || $0 == "\t" })
    if parts.count == 2, let pid = Int32(parts[0]) {
        return (pid, String(parts[1]))
    }
    return (nil, trimmed)
}

/// Parse one `ps axww -o command=` line into (AVD name, qemu metadata). Pure.
/// Only argv[0] (the first token — the emulator binary's absolute path) may
/// identify a qemu process, so probe/grep lines never false-positive.
public func parseQemuLine(_ line: String) -> QemuLineMatch? {
    let tokens = line.split(whereSeparator: \.isWhitespace).map(String.init)
    guard let first = tokens.first, first.contains("qemu-system") else { return nil }
    var name: String?
    var port: UInt16?
    var headless = first.contains("-headless")
    var i = 0
    while i < tokens.count {
        switch tokens[i] {
        case "-avd":
            if i + 1 < tokens.count { name = tokens[i + 1] }
            i += 2
        case "-port":
            if i + 1 < tokens.count { port = UInt16(tokens[i + 1]) }
            i += 2
        case "-no-window", "-no_window":
            headless = true
            i += 1
        default:
            i += 1
        }
    }
    guard let name else { return nil }
    return QemuLineMatch(
        avd: name,
        process: QemuProcessInfo(port: port, headless: headless, pid: nil)
    )
}

/// Parse a line from `ps axww -o pid=,command=` (or a bare command line from
/// `ps axww -o command=`) into an AVD match with optional pid.
public func parsePSLine(_ line: String) -> QemuLineMatch? {
    let (pid, command) = splitPIDAndCommand(line)
    guard let match = parseQemuLine(command) else { return nil }
    return QemuLineMatch(
        avd: match.avd,
        process: QemuProcessInfo(port: match.process.port, headless: match.process.headless, pid: pid)
    )
}

/// One shared `ps` pass → MaaEnd presence + running qemu map.
public func parseEmulatorProcessLines(_ lines: [String]) -> EmulatorProcessScan {
    var maaend = false
    var running: [String: QemuProcessInfo] = [:]
    for raw in lines {
        let (_, command) = splitPIDAndCommand(raw)
        if isMaaEndLine(command) {
            maaend = true
        }
        if let match = parsePSLine(raw) {
            running[match.avd] = match.process
        }
    }
    return EmulatorProcessScan(maaendPresent: maaend, running: running)
}

/// Parse `adb devices` output → emulator serials in `device` state. Pure.
/// Exact parity: only serials prefixed `emulator-` are considered.
public func parseAdbDevices(_ output: String) -> [String] {
    var result: [String] = []
    let lines = output.split(whereSeparator: \.isNewline).map(String.init)
    guard let start = lines.firstIndex(where: { $0.contains("List of devices") }) else {
        return []
    }
    for line in lines[(start + 1)...] {
        let tokens = line.split(whereSeparator: \.isWhitespace).map(String.init)
        guard tokens.count >= 2 else { continue }
        let serial = tokens[0]
        let state = tokens[1]
        if state == "device" && serial.hasPrefix("emulator-") {
            result.append(serial)
        }
    }
    return result
}

/// Parse `adb -s <serial> emu avd name` output → AVD name. Pure.
/// Live format: first line name, second line `OK`; failures start `KO:`.
public func parseEmuAvdName(_ output: String) -> String? {
    for rawLine in output.split(whereSeparator: \.isNewline) {
        let line = rawLine.trimmingCharacters(in: .whitespaces)
        if line.isEmpty || line == "OK" || line.hasPrefix("KO:") { continue }
        var name = line
        if name.hasPrefix("avd name:") {
            name.removeFirst("avd name:".count)
        }
        name = name.trimmingCharacters(in: .whitespaces)
        if !name.isEmpty { return name }
    }
    return nil
}

/// Classify an EXECUTED shell probe: no output (timeout/failure) or output
/// without an `ok` line is a failed probe.
public func classifyShellProbe(_ output: String?) -> Bool {
    guard let output else { return false }
    return output.split(whereSeparator: \.isNewline).contains { raw in
        raw.trimmingCharacters(in: .whitespaces) == "ok"
    }
}

/// Stuck state machine (pure): two consecutive failed shell probes fire
/// exactly once; any success resets and re-arms. `nil` = not probed this
/// cycle — state kept as-is.
public func stuckDecision(
    probeOK: Bool?,
    failStreak: inout UInt8,
    fired: inout Bool
) -> Bool {
    switch probeOK {
    case .some(true):
        failStreak = 0
        fired = false
    case .some(false):
        failStreak = failStreak == UInt8.max ? UInt8.max : failStreak + 1
    case .none:
        break
    }
    if !fired && failStreak >= 2 {
        fired = true
        return true
    }
    return false
}
