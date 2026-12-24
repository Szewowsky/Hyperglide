import Foundation
import GlideTestSupport
import XCTest
@testable import GlideCore
@testable import Glide

final class LegacyDataMigrationTests: XCTestCase {
    private var suites: [String] = []
    private var tempDirs: [URL] = []

    override func tearDown() {
        for suite in suites { InMemoryDefaults().removePersistentDomain(forName: suite) }
        suites = []
        for dir in tempDirs { try? FileManager.default.removeItem(at: dir) }
        tempDirs = []
        super.tearDown()
    }

    private func makeDomain(label: String) -> (name: String, defaults: UserDefaults) {
        let name = "app.hyperglide.tests.migration.\(label).\(UUID().uuidString)"
        suites.append(name)
        return (name, InMemoryDefaults(suiteName: name)!)
    }

    private func makeTempRoot() throws -> (support: URL, caches: URL) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("hyperglide-migration-test-\(UUID().uuidString)", isDirectory: true)
        let support = root.appendingPathComponent("Application Support", isDirectory: true)
        let caches = root.appendingPathComponent("Caches", isDirectory: true)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: caches, withIntermediateDirectories: true)
        tempDirs.append(root)
        return (support, caches)
    }

    private func makeSources(glide: (domain: String, service: String),
                             freefall: (domain: String, service: String)? = nil) -> [RenameMigration.Source] {
        var result = [
            RenameMigration.Source(
                defaultsDomain: glide.domain,
                keychainService: glide.service,
                supportFolder: RenameMigration.oldSupportFolder,
                cachesFolder: RenameMigration.oldCachesFolder
            ),
        ]
        if let freefall {
            result.append(
                RenameMigration.Source(
                    defaultsDomain: freefall.domain,
                    keychainService: freefall.service,
                    supportFolder: RenameMigration.freefallSupportFolder,
                    cachesFolder: nil
                )
            )
        }
        return result
    }

    func testMigratesAllPreferencesMovesFoldersAndLeavesOldDomainUntouched() throws {
        let glideDomain = makeDomain(label: "old-glide")
        let newDomain = makeDomain(label: "new-hyperglide")
        let dirs = try makeTempRoot()

        let oldPreferences: [String: Any] = [
            "model": "sonnet",
            "effort": "medium",
            "codexEffortByModel": ["gpt-6.3-astra": "high"],
            "mouseSpeed": "fast",
            "screenshotPolicy": "always",
            "screenshotWidth": 1568,
            "maxStepsPerTask": 60,
            "customInstructions": "Odpowiadaj po polsku",
            "claudePath": "/opt/homebrew/bin/claude",
            "voiceLocale": "pl-PL",
            "voiceInputDeviceUID": "mic-123",
            "voiceInputDeviceName": "Studio Mic",
            "pushToTalk": true,
            "hybridCommandBar": true,
            "voiceCommitMode": "silence",
            "voiceCommitPause": 1.1,
            "voiceAccuracy": "parakeetV3",
            "localPushToTalk": false,
            "commandAliases": [["phrase": "pauza", "target": "pause"]],
            "speakReplies": true,
            "hotKey": ["keyCode": 49, "modifiers": 6144],
            "conversationHotKey": ["keyCode": 2, "modifiers": 6144],
            "astraClipHotKey": ["keyCode": 9, "modifiers": 6144],
            "astraClipConsent": true,
            "keepAnnotations": true,
            "dismissAnnotationsOnMouseMove": false,
            "pauseOnUserInput": false,
            "instantCommands": false,
            "hasCompletedOnboarding": true,
            "providerBaseURLs": ["ollama": "http://localhost:11434"],
            "providerImageModes": ["deepseek": "off"],
            "providerModels": ["openrouter": "moonshotai/kimi-k3"],
            "glideStudioSoundsEnabled": false,
        ]
        for (key, value) in oldPreferences {
            glideDomain.defaults.set(value, forKey: key)
        }
        glideDomain.defaults.set(true, forKey: RenameMigration.legacyDefaultsDoneKey)
        glideDomain.defaults.set(true, forKey: RenameMigration.legacyKeychainDoneKey)

        // Create old Application Support & Caches folders with large model fixture, notes, and perf log.
        let oldSupport = dirs.support.appendingPathComponent("Glide", isDirectory: true)
        let modelDir = oldSupport.appendingPathComponent("Models/parakeet-tdt-0.6b-v3-coreml", isDirectory: true)
        let notesDir = oldSupport.appendingPathComponent("Notes/11111111-2222-3333-4444-555555555555", isDirectory: true)
        try FileManager.default.createDirectory(at: modelDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: notesDir, withIntermediateDirectories: true)
        let weightsURL = modelDir.appendingPathComponent("weights.bin")
        try Data("parakeet-weights-payload".utf8).write(to: weightsURL)
        try Data(#"{"com.apple.Safari":"Keep tabs"}"#.utf8).write(to: oldSupport.appendingPathComponent("AppNotes.json"))
        try Data(#"{"kind":"text"}"#.utf8).write(to: notesDir.appendingPathComponent("note.json"))

        let oldWeightsInode = try XCTUnwrap(
            FileManager.default.attributesOfItem(atPath: weightsURL.path)[.systemFileNumber] as? UInt64
        )

        let oldCaches = dirs.caches.appendingPathComponent("Glide", isDirectory: true)
        try FileManager.default.createDirectory(at: oldCaches, withIntermediateDirectories: true)
        try Data("{\"route\":\"local\"}\n".utf8).write(to: oldCaches.appendingPathComponent("perf-metrics.jsonl"))

        let keychain = MockKeychainMigrator(items: [
            "app.glide.mac": ["minimax": Data("mm-secret".utf8), "openrouter": Data("or-secret".utf8)],
        ])

        LegacyDataMigration.runIfNeeded(
            context: LegacyDataMigration.Context(
                bundleIdentifier: "app.hyperglide.mac",
                defaults: newDomain.defaults,
                newDefaultsDomain: newDomain.name,
                sources: makeSources(glide: (glideDomain.name, "app.glide.mac")),
                targetKeychainService: "app.hyperglide.mac",
                supportDirectory: dirs.support,
                cachesDirectory: dirs.caches,
                keychain: keychain
            ),
            touchKeychain: true
        )

        // All preference keys migrated; legacy migration flags excluded.
        let migrated = newDomain.defaults.persistentDomain(forName: newDomain.name) ?? [:]
        for (key, _) in oldPreferences {
            XCTAssertNotNil(migrated[key], "Missing migrated preference key: \(key)")
        }
        XCTAssertEqual(newDomain.defaults.string(forKey: "model"), "sonnet")
        XCTAssertEqual(newDomain.defaults.string(forKey: "customInstructions"), "Odpowiadaj po polsku")
        XCTAssertEqual(newDomain.defaults.integer(forKey: "maxStepsPerTask"), 60)
        XCTAssertEqual(newDomain.defaults.string(forKey: "voiceAccuracy"), "parakeetV3")
        XCTAssertNil(migrated[RenameMigration.legacyDefaultsDoneKey])
        XCTAssertNil(migrated[RenameMigration.legacyKeychainDoneKey])
        XCTAssertTrue(newDomain.defaults.bool(forKey: RenameMigration.defaultsDoneKey))
        XCTAssertTrue(newDomain.defaults.bool(forKey: RenameMigration.keychainDoneKey))

        // Old domain stays intact.
        let oldAfter = glideDomain.defaults.persistentDomain(forName: glideDomain.name) ?? [:]
        XCTAssertEqual(oldAfter["model"] as? String, "sonnet")
        XCTAssertEqual(oldAfter["customInstructions"] as? String, "Odpowiadaj po polsku")
        XCTAssertEqual(oldAfter.count, oldPreferences.count + 2)

        // Folders were moved (same inode for model file, old folders gone).
        let newSupport = dirs.support.appendingPathComponent("Hyperglide", isDirectory: true)
        let movedWeights = newSupport.appendingPathComponent("Models/parakeet-tdt-0.6b-v3-coreml/weights.bin")
        XCTAssertTrue(FileManager.default.fileExists(atPath: movedWeights.path))
        let newWeightsInode = try XCTUnwrap(
            FileManager.default.attributesOfItem(atPath: movedWeights.path)[.systemFileNumber] as? UInt64
        )
        XCTAssertEqual(newWeightsInode, oldWeightsInode, "Models must be moved atomically, not copied")
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldSupport.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: newSupport.appendingPathComponent("AppNotes.json").path))

        let newCaches = dirs.caches.appendingPathComponent("Hyperglide", isDirectory: true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: newCaches.appendingPathComponent("perf-metrics.jsonl").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldCaches.path))

        // Keychain items copied without deleting old service items.
        XCTAssertEqual(keychain.items["app.hyperglide.mac"]?["minimax"], Data("mm-secret".utf8))
        XCTAssertEqual(keychain.items["app.hyperglide.mac"]?["openrouter"], Data("or-secret".utf8))
        XCTAssertEqual(keychain.items["app.glide.mac"]?["minimax"], Data("mm-secret".utf8))
    }

    func testDoesNotOverwriteExistingDataAndSecondRunIsNoOp() throws {
        let glideDomain = makeDomain(label: "old-glide")
        let newDomain = makeDomain(label: "new-hyperglide")
        let dirs = try makeTempRoot()

        glideDomain.defaults.set("haiku", forKey: "model")
        glideDomain.defaults.set("old note", forKey: "customInstructions")
        glideDomain.defaults.set("high", forKey: "effort")

        newDomain.defaults.set("opus", forKey: "model")
        newDomain.defaults.set("keep mine", forKey: "customInstructions")

        let oldSupport = dirs.support.appendingPathComponent("Glide", isDirectory: true)
        let newSupport = dirs.support.appendingPathComponent("Hyperglide", isDirectory: true)
        try FileManager.default.createDirectory(at: oldSupport.appendingPathComponent("Models/parakeet"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: newSupport, withIntermediateDirectories: true)
        try Data("old-app-notes".utf8).write(to: oldSupport.appendingPathComponent("AppNotes.json"))
        try Data("new-app-notes".utf8).write(to: newSupport.appendingPathComponent("AppNotes.json"))
        try Data("weights".utf8).write(to: oldSupport.appendingPathComponent("Models/parakeet/w.bin"))

        let oldCaches = dirs.caches.appendingPathComponent("Glide", isDirectory: true)
        let newCaches = dirs.caches.appendingPathComponent("Hyperglide", isDirectory: true)
        try FileManager.default.createDirectory(at: oldCaches, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: newCaches, withIntermediateDirectories: true)
        try Data("old-perf".utf8).write(to: oldCaches.appendingPathComponent("perf-metrics.jsonl"))
        try Data("old-perf-1".utf8).write(to: oldCaches.appendingPathComponent("perf-metrics.1.jsonl"))
        try Data("new-perf".utf8).write(to: newCaches.appendingPathComponent("perf-metrics.jsonl"))

        let keychain = MockKeychainMigrator(items: [
            "app.glide.mac": ["minimax": Data("old-mm".utf8), "deepseek": Data("old-ds".utf8)],
            "app.hyperglide.mac": ["minimax": Data("new-mm".utf8)],
        ])

        let context = LegacyDataMigration.Context(
            bundleIdentifier: "app.hyperglide.mac",
            defaults: newDomain.defaults,
            newDefaultsDomain: newDomain.name,
            sources: makeSources(glide: (glideDomain.name, "app.glide.mac")),
            targetKeychainService: "app.hyperglide.mac",
            supportDirectory: dirs.support,
            cachesDirectory: dirs.caches,
            keychain: keychain
        )

        LegacyDataMigration.runIfNeeded(context: context, touchKeychain: true)

        XCTAssertEqual(newDomain.defaults.string(forKey: "model"), "opus")
        XCTAssertEqual(newDomain.defaults.string(forKey: "customInstructions"), "keep mine")
        XCTAssertEqual(newDomain.defaults.string(forKey: "effort"), "high")
        XCTAssertEqual(try String(contentsOf: newSupport.appendingPathComponent("AppNotes.json"), encoding: .utf8), "new-app-notes")
        XCTAssertTrue(FileManager.default.fileExists(atPath: newSupport.appendingPathComponent("Models/parakeet/w.bin").path))
        XCTAssertEqual(try String(contentsOf: newCaches.appendingPathComponent("perf-metrics.jsonl"), encoding: .utf8), "new-perf")
        XCTAssertEqual(try String(contentsOf: newCaches.appendingPathComponent("perf-metrics.1.jsonl"), encoding: .utf8), "old-perf-1")
        XCTAssertEqual(keychain.items["app.hyperglide.mac"]?["minimax"], Data("new-mm".utf8))
        XCTAssertEqual(keychain.items["app.hyperglide.mac"]?["deepseek"], Data("old-ds".utf8))

        // Second run must be a no-op even if new items appear in old domain/folders/keychain.
        glideDomain.defaults.set(true, forKey: "speakReplies")
        try Data("late-file".utf8).write(to: oldSupport.appendingPathComponent("Late.txt"))
        keychain.items["app.glide.mac"]?["groq"] = Data("late-groq".utf8)
        let readsBefore = keychain.readCalls

        LegacyDataMigration.runIfNeeded(context: context, touchKeychain: true)

        XCTAssertNil(newDomain.defaults.object(forKey: "speakReplies"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: newSupport.appendingPathComponent("Late.txt").path))
        XCTAssertNil(keychain.items["app.hyperglide.mac"]?["groq"])
        XCTAssertEqual(keychain.readCalls, readsBefore)
    }

    func testFreefallChainWorksDirectlyAndGlideTakesPrecedenceOverFreefall() throws {
        // Case 1: direct jump from Freefall -> Hyperglide (no Glide domain or folder).
        let freefallOnly = makeDomain(label: "freefall-only")
        let hyperDirect = makeDomain(label: "hyper-direct")
        let directDirs = try makeTempRoot()
        freefallOnly.defaults.set("haiku", forKey: "model")
        let ffSupport = directDirs.support.appendingPathComponent("Freefall", isDirectory: true)
        try FileManager.default.createDirectory(at: ffSupport, withIntermediateDirectories: true)
        try Data("ff-notes".utf8).write(to: ffSupport.appendingPathComponent("AppNotes.json"))
        let directKeychain = MockKeychainMigrator(items: [
            "app.freefall.mac": ["openai": Data("ff-openai".utf8)],
        ])

        LegacyDataMigration.runIfNeeded(
            context: LegacyDataMigration.Context(
                bundleIdentifier: "app.hyperglide.mac",
                defaults: hyperDirect.defaults,
                newDefaultsDomain: hyperDirect.name,
                sources: makeSources(glide: ("nonexistent.\(UUID().uuidString)", "app.glide.mac"),
                                     freefall: (freefallOnly.name, "app.freefall.mac")),
                targetKeychainService: "app.hyperglide.mac",
                supportDirectory: directDirs.support,
                cachesDirectory: directDirs.caches,
                keychain: directKeychain
            ),
            touchKeychain: true
        )

        XCTAssertEqual(hyperDirect.defaults.string(forKey: "model"), "haiku")
        XCTAssertTrue(FileManager.default.fileExists(atPath: directDirs.support.appendingPathComponent("Hyperglide/AppNotes.json").path))
        XCTAssertEqual(directKeychain.items["app.hyperglide.mac"]?["openai"], Data("ff-openai".utf8))

        // Case 2: both Glide and stale Freefall exist — Glide wins.
        let glideBoth = makeDomain(label: "glide-both")
        let freefallBoth = makeDomain(label: "freefall-both")
        let hyperBoth = makeDomain(label: "hyper-both")
        let bothDirs = try makeTempRoot()

        glideBoth.defaults.set("sonnet", forKey: "model")
        freefallBoth.defaults.set("haiku", forKey: "model")
        freefallBoth.defaults.set(true, forKey: "speakReplies")
        let bothKeychain = MockKeychainMigrator(items: [
            "app.glide.mac": ["minimax": Data("glide-mm".utf8)],
            "app.freefall.mac": ["minimax": Data("stale-ff-mm".utf8), "groq": Data("ff-groq".utf8)],
        ])

        LegacyDataMigration.runIfNeeded(
            context: LegacyDataMigration.Context(
                bundleIdentifier: "app.hyperglide.mac",
                defaults: hyperBoth.defaults,
                newDefaultsDomain: hyperBoth.name,
                sources: makeSources(glide: (glideBoth.name, "app.glide.mac"),
                                     freefall: (freefallBoth.name, "app.freefall.mac")),
                targetKeychainService: "app.hyperglide.mac",
                supportDirectory: bothDirs.support,
                cachesDirectory: bothDirs.caches,
                keychain: bothKeychain
            ),
            touchKeychain: true
        )

        XCTAssertEqual(hyperBoth.defaults.string(forKey: "model"), "sonnet")
        XCTAssertEqual(hyperBoth.defaults.bool(forKey: "speakReplies"), true)
        XCTAssertEqual(bothKeychain.items["app.hyperglide.mac"]?["minimax"], Data("glide-mm".utf8))
        XCTAssertEqual(bothKeychain.items["app.hyperglide.mac"]?["groq"], Data("ff-groq".utf8))
    }

    func testGlideWithLegacyDefaultsDoneSkipsFreefallDefaults() throws {
        let glide = makeDomain(label: "glide-done")
        let freefall = makeDomain(label: "freefall-stale")
        let hyper = makeDomain(label: "hyper-skip-ff")
        let dirs = try makeTempRoot()

        glide.defaults.set("sonnet", forKey: "model")
        glide.defaults.set(true, forKey: RenameMigration.legacyDefaultsDoneKey)
        freefall.defaults.set("haiku", forKey: "model")
        freefall.defaults.set(true, forKey: "speakReplies")

        LegacyDataMigration.runIfNeeded(
            context: LegacyDataMigration.Context(
                bundleIdentifier: "app.hyperglide.mac",
                defaults: hyper.defaults,
                newDefaultsDomain: hyper.name,
                sources: makeSources(glide: (glide.name, "app.glide.mac"),
                                     freefall: (freefall.name, "app.freefall.mac")),
                targetKeychainService: "app.hyperglide.mac",
                supportDirectory: dirs.support,
                cachesDirectory: dirs.caches,
                keychain: MockKeychainMigrator(items: [:])
            ),
            touchKeychain: false
        )

        XCTAssertEqual(hyper.defaults.string(forKey: "model"), "sonnet")
        XCTAssertNil(hyper.defaults.object(forKey: "speakReplies"), "Freefall defaults must be skipped when Glide has legacyDefaultsDoneKey")
    }

    func testKeychainOutcomesAndUnbundledGuard() {
        let oldDomain = makeDomain(label: "old-guard")
        let newDomain = makeDomain(label: "new-guard")
        oldDomain.defaults.set("sonnet", forKey: "model")

        let retryKeychain = MockKeychainMigrator(
            items: ["app.glide.mac": ["minimax": Data("k".utf8)]],
            forcedReadOutcome: .retryLater
        )

        // Unbundled (`bundleIdentifier == nil`) and source bundle ids do nothing.
        LegacyDataMigration.runIfNeeded(
            context: LegacyDataMigration.Context(
                bundleIdentifier: nil,
                defaults: newDomain.defaults,
                newDefaultsDomain: newDomain.name,
                sources: makeSources(glide: (oldDomain.name, "app.glide.mac")),
                targetKeychainService: "app.hyperglide.mac",
                supportDirectory: nil,
                cachesDirectory: nil,
                keychain: retryKeychain
            ),
            touchKeychain: true
        )
        XCTAssertNil(newDomain.defaults.object(forKey: "model"))

        // `touchKeychain: false` migrates defaults but skips Keychain.
        let ctx = LegacyDataMigration.Context(
            bundleIdentifier: "app.hyperglide.mac",
            defaults: newDomain.defaults,
            newDefaultsDomain: newDomain.name,
            sources: makeSources(glide: (oldDomain.name, "app.glide.mac")),
            targetKeychainService: "app.hyperglide.mac",
            supportDirectory: nil,
            cachesDirectory: nil,
            keychain: retryKeychain
        )
        LegacyDataMigration.runIfNeeded(context: ctx, touchKeychain: false)
        XCTAssertTrue(newDomain.defaults.bool(forKey: RenameMigration.defaultsDoneKey))
        XCTAssertFalse(newDomain.defaults.bool(forKey: RenameMigration.keychainDoneKey))

        // `retryLater` does not record keychainDoneKey.
        LegacyDataMigration.runIfNeeded(context: ctx, touchKeychain: true)
        XCTAssertFalse(newDomain.defaults.bool(forKey: RenameMigration.keychainDoneKey))

        // `declined` records keychainDoneKey so the user isn't asked again.
        retryKeychain.forcedReadOutcome = .declined
        LegacyDataMigration.runIfNeeded(context: ctx, touchKeychain: true)
        XCTAssertTrue(newDomain.defaults.bool(forKey: RenameMigration.keychainDoneKey))
    }
}

private final class MockKeychainMigrator: KeychainMigrating {
    var items: [String: [String: Data]]
    var forcedReadOutcome: RenameMigration.KeychainOutcome?
    var readCalls = 0

    init(items: [String: [String: Data]], forcedReadOutcome: RenameMigration.KeychainOutcome? = nil) {
        self.items = items
        self.forcedReadOutcome = forcedReadOutcome
    }

    func listAccounts(service: String) -> Result<[String], RenameMigration.KeychainOutcome> {
        guard let accounts = items[service] else { return .failure(.finished) }
        return .success(accounts.keys.sorted())
    }

    func exists(service: String, account: String) -> Bool {
        items[service]?[account] != nil
    }

    func readValue(service: String, account: String) -> Result<Data?, RenameMigration.KeychainOutcome> {
        readCalls += 1
        if let forcedReadOutcome { return .failure(forcedReadOutcome) }
        return .success(items[service]?[account])
    }

    func add(_ value: Data, service: String, account: String) -> Bool {
        var bucket = items[service] ?? [:]
        guard bucket[account] == nil else { return true }
        bucket[account] = value
        items[service] = bucket
        return true
    }
}
