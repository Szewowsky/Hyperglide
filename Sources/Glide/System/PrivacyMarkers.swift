import Foundation
import GlideCore
import os

/// One of the nine privacy-tightening choices that must survive an immediate process exit even before macOS writes the
/// preferences file to disk.
enum PrivacyTightening: Equatable, Hashable, Sendable {
    case astraClipConsent
    case appleSpeechConsent
    case screenshotPolicy
    case providerScreenshots(provider: String)
    case modelInterpretsCommands
    case confirmEveryChange
    /// Speech without Apple, together with the chosen local on-device engine (`VoiceAccuracy.rawValue`), if a local
    /// engine is selected.
    case localSpeech(engine: String?)
    /// Plan-limit handover mode (`ask` or `stop`, never `auto`).
    case handoverMode(HandoverMode)
    /// Saved consents of agents connected over MCP don't count until the user gives one again (`MCPAccess`).
    case mcpAccess
    /// “No screenshots” for one app. An empty identifier: a marker that can't be read may have named any app.
    case appWithoutScreenshots(id: String)

    var settingKey: String {
        switch self {
        case .astraClipConsent: return "astraClipConsent"
        case .appleSpeechConsent: return "appleSpeechConsent"
        case .screenshotPolicy: return "screenshotPolicy"
        case .providerScreenshots: return "providerImageModes"
        case .modelInterpretsCommands: return "modelInterpretsCommands"
        case .confirmEveryChange: return "confirmEveryChange"
        case .localSpeech: return "localPushToTalk"
        case .handoverMode: return "handoverMode"
        case .mcpAccess: return "mcpAccessBlocked"
        case .appWithoutScreenshots: return "appsWithoutScreenshots"
        }
    }

    /// Controlled settings keys affected by this tightening.
    var affectedKeys: [String] {
        switch self {
        case let .localSpeech(engine) where engine != nil:
            return ["localPushToTalk", "voiceAccuracy"]
        default:
            return [settingKey]
        }
    }

    func matchesIdentity(of other: PrivacyTightening) -> Bool {
        guard settingKey == other.settingKey else { return false }
        if case let .providerScreenshots(lhs) = self, case let .providerScreenshots(rhs) = other {
            return lhs == rhs
        }
        if case let .appWithoutScreenshots(lhs) = self, case let .appWithoutScreenshots(rhs) = other { return lhs == rhs }
        return true
    }
}

/// Hook on `AppSettings` so tightening writes its marker BEFORE writing `UserDefaults`, and a conscious change back
/// clears the marker.
@MainActor
protocol PrivacyMarkerHandling: AnyObject {
    func recordPrivacyTightening(_ tightening: PrivacyTightening)
    func clearPrivacyTightening(_ tightening: PrivacyTightening)
}

/// One record inside `privacy-markers.json`: only the setting name, optional provider, engine, handover mode, app
/// identifier, and timestamp. Never stores user text, addresses, or keys.
struct PrivacyMarkerEntry: Codable, Equatable, Sendable {
    let setting: String
    var provider: String?
    var engine: String?
    var handoverMode: String?
    let date: Date
    /// Of an app without screenshots.
    var app: String?

    /// Single source of truth for the six simple strict privacy settings (`localPushToTalk` also carries
    /// the local engine, `handoverMode` carries its strict mode, per-provider screenshots use
    /// `providerImageModes`, and `appsWithoutScreenshots` carries one app).
    static let simpleStrictValues: [String: Any] = [
        "astraClipConsent": false,
        "appleSpeechConsent": "denied",
        "screenshotPolicy": ScreenshotPolicy.never.rawValue,
        "modelInterpretsCommands": false,
        "confirmEveryChange": true,
        "mcpAccessBlocked": true,
    ]

