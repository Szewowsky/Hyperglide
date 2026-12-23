import os
import Security
import XCTest
import GlideCore
import GlideTestSupport
@testable import Glide

@MainActor
private final class DraftTestPermissions: PermissionsProviding {
    func state(_ kind: PermissionKind) -> PermissionState { .granted }
    func request(_ kind: PermissionKind) async -> PermissionState { .granted }
    func openSystemSettings(_ kind: PermissionKind) {}
}

/// A keychain in memory behind the Security calls: every call is atomic, as in the real one, and any can fail.
private final class FakeSecItems {
    var items: [String: [String: Any]] = [:]
    /// Reading a value fails, looking for the item doesn't (the user declined the prompt).
    var deniesValues = false
    /// Everything fails (locked).
    var isLocked = false
    var failsWrites = false
    private(set) var writes: [[String: Any]] = []
    private(set) var valueReads = 0

    var calls: SecItemCalls {
        var calls = SecItemCalls()
        calls.copyMatching = { [unowned self] request, result in
            let query = request as! [String: Any]
            if isLocked { return errSecInteractionNotAllowed }
            let wantsValue = query[kSecReturnData as String] as? Bool == true
            if wantsValue { valueReads += 1 }
            guard var item = items[account(query)] else { return errSecItemNotFound }
            if wantsValue, deniesValues { return errSecAuthFailed }
            if !wantsValue { item[kSecValueData as String] = nil }
            result?.pointee = item as CFDictionary
            return errSecSuccess
        }
        calls.update = { [unowned self] query, attributes in
            let name = account(query as! [String: Any])
            guard items[name] != nil else { return errSecItemNotFound }
            return write(name, attributes as! [String: Any])
        }
        calls.add = { [unowned self] request in
            let item = request as! [String: Any]
            guard items[account(item)] == nil else { return errSecDuplicateItem }
            return write(account(item), item)
        }
        calls.delete = { [unowned self] query in
            if isLocked || failsWrites { return errSecInteractionNotAllowed }
            return items.removeValue(forKey: account(query as! [String: Any])) == nil ? errSecItemNotFound : errSecSuccess
        }
        return calls
    }

    private func account(_ query: [String: Any]) -> String { query[kSecAttrAccount as String] as? String ?? "" }

    private func write(_ account: String, _ attributes: [String: Any]) -> OSStatus {
        writes.append(attributes)
        if isLocked || failsWrites { return errSecInteractionNotAllowed }
        items[account, default: [:]].merge(attributes) { _, new in new }
        return errSecSuccess
    }

    /// An item as 0.5.1 wrote it: no address.
    func addLegacy(_ value: String, account: String) { items[account] = [kSecValueData as String: Data(value.utf8)] }

    func value(_ account: String) -> String? {
        (items[account]?[kSecValueData as String] as? Data).map { String(decoding: $0, as: UTF8.self) }
    }

    func binding(_ account: String) -> KeyBinding? {
        (items[account]?[kSecAttrGeneric as String] as? Data).flatMap { KeyBinding(encoded: $0) }
    }
}

@MainActor
final class APIKeyStoreTests: XCTestCase {
    private static let keyA = "sk-test-KEY-AAAAAAAAAAAA"
    private static let keyB = "sk-test-KEY-BBBBBBBBBBBB"
    private let a = URL(string: "https://a.example/v1")!
    private let b = URL(string: "https://b.example/v1")!
    private let id = "custom-openai"

    private var fake: FakeSecItems!
    private var suite = ""
    private var defaults: UserDefaults!
    private var settings: AppSettings!
    private var keys: APIKeyStore!

    override func setUp() async throws {
        suite = "app.glide.tests.keys.\(UUID().uuidString)"
        defaults = InMemoryDefaults(suiteName: suite)
        settings = AppSettings(defaults: defaults, preferredLanguages: ["en-US"])
        fake = FakeSecItems()
        keys = makeStore()
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
        L10n.setSelection(.system)
    }

    /// A new store over the same keychain and preferences: the app after a restart.
    private func makeStore(environment: [String: String] = [:], allowsEnvironment: Bool = true) -> APIKeyStore {
        APIKeyStore(storage: KeychainStore(calls: fake.calls), legacyDefaults: defaults, allowsEnvironment: allowsEnvironment,
                    environment: { environment }, address: { [settings] in settings?.keyAddress(for: $0) })
    }

    private func key(_ store: APIKeyStore? = nil, for address: URL) throws -> String {
        try (store ?? keys).requestKey(for: id, address: address, provider: "Test")
    }

