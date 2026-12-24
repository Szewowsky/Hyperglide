import Foundation
import GlideCore

/// The settings Hyperglide can't afford to lose: what the start check (`SettingsGuard`) compares between the settings
/// file and macOS. A key here is never removed, only set to a final value: macOS writes to the file every 10 s, so a
/// removed key would still be in it after a quick restart and look like settings macOS doesn't return.
///
/// Left out on purpose:
/// - where windows, the bar and the orb stand: `NSWindow Frame …`, `CommandBarAnchor`, `orbPlaces`;
/// - values the app removes itself: `updateSnoozedUntil`, `httpModel.reasoningEffort.…`;
/// - switches only a person sets in Terminal, and may delete there: `cropScreenshotsToWindow`, `keepScreenStreamWarm`,
///   `perfLogEnabled`;
/// - everything macOS adds.
enum ControlledSettings {
    /// Set when the user started over with new settings, to the id of that start (`SettingsGuard.FreshStart`).
    static let startedFreshKey = "migration.startedFresh.v060"

    static let keys: Set<String> = Set(
        AppSettings.savedKeys + GlideStudioMode.savedKeys
            + [RecentModelPairs.defaultsKey, APIKeyStore.legacyBindingsKey, startedFreshKey,
               RenameMigration.defaultsDoneKey, RenameMigration.keychainDoneKey,
               RenameMigration.legacyDefaultsDoneKey, RenameMigration.legacyKeychainDoneKey])

    /// The checked keys the file has and macOS doesn't return, sorted. A value missing from the file is no failure: it may
    /// not have been written yet.
    static func unread(file: [String: Any], returned: [String: Any]) -> [String] {
        file.keys.filter { keys.contains($0) && returned[$0] == nil }.sorted()
    }
}

/// A settings file as it is on disk. The only way the app reads one, and it never writes one: that is up to macOS.
enum SettingsFile {
    case missing
    /// It exists but can't be read as settings. nil: not even its bytes can be read.
    case damaged(Data?)
    case readable(Data, [String: Any])

    static func read(_ url: URL) -> SettingsFile {
        guard exists(url) else { return .missing }
        guard let data = try? Data(contentsOf: url) else { return exists(url) ? .damaged(nil) : .missing }
        guard let values = values(in: data) else { return .damaged(data) }
        return .readable(data, values)
    }

    static func values(in data: Data) -> [String: Any]? {
        (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)) as? [String: Any]
    }

    /// Only a clear "no such file" means there is none; anything else could be a user's settings out of reach.
    private static func exists(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 || (errno != ENOENT && errno != ENOTDIR)
    }

    var data: Data? {
        switch self {
        case .missing: return nil
        case let .damaged(data): return data
        case let .readable(data, _): return data
        }
    }

    var values: [String: Any]? { if case let .readable(_, values) = self { return values } else { return nil } }
}

/// What macOS says about saved settings, and the only calls that change them. Tests put a made-up Mac here.
protocol SettingsStore {
    /// Everything macOS returns for one settings domain, without its global settings.
    func values(of domain: String) -> [String: Any]
    func removeAll(from domain: String)
    /// Saves in the app's own domain.
    func set(_ value: Any, forKey key: String)
    func synchronize()
}

struct SystemSettingsStore: SettingsStore {
    let defaults: UserDefaults

    func values(of domain: String) -> [String: Any] { defaults.persistentDomain(forName: domain) ?? [:] }
    func removeAll(from domain: String) { defaults.removePersistentDomain(forName: domain) }
    func set(_ value: Any, forKey key: String) { defaults.set(value, forKey: key) }
    func synchronize() { defaults.synchronize() }
}
