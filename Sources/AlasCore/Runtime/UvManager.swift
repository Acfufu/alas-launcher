import Foundation

/// Owns the Python virtual environment (`<dataRoot>/venv`) produced by
/// `uv sync --frozen` from the bundled `python-env/{pyproject.toml,uv.lock}`.
///
/// The lockfile SHA-256 is compared with `sync_state.lock_hash`; when they
/// match (and the venv interpreter exists) the sync is skipped.
public struct UvManager: Sendable {
    public struct Resolution: Sendable, Equatable {
        public let executable: URL
        public let source: String
    }

    public struct SyncOutcome: Sendable, Equatable {
        /// False when the lock hash matched and the venv was already current.
        public let ranSync: Bool
        public let lockHash: String
        public let output: String
        public let state: SyncState
    }

    public enum UvError: Error, Equatable, Sendable, LocalizedError {
        case uvNotFound(searched: [String])
        case overrideNotFound(String)
        case lockMissing(URL)
        case syncFailed(exitCode: Int32, output: String)
        case timedOut(output: String)
        case io(String)

        public var errorDescription: String? {
            switch self {
            case .uvNotFound(let searched):
                return "uv executable not found (searched: \(searched.joined(separator: ", ")))"
            case .overrideNotFound(let path):
                return "Configured uv path is not an executable file: \(path)"
            case .lockMissing(let url):
                return "Bundled python-env/uv.lock not found at \(url.path)"
            case .syncFailed(let exitCode, let output):
                return "uv sync --frozen failed (exit \(exitCode)): \(output)"
            case .timedOut(let output):
                return "uv sync --frozen timed out: \(output)"
            case .io(let message):
                return "UvManager I/O error: \(message)"
            }
        }
    }

    public let paths: AppPaths
    public let runner: any CommandRunning
    /// Optional environment override used for `PATH` discovery in tests.
    public let environment: [String: String]?
    public let timeout: TimeInterval
    /// System-wide candidates checked before `~/.local/bin/uv`; injectable so
    /// resolution-order tests are deterministic regardless of the host.
    public let fixedCandidates: [String]?

    public init(
        paths: AppPaths,
        runner: any CommandRunning = SystemCommandRunner(),
        environment: [String: String]? = nil,
        timeout: TimeInterval = 600,
        fixedCandidates: [String]? = nil
    ) {
        self.paths = paths
        self.runner = runner
        self.environment = environment
        self.timeout = timeout
        self.fixedCandidates = fixedCandidates
    }

    // MARK: uv resolution

    /// Resolve the `uv` binary:
    /// setting override → `/opt/homebrew/bin/uv` → `/usr/local/bin/uv` →
    /// `~/.local/bin/uv` → `PATH` lookup (`which uv`).
    public func resolveUv(overridePath: String? = nil) throws -> Resolution {
        let fileManager = FileManager.default

        if let overridePath {
            let trimmed = overridePath.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                let expanded = Self.expandTilde(trimmed, homeDirectory: paths.homeDirectory)
                if Self.isExecutableFile(expanded, fileManager: fileManager) {
                    return Resolution(executable: URL(fileURLWithPath: expanded), source: "settings.uvPath")
                }
                throw UvError.overrideNotFound(expanded)
            }
        }

        let fixedCandidates = (self.fixedCandidates ?? ["/opt/homebrew/bin/uv", "/usr/local/bin/uv"]) + [
            paths.homeDirectory.appendingPathComponent(".local/bin/uv").path,
        ]
        for candidate in fixedCandidates where Self.isExecutableFile(candidate, fileManager: fileManager) {
            return Resolution(executable: URL(fileURLWithPath: candidate), source: candidate)
        }

