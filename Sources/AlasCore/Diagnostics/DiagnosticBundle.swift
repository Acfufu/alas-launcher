import Foundation

/// One-click diagnostic bundle (observability phase 2): a redacted snapshot the
/// user can attach to bug reports.
///
/// Hard rules: the bearer token from `runtime.json` is never serialized (only
/// `port`/`pid` plus a `<redacted>` marker), `settings.json` is never included
/// (relay/notification keys), and every file we synthesize passes through
/// `ShellLog.redact` with the home-directory prefix rewritten to `~`.
public enum DiagnosticBundle {
    public struct Entry {
        public let name: String
        public let data: Data

        public init(name: String, data: Data) {
            self.name = name
            self.data = data
        }
    }

    public enum BundleError: Error, CustomStringConvertible {
        case stagingFailed(String)
        case zipFailed(status: Int32, stderr: String)

        public var description: String {
            switch self {
            case .stagingFailed(let reason): return "could not stage diagnostic files: \(reason)"
            case .zipFailed(let status, let stderr):
                return "zip failed (status \(status)): \(stderr.isEmpty ? "no output" : stderr)"
            }
        }
    }

    /// `bridge.log` is captured as a tail; `shell.log` is small and rotated already.
    public static let bridgeTailBytes = 256 * 1024
    /// Newest crash reports listed (contents stay on disk; paths are printed).
    public static let crashReportLimit = 20

    // MARK: Redaction

    /// Full pass for free-form text (logs, failure snapshots): strip secrets
    /// then rewrite the home prefix.
    public static func redact(_ text: String, home: String = NSHomeDirectory()) -> String {
        let stripped = ShellLog.redact(text)
        guard !home.isEmpty else { return stripped }
        return stripped.replacingOccurrences(of: home, with: "~")
    }

    /// Path-only pass for structured state files whose hashes and commit SHAs
    /// are diagnostically valuable and are not secrets (`sync_state.json`,
    /// `manifest.json`).
    public static func homeRedacted(_ text: String, home: String = NSHomeDirectory()) -> String {
        home.isEmpty ? text : text.replacingOccurrences(of: home, with: "~")
    }

