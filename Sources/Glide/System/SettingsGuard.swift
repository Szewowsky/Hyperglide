import Foundation
import GlideCore
import os

/// Settings that couldn't be read at launch. Nothing was changed.
struct SettingsProblem: Equatable {
    enum Kind: Equatable {
        /// The file can't be read as settings, whatever macOS returns.
        case damaged
        /// The file has these keys and macOS doesn't return them. Usually over after a restart of the Mac.
        case unread(keys: [String])
        /// New settings weren't saved and macOS returned the previous ones (file healthy and complete).
        case newSettingsLost
        /// macOS didn't accept new settings and there were no previous controlled settings to keep.
        case newSettingsNotAccepted
        /// Hyperglide couldn't write its own note file in its folder.
        case cannotWriteNote
    }

    let kind: Kind
    /// The settings of an earlier name of the app, which were about to be carried over.
    let isEarlierName: Bool
    /// The same failure was there before this Mac was last restarted.
    let survivedRestart: Bool
    /// nil when no copy could be made. Points to the sound copy when both a damaged file and healthy in-memory settings were copied.
    let copy: URL?
    /// True when `copy` itself is a damaged file rather than a sound plist.
    let copyIsDamaged: Bool

    init(kind: Kind, isEarlierName: Bool, survivedRestart: Bool, copy: URL?, copyIsDamaged: Bool? = nil) {
        self.kind = kind
        self.isEarlierName = isEarlierName
        self.survivedRestart = survivedRestart
        self.copy = copy
        self.copyIsDamaged = copyIsDamaged ?? (kind == .damaged && copy != nil)
    }

    /// A file that macOS just doesn't return is usually fine, so new settings are offered only after a restart.
    var offersNewSettings: Bool { kind == .damaged || kind == .newSettingsLost || survivedRestart }
}

/// Checks, before anything reads or writes a setting, that macOS returns the settings that are on disk. Without it a
/// passing fault of macOS looks like a new user, and the first launch writes over everything.
///
/// It keeps its own notes in the app's folder, because the settings are what can't be trusted here.
struct SettingsGuard {
    enum Start: Equatable {
        /// `startedFresh`: the user once chose new settings, so earlier names are never carried over.
        case ready(startedFresh: Bool)
        case problem(SettingsProblem)
    }

    enum PendingSave: Equatable {
        /// Waiting for macOS to flush the new settings (identifier + all stricter keys) to the plist file.
        case newSettings(id: String)
        /// Waiting for macOS to flush the stricter privacy values together with all keys macOS returned before the change.
        case keepPrevious(expectedKeys: Set<String>)
    }

    enum SaveConfirmation: Equatable {
        case waiting
        case confirmed
        case noNote
    }

    enum NewSettings: Equatable {
        /// macOS accepted the change in memory; wait for proof in the plist file before closing the note and relaunching.
        case waiting(PendingSave)
        /// The failure is gone or is another one now: nothing was cleared, and the app should look again.
        case lookAgain
        /// There is no sure copy: nothing was cleared.
        case noCopy
        /// The app's folder can't be written to: nothing was cleared.
        case noNote
        /// macOS didn't take them. The next launch asks what to do.
        case notAccepted
    }

    let domain: String
    let earlierDomains: [String]
    /// ~/Library/Preferences
    let preferences: URL
    /// The app's own folder.
    let folder: URL
    let store: SettingsStore
    /// Another one after every restart of the Mac; nil when unknown.
    let bootSession: String?
    var now: () -> Date = Date.init

    private static let log = Logger(subsystem: "app.hyperglide", category: "settings")