        let environment = self.environment ?? ProcessInfo.processInfo.environment
        if let pathValue = environment["PATH"] {
            for directory in pathValue.split(separator: ":") {
                let candidate = URL(fileURLWithPath: String(directory)).appendingPathComponent("uv").path
                if Self.isExecutableFile(candidate, fileManager: fileManager) {
                    return Resolution(executable: URL(fileURLWithPath: candidate), source: "PATH")
                }
            }
        }
        throw UvError.uvNotFound(searched: fixedCandidates + ["PATH"])
    }

    static func expandTilde(_ path: String, homeDirectory: URL) -> String {
        if path == "~" { return homeDirectory.path }
        if path.hasPrefix("~/") {
            return homeDirectory.appendingPathComponent(String(path.dropFirst(2))).path
        }
        return path
    }

    static func isExecutableFile(_ path: String, fileManager: FileManager) -> Bool {
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: path, isDirectory: &isDirectory), !isDirectory.boolValue else {
            return false
        }
        return fileManager.isExecutableFile(atPath: path)
    }

    // MARK: Lock hash

    public func lockFileURL() throws -> URL {
        guard let pythonEnvDir = paths.pythonEnvResourcesDir else {
            throw UvError.lockMissing(paths.dataRoot.appendingPathComponent("python-env/uv.lock"))
        }
        let lockURL = pythonEnvDir.appendingPathComponent("uv.lock")
        guard FileManager.default.fileExists(atPath: lockURL.path) else {
            throw UvError.lockMissing(lockURL)
        }
        return lockURL
    }

    public func computeLockHash() throws -> String {
        let lockURL = try lockFileURL()
        do {
            let data = try Data(contentsOf: lockURL)
            return Hashing.sha256Hex(data)
        } catch {
            throw UvError.io("read \(lockURL.path): \(error)")
        }
    }

    /// Ensure `<dataRoot>/venv` matches the bundled lockfile.
    ///
    /// Runs `<uv> sync --frozen --project <bundle python-env>` with
    /// `UV_PROJECT_ENVIRONMENT=<dataRoot>/venv` when the lock hash differs from
    /// `sync_state.lock_hash` (or the venv interpreter is missing), then records
    /// the hash atomically in `sync_state.json` without clobbering sync fields.
    public func ensureEnvironment(settings: AppSettings, stateStore: SyncStateStore) async throws -> SyncOutcome {
        let lockHash = try computeLockHash()
        let existingState = stateStore.load()
        let venvPython = paths.venvDir.appendingPathComponent("bin/python")
        if existingState.lockHash == lockHash, FileManager.default.fileExists(atPath: venvPython.path) {
            return SyncOutcome(ranSync: false, lockHash: lockHash, output: "", state: existingState)
        }

        let resolution = try resolveUv(overridePath: settings.uvPath)
        guard let pythonEnvDir = paths.pythonEnvResourcesDir else {
            throw UvError.lockMissing(paths.dataRoot.appendingPathComponent("python-env/uv.lock"))
        }
        let invocation = CommandInvocation(
            executable: resolution.executable,
            arguments: ["sync", "--frozen", "--project", pythonEnvDir.path],
            workingDirectory: paths.dataRoot,
            environment: [
                "UV_PROJECT_ENVIRONMENT": paths.venvDir.path,
                "UV_LINK_MODE": "copy",
            ],
            timeout: timeout
        )

        let output: CommandOutput
        do {
            output = try await runner.run(invocation)
        } catch let CommandRunnerError.timedOut(_, partial) {
            throw UvError.timedOut(output: partial)
        } catch let CommandRunnerError.launchFailed(message) {
            throw UvError.syncFailed(exitCode: -1, output: message)
        } catch CommandRunnerError.cancelled {
            throw UvError.syncFailed(exitCode: -1, output: "cancelled")
        } catch {
            throw UvError.syncFailed(exitCode: -1, output: "\(error)")
        }
        guard output.succeeded else {
            throw UvError.syncFailed(exitCode: output.exitCode, output: output.combined())
        }

        let state: SyncState
        do {
            state = try stateStore.update { $0.lockHash = lockHash }
        } catch let error as UpstreamSyncError {
            throw UvError.io(error.localizedDescription)
        } catch {
            throw UvError.io("update sync_state: \(error)")
        }
        return SyncOutcome(ranSync: true, lockHash: lockHash, output: output.combined(), state: state)
    }
}
