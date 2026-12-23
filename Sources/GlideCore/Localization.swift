import Combine
import Foundation
import os

/// User-facing interface language preference. Independent of speech recognition, model selection, prompts, and assistant
/// replies. Local commands are shown in it and recognized in both languages.
public enum InterfaceLanguage: String, CaseIterable, Identifiable, Sendable {
    case system
    case polish = "pl"
    case english = "en"

    public var id: String { rawValue }

    public static func from(storageValue: String?) -> InterfaceLanguage {
        guard let raw = storageValue?.trimmingCharacters(in: .whitespacesAndNewlines) else { return .system }
        return InterfaceLanguage(rawValue: raw) ?? .system
    }

    /// Resolves `.system` using macOS preferred languages: Polish when Polish is preferred, English fallback.
    public func resolved(preferredLanguages: [String] = Locale.preferredLanguages) -> ResolvedInterfaceLanguage {
        switch self {
        case .polish:
            return .polish
        case .english:
            return .english
        case .system:
            let preferred = Bundle.preferredLocalizations(from: ["en", "pl"], forPreferences: preferredLanguages).first
            return preferred == "pl" ? .polish : .english
        }
    }

    /// Label shown in Settings language picker (`Polski` and `English` stay in their native names).
    public var displayName: String {
        switch self {
        case .system: return L10n.tr("settings.language.option.system")
        case .polish: return "Polski"
        case .english: return "English"
        }
    }
}

/// Concrete resolved UI language.
public enum ResolvedInterfaceLanguage: String, CaseIterable, Sendable {
    case polish = "pl"
    case english = "en"

    public var locale: Locale {
        Locale(identifier: self == .polish ? "pl_PL" : "en_US")
    }

    public var nativeDisplayName: String {
        switch self {
        case .polish: return "Polski"
        case .english: return "English"
        }
    }
}

/// Thread-safe localization lookup backed by `en.lproj/Localizable.strings` and `pl.lproj/Localizable.strings`.
public enum L10n {
    private struct State: Sendable {
        var selection: InterfaceLanguage = .system
        var language: ResolvedInterfaceLanguage = InterfaceLanguage.system.resolved()
        var preferredLanguages: [String]? = nil
    }

    private final class BundleToken {}

    private static let stateLock = OSAllocatedUnfairLock(initialState: State())
    private static let tablesLock = OSAllocatedUnfairLock<[ResolvedInterfaceLanguage: [String: String]]>(initialState: [:])

    public static var currentSelection: InterfaceLanguage {
        stateLock.withLock { $0.selection }
    }

    public static var currentLanguage: ResolvedInterfaceLanguage {
        stateLock.withLock { $0.language }
    }

    /// Sets the active selection and resolves the active UI language.
    @discardableResult
    public static func setSelection(_ selection: InterfaceLanguage,
                                    preferredLanguages: [String]? = nil) -> ResolvedInterfaceLanguage {
        let resolved = selection.resolved(preferredLanguages: preferredLanguages ?? Locale.preferredLanguages)
        stateLock.withLock { state in
            state.selection = selection
            state.preferredLanguages = preferredLanguages
            state.language = resolved
        }
        return resolved
    }

    /// Looks up `key` in `language` (default: current active language), falling back to English, then `key`.
    public static func tr(_ key: String, language: ResolvedInterfaceLanguage? = nil) -> String {
        let target = language ?? currentLanguage
        if let value = stringTable(for: target)[key] {
            return value
        }
        if target != .english, let fallback = stringTable(for: .english)[key] {
            return fallback
        }
        return key
    }

    /// Looks up `key` as a format template and formats with `arguments` using the target language's locale.
    public static func format(_ key: String, language: ResolvedInterfaceLanguage? = nil, _ arguments: CVarArg...) -> String {
        let target = language ?? currentLanguage
        let template = tr(key, language: target)
        return String(format: template, locale: target.locale, arguments: arguments)
    }

    /// Formats the form of `key` that fits `count` (`key.one`, `key.few` or `key.many`) with the count as its argument.
    public static func plural(_ key: String, _ count: Int, language: ResolvedInterfaceLanguage? = nil) -> String {
        let target = language ?? currentLanguage
        return format("\(key).\(pluralForm(of: count, in: target))", language: target, String(count))
    }

    /// Polish: 1 wpis, 2-4 wpisy (also 22-24, not 12-14), otherwise wpisów. English needs only `one` and `many`.
    private static func pluralForm(of count: Int, in language: ResolvedInterfaceLanguage) -> String {
        if count == 1 { return "one" }
        let isFew = (2...4).contains(count % 10) && !(12...14).contains(count % 100)
        return language == .polish && isFew ? "few" : "many"
    }

