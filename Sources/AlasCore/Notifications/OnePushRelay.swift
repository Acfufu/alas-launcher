import Foundation

// MARK: - OnePush configuration probe

/// Mirrors the bridge's unconfigured-channel detection (routers/notify.py):
/// last `provider: <value>` line, comment/quote stripped, unset values
/// (`""`, `null`, `none`, `~`) mean no channel is configured.
public enum OnePushConfig {
    private static let providerRegex: NSRegularExpression = {
        // swiftlint:disable:next force_try
        try! NSRegularExpression(pattern: #"^\s*provider\s*:\s*(.*?)\s*$"#, options: [.anchorsMatchLines])
    }()

    public static func isConfigured(_ text: String?) -> Bool {
        guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return false
        }
        let nsText = text as NSString
        let range = NSRange(location: 0, length: nsText.length)
        let matches = providerRegex.matches(in: text, options: [], range: range)
        guard let last = matches.last else { return false }
        let groupRange = last.range(at: 1)
        guard groupRange.location != NSNotFound else { return false }
        var value = nsText.substring(with: groupRange).trimmingCharacters(in: .whitespacesAndNewlines)
        if let hash = value.firstIndex(of: "#") {
            value = String(value[..<hash])
        }
        value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        value = trimQuotes(value)
        value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowered = value.lowercased()
        return !["", "null", "none", "~"].contains(lowered)
    }

    private static func trimQuotes(_ value: String) -> String {
        var characters = Array(value)
        while let first = characters.first, first == "\"" || first == "'" {
            characters.removeFirst()
        }
        while let last = characters.last, last == "\"" || last == "'" {
            characters.removeLast()
        }
        return String(characters)
    }
}

// MARK: - Relay payload

/// Wire payload for the bridge relay endpoint (`POST /api/v1/notify`).
public struct OnePushRelayPayload: Sendable, Equatable, Codable {
    public static let endpointPath = "/api/v1/notify"
    public static let httpMethod = "POST"

    public let title: String
    public let content: String
    public let instance: String?

    public init(title: String = NotificationIntent.defaultTitle, content: String, instance: String? = nil) {
        self.title = title
        self.content = content
        self.instance = instance
    }

    public init(intent: NotificationIntent, instance: String? = nil) {
        self.title = intent.title
        self.content = intent.body
        self.instance = instance
    }

    public var request: NotifyRequest {
        NotifyRequest(title: title, content: content, instance: instance)
    }

    /// JSON body matching `NotifyRequest` (`title`, `content`, optional `instance`).
    public func encodedBody() throws -> Data {
        try JSONEncoder().encode(request)
    }
}

/// Stateless payload builder helpers.
public enum OnePushRelay {
    public static let endpointPath = OnePushRelayPayload.endpointPath

    public static func payload(for intent: NotificationIntent, instance: String? = nil) -> OnePushRelayPayload {
        OnePushRelayPayload(intent: intent, instance: instance)
    }

    public static func payloads(
        for intents: [NotificationIntent],
        instance: String? = nil
    ) -> [OnePushRelayPayload] {
        intents.map { OnePushRelayPayload(intent: $0, instance: instance) }
    }
}

// MARK: - Delivery protocol & outcome

/// Injectable relay transport (the app wiring can pass a `BridgeClient`,
/// which conforms below, or a fake in tests).
public protocol OnePushRelaySending: Sendable {
    func sendRelay(_ request: NotifyRequest) async throws -> NotifyResponse
}

extension BridgeClient: OnePushRelaySending {
    public func sendRelay(_ request: NotifyRequest) async throws -> NotifyResponse {
        try await notify(title: request.title, content: request.content, instance: request.instance)
    }
}

public struct OnePushSendResult: Sendable, Equatable {
    public let pushed: Bool
    public let configured: Bool
    public let instance: String?

    public init(pushed: Bool, configured: Bool, instance: String? = nil) {
        self.pushed = pushed
        self.configured = configured
        self.instance = instance
    }
}

/// Honest per-intent outcome. Local skip outcomes never contact the bridge
/// and report `ok == true, pushed == false, configured == false` (the same
/// contract as the bridge's unconfigured response), never a fake success.
public enum OnePushRelayOutcome: Sendable, Equatable {
    /// Master switch or `notifyOnepush` disabled.
    case skippedDisabled
    /// Empty / `provider: null` OnePush config — honest no-op.
    case skippedUnconfigured
    /// Empty notification body (the bridge rejects it with HTTP 400).
    case skippedEmptyContent
    /// Bridge answered; carry its `pushed` / `configured` flags verbatim.
    case sent(OnePushSendResult)
    /// Transport error or missing relay client.
    case failed(String)

    public var ok: Bool {
        switch self {
        case .skippedDisabled, .skippedUnconfigured, .skippedEmptyContent, .sent:
            return true
        case .failed:
            return false
        }
    }

    public var pushed: Bool {
        if case .sent(let result) = self { return result.pushed }
        return false
    }

    public var configured: Bool {
        if case .sent(let result) = self { return result.configured }
        return false
    }
}

public struct OnePushRelayDelivery: Sendable, Equatable {
    public let payload: OnePushRelayPayload
    public let outcome: OnePushRelayOutcome

    public init(payload: OnePushRelayPayload, outcome: OnePushRelayOutcome) {
        self.payload = payload
        self.outcome = outcome
    }
}

// MARK: - Presenter protocol

/// Injectable local-notification presenter (wraps
/// `UNUserNotificationCenter` in the app layer, a recording fake in tests).
public protocol NotificationPresenting: Sendable {
    func present(_ intent: NotificationIntent) async
}
