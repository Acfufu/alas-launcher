import Foundation
import Darwin

/// Contents of `state/shell_control.json`: the local Unix-domain socket path,
/// session bearer token and launcher PID for `ShellControlServer`. Written
/// atomically with mode 0600.
public struct ShellControlInfo: Codable, Sendable, Equatable {
    public let socket: String
    public let token: String
    public let pid: Int32

    public init(socket: String, token: String, pid: Int32) {
        self.socket = socket
        self.token = token
        self.pid = pid
    }
}

/// Atomic persistence for `state/shell_control.json`.
public struct ShellControlFileStore: Sendable {
    public let fileURL: URL

    public init(paths: AppPaths) {
        self.fileURL = paths.shellControlFile
    }

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    /// Returns the parsed control metadata, or `nil` when missing/corrupt.
    public func load() -> ShellControlInfo? {
        guard FileManager.default.fileExists(atPath: fileURL.path),
              let data = try? Data(contentsOf: fileURL),
              let info = try? JSONDecoder().decode(ShellControlInfo.self, from: data),
              !info.socket.isEmpty, !info.token.isEmpty, info.pid > 0 else {
            return nil
        }
        return info
    }

    /// Atomically write control metadata with owner-only permissions (0600).
    public func save(_ info: ShellControlInfo) throws {
        do {
            try AtomicFile.writeJSON(info, to: fileURL, posixPermissions: 0o600)
        } catch {
            throw AtomicFileError.io("write shell_control.json: \(error)")
        }
    }

    public func remove() {
        try? FileManager.default.removeItem(at: fileURL)
    }
}

/// Single newline-delimited JSON request accepted over `shell_control.sock`.
public struct ShellControlRequest: Codable, Sendable, Equatable {
    public let token: String
    public let action: String
    public let avd: String?
    public let headless: Bool?

    public init(
        token: String,
        action: String,
        avd: String? = nil,
        headless: Bool? = nil
    ) {
        self.token = token
        self.action = action
        self.avd = avd
        self.headless = headless
    }
}

/// Single newline-delimited JSON response written over `shell_control.sock`.
public struct ShellControlResponse: Codable, Sendable, Equatable {
    public let ok: Bool
    public let data: JSONValue?
    public let error: String?
    public let message: String?

    public static func success(_ data: JSONValue) -> ShellControlResponse {
        ShellControlResponse(ok: true, data: data, error: nil, message: nil)
    }

    public static func failure(code: String, message: String) -> ShellControlResponse {
        ShellControlResponse(ok: false, data: nil, error: code, message: message)
    }
}

public enum ShellControlServerError: Error, Equatable, Sendable, LocalizedError {
    case socketPathTooLong(Int)
    case nonSocketAtPath(String)
    case syscallFailed(String, Int32)

    public var errorDescription: String? {
        switch self {
        case .socketPathTooLong(let length):
            return "shell control socket path exceeds sockaddr_un limit (\(length) bytes)"
        case .nonSocketAtPath(let path):
            return "refusing to overwrite non-socket path: \(path)"
        case .syscallFailed(let op, let code):
            return "\(op) failed (errno \(code)): \(String(cString: strerror(code)))"
        }
    }
}