    /// nil for `swift run`, which has no bundle id and keeps settings of its own.
    static var live: SettingsGuard? {
        let files = FileManager.default
        guard let bundleID = Bundle.main.bundleIdentifier,
              !RenameMigration.sources.contains(where: { $0.defaultsDomain == bundleID }) else { return nil }
        let library = files.urls(for: .libraryDirectory, in: .userDomainMask).first
            ?? files.homeDirectoryForCurrentUser.appendingPathComponent("Library")
        let support = files.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? library.appendingPathComponent("Application Support")
        return SettingsGuard(domain: bundleID, earlierDomains: RenameMigration.sources.map(\.defaultsDomain),
                             preferences: library.appendingPathComponent("Preferences"),
                             folder: support.appendingPathComponent(RenameMigration.newSupportFolder),
                             store: SystemSettingsStore(defaults: .standard), bootSession: Self.currentBootSession)
    }

    /// The one order of a launch: the check first, then whatever carries old data over, then the app. With a problem
    /// neither of them runs.
    static func start(_ settingsGuard: SettingsGuard?, carryOver: (_ startedFresh: Bool) -> Void, launch: () -> Void,
                      showProblem: (SettingsProblem) -> Void) {
        switch settingsGuard?.check() ?? .ready(startedFresh: false) {
        case let .ready(startedFresh):
            carryOver(startedFresh)
            launch()
        case let .problem(problem):
            showProblem(problem)
        }
    }

    var copies: SettingsCopies { SettingsCopies(folder: folder.appendingPathComponent("SettingsCopies")) }

    /// Keys that must all be present alongside `startedFreshKey` before a fresh start is considered complete.
    static let requiredFreshKeys: Set<String> = Set(AppSettings.strictPrivacy.keys)
        .union([RenameMigration.keychainDoneKey, APIKeyStore.legacyBindingsKey])

    // MARK: The check

    func check() -> Start {
        let own = SettingsFile.read(file(of: domain)), returned = store.values(of: domain)
        var freshStart = freshStartNote.load()
        var newSettingsNotOnDisk = false
        // A.1: if a fresh start is waiting for confirmation and already reached disk or memory, handle it first.
        if let unsaved = freshStart, !unsaved.isSaved {
            if unsaved.isIn(own.values) {
                // Done, also when the note can't be written now: the next start writes it.
                var savedNote = unsaved
                savedNote.isSaved = true
                _ = freshStartNote.save(savedNote)
                freshStart = savedNote
            } else if unsaved.isIn(returned) {
                // macOS has the new settings and hasn't written them yet: the file is still the old one.
                newSettingsNotOnDisk = true
            }
        }
        // A.2: in every other case, run the normal file check (damaged / unread) first.
        if !newSettingsNotOnDisk, let problem = problem(in: own, of: domain, returned: returned) { return .problem(problem) }

        // A.3: only when the normal file check found nothing and the note is still open, decide quiet finish vs newSettingsLost.
        if let unsaved = freshStart, !unsaved.isSaved, !newSettingsNotOnDisk {
            if hasNoPreviousControlledSettings(file: own, returned: returned) {
                Self.log.notice("New settings were never saved and no previous controlled settings are present; finishing quietly")
                switch replaceSettings() {
                case .waiting:
                    return .ready(startedFresh: true)
                case .noNote:
                    return .problem(SettingsProblem(kind: .cannotWriteNote, isEarlierName: false,
                                                    survivedRestart: false, copy: nil, copyIsDamaged: false))
                case .notAccepted, .noCopy, .lookAgain:
                    return .problem(SettingsProblem(kind: .newSettingsNotAccepted, isEarlierName: false,
                                                    survivedRestart: false, copy: nil, copyIsDamaged: false))
                }
            } else {
                Self.log.notice("New settings were never saved; macOS returned the previous settings")
                let backedUp = makeBackup(file: own, of: domain, returned: returned)
                if !backedUp.backup.isComplete { Self.log.error("Couldn't copy all settings") }
                return .problem(SettingsProblem(kind: .newSettingsLost, isEarlierName: false, survivedRestart: false,
                                                copy: backedUp.shown, copyIsDamaged: backedUp.isDamaged))
            }
        }

        let startedFresh = freshStart != nil || returned[ControlledSettings.startedFreshKey] != nil
        // As `LegacyDataMigration` reads it: earlier names matter only until their settings were carried over.
        if !startedFresh, returned[RenameMigration.defaultsDoneKey] as? Bool != true {
            for earlier in earlierDomains {
                let earlierFile = SettingsFile.read(file(of: earlier))
                let earlierReturned = store.values(of: earlier)
                if case .missing = earlierFile {} else {
                    if let problem = problem(in: earlierFile, of: earlier, returned: earlierReturned) { return .problem(problem) }
                }
                // If Glide already carried Freefall over, any leftover Freefall file is obsolete and must not block launch.
                if earlierReturned[RenameMigration.legacyDefaultsDoneKey] as? Bool == true { break }
            }
        }
        failureNote.remove()
        if freshStart == nil || freshStart?.isSaved == true { copies.prune(protecting: freshStart?.copies ?? []) }
        return .ready(startedFresh: startedFresh)
    }

