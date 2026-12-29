import Foundation
import GlideCore

/// Thin `UserDefaults` wrapper used by the live app (`AppSettings`, `GlideStudioMode`, `RecentModelPairs`,
/// `APIKeyStore`) so `SettingsSaveMonitor` observes the app's intent at the source (every controlled-key write) and
/// active privacy markers always win on READ regardless of what macOS returns.
///
/// Every write forwards directly to `backing` (the normal system API). While a privacy marker exists, every read
/// method returns the marker's stricter value (merging single-provider entries into `providerImageModes` and single apps
/// into `appsWithoutScreenshots` without touching the others). Conscious relaxation and disk confirmation remove the overlay together with the marker.
final class TrackedSettingsDefaults: UserDefaults, @unchecked Sendable {
    /// Live app defaults wrapping `UserDefaults.standard`. Unit tests construct isolated instances over `InMemoryDefaults`.
    static let live = TrackedSettingsDefaults(backing: .standard)

    private enum BufferedIntent {
        case set(Any)
        case clear
    }

    private let backing: UserDefaults
    private let lock = NSLock()
    private var handler: ((String, Any?) -> Void)?
    /// Controlled-key writes made before a monitor attached (e.g. migrations during `AppSettings.init`).
    private var bufferedIntents: [String: BufferedIntent] = [:]
    /// Active privacy markers that override reads until consciously relaxed or confirmed on disk.
    private var privacyOverlays: [PrivacyMarkerEntry] = []

    init(backing: UserDefaults, privacyMarkers: [PrivacyMarkerEntry] = []) {
        self.backing = backing
        self.privacyOverlays = privacyMarkers
        super.init(suiteName: nil)!
    }

    var activePrivacyOverlayCountForTesting: Int {
        lock.withLock { privacyOverlays.count }
    }

    // MARK: Privacy marker read overlay

    func setPrivacyOverlays(_ entries: [PrivacyMarkerEntry]) {
        lock.withLock { privacyOverlays = entries }
    }

    func applyPrivacyOverlay(_ entry: PrivacyMarkerEntry) {
        lock.withLock {
            privacyOverlays.removeAll { existing in
                guard existing.setting == entry.setting else { return false }
                if entry.setting == "providerImageModes" {
                    return existing.provider == entry.provider
                }
                return existing.app == entry.app
            }
            privacyOverlays.append(entry)
        }
    }

    func removePrivacyOverlay(matching tightening: PrivacyTightening) {
        lock.withLock {
            privacyOverlays.removeAll { $0.matchesIdentity(of: tightening) }
        }
    }

    func prunePrivacyOverlays(file: [String: Any], returned: [String: Any]) {
        lock.withLock {
            privacyOverlays.removeAll { $0.isConfirmed(file: file, returned: returned) }
        }
    }

    func clearAllPrivacyOverlays() {
        lock.withLock { privacyOverlays.removeAll() }
    }

    private func overlaidValue(forKey key: String) -> Any? {
        let entries = lock.withLock { privacyOverlays }
        guard !entries.isEmpty else { return nil }

        if key == "providerImageModes" {
            let providers = entries.compactMap { $0.setting == "providerImageModes" ? $0.provider : nil }
            guard !providers.isEmpty else { return nil }
            var merged = backing.dictionary(forKey: key) ?? [:]
            for provider in providers {
                merged[provider] = ProviderImageMode.never.rawValue
            }
            return merged
        }
        if key == "appsWithoutScreenshots" {
            let apps = entries.filter { $0.setting == key }.compactMap(\.app)
            guard !apps.isEmpty else { return nil }
            var list = AppsWithoutScreenshots(saved: backing.object(forKey: key))
            for app in apps { list.protect(app) }
            return list.saved
        }
        if key == "voiceAccuracy" {
            return entries.last(where: { $0.setting == "localPushToTalk" && $0.engine != nil })?.engine
        }
        if key == "localPushToTalk" {
            return entries.contains(where: { $0.setting == "localPushToTalk" }) ? true : nil
        }
        if key == "handoverMode" {
            let markerModes = entries.compactMap { $0.setting == "handoverMode" ? $0.handoverMode : nil }
            guard let strictest = markerModes.max(by: {
                PrivacyMarkers.handoverModeRank($0) < PrivacyMarkers.handoverModeRank($1)
            }) else { return nil }
            let stored = backing.string(forKey: key)
            if PrivacyMarkers.handoverModeRank(stored) > PrivacyMarkers.handoverModeRank(strictest) {
                return stored
            }
            return strictest
        }
        if let strict = PrivacyMarkerEntry.simpleStrictValues[key],
           entries.contains(where: { $0.setting == key }) {
            return strict
        }
        return nil
    }

