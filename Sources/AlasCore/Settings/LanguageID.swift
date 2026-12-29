import Foundation

/// Stored shell language IDs (`zh-CN`, `zh-TW`, `en-US`, `ja-JP`) and their
/// mapping to Apple locale identifiers for String Catalog lookup.
public enum LanguageID {
    public static let supported: [String] = ["zh-CN", "zh-TW", "en-US", "ja-JP"]
    public static let fallback = "zh-CN"

    /// Apple locale identifier used by `Localizable.xcstrings` for a stored ID.
    public static func catalogLocaleIdentifier(for id: String) -> String {
        switch id {
        case "zh-TW": return "zh-Hant-TW"
        case "en-US": return "en"
        case "ja-JP": return "ja"
        default: return "zh-Hans"
        }
    }

    public static func catalogLocale(for id: String) -> Locale {
        Locale(identifier: catalogLocaleIdentifier(for: id))
    }

    /// Resolves the effective stored ID: an explicit supported ID wins;
    /// `nil` = Follow System (first supported language in `preferredLanguages`,
    /// else `zh-CN`); an unknown stored tag falls back to `zh-CN`.
    public static func resolveID(stored: String?, preferredLanguages: [String]) -> String {
        if let stored {
            return supported.contains(stored) ? stored : fallback
        }
        for tag in preferredLanguages {
            if let matched = id(forPreferredTag: tag) { return matched }
        }
        return fallback
    }

    /// Maps a BCP-47 preferred-language tag (`zh-Hans-CN`, `zh-TW`, `en-GB`,
    /// `ja`, …) to a supported stored ID.
    public static func id(forPreferredTag tag: String) -> String? {
        let lower = tag.lowercased().replacingOccurrences(of: "_", with: "-")
        let parts = lower.split(separator: "-").map(String.init)
        guard let first = parts.first else { return nil }
        switch first {
        case "zh":
            if parts.contains("hant") || parts.contains("tw") || parts.contains("hk") || parts.contains("mo") {
                return "zh-TW"
            }
            return "zh-CN"
        case "en":
            return "en-US"
        case "ja":
            return "ja-JP"
        default:
            return nil
        }
    }
}
