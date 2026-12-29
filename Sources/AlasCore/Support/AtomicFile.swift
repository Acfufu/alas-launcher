import Foundation
import Darwin

public enum AtomicFileError: Error, Equatable, Sendable, LocalizedError {
    case io(String)

    public var errorDescription: String? {
        switch self {
        case .io(let message): return "Atomic file error: \(message)"
        }
    }
}

/// Crash-safe file persistence used for `state/settings.json`,
/// `state/sync_state.json` and `state/runtime.json`.
///
/// `write` writes a sibling temporary file, fsyncs it, applies the requested
/// POSIX mode and atomically replaces the destination with `rename(2)`, then
/// best-effort fsyncs the parent directory. Readers never observe a partial
/// file.
public enum AtomicFile {
    /// Atomically write `data` to `url`.
    ///
    /// - Parameters:
    ///   - data: exact bytes to persist.
    ///   - url: destination file URL (parents are created if missing).
    ///   - posixPermissions: optional mode, e.g. `0o600` for secrets.
    @discardableResult
    public static func write(_ data: Data, to url: URL, posixPermissions: Int? = nil) throws -> URL {
        let fileManager = FileManager.default
        let directory = url.deletingLastPathComponent()
        do {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            throw AtomicFileError.io("createDirectory \(directory.path): \(error)")
        }
        let temporary = directory.appendingPathComponent(".\(url.lastPathComponent).tmp-\(UUID().uuidString)")
        do {
            try data.write(to: temporary, options: [])
            let handle = try FileHandle(forWritingTo: temporary)
            try handle.synchronize()
            try handle.close()
            if let posixPermissions {
                try fileManager.setAttributes([.posixPermissions: posixPermissions], ofItemAtPath: temporary.path)
            }
            if rename(temporary.path, url.path) != 0 {
                let code = errno
                throw AtomicFileError.io("rename \(temporary.path) -> \(url.path) failed (errno \(code))")
            }
            fsyncDirectory(directory)
            return url
        } catch {
            try? fileManager.removeItem(at: temporary)
            if let already = error as? AtomicFileError { throw already }
            throw AtomicFileError.io("write \(url.path): \(error)")
        }
    }

    /// Atomically encode `value` as pretty JSON with sorted keys.
    @discardableResult
    public static func writeJSON<T: Encodable>(
        _ value: T,
        to url: URL,
        posixPermissions: Int? = nil
    ) throws -> URL {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data: Data
        do {
            data = try encoder.encode(value)
        } catch {
            throw AtomicFileError.io("encode \(url.lastPathComponent): \(error)")
        }
        return try write(data, to: url, posixPermissions: posixPermissions)
    }

    /// Read and decode JSON; returns `nil` when the file does not exist.
    public static func readJSON<T: Decodable>(_ type: T.Type, from url: URL) throws -> T? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw AtomicFileError.io("read \(url.path): \(error)")
        }
        return try JSONDecoder().decode(type, from: data)
    }

    private static func fsyncDirectory(_ directory: URL) {
        let fd = open(directory.path, O_RDONLY)
        if fd >= 0 {
            _ = fsync(fd)
            close(fd)
        }
    }
}
