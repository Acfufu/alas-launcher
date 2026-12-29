import Foundation

/// Builds the `runtime/` symlink projection (architecture §2.2; mirrors the
/// proven `scripts/phase0_gate.sh` sandbox layout):
///
/// ```
/// <dataRoot>/runtime/
///   config -> ../config          (persistent user configs)
///   log    -> <logsRoot>         (macOS Logs directory)
///   <entry> -> ../upstream/<entry>   for every upstream top-level entry
/// ```
///
/// The projection is the CWD for `alas_bridge` and every engine child, so
/// upstream code that opens `./config/...`, `./log/...`, `./assets/...` works
/// unmodified while `.app` stays read-only and `upstream/` stays disposable.
///
/// The operation is idempotent: an up-to-date link is left in place, a stale
/// or wrong link (or a stray entry inside `runtime/`) is replaced, and links
/// in `runtime/` that point at `../upstream/...` for entries that no longer
/// exist upstream are removed. Missing upstream refuses to operate.
public struct RuntimeProjector: Sendable {
    public enum ProjectionError: Error, Equatable, Sendable, LocalizedError {
        case upstreamMissing(URL)
        case upstreamEmpty(URL)
        case invalidEntryName(String)
        case danglingTarget(entry: String, target: String)
        case filesystem(String)

        public var errorDescription: String? {
            switch self {
            case .upstreamMissing(let url):
                return "Upstream tree not found at \(url.path)"
            case .upstreamEmpty(let url):
                return "Upstream tree at \(url.path) has no top-level entries"
            case .invalidEntryName(let name):
                return "Invalid upstream entry name: \(name)"
            case .danglingTarget(let entry, let target):
                return "Runtime projection link \(entry) -> \(target) does not resolve"
            case .filesystem(let message):
                return "Runtime projection filesystem error: \(message)"
            }
        }
    }

    public struct ProjectionReport: Sendable, Equatable {
        public let runtimeDir: URL
        public let upstreamEntries: [String]
        /// Link names created or repaired during this run.
        public let createdOrUpdated: [String]
        /// Link names that were already correct.
        public let unchanged: [String]
        /// Stale upstream symlinks removed from `runtime/`.
        public let removedStale: [String]
    }

    /// Upstream entries never projected from `../upstream/<entry>`.
    public static let reservedEntryNames: Set<String> = [".git", "config", "log", ".DS_Store"]
    /// Relative target for the config projection (sibling of `runtime/`).
    public static let configLinkTarget = "../config"

    public let paths: AppPaths

    public init(paths: AppPaths) {
        self.paths = paths
    }

    @discardableResult
    public func project() throws -> ProjectionReport {
        let fileManager = FileManager.default
        let upstream = paths.upstreamDir
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: upstream.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw ProjectionError.upstreamMissing(upstream)
        }

        let entries = try listUpstreamEntries(at: upstream)
        guard !entries.isEmpty else {
            throw ProjectionError.upstreamEmpty(upstream)
        }
        for entry in entries where !Self.isSafeEntryName(entry) {
            throw ProjectionError.invalidEntryName(entry)
        }

        do {
            try fileManager.createDirectory(at: paths.configDir, withIntermediateDirectories: true)
            try fileManager.createDirectory(at: paths.logsRoot, withIntermediateDirectories: true)
            try fileManager.createDirectory(at: paths.runtimeDir, withIntermediateDirectories: true)
        } catch {
            throw ProjectionError.filesystem("create directories: \(error)")
        }

        var desired: [(name: String, target: String)] = [
            ("config", Self.configLinkTarget),
            ("log", paths.logsRoot.path),
        ]
        for entry in entries where !Self.reservedEntryNames.contains(entry) {
            desired.append((name: entry, target: "../upstream/\(entry)"))
        }
        let desiredNames = Set(desired.map(\.name))

        var createdOrUpdated: [String] = []
        var unchanged: [String] = []