/// Dispatches launcher-owned emulator fleet actions from `ShellControlServer`
/// into `EmulatorFleet`, preserving the single-executor ownership contract.
public enum ShellControlDispatcher {
    /// Handle one authenticated request against `fleet`.
    ///
    /// - Parameters:
    ///   - request: decoded request (already authenticated by the server).
    ///   - fleet: launcher-owned `EmulatorFleet` actor.
    ///   - onBeforeMutate: optional hook called before stop/restart (e.g. to
    ///     invalidate screen preview).
    ///   - onAfterMutate: optional hook called with the refreshed snapshot so
    ///     UI state stays immediately synchronized.
    public static func handle(
        _ request: ShellControlRequest,
        fleet: EmulatorFleet,
        onBeforeMutate: (@Sendable (String) async -> Void)? = nil,
        onAfterMutate: (@Sendable (FleetSnapshot) async -> Void)? = nil
    ) async -> ShellControlResponse {
        let action = request.action.trimmingCharacters(in: .whitespacesAndNewlines)
        switch action {
        case "emulators.list":
            let snapshot = await fleet.refresh()
            await onAfterMutate?(snapshot)
            return .success(encodeJSON(snapshot))

        case "emulators.start":
            guard let avd = normalizedAVD(request.avd) else {
                return .failure(code: "bad-request", message: "missing required argument: avd")
            }
            do {
                let pid = try await fleet.start(avd: avd, headless: request.headless)
                let snapshot = await fleet.refresh()
                await onAfterMutate?(snapshot)
                return .success(.object([
                    "avd": .string(avd),
                    "pid": pid.map { JSONValue.int(Int($0)) } ?? .null,
                    "fleet": encodeJSON(snapshot),
                ]))
            } catch let error as EmulatorFleetError {
                return .failure(code: error.code, message: error.localizedDescription)
            } catch {
                return .failure(code: "internal", message: String(describing: error))
            }

        case "emulators.stop":
            guard let avd = normalizedAVD(request.avd) else {
                return .failure(code: "bad-request", message: "missing required argument: avd")
            }
            await onBeforeMutate?(avd)
            do {
                try await fleet.stop(avd: avd)
                let snapshot = await fleet.refresh()
                await onAfterMutate?(snapshot)
                return .success(.object([
                    "avd": .string(avd),
                    "fleet": encodeJSON(snapshot),
                ]))
            } catch let error as EmulatorFleetError {
                return .failure(code: error.code, message: error.localizedDescription)
            } catch {
                return .failure(code: "internal", message: String(describing: error))
            }

        case "emulators.restart":
            guard let avd = normalizedAVD(request.avd) else {
                return .failure(code: "bad-request", message: "missing required argument: avd")
            }
            await onBeforeMutate?(avd)
            do {
                let pid = try await fleet.restart(avd: avd, headless: request.headless)
                let snapshot = await fleet.refresh()
                await onAfterMutate?(snapshot)
                return .success(.object([
                    "avd": .string(avd),
                    "pid": .int(Int(pid)),
                    "fleet": encodeJSON(snapshot),
                ]))
            } catch let error as EmulatorFleetError {
                return .failure(code: error.code, message: error.localizedDescription)
            } catch {
                return .failure(code: "internal", message: String(describing: error))
            }

        default:
            return .failure(code: "unknown-action", message: "unknown action: \(action)")
        }
    }

