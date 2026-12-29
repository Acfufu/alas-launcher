import Foundation
import AlasCore

extension JSONValue {
    var objectValue: [String: JSONValue]? {
        if case .object(let value) = self { return value }
        return nil
    }

    var arrayValue: [JSONValue]? {
        if case .array(let value) = self { return value }
        return nil
    }

    var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    var boolValue: Bool? {
        switch self {
        case .bool(let value): return value
        case .int(let value): return value != 0
        case .string(let value):
            switch value.lowercased() {
            case "true", "on", "yes", "1": return true
            case "false", "off", "no", "0": return false
            default: return nil
            }
        default: return nil
        }
    }

    var intValue: Int? {
        switch self {
        case .int(let value): return value
        case .double(let value): return Int(exactly: value.rounded()) ?? Int(value)
        case .string(let value): return Int(value.trimmingCharacters(in: .whitespacesAndNewlines))
        case .bool(let value): return value ? 1 : 0
        default: return nil
        }
    }

    var doubleValue: Double? {
        switch self {
        case .double(let value): return value
        case .int(let value): return Double(value)
        case .string(let value): return Double(value.trimmingCharacters(in: .whitespacesAndNewlines))
        default: return nil
        }
    }

    var isNull: Bool {
        if case .null = self { return true }
        return false
    }

    subscript(key: String) -> JSONValue? {
        if case .object(let value) = self { return value[key] }
        return nil
    }

    var displayText: String {
        displayText(locale: .current)
    }

    /// Localized summary for shell display. Pass the SwiftUI environment
    /// locale at view call sites so collection placeholders follow the
    /// selected shell language.
    func displayText(locale: Locale) -> String {
        switch self {
        case .null: return ""
        case .bool(let value): return value ? "true" : "false"
        case .int(let value): return String(value)
        case .double(let value):
            if value.rounded() == value, abs(value) < 1e15 {
                return String(format: "%.1f", value)
            }
            return String(value)
        case .string(let value): return value
        case .array(let value): return String(localized: LocalizedStringResource("[\(value.count) items]", locale: locale))
        case .object(let value): return String(localized: LocalizedStringResource("{\(value.count) keys}", locale: locale))
        }
    }
}

/// Small shared UI helpers.
enum UIFormat {
    static func shaShort(_ sha: String?, length: Int = 12) -> String {
        guard let sha, !sha.isEmpty else { return "—" }
        return String(sha.prefix(length))
    }

    static func timestamp(_ date: Date?) -> String {
        guard let date else { return "—" }
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .medium
        return formatter.string(from: date)
    }
}
