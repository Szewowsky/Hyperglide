import Foundation
import XCTest
@testable import GlideCore

final class LocalizationTests: XCTestCase {

    override func tearDown() {
        L10n.setSelection(.system)
        super.tearDown()
    }

    func testInterfaceLanguageSystemResolutionAndFallback() {
        XCTAssertEqual(InterfaceLanguage.system.resolved(preferredLanguages: ["pl-PL", "en-US"]), .polish)
        XCTAssertEqual(InterfaceLanguage.system.resolved(preferredLanguages: ["pl"]), .polish)
        XCTAssertEqual(InterfaceLanguage.system.resolved(preferredLanguages: ["fr-FR", "pl-PL"]), .polish)

        XCTAssertEqual(InterfaceLanguage.system.resolved(preferredLanguages: ["en-US", "pl-PL"]), .english)
        XCTAssertEqual(InterfaceLanguage.system.resolved(preferredLanguages: ["de-DE"]), .english)
        XCTAssertEqual(InterfaceLanguage.system.resolved(preferredLanguages: ["ja-JP", "es-ES"]), .english)
        XCTAssertEqual(InterfaceLanguage.system.resolved(preferredLanguages: []), .english)

        XCTAssertEqual(InterfaceLanguage.polish.resolved(preferredLanguages: ["en-US"]), .polish)
        XCTAssertEqual(InterfaceLanguage.english.resolved(preferredLanguages: ["pl-PL"]), .english)
    }

    func testStorageValueRoundTrip() {
        XCTAssertEqual(InterfaceLanguage.from(storageValue: nil), .system)
        XCTAssertEqual(InterfaceLanguage.from(storageValue: ""), .system)
        XCTAssertEqual(InterfaceLanguage.from(storageValue: "system"), .system)
        XCTAssertEqual(InterfaceLanguage.from(storageValue: "pl"), .polish)
        XCTAssertEqual(InterfaceLanguage.from(storageValue: "en"), .english)
        XCTAssertEqual(InterfaceLanguage.from(storageValue: "de"), .system)
    }

    func testStringTablesLoadWithCompleteKeyAndPlaceholderParity() throws {
        let root = repositoryRoot()
        let enTable = L10n.stringTable(for: .english)
        let plTable = L10n.stringTable(for: .polish)

        XCTAssertFalse(enTable.isEmpty)
        XCTAssertEqual(Set(enTable.keys), Set(plTable.keys),
                       "Missing in PL: \(Set(enTable.keys).subtracting(plTable.keys).sorted()); Extra in PL: \(Set(plTable.keys).subtracting(enTable.keys).sorted())")

        // Also validate the on-disk .strings files parse cleanly as UTF-8 property lists.
        for lang in ["en", "pl"] {
            let url = root.appendingPathComponent("Sources/GlideCore/Resources/\(lang).lproj/Localizable.strings")
            let data = try Data(contentsOf: url)
            let plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: String]
            let parsed = try XCTUnwrap(plist, "Failed to parse \(url.path)")
            XCTAssertEqual(parsed.count, enTable.count, "\(lang).lproj key count mismatch")
        }

        let standaloneGlide = try NSRegularExpression(pattern: #"\bGlide\b"#)
        for key in enTable.keys.sorted() {
            let enValue = try XCTUnwrap(enTable[key])
            let plValue = try XCTUnwrap(plTable[key])
            XCTAssertFalse(enValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "Empty EN value for \(key)")
            XCTAssertFalse(plValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "Empty PL value for \(key)")
            XCTAssertEqual(placeholderCount(in: enValue), placeholderCount(in: plValue), "Placeholder mismatch for \(key)")

            let enRange = NSRange(enValue.startIndex..<enValue.endIndex, in: enValue)
            let plRange = NSRange(plValue.startIndex..<plValue.endIndex, in: plValue)
            XCTAssertNil(standaloneGlide.firstMatch(in: enValue, range: enRange), "Standalone product name leak in EN key \(key)")
            XCTAssertNil(standaloneGlide.firstMatch(in: plValue, range: plRange), "Standalone product name leak in PL key \(key)")
        }
    }