    private static func normalizedAVD(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func encodeJSON<T: Encodable>(_ value: T) -> JSONValue {
        guard let data = try? JSONEncoder().encode(value),
              let decoded = try? JSONDecoder().decode(JSONValue.self, from: data) else {
            return .null
        }
        return decoded
    }
}

/// Local-only authenticated Unix-domain socket server owned by `Alas.app`.
///
/// Security invariants:
/// - Socket file permissions are `0600` (owner-only).
/// - Every connection is checked with `getpeereid` and rejected unless the peer
///   effective UID matches `geteuid()`.
/// - Every JSON request must carry the per-session bearer token (compared in
///   constant time) persisted to `state/shell_control.json` (mode `0600`).
/// - Refuses to unlink anything at `socketURL` that is not an existing socket.
public actor ShellControlServer {
    public typealias RequestHandler = @Sendable (ShellControlRequest) async -> ShellControlResponse

    public static let maxRequestBytes = 64 * 1024

    public let socketURL: URL
    public let metadataStore: ShellControlFileStore
    private let shellLog: ShellLog

    private var listenFD: Int32 = -1
    private var acceptSource: DispatchSourceRead?
    private var sessionToken: String?
    private let acceptQueue = DispatchQueue(label: "moe.taiho.alas.shell-control.accept", qos: .userInitiated)
    private let ioQueue = DispatchQueue(label: "moe.taiho.alas.shell-control.io", qos: .userInitiated, attributes: .concurrent)

    public init(paths: AppPaths, shellLog: ShellLog = .shared) {
        self.socketURL = paths.shellControlSocketFile
        self.metadataStore = ShellControlFileStore(paths: paths)
        self.shellLog = shellLog
    }

    public init(
        socketURL: URL,
        metadataURL: URL,
        shellLog: ShellLog = .shared
    ) {
        self.socketURL = socketURL
        self.metadataStore = ShellControlFileStore(fileURL: metadataURL)
        self.shellLog = shellLog
    }

    public var isRunning: Bool { listenFD >= 0 }

    /// Bind the Unix socket, persist `shell_control.json` (mode 0600), and
    /// begin accepting local authenticated control requests.
    @discardableResult
    public func start(
        token: String? = nil,
        handler: @escaping RequestHandler
    ) throws -> ShellControlInfo {
        if listenFD >= 0, let existing = metadataStore.load() {
            return existing
        }

        let path = socketURL.path
        var addr = sockaddr_un()
        let maxPathLen = MemoryLayout.size(ofValue: addr.sun_path)
        let pathBytes = Array(path.utf8)
        guard pathBytes.count < maxPathLen else {
            throw ShellControlServerError.socketPathTooLong(pathBytes.count)
        }

        try FileManager.default.createDirectory(
            at: socketURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        var st = stat()
        if lstat(path, &st) == 0 {
            guard (st.st_mode & S_IFMT) == S_IFSOCK else {
                throw ShellControlServerError.nonSocketAtPath(path)
            }
            if unlink(path) != 0 {
                throw ShellControlServerError.syscallFailed("unlink", errno)
            }
        }

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw ShellControlServerError.syscallFailed("socket", errno)
        }

        var noSigPipe: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }

        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { buffer in
            for (index, byte) in pathBytes.enumerated() {
                buffer[index] = byte
            }
            buffer[pathBytes.count] = 0
        }
        #if os(macOS)
        addr.sun_len = UInt8(MemoryLayout.offset(of: \sockaddr_un.sun_path)! + pathBytes.count + 1)
        #endif

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindResult == 0 else {
            let err = errno
            close(fd)
            throw ShellControlServerError.syscallFailed("bind", err)
        }

        guard chmod(path, mode_t(0o600)) == 0 else {
            let err = errno
            close(fd)
            _ = unlink(path)
            throw ShellControlServerError.syscallFailed("chmod", err)
        }

        guard listen(fd, 16) == 0 else {
            let err = errno
            close(fd)
            _ = unlink(path)
            throw ShellControlServerError.syscallFailed("listen", err)
        }

        let resolvedToken = token ?? SecureToken.generateHex()
        let info = ShellControlInfo(
            socket: path,
            token: resolvedToken,
            pid: ProcessInfo.processInfo.processIdentifier
        )
        do {
            try metadataStore.save(info)
        } catch {
            close(fd)
            _ = unlink(path)
            throw error
        }

        self.listenFD = fd
        self.sessionToken = resolvedToken

        let expectedUID = geteuid()
        let ioQueue = self.ioQueue
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: acceptQueue)
        source.setEventHandler {
            while true {
                let clientFD = accept(fd, nil, nil)
                if clientFD < 0 {
                    if errno == EAGAIN || errno == EWOULDBLOCK { break }
                    break
                }
                ioQueue.async {
                    Self.serveClient(
                        fd: clientFD,
                        expectedUID: expectedUID,
                        expectedToken: resolvedToken,
                        handler: handler
                    )
                }
            }
        }
        source.setCancelHandler {
            close(fd)
        }
        self.acceptSource = source
        source.resume()

