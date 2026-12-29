import Foundation

/// Contents of `state/runtime.json`: the session port, bearer token and PID of
/// the running `alas_bridge` child. Written atomically with mode 0600.
public struct RuntimeInfo: Codable, Sendable, Equatable {
    public let port: Int
    public let token: String
    public let pid: Int32

    public init(port: Int, token: String, pid: Int32) {
        self.port = port
        self.token = token
        self.pid = pid
    }
}

/// Atomic persistence for `state/runtime.json`.
public struct RuntimeFileStore: Sendable {
    public let fileURL: URL

    public init(paths: AppPaths) {
        self.fileURL = paths.runtimeFile
    }

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    /// Returns the parsed runtime info, or `nil` when missing/corrupt.
    public func load() -> RuntimeInfo? {
        guard FileManager.default.fileExists(atPath: fileURL.path),
              let data = try? Data(contentsOf: fileURL),
              let info = try? JSONDecoder().decode(RuntimeInfo.self, from: data),
              info.port > 0, info.port <= 65535, info.pid > 0, !info.token.isEmpty else {
            return nil
        }
        return info
    }

    /// Atomically write runtime info with owner-only permissions (0600).
    public func save(_ info: RuntimeInfo) throws {
        do {
            try AtomicFile.writeJSON(info, to: fileURL, posixPermissions: 0o600)
        } catch {
            throw AtomicFileError.io("write runtime.json: \(error)")
        }
    }

    public func remove() {
        try? FileManager.default.removeItem(at: fileURL)
    }
}
