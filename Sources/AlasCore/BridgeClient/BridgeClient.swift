import Foundation

public enum BridgeClientError: Error, Equatable, Sendable, LocalizedError {
    case invalidURL(String)
    case invalidResponse
    case transport(String)
    case offline(String)
    case unauthorized(detail: String?)
    case http(status: Int, detail: String?)
    case decoding(String)
    case encoding(String)

    public var errorDescription: String? {
        switch self {
        case .invalidURL(let value):
            return "Invalid bridge URL: \(value)"
        case .invalidResponse:
            return "Invalid response from bridge"
        case .transport(let message):
            return "Bridge transport error: \(message)"
        case .offline(let reason):
            return "Bridge offline: \(reason)"
        case .unauthorized(let detail):
            return "Bridge rejected the session token: \(detail ?? "unauthorized")"
        case .http(let status, let detail):
            return "Bridge HTTP \(status): \(detail ?? "no detail")"
        case .decoding(let message):
            return "Bridge response decode error: \(message)"
        case .encoding(let message):
            return "Bridge request encode error: \(message)"
        }
    }
}

/// Sendable holder because `URLSession` is not annotated Sendable across all SDKs.
fileprivate final class SessionBox: @unchecked Sendable {
    let session: URLSession

    init(_ session: URLSession) {
        self.session = session
    }
}

/// Typed async REST + SSE client for `alas_bridge` (`/api/v1`).
///
/// Every request carries `Authorization: Bearer <token>`; the base URL is a
/// loopback HTTP endpoint (`http://127.0.0.1:<port>`). The SSE stream uses
/// `URLSession.bytes` fed incrementally into `SSEParser`, reconnects with
/// `Last-Event-ID` cursor + exponential backoff, and reports connection state
/// (including `.offline(reason:)`) through `BridgeStreamUpdate`.
public struct BridgeClient: Sendable {
    public static let apiPrefix = "/api/v1"

    public let baseURL: URL
    public let token: String
    private let sessionBox: SessionBox
    private let shellLog: ShellLog

    public init(baseURL: URL, token: String, session: URLSession? = nil, shellLog: ShellLog = .shared) {
        let trimmed = baseURL.absoluteString.hasSuffix("/")
            ? String(baseURL.absoluteString.dropLast())
            : baseURL.absoluteString
        self.baseURL = URL(string: trimmed) ?? baseURL
        self.token = token
        self.sessionBox = SessionBox(session ?? Self.makeSession())
        self.shellLog = shellLog
    }

    public init(
        port: Int,
        token: String,
        host: String = AppPaths.host,
        session: URLSession? = nil,
        shellLog: ShellLog = .shared
    ) {
        let url = URL(string: "http://\(host):\(port)")!
        self.init(baseURL: url, token: token, session: session, shellLog: shellLog)
    }

    /// Create a client from `state/runtime.json`.
    public init(
        runtimeInfo: RuntimeInfo,
        host: String = AppPaths.host,
        session: URLSession? = nil,
        shellLog: ShellLog = .shared
    ) {
        self.init(
            port: runtimeInfo.port,
            token: runtimeInfo.token,
            host: host,
            session: session,
            shellLog: shellLog
        )
    }

