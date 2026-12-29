import Foundation
import XCTest
@testable import AlasCore

private final class StubRegistry: @unchecked Sendable {
    static let shared = StubRegistry()

    private let lock = NSLock()
    private var routes: [String: (status: Int, body: String)] = [:]

    func set(_ routes: [String: (status: Int, body: String)]) {
        lock.lock()
        self.routes = routes
        lock.unlock()
    }

    func response(for path: String) -> (status: Int, body: String) {
        lock.lock()
        defer { lock.unlock() }
        return routes[path] ?? (404, #"{"detail":"not found"}"#)
    }
}

private final class StubURLProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let path = request.url?.path ?? ""
        let route = StubRegistry.shared.response(for: path)
        let response = HTTPURLResponse(
            url: request.url ?? URL(string: "http://127.0.0.1:9")!,
            statusCode: route.status,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(route.body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

final class BridgeClientLoggingTests: XCTestCase {
    private func makeStubSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        return URLSession(configuration: configuration)
    }

    func testHTTPAndDecodeLoggingRedactsToken() async throws {
        let workspace = try TestWorkspace(label: "client-http-log")
        let logURL = workspace.root.appendingPathComponent("shell.log")
        let shellLog = ShellLog(fileURL: logURL, level: .debug, subsystem: nil)
        let token = "test-token-12345"
        StubRegistry.shared.set([
            "/api/v1/health": (200, #"{"status":"ok","version":"0.1.0"}"#),
            "/api/v1/instances": (500, #"{"detail":"boom"}"#),
            "/api/v1/schema/alas": (401, #"{"detail":"bad token"}"#),
            "/api/v1/i18n/zh-CN": (200, "not json"),
        ])
        let client = BridgeClient(
            baseURL: URL(string: "http://127.0.0.1:9")!,
            token: token,
            session: makeStubSession(),
            shellLog: shellLog
        )

        let health = try await client.health()
        XCTAssertEqual(health.status, "ok")

        do {
            _ = try await client.listInstances()
            XCTFail("expected http error")
        } catch let error as BridgeClientError {
            guard case .http(let status, let detail) = error else {
                XCTFail("unexpected \(error)")
                return
            }
            XCTAssertEqual(status, 500)
            XCTAssertEqual(detail, "boom")
        }

        do {
            _ = try await client.schema()
            XCTFail("expected unauthorized")
        } catch let error as BridgeClientError {
            guard case .unauthorized = error else {
                XCTFail("unexpected \(error)")
                return
            }
        }

        do {
            _ = try await client.i18n(lang: "zh-CN")
            XCTFail("expected decoding error")
        } catch let error as BridgeClientError {
            guard case .decoding = error else {
                XCTFail("unexpected \(error)")
                return
            }
        }

        let log = try readText(logURL)
        XCTAssertTrue(
            log.contains("DEBUG  bridge  bridge http duration_ms="),
            "log: \(log)"
        )
        XCTAssertTrue(
            log.contains("method=GET path=/api/v1/health status=200"),
            "log: \(log)"
        )
        XCTAssertTrue(
            log.contains("ERROR  bridge  bridge http failed detail=boom duration_ms="),
            "log: \(log)"
        )
        XCTAssertTrue(
            log.contains("method=GET path=/api/v1/instances status=500"),
            "log: \(log)"
        )
        XCTAssertTrue(
            log.contains("WARNING  bridge  bridge http unauthorized duration_ms="),
            "log: \(log)"
        )
        XCTAssertTrue(
            log.contains("method=GET path=/api/v1/schema/alas status=401"),
            "log: \(log)"
        )
        XCTAssertTrue(
            log.contains("ERROR  bridge  bridge decode failed error="),
            "log: \(log)"
        )
        XCTAssertTrue(
            log.contains("method=GET path=/api/v1/i18n/zh-CN"),
            "log: \(log)"
        )
        XCTAssertFalse(log.contains(token), "token leaked into shell.log: \(log)")
        XCTAssertFalse(log.contains("Bearer"), "authorization leaked into shell.log: \(log)")
    }

    func testSSEOfflineLogsDisconnectReconnectAndExhaustion() async throws {
        let workspace = try TestWorkspace(label: "client-sse-log")
        let logURL = workspace.root.appendingPathComponent("shell.log")
        let shellLog = ShellLog(fileURL: logURL, level: .debug, subsystem: nil)
        let closedPort = try TestRuntime.freePort()
        let token = "test-token-12345"
        let client = BridgeClient(
            port: closedPort,
            token: token,
            session: BridgeClient.makeSession(),
            shellLog: shellLog
        )
        let policy = SSEReconnectPolicy(initialDelay: 0.01, maxDelay: 0.02, multiplier: 1, maxAttempts: 1)

        var sawOffline = false
        var sawReconnecting = false
        for await update in client.events(policy: policy) {
            if case .connection(let state) = update {
                if case .offline = state { sawOffline = true }
                if case .reconnecting = state { sawReconnecting = true }
            }
        }

        XCTAssertTrue(sawOffline, "expected offline state")
        XCTAssertTrue(sawReconnecting, "expected reconnecting state")
        let log = try readText(logURL)
        XCTAssertTrue(
            log.contains("WARNING  sse  bridge sse disconnected attempt=1 port=\(closedPort) reason="),
            "log: \(log)"
        )
        XCTAssertTrue(
            log.contains("INFO  sse  bridge sse reconnecting attempt=1 delay_ms=10 port=\(closedPort)"),
            "log: \(log)"
        )
        XCTAssertTrue(
            log.contains("ERROR  sse  bridge sse reconnect exhausted attempts=2 port=\(closedPort) reason="),
            "log: \(log)"
        )
        XCTAssertFalse(log.contains(token), "token leaked into shell.log: \(log)")
        XCTAssertFalse(log.contains("Bearer"), "authorization leaked into shell.log: \(log)")
    }
}
