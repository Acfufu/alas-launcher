import Foundation
import CryptoKit

// MARK: - Sync state

/// Persistent state of the upstream sync pipeline (`state/sync_state.json`).
///
/// `lock_hash` is owned by `UvManager`; the sync engine preserves it across
/// updates.
public struct SyncState: Codable, Sendable, Equatable {
    public var lastGoodSHA: String?
    public var patchBundleHash: String?
    public var lockHash: String?

    public init(lastGoodSHA: String? = nil, patchBundleHash: String? = nil, lockHash: String? = nil) {
        self.lastGoodSHA = lastGoodSHA
        self.patchBundleHash = patchBundleHash
        self.lockHash = lockHash
    }

    private enum CodingKeys: String, CodingKey {
        case lastGoodSHA = "last_good_sha"
        case patchBundleHash = "patch_bundle_hash"
        case lockHash = "lock_hash"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.lastGoodSHA = try? container.decodeIfPresent(String.self, forKey: .lastGoodSHA)
        self.patchBundleHash = try? container.decodeIfPresent(String.self, forKey: .patchBundleHash)
        self.lockHash = try? container.decodeIfPresent(String.self, forKey: .lockHash)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(lastGoodSHA, forKey: .lastGoodSHA)
        try container.encodeIfPresent(patchBundleHash, forKey: .patchBundleHash)
        try container.encodeIfPresent(lockHash, forKey: .lockHash)
    }
}

/// Atomic store for `state/sync_state.json`. Missing/corrupt files decode to
/// an empty state so the engine can recover.
public struct SyncStateStore: Sendable {
    public let fileURL: URL

    public init(paths: AppPaths) {
        self.fileURL = paths.syncStateFile
    }

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    public func load() -> SyncState {
        guard FileManager.default.fileExists(atPath: fileURL.path),
              let data = try? Data(contentsOf: fileURL),
              let state = try? JSONDecoder().decode(SyncState.self, from: data) else {
            return SyncState()
        }
        return state
    }

    public func save(_ state: SyncState) throws {
        do {
            try AtomicFile.writeJSON(state, to: fileURL)
        } catch {
            throw UpstreamSyncError.stateIO("write \(fileURL.path): \(error)")
        }
    }

    /// Load-modify-save helper preserving concurrent fields.
    @discardableResult
    public func update(_ mutate: (inout SyncState) -> Void) throws -> SyncState {
        var state = load()
        mutate(&state)
        try save(state)
        return state
    }
}

// MARK: - Patch manifest / bundle

public struct PatchManifestEntry: Codable, Sendable, Equatable {
    public let id: String?
    public let file: String
    public let summary: String?
    public let upstreamStatus: String?
    public let assetsOverlay: [String]?

    private enum CodingKeys: String, CodingKey {
        case id
        case file
        case summary
        case upstreamStatus = "upstream_status"
        case assetsOverlay = "assets_overlay"
    }

    public init(
        id: String? = nil,
        file: String,
        summary: String? = nil,
        upstreamStatus: String? = nil,
        assetsOverlay: [String]? = nil
    ) {
        self.id = id
        self.file = file
        self.summary = summary
        self.upstreamStatus = upstreamStatus
        self.assetsOverlay = assetsOverlay
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try? container.decodeIfPresent(String.self, forKey: .id)
        self.file = try container.decode(String.self, forKey: .file)
        self.summary = try? container.decodeIfPresent(String.self, forKey: .summary)
        self.upstreamStatus = try? container.decodeIfPresent(String.self, forKey: .upstreamStatus)
        self.assetsOverlay = try? container.decodeIfPresent([String].self, forKey: .assetsOverlay)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(id, forKey: .id)
        try container.encode(file, forKey: .file)
        try container.encodeIfPresent(summary, forKey: .summary)
        try container.encodeIfPresent(upstreamStatus, forKey: .upstreamStatus)
        try container.encodeIfPresent(assetsOverlay, forKey: .assetsOverlay)
    }
}

public struct PatchManifest: Codable, Sendable, Equatable {
    public let formatVersion: Int?
    public let upstreamRepo: String?
    public let upstreamRef: String?
    public let patches: [PatchManifestEntry]

    private enum CodingKeys: String, CodingKey {
        case formatVersion = "format_version"
        case upstreamRepo = "upstream_repo"
        case upstreamRef = "upstream_ref"
        case patches
    }