    public static func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 0
        configuration.waitsForConnectivity = false
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        configuration.httpCookieAcceptPolicy = .never
        return URLSession(configuration: configuration)
    }

    // MARK: Health

    public func health() async throws -> HealthResponse {
        let request = try makeRequest(method: "GET", path: "/health")
        let (data, _) = try await execute(request)
        return try decodeLogged(HealthResponse.self, from: data, request: request)
    }

    // MARK: Instances

    public func listInstances() async throws -> [InstanceSummary] {
        let request = try makeRequest(method: "GET", path: "/instances")
        let (data, _) = try await execute(request)
        return try decodeLogged(InstanceListResponse.self, from: data, request: request).instances
    }

    public func createInstance(name: String, origin: String? = nil) async throws -> CreateInstanceResponse {
        let body = try encode(CreateInstanceRequest(name: name, origin: origin))
        let request = try makeRequest(method: "POST", path: "/instances", body: body)
        let (data, _) = try await execute(request)
        return try decodeLogged(CreateInstanceResponse.self, from: data, request: request)
    }

    public func renameInstance(name: String, to newName: String) async throws -> RenameInstanceResponse {
        let body = try encode(RenameInstanceRequest(newName: newName))
        let request = try makeRequest(
            method: "POST",
            path: "/instances/\(Self.encodePathComponent(name))/rename",
            body: body
        )
        let (data, _) = try await execute(request)
        return try decodeLogged(RenameInstanceResponse.self, from: data, request: request)
    }

    public func deleteInstance(name: String) async throws -> DeleteInstanceResponse {
        let request = try makeRequest(
            method: "DELETE",
            path: "/instances/\(Self.encodePathComponent(name))"
        )
        let (data, _) = try await execute(request)
        return try decodeLogged(DeleteInstanceResponse.self, from: data, request: request)
    }

    public func exportInstance(name: String) async throws -> [String: JSONValue] {
        let request = try makeRequest(
            method: "GET",
            path: "/instances/\(Self.encodePathComponent(name))/export"
        )
        let (data, _) = try await execute(request)
        return try decodeLogged([String: JSONValue].self, from: data, request: request)
    }

    public func importInstance(
        name: String,
        config: [String: JSONValue],
        overwrite: Bool = false,
        clearSerial: Bool = true
    ) async throws -> ImportInstanceResponse {
        let body = try encode(ImportConfigRequest(config: config, overwrite: overwrite, clearSerial: clearSerial))
        let request = try makeRequest(
            method: "POST",
            path: "/instances/\(Self.encodePathComponent(name))/import",
            body: body
        )
        let (data, _) = try await execute(request)
        return try decodeLogged(ImportInstanceResponse.self, from: data, request: request)
    }

    // MARK: Scheduler

    public func schedulerSnapshot(instance: String) async throws -> SchedulerSnapshot {
        let request = try makeRequest(
            method: "GET",
            path: "/instances/\(Self.encodePathComponent(instance))/scheduler"
        )
        let (data, _) = try await execute(request)
        return try decodeLogged(SchedulerSnapshot.self, from: data, request: request)
    }

    public func startInstance(name: String, function: String? = nil) async throws -> StartResponse {
        let body = try encode(StartRequest(instance: nil, function: function))
        let request = try makeRequest(
            method: "POST",
            path: "/instances/\(Self.encodePathComponent(name))/start",
            body: body
        )
        let (data, _) = try await execute(request)
        return try decodeLogged(StartResponse.self, from: data, request: request)
    }

    public func stopInstance(name: String, function: String? = nil) async throws -> StopResponse {
        let body = try encode(StopRequest(instance: nil, function: function))
        let request = try makeRequest(
            method: "POST",
            path: "/instances/\(Self.encodePathComponent(name))/stop",
            body: body
        )
        let (data, _) = try await execute(request)
        return try decodeLogged(StopResponse.self, from: data, request: request)
    }

    // MARK: Schema / i18n

    public func schema(mod: String = "alas", server: String? = nil, instance: String? = nil) async throws -> SchemaResponse {
        var query: [URLQueryItem] = []
        if let server { query.append(URLQueryItem(name: "server", value: server)) }
        if let instance { query.append(URLQueryItem(name: "instance", value: instance)) }
        let request = try makeRequest(
            method: "GET",
            path: "/schema/\(Self.encodePathComponent(mod))",
            query: query
        )
        let (data, _) = try await execute(request)
        return try decodeLogged(SchemaResponse.self, from: data, request: request)
    }

    public func i18n(lang: String) async throws -> [String: JSONValue] {
        let request = try makeRequest(method: "GET", path: "/i18n/\(Self.encodePathComponent(lang))")
        let (data, _) = try await execute(request)
        return try decodeLogged([String: JSONValue].self, from: data, request: request)
    }

    // MARK: Config

    public func getConfig(instance: String) async throws -> InstanceConfigResponse {
        let request = try makeRequest(
            method: "GET",
            path: "/instances/\(Self.encodePathComponent(instance))/config"
        )
        let (data, http) = try await execute(request)
        let config = try decodeLogged([String: JSONValue].self, from: data, request: request)
        let readOnly = (http.value(forHTTPHeaderField: "X-Alas-Read-Only") ?? "").lowercased() == "true"
        let mod = http.value(forHTTPHeaderField: "X-Alas-Mod")
        return InstanceConfigResponse(config: config, readOnly: readOnly, mod: mod)
    }

    public func patchConfig(instance: String, values: [String: JSONValue]) async throws -> ConfigPatchResponse {
        let body = try encode(ConfigPatchRequest(value: values))
        let request = try makeRequest(
            method: "PATCH",
            path: "/instances/\(Self.encodePathComponent(instance))/config",
            body: body
        )
        let (data, _) = try await execute(request)
        return try decodeLogged(ConfigPatchResponse.self, from: data, request: request)
    }

    // MARK: Notify

    public func notify(title: String = "", content: String, instance: String? = nil) async throws -> NotifyResponse {
        let body = try encode(NotifyRequest(title: title, content: content, instance: instance))
        let request = try makeRequest(method: "POST", path: "/notify", body: body)
        let (data, _) = try await execute(request)
        return try decodeLogged(NotifyResponse.self, from: data, request: request)
    }

    // MARK: SSE events

    /// Long-lived SSE stream with cursor reconnect (`Last-Event-ID`),
    /// exponential backoff and offline state reporting. Cancelling the
    /// consuming task terminates the stream.
    public func events(
        lastEventID: String? = nil,
        policy: SSEReconnectPolicy = .default
    ) -> AsyncStream<BridgeStreamUpdate> {
        let baseURL = self.baseURL
        let token = self.token
        let sessionBox = self.sessionBox
        let shellLog = self.shellLog
        return AsyncStream { continuation in
            let task = Task {
                await Self.runEventLoop(
                    baseURL: baseURL,
                    token: token,
                    sessionBox: sessionBox,
                    shellLog: shellLog,
                    initialCursor: lastEventID,
                    policy: policy,
                    emit: { continuation.yield($0) }
                )
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    fileprivate nonisolated static func runEventLoop(
        baseURL: URL,
        token: String,
        sessionBox: SessionBox,
        shellLog: ShellLog,
        initialCursor: String?,
        policy: SSEReconnectPolicy,
        emit: @Sendable (BridgeStreamUpdate) -> Void
    ) async {
        var reconnect = SSEReconnectState(policy: policy, lastEventID: initialCursor)
        var hasConnected = false
        let portText = "\(baseURL.port ?? 0)"

        while !Task.isCancelled {
            emit(.connection(.connecting))

            do {
                guard let url = URL(string: baseURL.absoluteString + apiPrefix + "/events") else {
                    shellLog.error(.sse, "bridge sse invalid events url", fields: ["port": portText])
                    emit(.connection(.offline(reason: "invalid events URL")))
                    return
                }
                var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 3600)
                request.httpMethod = "GET"
                request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
                request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
                request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
                if let cursor = reconnect.lastEventID, !cursor.isEmpty {
                    request.setValue(cursor, forHTTPHeaderField: "Last-Event-ID")
                }

                let (bytes, response) = try await sessionBox.session.bytes(for: request)
                guard let http = response as? HTTPURLResponse else {
                    throw BridgeClientError.invalidResponse
                }
                if http.statusCode == 401 {
                    shellLog.warning(.sse, "bridge sse unauthorized", fields: [
                        "port": portText,
                        "status": "\(http.statusCode)",
                    ])
                    emit(.connection(.offline(reason: "unauthorized (session token rejected)")))
                    return
                }
                guard http.statusCode == 200 else {
                    throw BridgeClientError.http(status: http.statusCode, detail: nil)
                }

                let priorAttempts = reconnect.attempt
                let recovered = hasConnected
                emit(.connection(.connected))
                reconnect.connectionSucceeded()
                hasConnected = true
                if recovered {
                    shellLog.info(.sse, "bridge sse reconnected", fields: [
                        "port": portText,
                        "attempts": "\(priorAttempts)",
                    ])
                } else {
                    shellLog.info(.sse, "bridge sse connected", fields: ["port": portText])
                }

                var parser = SSEParser()
                var chunk = Data()
                for try await byte in bytes {
                    try Task.checkCancellation()
                    chunk.append(byte)
                    if byte == 0x0A {
                        for event in parser.feed(chunk) {
                            reconnect.recordEvent(id: event.id)
                            emit(.event(event))
                        }
                        chunk.removeAll(keepingCapacity: true)
                    }
                }
                // Stream ended (server closed). Flush any trailing bytes and treat as disconnect.
                for event in parser.feed(chunk) {
                    reconnect.recordEvent(id: event.id)
                    emit(.event(event))
                }
                throw URLError(.networkConnectionLost)
            } catch is CancellationError {
                shellLog.debug(.sse, "bridge sse loop cancelled", fields: ["port": portText])
                return
            } catch {
                if Task.isCancelled { return }
                let reason: String
                if let clientError = error as? BridgeClientError {
                    reason = clientError.localizedDescription
                } else if let urlError = error as? URLError {
                    if urlError.code == .cancelled { return }
                    reason = urlError.localizedDescription
                } else {
                    reason = "\(error)"
                }
                let failedAttempt = reconnect.attempt + 1
                shellLog.warning(.sse, "bridge sse disconnected", fields: [
                    "port": portText,
                    "attempt": "\(failedAttempt)",
                    "reason": reason,
                ])
                emit(.connection(.offline(reason: reason)))
                guard let delay = reconnect.connectionFailed() else {
                    shellLog.error(.sse, "bridge sse reconnect exhausted", fields: [
                        "port": portText,
                        "attempts": "\(failedAttempt)",
                        "reason": reason,
                    ])
                    return
                }
                let delayMs = Int((delay * 1000).rounded())
                shellLog.info(.sse, "bridge sse reconnecting", fields: [
                    "port": portText,
                    "attempt": "\(reconnect.attempt)",
                    "delay_ms": "\(delayMs)",
                ])
                emit(.connection(.reconnecting(attempt: reconnect.attempt, delay: delay)))
                let nanos = UInt64(max(0, delay) * 1_000_000_000)
                do {
                    try await Task.sleep(nanoseconds: nanos)
                } catch {
                    return
                }
            }
        }
    }

    // MARK: Plumbing

    private func makeRequest(
        method: String,
        path: String,
        query: [URLQueryItem] = [],
        body: Data? = nil
    ) throws -> URLRequest {
        let fullString = baseURL.absoluteString + Self.apiPrefix + path
        guard var components = URLComponents(string: fullString) else {
            throw BridgeClientError.invalidURL(fullString)
        }
        if !query.isEmpty {
            components.queryItems = query
        }
        guard let url = components.url else {
            throw BridgeClientError.invalidURL(fullString)
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.httpMethod = method
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return request
    }

    private func execute(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let target = Self.describe(request)
        let startedAt = Date()
        do {
            let (data, response) = try await sessionBox.session.data(for: request)
            let elapsed = Self.elapsedMs(since: startedAt)
            guard let http = response as? HTTPURLResponse else {
                shellLog.error(.bridge, "bridge http invalid response", fields: [
                    "method": target.method,
                    "path": target.path,
                    "duration_ms": "\(elapsed)",
                ])
                throw BridgeClientError.invalidResponse
            }
            guard (200..<300).contains(http.statusCode) else {
                let detail = Self.errorDetail(from: data)
                if http.statusCode == 401 {
                    shellLog.warning(.bridge, "bridge http unauthorized", fields: [
                        "method": target.method,
                        "path": target.path,
                        "status": "\(http.statusCode)",
                        "duration_ms": "\(elapsed)",
                    ])
                    throw BridgeClientError.unauthorized(detail: detail)
                }
                shellLog.error(.bridge, "bridge http failed", fields: [
                    "method": target.method,
                    "path": target.path,
                    "status": "\(http.statusCode)",
                    "duration_ms": "\(elapsed)",
                    "detail": detail ?? "",
                ])
                throw BridgeClientError.http(status: http.statusCode, detail: detail)
            }
            shellLog.debug(.bridge, "bridge http", fields: [
                "method": target.method,
                "path": target.path,
                "status": "\(http.statusCode)",
                "duration_ms": "\(elapsed)",
            ])
            return (data, http)
        } catch let error as BridgeClientError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError {
            if error.code == .cancelled { throw CancellationError() }
            shellLog.warning(.bridge, "bridge http transport error", fields: [
                "method": target.method,
                "path": target.path,
                "error": error.localizedDescription,
            ])
            throw BridgeClientError.transport(error.localizedDescription)
        } catch {
            shellLog.warning(.bridge, "bridge http transport error", fields: [
                "method": target.method,
                "path": target.path,
                "error": "\(error)",
            ])
            throw BridgeClientError.transport("\(error)")
        }
    }

    private static func elapsedMs(since start: Date) -> Int {
        Int((Date().timeIntervalSince(start) * 1000).rounded())
    }

    private func encode<T: Encodable>(_ value: T) throws -> Data {
        do {
            return try JSONEncoder().encode(value)
        } catch {
            throw BridgeClientError.encoding("\(error)")
        }
    }

    private func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        let payload = data
        do {
            return try JSONDecoder().decode(type, from: payload)
        } catch {
            throw BridgeClientError.decoding("\(error)")
        }
    }

    private func decodeLogged<T: Decodable>(_ type: T.Type, from data: Data, request: URLRequest) throws -> T {
        do {
            let payload = data
            return try self.decode(type, from: payload)
        } catch {
            let target = Self.describe(request)
            shellLog.error(.bridge, "bridge decode failed", fields: [
                "method": target.method,
                "path": target.path,
                "error": "\(error)",
            ])
            throw error
        }
    }

    static func errorDetail(from payload: Data) -> String? {
        if let decoded = try? JSONDecoder().decode(APIErrorResponse.self, from: payload) {
            if let detail = decoded.detail, !detail.isEmpty { return detail }
            if let errors = decoded.errors { return "\(errors)" }
        }
        let raw = String(decoding: payload, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        if raw.isEmpty { return nil }
        return String(raw.prefix(500))
    }

    private static func describe(_ request: URLRequest) -> (method: String, path: String) {
        let method = request.httpMethod ?? "GET"
        let path = request.url?.path ?? "<unknown>"
        return (method, path)
    }

    static func encodePathComponent(_ value: String) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/?#%")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }
}