        shellLog.info(.lifecycle, "shell control server listening", fields: [
            "socket": path,
            "pid": String(info.pid),
        ])
        return info
    }

    /// Stop accepting connections, close the socket, and remove both
    /// `shell_control.sock` and `shell_control.json`.
    public func stop() {
        if let source = acceptSource {
            acceptSource = nil
            source.cancel()
        } else if listenFD >= 0 {
            close(listenFD)
        }
        listenFD = -1
        sessionToken = nil
        metadataStore.remove()
        var st = stat()
        if lstat(socketURL.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFSOCK {
            _ = unlink(socketURL.path)
        }
    }

    // MARK: Per-connection handling

    private static func serveClient(
        fd: Int32,
        expectedUID: uid_t,
        expectedToken: String,
        handler: @escaping RequestHandler
    ) {
        var noSigPipe: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        // On Darwin/BSD, accept() inherits O_NONBLOCK from the listening socket;
        // clear it so SO_RCVTIMEO/SO_SNDTIMEO govern per-client blocking I/O.
        let flags = fcntl(fd, F_GETFL, 0)
        guard flags >= 0 else {
            let err = errno
            writeResponse(.failure(code: "internal", message: "fcntl(F_GETFL) failed (errno \(err))"), to: fd)
            close(fd)
            return
        }
        if (flags & O_NONBLOCK) != 0, fcntl(fd, F_SETFL, flags & ~O_NONBLOCK) != 0 {
            let err = errno
            writeResponse(.failure(code: "internal", message: "fcntl(F_SETFL) failed (errno \(err))"), to: fd)
            close(fd)
            return
        }
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        var peerUID: uid_t = 0
        var peerGID: gid_t = 0
        guard getpeereid(fd, &peerUID, &peerGID) == 0, peerUID == expectedUID else {
            writeResponse(.failure(code: "forbidden", message: "peer UID mismatch"), to: fd)
            close(fd)
            return
        }

        let readResult = readLine(from: fd, maxBytes: maxRequestBytes)
        switch readResult {
        case .failure(let message):
            writeResponse(.failure(code: "bad-request", message: message), to: fd)
            close(fd)
        case .success(let data):
            guard let request = try? JSONDecoder().decode(ShellControlRequest.self, from: data) else {
                writeResponse(.failure(code: "bad-request", message: "invalid JSON request"), to: fd)
                close(fd)
                return
            }
            guard constantTimeEquals(request.token, expectedToken) else {
                writeResponse(.failure(code: "unauthorized", message: "invalid control token"), to: fd)
                close(fd)
                return
            }
            Task {
                let response = await handler(request)
                Self.writeResponse(response, to: fd)
                close(fd)
            }
        }
    }

    private enum ReadResult {
        case success(Data)
        case failure(String)
    }

    private static func readLine(from fd: Int32, maxBytes: Int) -> ReadResult {
        var data = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while data.count <= maxBytes {
            let n = recv(fd, &chunk, chunk.count, 0)
            if n < 0 {
                if errno == EINTR { continue }
                return .failure("read failed (errno \(errno))")
            }
            if n == 0 { break }
            data.append(chunk, count: n)
            if let newline = data.firstIndex(of: 0x0A) {
                return .success(data.prefix(upTo: newline))
            }
            if data.count > maxBytes {
                return .failure("request exceeds \(maxBytes) bytes")
            }
        }
        guard !data.isEmpty else { return .failure("empty request") }
        return .success(data)
    }

    private static func writeResponse(_ response: ShellControlResponse, to fd: Int32) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard var payload = try? encoder.encode(response) else { return }
        payload.append(0x0A)
        payload.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < payload.count {
                let written = send(fd, base.advanced(by: offset), payload.count - offset, 0)
                if written <= 0 {
                    if written < 0 && errno == EINTR { continue }
                    break
                }
                offset += written
            }
        }
    }

    static func constantTimeEquals(_ a: String, _ b: String) -> Bool {
        let lhs = Array(a.utf8)
        let rhs = Array(b.utf8)
        guard !lhs.isEmpty, lhs.count == rhs.count else { return false }
        var diff: UInt8 = 0
        for (x, y) in zip(lhs, rhs) {
            diff |= x ^ y
        }
        return diff == 0
    }
}