    public init(
        formatVersion: Int? = 1,
        upstreamRepo: String? = nil,
        upstreamRef: String? = nil,
        patches: [PatchManifestEntry]
    ) {
        self.formatVersion = formatVersion
        self.upstreamRepo = upstreamRepo
        self.upstreamRef = upstreamRef
        self.patches = patches
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.formatVersion = try? container.decodeIfPresent(Int.self, forKey: .formatVersion)
        self.upstreamRepo = try? container.decodeIfPresent(String.self, forKey: .upstreamRepo)
        self.upstreamRef = try? container.decodeIfPresent(String.self, forKey: .upstreamRef)
        self.patches = try container.decode([PatchManifestEntry].self, forKey: .patches)
    }
}

/// A patch bundle directory (`manifest.json` + `.patch` files + `assets_overlay/`)
/// with its deterministic content hash.
public struct PatchBundle: Sendable, Equatable {
    public let root: URL
    public let manifest: PatchManifest
    public let patchFiles: [URL]
    /// SHA-256 over manifest bytes + ordered patch contents + sorted overlay files.
    public let hash: String
}

public enum PatchBundleLoader {
    public static let manifestFileName = "manifest.json"
    public static let overlayDirectoryName = "assets_overlay"

    public static func load(from root: URL) throws -> PatchBundle {
        let fileManager = FileManager.default
        // Developer resources may link `patches/` into the working tree; resolve
        // symlinks so overlay enumeration, hashing and bundle snapshots see real paths.
        let root = root.resolvingSymlinksInPath()
        let manifestURL = root.appendingPathComponent(manifestFileName)
        guard fileManager.fileExists(atPath: manifestURL.path) else {
            throw UpstreamSyncError.patchBundleInvalid("manifest.json not found at \(manifestURL.path)")
        }
        let manifestData: Data
        do {
            manifestData = try Data(contentsOf: manifestURL)
        } catch {
            throw UpstreamSyncError.patchBundleInvalid("cannot read manifest.json: \(error)")
        }
        let manifest: PatchManifest
        do {
            manifest = try JSONDecoder().decode(PatchManifest.self, from: manifestData)
        } catch {
            throw UpstreamSyncError.patchBundleInvalid("cannot decode manifest.json: \(error)")
        }
        guard !manifest.patches.isEmpty else {
            throw UpstreamSyncError.patchBundleInvalid("manifest.json lists no patches")
        }

        var patchFiles: [URL] = []
        for entry in manifest.patches {
            guard isSafeRelativePath(entry.file) else {
                throw UpstreamSyncError.patchBundleInvalid("unsafe patch file path: \(entry.file)")
            }
            let patchURL = root.appendingPathComponent(entry.file)
            guard fileManager.fileExists(atPath: patchURL.path) else {
                throw UpstreamSyncError.patchBundleInvalid("patch file missing: \(entry.file)")
            }
            patchFiles.append(patchURL)
        }

        // Deterministic hash: manifest bytes + ordered patch files + sorted overlay tree.
        var hasher = BundleHasher()
        hasher.feed(tag: "manifest", data: manifestData)
        for (index, entry) in manifest.patches.enumerated() {
            let data: Data
            do {
                data = try Data(contentsOf: patchFiles[index])
            } catch {
                throw UpstreamSyncError.patchBundleInvalid("cannot read patch \(entry.file): \(error)")
            }
            hasher.feed(tag: "patch:\(entry.file)", data: data)
        }
        let overlayRoot = root.appendingPathComponent(overlayDirectoryName)
        if let overlayFiles = try? listRegularFiles(under: overlayRoot) {
            for relative in overlayFiles {
                let data = (try? Data(contentsOf: overlayRoot.appendingPathComponent(relative))) ?? Data()
                hasher.feed(tag: "overlay:\(relative)", data: data)
            }
        }
        let hash = hasher.finalizeHex()

        return PatchBundle(root: root, manifest: manifest, patchFiles: patchFiles, hash: hash)
    }

    /// Recursively list regular files under `directory` as sorted relative POSIX paths.
    static func listRegularFiles(under directory: URL) throws -> [String] {
        let directory = directory.resolvingSymlinksInPath()
        let fileManager = FileManager.default
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: directory.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            return []
        }
        guard let enumerator = fileManager.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        let baseComponents = directory.standardizedFileURL.pathComponents
        var results: [String] = []
        for case let fileURL as URL in enumerator {
            let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values?.isRegularFile == true else { continue }
            let components = fileURL.standardizedFileURL.pathComponents
            guard components.starts(with: baseComponents) else { continue }
            let relative = components.dropFirst(baseComponents.count).joined(separator: "/")
            if !relative.isEmpty { results.append(relative) }
        }
        return results.sorted()
    }

    static func isSafeRelativePath(_ path: String) -> Bool {
        if path.isEmpty || path.hasPrefix("/") { return false }
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        if components.isEmpty { return false }
        for component in components {
            if component.isEmpty || component == "." || component == ".." { return false }
        }
        return !path.contains("\0")
    }

    struct BundleHasher {
        private var hasher = SHA256()

        mutating func feed(tag: String, data: Data) {
            hasher.update(data: Data(tag.utf8))
            hasher.update(data: Data([0]))
            var length = UInt64(data.count).bigEndian
            withUnsafeBytes(of: &length) { buffer in
                hasher.update(data: Data(buffer))
            }
            hasher.update(data: data)
        }

        mutating func finalizeHex() -> String {
            hasher.finalize().map { String(format: "%02x", $0) }.joined()
        }
    }
}