    static func make(_ tightening: PrivacyTightening, date: Date) -> PrivacyMarkerEntry {
        switch tightening {
        case .astraClipConsent:
            return PrivacyMarkerEntry(setting: "astraClipConsent", provider: nil, engine: nil, handoverMode: nil, date: date)
        case .appleSpeechConsent:
            return PrivacyMarkerEntry(setting: "appleSpeechConsent", provider: nil, engine: nil, handoverMode: nil, date: date)
        case .screenshotPolicy:
            return PrivacyMarkerEntry(setting: "screenshotPolicy", provider: nil, engine: nil, handoverMode: nil, date: date)
        case let .providerScreenshots(provider):
            return PrivacyMarkerEntry(setting: "providerImageModes", provider: provider, engine: nil, handoverMode: nil, date: date)
        case .modelInterpretsCommands:
            return PrivacyMarkerEntry(setting: "modelInterpretsCommands", provider: nil, engine: nil, handoverMode: nil, date: date)
        case .confirmEveryChange:
            return PrivacyMarkerEntry(setting: "confirmEveryChange", provider: nil, engine: nil, handoverMode: nil, date: date)
        case .mcpAccess:
            return PrivacyMarkerEntry(setting: "mcpAccessBlocked", provider: nil, engine: nil, handoverMode: nil, date: date)
        case let .appWithoutScreenshots(id):
            return PrivacyMarkerEntry(setting: "appsWithoutScreenshots", provider: nil, engine: nil, handoverMode: nil, date: date, app: id)
        case let .localSpeech(engine):
            let validEngine = Self.validatedLocalEngine(engine)
            return PrivacyMarkerEntry(setting: "localPushToTalk", provider: nil, engine: validEngine, handoverMode: nil, date: date)
        case let .handoverMode(mode):
            let strictMode = (mode == .stop) ? HandoverMode.stop.rawValue : HandoverMode.ask.rawValue
            return PrivacyMarkerEntry(setting: "handoverMode", provider: nil, engine: nil, handoverMode: strictMode, date: date)
        }
    }

    static func validatedLocalEngine(_ raw: String?) -> String? {
        guard let raw, let accuracy = VoiceAccuracy(rawValue: raw), accuracy != .appleOnly else { return nil }
        return accuracy.rawValue
    }

    /// Strict validation: any unknown setting or invalid provider/engine/handoverMode/app makes the file count as damaged.
    var isValid: Bool {
        guard (app != nil) == (setting == "appsWithoutScreenshots") else { return false }
        // An empty one stands for an app nobody knows (`allStrictEntries`).
        if let app { return (app.isEmpty || AppsWithoutScreenshots.isIdentifier(app)) && provider == nil && engine == nil && handoverMode == nil }
        if Self.simpleStrictValues[setting] != nil {
            return provider == nil && engine == nil && handoverMode == nil
        }
        if setting == "providerImageModes" {
            guard let provider, !provider.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
            return engine == nil && handoverMode == nil
        }
        if setting == "localPushToTalk" {
            guard provider == nil, handoverMode == nil else { return false }
            guard let engine else { return true }
            return Self.validatedLocalEngine(engine) != nil
        }
        if setting == "handoverMode" {
            guard provider == nil, engine == nil, let handoverMode else { return false }
            return handoverMode == HandoverMode.ask.rawValue || handoverMode == HandoverMode.stop.rawValue
        }
        return false
    }

    func matchesIdentity(of tightening: PrivacyTightening) -> Bool {
        guard setting == tightening.settingKey else { return false }
        if case let .providerScreenshots(provider) = tightening {
            return self.provider == provider
        }
        if case let .appWithoutScreenshots(id) = tightening { return app == id }
        return true
    }

    /// The controlled key/value pairs this entry requires, given the current preferences dictionary.
    func strictValues(merging current: [String: Any]) -> [String: Any] {
        if let value = Self.simpleStrictValues[setting] {
            return [setting: value]
        }
        switch setting {
        case "providerImageModes":
            guard let provider else { return [:] }
            var modes = (current["providerImageModes"] as? [String: String]) ?? [:]
            modes[provider] = ProviderImageMode.never.rawValue
            return ["providerImageModes": modes]
        case "localPushToTalk":
            var result: [String: Any] = ["localPushToTalk": true]
            if let engine { result["voiceAccuracy"] = engine }
            return result
        case "handoverMode":
            guard let handoverMode,
                  handoverMode == HandoverMode.ask.rawValue || handoverMode == HandoverMode.stop.rawValue else {
                return ["handoverMode": HandoverMode.ask.rawValue]
            }
            return ["handoverMode": handoverMode]
        case "appsWithoutScreenshots":
            guard let app else { return [:] }
            var list = AppsWithoutScreenshots(saved: current[setting])
            list.protect(app)
            return [setting: list.saved]
        default:
            return [:]
        }
    }