    private func file(of domain: String) -> URL { preferences.appendingPathComponent("\(domain).plist") }

    private static func satisfiesStrictPrivacy(key: String, value: Any?, expected: Any) -> Bool {
        if key == "handoverMode" {
            return PrivacyMarkers.handoverModeRank(value as? String) >= PrivacyMarkers.handoverModeRank(expected as? String)
        }
        return (value as? NSObject) == (expected as? NSObject)
    }

    /// True when the controlled keys present are strictly a subset of what `replaceSettings()` writes (never user settings).
    private func isOnlyPartialNewSettings(_ values: [String: Any]) -> Bool {
        let controlled = values.filter { ControlledSettings.keys.contains($0.key) }
        guard !controlled.isEmpty else { return false }
        let strict = AppSettings.strictPrivacy
        return controlled.allSatisfy { key, value in
            if let expected = strict[key] { return Self.satisfiesStrictPrivacy(key: key, value: value, expected: expected) }
            if key == RenameMigration.keychainDoneKey || key == RenameMigration.defaultsDoneKey { return value as? Bool == true }
            if key == APIKeyStore.legacyBindingsKey { return (value as? [String: Data])?.isEmpty == true }
            if key == ControlledSettings.startedFreshKey { return value is String }
            return false
        }
    }

    private func hasNoPreviousControlledSettings(file: SettingsFile, returned: [String: Any]) -> Bool {
        let fileHasPrevious: Bool = switch file {
        case .missing: false
        case .damaged: true
        case let .readable(_, values):
            !Set(values.keys).isDisjoint(with: ControlledSettings.keys) && !isOnlyPartialNewSettings(values)
        }
        let memoryHasPrevious = !Set(returned.keys).isDisjoint(with: ControlledSettings.keys)
            && !isOnlyPartialNewSettings(returned)
        return !fileHasPrevious && !memoryHasPrevious
    }

    private struct Backup {
        let file: URL?
        let memory: URL?
        let fileRequired: Bool
        let memoryRequired: Bool

        var isComplete: Bool { (!fileRequired || file != nil) && (!memoryRequired || memory != nil) }
    }

    private func makeBackup(file: SettingsFile, of domain: String,
                            returned: [String: Any]) -> (backup: Backup, shown: URL?, isDamaged: Bool) {
        let fileRequired: Bool = if case .missing = file { false } else { true }
        let fileCopy: URL? = fileRequired
            ? file.data.flatMap { copies.keep($0, of: domain, now: now()) }
            : nil

        let returnedHasControlled = !Set(returned.keys).isDisjoint(with: ControlledSettings.keys)
        let returnedDiffers: Bool = switch file {
        case .missing, .damaged: true
        case let .readable(_, values): !NSDictionary(dictionary: values).isEqual(to: returned)
        }
        let memoryRequired = returnedHasControlled && returnedDiffers && !isOnlyPartialNewSettings(returned)
        let memoryCopy: URL?
        if memoryRequired {
            if let data = try? PropertyListSerialization.data(fromPropertyList: returned, format: .binary, options: 0),
               let saved = copies.keep(data, of: domain, now: now()),
               SettingsFile.read(saved).values != nil {
                memoryCopy = saved
            } else {
                memoryCopy = nil
            }
        } else {
            memoryCopy = nil
        }

        let shown: URL?, isDamaged: Bool
        if case .damaged = file {
            if let memoryCopy {
                shown = memoryCopy
                isDamaged = false
            } else {
                shown = fileCopy
                isDamaged = fileCopy != nil
            }
        } else {
            shown = fileCopy ?? memoryCopy
            isDamaged = false
        }
        return (Backup(file: fileCopy, memory: memoryCopy, fileRequired: fileRequired, memoryRequired: memoryRequired),
                shown, isDamaged)
    }