    // MARK: Write observation

    /// Attaches a write observer and flushes any controlled-key intents buffered before attachment.
    /// A `nil` value indicates the app explicitly cleared the key (`set(nil, forKey:)` or `removeObject(forKey:)`).
    func setWriteHandler(_ handler: ((String, Any?) -> Void)?) {
        let pending: [String: BufferedIntent]
        lock.lock()
        self.handler = handler
        if handler != nil {
            pending = bufferedIntents
            bufferedIntents.removeAll()
        } else {
            pending = [:]
        }
        lock.unlock()
        if let handler {
            for (key, intent) in pending {
                switch intent {
                case let .set(value): handler(key, value)
                case .clear: handler(key, nil)
                }
            }
        }
    }

    private func recordIfControlled(_ value: Any?, forKey key: String) {
        guard ControlledSettings.keys.contains(key) else { return }
        let normalized = value.map(PlistComparison.normalize)
        let currentHandler: ((String, Any?) -> Void)?
        lock.lock()
        currentHandler = handler
        if currentHandler == nil {
            if let normalized {
                bufferedIntents[key] = .set(normalized)
            } else {
                bufferedIntents.removeValue(forKey: key)
            }
        }
        lock.unlock()
        currentHandler?(key, normalized)
    }

    // MARK: Writes

    override func set(_ value: Any?, forKey defaultName: String) {
        backing.set(value, forKey: defaultName)
        recordIfControlled(value, forKey: defaultName)
    }

    override func set(_ value: Bool, forKey defaultName: String) {
        backing.set(value, forKey: defaultName)
        recordIfControlled(value, forKey: defaultName)
    }

    override func set(_ value: Int, forKey defaultName: String) {
        backing.set(value, forKey: defaultName)
        recordIfControlled(value, forKey: defaultName)
    }

    override func set(_ value: Float, forKey defaultName: String) {
        backing.set(value, forKey: defaultName)
        recordIfControlled(value, forKey: defaultName)
    }

    override func set(_ value: Double, forKey defaultName: String) {
        backing.set(value, forKey: defaultName)
        recordIfControlled(value, forKey: defaultName)
    }

    override func set(_ url: URL?, forKey defaultName: String) {
        backing.set(url, forKey: defaultName)
        guard let url else {
            recordIfControlled(nil, forKey: defaultName)
            return
        }
        let stored: Any? = url.isFileURL
            ? (url.path as NSString).abbreviatingWithTildeInPath
            : (try? NSKeyedArchiver.archivedData(withRootObject: url as NSURL, requiringSecureCoding: true))
        recordIfControlled(stored, forKey: defaultName)
    }

    override func setValue(_ value: Any?, forKey key: String) {
        backing.setValue(value, forKey: key)
        recordIfControlled(value, forKey: key)
    }

    override func removeObject(forKey defaultName: String) {
        backing.removeObject(forKey: defaultName)
        recordIfControlled(nil, forKey: defaultName)
    }

    // MARK: Reads

    override func object(forKey defaultName: String) -> Any? {
        if let value = overlaidValue(forKey: defaultName) { return value }
        return backing.object(forKey: defaultName)
    }

    override func value(forKey key: String) -> Any? {
        if let value = overlaidValue(forKey: key) { return value }
        return backing.value(forKey: key)
    }

    override func string(forKey defaultName: String) -> String? {
        if let value = overlaidValue(forKey: defaultName) {
            return value as? String ?? (value as? NSNumber)?.stringValue
        }
        return backing.string(forKey: defaultName)
    }