    /// Whether the macOS preferences file on disk already holds this entry's stricter setting.
    func matchesValues(_ values: [String: Any]) -> Bool {
        if let expected = Self.simpleStrictValues[setting] {
            return PlistComparison.equals(values[setting], expected)
        }
        switch setting {
        case "providerImageModes":
            guard let provider else { return false }
            let modes = values["providerImageModes"] as? [String: String]
            return modes?[provider] == ProviderImageMode.never.rawValue
        case "localPushToTalk":
            guard (values["localPushToTalk"] as? Bool) == true else { return false }
            guard let engine else { return true }
            return (values["voiceAccuracy"] as? String) == engine
        case "handoverMode":
            guard let handoverMode else { return false }
            let saved = values["handoverMode"] as? String
            return PrivacyMarkers.handoverModeRank(saved) >= PrivacyMarkers.handoverModeRank(handoverMode)
        case "appsWithoutScreenshots":
            guard let app else { return false }
            let list = AppsWithoutScreenshots(saved: values[setting])
            return app.isEmpty ? list.isUnreadable : list.contains(app)
        default:
            return false
        }
    }

    /// Whether the marker may go: the file has the setting. For an app without screenshots what macOS returns has to have it too,
    /// because that is what the next start reads.
    func isConfirmed(file: [String: Any], returned: [String: Any]) -> Bool {
        matchesValues(file) && (app == nil || matchesValues(returned))
    }

    /// Keys affected by this entry.
    var affectedKeys: [String] {
        if setting == "localPushToTalk", engine != nil {
            return ["localPushToTalk", "voiceAccuracy"]
        }
        return [setting]
    }
}

/// Persistent file of privacy-tightening markers in the Hyperglide app support folder, right next to `SettingsState`.
struct PrivacyMarkerStore {
    static let fileName = "privacy-markers.json"

    enum LoadResult: Equatable {
        case missing
        case damaged
        case readable([PrivacyMarkerEntry])
    }

    private struct Payload: Codable, Equatable {
        var entries: [PrivacyMarkerEntry]
    }

    let url: URL
    var now: () -> Date = Date.init
    /// Test injection for atomic file write; nil uses fsync + atomic replace + read-back verification.
    var writeAtomically: ((Data, URL) -> Bool)? = nil

    init(folder: URL, now: @escaping () -> Date = Date.init, writeAtomically: ((Data, URL) -> Bool)? = nil) {
        self.url = folder.appendingPathComponent(Self.fileName)
        self.now = now
        self.writeAtomically = writeAtomically
    }

    func load() -> LoadResult {
        guard Self.exists(url) else { return .missing }
        guard let data = try? Data(contentsOf: url) else { return Self.exists(url) ? .damaged : .missing }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let payload = try? decoder.decode(Payload.self, from: data),
              payload.entries.allSatisfy(\.isValid) else {
            return .damaged
        }
        return .readable(payload.entries)
    }

    /// Writes the tightening marker to disk with fsync and read-back verification. Returns false if the write failed.
    @discardableResult
    func record(_ tightening: PrivacyTightening, preferredEngine: String? = nil,
                preferredHandoverMode: String? = nil) -> Bool {
        let timestamp = now()
        var entries: [PrivacyMarkerEntry]
        switch load() {
        case .missing:
            entries = []
        case let .readable(existing):
            entries = existing
        case .damaged:
            // Never lose protection of the other settings (local engine or handover stop mode) over a damaged file.
            entries = Self.allStrictEntries(date: timestamp, preferredEngine: preferredEngine,
                                                 preferredHandoverMode: preferredHandoverMode)
        }
        entries.removeAll { $0.matchesIdentity(of: tightening) }
        entries.append(PrivacyMarkerEntry.make(tightening, date: timestamp))
        return save(entries)
    }

