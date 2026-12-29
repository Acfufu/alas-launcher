import XCTest
@testable import AlasCore

final class LanguageIDTests: XCTestCase {
    func testCatalogLocaleMapping() {
        XCTAssertEqual(LanguageID.catalogLocaleIdentifier(for: "zh-CN"), "zh-Hans")
        XCTAssertEqual(LanguageID.catalogLocaleIdentifier(for: "zh-TW"), "zh-Hant-TW")
        XCTAssertEqual(LanguageID.catalogLocaleIdentifier(for: "en-US"), "en")
        XCTAssertEqual(LanguageID.catalogLocaleIdentifier(for: "ja-JP"), "ja")
        XCTAssertEqual(LanguageID.catalogLocale(for: "zh-CN").identifier, "zh-Hans")
        XCTAssertEqual(LanguageID.catalogLocale(for: "ja-JP").identifier, "ja")
    }

    func testExplicitStoredLanguageWins() {
        XCTAssertEqual(
            LanguageID.resolveID(stored: "ja-JP", preferredLanguages: ["en-US", "zh-Hans-CN"]),
            "ja-JP"
        )
        XCTAssertEqual(
            LanguageID.resolveID(stored: "zh-TW", preferredLanguages: ["en-US"]),
            "zh-TW"
        )
    }

    func testUnknownStoredLanguageFallsBack() {
        XCTAssertEqual(
            LanguageID.resolveID(stored: "fr-FR", preferredLanguages: ["en-US"]),
            "zh-CN"
        )
        XCTAssertEqual(
            LanguageID.resolveID(stored: "", preferredLanguages: ["ja-JP"]),
            "zh-CN"
        )
    }

    func testFollowSystemUsesFirstSupportedPreferredLanguage() {
        XCTAssertEqual(
            LanguageID.resolveID(stored: nil, preferredLanguages: ["fr-FR", "ja-JP", "en-US"]),
            "ja-JP"
        )
        XCTAssertEqual(
            LanguageID.resolveID(stored: nil, preferredLanguages: ["en-GB", "zh-Hans"]),
            "en-US"
        )
        XCTAssertEqual(
            LanguageID.resolveID(stored: nil, preferredLanguages: ["zh-Hans-CN", "en-US"]),
            "zh-CN"
        )
        XCTAssertEqual(
            LanguageID.resolveID(stored: nil, preferredLanguages: ["zh-Hant-TW", "zh-Hans-CN"]),
            "zh-TW"
        )
        XCTAssertEqual(
            LanguageID.resolveID(stored: nil, preferredLanguages: ["zh-HK"]),
            "zh-TW"
        )
        XCTAssertEqual(
            LanguageID.resolveID(stored: nil, preferredLanguages: ["zh"]),
            "zh-CN"
        )
    }

    func testFollowSystemFallsBackWhenNothingSupported() {
        XCTAssertEqual(
            LanguageID.resolveID(stored: nil, preferredLanguages: ["de-DE", "fr-FR"]),
            "zh-CN"
        )
        XCTAssertEqual(
            LanguageID.resolveID(stored: nil, preferredLanguages: []),
            "zh-CN"
        )
    }

    func testSupportedSetIsComplete() {
        XCTAssertEqual(LanguageID.supported, ["zh-CN", "zh-TW", "en-US", "ja-JP"])
        for id in LanguageID.supported {
            XCTAssertEqual(LanguageID.resolveID(stored: id, preferredLanguages: []), id)
        }
    }
}