    override func bool(forKey defaultName: String) -> Bool {
        if let value = overlaidValue(forKey: defaultName) {
            if let text = value as? String { return ["yes", "true", "1"].contains(text.lowercased()) }
            return (value as? NSNumber)?.boolValue ?? false
        }
        return backing.bool(forKey: defaultName)
    }

    override func integer(forKey defaultName: String) -> Int {
        if let value = overlaidValue(forKey: defaultName) {
            if let text = value as? String { return Int(text.trimmingCharacters(in: .whitespaces)) ?? 0 }
            return (value as? NSNumber)?.intValue ?? 0
        }
        return backing.integer(forKey: defaultName)
    }

    override func double(forKey defaultName: String) -> Double {
        if let value = overlaidValue(forKey: defaultName) {
            return (value as? NSString)?.doubleValue ?? (value as? NSNumber)?.doubleValue ?? 0
        }
        return backing.double(forKey: defaultName)
    }

    override func float(forKey defaultName: String) -> Float {
        if let value = overlaidValue(forKey: defaultName) {
            return (value as? NSString)?.floatValue ?? (value as? NSNumber)?.floatValue ?? 0
        }
        return backing.float(forKey: defaultName)
    }

    override func data(forKey defaultName: String) -> Data? {
        if let value = overlaidValue(forKey: defaultName) { return value as? Data }
        return backing.data(forKey: defaultName)
    }

    override func array(forKey defaultName: String) -> [Any]? {
        if let value = overlaidValue(forKey: defaultName) { return value as? [Any] }
        return backing.array(forKey: defaultName)
    }

    override func stringArray(forKey defaultName: String) -> [String]? {
        if let value = overlaidValue(forKey: defaultName) { return value as? [String] }
        return backing.stringArray(forKey: defaultName)
    }

    override func dictionary(forKey defaultName: String) -> [String: Any]? {
        if let value = overlaidValue(forKey: defaultName) { return value as? [String: Any] }
        return backing.dictionary(forKey: defaultName)
    }

    override func url(forKey defaultName: String) -> URL? {
        if let value = overlaidValue(forKey: defaultName) {
            if let path = value as? String { return URL(fileURLWithPath: (path as NSString).expandingTildeInPath) }
            return (value as? Data).flatMap { try? NSKeyedUnarchiver.unarchivedObject(ofClass: NSURL.self, from: $0) } as URL?
        }
        return backing.url(forKey: defaultName)
    }

    // MARK: Domains

    override func register(defaults registrationDictionary: [String: Any]) {
        backing.register(defaults: registrationDictionary)
    }

    override func dictionaryRepresentation() -> [String: Any] {
        var dict = backing.dictionaryRepresentation()
        let entries = lock.withLock { privacyOverlays }
        guard !entries.isEmpty else { return dict }
        for entry in entries {
            if entry.setting == "providerImageModes", let provider = entry.provider {
                var modes = (dict["providerImageModes"] as? [String: Any]) ?? [:]
                modes[provider] = ProviderImageMode.never.rawValue
                dict["providerImageModes"] = modes
            } else if entry.setting == "handoverMode", let mode = entry.handoverMode {
                let current = dict["handoverMode"] as? String
                if PrivacyMarkers.handoverModeRank(current) < PrivacyMarkers.handoverModeRank(mode) {
                    dict["handoverMode"] = mode
                }
            } else {
                for (key, value) in entry.strictValues(merging: dict) {
                    dict[key] = value
                }
            }
        }
        return dict
    }

    override func persistentDomain(forName domainName: String) -> [String: Any]? { backing.persistentDomain(forName: domainName) }
    override func setPersistentDomain(_ domain: [String: Any], forName domainName: String) {
        backing.setPersistentDomain(domain, forName: domainName)
    }
    override func removePersistentDomain(forName domainName: String) {
        backing.removePersistentDomain(forName: domainName)
    }
    override func synchronize() -> Bool { backing.synchronize() }
}