    private func problem(in file: SettingsFile, of domain: String, returned: [String: Any]) -> SettingsProblem? {
        let kind: SettingsProblem.Kind, survived: Bool
        switch file {
        case .missing:
            return nil
        case .damaged:
            kind = .damaged
            survived = false
            Self.log.error("The settings file of \(domain, privacy: .public) is damaged")
        case let .readable(_, values):
            let unread = ControlledSettings.unread(file: values, returned: returned)
            guard !unread.isEmpty else { return nil }
            kind = .unread(keys: unread)
            survived = survivedRestart(domain, unread)
            Self.log.error("macOS doesn't return settings of \(domain, privacy: .public): \(unread.joined(separator: ", "), privacy: .public)")
        }
        let backedUp = makeBackup(file: file, of: domain, returned: returned)
        if !backedUp.backup.isComplete { Self.log.error("Couldn't copy the settings file") }
        return SettingsProblem(kind: kind, isEarlierName: domain != self.domain, survivedRestart: survived,
                               copy: backedUp.shown, copyIsDamaged: backedUp.isDamaged)
    }

    // MARK: New settings

    /// Starts over, after the user confirmed it: a sure copy, a note in the app's folder, and only then the settings are
    /// cleared, through macOS. API keys and the Shelf aren't settings and stay.
    func startWithNewSettings() -> NewSettings {
        // Again, from the file as it is now: it may be fine by now.
        guard case let .problem(problem) = check(), problem.offersNewSettings else { return .lookAgain }
        guard problem.copy != nil else { return .noCopy }
        return replaceSettings()
    }

    /// Keeps the previous settings that macOS returned, tightening only the seven privacy settings and consents.
    /// Re-verifies all A.3 preconditions and a complete copy before writing anything. The note stays open until `confirmSave`.
    func keepPreviousSettings() -> NewSettings {
        guard case let .problem(problem) = check(), problem.kind == .newSettingsLost else { return .lookAgain }
        guard let note = freshStartNote.load(), !note.isSaved else { return .lookAgain }
        let own = SettingsFile.read(file(of: domain)), returned = store.values(of: domain)
        switch own {
        case .damaged:
            return .lookAgain
        case let .readable(_, fileValues):
            guard ControlledSettings.unread(file: fileValues, returned: returned).isEmpty else { return .lookAgain }
        case .missing:
            break
        }
        guard !hasNoPreviousControlledSettings(file: own, returned: returned) else { return .lookAgain }
        let backedUp = makeBackup(file: own, of: domain, returned: returned)
        guard backedUp.backup.isComplete, backedUp.shown != nil else { return .noCopy }

        let expectedKeys = Set(returned.keys)
        var stricter = AppSettings.strictPrivacy
        if PrivacyMarkers.handoverModeRank(returned["handoverMode"] as? String)
            > PrivacyMarkers.handoverModeRank(stricter["handoverMode"] as? String),
           let keptMode = returned["handoverMode"] {
            stricter["handoverMode"] = keptMode
        }
        for (key, value) in stricter.sorted(by: { $0.key < $1.key }) { store.set(value, forKey: key) }
        store.synchronize()
        let accepted = store.values(of: domain)
        guard stricter.allSatisfy({ Self.satisfiesStrictPrivacy(key: $0.key, value: accepted[$0.key], expected: $0.value) }),
              expectedKeys.allSatisfy({ accepted[$0] != nil }) else {
            Self.log.error("macOS didn't take the stricter privacy settings")
            return .notAccepted
        }
        Self.log.notice("Wrote stricter privacy settings; waiting for disk confirmation")
        return .waiting(.keepPrevious(expectedKeys: expectedKeys))
    }

