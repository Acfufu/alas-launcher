import Foundation

// MARK: - Instance name validation

/// Client-side mirror of the bridge's instance-name validation
/// (`bridge/alas_bridge/paths.py: validate_instance_name`).
///
/// Pure so the UI can show immediate hints while the server stays the single
/// authoritative validator. The rules are intentionally identical:
///
/// * empty name rejected;
/// * leading/trailing whitespace rejected (callers that mimic the bridge's
///   `body.name.strip()` should trim first, exactly like the router does);
/// * `\ / : * ? " < > |` and control characters (`0x00-0x1F`, `0x7F`)
///   rejected;
/// * `.`, `..`, leading `.` or embedded `..` rejected (path traversal);
/// * `template` / `template*` rejected (reserved template instances);
/// * dotted names rejected (`<name>.<mod>` file layout collision);
/// * names longer than 64 characters rejected.
public enum InstanceNameValidator {
    public static let maxNameLength = 64
    public static let reservedPrefix = "template"
    public static let invalidCharacters = "\\/:*?\"<>|"

    /// Human-readable legal-character hint for the create/rename UI.
    public static let legalCharactersHint =
        "Use letters, digits, CJK characters, spaces, - or _. "
        + "Forbidden: \\ / : * ? \" < > | . and control characters. "
        + "Max 64 characters; names starting with \"template\" are reserved."

    /// Structured validation result so the UI can localize its own message
    /// while the English text remains the canonical core-produced string.
    public enum Issue: Equatable, Sendable {
        case empty
        case surroundingWhitespace
        case invalidCharacter(String)
        case invalidName(String)
        case reserved
        case tooLong

        public var message: String {
            switch self {
            case .empty:
                return "Empty name"
            case .surroundingWhitespace:
                return "Name must not have leading or trailing whitespace"
            case .invalidCharacter(let name):
                return "Invalid characters in name: \(name)"
            case .invalidName(let name):
                return "Invalid instance name: \(name)"
            case .reserved:
                return "Reserved name: template"
            case .tooLong:
                return "Name too long (max \(InstanceNameValidator.maxNameLength) characters)"
            }
        }
    }

    /// Returns the first rule `name` violates, or `nil` when valid.
    public static func issue(in name: String) -> Issue? {
        if name.isEmpty { return .empty }
        if name != name.trimmingCharacters(in: .whitespacesAndNewlines) {
            return .surroundingWhitespace
        }
        if containsInvalidCharacter(name) { return .invalidCharacter(name) }
        if name == "." || name == ".." || name.hasPrefix(".") || name.contains("..") {
            return .invalidName(name)
        }
        if isTemplateName(name) { return .reserved }
        if name.contains(".") { return .invalidCharacter(name) }
        if name.unicodeScalars.count > maxNameLength { return .tooLong }
        return nil
    }

    /// Returns an error message when `name` is not legal, or `nil` when valid.
    public static func validate(_ name: String) -> String? {
        issue(in: name)?.message
    }

    /// `template` and every `template*` name are reserved/read-only.
    public static func isTemplateName(_ name: String) -> Bool {
        name == reservedPrefix || name.hasPrefix(reservedPrefix)
    }

    /// Whether the instance is hard-protected (cannot be renamed/deleted).
    public static func isProtected(_ name: String) -> Bool {
        isTemplateName(name)
    }

    /// Strip surrounding whitespace exactly like the bridge router does before
    /// calling `validate_instance_name`.
    public static func normalized(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func containsInvalidCharacter(_ name: String) -> Bool {
        let invalid = Set(invalidCharacters.unicodeScalars)
        for scalar in name.unicodeScalars {
            if invalid.contains(scalar) { return true }
            if scalar.value <= 0x1F || scalar.value == 0x7F { return true }
        }
        return false
    }
}

// MARK: - MCP client configuration

/// Builds the JSON snippet users paste into their MCP client to launch the
/// bundled stdio server (`Resources/mcp/mcp_server.py`) against this
/// profile's `state/runtime.json`.
///
/// The server is stdlib-only Python, re-reads `runtime.json` on every call
/// (port/token rotation is picked up without restarting) and speaks JSON-RPC
/// over stdio. The app bundle path (`/Applications/AlasDev.app/...`) and the
/// runtime file path are stable across rebuilds, so the snippet keeps working
/// after updates.
public enum MCPClientConfig {
    public static let serverName = "alas"
    public static let pythonExecutable = "python3"

    /// Deterministic, pretty-printed MCP client configuration JSON.
    public static func configurationJSON(
        serverPath: String,
        runtimeJSONPath: String,
        pythonExecutable: String = MCPClientConfig.pythonExecutable,
        serverName: String = MCPClientConfig.serverName
    ) -> String {
        let server: JSONValue = .object([
            "command": .string(pythonExecutable),
            "args": .array([
                .string(serverPath),
                .string("--runtime-json"),
                .string(runtimeJSONPath),
            ]),
        ])
        let root: JSONValue = .object([
            "mcpServers": .object([serverName: server]),
        ])
        return encodePretty(root)
    }

    /// Sorted-key pretty JSON so the copied text is byte-stable.
    public static func encodePretty(_ value: JSONValue) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(value),
              let text = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return text
    }
}