    /// Returns the loaded key/value table for `language` (exposed for coverage and parity tests).
    public static func stringTable(for language: ResolvedInterfaceLanguage) -> [String: String] {
        if let cached = tablesLock.withLock({ $0[language] }) {
            return cached
        }
        let loaded = loadStringTable(for: language)
        tablesLock.withLock { cache in
            if cache[language] == nil {
                cache[language] = loaded
            }
        }
        return tablesLock.withLock { $0[language] ?? loaded }
    }

    /// Runs `body` with a temporary resolved language, restoring the prior state afterward.
    @discardableResult
    public static func withLanguage<T>(_ language: ResolvedInterfaceLanguage, _ body: () throws -> T) rethrows -> T {
        let previous = stateLock.withLock { $0 }
        let selection: InterfaceLanguage = language == .polish ? .polish : .english
        _ = setSelection(selection)
        defer {
            stateLock.withLock { $0 = previous }
        }
        return try body()
    }

    private static func loadStringTable(for language: ResolvedInterfaceLanguage) -> [String: String] {
        for bundle in candidateBundles() {
            if let table = loadTable(named: "Localizable", in: bundle, localization: language.rawValue) {
                return table
            }
        }
        return [:]
    }

    private static func loadTable(named table: String, in bundle: Bundle, localization: String) -> [String: String]? {
        if let lprojURL = bundle.url(forResource: localization, withExtension: "lproj"),
           let lprojBundle = Bundle(url: lprojURL),
           let stringsURL = lprojBundle.url(forResource: table, withExtension: "strings"),
           let dict = NSDictionary(contentsOf: stringsURL) as? [String: String] {
            return dict
        }
        if let stringsURL = bundle.url(forResource: table, withExtension: "strings", subdirectory: nil, localization: localization),
           let dict = NSDictionary(contentsOf: stringsURL) as? [String: String] {
            return dict
        }
        return nil
    }

    private static func candidateBundles() -> [Bundle] {
        var bundles: [Bundle] = [Bundle.main]
        let tokenBundle = Bundle(for: BundleToken.self)
        if tokenBundle !== Bundle.main {
            bundles.append(tokenBundle)
        }
        let bundleNames = ["Glide_GlideCore.bundle"]
        let searchRoots = [
            Bundle.main.resourceURL,
            Bundle.main.bundleURL,
            tokenBundle.resourceURL,
            tokenBundle.bundleURL,
            tokenBundle.bundleURL.deletingLastPathComponent(),
        ].compactMap { $0 }
        for root in searchRoots {
            for name in bundleNames {
                let candidate = root.appendingPathComponent(name, isDirectory: true)
                if FileManager.default.fileExists(atPath: candidate.path), let loaded = Bundle(url: candidate) {
                    bundles.append(loaded)
                }
            }
        }
        // Only fall back to SwiftPM's generated `Bundle.module` if none of the direct bundle lookups found
        // the resources (e.g. a SwiftPM run from a non-standard working directory), avoiding fatalError in .app.
        let hasMainResources = bundles.contains {
            $0.url(forResource: "Localizable", withExtension: "strings", subdirectory: nil, localization: "en") != nil
                || $0.url(forResource: "en", withExtension: "lproj") != nil
        }
        if !hasMainResources {
            bundles.append(Bundle.module)
        }
        return bundles
    }
}

/// Main-actor observable bridge so SwiftUI views and AppKit controllers update immediately when the UI
/// language changes without restarting.
@MainActor
public final class AppLocalization: ObservableObject {
    public static let shared = AppLocalization()

    @Published public private(set) var selection: InterfaceLanguage
    @Published public private(set) var language: ResolvedInterfaceLanguage
    @Published public private(set) var revision: UInt64 = 0

    private init() {
        self.selection = L10n.currentSelection
        self.language = L10n.currentLanguage
    }

    public func setSelection(_ selection: InterfaceLanguage, preferredLanguages: [String] = Locale.preferredLanguages) {
        let resolved = L10n.setSelection(selection, preferredLanguages: preferredLanguages)
        if self.selection != selection {
            self.selection = selection
        }
        if self.language != resolved {
            self.language = resolved
        }
        revision &+= 1
    }

    public func resetToSystem(preferredLanguages: [String] = Locale.preferredLanguages) {
        setSelection(.system, preferredLanguages: preferredLanguages)
    }

    public func tr(_ key: String) -> String {
        L10n.tr(key, language: language)
    }

    public func format(_ key: String, _ arguments: CVarArg...) -> String {
        let template = L10n.tr(key, language: language)
        return String(format: template, locale: language.locale, arguments: arguments)
    }

    public func plural(_ key: String, _ count: Int) -> String {
        L10n.plural(key, count, language: language)
    }
}
