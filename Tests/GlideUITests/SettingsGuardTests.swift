import Foundation
import GlideTestSupport
import XCTest
@testable import GlideCore
@testable import Glide

/// A Mac made of preferences in memory and settings files in a temporary folder. Memory and files are apart, as on a real
/// Mac: a change reaches the file only with `writeToDisk`.
final class FakeSettingsMac: SettingsStore {
    let root: URL
    let domain = "app.hyperglide.mac.test-\(UUID().uuidString)"
    let glide = "app.glide.mac.test-\(UUID().uuidString)"
    let freefall = "app.freefall.mac.test-\(UUID().uuidString)"
    var bootSession: String? = "boot-1"
    /// Settings macOS has but doesn't return.
    var unread: Set<String> = []
    var returnsNothing = false
    var refusesChanges = false
    /// Keys macOS silently ignores during `set(_:forKey:)` (simulates partial writes).
    var ignoredWriteKeys: Set<String> = []
    /// macOS silently keeps the settings it was told to remove.
    var ignoresRemoval = false
    private(set) var changes: [String] = []
    private var time = Date(timeIntervalSince1970: 1_800_000_000)

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("hyperglide-settings-\(UUID().uuidString)", isDirectory: true)
        for folder in [preferences, support, caches] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
    }

    func remove() {
        for name in [domain, glide, freefall] { InMemoryDefaults().removePersistentDomain(forName: name) }
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        try? FileManager.default.removeItem(at: root)
    }

    var preferences: URL { root.appendingPathComponent("Preferences", isDirectory: true) }
    var support: URL { root.appendingPathComponent("Application Support", isDirectory: true) }
    var caches: URL { root.appendingPathComponent("Caches", isDirectory: true) }
    var folder: URL { support.appendingPathComponent("Hyperglide", isDirectory: true) }
    var defaults: UserDefaults { InMemoryDefaults(suiteName: domain)! }

    func file(_ name: String? = nil) -> URL { preferences.appendingPathComponent("\(name ?? domain).plist") }

    /// A new one for every launch.
    var guardian: SettingsGuard {
        SettingsGuard(domain: domain, earlierDomains: [glide, freefall], preferences: preferences, folder: folder, store: self,
                      bootSession: bootSession, now: { [unowned self] in self.time += 1; return self.time })
    }

    func save(_ values: [String: Any], in name: String? = nil) { defaults.setPersistentDomain(values, forName: name ?? domain) }

    /// What macOS does every 10 s.
    func writeToDisk(_ name: String? = nil) throws {
        let values = defaults.persistentDomain(forName: name ?? domain) ?? [:]
        try PropertyListSerialization.data(fromPropertyList: values, format: .binary, options: 0).write(to: file(name))
    }

    /// Simulates a Mac restart losing unflushed in-memory changes: memory is reloaded from the plist on disk.
    func loseMemoryToDisk(_ name: String? = nil) {
        let target = name ?? domain
        if let onDisk = SettingsFile.read(file(target)).values {
            defaults.setPersistentDomain(onDisk, forName: target)
        } else {
            defaults.removePersistentDomain(forName: target)
        }
    }

    func damageFile(_ name: String? = nil, text: String = "bplist00 cut off") throws { try Data(text.utf8).write(to: file(name)) }

    // MARK: SettingsStore

    func values(of name: String) -> [String: Any] {
        returnsNothing ? [:] : (defaults.persistentDomain(forName: name) ?? [:]).filter { !unread.contains($0.key) }
    }

    func removeAll(from name: String) {
        changes.append("remove \(name)")
        if !refusesChanges, !ignoresRemoval { defaults.removePersistentDomain(forName: name) }
    }

    func set(_ value: Any, forKey key: String) {
        changes.append(key)
        if !refusesChanges, !ignoredWriteKeys.contains(key) { defaults.set(value, forKey: key) }
    }

    func synchronize() {}
}

final class SettingsGuardTests: XCTestCase {
    private var mac: FakeSettingsMac!

    override func setUpWithError() throws { mac = try FakeSettingsMac() }
    override func tearDown() { mac.remove() }

    private let saved: [String: Any] = [
        "model": "codex/gpt-6.3-astra", "hasCompletedOnboarding": true, "aiActivationState": "activated",
        "migration.aiActivationState.v060": true, "astraClipConsent": true, "appleSpeechConsent": "granted",
        "screenshotPolicy": "always", "modelInterpretsCommands": true, "confirmEveryChange": false,
        "localPushToTalk": false, "voiceAccuracy": "appleOnly", "customInstructions": "tajne",
        RenameMigration.defaultsDoneKey: true, RenameMigration.keychainDoneKey: true,
    ]

    private func problem(_ message: String = "", file: StaticString = #filePath, line: UInt = #line) throws -> SettingsProblem {
        guard case let .problem(problem) = mac.guardian.check() else {
            XCTFail("the start went on. \(message)", file: file, line: line)
            throw CocoaError(.coderInvalidValue)
        }
        return problem
    }

    private func bytes(_ url: URL?) throws -> Data { try Data(contentsOf: XCTUnwrap(url)) }

    @discardableResult
    private func expectWaiting(_ result: SettingsGuard.NewSettings, _ message: String = "",
                               file: StaticString = #filePath, line: UInt = #line) throws -> SettingsGuard.PendingSave {
        guard case let .waiting(pending) = result else {
            XCTFail("expected .waiting, got \(result). \(message)", file: file, line: line)
            throw CocoaError(.coderInvalidValue)
        }
        return pending
    }

    // MARK:, what counts as a failure

    func testSettingsThatAreReadStartTheApp() throws {
        mac.save(saved)
        try mac.writeToDisk()
        XCTAssertEqual(mac.guardian.check(), .ready(startedFresh: false))
        XCTAssertFalse(FileManager.default.fileExists(atPath: mac.folder.path), "a normal start leaves nothing behind")
    }

    func testNoFileIsANewUser() {
        XCTAssertEqual(mac.guardian.check(), .ready(startedFresh: false))
    }

    func testAnEmptyReadIsAFailureAndTheFileIsCopied() throws {
        mac.save(saved)
        try mac.writeToDisk()
        mac.returnsNothing = true
        let problem = try problem()
        XCTAssertEqual(problem.kind, .unread(keys: saved.keys.sorted()))
        XCTAssertFalse(problem.isEarlierName)
        XCTAssertEqual(try bytes(problem.copy), try bytes(mac.file()))
        XCTAssertEqual(mac.changes, [])
    }

    func testOneMissingSettingIsEnough() throws {
        mac.save(saved)
        try mac.writeToDisk()
        for key in saved.keys {
            mac.unread = [key]
            XCTAssertEqual(try problem(key).kind, .unread(keys: [key]))
        }
    }

    func testADamagedFileIsAFailureWhateverMacOSReturns() throws {
        mac.save(saved)
        try mac.writeToDisk()
        let whole = try bytes(mac.file())
        for data in [Data(), Data("nonsense".utf8), whole.prefix(whole.count / 2), Data("<?xml version=\"1.0\"?><plist><dict><key>a".utf8),
                     try PropertyListSerialization.data(fromPropertyList: ["a list"], format: .xml, options: 0)] {
            try data.write(to: mac.file())
            for returnsNothing in [false, true] {
                mac.returnsNothing = returnsNothing
                let problem = try problem("\(data.count) bytes")
                XCTAssertEqual(problem.kind, .damaged)
                if returnsNothing {
                    XCTAssertEqual(try bytes(problem.copy), data)
                    XCTAssertTrue(problem.copyIsDamaged)
                } else {
                    XCTAssertFalse(problem.copyIsDamaged)
                    XCTAssertEqual(SettingsFile.read(try XCTUnwrap(problem.copy)).values?["model"] as? String, "codex/gpt-6.3-astra")
                    XCTAssertTrue(try mac.guardian.copies.all().contains { try bytes($0) == data })
                }
            }
        }
    }