        for item in desired {
            let linkURL = paths.runtimeDir.appendingPathComponent(item.name)
            // Safety: linkURL must be a direct child of runtimeDir.
            guard linkURL.deletingLastPathComponent().standardizedFileURL == paths.runtimeDir.standardizedFileURL else {
                throw ProjectionError.invalidEntryName(item.name)
            }
            let existing = try symlinkDestination(at: linkURL)
            let attributes = try? fileManager.attributesOfItem(atPath: linkURL.path)
            let exists = attributes != nil

            if existing == item.target, exists {
                // Target must resolve; otherwise recreate below.
                if fileManager.fileExists(atPath: linkURL.path) {
                    unchanged.append(item.name)
                    continue
                }
            }

            if exists {
                do {
                    try fileManager.removeItem(at: linkURL)
                } catch {
                    throw ProjectionError.filesystem("remove \(linkURL.path): \(error)")
                }
            }
            do {
                try fileManager.createSymbolicLink(atPath: linkURL.path, withDestinationPath: item.target)
            } catch {
                throw ProjectionError.filesystem("symlink \(linkURL.path) -> \(item.target): \(error)")
            }
            createdOrUpdated.append(item.name)
        }

        // Remove stale upstream symlinks left over from an older upstream tree.
        // Only touches symlinks inside runtime/ whose destination is ../upstream/...
        var removedStale: [String] = []
        let children = (try? fileManager.contentsOfDirectory(atPath: paths.runtimeDir.path)) ?? []
        for child in children where !desiredNames.contains(child) {
            let childURL = paths.runtimeDir.appendingPathComponent(child)
            guard let destination = try symlinkDestination(at: childURL), destination.hasPrefix("../upstream/") else {
                continue
            }
            do {
                try fileManager.removeItem(at: childURL)
                removedStale.append(child)
            } catch {
                throw ProjectionError.filesystem("remove stale \(childURL.path): \(error)")
            }
        }

        // Verify every desired link resolves to an existing target.
        for item in desired {
            let linkURL = paths.runtimeDir.appendingPathComponent(item.name)
            guard fileManager.fileExists(atPath: linkURL.path) else {
                throw ProjectionError.danglingTarget(entry: item.name, target: item.target)
            }
        }

        return ProjectionReport(
            runtimeDir: paths.runtimeDir,
            upstreamEntries: entries,
            createdOrUpdated: createdOrUpdated,
            unchanged: unchanged,
            removedStale: removedStale
        )
    }

    // MARK: Helpers

    static func isSafeEntryName(_ name: String) -> Bool {
        if name.isEmpty || name == "." || name == ".." { return false }
        if name.contains("/") || name.contains("\0") { return false }
        return true
    }

    private func symlinkDestination(at url: URL) throws -> String? {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        guard let type = attributes?[.type] as? FileAttributeType, type == .typeSymbolicLink else {
            return nil
        }
        return try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)
    }

    /// Top-level upstream entries: tracked HEAD entries via `git ls-tree` when
    /// the tree is a git worktree (matching phase0_gate.sh), else a plain
    /// directory listing (test fixtures / non-git trees).
    private func listUpstreamEntries(at upstream: URL) throws -> [String] {
        let gitMarker = upstream.appendingPathComponent(".git")
        if FileManager.default.fileExists(atPath: gitMarker.path),
           let tracked = Self.gitTopLevelEntries(at: upstream) {
            return tracked.filter { !Self.reservedEntryNames.contains($0) }
        }
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: upstream.path)
        } catch {
            throw ProjectionError.filesystem("list upstream \(upstream.path): \(error)")
        }
        return names
            .filter { !Self.reservedEntryNames.contains($0) }
            .sorted()
    }

    private static func gitTopLevelEntries(at upstream: URL) -> [String]? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", upstream.path, "ls-tree", "--name-only", "HEAD"]
        let stdout = Pipe()
        process.standardOutput = stdout
        process.standardError = Pipe()
        process.standardInput = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return nil
        }
        let data = stdout.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        let entries = String(decoding: data, as: UTF8.self)
            .split(whereSeparator: \.isNewline)
            .map(String.init)
            .filter { !$0.isEmpty }
        return entries.isEmpty ? nil : entries
    }
}