// MARK: - Progress / results / errors

public enum SyncPhase: Sendable, Equatable {
    case idle
    case checking
    case fetching
    case resolvingCandidate
    case resetting(sha: String)
    case applyingPatch(file: String, index: Int, total: Int)
    case copyingOverlay(count: Int)
    case runningSmoke
    case committing(sha: String)
    case rollingBack(sha: String)
    case finished(SyncResult)
}

public struct SyncProgress: Sendable, Equatable {
    public let phase: SyncPhase
    public let message: String
    public let timestamp: Date

    public init(phase: SyncPhase, message: String, timestamp: Date = Date()) {
        self.phase = phase
        self.message = message
        self.timestamp = timestamp
    }
}

public enum RollbackOutcome: Sendable, Equatable {
    /// Nothing had to be rolled back (up-to-date or fetch failure before touching the tree).
    case notNeeded
    /// Tree reset to `sha` and the last-good patch bundle re-applied.
    case restored(sha: String, patchesApplied: [String], bundleSource: String)
    /// Tree reset to `sha`, but no last-good patch bundle was available to re-apply.
    case restoredTreeOnly(sha: String, note: String)
    /// Rollback itself failed.
    case failed(sha: String?, message: String)
}

public enum UpstreamSyncError: Error, Equatable, Sendable, LocalizedError {
    case alreadyInProgress
    case patchBundleInvalid(String)
    case gitFailure(operation: String, exitCode: Int32, diagnostics: String)
    case gitTimeout(operation: String, seconds: TimeInterval, diagnostics: String)
    case patchConflict(patch: String, diagnostics: String)
    case patchApplyFailed(patch: String, exitCode: Int32, diagnostics: String)
    case overlayFailed(String)
    case smokeFailed(output: String)
    case rollbackFailed(String)
    case stateIO(String)

    /// Patch file name associated with a failure, when applicable.
    public var patchName: String? {
        switch self {
        case .patchConflict(let patch, _), .patchApplyFailed(let patch, _, _):
            return patch
        default:
            return nil
        }
    }

    public var errorDescription: String? {
        switch self {
        case .alreadyInProgress:
            return "An upstream sync is already in progress"
        case .patchBundleInvalid(let message):
            return "Invalid patch bundle: \(message)"
        case .gitFailure(let operation, let exitCode, let diagnostics):
            return "git \(operation) failed (exit \(exitCode)): \(diagnostics)"
        case .gitTimeout(let operation, let seconds, let diagnostics):
            return "git \(operation) timed out after \(Int(seconds))s: \(diagnostics)"
        case .patchConflict(let patch, let diagnostics):
            return "Patch conflict in \(patch): \(diagnostics)"
        case .patchApplyFailed(let patch, let exitCode, let diagnostics):
            return "Patch \(patch) failed to apply (exit \(exitCode)): \(diagnostics)"
        case .overlayFailed(let message):
            return "Overlay copy failed: \(message)"
        case .smokeFailed(let output):
            return "Import smoke test failed: \(output)"
        case .rollbackFailed(let message):
            return "Rollback failed: \(message)"
        case .stateIO(let message):
            return "Sync state I/O error: \(message)"
        }
    }
}

public struct SyncResult: Sendable, Equatable {
    public enum Status: String, Sendable, Equatable {
        case upToDate
        case updated
        case failed
    }

    public let status: Status
    public let candidateSHA: String?
    public let lastGoodSHA: String?
    public let appliedPatches: [String]
    public let failedPatch: String?
    public let error: UpstreamSyncError?
    public let rollback: RollbackOutcome
    public let message: String

    public var succeeded: Bool { status != .failed }
}

// MARK: - Smoke runner

public protocol ImportSmokeRunning: Sendable {
    func runImportSmoke(upstreamDir: URL, runtimeDir: URL, pythonExecutable: URL) async -> CommandOutput
}

/// Default smoke command: `<venv>/bin/python -c "import alas, module.ocr.al_ocr"`.
///
/// Runs in the `runtime/` projection when it resolves `alas.py` (the exact
/// invocation proven by `scripts/phase0_gate.sh`), otherwise directly in the
/// upstream tree (`runtime/upstream` semantics) with `PYTHONPATH` pointing at
/// the working directory.
public struct DefaultImportSmokeRunner: ImportSmokeRunning {
    public let runner: any CommandRunning

