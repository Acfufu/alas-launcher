import Foundation

/// Size-based rotating log file helper shared by `ShellLog` and
/// `BridgeSupervisor`: keeps the active `file`, plus backups `file.1` …
/// `file.(maxFiles - 1)`. Rotation is best-effort and never throws from the
/// shift step; only the size probe can fail.
public enum LogFileRotator {
    public static let defaultMaxBytes = 5 * 1024 * 1024
    public static let defaultMaxFiles = 3

    /// Rotate only when the file exists and has reached `maxBytes`.
    public static func rotateIfNeeded(
        fileURL: URL,
        maxBytes: Int = defaultMaxBytes,
        maxFiles: Int = defaultMaxFiles,
        fileManager: FileManager = .default
    ) throws {
        guard maxBytes > 0, maxFiles >= 1 else { return }
        let attributes = try? fileManager.attributesOfItem(atPath: fileURL.path)
        let size = (attributes?[.size] as? NSNumber)?.intValue ?? 0
        guard size >= maxBytes else { return }
        rotate(fileURL: fileURL, maxFiles: maxFiles, fileManager: fileManager)
    }

    /// Shift `file → file.1 → file.2 …` and drop the oldest backup.
    public static func rotate(
        fileURL: URL,
        maxFiles: Int = defaultMaxFiles,
        fileManager: FileManager = .default
    ) {
        guard maxFiles >= 1 else { return }
        let path = fileURL.path
        if maxFiles == 1 {
            try? fileManager.removeItem(atPath: path)
            return
        }
        try? fileManager.removeItem(atPath: "\(path).\(maxFiles - 1)")
        var index = maxFiles - 2
        while index >= 1 {
            let source = "\(path).\(index)"
            let destination = "\(path).\(index + 1)"
            if fileManager.fileExists(atPath: source) {
                try? fileManager.removeItem(atPath: destination)
                try? fileManager.moveItem(atPath: source, toPath: destination)
            }
            index -= 1
        }
        if fileManager.fileExists(atPath: path) {
            let destination = "\(path).1"
            try? fileManager.removeItem(atPath: destination)
            try? fileManager.moveItem(atPath: path, toPath: destination)
        }
    }
}