    func testAFileOutOfReachIsNoNewUser() throws {
        mac.save(saved)
        try mac.writeToDisk()
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: mac.file().path)
        mac.returnsNothing = true
        let problem = try problem()
        XCTAssertEqual(problem.kind, .damaged)
        XCTAssertNil(problem.copy)
        XCTAssertEqual(mac.guardian.startWithNewSettings(), .noCopy)
        XCTAssertEqual(mac.changes, [])
    }

    func testOnlyHyperglideSettingsCount() throws {
        let others: [String: Any] = [
            "NSWindow Frame GlideSettingsWindow": "0 0 1 1", "AppleLanguages": ["pl"], "NSNavLastRootDirectory": "~", "CommandBarAnchor": "center",
            "orbPlaces": Data([1]), "updateSnoozedUntil": Date(), "httpModel.reasoningEffort.https://a.b|m": "low",
            "cropScreenshotsToWindow": true, "keepScreenStreamWarm": true, "perfLogEnabled": true,
        ]
        mac.save(others)
        try mac.writeToDisk()
        mac.returnsNothing = true
        XCTAssertEqual(mac.guardian.check(), .ready(startedFresh: false))
    }

    func testEarlierNamesAreCheckedBeforeTheirSettingsAreCarriedOver() throws {
        for name in [mac.glide, mac.freefall] {
            mac.save(["model": "haiku", "effort": "high"], in: name)
            try mac.writeToDisk(name)
            XCTAssertEqual(mac.guardian.check(), .ready(startedFresh: false))

            mac.unread = ["effort"]
            var found = try problem()
            XCTAssertEqual(found.kind, .unread(keys: ["effort"]))
            XCTAssertTrue(found.isEarlierName)
            XCTAssertEqual(try bytes(found.copy), try bytes(mac.file(name)))
            mac.unread = []

            try mac.damageFile(name)
            found = try problem()
            XCTAssertEqual(found.kind, .damaged)
            XCTAssertTrue(found.isEarlierName && found.offersNewSettings)

            // Once carried over, the old file no longer matters.
            mac.save([RenameMigration.defaultsDoneKey: true])
            XCTAssertEqual(mac.guardian.check(), .ready(startedFresh: false))
            mac.save([:])
            try FileManager.default.removeItem(at: mac.file(name))
        }
    }

    // MARK:, a quick restart

    func testAChangeNotYetOnDiskIsNoFailure() throws {
        mac.save(["model": "sonnet"])
        try mac.writeToDisk()
        mac.save(saved) // new keys and another value, the file is still the old one
        XCTAssertEqual(mac.guardian.check(), .ready(startedFresh: false))
    }

    /// Every setting is changed and then put back to nothing. Were one removed, the file, 10 s behind, would still have it.
    @MainActor
    func testNoCheckedSettingIsEverRemoved() throws {
        let settings = AppSettings(defaults: mac.defaults, preferredLanguages: ["pl-PL"])
        defer { AppLocalization.shared.resetToSystem() }
        settings.activateAI(model: "openrouter/a/b")
        settings.providerBaseURLs = ["ollama": "http://localhost:1"]
        settings.providerImageModes = ["codex": "never"]
        settings.selectedEffort = "high"
        settings.appearance.apply(.aurora)
        settings.commandAliases = [CommandAlias(phrase: "raz")]
        settings.setDisabledCommands([.marker])
        settings.setAppleSpeechConsent(.granted)
        settings.astraClipConsent = true
        settings.voiceLocale = "pl-PL"
        settings.customInstructions = "a"
        settings.interfaceLanguage = .polish
        _ = settings.hideProvider("ollama")
        settings.markProviderSaved("codex")
        settings.markProviderSaved(AppSettings.claudeProviderID)
        settings.setHandoverSuccessorModelSelection("codex/gpt-6.2-sol", for: .claude)
        settings.setHandoverSuccessorModelSelection("opus", for: .codex)
        let recent = RecentModelPairs(defaults: mac.defaults)
        recent.note(model: "sonnet", effort: "low")
        let keys = APIKeyStore(legacyDefaults: mac.defaults)
        keys.recordLegacyAddresses(["openai": try XCTUnwrap(URL(string: "https://api.openai.com"))])
        try mac.writeToDisk()
        let onDisk = Set(try XCTUnwrap(SettingsFile.read(mac.file()).values).keys).intersection(ControlledSettings.keys)
        XCTAssertGreaterThan(onDisk.count, 15)
        XCTAssertTrue(onDisk.contains("handoverClaudeSuccessorModel"))
        XCTAssertTrue(onDisk.contains("handoverCodexSuccessorModel"))

        settings.resetAIActivation()
        settings.model = ""
        settings.providerBaseURLs = [:]
        settings.providerImageModes = [:]
        settings.appearance = AppearanceStyle()
        settings.commandAliases = []
        settings.setDisabledCommands([])
        settings.setAppleSpeechConsent(.denied)
        settings.astraClipConsent = false
        settings.conversationHotKey = nil
        settings.astraClipHotKey = nil
        settings.voiceLocale = ""
        settings.customInstructions = ""
        settings.interfaceLanguage = .system
        settings.restoreProvider("ollama")
        settings.setHandoverSuccessorModelSelection("", for: .claude)
        settings.setHandoverSuccessorModelSelection("", for: .codex)
        XCTAssertEqual(mac.guardian.check(), .ready(startedFresh: false))
    }

    func testTheListHasEverySettingAppSettingsSaves() throws {
        let source = try String(contentsOf: Self.sources.appendingPathComponent("Glide/Contracts/AppSettings.swift"), encoding: .utf8)
        var names = Set<String>()
        for block in source.components(separatedBy: "private enum ").dropFirst() where block.prefix(while: { $0 != " " }).hasSuffix("Keys") {
            let body = try XCTUnwrap(block.components(separatedBy: "\n    }").first)
            for line in body.components(separatedBy: "\n") where line.contains("static let") {
                names.insert(try XCTUnwrap(line.components(separatedBy: "\"").dropFirst().first, line))
            }
        }
        names.remove("doForMe") // a value
        XCTAssertGreaterThan(names.count, 45)
        XCTAssertEqual(names, Set(AppSettings.savedKeys))
        XCTAssertEqual(AppSettings.savedKeys.count, Set(AppSettings.savedKeys).count)
        XCTAssertTrue(ControlledSettings.keys.isSuperset(of: names))
        XCTAssertTrue(ControlledSettings.keys.isSuperset(of: Set(AppSettings.strictPrivacy.keys)))
        for key in ["CommandBarAnchor", "orbPlaces", "updateSnoozedUntil", "perfLogEnabled"] {
            XCTAssertFalse(ControlledSettings.keys.contains(key), key)
        }
    }

    // MARK: Copies

    func testCopiesAreNotDeletedDuringFailureAndPrunedToThreeOnHealthyStart() throws {
        mac.save(saved)
        try mac.writeToDisk()
        mac.returnsNothing = true
        let first = try XCTUnwrap(problem().copy), firstBytes = try bytes(first)
        XCTAssertEqual(try problem().copy, first, "the same file isn't copied twice")
        XCTAssertEqual(mac.guardian.copies.all().count, 1)

        for number in 1...6 {
            if number.isMultiple(of: 2) {
                mac.save(["model": "m\(number)"])
                try mac.writeToDisk()
            } else {
                try mac.damageFile(text: "damaged \(number)")
            }
            let copy = try XCTUnwrap(problem().copy)
            XCTAssertEqual(try bytes(copy), try bytes(mac.file()))
        }
        XCTAssertEqual(mac.guardian.copies.all().count, 7, "nothing is deleted during failures")

        // A healthy start with no open note prunes back to at most 3 copies, keeping the oldest sound copy.
        mac.save(["model": "healthy"])
        try mac.writeToDisk()
        mac.returnsNothing = false
        XCTAssertEqual(mac.guardian.check(), .ready(startedFresh: false))

        let copies = mac.guardian.copies.all()
        XCTAssertEqual(copies.count, 3)
        XCTAssertTrue(copies.map(\.lastPathComponent).contains(first.lastPathComponent))
        XCTAssertEqual(try bytes(first), firstBytes)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: first.path)[.posixPermissions] as? Int, 0o600)
    }

    func testCopiesOnlyEverDeleteCopies() throws {
        let copies = mac.guardian.copies
        try FileManager.default.createDirectory(at: copies.folder, withIntermediateDirectories: true)
        let own = copies.folder.appendingPathComponent("moje.plist")
        try Data("a".utf8).write(to: own)
        for number in 0..<6 {
            XCTAssertNotNil(copies.keep(Data("\(number)".utf8), of: "a.b", now: Date(timeIntervalSince1970: 1_800_000_000)))
        }
        copies.prune()
        XCTAssertEqual(copies.all().count, 3)
        XCTAssertTrue(FileManager.default.fileExists(atPath: own.path))
    }

    // MARK:, the order of a launch

    func testAProblemStopsTheLaunchBeforeAnythingElse() throws {
        func launch() -> [String] {
            var log: [String] = []
            SettingsGuard.start(mac.guardian, carryOver: { log.append("carry over, fresh \($0)") }, launch: { log.append("launch") },
                                showProblem: { _ in log.append("problem") })
            return log
        }
        mac.save(saved)
        try mac.writeToDisk()
        XCTAssertEqual(launch(), ["carry over, fresh false", "launch"])
        mac.returnsNothing = true
        XCTAssertEqual(launch(), ["problem"])
        mac.returnsNothing = false
        try mac.damageFile()
        XCTAssertEqual(launch(), ["problem"])
        XCTAssertEqual(mac.changes, [])
    }

    /// They name settings and copies, so they are as private as the copies.
    func testNotesAreReadableOnlyByTheUser() throws {
        func rights(_ note: String) throws -> Int? {
            try FileManager.default.attributesOfItem(atPath: mac.folder.appendingPathComponent("SettingsState/\(note)").path)[.posixPermissions] as? Int
        }
        mac.save(saved)
        try mac.writeToDisk()
        mac.unread = ["model"]
        _ = try problem()
        XCTAssertEqual(try rights("read-failure.json"), 0o600)

        mac.unread = []
        try mac.damageFile()
        _ = try problem()
        _ = try expectWaiting(mac.guardian.startWithNewSettings())
        XCTAssertEqual(try rights("fresh-start.json"), 0o600)
    }

    /// `main.swift` can't run here, so its text is checked: nothing touches a setting outside `SettingsGuard.start`.
    func testMainChecksBeforeEverythingElse() throws {
        let main = try String(contentsOf: Self.sources.appendingPathComponent("Glide/App/main.swift"), encoding: .utf8)
        let code = main.components(separatedBy: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }.joined(separator: "\n")
        let start = try XCTUnwrap(code.range(of: "SettingsGuard.start(settingsGuard"))
        for later in ["LegacyDataMigration", "AppDelegate()", "SettingsProblemDelegate(", "NSApplication.shared"] {
            XCTAssertLessThan(start.lowerBound, try XCTUnwrap(code.range(of: later), later).lowerBound, later)
        }
        XCTAssertLessThan(try XCTUnwrap(code.range(of: "NSApplication.shared")).lowerBound,
                          try XCTUnwrap(code.range(of: "= makeDelegate()")).lowerBound, "the app before its windows")
        for forbidden in ["UserDefaults", "AppSettings", "APIKeyStore"] { XCTAssertFalse(code.contains(forbidden), forbidden) }
    }

    // MARK:, new settings

    func testUnreadSettingsOfferNewOnesOnlyAfterARestartOfTheMac() throws {
        mac.save(saved)
        try mac.writeToDisk()
        mac.unread = ["model", "customInstructions"]
        XCTAssertFalse(try problem().offersNewSettings)
        XCTAssertFalse(try problem().offersNewSettings, "another launch of the app is no restart")
        XCTAssertEqual(mac.guardian.startWithNewSettings(), .lookAgain)
        mac.bootSession = nil
        XCTAssertFalse(try problem().offersNewSettings, "unknown is no restart")
        mac.bootSession = "boot-2"
        XCTAssertTrue(try problem().offersNewSettings)
        XCTAssertTrue(try problem().offersNewSettings)
        XCTAssertEqual(mac.changes, [])
        let pending = try expectWaiting(mac.guardian.startWithNewSettings())
        XCTAssertEqual(mac.guardian.confirmSave(pending), .waiting)
        try mac.writeToDisk()
        XCTAssertEqual(mac.guardian.confirmSave(pending), .confirmed)
    }

    func testAnotherFailureLaterStartsCountingAgain() throws {
        mac.save(saved)
        try mac.writeToDisk()
        mac.returnsNothing = true
        _ = try problem()
        mac.returnsNothing = false
        XCTAssertEqual(mac.guardian.check(), .ready(startedFresh: false))
        mac.returnsNothing = true
        mac.bootSession = "boot-2"
        XCTAssertFalse(try problem().offersNewSettings, "it was over in between")

        mac.returnsNothing = false
        XCTAssertEqual(mac.guardian.check(), .ready(startedFresh: false))
        mac.unread = ["model"]
        _ = try problem()
        mac.bootSession = "boot-3"
        mac.unread = ["voiceAccuracy"]
        XCTAssertFalse(try problem().offersNewSettings, "a different setting is a different failure")
    }

    func testADamagedFileOffersNewSettingsAtOnceAndNothingIsClearedWithoutACopy() throws {
        mac.save(saved)
        try mac.damageFile()
        XCTAssertTrue(try problem().offersNewSettings)

        // The app's folder can't be written to.
        try FileManager.default.removeItem(at: mac.folder)
        try FileManager.default.createDirectory(at: mac.folder, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: mac.folder.path)
        XCTAssertNil(try problem().copy)
        XCTAssertEqual(mac.guardian.startWithNewSettings(), .noCopy)
        XCTAssertEqual(mac.changes, [])

        // Copies work, the note doesn't.
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: mac.folder.path)
        try Data().write(to: mac.folder.appendingPathComponent("SettingsState"))
        XCTAssertEqual(mac.guardian.startWithNewSettings(), .noNote)
        XCTAssertEqual(mac.changes, [])
        XCTAssertEqual(mac.defaults.string(forKey: "model"), "codex/gpt-6.3-astra")

        try FileManager.default.removeItem(at: mac.folder.appendingPathComponent("SettingsState"))
        let damaged = try bytes(mac.file())
        let pending = try expectWaiting(mac.guardian.startWithNewSettings())
        let savedCopies = mac.guardian.copies.all()
        XCTAssertEqual(savedCopies.count, 2, "both damaged file and healthy memory settings are copied")
        XCTAssertTrue(try savedCopies.contains { try bytes($0) == damaged })
        XCTAssertTrue(savedCopies.contains { SettingsFile.read($0).values?["model"] as? String == "codex/gpt-6.3-astra" })
        XCTAssertEqual(try bytes(mac.file()), damaged, "the app never writes the settings file")
        XCTAssertNil(mac.defaults.object(forKey: "model"))
        XCTAssertEqual(mac.guardian.confirmSave(pending), .waiting, "not confirmed until macOS writes to disk")
        try mac.writeToDisk()
        XCTAssertEqual(mac.guardian.confirmSave(pending), .confirmed)
    }

    func testAFileThatIsFineAgainIsNotCleared() throws {
        mac.save(saved)
        try mac.damageFile()
        _ = try problem()
        try mac.writeToDisk()
        XCTAssertEqual(mac.guardian.startWithNewSettings(), .lookAgain)
        XCTAssertEqual(mac.changes, [])
    }

    // MARK:, after new settings

    /// A launch as `main.swift` does it, with the app's settings read afterwards.
    @MainActor
    private func launch(keychain: FakeKeychain) throws -> AppSettings {
        var result: AppSettings?
        SettingsGuard.start(mac.guardian, carryOver: { startedFresh in
            var context = LegacyDataMigration.Context(
                bundleIdentifier: "app.hyperglide.mac", defaults: mac.defaults, newDefaultsDomain: mac.domain,
                sources: [RenameMigration.Source(defaultsDomain: mac.glide, keychainService: "glide", supportFolder: "Glide", cachesFolder: "Glide")],
                targetKeychainService: "hyperglide", supportDirectory: mac.support, cachesDirectory: mac.caches, keychain: keychain)
            context.startedFresh = startedFresh
            LegacyDataMigration.runIfNeeded(context: context)
        }, launch: {
            let settings = AppSettings(defaults: mac.defaults, preferredLanguages: ["pl-PL"])
            settings.persistMigratedAIActivationIfNeeded()
            result = settings
        }, showProblem: { _ in })
        AppLocalization.shared.resetToSystem()
        return try XCTUnwrap(result, "the launch was stopped")
    }

    @MainActor
    private func assertStrict(_ settings: AppSettings, _ message: String, line: UInt = #line) {
        XCTAssertFalse(settings.isAIActivated, message, line: line)
        XCTAssertFalse(settings.hasCompletedOnboarding, message, line: line)
        XCTAssertNotEqual(settings.model, "codex/gpt-6.3-astra", message, line: line)
        XCTAssertFalse(settings.astraClipConsent, message, line: line)
        XCTAssertEqual(settings.appleSpeechConsent, .undecided, message, line: line)
        XCTAssertEqual(settings.screenshotPolicy, .never, message, line: line)
        XCTAssertFalse(settings.modelInterpretsCommands, message, line: line)
        XCTAssertTrue(settings.confirmEveryChange, message, line: line)
        XCTAssertTrue(settings.localPushToTalk && settings.localPushToTalkWasChosen, message, line: line)
        XCTAssertEqual(settings.voiceAccuracy, .parakeetV3, message, line: line)
    }

    /// A Glide profile with everything allowed, readable or damaged; Hyperglide's own file damaged, or none yet.
    @MainActor
    func testTwoLaunchesAfterNewSettingsBringNothingBack() throws {
        for (glideIsDamaged, ownIsDamaged) in [(false, true), (true, true), (true, false)] {
            let name = "Glide damaged \(glideIsDamaged), own damaged \(ownIsDamaged)"
            mac.remove()
            mac = try FakeSettingsMac()
            var glide = saved
            glide[RenameMigration.defaultsDoneKey] = nil
            glide[RenameMigration.keychainDoneKey] = nil
            mac.save(glide, in: mac.glide)
            if glideIsDamaged { try mac.damageFile(mac.glide) } else { try mac.writeToDisk(mac.glide) }
            if ownIsDamaged {
                mac.save(saved)
                try mac.damageFile()
            }
            let shelf = mac.support.appendingPathComponent("\(ownIsDamaged ? "Hyperglide" : "Glide")/Notes")
            try FileManager.default.createDirectory(at: shelf, withIntermediateDirectories: true)
            try Data("wpis".utf8).write(to: shelf.appendingPathComponent("note.json"))
            let keychain = FakeKeychain(items: ["glide": ["openai": Data("stary".utf8)], "hyperglide": ["groq": Data("mój".utf8)]])

            let pending = try expectWaiting(mac.guardian.startWithNewSettings(), name)
            XCTAssertNotNil(mac.defaults.persistentDomain(forName: mac.glide), "the old settings are left alone")
            // The first launch comes before macOS writes the file, the others after.
            for number in 1...3 {
                assertStrict(try launch(keychain: keychain), "\(name), launch \(number)")
                XCTAssertEqual(keychain.items["hyperglide"], ["groq": Data("mój".utf8)], name)
                XCTAssertTrue(FileManager.default.fileExists(atPath: mac.folder.appendingPathComponent("Notes/note.json").path), "the Shelf stays: \(name)")
                try mac.writeToDisk()
            }
            XCTAssertEqual(mac.guardian.confirmSave(pending), .confirmed, name)
            XCTAssertTrue(mac.guardian.confirmNewSettings())
        }
    }

    @MainActor
    func testALaterChoiceIsNotMadeStrictAgain() throws {
        mac.save(saved)
        try mac.damageFile()
        _ = try expectWaiting(mac.guardian.startWithNewSettings())
        let settings = try launch(keychain: FakeKeychain(items: [:]))
        settings.confirmEveryChange = false
        settings.screenshotPolicy = .auto
        for _ in 1...2 {
            let later = try launch(keychain: FakeKeychain(items: [:]))
            XCTAssertFalse(later.confirmEveryChange)
            XCTAssertEqual(later.screenshotPolicy, .auto)
            try mac.writeToDisk()
        }
    }

    /// macOS didn't save the new settings and returned the old ones: nothing is cleared silently, the user decides
    /// whether to keep the previous settings (with stricter privacy) or start over.
    @MainActor
    func testOldSettingsThatComeBackAskInsteadOfClearingSilently() throws {
        mac.save(saved)
        try mac.writeToDisk()
        mac.returnsNothing = true
        _ = try problem()
        mac.bootSession = "boot-2"
        XCTAssertEqual(mac.guardian.startWithNewSettings(), .notAccepted, "it still returns nothing")

        mac.bootSession = "boot-3"
        mac.returnsNothing = false
        mac.save(saved)
        let changesBefore = mac.changes
        let returnedProblem = try problem("old settings came back")
        XCTAssertEqual(returnedProblem.kind, .newSettingsLost)
        XCTAssertTrue(returnedProblem.offersNewSettings)
        XCTAssertEqual(mac.changes, changesBefore, "nothing is cleared without user choice")
        XCTAssertEqual(mac.defaults.string(forKey: "model"), "codex/gpt-6.3-astra")

        // Path A: user chooses "Start with new settings" again and macOS flushes to disk.
        let pending = try expectWaiting(mac.guardian.startWithNewSettings())
        try mac.writeToDisk()
        XCTAssertEqual(mac.guardian.confirmSave(pending), .confirmed)
        assertStrict(try launch(keychain: FakeKeychain(items: [:])), "fresh after explicit confirmation")

        // Saved for good. An old copy the user puts back by hand afterwards is theirs and stays.
        XCTAssertTrue(mac.guardian.confirmNewSettings())
        mac.save(saved)
        try mac.writeToDisk()
        XCTAssertEqual(mac.guardian.check(), .ready(startedFresh: true))
        XCTAssertEqual(mac.defaults.string(forKey: "model"), "codex/gpt-6.3-astra")
    }

    func testOldSettingsThatComeBackWaitWhenThereIsNoCopy() throws {
        mac.save(saved)
        try mac.damageFile()
        _ = try expectWaiting(mac.guardian.startWithNewSettings())
        mac.save(saved)
        try mac.writeToDisk()
        try FileManager.default.removeItem(at: mac.guardian.copies.folder)
        try Data().write(to: mac.guardian.copies.folder)
        let changes = mac.changes
        let found = try problem()
        XCTAssertEqual(found.kind, .newSettingsLost)
        XCTAssertNil(found.copy)
        XCTAssertEqual(mac.guardian.startWithNewSettings(), .noCopy)
        XCTAssertEqual(mac.guardian.keepPreviousSettings(), .noCopy)
        XCTAssertEqual(mac.changes, changes)
    }

    /// The file then still has the mark of the first new start.
    func testASecondNewStartSurvivesAQuickRestartToo() throws {
        mac.save(saved)
        try mac.damageFile()
        let firstPending = try expectWaiting(mac.guardian.startWithNewSettings())
        try mac.writeToDisk()
        XCTAssertEqual(mac.guardian.confirmSave(firstPending), .confirmed)
        XCTAssertEqual(mac.guardian.check(), .ready(startedFresh: true))
        mac.defaults.set("sonnet", forKey: "model")
        try mac.writeToDisk()

        mac.unread = ["model"]
        _ = try problem()
        mac.bootSession = "boot-2"
        XCTAssertTrue(try problem().offersNewSettings)
        _ = try expectWaiting(mac.guardian.startWithNewSettings())
        XCTAssertEqual(mac.guardian.check(), .ready(startedFresh: true), "the file is still the one from before")
        XCTAssertFalse(mac.guardian.confirmNewSettings())
        try mac.writeToDisk()
        XCTAssertTrue(mac.guardian.confirmNewSettings())
    }

    func testSettingsLostAfterANewStartAreAFailureAgain() throws {
        mac.save(saved)
        try mac.damageFile()
        let pending = try expectWaiting(mac.guardian.startWithNewSettings())
        try mac.writeToDisk()
        XCTAssertEqual(mac.guardian.confirmSave(pending), .confirmed)
        mac.returnsNothing = true
        guard case .unread = try problem().kind else { return XCTFail("not a read failure") }
        XCTAssertEqual(mac.guardian.copies.all().count, 3)
    }

    // MARK: Regressions

    func testHealthyPreview81ProfileWritesNothingAndLeavesNoFolder() throws {
        mac.save(saved)
        try mac.writeToDisk()
        // Extra macOS-managed key in memory does not trigger a failure.
        mac.defaults.set(["pl"], forKey: "AppleLanguages")

        XCTAssertEqual(mac.guardian.check(), .ready(startedFresh: false))
        XCTAssertEqual(mac.changes, [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: mac.folder.path))
    }

    @MainActor
    func testRestoredBackupBeforeConfirmationIsNotClearedSilently() throws {
        mac.save(saved)
        try mac.damageFile()
        _ = try expectWaiting(mac.guardian.startWithNewSettings())

        // User restores their old backup before confirmation marks isSaved = true.
        mac.save(saved)
        try mac.writeToDisk()
        let changesBefore = mac.changes

        let found = try problem("restored backup must not be cleared silently")
        XCTAssertEqual(found.kind, .newSettingsLost)
        XCTAssertTrue(found.offersNewSettings)
        XCTAssertEqual(mac.changes, changesBefore, "nothing may be cleared silently")
        XCTAssertEqual(mac.defaults.string(forKey: "model"), "codex/gpt-6.3-astra")

        // Choosing "Keep previous" waits for disk proof, then closes the note, tightens only the 6 privacy settings & consents, and keeps the rest.
        let keepPending = try expectWaiting(mac.guardian.keepPreviousSettings())
        XCTAssertEqual(mac.guardian.confirmSave(keepPending), .waiting, "must wait for disk flush")
        try mac.writeToDisk()
        XCTAssertEqual(mac.guardian.confirmSave(keepPending), .confirmed)

        let settings = try launch(keychain: FakeKeychain(items: [:]))
        XCTAssertEqual(settings.model, "codex/gpt-6.3-astra")
        XCTAssertEqual(settings.customInstructions, "tajne")
        XCTAssertTrue(settings.hasCompletedOnboarding)
        XCTAssertFalse(settings.astraClipConsent)
        XCTAssertEqual(settings.appleSpeechConsent, .undecided)
        XCTAssertEqual(settings.screenshotPolicy, .never)
        XCTAssertFalse(settings.modelInterpretsCommands)
        XCTAssertTrue(settings.confirmEveryChange)
        XCTAssertTrue(settings.localPushToTalk && settings.localPushToTalkWasChosen)
        XCTAssertEqual(settings.voiceAccuracy, .parakeetV3)
    }

    func testUnsavedFreshStartWithNoControlledSettingsFinishesQuietlyAndReportsNoteError() throws {
        try mac.damageFile(mac.glide)
        _ = try expectWaiting(mac.guardian.startWithNewSettings())
        // Simulate macOS losing the fresh start while neither disk nor macOS holds any controlled key.
        mac.save(["AppleLanguages": ["pl"]])
        XCTAssertEqual(mac.guardian.check(), .ready(startedFresh: true))
        XCTAssertEqual(mac.defaults.string(forKey: "screenshotPolicy"), "never")
        XCTAssertNotNil(mac.defaults.string(forKey: ControlledSettings.startedFreshKey))

        // If macOS refuses changes when finishing quietly, report .newSettingsNotAccepted.
        mac.save([:])
        mac.refusesChanges = true
        XCTAssertEqual(try problem().kind, .newSettingsNotAccepted)
        mac.refusesChanges = false

        // If the app folder can't be written to when finishing quietly, report .cannotWriteNote (not macOS).
        try FileManager.default.setAttributes([.posixPermissions: 0o500],
                                              ofItemAtPath: mac.folder.appendingPathComponent("SettingsState").path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700],
                                                   ofItemAtPath: mac.folder.appendingPathComponent("SettingsState").path)
        }
        XCTAssertEqual(try problem().kind, .cannotWriteNote)
    }

    func testDamagedFileWithHealthyMemorySettingsCopiesBothAndPointsShowCopyToSound() throws {
        mac.save(saved)
        try mac.damageFile()
        let damaged = try bytes(mac.file())

        let found = try problem()
        XCTAssertEqual(found.kind, .damaged)
        XCTAssertFalse(found.copyIsDamaged)
        let shownCopy = try XCTUnwrap(found.copy)
        XCTAssertNotNil(SettingsFile.read(shownCopy).values, "Show copy must point to the sound memory copy")
        XCTAssertEqual(mac.guardian.copies.all().count, 2, "both damaged file and healthy memory copy must be saved")

        let pending = try expectWaiting(mac.guardian.startWithNewSettings())
        try mac.writeToDisk()
        XCTAssertEqual(mac.guardian.confirmSave(pending), .confirmed)
        let allCopies = mac.guardian.copies.all()
        XCTAssertTrue(try allCopies.contains { try bytes($0) == damaged }, "damaged file copy kept")
        XCTAssertTrue(allCopies.contains { SettingsFile.read($0).values?["model"] as? String == "codex/gpt-6.3-astra" },
                      "healthy memory copy kept")
    }

    func testReplaceSettingsCopiesRecentInMemoryChangeNotYetOnDisk() throws {
        mac.save(["model": "sonnet", "customInstructions": "stare", "astraClipConsent": true])
        try mac.writeToDisk()
        // Change made <10 s ago: only in memory, not yet on disk; plus an unread key so startWithNewSettings runs.
        mac.save(["model": "opus", "customInstructions": "stare", "astraClipConsent": true])
        mac.unread = ["customInstructions"]
        _ = try problem()
        mac.bootSession = "boot-2"
        XCTAssertTrue(try problem().offersNewSettings)

        _ = try expectWaiting(mac.guardian.startWithNewSettings())
        let allCopies = mac.guardian.copies.all()
        XCTAssertTrue(allCopies.contains { SettingsFile.read($0).values?["model"] as? String == "sonnet" }, "disk copy kept")
        XCTAssertTrue(allCopies.contains { SettingsFile.read($0).values?["model"] as? String == "opus" }, "recent memory copy kept")
    }

    func testReplaceSettingsClearsNothingWhenFileUnreadableEvenIfMemoryCopySucceeds() throws {
        mac.save(saved)
        try mac.writeToDisk()
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: mac.file().path)

        let found = try problem()
        XCTAssertEqual(found.kind, .damaged)
        XCTAssertNotNil(found.copy, "healthy memory copy is still available to inspect")
        XCTAssertFalse(found.copyIsDamaged)
        XCTAssertEqual(mac.guardian.startWithNewSettings(), .noCopy, "must not clear without a sure copy of both file and memory")
        XCTAssertEqual(mac.changes, [])
    }

    func testCopiesLimitIsAtMostThreeAfterHealthyStartWithOldestSoundKept() throws {
        let copies = mac.guardian.copies
        let oldestData = try PropertyListSerialization.data(fromPropertyList: ["model": "oldest"], format: .binary, options: 0)
        let secondData = try PropertyListSerialization.data(fromPropertyList: ["model": "second"], format: .binary, options: 0)
        let thirdData = try PropertyListSerialization.data(fromPropertyList: ["model": "third"], format: .binary, options: 0)
        let oldest = try XCTUnwrap(copies.keep(oldestData, of: mac.domain, now: Date(timeIntervalSince1970: 1_800_000_000)))
        _ = try XCTUnwrap(copies.keep(secondData, of: mac.domain, now: Date(timeIntervalSince1970: 1_800_000_010)))
        _ = try XCTUnwrap(copies.keep(thirdData, of: mac.domain, now: Date(timeIntervalSince1970: 1_800_000_020)))
        _ = try XCTUnwrap(copies.keep(Data("broken".utf8), of: mac.domain, now: Date(timeIntervalSince1970: 1_800_000_030)))
        let newestData = try PropertyListSerialization.data(fromPropertyList: ["model": "newest"], format: .binary, options: 0)
        let newest = try XCTUnwrap(copies.keep(newestData, of: mac.domain, now: Date(timeIntervalSince1970: 1_800_000_040)))

        // During failure / before a healthy start, nothing is pruned.
        XCTAssertEqual(copies.all().count, 5)

        // Healthy start with no open note prunes down to at most 3, keeping the oldest sound copy and newest ones.
        mac.save(saved)
        try mac.writeToDisk()
        XCTAssertEqual(mac.guardian.check(), .ready(startedFresh: false))
        let remaining = copies.all()
        XCTAssertLessThanOrEqual(remaining.count, 3)
        XCTAssertTrue(remaining.map(\.lastPathComponent).contains(oldest.lastPathComponent))
        XCTAssertTrue(remaining.map(\.lastPathComponent).contains(newest.lastPathComponent))
    }

    /// New settings promise to keep a copy of the earlier ones: tidying up after them never takes that copy.
    func testTheCopiesANewStartUsedSurviveTheFirstHealthyStart() throws {
        func sound(_ model: String, _ second: TimeInterval) throws -> URL {
            let data = try PropertyListSerialization.data(fromPropertyList: ["model": model], format: .binary, options: 0)
            return try XCTUnwrap(mac.guardian.copies.keep(data, of: mac.domain, now: Date(timeIntervalSince1970: 1_700_000_000 + second)))
        }
        let oldest = try sound("oldest", 0)
        _ = try sound("second", 10)
        _ = try sound("third", 20)
        mac.save(saved)
        try mac.damageFile(text: "bplist00 my settings, cut off")
        let damaged = try Data(contentsOf: mac.file())
        let pending = try expectWaiting(mac.guardian.startWithNewSettings())
        try mac.writeToDisk()
        XCTAssertEqual(mac.guardian.confirmSave(pending), .confirmed)

        for launch in 1...2 {
            XCTAssertEqual(mac.guardian.check(), .ready(startedFresh: true))
            let left = mac.guardian.copies.all()
            XCTAssertEqual(left.count, 3, "launch \(launch)")
            XCTAssertTrue(left.map(\.lastPathComponent).contains(oldest.lastPathComponent), "launch \(launch)")
            XCTAssertTrue(left.contains { (try? Data(contentsOf: $0)) == damaged }, "the damaged file, launch \(launch)")
            XCTAssertTrue(left.contains { SettingsFile.read($0).values?["customInstructions"] as? String == "tajne" }, "what macOS still had, launch \(launch)")
        }
    }

    /// macOS returned another part of the settings each time, and every part was copied.
    func testTheOnlyFullCopySurvivesManyPartialOnes() throws {
        let old = try PropertyListSerialization.data(fromPropertyList: ["model": "long ago"], format: .binary, options: 0)
        XCTAssertNotNil(mac.guardian.copies.keep(old, of: mac.domain, now: Date(timeIntervalSince1970: 1_700_000_000)))
        mac.save(saved)
        try mac.writeToDisk()
        for hidden in [["model"], ["customInstructions"], ["model", "customInstructions"]] as [Set<String>] {
            mac.unread = hidden
            _ = try problem()
        }
        mac.bootSession = "boot-2"
        let pending = try expectWaiting(mac.guardian.startWithNewSettings())
        mac.unread = []
        try mac.writeToDisk()
        XCTAssertEqual(mac.guardian.confirmSave(pending), .confirmed)

        XCTAssertEqual(mac.guardian.check(), .ready(startedFresh: true))
        let left = mac.guardian.copies.all().compactMap { SettingsFile.read($0).values }
        XCTAssertEqual(left.count, 3)
        XCTAssertTrue(left.contains { $0["model"] as? String == saved["model"] as? String && $0["customInstructions"] as? String == "tajne" })
    }

    /// The new settings are in the file, only the note about them can't be closed: that is no reason not to start.
    func testAFolderThatCantBeWrittenToDoesNotStopSettingsThatWereSaved() throws {
        mac.save(saved)
        try mac.damageFile()
        try expectWaiting(mac.guardian.startWithNewSettings())
        mac.defaults.set("claude/opus", forKey: "model")
        try mac.writeToDisk()
        let state = mac.folder.appendingPathComponent("SettingsState")
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: state.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: state.path) }
        XCTAssertEqual(mac.guardian.check(), .ready(startedFresh: true))
        XCTAssertEqual(mac.defaults.string(forKey: "model"), "claude/opus")
    }

    /// macOS kept an old consent and took the rest, the id included. That is no finished start.
    func testSettingsThatWereOnlyPartlyReplacedAreAskedAboutAgain() throws {
        mac.save(saved)
        try mac.damageFile()
        mac.ignoresRemoval = true
        mac.ignoredWriteKeys = ["appleSpeechConsent"]
        XCTAssertEqual(mac.guardian.startWithNewSettings(), .notAccepted)
        XCTAssertEqual(mac.defaults.string(forKey: "appleSpeechConsent"), "granted")
        mac.ignoresRemoval = false
        mac.ignoredWriteKeys = []
        try mac.writeToDisk()
        XCTAssertEqual(try problem().kind, .newSettingsLost)
    }

    func testStartedFreshIsWrittenLastAndPartialWriteIsNotAcceptedAsComplete() throws {
        mac.save(saved)
        try mac.damageFile()
        let pending = try expectWaiting(mac.guardian.startWithNewSettings())
        XCTAssertEqual(mac.changes.last, ControlledSettings.startedFreshKey, "startedFresh must be written last")

        // Drop one stricter privacy key from disk while keeping startedFreshKey.
        var partial = mac.defaults.persistentDomain(forName: mac.domain) ?? [:]
        partial.removeValue(forKey: "screenshotPolicy")
        try PropertyListSerialization.data(fromPropertyList: partial, format: .binary, options: 0).write(to: mac.file())
        XCTAssertEqual(mac.guardian.confirmSave(pending), .waiting)
        XCTAssertFalse(mac.guardian.confirmNewSettings(), "partial settings missing a strict key must not confirm")
    }

    func testPartiallyAcceptedWriteForEveryRequiredKeyIndividually() throws {
        let allRequired = SettingsGuard.requiredFreshKeys.union([ControlledSettings.startedFreshKey]).sorted()
        XCTAssertGreaterThanOrEqual(allRequired.count, 10)

        for droppedKey in allRequired {
            mac.remove()
            mac = try FakeSettingsMac()
            mac.save(saved)
            try mac.damageFile()
            mac.ignoredWriteKeys = [droppedKey]

            XCTAssertEqual(mac.guardian.startWithNewSettings(), .notAccepted, "dropping \(droppedKey) must be rejected")
            // Even if macOS flushed that partial set to disk, neither confirmNewSettings() nor check() may accept it.
            try mac.writeToDisk()
            XCTAssertFalse(mac.guardian.confirmNewSettings(), "partial disk missing \(droppedKey) must not confirm")
            // With only partial new settings and macOS still dropping `droppedKey`, check() does not claim "previous ones".
            XCTAssertEqual(try problem("partial missing \(droppedKey)").kind, .newSettingsNotAccepted)
        }

        // Presence, not equality: once all keys exist alongside startedFreshKey, a user's conscious change still confirms.
        mac.remove()
        mac = try FakeSettingsMac()
        mac.save(saved)
        try mac.damageFile()
        let pending = try expectWaiting(mac.guardian.startWithNewSettings())
        mac.defaults.set(false, forKey: "confirmEveryChange")
        mac.defaults.set("always", forKey: "screenshotPolicy")
        try mac.writeToDisk()
        XCTAssertEqual(mac.guardian.confirmSave(pending), .confirmed, "changed values with all strict keys present must still confirm")
    }

    func testHealthyGlideWithLegacyDoneSkipsDamagedFreefall() throws {
        mac.save(["model": "sonnet", RenameMigration.legacyDefaultsDoneKey: true], in: mac.glide)
        try mac.writeToDisk(mac.glide)
        try mac.damageFile(mac.freefall)

        XCTAssertEqual(mac.guardian.check(), .ready(startedFresh: false))

        // Without legacyDefaultsDoneKey on Glide, damaged Freefall still blocks launch.
        mac.save(["model": "sonnet"], in: mac.glide)
        try mac.writeToDisk(mac.glide)
        let found = try problem("without legacyDefaultsDoneKey, Freefall is still checked")
        XCTAssertEqual(found.kind, .damaged)
        XCTAssertTrue(found.isEarlierName)
    }

    func testDanglingSymlinkIsTreatedAsDamagedAndClearsNothing() throws {
        let nowhere = mac.root.appendingPathComponent("does-not-exist.plist")
        try FileManager.default.createSymbolicLink(at: mac.file(), withDestinationURL: nowhere)
        mac.returnsNothing = true

        let found = try problem("dangling symlink must not look like a new user")
        XCTAssertEqual(found.kind, .damaged)
        XCTAssertNil(found.copy)
        XCTAssertEqual(mac.guardian.startWithNewSettings(), .noCopy)
        XCTAssertEqual(mac.changes, [])
    }

    func testClockMovingBackwardsKeepsOldestSoundCopyProtected() throws {
        let copies = mac.guardian.copies
        let originalData = try PropertyListSerialization.data(fromPropertyList: ["model": "original"], format: .binary, options: 0)
        let original = try XCTUnwrap(copies.keep(originalData, of: mac.domain, now: Date(timeIntervalSince1970: 1_800_000_000)))

        for step in 0..<4 {
            let data = try PropertyListSerialization.data(fromPropertyList: ["model": "later-\(step)"], format: .binary, options: 0)
            XCTAssertNotNil(copies.keep(data, of: mac.domain, now: Date(timeIntervalSince1970: 1_700_000_000 + TimeInterval(step))))
        }
        copies.prune()

        let remaining = copies.all()
        XCTAssertEqual(remaining.count, 3)
        XCTAssertTrue(remaining.map(\.lastPathComponent).contains(original.lastPathComponent),
                      "clock moving backwards must not strip protection from the oldest sound copy")
        XCTAssertEqual(remaining.first?.lastPathComponent, original.lastPathComponent)
    }

    @MainActor
    func testDamagedOwnFileBeforeFolderMigrationMovesShelfFromGlide() throws {
        try mac.damageFile()
        let glideShelf = mac.support.appendingPathComponent("Glide/Notes", isDirectory: true)
        try FileManager.default.createDirectory(at: glideShelf, withIntermediateDirectories: true)
        try Data("polka".utf8).write(to: glideShelf.appendingPathComponent("note.json"))

        let pending = try expectWaiting(mac.guardian.startWithNewSettings())
        try mac.writeToDisk()
        XCTAssertEqual(mac.guardian.confirmSave(pending), .confirmed)
        _ = try launch(keychain: FakeKeychain(items: [:]))
        XCTAssertTrue(FileManager.default.fileExists(atPath: mac.folder.appendingPathComponent("Notes/note.json").path),
                      "Shelf must still be moved from Glide when own file was damaged before folder migration")
    }

    // MARK: More regressions

    func testN1EmptyMacOSReadAfterNotAcceptedDoesNotOfferKeepPreviousOrWipeFile() throws {
        mac.save(saved)
        try mac.writeToDisk()
        mac.returnsNothing = true
        _ = try problem()
        mac.bootSession = "boot-2"
        XCTAssertTrue(try problem().offersNewSettings)
        XCTAssertEqual(mac.guardian.startWithNewSettings(), .notAccepted)

        // Next launch: macOS still returns nothing while disk has 12 keys. Must be .unread, never .newSettingsLost.
        let next = try problem("still empty read after notAccepted")
        XCTAssertNotEqual(next.kind, .newSettingsLost)
        guard case .unread = next.kind else { return XCTFail("expected .unread, got \(next.kind)") }
        XCTAssertTrue(next.offersNewSettings, "survived restart stays true so user can still start fresh")
        XCTAssertEqual(mac.guardian.keepPreviousSettings(), .lookAgain)
    }

    func testN1bKeepPreviousRefusesWithoutASureCopy() throws {
        mac.save(saved)
        try mac.damageFile()
        _ = try expectWaiting(mac.guardian.startWithNewSettings())
        mac.save(saved)
        try mac.writeToDisk()

        // Block copies folder so no copy can be made.
        try FileManager.default.removeItem(at: mac.guardian.copies.folder)
        try Data().write(to: mac.guardian.copies.folder)
        let changesBefore = mac.changes

        XCTAssertEqual(mac.guardian.keepPreviousSettings(), .noCopy)
        XCTAssertEqual(mac.changes, changesBefore, "keepPrevious must not write anything without a verified copy")
    }

    func testN1cPartialMacOSReadDoesNotOfferKeepPreviousOrLoseUnreadKeys() throws {
        mac.save(saved)
        try mac.damageFile()
        _ = try expectWaiting(mac.guardian.startWithNewSettings())
        mac.save(saved)
        try mac.writeToDisk()
        mac.unread = ["model", "customInstructions"]

        let next = try problem("partial read must show unread, not newSettingsLost")
        XCTAssertEqual(next.kind, .unread(keys: ["customInstructions", "model"]))
        XCTAssertEqual(mac.guardian.keepPreviousSettings(), .lookAgain)
    }

    func testN2RestartBeforeKeepPreviousReachesDiskDoesNotRestoreOldConsents() throws {
        mac.save(saved)
        try mac.damageFile()
        _ = try expectWaiting(mac.guardian.startWithNewSettings())
        mac.save(saved)
        try mac.writeToDisk()

        // User chooses Keep previous, macOS accepts in memory, then process dies & Mac restarts BEFORE flushing to disk.
        let pending = try expectWaiting(mac.guardian.keepPreviousSettings())
        XCTAssertEqual(mac.guardian.confirmSave(pending), .waiting)
        mac.loseMemoryToDisk()

        let next = try problem("old loose consents must not silently launch after restart without disk proof")
        XCTAssertEqual(next.kind, .newSettingsLost)

        // Also test process killed mid-wait WITHOUT Mac restart (strict values still only in memory): next launch asks again.
        let pending2 = try expectWaiting(mac.guardian.keepPreviousSettings())
        XCTAssertEqual(try problem("interrupted before disk confirmation must ask again").kind, .newSettingsLost)
        // Once macOS actually flushes all 7 strict values + all previous keys, confirmation succeeds and survives a restart.
        try mac.writeToDisk()
        XCTAssertEqual(mac.guardian.confirmSave(pending2), .confirmed)
        mac.loseMemoryToDisk()
        XCTAssertEqual(mac.guardian.check(), .ready(startedFresh: true))
        XCTAssertEqual(mac.defaults.string(forKey: "model"), "codex/gpt-6.3-astra")
        XCTAssertEqual(mac.defaults.string(forKey: "screenshotPolicy"), "never")
        XCTAssertFalse(mac.defaults.bool(forKey: "astraClipConsent"))
    }

    func testKeepPreviousConfirmationRejectsDiskFlushMissingPreviousKey() throws {
        mac.save(saved)
        try mac.damageFile()
        _ = try expectWaiting(mac.guardian.startWithNewSettings())
        mac.save(saved)
        try mac.writeToDisk()

        let pending = try expectWaiting(mac.guardian.keepPreviousSettings())
        // Simulate broken macOS flushing only the 7 strict keys without `model`.
        var truncated = mac.defaults.persistentDomain(forName: mac.domain) ?? [:]
        truncated.removeValue(forKey: "model")
        try PropertyListSerialization.data(fromPropertyList: truncated, format: .binary, options: 0).write(to: mac.file())
        XCTAssertEqual(mac.guardian.confirmSave(pending), .waiting, "must require all keys macOS returned before the change")
    }

    func testN3DamagedFileWithHealthyMemoryAfterNotAcceptedShowsDamagedNotNewSettingsLost() throws {
        mac.save(saved)
        try mac.damageFile()
        mac.refusesChanges = true
        XCTAssertEqual(mac.guardian.startWithNewSettings(), .notAccepted)
        mac.refusesChanges = false

        let next = try problem("damaged file on disk must show .damaged, not .newSettingsLost")
        XCTAssertEqual(next.kind, .damaged)
        XCTAssertFalse(next.copyIsDamaged)
        XCTAssertEqual(mac.guardian.keepPreviousSettings(), .lookAgain)
    }

    func testN4PartialNewSettingsDoNotCreateCopyOrEvictCurrentBackup() throws {
        let copies = mac.guardian.copies
        let ancient = try PropertyListSerialization.data(fromPropertyList: ["model": "DAWNA"], format: .binary, options: 0)
        _ = try XCTUnwrap(copies.keep(ancient, of: mac.domain, now: Date(timeIntervalSince1970: 1_800_000_000)))

        mac.save(saved)
        try mac.damageFile(text: "USZKODZONY")
        _ = try problem()

        // Interrupted replaceSettings(): only 4 strict keys written before failing.
        mac.ignoredWriteKeys = ControlledSettings.keys.subtracting([
            "appleSpeechConsent", "astraClipConsent", "confirmEveryChange", "localPushToTalk",
        ])
        XCTAssertEqual(mac.guardian.startWithNewSettings(), .notAccepted)
        mac.ignoredWriteKeys = []

        _ = try problem()
        let remaining = copies.all()
        XCTAssertTrue(remaining.contains { SettingsFile.read($0).values?["model"] as? String == "codex/gpt-6.3-astra" },
                      "OBECNA backup must not be evicted by partial new settings")
        XCTAssertFalse(remaining.contains { url in
            guard let dict = SettingsFile.read(url).values else { return false }
            return dict["model"] == nil && dict["astraClipConsent"] as? Bool == false
        }, "partial new settings must never be copied as a backup")
    }

    func testD1IdenticalSettingsInDifferentPlistFormatsAreOneCopy() throws {
        let copies = mac.guardian.copies
        let xml = try PropertyListSerialization.data(fromPropertyList: saved, format: .xml, options: 0)
        let bin = try PropertyListSerialization.data(fromPropertyList: saved, format: .binary, options: 0)
        XCTAssertNotEqual(xml, bin)

        let first = try XCTUnwrap(copies.keep(xml, of: mac.domain, now: Date(timeIntervalSince1970: 1_800_000_000)))
        let second = try XCTUnwrap(copies.keep(bin, of: mac.domain, now: Date(timeIntervalSince1970: 1_800_000_010)))
        XCTAssertEqual(first, second, "same settings values must reuse the existing copy regardless of serialization bytes")
        XCTAssertEqual(copies.all().count, 1)
    }

    private static let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("Sources")
}

private final class FakeKeychain: KeychainMigrating {
    var items: [String: [String: Data]]

    init(items: [String: [String: Data]]) { self.items = items }

    func listAccounts(service: String) -> Result<[String], RenameMigration.KeychainOutcome> { .success((items[service] ?? [:]).keys.sorted()) }
    func exists(service: String, account: String) -> Bool { items[service]?[account] != nil }
    func readValue(service: String, account: String) -> Result<Data?, RenameMigration.KeychainOutcome> { .success(items[service]?[account]) }
    func add(_ value: Data, service: String, account: String) -> Bool {
        items[service, default: [:]][account] = value
        return true
    }
}