    /// Checks whether the plist file on disk now proves `pending`. Only then closes the note (`isSaved = true`).
    func confirmSave(_ pending: PendingSave) -> SaveConfirmation {
        guard let fileValues = SettingsFile.read(file(of: domain)).values else { return .waiting }
        switch pending {
        case let .newSettings(id):
            var note = freshStartNote.load().flatMap { $0.id == id ? $0 : nil } ?? FreshStart(id: id, isSaved: false)
            guard note.isIn(fileValues) else { return .waiting }
            note.isSaved = true
            guard freshStartNote.save(note) else { return .noNote }
            Self.log.notice("Confirmed new settings on disk")
        case let .keepPrevious(expectedKeys):
            guard AppSettings.strictPrivacy.allSatisfy({ Self.satisfiesStrictPrivacy(key: $0.key, value: fileValues[$0.key], expected: $0.value) }),
                  expectedKeys.allSatisfy({ fileValues[$0] != nil }) else { return .waiting }
            var note = freshStartNote.load() ?? FreshStart(id: "", isSaved: false)
            note.isSaved = true
            guard freshStartNote.save(note) else { return .noNote }
            Self.log.notice("Confirmed stricter privacy settings on disk")
        }
        failureNote.remove()
        return .confirmed
    }

    private func replaceSettings() -> NewSettings {
        let own = SettingsFile.read(file(of: domain)), returned = store.values(of: domain)
        let backedUp = makeBackup(file: own, of: domain, returned: returned)
        guard backedUp.backup.isComplete else { return .noCopy }

        // The window promises to keep them. After a try that failed the first ones are still the user's settings.
        let earlier = freshStartNote.load().flatMap { $0.isSaved ? nil : $0.copies } ?? []
        let used = [own.values.map(isOnlyPartialNewSettings) == true ? nil : backedUp.backup.file, backedUp.backup.memory]
            .compactMap { $0?.lastPathComponent }.filter { !earlier.contains($0) }
        let start = FreshStart(id: UUID().uuidString, isSaved: false, copies: Array((earlier + used).prefix(2)))
        guard freshStartNote.save(start) else { return .noNote }

        var values = AppSettings.strictPrivacy
        values[ControlledSettings.startedFreshKey] = start.id
        values[RenameMigration.keychainDoneKey] = true
        // An old key without an address must not get today's: the user is asked where it may go.
        values[APIKeyStore.legacyBindingsKey] = [String: Data]()
        // Left out when the folders of an earlier name haven't been moved yet: the Shelf is in there.
        let foldersMigrated = (own.values?[RenameMigration.defaultsDoneKey] as? Bool == true)
            || (returned[RenameMigration.defaultsDoneKey] as? Bool == true)
        if foldersMigrated { values[RenameMigration.defaultsDoneKey] = true }

        store.removeAll(from: domain)
        let orderedKeys = values.keys.filter { $0 != ControlledSettings.startedFreshKey }.sorted()
            + [ControlledSettings.startedFreshKey]
        for key in orderedKeys {
            if let value = values[key] { store.set(value, forKey: key) }
        }
        store.synchronize()

        let accepted = store.values(of: domain)
        guard Set(accepted.keys).intersection(ControlledSettings.keys) == Set(values.keys),
              values.allSatisfy({ ($0.value as? NSObject) == (accepted[$0.key] as? NSObject) }) else {
            Self.log.error("macOS didn't take the new settings")
            // Some may be there, the id included, next to an old consent. That id must never pass for a finished start.
            _ = freshStartNote.save(FreshStart(id: UUID().uuidString, isSaved: false, copies: start.copies))
            return .notAccepted
        }
        Self.log.notice("Wrote new settings; waiting for disk confirmation")
        return .waiting(.newSettings(id: start.id))
    }