    /// Removes a marker after a conscious change back. Removes the file when no entries remain.
    @discardableResult
    func clear(_ tightening: PrivacyTightening, preferredEngine: String? = nil,
               preferredHandoverMode: String? = nil) -> Bool {
        let timestamp = now()
        var entries: [PrivacyMarkerEntry]
        switch load() {
        case .missing:
            return true
        case let .readable(existing):
            entries = existing
        case .damaged:
            entries = Self.allStrictEntries(date: timestamp, preferredEngine: preferredEngine,
                                                 preferredHandoverMode: preferredHandoverMode)
        }
        let beforeCount = entries.count
        entries.removeAll { $0.matchesIdentity(of: tightening) }
        guard entries.count != beforeCount else { return true }
        if entries.isEmpty {
            removeFile()
            return !Self.exists(url)
        }
        return save(entries)
    }

    /// Drops entries that are already confirmed (`isConfirmed`). Leaves a damaged file untouched until all
    /// nine stricter values are confirmed on disk and `removeFile()` is called.
    @discardableResult
    func pruneConfirmed(file: [String: Any], returned: [String: Any]) -> Bool {
        guard case let .readable(existing) = load() else { return true }
        let remaining = existing.filter { !$0.isConfirmed(file: file, returned: returned) }
        guard remaining.count != existing.count else { return true }
        if remaining.isEmpty {
            removeFile()
            return true
        }
        return save(remaining)
    }

    func removeFile() {
        try? FileManager.default.removeItem(at: url)
    }

    /// The nine strict privacy marker entries enforced when the markers file is damaged.
    /// `handoverMode` is at least `.ask` (never `.auto`), preserving a conscious `.stop` when present.
    static func allStrictEntries(date: Date, preferredEngine: String?,
                                      preferredHandoverMode: String? = nil) -> [PrivacyMarkerEntry] {
        let engine = PrivacyMarkerEntry.validatedLocalEngine(preferredEngine) ?? VoiceAccuracy.parakeetV3.rawValue
        let mode: HandoverMode = (preferredHandoverMode == HandoverMode.stop.rawValue) ? .stop : .ask
        return [
            PrivacyMarkerEntry.make(.astraClipConsent, date: date),
            PrivacyMarkerEntry.make(.appleSpeechConsent, date: date),
            PrivacyMarkerEntry.make(.screenshotPolicy, date: date),
            PrivacyMarkerEntry.make(.modelInterpretsCommands, date: date),
            PrivacyMarkerEntry.make(.confirmEveryChange, date: date),
            PrivacyMarkerEntry.make(.localSpeech(engine: engine), date: date),
            PrivacyMarkerEntry.make(.handoverMode(mode), date: date),
            PrivacyMarkerEntry.make(.mcpAccess, date: date),
            PrivacyMarkerEntry.make(.appWithoutScreenshots(id: ""), date: date),
        ]
    }

    private func save(_ entries: [PrivacyMarkerEntry]) -> Bool {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(Payload(entries: entries)) else { return false }
        if let writeAtomically { return writeAtomically(data, url) }
        return Self.writeVerified(data, to: url)
    }

    /// Replaces the file in one step, readable only by the user, and reads it back.
    static func writeVerified(_ data: Data, to url: URL) -> Bool {
        let files = FileManager.default
        let folder = url.deletingLastPathComponent()
        let temp = folder.appendingPathComponent(".\(url.deletingPathExtension().lastPathComponent)-\(UUID().uuidString).tmp")
        defer { try? files.removeItem(at: temp) }
        do {
            try files.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            guard files.createFile(atPath: temp.path, contents: data, attributes: [.posixPermissions: 0o600]) else { return false }
            let handle = try FileHandle(forWritingTo: temp)
            try handle.synchronize()
            try handle.close()
            if files.fileExists(atPath: url.path) {
                _ = try files.replaceItemAt(url, withItemAt: temp)
            } else {
                try files.moveItem(at: temp, to: url)
            }
            return (try? Data(contentsOf: url)) == data
        } catch {
            return false
        }
    }

    private static func exists(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 || (errno != ENOENT && errno != ENOTDIR)
    }
}