    public init(runner: any CommandRunning = SystemCommandRunner()) {
        self.runner = runner
    }

    public func runImportSmoke(upstreamDir: URL, runtimeDir: URL, pythonExecutable: URL) async -> CommandOutput {
        let fileManager = FileManager.default
        let runtimeReady = fileManager.fileExists(atPath: runtimeDir.appendingPathComponent("alas.py").path)
        let workingDirectory = runtimeReady ? runtimeDir : upstreamDir
        let invocation = CommandInvocation(
            executable: pythonExecutable,
            arguments: ["-c", "import alas, module.ocr.al_ocr"],
            workingDirectory: workingDirectory,
            environment: [
                "PYTHONPATH": workingDirectory.path,
                "PYTHONDONTWRITEBYTECODE": "1",
            ],
            timeout: 120
        )
        do {
            return try await runner.run(invocation)
        } catch {
            return CommandOutput(exitCode: -1, stdout: "", stderr: "smoke runner error: \(error)")
        }
    }
}

// MARK: - Engine

/// Full §4.2 upstream sync state machine:
/// read state → ensure clone → `git fetch origin master` (30s timeout) →
/// skip when candidate == last_good && patch bundle hash unchanged →
/// `git reset --hard <candidate>` + `git clean -fdx` → apply patches in
/// manifest order with `git apply --3way --whitespace=nowarn` → copy overlay
/// assets → import smoke → snapshot bundle + atomic write state.
/// On ANY failure after touching the tree: roll back to `last_good_sha` and
/// re-apply the last-good patch set (drifting to the current bundle only when
/// its hash matches the recorded one).
public actor UpstreamSyncEngine {
    public static let defaultUpstreamURL = URL(string: "https://github.com/LmeSzinc/AzurLaneAutoScript.git")!
    public static let defaultUpstreamRef = "master"

    public struct Configuration: Sendable {
        public var paths: AppPaths
        public var patchesDir: URL
        public var upstreamURL: URL?
        public var upstreamRef: String?
        public var pythonExecutable: URL
        public var gitExecutable: URL
        public var fetchTimeout: TimeInterval
        public var gitTimeout: TimeInterval
        public var smokeTimeout: TimeInterval
        public var runner: any CommandRunning
        public var smokeRunner: any ImportSmokeRunning

        public init(
            paths: AppPaths,
            patchesDir: URL,
            upstreamURL: URL? = nil,
            upstreamRef: String? = nil,
            pythonExecutable: URL? = nil,
            gitExecutable: URL = URL(fileURLWithPath: "/usr/bin/git"),
            fetchTimeout: TimeInterval = 30,
            gitTimeout: TimeInterval = 120,
            smokeTimeout: TimeInterval = 120,
            runner: any CommandRunning = SystemCommandRunner(),
            smokeRunner: (any ImportSmokeRunning)? = nil
        ) {
            self.paths = paths
            self.patchesDir = patchesDir
            self.upstreamURL = upstreamURL
            self.upstreamRef = upstreamRef
            self.pythonExecutable = pythonExecutable
                ?? paths.venvDir.appendingPathComponent("bin/python")
            self.gitExecutable = gitExecutable
            self.fetchTimeout = fetchTimeout
            self.gitTimeout = gitTimeout
            self.smokeTimeout = smokeTimeout
            self.runner = runner
            self.smokeRunner = smokeRunner ?? DefaultImportSmokeRunner(runner: runner)
        }
    }

    public let configuration: Configuration
    public let stateStore: SyncStateStore

    private var isSyncing = false
    private var lastProgress: SyncProgress
    private var subscribers: [UUID: AsyncStream<SyncProgress>.Continuation] = [:]

    public init(configuration: Configuration) {
        self.configuration = configuration
        self.stateStore = SyncStateStore(paths: configuration.paths)
        self.lastProgress = SyncProgress(phase: .idle, message: "Idle")
    }

    public init(
        paths: AppPaths,
        patchesDir: URL,
        upstreamURL: URL? = nil,
        upstreamRef: String? = nil,
        runner: any CommandRunning = SystemCommandRunner(),
        smokeRunner: (any ImportSmokeRunning)? = nil
    ) {
        self.init(configuration: Configuration(
            paths: paths,
            patchesDir: patchesDir,
            upstreamURL: upstreamURL,
            upstreamRef: upstreamRef,
            runner: runner,
            smokeRunner: smokeRunner
        ))
    }

    // MARK: Progress stream

    /// Async stream of sync progress updates for `UpdatesView`.
    public func progressUpdates() -> AsyncStream<SyncProgress> {
        let id = UUID()
        let current = lastProgress
        return AsyncStream { continuation in
            subscribers[id] = continuation
            continuation.yield(current)
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeSubscriber(id) }
            }
        }
    }

    public func currentProgress() -> SyncProgress {
        lastProgress
    }

    public func loadState() -> SyncState {
        stateStore.load()
    }

    private func removeSubscriber(_ id: UUID) {
        subscribers.removeValue(forKey: id)
    }

    private func emit(_ phase: SyncPhase, _ message: String) {
        let progress = SyncProgress(phase: phase, message: message)
        lastProgress = progress
        for continuation in subscribers.values {
            continuation.yield(progress)
        }
    }

    // MARK: Sync

    /// Run one full sync pass. Never throws: all failures are returned as a
    /// typed `SyncResult` carrying the error, failing patch name and rollback
    /// outcome.
    public func sync() async -> SyncResult {
        if isSyncing {
            return SyncResult(
                status: .failed,
                candidateSHA: nil,
                lastGoodSHA: stateStore.load().lastGoodSHA,
                appliedPatches: [],
                failedPatch: nil,
                error: .alreadyInProgress,
                rollback: .notNeeded,
                message: UpstreamSyncError.alreadyInProgress.localizedDescription
            )
        }
        isSyncing = true
        defer { isSyncing = false }

        let paths = configuration.paths
        let previousState = stateStore.load()

        // 1. Load / validate patch bundle.
        emit(.checking, "Loading patch bundle")
        let bundle: PatchBundle
        do {
            bundle = try PatchBundleLoader.load(from: configuration.patchesDir)
        } catch let error as UpstreamSyncError {
            return finishFailure(error: error, candidateSHA: nil, state: previousState, rollback: .notNeeded)
        } catch {
            return finishFailure(
                error: .patchBundleInvalid("\(error)"),
                candidateSHA: nil,
                state: previousState,
                rollback: .notNeeded
            )
        }

        let upstreamURL = configuration.upstreamURL
            ?? bundle.manifest.upstreamRepo.flatMap(URL.init(string:))
            ?? Self.defaultUpstreamURL
        let ref = configuration.upstreamRef ?? bundle.manifest.upstreamRef ?? Self.defaultUpstreamRef

        // 2. Ensure repo exists and origin points at the upstream URL.
        do {
            try FileManager.default.createDirectory(at: paths.upstreamDir, withIntermediateDirectories: true)
            if !FileManager.default.fileExists(atPath: paths.upstreamDir.appendingPathComponent(".git").path) {
                emit(.checking, "Initializing upstream repository")
                let initOutput = try await git(["init", "-q"], timeout: configuration.gitTimeout)
                guard initOutput.succeeded else {
                    throw UpstreamSyncError.gitFailure(
                        operation: "init",
                        exitCode: initOutput.exitCode,
                        diagnostics: initOutput.combined()
                    )
                }
            }
            let remoteURL = upstreamURL.absoluteString
            let currentRemote = try await git(["remote", "get-url", "origin"], timeout: configuration.gitTimeout)
            if currentRemote.succeeded {
                let existing = currentRemote.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
                if existing != remoteURL {
                    let setOutput = try await git(["remote", "set-url", "origin", remoteURL], timeout: configuration.gitTimeout)
                    guard setOutput.succeeded else {
                        throw UpstreamSyncError.gitFailure(
                            operation: "remote set-url",
                            exitCode: setOutput.exitCode,
                            diagnostics: setOutput.combined()
                        )
                    }
                }
            } else {
                let addOutput = try await git(["remote", "add", "origin", remoteURL], timeout: configuration.gitTimeout)
                guard addOutput.succeeded else {
                    throw UpstreamSyncError.gitFailure(
                        operation: "remote add",
                        exitCode: addOutput.exitCode,
                        diagnostics: addOutput.combined()
                    )
                }
            }
        } catch {
            let typed = Self.typedGitError(error, operation: "remote")
            return finishFailure(error: typed, candidateSHA: nil, state: previousState, rollback: .notNeeded)
        }

        // 3. Fetch origin <ref> with the 30s budget.
        emit(.fetching, "Fetching \(ref) from upstream")
        do {
            let fetchOutput = try await git(
                ["fetch", "--prune", "--no-tags", "origin", ref],
                timeout: configuration.fetchTimeout,
                extraEnvironment: ["GIT_TERMINAL_PROMPT": "0"]
            )
            guard fetchOutput.succeeded else {
                throw UpstreamSyncError.gitFailure(
                    operation: "fetch",
                    exitCode: fetchOutput.exitCode,
                    diagnostics: fetchOutput.combined()
                )
            }
        } catch {
            let typed = Self.typedGitError(error, operation: "fetch")
            return finishFailure(error: typed, candidateSHA: nil, state: previousState, rollback: .notNeeded)
        }

        // 4. Resolve candidate SHA.
        emit(.resolvingCandidate, "Resolving origin/\(ref)")
        let candidate: String
        do {
            let revOutput = try await git(["rev-parse", "--verify", "origin/\(ref)^{commit}"], timeout: configuration.gitTimeout)
            guard revOutput.succeeded else {
                throw UpstreamSyncError.gitFailure(
                    operation: "rev-parse",
                    exitCode: revOutput.exitCode,
                    diagnostics: revOutput.combined()
                )
            }
            let sha = revOutput.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            guard sha.count == 40, sha.allSatisfy({ $0.isHexDigit }) else {
                throw UpstreamSyncError.gitFailure(
                    operation: "rev-parse",
                    exitCode: revOutput.exitCode,
                    diagnostics: "unexpected commit sha: \(sha)"
                )
            }
            candidate = sha
        } catch {
            let typed = Self.typedGitError(error, operation: "rev-parse")
            return finishFailure(error: typed, candidateSHA: nil, state: previousState, rollback: .notNeeded)
        }

        // 5. Skip when candidate and patch bundle are unchanged AND the worktree
        //    HEAD already matches the candidate.
        if let lastGood = previousState.lastGoodSHA,
           lastGood == candidate,
           previousState.patchBundleHash == bundle.hash {
            let headOutput = try? await git(["rev-parse", "HEAD"], timeout: configuration.gitTimeout)
            let head = headOutput?.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            if head == candidate {
                let result = SyncResult(
                    status: .upToDate,
                    candidateSHA: candidate,
                    lastGoodSHA: lastGood,
                    appliedPatches: [],
                    failedPatch: nil,
                    error: nil,
                    rollback: .notNeeded,
                    message: "Upstream already at \(candidate.prefix(12)) with current patches"
                )
                emit(.finished(result), result.message)
                return result
            }
        }

        // 6. Reset + clean + apply patches + overlay + smoke.
        do {
            try await applyCandidate(candidate: candidate, bundle: bundle)
        } catch {
            let typed = (error as? UpstreamSyncError) ?? Self.typedGitError(error, operation: "apply")
            emit(.rollingBack(sha: previousState.lastGoodSHA ?? "none"), "Rolling back after failure: \(typed.localizedDescription)")
            let rollback = await rollback(previousState: previousState, currentBundle: bundle, candidate: candidate)
            return finishFailure(error: typed, candidateSHA: candidate, state: previousState, rollback: rollback)
        }

        // 7. Snapshot the successful patch bundle + atomically commit state.
        emit(.committing(sha: candidate), "Recording last_good_sha \(candidate.prefix(12))")
        do {
            try snapshotBundle(from: bundle.root, to: paths.lastGoodPatchBundleDir)
            var newState = previousState
            newState.lastGoodSHA = candidate
            newState.patchBundleHash = bundle.hash
            try stateStore.save(newState)
        } catch let error as UpstreamSyncError {
            let rollback = await rollback(previousState: previousState, currentBundle: bundle, candidate: candidate)
            return finishFailure(error: error, candidateSHA: candidate, state: previousState, rollback: rollback)
        } catch {
            let typed = UpstreamSyncError.stateIO("\(error)")
            let rollback = await rollback(previousState: previousState, currentBundle: bundle, candidate: candidate)
            return finishFailure(error: typed, candidateSHA: candidate, state: previousState, rollback: rollback)
        }

        let result = SyncResult(
            status: .updated,
            candidateSHA: candidate,
            lastGoodSHA: candidate,
            appliedPatches: bundle.manifest.patches.map(\.file),
            failedPatch: nil,
            error: nil,
            rollback: .notNeeded,
            message: "Updated upstream to \(candidate.prefix(12)) (\(bundle.manifest.patches.count) patches)"
        )
        emit(.finished(result), result.message)
        return result
    }

    // MARK: Apply

    private func applyCandidate(candidate: String, bundle: PatchBundle) async throws {
        emit(.resetting(sha: candidate), "Resetting upstream tree to \(candidate.prefix(12))")
        let resetOutput = try await git(["reset", "--hard", candidate], timeout: configuration.gitTimeout)
        guard resetOutput.succeeded else {
            throw UpstreamSyncError.gitFailure(operation: "reset", exitCode: resetOutput.exitCode, diagnostics: resetOutput.combined())
        }
        let cleanOutput = try await git(["clean", "-fdx"], timeout: configuration.gitTimeout)
        guard cleanOutput.succeeded else {
            throw UpstreamSyncError.gitFailure(operation: "clean", exitCode: cleanOutput.exitCode, diagnostics: cleanOutput.combined())
        }
        _ = try await applyPatches(bundle: bundle)
        try copyOverlayAssets(bundle: bundle)
        try await runSmoke()
    }

    private func applyPatches(bundle: PatchBundle) async throws -> [String] {
        var applied: [String] = []
        let total = bundle.manifest.patches.count
        for (index, entry) in bundle.manifest.patches.enumerated() {
            emit(.applyingPatch(file: entry.file, index: index + 1, total: total), "Applying \(entry.file) (\(index + 1)/\(total))")
            let patchURL = bundle.root.appendingPathComponent(entry.file)
            guard FileManager.default.fileExists(atPath: patchURL.path) else {
                throw UpstreamSyncError.patchBundleInvalid("patch file missing: \(entry.file)")
            }
            let output = try await git(
                ["apply", "--3way", "--whitespace=nowarn", patchURL.path],
                timeout: configuration.gitTimeout
            )
            guard output.succeeded else {
                let diagnostics = output.combined()
                if Self.looksLikeConflict(diagnostics) {
                    throw UpstreamSyncError.patchConflict(patch: entry.file, diagnostics: diagnostics)
                }
                throw UpstreamSyncError.patchApplyFailed(patch: entry.file, exitCode: output.exitCode, diagnostics: diagnostics)
            }
            applied.append(entry.file)
        }
        return applied
    }

    private func copyOverlayAssets(bundle: PatchBundle) throws {
        let overlayRoot = bundle.root.appendingPathComponent(PatchBundleLoader.overlayDirectoryName)
        let registered = bundle.manifest.patches.flatMap { $0.assetsOverlay ?? [] }
        emit(.copyingOverlay(count: registered.count), "Copying \(registered.count) overlay asset(s)")

        let overlayFiles = (try? PatchBundleLoader.listRegularFiles(under: overlayRoot)) ?? []
        let registeredSet = Set(registered)
        for relative in overlayFiles where !registeredSet.contains(relative) {
            throw UpstreamSyncError.overlayFailed("overlay asset is not registered in manifest.json: \(relative)")
        }

        let fileManager = FileManager.default
        for relative in registered {
            guard PatchBundleLoader.isSafeRelativePath(relative) else {
                throw UpstreamSyncError.overlayFailed("unsafe overlay path: \(relative)")
            }
            let source = overlayRoot.appendingPathComponent(relative)
            guard fileManager.fileExists(atPath: source.path) else {
                throw UpstreamSyncError.overlayFailed("missing overlay asset: \(relative)")
            }
            let destination = configuration.paths.upstreamDir.appendingPathComponent(relative)
            do {
                try fileManager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                if fileManager.fileExists(atPath: destination.path) {
                    try fileManager.removeItem(at: destination)
                }
                try fileManager.copyItem(at: source, to: destination)
            } catch {
                throw UpstreamSyncError.overlayFailed("copy \(relative): \(error)")
            }
        }
    }

    private func runSmoke() async throws {
        emit(.runningSmoke, "Running import smoke (import alas, module.ocr.al_ocr)")
        let output = await configuration.smokeRunner.runImportSmoke(
            upstreamDir: configuration.paths.upstreamDir,
            runtimeDir: configuration.paths.runtimeDir,
            pythonExecutable: configuration.pythonExecutable
        )
        guard output.succeeded else {
            throw UpstreamSyncError.smokeFailed(output: output.combined())
        }
    }

    // MARK: Rollback

    private func rollback(previousState: SyncState, currentBundle: PatchBundle, candidate: String) async -> RollbackOutcome {
        guard let lastGood = previousState.lastGoodSHA else {
            // No known-good baseline (first sync): leave a pristine, unpatched
            // candidate tree instead of a half-applied one.
            _ = try? await git(["reset", "--hard", candidate], timeout: configuration.gitTimeout)
            _ = try? await git(["clean", "-fdx"], timeout: configuration.gitTimeout)
            return .notNeeded
        }

        emit(.rollingBack(sha: lastGood), "Restoring last good upstream \(lastGood.prefix(12))")
        do {
            let resetOutput = try await git(["reset", "--hard", lastGood], timeout: configuration.gitTimeout)
            guard resetOutput.succeeded else {
                return .failed(sha: lastGood, message: "git reset failed: \(resetOutput.combined())")
            }
            let cleanOutput = try await git(["clean", "-fdx"], timeout: configuration.gitTimeout)
            guard cleanOutput.succeeded else {
                return .failed(sha: lastGood, message: "git clean failed: \(cleanOutput.combined())")
            }
        } catch {
            return .failed(sha: lastGood, message: "\(error)")
        }

        // Choose the last-good patch set: snapshot first, else current bundle
        // when its hash equals the recorded one.
        let snapshotDir = configuration.paths.lastGoodPatchBundleDir
        var restoreBundle: PatchBundle?
        var bundleSource = ""
        if FileManager.default.fileExists(atPath: snapshotDir.appendingPathComponent(PatchBundleLoader.manifestFileName).path),
           let snapshot = try? PatchBundleLoader.load(from: snapshotDir) {
            restoreBundle = snapshot
            bundleSource = "snapshot"
        }
        if restoreBundle == nil, previousState.patchBundleHash == currentBundle.hash {
            restoreBundle = currentBundle
            bundleSource = "current"
        }
        guard let bundle = restoreBundle else {
            return .restoredTreeOnly(
                sha: lastGood,
                note: "no last-good patch bundle available (expected hash \(previousState.patchBundleHash ?? "nil"))"
            )
        }

        do {
            let applied = try await applyPatches(bundle: bundle)
            try copyOverlayAssets(bundle: bundle)
            return .restored(sha: lastGood, patchesApplied: applied, bundleSource: bundleSource)
        } catch {
            let message = (error as? UpstreamSyncError)?.localizedDescription ?? "\(error)"
            return .failed(sha: lastGood, message: "re-applying last-good patches failed: \(message)")
        }
    }

    // MARK: Helpers

    private func finishFailure(
        error: UpstreamSyncError,
        candidateSHA: String?,
        state: SyncState,
        rollback: RollbackOutcome
    ) -> SyncResult {
        let result = SyncResult(
            status: .failed,
            candidateSHA: candidateSHA,
            lastGoodSHA: state.lastGoodSHA,
            appliedPatches: [],
            failedPatch: error.patchName,
            error: error,
            rollback: rollback,
            message: error.localizedDescription
        )
        emit(.finished(result), result.message)
        return result
    }

    private func git(
        _ arguments: [String],
        timeout: TimeInterval,
        extraEnvironment: [String: String] = [:]
    ) async throws -> CommandOutput {
        var environment: [String: String] = [
            "GIT_TERMINAL_PROMPT": "0",
            "GIT_ASKPASS": "/usr/bin/true",
            "LC_ALL": "C",
        ]
        for (key, value) in extraEnvironment { environment[key] = value }
        let invocation = CommandInvocation(
            executable: configuration.gitExecutable,
            arguments: ["-C", configuration.paths.upstreamDir.path] + arguments,
            workingDirectory: configuration.paths.upstreamDir,
            environment: environment,
            timeout: timeout
        )
        return try await configuration.runner.run(invocation)
    }

    private static func looksLikeConflict(_ diagnostics: String) -> Bool {
        let lower = diagnostics.lowercased()
        let markers = [
            "conflict",
            "patch failed",
            "with conflicts",
            "merge conflict",
            "does not apply",
            "error: patch failed",
        ]
        return markers.contains { lower.contains($0) }
    }

    private static func typedGitError(_ error: Error, operation: String) -> UpstreamSyncError {
        if let typed = error as? UpstreamSyncError { return typed }
        if let runnerError = error as? CommandRunnerError {
            switch runnerError {
            case .timedOut(let seconds, let output):
                return .gitTimeout(operation: operation, seconds: seconds, diagnostics: output)
            case .launchFailed(let message):
                return .gitFailure(operation: operation, exitCode: -1, diagnostics: message)
            case .cancelled:
                return .gitFailure(operation: operation, exitCode: -1, diagnostics: "cancelled")
            }
        }
        return .gitFailure(operation: operation, exitCode: -1, diagnostics: "\(error)")
    }

    /// Copy a patch bundle directory to the persistent snapshot location.
    /// Written to a sibling temp dir and moved into place.
    private func snapshotBundle(from source: URL, to destination: URL) throws {
        let fileManager = FileManager.default
        let source = source.resolvingSymlinksInPath()
        let parent = destination.deletingLastPathComponent()
        do {
            try fileManager.createDirectory(at: parent, withIntermediateDirectories: true)
            let temporary = parent.appendingPathComponent(".\(destination.lastPathComponent).tmp-\(UUID().uuidString)")
            try? fileManager.removeItem(at: temporary)
            try fileManager.copyItem(at: source, to: temporary)
            if fileManager.fileExists(atPath: destination.path) {
                try fileManager.removeItem(at: destination)
            }
            try fileManager.moveItem(at: temporary, to: destination)
        } catch {
            throw UpstreamSyncError.stateIO("snapshot patch bundle: \(error)")
        }
    }
}