    private func assertRefused(_ store: APIKeyStore? = nil, for address: URL, _ expected: APIKeyAccessError = .otherAddress(provider: "Test"),
                               file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try key(store, for: address), file: file, line: line) {
            XCTAssertEqual($0 as? APIKeyAccessError, expected, file: file, line: line)
        }
    }

    private func binding(_ url: URL) -> KeyBinding { KeyBinding(provider: id, url: url)! }

    // MARK: One item, one address

    func testTheKeyAndItsAddressAreWrittenInOneCall() throws {
        XCTAssertEqual(keys.save("  \(Self.keyA)\n", for: id, address: a), .done)
        XCTAssertEqual(keys.save(Self.keyB, for: id, address: b), .done)
        XCTAssertEqual(fake.writes.count, 2)
        for write in fake.writes {
            XCTAssertNotNil(write[kSecValueData as String])
            XCTAssertNotNil(write[kSecAttrGeneric as String])
        }
        XCTAssertEqual(fake.value(id), Self.keyB)
        XCTAssertEqual(fake.binding(id), binding(b))
    }

    func testAKeyIsOnlyHandedOutForItsAddressCachedOrNot() throws {
        XCTAssertEqual(keys.save(Self.keyA, for: id, address: a), .done)
        for store in [keys!, makeStore()] {
            XCTAssertEqual(try key(store, for: a), Self.keyA)
            XCTAssertEqual(try key(store, for: URL(string: "https://A.example:443/other")!), Self.keyA, "the same server")
            assertRefused(store, for: b)
            assertRefused(store, for: URL(string: "http://a.example/v1")!)
            assertRefused(store, for: URL(string: "https://a.example:8443/v1")!)
            XCTAssertEqual(store.status(for: id, address: b), .otherAddress(binding(a)))
            XCTAssertFalse(store.hasKey(for: id, address: b))
            XCTAssertTrue(store.hasKey(for: id, address: a))
        }
    }

    func testAnInterruptedSaveLeavesTheOldPairAfterARestart() throws {
        XCTAssertEqual(keys.save(Self.keyA, for: id, address: a), .done)
        fake.failsWrites = true
        XCTAssertEqual(keys.save(Self.keyB, for: id, address: b), .keychainRefused)
        XCTAssertEqual(keys.allow(b, for: id, insteadOf: binding(a)), .keychainRefused)
        XCTAssertEqual(keys.remove(id), .keychainRefused)
        fake.failsWrites = false
        for store in [keys!, makeStore()] {
            XCTAssertEqual(try key(store, for: a), Self.keyA)
            assertRefused(store, for: b)
        }
    }

    /// The key is saved before the preferences: a crash in between leaves the new pair and the old address.
    func testACrashBetweenTheKeyAndThePreferencesSendsNothing() throws {
        settings.setBaseURL(a.absoluteString, for: .customOpenAI)
        settings.model = "custom-openai/m"
        XCTAssertEqual(keys.save(Self.keyA, for: id, address: a), .done)
        XCTAssertEqual(keys.save(Self.keyB, for: id, address: b), .done)
        let restarted = makeStore()
        XCTAssertThrowsError(try settings.requestAPIConfig(keys: restarted))
        XCTAssertNil(settings.selectedAPIConfig(keys: restarted))
        XCTAssertNotNil(settings.apiSetupProblem(keys: restarted))
        settings.setBaseURL(b.absoluteString, for: .customOpenAI)
        XCTAssertEqual(try settings.requestAPIConfig(keys: restarted)?.apiKey, Self.keyB)
    }

    func testAnOptionalKeyForAnotherAddressStopsAServerThatNeedsNone() throws {
        let home = URL(string: "http://192.168.1.4:8000/v1")!
        XCTAssertEqual(keys.save(Self.keyA, for: id, address: a), .done)
        settings.setBaseURL(home.absoluteString, for: .customOpenAI)
        settings.model = "custom-openai/m"
        XCTAssertFalse(settings.requiresAPIKey(.customOpenAI))
        XCTAssertThrowsError(try settings.requestAPIConfig(keys: keys), "not even without the key")
        XCTAssertNotNil(settings.apiSetupProblem(keys: keys))
        XCTAssertEqual(keys.remove(id), .done)
        XCTAssertEqual(try settings.requestAPIConfig(keys: keys)?.apiKey, "")
        XCTAssertNil(settings.apiSetupProblem(keys: keys))
    }

    func testConsentCoversExactlyOnePairAndDoesntRewriteTheKey() throws {
        XCTAssertEqual(keys.save(Self.keyA, for: id, address: a), .done)
        XCTAssertEqual(keys.allow(b, for: id, insteadOf: binding(URL(string: "https://c.example")!)), .changedMeanwhile)
        assertRefused(for: b)
        XCTAssertEqual(keys.allow(b, for: id, insteadOf: binding(a)), .done)
        XCTAssertNil(fake.writes.last?[kSecValueData as String])
        XCTAssertEqual(try key(for: b), Self.keyA)
        assertRefused(for: a)
    }

    func testNoAddressNoKey() {
        XCTAssertEqual(keys.save(Self.keyA, for: id, address: nil), .noAddress)
        XCTAssertEqual(keys.save(" ", for: id, address: a), .noAddress)
        XCTAssertTrue(fake.writes.isEmpty)
    }

    func testARunningTaskLocksItsKeyAndAddressOnly() {
        XCTAssertEqual(keys.save(Self.keyA, for: id, address: a), .done)
        settings.setBaseURL(a.absoluteString, for: .customOpenAI)
        keys.isInUse = { [id] in $0 == id }
        settings.isConnectionInUse = { [id] in $0 == id }
        XCTAssertEqual(keys.save(Self.keyB, for: id, address: a), .inUse)
        XCTAssertEqual(keys.remove(id), .inUse)
        XCTAssertEqual(keys.allow(b, for: id, insteadOf: binding(a)), .inUse)
        XCTAssertFalse(settings.setBaseURL(b.absoluteString, for: .customOpenAI))
        XCTAssertEqual(settings.keyAddress(for: .customOpenAI), a)
        XCTAssertEqual(fake.value(id), Self.keyA)
        XCTAssertEqual(keys.save(Self.keyB, for: "openai", address: ModelPreset.openai.baseURL), .done, "another connection can be saved")
    }

    // MARK: Keys from 0.5.1

    func testAnOldKeyGetsTheAddressItWasUsedWithAndIsNotRewritten() throws {
        fake.addLegacy(Self.keyA, account: id)
        settings.setBaseURL(a.absoluteString, for: .customOpenAI)
        keys.recordLegacyAddresses(settings.legacyKeyAddresses)
        // Edited, and even restarted, before the key was first read.
        settings.setBaseURL(b.absoluteString, for: .customOpenAI)
        let restarted = makeStore()
        restarted.recordLegacyAddresses(settings.legacyKeyAddresses)
        XCTAssertEqual(restarted.status(for: id, address: b), .otherAddress(binding(a)))
        assertRefused(restarted, for: b)
        XCTAssertEqual(try key(restarted, for: a), Self.keyA)
        XCTAssertEqual(fake.binding(id), binding(a))
        XCTAssertTrue(fake.writes.allSatisfy { $0[kSecValueData as String] == nil }, "only the address was added")
    }

    func testAnInterruptedMigrationFinishesLater() throws {
        fake.addLegacy(Self.keyA, account: id)
        settings.setBaseURL(a.absoluteString, for: .customOpenAI)
        keys.recordLegacyAddresses(settings.legacyKeyAddresses)
        fake.failsWrites = true
        XCTAssertEqual(try key(for: a), Self.keyA)
        assertRefused(for: b)
        XCTAssertNil(fake.binding(id))
        fake.failsWrites = false
        XCTAssertEqual(try key(makeStore(), for: a), Self.keyA)
        XCTAssertEqual(fake.binding(id), binding(a))
    }

    func testAnOldKeyWithoutAReliableAddressNeedsConfirmation() throws {
        fake.addLegacy(Self.keyA, account: id)
        keys.recordLegacyAddresses(settings.legacyKeyAddresses) // No address was ever entered.
        XCTAssertNil(settings.legacyKeyAddresses[id])
        settings.setBaseURL(a.absoluteString, for: .customOpenAI)
        XCTAssertEqual(keys.status(for: id), .otherAddress(nil))
        assertRefused(for: a)
        XCTAssertEqual(keys.allow(a, for: id, insteadOf: nil), .done)
        XCTAssertEqual(try key(for: a), Self.keyA)
    }

    // MARK: Denied, absent, present

    func testADeniedReadIsNotAMissingKeyAndTryAgainWorksAtOnce() async throws {
        XCTAssertEqual(keys.save(Self.keyA, for: id, address: a), .done)
        let store = makeStore()
        fake.deniesValues = true
        assertRefused(store, for: a, .unreadable(provider: "Test"))
        XCTAssertEqual(store.status(for: id, address: a), .unreadable)
        await waitUntilTrue { store.revision == 1 }
        let reads = fake.valueReads
        assertRefused(store, for: a, .unreadable(provider: "Test"))
        XCTAssertEqual(fake.valueReads, reads, "automatic attempts wait")

        fake.deniesValues = false
        settings.setBaseURL(a.absoluteString, for: .customOpenAI)
        XCTAssertEqual(store.retry(id), .present, "no waiting for the user")
        XCTAssertEqual(try key(store, for: a), Self.keyA)
        await waitUntilTrue { store.revision > 1 }
    }

    func testAFailedLookUpIsNotRememberedAsAbsence() {
        XCTAssertEqual(keys.save(Self.keyA, for: id, address: a), .done)
        let store = makeStore()
        fake.isLocked = true
        XCTAssertEqual(store.status(for: id, address: a), .unreadable)
        fake.isLocked = false
        store.retry(id)
        XCTAssertEqual(store.status(for: id, address: a), .present)
        XCTAssertEqual(store.status(for: "openai", address: a), .absent)
    }

    func testAskingForTheStatusNeverReadsTheValue() {
        XCTAssertEqual(keys.save(Self.keyA, for: id, address: a), .done)
        let store = makeStore()
        _ = store.status(for: id, address: a)
        _ = store.hasKey(for: id, address: b)
        XCTAssertEqual(fake.valueReads, 0)
    }

    private func waitUntilTrue(file: StaticString = #filePath, line: UInt = #line, _ condition: () -> Bool) async {
        try? await eventually(condition)
        XCTAssertTrue(condition(), file: file, line: line)
    }

    // MARK: Environment and debug modes

    func testTheEnvironmentOnlyCountsWhereItIsAllowed() throws {
        let variables = ["GLIDE_CUSTOM_OPENAI_API_KEY": Self.keyB]
        let debug = makeStore(environment: variables)
        debug.recordStartupAddresses([id: a])
        XCTAssertEqual(debug.status(for: id, address: a), .environment)
        XCTAssertEqual(try key(debug, for: a), Self.keyB)
        let release = makeStore(environment: variables, allowsEnvironment: false)
        release.recordStartupAddresses([id: a])
        XCTAssertNil(release.environmentKey(for: id))
        XCTAssertFalse(release.hasKey(for: id, address: a))
        XCTAssertEqual(release.status(for: id, address: a), .absent)
        XCTAssertEqual(try key(release, for: a), "")
    }

    func testAnEnvironmentKeyNeverReachesAnAddressEnteredLater() throws {
        let store = makeStore(environment: ["GLIDE_CUSTOM_OPENAI_API_KEY": Self.keyB, "GLIDE_OPENAI_API_KEY": Self.keyB])
        store.recordStartupAddresses([id: a])
        store.recordStartupAddresses([id: b]) // Too late to change it.
        settings.model = "custom-openai/m"
        settings.setBaseURL(a.absoluteString, for: .customOpenAI)
        XCTAssertEqual(try settings.requestAPIConfig(keys: store)?.apiKey, Self.keyB)
        settings.setBaseURL(b.absoluteString, for: .customOpenAI)
        XCTAssertEqual(store.status(for: id, address: b), .absent)
        XCTAssertFalse(store.hasKey(for: id, address: b))
        XCTAssertEqual(try settings.requestAPIConfig(keys: store)?.apiKey, "")
        XCTAssertEqual(store.save(Self.keyA, for: id, address: b), .done)
        XCTAssertEqual(try key(store, for: b), Self.keyA, "the key saved for the new address")
        XCTAssertEqual(store.status(for: "openai", address: ModelPreset.openai.baseURL), .environment, "a fixed address needs no record")
        XCTAssertEqual(store.status(for: id, address: nil), .otherAddress(binding(b)))
    }

    // MARK: The command bar's hint

    func testTheHintOffersTheStepThatFixesTheKey() {
        settings.model = "openai/gpt-x"
        let address = ModelPreset.openai.baseURL
        XCTAssertEqual(settings.apiKeyRepair(keys: keys), .enterKey)
        XCTAssertNotNil(settings.apiSetupProblem(keys: keys))
        XCTAssertEqual(keys.save(Self.keyA, for: "openai", address: address), .done)
        XCTAssertNil(settings.apiKeyRepair(keys: keys))
        XCTAssertNil(settings.apiSetupProblem(keys: keys))
        XCTAssertEqual(keys.remove("openai"), .done)
        XCTAssertEqual(settings.apiKeyRepair(keys: keys), .enterKey)

        XCTAssertEqual(keys.save(Self.keyA, for: "openai", address: address), .done)
        let restarted = makeStore()
        fake.deniesValues = true
        XCTAssertThrowsError(try settings.requestAPIConfig(keys: restarted))
        XCTAssertEqual(settings.apiKeyRepair(keys: restarted), .retryRead)
        XCTAssertNotNil(settings.apiSetupProblem(keys: restarted))
        restarted.retry("openai")
        XCTAssertEqual(settings.apiKeyRepair(keys: restarted), .retryRead, "refused again")
        fake.deniesValues = false
        restarted.retry("openai")
        XCTAssertNil(settings.apiKeyRepair(keys: restarted))
    }

    func testTheHintLeavesOtherProblemsAlone() {
        settings.setBaseURL("http://localhost:8000/v1", for: .customOpenAI)
        settings.model = "custom-openai/m"
        XCTAssertNil(settings.apiKeyRepair(keys: keys), "an optional key")
        settings.setBaseURL("", for: .customOpenAI)
        XCTAssertNil(settings.apiKeyRepair(keys: keys), "the address comes first")
        settings.model = "codex/gpt-6.3-astra"
        XCTAssertNil(settings.apiKeyRepair(keys: keys))
    }

    func testDebugModesNeverSendASavedKeyToAnotherAddress() throws {
        XCTAssertEqual(keys.save(Self.keyA, for: id, address: a), .done)
        settings.setBaseURL(b.absoluteString, for: .customOpenAI)
        XCTAssertEqual(try DebugOptions.apiKey(for: .customOpenAI, baseURL: b, settings: settings, keys: keys), "")
        XCTAssertThrowsError(try DebugOptions.apiKey(for: .customOpenAI, baseURL: nil, settings: settings, keys: keys))
        let refused = DebugOptions.apiConfig(for: "custom-openai/m", baseURL: nil, settings: settings, keys: keys)
        XCTAssertNil(refused.config)
        XCTAssertFalse(try XCTUnwrap(refused.problem).contains(Self.keyA))
    }

    func testListingInDebugStopsBeforeTheRequest() async {
        XCTAssertEqual(keys.save(Self.keyA, for: id, address: a), .done)
        settings.setBaseURL(b.absoluteString, for: .customOpenAI)
        var lines: [String] = []
        let code = await ModelListing.run(arguments: ["Glide", "--list-models", id], settings: settings, keys: keys, listProviderModels: { _, _ in
            XCTFail("asked the server")
            return []
        }, emit: { lines.append($0) })
        XCTAssertEqual(code, 1)
        XCTAssertFalse(lines.joined().contains(Self.keyA))
    }

    // MARK: A running task

    func testATaskKeepsItsServerAndKeyWhateverIsPickedMeanwhile() throws {
        settings.setBaseURL(a.absoluteString, for: .customOpenAI)
        settings.model = "custom-openai/m"
        XCTAssertEqual(keys.save(Self.keyA, for: id, address: a), .done)
        let pin = APIConnectionPin()
        func config(launching: Bool = false, busy: Bool = true) throws -> HTTPModelConfig? {
            try pin.config(settings: settings, keys: keys, isLaunching: launching, isBusy: busy)
        }
        XCTAssertEqual(try config(launching: true)?.baseURL, a)
        settings.setBaseURL(b.absoluteString, for: .customOpenAI)
        XCTAssertEqual(try config()?.baseURL, a)
        XCTAssertEqual(try config()?.apiKey, Self.keyA)
        settings.model = "openai/gpt-x"
        XCTAssertEqual(try config()?.baseURL, a, "the missing OpenAI key is no concern of this task")
    }

    func testWarmingUpForAnotherServerDoesntBecomeTheTasksConnection() throws {
        settings.setBaseURL(a.absoluteString, for: .customOpenAI)
        settings.model = "custom-openai/m"
        XCTAssertEqual(keys.save(Self.keyA, for: id, address: a), .done)
        let pin = APIConnectionPin()
        _ = try pin.config(settings: settings, keys: keys, isLaunching: true, isBusy: false)
        // Looked at another provider and came back before the settings change was noticed.
        settings.model = "ollama/qwen"
        _ = try pin.config(settings: settings, keys: keys, isLaunching: false, isBusy: false)
        settings.model = "custom-openai/m"
        XCTAssertEqual(try pin.config(settings: settings, keys: keys, isLaunching: false, isBusy: true)?.baseURL, a)
    }

    /// Another app, or an older Hyperglide, wrote the Keychain item, and the user pressed Try again.
    func testAKeyReplacedOutsideTheAppStopsTheTaskAndIsAnotherConnection() throws {
        settings.setBaseURL(a.absoluteString, for: .customOpenAI)
        settings.model = "custom-openai/m"
        XCTAssertEqual(keys.save(Self.keyA, for: id, address: a), .done)
        let pin = APIConnectionPin()
        _ = try pin.config(settings: settings, keys: keys, isLaunching: true, isBusy: false)
        let connection = settings.agentSettings(keys: keys).connection
        keys.retry(id)
        XCTAssertEqual(settings.agentSettings(keys: keys).connection, connection, "the same key, read again")
        XCTAssertEqual(try pin.config(settings: settings, keys: keys, isLaunching: false, isBusy: true)?.apiKey, Self.keyA)

        fake.items[id]?[kSecValueData as String] = Data(Self.keyB.utf8)
        keys.retry(id)
        XCTAssertNotEqual(settings.agentSettings(keys: keys).connection, connection)
        for model in ["custom-openai/m", "openai/gpt-x"] {
            settings.model = model // Whatever is selected meanwhile, the task runs with its own key or not at all.
            XCTAssertThrowsError(try pin.config(settings: settings, keys: keys, isLaunching: false, isBusy: true)) {
                XCTAssertEqual($0 as? HTTPModelSessionError, .connectionChanged)
            }
        }
        settings.model = "custom-openai/m"
        XCTAssertEqual(try pin.config(settings: settings, keys: keys, isLaunching: true, isBusy: true)?.apiKey, Self.keyB,
                       "a new conversation starts with it")
    }

    func testAKeyTheKeychainRefusesOnTryAgainEndsTheConnection() throws {
        settings.setBaseURL(a.absoluteString, for: .customOpenAI)
        settings.model = "custom-openai/m"
        XCTAssertEqual(keys.save(Self.keyA, for: id, address: a), .done)
        let pin = APIConnectionPin()
        _ = try pin.config(settings: settings, keys: keys, isLaunching: true, isBusy: false)
        let connection = settings.agentSettings(keys: keys).connection
        fake.deniesValues = true
        XCTAssertEqual(keys.retry(id), .unreadable)
        XCTAssertNotEqual(settings.agentSettings(keys: keys).connection, connection)
        XCTAssertThrowsError(try pin.config(settings: settings, keys: keys, isLaunching: false, isBusy: true)) {
            XCTAssertNotNil($0 as? APIKeyAccessError)
        }
    }

    func testAKeyFoundReplacedWhileAllowingAnAddressIsAnotherConnection() {
        XCTAssertEqual(keys.save(Self.keyA, for: id, address: a), .done)
        let revision = keys.credentialRevision(for: id)
        XCTAssertEqual(keys.allow(b, for: id, insteadOf: KeyBinding(provider: id, url: b)), .changedMeanwhile)
        XCTAssertEqual(keys.credentialRevision(for: id), revision + 1)
    }

    func testAnotherKeyOrServerIsAnotherConnectionAtOnce() {
        settings.setBaseURL(a.absoluteString, for: .customOpenAI)
        settings.model = "custom-openai/m"
        let start = settings.agentSettings(keys: keys).connection
        XCTAssertEqual(settings.agentSettings(keys: keys).connection, start)
        XCTAssertEqual(keys.save(Self.keyA, for: id, address: a), .done)
        let saved = settings.agentSettings(keys: keys).connection
        XCTAssertNotEqual(saved, start)
        settings.setBaseURL(b.absoluteString, for: .customOpenAI)
        XCTAssertNotEqual(settings.agentSettings(keys: keys).connection, saved)
        XCTAssertFalse("\(String(describing: saved))".contains(Self.keyA))
    }

    func testOnlyTheBuiltInLocalAddressIsListedAtStartupAndALateAnswerNeedsTheSameConnection() {
        settings.activateAI(model: "ollama/qwen3")
        let ollama = settings.automaticLocalServerCheck(keys: keys)
        XCTAssertNotNil(ollama, "Ollama at its built-in address on this Mac")
        settings.setBaseURL("http://localhost:11500", for: .ollama)
        XCTAssertNil(settings.automaticLocalServerCheck(keys: keys), "another port on this Mac is the user's own address")
        settings.setBaseURL("http://localhost:11434", for: .ollama)
        XCTAssertNil(settings.automaticLocalServerCheck(keys: keys), "the built-in address typed in is the user's too")
        settings.setBaseURL("", for: .ollama)
        XCTAssertEqual(settings.automaticLocalServerCheck(keys: keys), ollama)

        settings.activateAI(model: "lmstudio/qwen3")
        let lmstudio = settings.automaticLocalServerCheck(keys: keys)
        XCTAssertNotNil(lmstudio)
        XCTAssertNotEqual(lmstudio, ollama, "the same model name at another provider")
        XCTAssertEqual(keys.save(Self.keyA, for: "lmstudio", address: settings.keyAddress(for: .lmstudio)), .done)
        let withKey = settings.automaticLocalServerCheck(keys: keys)
        XCTAssertNotEqual(withKey, lmstudio, "another key, same model")
        XCTAssertFalse("\(String(describing: withKey))".contains(Self.keyA))
        settings.setBaseURL("http://192.168.1.5:1234/v1", for: .lmstudio)
        XCTAssertNil(settings.automaticLocalServerCheck(keys: keys), "an own address with an optional key is never listed by itself")
        settings.setBaseURL("", for: .lmstudio)
        XCTAssertEqual(settings.automaticLocalServerCheck(keys: keys), withKey)

        settings.skipAI()
        XCTAssertNil(settings.automaticLocalServerCheck(keys: keys), "AI skipped")
        settings.activateAI(model: "custom-openai/qwen3")
        XCTAssertNil(settings.automaticLocalServerCheck(keys: keys), "not a local preset")
    }

    // MARK: The field in Settings

    private func makeEditor(tested: @escaping @Sendable () -> Void = {}, listed: @escaping @Sendable () -> Void = {})
        -> (UIProviderSetup, UIProviderSetupState) {
        let state = UIProviderSetupState(testConnection: { _ in
            tested()
            return ModelConnectionTest(ok: true, firstTokenMs: 1, totalMs: 1, message: "ok")
        }, listProviderModels: { _, _ in
            listed()
            return ["m"]
        })
        state.reset(for: .customOpenAI, settings: settings)
        return (UIProviderSetup(preset: .customOpenAI, settings: settings, keys: keys, state: state), state)
    }

    func testTestingAndListingStopAtAKeyForAnotherAddress() async throws {
        XCTAssertEqual(keys.save(Self.keyA, for: id, address: a), .done)
        settings.setBaseURL(b.absoluteString, for: .customOpenAI)
        settings.model = "custom-openai/m"
        let (editor, state) = makeEditor(tested: { XCTFail("tested") }, listed: { XCTFail("listed") })
        XCTAssertNotNil(editor.testBlocker)
        XCTAssertFalse(editor.canList)
        XCTAssertTrue(editor.showsKeyField)
        editor.runTest()
        editor.refreshModels()
        await Task.yield()
        XCTAssertFalse(state.testing)
        XCTAssertFalse(state.refreshing)
        XCTAssertNotNil(state.listError)
    }

    func testAnotherConnectionClearsTheListAndTheTest() async {
        settings.setBaseURL("http://localhost:8000/v1", for: .customOpenAI)
        settings.model = "custom-openai/m"
        let (editor, state) = makeEditor()
        editor.refreshModels()
        editor.runTest()
        await waitUntilTrue { !state.fetchedModels.isEmpty && state.testResult != nil }
        state.connectionChanged()
        XCTAssertTrue(state.fetchedModels.isEmpty)
        XCTAssertNil(state.testResult)
    }

    func testTheFieldTellsTheStatesApartInBothLanguages() {
        for language in [InterfaceLanguage.english, .polish] {
            L10n.setSelection(language)
            func display(_ status: APIKeyStatus, requiresKey: Bool = true) -> APIKeyFieldDisplay {
                APIKeyFieldDisplay(status: status, presetID: id, address: binding(b), requiresKey: requiresKey)
            }
            let states = [display(.absent), display(.present), display(.unreadable), display(.otherAddress(binding(a))), display(.otherAddress(nil))]
            XCTAssertEqual(Set(states.map(\.title)).count, states.count)
            XCTAssertEqual(states.map(\.actions), [[], [.remove], [.tryAgain, .remove], [.allowAddress, .remove], [.allowAddress, .remove]])
            XCTAssertTrue(states[3].detail.contains("https://a.example") && states[3].detail.contains("https://b.example"), states[3].detail)
            XCTAssertFalse(display(.environment).acceptsKey)
            XCTAssertEqual(display(.absent, requiresKey: false).tone, .neutral)
            let noAddress = APIKeyFieldDisplay(status: .absent, presetID: id, address: nil, requiresKey: true)
            XCTAssertFalse(noAddress.acceptsKey)
            for change in [APIKeyChange.inUse, .noAddress, .changedMeanwhile, .keychainRefused] { XCTAssertNotNil(change.problem) }
            XCTAssertNil(APIKeyChange.done.problem)
        }
    }

    func testTheFieldTellsTheStagedStatesApartInBothLanguages() {
        var titles: [InterfaceLanguage: [String]] = [:]
        for language in [InterfaceLanguage.english, .polish] {
            L10n.setSelection(language)
            func display(_ status: APIKeyStatus, _ decision: StagedKeyDecision? = nil, draft: Bool = false) -> APIKeyFieldDisplay {
                APIKeyFieldDisplay(status: status, presetID: id, address: binding(b), requiresKey: true,
                                   stagedDecision: decision, hasKeyDraft: draft)
            }
            let draft = display(.present, draft: true)
            let undoRemoval = display(.present, .remove)
            let consent = display(.otherAddress(binding(a)), .allowAddress(saved: binding(a), target: binding(b)))
            let refused = display(.otherAddress(binding(a)), .allowAddress(saved: binding(a), target: binding(c)))
            let environment = display(.environment, .remove, draft: true)
            let states = [draft, undoRemoval, consent, refused, environment]
            XCTAssertEqual(Set(states.map(\.title)).count, states.count)
            XCTAssertEqual(states.map(\.actions), [[.clearDraft], [.undoDecision], [.undoDecision, .remove], [.allowAddress, .remove], []])
            XCTAssertEqual(states.map(\.showsMask), [false, false, true, true, false])
            XCTAssertEqual(states.map(\.acceptsKey), [true, true, true, true, false])
            XCTAssertTrue(draft.detail.contains("https://b.example"), draft.detail)
            XCTAssertNotEqual(display(.otherAddress(binding(a)), draft: true).detail, draft.detail)
            XCTAssertTrue(consent.detail.contains("https://a.example") && consent.detail.contains("https://b.example"), consent.detail)
            XCTAssertEqual(refused, display(.otherAddress(binding(a))))
            XCTAssertEqual(environment, display(.environment))
            titles[language] = states.map(\.title)
        }
        XCTAssertTrue(zip(titles[.english] ?? [], titles[.polish] ?? []).allSatisfy { $0 != $1 }, "\(titles)")
    }

    // MARK: The draft in Settings and onboarding (05)

    private let c = URL(string: "https://c.example/v1")!

    /// A provider state whose test and list must not run unless a test says so.
    private func makeQuietState() -> UIProviderSetupState {
        UIProviderSetupState(testConnection: { _ in
            XCTFail("tested")
            return ModelConnectionTest(ok: false, firstTokenMs: nil, totalMs: nil, message: "")
        }, listProviderModels: { _, _ in
            XCTFail("listed")
            return []
        })
    }

    private func makeCenter(_ state: UIProviderSetupState? = nil) -> AIProviderCenterState {
        AIProviderCenterState(liveSettings: settings, keys: keys,
                              claude: UIClaudeStatusModel { ClaudeStatus() },
                              providerState: state ?? makeQuietState(),
                              codexStatusProvider: { nil })
    }

    /// What the view does when the user types: the field's draft, the draft settings, the model and maybe a key.
    private func edit(_ center: AIProviderCenterState, address: URL, key: String? = nil, model: String = "m") {
        center.providerState.baseURLDraft = address.absoluteString
        center.draftSettings.setBaseURL(address.absoluteString, for: .customOpenAI)
        center.draftSettings.model = "custom-openai/\(model)"
        if let key { center.providerState.keyDraft = key }
    }

    /// The app after a restart: new settings and a new key store over the same preferences and keychain.
    private func restart() -> (settings: AppSettings, keys: APIKeyStore) {
        let restarted = AppSettings(defaults: defaults, preferredLanguages: ["en-US"])
        let store = APIKeyStore(storage: KeychainStore(calls: fake.calls), legacyDefaults: defaults,
                                allowsEnvironment: false, environment: { [:] },
                                address: { [restarted] in restarted.keyAddress(for: $0) })
        return (restarted, store)
    }

    func testSaveWithoutActivationActivationAndCancelDifferAfterARestart() throws {
        settings.activateAI(model: "sonnet")
        let center = makeCenter()

        // Typing writes nothing; closing the window drops the key and the address.
        center.inspectProvider(id)
        edit(center, address: a, key: Self.keyA)
        XCTAssertTrue(center.hasUnsavedChanges)
        XCTAssertTrue(fake.writes.isEmpty)
        XCTAssertEqual(keys.status(for: id, address: a), .absent)
        center.cleanupOnWindowClose()
        XCTAssertEqual(center.providerState.keyDraft, "")
        var restarted = restart()
        XCTAssertEqual(restarted.keys.status(for: id, address: a), .absent)
        XCTAssertNil(restarted.settings.providerBaseURLs[id])
        XCTAssertEqual(restarted.settings.model, "sonnet")

        // Save: the key with its address, the address and the model, without activation or a test.
        center.inspectProvider(id)
        edit(center, address: a, key: Self.keyA)
        XCTAssertTrue(center.saveConfiguration())
        XCTAssertNil(center.saveError)
        XCTAssertEqual(center.providerState.keyDraft, "")
        XCTAssertFalse(center.hasUnsavedChanges)
        restarted = restart()
        XCTAssertEqual(try key(restarted.keys, for: a), Self.keyA)
        XCTAssertEqual(restarted.settings.providerBaseURLs[id], a.absoluteString)
        XCTAssertEqual(restarted.settings.lastModel(for: .customOpenAI), "m")
        XCTAssertEqual(restarted.settings.model, "sonnet")
        XCTAssertEqual(restarted.settings.providerID, AppSettings.claudeProviderID)

        // Use model: the same configuration, now active, also after a restart.
        XCTAssertTrue(center.canCommitInspectedProvider)
        XCTAssertTrue(center.saveAndActivate())
        restarted = restart()
        XCTAssertTrue(restarted.settings.isAIActivated)
        XCTAssertEqual(restarted.settings.model, "custom-openai/m")
        XCTAssertEqual(try restarted.settings.requestAPIConfig(keys: restarted.keys)?.apiKey, Self.keyA)
    }

    func testAKeychainThatRefusesTheSaveKeepsTheOldPairTheSettingsAndTheDraft() throws {
        settings.setBaseURL(a.absoluteString, for: .customOpenAI)
        settings.activateAI(model: "sonnet")
        XCTAssertEqual(keys.save(Self.keyA, for: id, address: a), .done)
        let center = makeCenter()
        center.inspectProvider(id)
        edit(center, address: b, key: Self.keyB)
        XCTAssertTrue(center.canCommitInspectedProvider)

        fake.failsWrites = true
        XCTAssertFalse(center.saveAndActivate())
        XCTAssertEqual(center.saveError, L10n.tr("provider.ui.keychain_save_failed"))
        XCTAssertFalse(center.saveConfiguration())
        XCTAssertEqual(fake.value(id), Self.keyA)
        XCTAssertEqual(fake.binding(id), binding(a))
        XCTAssertEqual(settings.providerBaseURLs[id], a.absoluteString)
        XCTAssertEqual(settings.model, "sonnet")
        // The draft stays for another try.
        XCTAssertEqual(center.providerState.keyDraft, Self.keyB)
        XCTAssertTrue(center.hasUnsavedChanges)

        fake.failsWrites = false
        let restarted = restart()
        XCTAssertEqual(try key(restarted.keys, for: a), Self.keyA)
        assertRefused(restarted.keys, for: b)
        XCTAssertEqual(restarted.settings.providerBaseURLs[id], a.absoluteString)
        XCTAssertEqual(restarted.settings.model, "sonnet")
    }

    func testAnAddressChangeNeedsADecisionAndAConsentCoversOnePairOfThisDraft() throws {
        settings.setBaseURL(a.absoluteString, for: .customOpenAI)
        settings.activateAI(model: "sonnet")
        XCTAssertEqual(keys.save(Self.keyA, for: id, address: a), .done)
        let center = makeCenter()
        let state = center.providerState
        center.inspectProvider(id)
        edit(center, address: b)

        // The new address alone would leave the key for the old one: refused, both addresses named.
        XCTAssertEqual(center.draftCommitIssue, .keyNeedsDecision(saved: binding(a), target: binding(b)))
        XCTAssertFalse(center.saveConfiguration())
        let message = try XCTUnwrap(center.saveError)
        XCTAssertTrue(message.contains("https://a.example") && message.contains("https://b.example"), message)
        XCTAssertEqual(settings.providerBaseURLs[id], a.absoluteString)

        // The consent is staged, not written, and only for this pair.
        XCTAssertTrue(state.stageAddressConsent(saved: binding(a), for: b))
        XCTAssertEqual(state.draftKeyStatus(for: .customOpenAI, settings: center.draftSettings, keys: keys), .present)
        XCTAssertEqual(fake.binding(id), binding(a))
        state.baseURLDraft = c.absoluteString
        XCTAssertNil(state.stagedKeyDecision, "another address drops the consent")
        state.baseURLDraft = b.absoluteString
        XCTAssertNil(state.stagedKeyDecision, "and going back doesn't bring it back")
        XCTAssertFalse(center.saveConfiguration())

        XCTAssertTrue(state.stageAddressConsent(saved: binding(a), for: b))
        XCTAssertTrue(center.saveConfiguration())
        XCTAssertEqual(fake.value(id), Self.keyA, "the key isn't rewritten")
        XCTAssertEqual(fake.binding(id), binding(b))
        XCTAssertEqual(settings.providerBaseURLs[id], b.absoluteString)
        XCTAssertEqual(settings.model, "sonnet")
        let restarted = restart()
        XCTAssertEqual(try key(restarted.keys, for: b), Self.keyA)
        assertRefused(restarted.keys, for: a)
    }

    func testTestAndListUseTheDraftAndNeverSendAKeyToAnotherServer() async throws {
        settings.setBaseURL(a.absoluteString, for: .customOpenAI)
        settings.activateAI(model: "sonnet")
        XCTAssertEqual(keys.save(Self.keyA, for: id, address: a), .done)
        let sent = OSAllocatedUnfairLock<[(host: String, key: String)]>(initialState: [])
        let state = UIProviderSetupState(testConnection: { config in
            sent.withLock { $0.append((config.baseURL.host ?? "", config.apiKey)) }
            return ModelConnectionTest(ok: true, firstTokenMs: 1, totalMs: 1, message: "ok")
        }, listProviderModels: { config, _ in
            sent.withLock { $0.append((config.baseURL.host ?? "", config.apiKey)) }
            return ["m"]
        })
        let center = makeCenter(state)
        center.inspectProvider(id)
        let writes = fake.writes.count

        // Server B with A's key: nothing is asked.
        edit(center, address: b)
        state.testDraft(for: .customOpenAI, settings: center.draftSettings, keys: keys)
        state.refreshDraftModels(for: .customOpenAI, settings: center.draftSettings, keys: keys)
        XCTAssertFalse(state.testing)
        XCTAssertEqual(state.listFailure, .other, "refused here, not by the server")
        XCTAssertFalse(state.offersManualModelID)
        XCTAssertTrue(sent.withLock { $0.isEmpty })

        // A key typed for B goes to B, before it is saved.
        state.keyDraft = Self.keyB
        state.testDraft(for: .customOpenAI, settings: center.draftSettings, keys: keys)
        await waitUntilTrue { state.testResult != nil }
        state.refreshDraftModels(for: .customOpenAI, settings: center.draftSettings, keys: keys)
        await waitUntilTrue { !state.fetchedModels.isEmpty }

        // Back on A without a typed key: A's own key, at A only.
        state.keyDraft = ""
        edit(center, address: a)
        XCTAssertNil(state.testResult)
        XCTAssertTrue(state.fetchedModels.isEmpty)
        state.testDraft(for: .customOpenAI, settings: center.draftSettings, keys: keys)
        await waitUntilTrue { state.testResult != nil }

        let calls = sent.withLock { $0 }
        XCTAssertEqual(calls.map { $0.host }, ["b.example", "b.example", "a.example"])
        for call in calls {
            XCTAssertEqual(call.key, call.host == "b.example" ? Self.keyB : Self.keyA, call.host)
        }
        // Testing and listing saved nothing.
        XCTAssertEqual(fake.writes.count, writes)
        XCTAssertEqual(fake.value(id), Self.keyA)
        XCTAssertEqual(fake.binding(id), binding(a))
        XCTAssertEqual(settings.providerBaseURLs[id], a.absoluteString)
        XCTAssertEqual(settings.model, "sonnet")
    }

    func testALateTestOrListAnswerForAnEarlierDraftIsDropped() async throws {
        settings.setBaseURL("http://localhost:8000/v1", for: .customOpenAI)
        let tests = OSAllocatedUnfairLock<[CheckedContinuation<ModelConnectionTest, Never>]>(initialState: [])
        let lists = OSAllocatedUnfairLock<[CheckedContinuation<[String], Never>]>(initialState: [])
        let state = UIProviderSetupState(testConnection: { _ in
            await withCheckedContinuation { continuation in tests.withLock { $0.append(continuation) } }
        }, listProviderModels: { _, _ in
            await withCheckedContinuation { continuation in lists.withLock { $0.append(continuation) } }
        })
        let center = makeCenter(state)
        center.inspectProvider(id)
        center.draftSettings.model = "custom-openai/m1"

        // Another model, even back to the first one, drops the test's answer, not the list.
        state.testDraft(for: .customOpenAI, settings: center.draftSettings, keys: keys)
        await waitUntilTrue { tests.withLock { $0.count } == 1 }
        center.draftSettings.model = "custom-openai/m2"
        center.draftSettings.model = "custom-openai/m1"
        XCTAssertFalse(state.testing)
        tests.withLock { $0[0] }.resume(returning: ModelConnectionTest(ok: true, firstTokenMs: 1, totalMs: 1, message: "late"))
        state.refreshDraftModels(for: .customOpenAI, settings: center.draftSettings, keys: keys)
        await waitUntilTrue { lists.withLock { $0.count } == 1 }
        XCTAssertNil(state.testResult)
        XCTAssertFalse(state.testing)

        // Another key drops the list's answer.
        state.keyDraft = "sk-test-other"
        lists.withLock { $0[0] }.resume(returning: ["stale"])
        state.refreshDraftModels(for: .customOpenAI, settings: center.draftSettings, keys: keys)
        await waitUntilTrue { lists.withLock { $0.count } == 2 }
        XCTAssertTrue(state.fetchedModels.isEmpty)

        // The current request still gets its answer.
        lists.withLock { $0[1] }.resume(returning: ["current"])
        await waitUntilTrue { state.fetchedModels == ["current"] }
        state.testDraft(for: .customOpenAI, settings: center.draftSettings, keys: keys)
        await waitUntilTrue { tests.withLock { $0.count } == 2 }
        tests.withLock { $0[1] }.resume(returning: ModelConnectionTest(ok: true, firstTokenMs: 1, totalMs: 1, message: "now"))
        await waitUntilTrue { state.testResult?.message == "now" }
        XCTAssertTrue(fake.writes.isEmpty)
    }

    func testAListThatAnswers404TakesATypedIdButARefusedKeyDoesNot() async throws {
        settings.setBaseURL(a.absoluteString, for: .customOpenAI)
        settings.activateAI(model: "sonnet")
        XCTAssertEqual(keys.save(Self.keyA, for: id, address: a), .done)
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let state = UIProviderSetupState(testConnection: { _ in
            XCTFail("tested")
            return ModelConnectionTest(ok: false, firstTokenMs: nil, totalMs: nil, message: "")
        }, listProviderModels: { _, _ in
            let call = calls.withLock { count -> Int in
                count += 1
                return count
            }
            throw ModelListingError(message: "list failed", reason: call == 1 ? .notFound : .accessDenied)
        })
        let center = makeCenter(state)
        center.inspectProvider(id)
        edit(center, address: a)

        state.refreshDraftModels(for: .customOpenAI, settings: center.draftSettings, keys: keys)
        await waitUntilTrue { state.listFailure != nil }
        XCTAssertEqual(state.listFailure, .notFound)
        XCTAssertTrue(state.offersManualModelID)
        state.customModel = "typed-model"
        XCTAssertTrue(center.saveConfiguration())
        XCTAssertEqual(settings.lastModel(for: .customOpenAI), "typed-model")
        XCTAssertEqual(settings.model, "sonnet")

        state.refreshDraftModels(for: .customOpenAI, settings: center.draftSettings, keys: keys)
        await waitUntilTrue { state.listFailure != nil }
        XCTAssertEqual(state.listFailure, .accessDenied)
        XCTAssertFalse(state.offersManualModelID)

        // A typed id doesn't get around the refusal: neither saved nor used.
        state.customModel = "other-model"
        XCTAssertFalse(center.saveConfiguration())
        XCTAssertEqual(center.saveError, "list failed")
        XCTAssertFalse(center.saveAndActivate())
        XCTAssertEqual(center.saveError, "list failed")
        XCTAssertEqual(settings.lastModel(for: .customOpenAI), "typed-model")
        XCTAssertEqual(settings.model, "sonnet")

        // Nor an id taken with "Use" (the draft's model, the field already empty).
        state.customModel = ""
        center.draftSettings.model = "custom-openai/other-model"
        XCTAssertFalse(center.saveConfiguration())
        XCTAssertEqual(center.saveError, "list failed")
        XCTAssertEqual(settings.lastModel(for: .customOpenAI), "typed-model")
        // The model saved before can still be saved with other settings.
        center.draftSettings.model = "custom-openai/typed-model"
        center.draftSettings.setImageMode(.never, for: .customOpenAI)
        XCTAssertNil(center.draftCommitIssue(activating: false))
        XCTAssertEqual(calls.withLock { $0 }, 2)
    }

    func testATypedKeyOnlyEverGoesToTheAddressItWasTypedFor() async throws {
        settings.setBaseURL(a.absoluteString, for: .customOpenAI)
        settings.activateAI(model: "sonnet")
        let typedForA = "sk-test-KEY-TYPED-FOR-A"
        let sent = OSAllocatedUnfairLock<[(host: String, key: String)]>(initialState: [])
        func makeState() -> UIProviderSetupState {
            UIProviderSetupState(testConnection: { config in
                sent.withLock { $0.append((config.baseURL.host ?? "", config.apiKey)) }
                return ModelConnectionTest(ok: true, firstTokenMs: 1, totalMs: 1, message: "ok")
            }, listProviderModels: { config, _ in
                sent.withLock { $0.append((config.baseURL.host ?? "", config.apiKey)) }
                return ["m"]
            })
        }

        // 1. The draft's address replaced behind the field's back: the key typed for A goes nowhere, is saved nowhere.
        let loose = makeState()
        let draft = AppSettings.makeInMemoryDraft(copying: settings)
        draft.model = "custom-openai/m"
        loose.reset(for: .customOpenAI, settings: draft)
        loose.keyDraft = typedForA
        XCTAssertEqual(loose.keyDraftAddress, binding(a))
        draft.setBaseURL(b.absoluteString, for: .customOpenAI)
        XCTAssertEqual(loose.draftKeyStatus(for: .customOpenAI, settings: draft, keys: keys), .otherAddress(binding(a)))
        XCTAssertThrowsError(try loose.draftRequestKey(for: .customOpenAI, settings: draft, keys: keys))
        loose.testDraft(for: .customOpenAI, settings: draft, keys: keys)
        loose.refreshDraftModels(for: .customOpenAI, settings: draft, keys: keys)
        XCTAssertFalse(loose.testing)
        XCTAssertEqual(loose.listFailure, .other)
        XCTAssertEqual(loose.commitIssue(for: .customOpenAI, settings: draft, savedAddress: a, savedModel: "m",
                                         keys: keys, activating: false, isInUse: { _ in false }),
                       .typedKeyForAnotherAddress(typedFor: binding(a), target: binding(b)))
        XCTAssertEqual(loose.commitKeyDecision(for: .customOpenAI, settings: draft, keys: keys), .changedMeanwhile)
        XCTAssertTrue(fake.writes.isEmpty)

        // 2. In Settings, moving the field to B forgets the key typed for A at once.
        let center = makeCenter(makeState())
        let state = center.providerState
        center.inspectProvider(id)
        edit(center, address: a, key: typedForA)
        edit(center, address: b)
        XCTAssertEqual(state.keyDraft, "")
        XCTAssertNil(state.keyDraftAddress)

        // 3. Typed while the address was invalid: forgotten once one is entered; typed again for B, it goes to B.
        state.baseURLDraft = "http://"
        state.keyDraft = typedForA
        XCTAssertNil(state.keyDraftAddress)
        XCTAssertNotNil(center.draftCommitIssue)
        edit(center, address: b)
        XCTAssertEqual(state.keyDraft, "")
        state.keyDraft = Self.keyB
        XCTAssertEqual(state.keyDraftAddress, binding(b))
        state.testDraft(for: .customOpenAI, settings: center.draftSettings, keys: keys)
        await waitUntilTrue { state.testResult != nil }
        XCTAssertTrue(center.saveConfiguration())
        XCTAssertEqual(fake.value(id), Self.keyB)
        XCTAssertEqual(fake.binding(id), binding(b))

        let calls = sent.withLock { $0 }
        XCTAssertEqual(calls.map { $0.host }, ["b.example"])
        XCTAssertEqual(calls.map { $0.key }, [Self.keyB])
        XCTAssertFalse(calls.contains { $0.key == typedForA })
    }

    func testARunningTaskOrAKeyChangedMeanwhileStopsTheSaveBeforeAnyWrite() throws {
        settings.setBaseURL(a.absoluteString, for: .customOpenAI)
        XCTAssertEqual(keys.save(Self.keyA, for: id, address: a), .done)
        settings.activateAI(model: "custom-openai/m")
        var busy = false
        settings.isConnectionInUse = { [id] in busy && $0 == id }
        keys.isInUse = { [id] in busy && $0 == id }
        let center = makeCenter()
        center.inspectProvider(id)
        center.providerState.keyDraft = Self.keyB
        XCTAssertTrue(center.canCommitInspectedProvider)

        // A task starts after the button was enabled: checked again, nothing written.
        busy = true
        let writes = fake.writes.count
        XCTAssertFalse(center.saveAndActivate())
        XCTAssertEqual(center.saveError, L10n.tr("provider.key.in_use"))
        XCTAssertFalse(center.saveConfiguration())
        XCTAssertEqual(fake.writes.count, writes)
        XCTAssertEqual(fake.value(id), Self.keyA)
        busy = false

        // The consent was for the key saved for A; another window replaced it meanwhile: refused.
        center.providerState.keyDraft = ""
        edit(center, address: b)
        XCTAssertTrue(center.providerState.stageAddressConsent(saved: binding(a), for: b))
        XCTAssertEqual(keys.save(Self.keyB, for: id, address: c), .done)
        XCTAssertNil(center.providerState.stagedKeyDecision, "the consent was about the replaced key")
        XCTAssertFalse(center.saveConfiguration())
        XCTAssertEqual(center.saveError,
                       ProviderDraftIssue.keyNeedsDecision(saved: binding(c), target: binding(b)).message)
        XCTAssertEqual(fake.binding(id), binding(c))
        XCTAssertEqual(settings.providerBaseURLs[id], a.absoluteString)
        XCTAssertEqual(settings.model, "custom-openai/m")
    }

    func testADecisionAboutK1NeverMovesSendsOrRemovesAK2SavedLaterForTheSameAddress() async throws {
        let k1 = Self.keyA
        let k2 = "sk-test-KEY-K2-SAME-ADDRESS"
        settings.setBaseURL(a.absoluteString, for: .customOpenAI)
        XCTAssertEqual(keys.save(k1, for: id, address: a), .done)
        settings.activateAI(model: "custom-openai/m")
        let sent = OSAllocatedUnfairLock<[(host: String, key: String)]>(initialState: [])
        let state = UIProviderSetupState(testConnection: { config in
            sent.withLock { $0.append((config.baseURL.host ?? "", config.apiKey)) }
            return ModelConnectionTest(ok: true, firstTokenMs: 1, totalMs: 1, message: "ok")
        }, listProviderModels: { config, _ in
            sent.withLock { $0.append((config.baseURL.host ?? "", config.apiKey)) }
            return ["m"]
        })
        let center = makeCenter(state)
        center.inspectProvider(id)

        // 1. Consent K1: A → B; another window saves K2 for A: the consent is taken back, K2 stays on A.
        edit(center, address: b)
        XCTAssertTrue(state.stageAddressConsent(saved: binding(a), for: b))
        XCTAssertEqual(keys.save(k2, for: id, address: a), .done)
        XCTAssertNil(state.stagedKeyDecision)
        state.testDraft(for: .customOpenAI, settings: center.draftSettings, keys: keys)
        state.refreshDraftModels(for: .customOpenAI, settings: center.draftSettings, keys: keys)
        XCTAssertFalse(center.saveConfiguration())
        XCTAssertEqual(fake.value(id), k2)
        XCTAssertEqual(fake.binding(id), binding(a))

        // 2. The same after Try again found K2, before any observer heard of it: nothing is read, sent or moved.
        XCTAssertTrue(state.stageAddressConsent(saved: binding(a), for: b))
        fake.items[id]?[kSecValueData as String] = Data(k1.utf8)
        keys.retry(id)
        XCTAssertNotNil(state.stagedKeyDecision, "no notification yet")
        XCTAssertEqual(state.draftKeyStatus(for: .customOpenAI, settings: center.draftSettings, keys: keys),
                       .otherAddress(binding(a)))
        XCTAssertThrowsError(try state.draftRequestKey(for: .customOpenAI, settings: center.draftSettings, keys: keys))
        state.testDraft(for: .customOpenAI, settings: center.draftSettings, keys: keys)
        XCTAssertEqual(center.draftCommitIssue(activating: false), .keyChangeFailed(.changedMeanwhile))
        XCTAssertFalse(center.saveConfiguration())
        XCTAssertEqual(state.commitKeyDecision(for: .customOpenAI, settings: center.draftSettings, keys: keys),
                       .changedMeanwhile)
        XCTAssertEqual(fake.binding(id), binding(a))

        // 3. A removal confirmed before Try again found another key removes nothing.
        state.clearStagedKeyDecision()
        edit(center, address: a)
        state.stageKeyRemoval()
        fake.items[id]?[kSecValueData as String] = Data(k2.utf8)
        keys.retry(id)
        XCTAssertFalse(center.saveAndActivate())
        XCTAssertEqual(center.saveError, L10n.tr("provider.key.changed_meanwhile"))
        XCTAssertEqual(fake.value(id), k2)
        XCTAssertEqual(settings.model, "custom-openai/m")

        let calls = sent.withLock { $0 }
        XCTAssertTrue(calls.isEmpty, "\(calls.map { $0.host })")
    }

    func testAKeychainRefusalTakenBackByTryAgainDoesntHoldTheModelBackLikeA401() async throws {
        settings.setBaseURL(a.absoluteString, for: .customOpenAI)
        XCTAssertEqual(keys.save(Self.keyA, for: id, address: a), .done)
        settings.activateAI(model: "sonnet")
        keys = makeStore() // nothing cached: the next read asks the keychain
        let center = makeCenter()
        let state = center.providerState
        center.inspectProvider(id)
        edit(center, address: a)

        fake.deniesValues = true
        state.refreshDraftModels(for: .customOpenAI, settings: center.draftSettings, keys: keys)
        XCTAssertEqual(state.listFailure, .other)
        XCTAssertFalse(state.offersManualModelID)

        fake.deniesValues = false
        XCTAssertEqual(keys.retry(id), .present)
        XCTAssertNil(center.draftCommitIssue(activating: true))
        XCTAssertTrue(center.saveAndActivate())
        XCTAssertEqual(settings.model, "custom-openai/m")
    }

    func testARefusalHoldsThroughARetryThatRunsIsCancelledFailsOrAnswersLateUntilAListGoesThrough() async throws {
        settings.activateAI(model: "sonnet")
        let lists = OSAllocatedUnfairLock<[CheckedContinuation<[String], any Error>]>(initialState: [])
        let state = UIProviderSetupState(testConnection: { _ in
            XCTFail("tested")
            return ModelConnectionTest(ok: false, firstTokenMs: nil, totalMs: nil, message: "")
        }, listProviderModels: { _, _ in
            try await withCheckedThrowingContinuation { continuation in lists.withLock { $0.append(continuation) } }
        })
        let center = makeCenter(state)
        center.inspectProvider(id)
        edit(center, address: a, key: Self.keyA)
        func list(_ count: Int) async {
            state.refreshDraftModels(for: .customOpenAI, settings: center.draftSettings, keys: keys)
            await waitUntilTrue { lists.withLock { $0.count } == count }
        }
        func assertStillRefused(file: StaticString = #filePath, line: UInt = #line) {
            XCTAssertEqual(state.listFailure, .accessDenied, file: file, line: line)
            XCTAssertEqual(state.listError, "denied", file: file, line: line)
            XCTAssertFalse(state.offersManualModelID, file: file, line: line)
            XCTAssertEqual(center.draftCommitIssue(activating: true), .accessDenied("denied"), file: file, line: line)
        }

        await list(1)
        lists.withLock { $0[0] }.resume(returning: ["m", "m2"])
        await waitUntilTrue { state.fetchedModels == ["m", "m2"] }
        await list(2)
        lists.withLock { $0[1] }.resume(throwing: ModelListingError(message: "denied", reason: .accessDenied))
        await waitUntilTrue { state.listFailure == .accessDenied }
        state.customModel = "typed-model"

        // Retrying: the refusal stays shown and in force while the request runs…
        await list(3)
        XCTAssertTrue(state.refreshing)
        assertStillRefused()
        // …and once it is cancelled: no typed id, no Use model, nothing written, the draft and the list kept.
        state.cancelModelRefresh()
        XCTAssertFalse(state.refreshing)
        assertStillRefused()
        XCTAssertFalse(center.saveConfiguration())
        XCTAssertEqual(center.saveError, "denied")
        XCTAssertFalse(center.saveAndActivate())
        XCTAssertEqual(center.saveError, "denied")
        XCTAssertEqual(state.baseURLDraft, a.absoluteString)
        XCTAssertEqual(state.keyDraft, Self.keyA)
        XCTAssertEqual(state.customModel, "typed-model")
        XCTAssertEqual(center.draftSettings.model, "custom-openai/m")
        XCTAssertEqual(state.fetchedModels, ["m", "m2"])
        XCTAssertTrue(fake.writes.isEmpty)
        XCTAssertEqual(settings.model, "sonnet")

        // The cancelled request's late list is dropped; a 404, a timeout or a key stopped here prove nothing either.
        lists.withLock { $0[2] }.resume(returning: ["late"])
        await list(4)
        XCTAssertEqual(state.fetchedModels, ["m", "m2"])
        assertStillRefused()
        lists.withLock { $0[3] }.resume(throwing: ModelListingError(message: "not found", reason: .notFound))
        await waitUntilTrue { !state.refreshing }
        assertStillRefused()
        await list(5)
        lists.withLock { $0[4] }.resume(throwing: ModelListingError(message: "timed out", reason: .other))
        await waitUntilTrue { !state.refreshing }
        assertStillRefused()
        state.showListError("stopped here")
        assertStillRefused()

        // A list that goes through ends the refusal: the same draft saves the typed id and the key.
        await list(6)
        lists.withLock { $0[5] }.resume(returning: ["m", "typed-model"])
        await waitUntilTrue { !state.refreshing }
        XCTAssertNil(state.listFailure)
        XCTAssertNil(state.listError)
        XCTAssertTrue(center.saveConfiguration())
        XCTAssertEqual(try key(for: a), Self.keyA)
        XCTAssertEqual(settings.lastModel(for: .customOpenAI), "typed-model")
        XCTAssertEqual(settings.model, "sonnet")
    }

    func testOnlyATestStartedAfterTheRefusalLetsTheModelBeUsed() async throws {
        settings.setBaseURL(a.absoluteString, for: .customOpenAI)
        settings.activateAI(model: "sonnet")
        XCTAssertEqual(keys.save(Self.keyA, for: id, address: a), .done)
        let tests = OSAllocatedUnfairLock<[CheckedContinuation<ModelConnectionTest, Never>]>(initialState: [])
        let lists = OSAllocatedUnfairLock<[CheckedContinuation<[String], any Error>]>(initialState: [])
        let state = UIProviderSetupState(testConnection: { _ in
            await withCheckedContinuation { continuation in tests.withLock { $0.append(continuation) } }
        }, listProviderModels: { _, _ in
            try await withCheckedThrowingContinuation { continuation in lists.withLock { $0.append(continuation) } }
        })
        let center = makeCenter(state)
        center.inspectProvider(id)
        edit(center, address: a)
        func ok(_ message: String) -> ModelConnectionTest {
            ModelConnectionTest(ok: true, firstTokenMs: 1, totalMs: 1, message: message)
        }
        func runTest(_ count: Int) async {
            state.testDraft(for: .customOpenAI, settings: center.draftSettings, keys: keys)
            await waitUntilTrue { tests.withLock { $0.count } == count }
        }
        func list(_ count: Int) async {
            state.refreshDraftModels(for: .customOpenAI, settings: center.draftSettings, keys: keys)
            await waitUntilTrue { lists.withLock { $0.count } == count }
        }
        let denied = ModelListingError(message: "denied", reason: .accessDenied)

        // A test that went through before the refusal doesn't cover it.
        await runTest(1)
        tests.withLock { $0[0] }.resume(returning: ok("before"))
        await waitUntilTrue { state.testResult?.message == "before" }
        await list(1)
        lists.withLock { $0[0] }.resume(throwing: denied)
        await waitUntilTrue { state.listFailure == .accessDenied }
        XCTAssertNil(state.testResult)
        XCTAssertEqual(center.draftCommitIssue(activating: true), .accessDenied("denied"))

        // Nor does one that was still running when the server refused again: its late answer is dropped.
        await runTest(2)
        await list(2)
        lists.withLock { $0[1] }.resume(throwing: denied)
        await waitUntilTrue { !state.refreshing }
        XCTAssertFalse(state.testing)
        tests.withLock { $0[1] }.resume(returning: ok("stale"))
        await list(3)
        XCTAssertNil(state.testResult)
        state.cancelModelRefresh()
        lists.withLock { $0[2] }.resume(returning: ["late"])
        XCTAssertEqual(center.draftCommitIssue(activating: true), .accessDenied("denied"))
        XCTAssertFalse(center.saveAndActivate())

        // Cancelling a test keeps the draft and the refusal.
        await runTest(3)
        state.clearTestResult()
        tests.withLock { $0[2] }.resume(returning: ok("cancelled"))
        await runTest(4)
        XCTAssertNil(state.testResult)
        XCTAssertEqual(state.baseURLDraft, a.absoluteString)
        XCTAssertEqual(center.draftSettings.model, "custom-openai/m")
        XCTAssertEqual(state.listFailure, .accessDenied)
        XCTAssertEqual(settings.model, "sonnet")

        // A test of this model started after the refusal that goes through lets it be used.
        tests.withLock { $0[3] }.resume(returning: ok("after"))
        await waitUntilTrue { state.testResult?.message == "after" }
        XCTAssertNil(center.draftCommitIssue(activating: true))
        XCTAssertTrue(center.saveAndActivate())
        XCTAssertEqual(settings.model, "custom-openai/m")
        XCTAssertEqual(try key(for: a), Self.keyA)
    }

    func testARefusedKeyCanStillBeReplacedOrRemoved() async throws {
        settings.setBaseURL(a.absoluteString, for: .customOpenAI)
        settings.activateAI(model: "sonnet")
        XCTAssertEqual(keys.save(Self.keyA, for: id, address: a), .done)
        let state = UIProviderSetupState(testConnection: { _ in
            XCTFail("tested")
            return ModelConnectionTest(ok: false, firstTokenMs: nil, totalMs: nil, message: "")
        }, listProviderModels: { _, _ in
            throw ModelListingError(message: "denied", reason: .accessDenied)
        })
        let center = makeCenter(state)
        center.inspectProvider(id)
        edit(center, address: a)

        state.refreshDraftModels(for: .customOpenAI, settings: center.draftSettings, keys: keys)
        await waitUntilTrue { state.listFailure == .accessDenied }
        // Another key is another connection: the refusal was about the old one.
        state.keyDraft = Self.keyB
        XCTAssertNil(state.listFailure)
        XCTAssertNil(center.draftCommitIssue(activating: false))
        state.keyDraft = ""

        state.refreshDraftModels(for: .customOpenAI, settings: center.draftSettings, keys: keys)
        await waitUntilTrue { state.listFailure == .accessDenied }
        state.stageKeyRemoval()
        XCTAssertNil(state.listFailure)
        XCTAssertTrue(center.saveConfiguration())
        XCTAssertEqual(keys.status(for: id, address: a), .absent)
        XCTAssertEqual(settings.model, "sonnet")
    }

    func testRemovingTheActiveKeyWaitsForSaveAndKeepsTheSelection() {
        settings.setBaseURL(a.absoluteString, for: .customOpenAI)
        XCTAssertEqual(keys.save(Self.keyA, for: id, address: a), .done)
        settings.activateAI(model: "custom-openai/m")
        let center = makeCenter()
        center.inspectProvider(id)
        XCTAssertTrue(center.isInspectingActiveProvider)

        center.providerState.stageKeyRemoval()
        XCTAssertEqual(fake.value(id), Self.keyA, "confirming the dialog removes nothing yet")
        XCTAssertTrue(center.hasUnsavedChanges)
        XCTAssertFalse(center.canActivateInspectedProvider)
        XCTAssertTrue(center.canCommitInspectedProvider)

        // Discarding the draft takes the removal back.
        center.cleanupOnWindowClose()
        XCTAssertNil(center.providerState.stagedKeyDecision)
        XCTAssertEqual(fake.value(id), Self.keyA)

        center.inspectProvider(id)
        center.providerState.stageKeyRemoval()
        XCTAssertTrue(center.saveAndActivate())
        XCTAssertNil(fake.value(id))
        XCTAssertTrue(settings.isAIActivated)
        XCTAssertEqual(settings.model, "custom-openai/m")
        XCTAssertEqual(settings.apiKeyRepair(keys: keys), .enterKey)
    }

    func testOnboardingTakesTheTypedKeyOnlyWithUseModelAndDropsItOnClose() throws {
        let openAI = ModelPreset.openai
        let draft = AppSettings.makeInMemoryDraft(copying: settings)
        let state = makeQuietState()
        let flow = OnboardingFlowState(settings: settings, draftSettings: draft, keys: keys,
                                       permissions: UIPermissionMonitor(permissions: DraftTestPermissions()),
                                       claude: UIClaudeStatusModel { ClaudeStatus() }, providerState: state,
                                       codexStatusProvider: { nil })
        flow.selectProvider(openAI.id)
        XCTAssertFalse(flow.aiReady)

        // Typed, ready, not written; the window closing drops it.
        state.keyDraft = Self.keyA
        XCTAssertTrue(flow.aiReady)
        XCTAssertTrue(fake.writes.isEmpty)
        state.cancelPendingOperations()
        XCTAssertFalse(flow.aiReady)
        XCTAssertEqual(keys.status(for: openAI.id, address: openAI.baseURL), .absent)

        // A refused write activates nothing and keeps the draft.
        state.keyDraft = Self.keyA
        fake.failsWrites = true
        XCTAssertFalse(flow.commitDraftAndActivateAI())
        XCTAssertEqual(flow.saveError, L10n.tr("provider.ui.keychain_save_failed"))
        XCTAssertFalse(settings.isAIActivated)
        XCTAssertEqual(state.keyDraft, Self.keyA)

        fake.failsWrites = false
        XCTAssertTrue(flow.commitDraftAndActivateAI())
        XCTAssertEqual(state.keyDraft, "")
        let restarted = restart()
        XCTAssertTrue(restarted.settings.isAIActivated)
        XCTAssertEqual(restarted.settings.providerID, openAI.id)
        XCTAssertEqual(try restarted.settings.requestAPIConfig(keys: restarted.keys)?.apiKey, Self.keyA)
    }
}