/// Outcome of applying privacy markers at launch (after `SettingsGuard` and migration, before `AppSettings`).
struct PrivacyMarkersLaunchResult {
    /// Controlled keys that must be confirmed on disk before markers (or a damaged marker file) can be cleared.
    let expectedOnDisk: [String: Any]
    /// Active marker entries that still exist on disk and must win on reads in `TrackedSettingsDefaults` even if
    /// macOS rejects writes at launch.
    let activeMarkers: [PrivacyMarkerEntry]
    /// True when the markers file was damaged and all nine privacy settings were set to their stricter values.
    let damagedMarkersFile: Bool

    static let clean = PrivacyMarkersLaunchResult(expectedOnDisk: [:], activeMarkers: [], damagedMarkersFile: false)
}

/// Applies privacy markers at startup before `AppSettings` is constructed, so a marker always wins over an older
/// preference value and a damaged markers file enforces the stricter version of all nine settings.
enum PrivacyMarkers {
    private static let log = Logger(subsystem: "app.hyperglide", category: "settings")

    /// Strictness ordering for plan-limit handover modes: `stop` (2) > `ask` (1) > `auto` / missing / invalid (0).
    static func handoverModeRank(_ raw: String?) -> Int {
        switch raw {
        case HandoverMode.stop.rawValue: return 2
        case HandoverMode.ask.rawValue: return 1
        default: return 0
        }
    }

    /// True when writing `value` for `key` during a background retry would relax (or weaken) one of the nine privacy
    /// settings. Retries must NEVER write a milder privacy value — they only report save failure if disk disagrees.
    static func isMilderPrivacyValue(
        key: String,
        value: Any,
        diskValues: [String: Any]?,
        memoryValues: [String: Any]
    ) -> Bool {
        switch key {
        case "astraClipConsent":
            return (value as? Bool) != false
        case "appleSpeechConsent":
            return (value as? String) != "denied"
        case "screenshotPolicy":
            return (value as? String) != ScreenshotPolicy.never.rawValue
        case "providerImageModes":
            let intendedModes = stringMap(value)
            let diskModes = diskValues.flatMap { $0["providerImageModes"] }.map(stringMap) ?? [:]
            let memoryModes = memoryValues["providerImageModes"].map(stringMap) ?? [:]
            let providers = Set(intendedModes.keys).union(diskModes.keys).union(memoryModes.keys)
            for provider in providers {
                let intendedRank = imageModeStrictnessRank(intendedModes[provider])
                let existingRank = max(
                    imageModeStrictnessRank(diskModes[provider]),
                    imageModeStrictnessRank(memoryModes[provider])
                )
                if intendedRank < existingRank {
                    return true
                }
            }
            return false
        case "modelInterpretsCommands":
            return (value as? Bool) != false
        case "confirmEveryChange", "mcpAccessBlocked":
            return (value as? Bool) != true
        case "localPushToTalk":
            return (value as? Bool) != true
        case "voiceAccuracy":
            return (value as? String) == VoiceAccuracy.appleOnly.rawValue
        case "handoverMode":
            guard let intended = value as? String,
                  intended == HandoverMode.ask.rawValue || intended == HandoverMode.stop.rawValue else {
                return true
            }
            let diskRank = handoverModeRank(diskValues?["handoverMode"] as? String)
            let memoryRank = handoverModeRank(memoryValues["handoverMode"] as? String)
            return handoverModeRank(intended) < max(diskRank, memoryRank)
        case "appsWithoutScreenshots":
            let intended = AppsWithoutScreenshots(saved: value)
            return [diskValues, memoryValues].contains { !intended.missing(from: AppsWithoutScreenshots(saved: $0?[key])).isEmpty }
        default:
            return false
        }
    }

    /// The apps without screenshots the file has and macOS doesn't return.
    static func appsOnlyInFile(_ file: [String: Any]?, returned: [String: Any]) -> [String] {
        let key = "appsWithoutScreenshots"
        return AppsWithoutScreenshots(saved: returned[key]).missing(from: AppsWithoutScreenshots(saved: file?[key]))
    }

    private static func stringMap(_ value: Any) -> [String: String] {
        if let exact = value as? [String: String] { return exact }
        if let anyMap = value as? [String: Any] { return anyMap.compactMapValues { $0 as? String } }
        return [:]
    }