    static func redactedFile(at url: URL, stripSecrets: Bool, home: String = NSHomeDirectory()) -> Data? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        guard let text = String(data: data, encoding: .utf8) else { return data }
        let output = stripSecrets ? redact(text, home: home) : homeRedacted(text, home: home)
        return Data(output.utf8)
    }

    static func tail(_ url: URL, maxBytes: Int, home: String = NSHomeDirectory()) -> Data? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        let start = max(0, Int(size) - maxBytes)
        try? handle.seek(toOffset: UInt64(start))
        guard let data = try? handle.readToEnd() else { return nil }
        return Data(redact(String(decoding: data, as: UTF8.self), home: home).utf8)
    }

    // MARK: Entries

    public static func entries(
        paths: AppPaths, now: Date = Date(), ocrBackend: String? = nil, home: String = NSHomeDirectory()
    ) -> [Entry] {
        var out: [Entry] = []
        let fm = FileManager.default

        let runtime = RuntimeFileStore(paths: paths).load()
        let iso = ISO8601DateFormatter()
        let pathsInfo: [String: String] = [
            "dataRoot": redact(paths.dataRoot.path, home: home),
            "logsRoot": redact(paths.logsRoot.path, home: home),
            "stateDir": redact(paths.stateDir.path, home: home),
            "shellLog": redact(paths.shellLogFile.path, home: home),
            "bridgeLog": redact(paths.bridgeLogFile.path, home: home),
        ]
        let ocrInfo: [String: Any] = [
            "backend": ocrBackend ?? "unknown",
            "modelsDirPresent": fm.fileExists(atPath: paths.modelsDir.path),
            "aneModelPresent": fm.fileExists(
                atPath: paths.modelsDir
                    .appendingPathComponent("azur_lane/azur_lane_staticn_w640.onnx").path),
        ]
        var bridgeInfo: [String: Any] = ["runtimePresent": runtime != nil]
        if let runtime {
            bridgeInfo["port"] = runtime.port
            bridgeInfo["pid"] = Int(runtime.pid)
            bridgeInfo["token"] = "<redacted>"
        }
        var summary: [String: Any] = [
            "generatedAt": iso.string(from: now),
            "appVersion": Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown",
            "build": Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "unknown",
            "bundleIdentifier": Bundle.main.bundleIdentifier ?? "unknown",
            "profile": paths.profile.rawValue,
            "macOS": ProcessInfo.processInfo.operatingSystemVersionString,
            "paths": pathsInfo,
            "ocr": ocrInfo,
            "bridge": bridgeInfo,
        ]
        if let manifestDir = paths.patchesResourcesDir {
            summary["bundledPatches"] = redact(manifestDir.path, home: home)
        }
        if let data = try? JSONSerialization.data(
            withJSONObject: summary, options: [.prettyPrinted, .sortedKeys]) {
            out.append(Entry(name: "summary.json", data: data))
        }

        if let data = redactedFile(at: paths.shellLogFile, stripSecrets: true, home: home) {
            out.append(Entry(name: "shell.log", data: data))
        }
        if let tailData = tail(paths.bridgeLogFile, maxBytes: bridgeTailBytes, home: home) {
            out.append(Entry(name: "bridge.tail.log", data: tailData))
        }
        if let data = redactedFile(at: paths.lastFailureFile, stripSecrets: true, home: home) {
            out.append(Entry(name: "last_failure.json", data: data))
        }
        if let data = redactedFile(at: paths.syncStateFile, stripSecrets: false, home: home) {
            out.append(Entry(name: "sync_state.json", data: data))
        }
        if let dir = paths.patchesResourcesDir,
           let data = redactedFile(at: dir.appendingPathComponent("manifest.json"), stripSecrets: false, home: home) {
            out.append(Entry(name: "manifest.json", data: data))
        }

        out.append(Entry(name: "error_index.txt", data: Data(errorIndex(paths: paths, home: home).utf8)))
        out.append(Entry(name: "crash_index.txt", data: Data(crashIndex(now: now, home: home).utf8)))
        return out
    }

    static func errorIndex(paths: AppPaths, home: String = NSHomeDirectory()) -> String {
        let fm = FileManager.default
        let errorRoot = paths.logsRoot.appendingPathComponent("error", isDirectory: true)
        guard let dirs = try? fm.contentsOfDirectory(
            at: errorRoot, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey]) else {
            return "No error captures under \(redact(errorRoot.path, home: home)).\n"
        }
        var lines: [String] = ["Error captures under \(redact(errorRoot.path, home: home)):"]
        let sorted = dirs.sorted { $0.lastPathComponent < $1.lastPathComponent }
        for dir in sorted {
            let files = (try? fm.contentsOfDirectory(atPath: dir.path)) ?? []
            let bytes = files.reduce(0) { acc, name in
                let attrs = try? fm.attributesOfItem(atPath: dir.appendingPathComponent(name).path)
                return acc + ((attrs?[.size] as? Int) ?? 0)
            }
            lines.append("\(dir.lastPathComponent): \(files.count) file(s), \(bytes) bytes")
        }
        if lines.count == 1 { lines.append("(none)") }
        return lines.joined(separator: "\n") + "\n"
    }

    static func crashIndex(now: Date, home: String = NSHomeDirectory()) -> String {
        let fm = FileManager.default
        let reports = URL(fileURLWithPath: home.isEmpty ? fm.homeDirectoryForCurrentUser.path : home)
            .appendingPathComponent("Library/Logs/DiagnosticReports", isDirectory: true)
        guard let items = try? fm.contentsOfDirectory(
            at: reports, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey]) else {
            return "DiagnosticReports directory is not readable: \(redact(reports.path, home: home))\n"
        }
        let matching = items
            .filter { $0.lastPathComponent.hasPrefix("Alas") && $0.pathExtension == "ips" }
            .sorted { lhs, rhs in
                let l = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
                let r = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
                return l > r
            }
        var lines: [String] = ["Recent Alas crash reports (contents intentionally not bundled):"]
        for url in matching.prefix(crashReportLimit) {
            let attrs = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            let mtime = attrs?.contentModificationDate.map { ISO8601DateFormatter().string(from: $0) } ?? "unknown"
            lines.append("\(url.lastPathComponent)  modified \(mtime)  size \(attrs?.fileSize ?? 0)")
        }
        if lines.count == 1 { lines.append("(none found)") }
        lines.append("Directory: \(redact(reports.path))")
        return lines.joined(separator: "\n") + "\n"
    }

    // MARK: Zip

    public static func writeZip(entries: [Entry], to destination: URL) throws {
        let fm = FileManager.default
        let staging = fm.temporaryDirectory
            .appendingPathComponent("AlasDiagStaging-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: staging) }
        do {
            try fm.createDirectory(at: staging, withIntermediateDirectories: true)
            for entry in entries {
                try entry.data.write(to: staging.appendingPathComponent(entry.name), options: .atomic)
            }
            if fm.fileExists(atPath: destination.path) {
                try fm.removeItem(at: destination)
            }
        } catch {
            throw BundleError.stagingFailed(String(describing: error))
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        process.arguments = ["-q", "-r", "-X", destination.path, "."]
        process.currentDirectoryURL = staging
        let pipe = Pipe()
        process.standardError = pipe
        process.standardOutput = pipe
        do {
            try process.run()
        } catch {
            throw BundleError.zipFailed(status: -1, stderr: String(describing: error))
        }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            throw BundleError.zipFailed(
                status: process.terminationStatus,
                stderr: String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }
}