    /// Whether the file has the new settings by now. True when there is nothing to wait for.
    func confirmNewSettings() -> Bool {
        guard var note = freshStartNote.load(), !note.isSaved else { return true }
        guard note.isIn(SettingsFile.read(file(of: domain)).values) else { return false }
        note.isSaved = true
        guard freshStartNote.save(note) else { return false }
        failureNote.remove()
        return true
    }

    /// After new settings: remembers that they reached the disk. macOS writes every 10 s.
    func watchNewSettings() {
        guard !confirmNewSettings() else { return }
        Task.detached(priority: .utility) {
            for wait in [15, 15, 30, 60] {
                try? await Task.sleep(for: .seconds(wait))
                if self.confirmNewSettings() { return }
            }
        }
    }

    // MARK: Notes in the app's folder

    /// The user chose new settings. Stays for good: settings and keys of earlier names are never carried over again.
    struct FreshStart: Codable, Equatable {
        /// Saved with the new settings too, which tells them from those of an earlier new start.
        var id: String
        /// The new settings were seen in the file (or closed by choosing to keep previous ones).
        var isSaved: Bool
        /// The copies of the settings it replaced, by file name. Tidying up never deletes them.
        var copies: [String]?

        func isIn(_ values: [String: Any]?) -> Bool {
            guard let values, values[ControlledSettings.startedFreshKey] as? String == id else { return false }
            return SettingsGuard.requiredFreshKeys.allSatisfy { values[$0] != nil }
        }
    }

    /// Settings macOS didn't return, by name, and the run of the Mac in which that was first seen.
    struct ReadFailure: Codable, Equatable {
        var domain: String
        var keys: [String]
        var bootSession: String
    }

    private var freshStartNote: Note<FreshStart> {
        // Unreadable: it was written once, so the user did start over. Nothing is cleared again.
        Note(url: folder.appendingPathComponent("SettingsState/fresh-start.json"), whenUnreadable: FreshStart(id: "", isSaved: true))
    }

    private var failureNote: Note<ReadFailure> {
        Note(url: folder.appendingPathComponent("SettingsState/read-failure.json"), whenUnreadable: nil)
    }

    /// Whether one of these settings already wasn't returned before the Mac was last restarted. Remembers them if not.
    private func survivedRestart(_ domain: String, _ unread: [String]) -> Bool {
        guard let bootSession else { return false }
        var failure = ReadFailure(domain: domain, keys: unread, bootSession: bootSession)
        if let earlier = failureNote.load(), earlier.domain == domain {
            if earlier.bootSession == bootSession {
                failure.keys = Set(earlier.keys + unread).sorted()
            } else if !Set(earlier.keys).isDisjoint(with: unread) {
                return true
            }
            if failure == earlier { return false }
        }
        _ = failureNote.save(failure)
        return false
    }

    private struct Note<Content: Codable & Equatable> {
        let url: URL
        let whenUnreadable: Content?

        func load() -> Content? {
            var info = stat()
            guard lstat(url.path, &info) == 0 else { return nil }
            guard let data = try? Data(contentsOf: url), let content = try? JSONDecoder().decode(Content.self, from: data) else {
                return whenUnreadable
            }
            return content
        }

        /// True once the note was read back.
        func save(_ content: Content) -> Bool {
            guard let data = try? JSONEncoder().encode(content) else { return false }
            return PrivacyMarkerStore.writeVerified(data, to: url)
        }

        func remove() {
            try? FileManager.default.removeItem(at: url)
        }
    }

    private static var currentBootSession: String? {
        var size = 0
        guard sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0) == 0, size > 1 else { return nil }
        var text = [CChar](repeating: 0, count: size)
        guard sysctlbyname("kern.bootsessionuuid", &text, &size, nil, 0) == 0 else { return nil }
        return String(cString: text)
    }
}