    private static func imageModeStrictnessRank(_ raw: String?) -> Int {
        switch raw {
        case ProviderImageMode.never.rawValue: return 2
        case ProviderImageMode.always.rawValue: return 0
        default: return 1 // nil or automatic
        }
    }

    /// Runs after `SettingsGuard.check()` and `LegacyDataMigration.runIfNeeded`, before `AppSettings` is created.
    static func applyAtLaunch(
        store: SettingsStore,
        domain: String,
        fileURL: URL,
        markerStore: PrivacyMarkerStore,
        logSink: ((String) -> Void)? = nil
    ) -> PrivacyMarkersLaunchResult {
        let fileValues = SettingsFile.read(fileURL).values
        // Protected like by a marker, and with one: macOS may still put its older list into the file.
        let onlyInFile = appsOnlyInFile(fileValues, returned: store.values(of: domain)).map(PrivacyTightening.appWithoutScreenshots)
        let loaded = markerStore.load()
        if loaded != .damaged { onlyInFile.forEach { markerStore.record($0) } }
        let found = onlyInFile.map { PrivacyMarkerEntry.make($0, date: Date()) }
        switch loaded {
        case .missing where found.isEmpty:
            return .clean

        case .missing, .readable:
            var entries = found
            if case let .readable(saved) = loaded { entries = saved + found }
            guard !entries.isEmpty else {
                markerStore.removeFile()
                return .clean
            }
            var current = store.values(of: domain)
            var expected: [String: Any] = [:]
            var wroteToStore = false
            var enforcedKeys: Set<String> = []

            for entry in entries {
                let inDisk = fileValues.map { entry.matchesValues($0) } ?? false
                let inMemory = entry.matchesValues(current)
                if inDisk && inMemory {
                    continue
                }
                let applied = apply(entry: entry, to: store, current: &current)
                for (key, value) in applied {
                    expected[key] = value
                    enforcedKeys.insert(key)
                }
                wroteToStore = true
            }
            if wroteToStore {
                store.synchronize()
                let keyList = enforcedKeys.sorted().joined(separator: ", ")
                let line = "Applied privacy markers at launch for keys: \(keyList)"
                log.notice("\(line, privacy: .public)")
                logSink?(line)
            }
            let returned = store.values(of: domain)
            if let fileValues {
                markerStore.pruneConfirmed(file: fileValues, returned: returned)
            }
            let active = fileValues.map { values in entries.filter { !$0.isConfirmed(file: values, returned: returned) } } ?? entries
            return PrivacyMarkersLaunchResult(expectedOnDisk: expected, activeMarkers: active, damagedMarkersFile: false)

        case .damaged:
            var current = store.values(of: domain)
            let existingEngine = current["voiceAccuracy"] as? String
            let existingHandoverMode = current["handoverMode"] as? String
            let entries = PrivacyMarkerStore.allStrictEntries(date: Date(), preferredEngine: existingEngine,
                                                                   preferredHandoverMode: existingHandoverMode) + found
            var stricter: [String: Any] = [:]
            for entry in entries {
                let applied = apply(entry: entry, to: store, current: &current)
                for (key, value) in applied {
                    stricter[key] = value
                }
            }
            store.synchronize()
            let keyList = stricter.keys.sorted().joined(separator: ", ")
            let line = "Privacy markers file damaged; enforced stricter values for keys: \(keyList)"
            log.error("\(line, privacy: .public)")
            logSink?(line)
            return PrivacyMarkersLaunchResult(expectedOnDisk: stricter, activeMarkers: entries, damagedMarkersFile: true)
        }
    }

    private static func apply(entry: PrivacyMarkerEntry, to store: SettingsStore, current: inout [String: Any]) -> [String: Any] {
        let values = entry.strictValues(merging: current)
        var applied: [String: Any] = [:]
        for key in values.keys.sorted() {
            if let value = values[key] {
                if key == "handoverMode",
                   handoverModeRank(current[key] as? String) > handoverModeRank(value as? String) {
                    // Never downgrade a conscious `.stop` to `.ask`.
                    if let kept = current[key] { applied[key] = kept }
                    continue
                }
                store.set(value, forKey: key)
                current[key] = value
                applied[key] = value
            }
        }
        return applied
    }
}