    func testAllStaticLocalizationKeysInSourcesExistInBothTables() throws {
        let root = repositoryRoot()
        let enTable = L10n.stringTable(for: .english)
        let plTable = L10n.stringTable(for: .polish)

        let pattern = try NSRegularExpression(pattern: #"\b(?:L10n|l10n)\.(?:tr|format)\(\s*"([^"]+)""#)
        var referencedKeys = Set<String>()

        for dir in ["Sources/GlideCore", "Sources/Glide"] {
            let base = root.appendingPathComponent(dir)
            let enumerator = FileManager.default.enumerator(at: base, includingPropertiesForKeys: nil)
            while let url = enumerator?.nextObject() as? URL {
                guard url.pathExtension == "swift" else { continue }
                let source = try String(contentsOf: url, encoding: .utf8)
                let range = NSRange(source.startIndex..<source.endIndex, in: source)
                for match in pattern.matches(in: source, range: range) {
                    if let keyRange = Range(match.range(at: 1), in: source) {
                        referencedKeys.insert(String(source[keyRange]))
                    }
                }
            }
        }

        XCTAssertFalse(referencedKeys.isEmpty)
        let missingEN = referencedKeys.filter { enTable[$0] == nil }.sorted()
        let missingPL = referencedKeys.filter { plTable[$0] == nil }.sorted()
        XCTAssertTrue(missingEN.isEmpty, "Missing EN keys referenced in Sources/: \(missingEN)")
        XCTAssertTrue(missingPL.isEmpty, "Missing PL keys referenced in Sources/: \(missingPL)")
    }

    func testEveryConsentOperationAndFieldUsesItsOwnTranslation() throws {
        for language in [InterfaceLanguage.english, .polish] {
            L10n.setSelection(language)
            let table = L10n.stringTable(for: language.resolved(preferredLanguages: []))
            for operation in ConsentOperation.allCases {
                XCTAssertEqual(operation.localizedTitle, try XCTUnwrap(table["risk.consent.op.\(operation.rawValue)"]))
            }
            for field in ConsentFieldKind.allCases {
                XCTAssertEqual(field.localizedLabel, try XCTUnwrap(table["risk.consent.field.\(field.rawValue)"]))
            }
        }
    }

    func testInfoPlistStringsHaveEnglishAndPolishParity() throws {
        let root = repositoryRoot()
        let requiredKeys: Set<String> = [
            "NSMicrophoneUsageDescription",
            "NSAudioCaptureUsageDescription",
            "NSSpeechRecognitionUsageDescription",
            "NSAppleEventsUsageDescription",
        ]
        var tables: [String: [String: String]] = [:]
        for lang in ["en", "pl"] {
            let url = root.appendingPathComponent("Sources/Glide/Resources/\(lang).lproj/InfoPlist.strings")
            let data = try Data(contentsOf: url)
            let plist = try XCTUnwrap(
                PropertyListSerialization.propertyList(from: data, format: nil) as? [String: String],
                "Invalid InfoPlist.strings for \(lang)"
            )
            XCTAssertEqual(Set(plist.keys), requiredKeys, "InfoPlist.strings keys mismatch for \(lang)")
            for (key, value) in plist {
                XCTAssertFalse(value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "\(lang) \(key) is empty")
                XCTAssertTrue(value.contains("Hyperglide"), "\(lang) \(key) should name Hyperglide")
            }
            tables[lang] = plist
        }
        for key in requiredKeys {
            XCTAssertNotEqual(tables["en"]?[key], tables["pl"]?[key], "\(key) should be translated in PL")
        }
    }

    func testCoreErrorsRespectActiveLanguageAndFallback() {
        L10n.setSelection(.polish)
        XCTAssertEqual(VoiceModelState.ready.statusText, "Gotowy")
        XCTAssertEqual(HTTPModelSessionError.notConfigured.errorDescription,
                       L10n.tr("http.error.not_configured", language: .polish))

        L10n.setSelection(.english)
        XCTAssertEqual(VoiceModelState.ready.statusText, "Ready")
        XCTAssertEqual(HTTPModelSessionError.notConfigured.errorDescription,
                       L10n.tr("http.error.not_configured", language: .english))

        // Unknown key falls back cleanly to key itself.
        XCTAssertEqual(L10n.tr("nonexistent.localization.key.test", language: .polish),
                       "nonexistent.localization.key.test")
    }

    func testReasoningEffortValueStringsRemainEnglishInBothLocalizations() {
        let keys = [
            ("effort.level.low", "Low"),
            ("effort.level.medium", "Medium"),
            ("effort.level.high", "High"),
            ("effort.level.xhigh", "Extra high"),
            ("effort.level.max", "Max"),
            ("effort.level.ultra", "Ultra"),
            ("effort.level.persistent", "Persistent"),
        ]
        for (key, expected) in keys {
            XCTAssertEqual(L10n.tr(key, language: .english), expected)
            XCTAssertEqual(L10n.tr(key, language: .polish), expected)
        }
        XCTAssertNotEqual(L10n.tr("effort.detail.high", language: .english),
                          L10n.tr("effort.detail.high", language: .polish))
    }

    // MARK: Helpers

    private func placeholderCount(in value: String) -> Int {
        value.replacingOccurrences(of: "%%", with: "")
            .components(separatedBy: "%@")
            .count - 1
    }

    private func repositoryRoot() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }
}
