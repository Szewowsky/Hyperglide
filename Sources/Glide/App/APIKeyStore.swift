import Combine
import Foundation
import GlideCore
import Security

/// What is known about a provider's key for one address, without the key itself. Safe to show and to log.
enum APIKeyStatus: Equatable {
    case absent
    /// Saved, and allowed for the address asked about.
    case present
    /// From `GLIDE_<PRESET>_API_KEY` (debug builds only).
    case environment
    /// The Keychain refused (access denied, locked…). Says nothing about whether there is a key.
    case unreadable
    /// Saved for another address, or for one that isn't known (nil). It isn't sent until the user enters a
    /// new key, removes it or allows the new address.
    case otherAddress(KeyBinding?)

    /// A key is there but must not be used, so nothing may be sent: not even without it, to a server that
    /// takes requests without a key.
    var blocksRequests: Bool {
        switch self {
        case .unreadable, .otherAddress: return true
        case .absent, .present, .environment: return false
        }
    }
}

/// Why a request can't have its key.
enum APIKeyAccessError: Error, LocalizedError, Equatable {
    case unreadable(provider: String)
    case otherAddress(provider: String)

    init?(_ status: APIKeyStatus, provider: String) {
        switch status {
        case .unreadable: self = .unreadable(provider: provider)
        case .otherAddress: self = .otherAddress(provider: provider)
        case .absent, .present, .environment: return nil
        }
    }

    var errorDescription: String? {
        switch self {
        case let .unreadable(provider): return L10n.format("provider.key.error.unreadable", provider)
        case let .otherAddress(provider): return L10n.format("provider.key.error.other_address", provider)
        }
    }
}

/// The outcome of saving, removing or re-addressing a key.
enum APIKeyChange: Equatable {
    case done
    /// A running task uses this connection.
    case inUse
    /// There is no valid address to save the key for.
    case noAddress
    /// The saved key isn't the one the user was asked about any more.
    case changedMeanwhile
    case keychainRefused
}

/// API keys for the API model providers (one per `ModelPreset` id: "minimax", "openrouter", …), kept in the macOS Keychain and
/// cached in memory after the first read so turns never wait on the Keychain. Values are never logged.
///
/// Every key belongs to one address (`KeyBinding`): every read names the address the key is for, and a key
/// saved for another one is never handed out, from the cache or the Keychain.
@MainActor
final class APIKeyStore: ObservableObject {
    static let shared = APIKeyStore(legacyDefaults: TrackedSettingsDefaults.live, address: { AppSettings.shared.keyAddress(for: $0) })

    /// Bumped on every change, and when the Keychain starts or stops refusing, so views and the app can react.
    @Published private(set) var revision = 0

    /// What was read successfully: a key with its address, or that there is none. A failed read is never cached.
    private var cache: [String: KeychainStore.ReadResult] = [:]
    /// Whether the Keychain has an item and for which address, for keys that haven't been read yet. Never a failure.
    private var presence: [String: KeychainStore.Presence] = [:]
    /// When reading a provider's key last failed (access denied, keychain locked…). Retried after
    /// `readRetryInterval`, so a denied prompt isn't shown again on every request of one turn.
    private var readFailures: [String: ContinuousClock.Instant] = [:]
    private var lookUpFailures: [String: ContinuousClock.Instant] = [:]
    private let readRetryInterval: Duration = .seconds(5)
    private var credentialRevisions: [String: UInt64] = [:]

    private let storage: APIKeyStorage
    private let legacyDefaults: UserDefaults?
    private let environment: () -> [String: String]
    private let allowsEnvironment: Bool
    /// The address each provider had when the app started: the only one a key from the environment is for.
    private var startupBindings: [String: KeyBinding] = [:]
    /// The address requests to a provider go to now (nil: none entered yet), for callers that don't name one.
    private let address: @MainActor (String) -> URL?

    /// Whether a running task uses the provider's connection: its key can't change until the task ends.
    var isInUse: @MainActor (String) -> Bool = { _ in false }

    /// False only in debug modes that must never touch the Keychain (`--panel-snapshot`): keys then come
    /// from the environment override alone.
    var usesKeychain = true

    /// Whether `GLIDE_<PRESET>_API_KEY` replaces the Keychain key. Only in debug builds (`swift run`,
    /// where the debug modes live and every rebuild would otherwise ask for Keychain access again): a
    /// release build ignores the variable, so a value set with `launchctl setenv` or inherited from a
    /// shell can never quietly send real tasks to someone else's account.
    #if DEBUG
    nonisolated static let allowsEnvironmentOverride = true
    #else
    nonisolated static let allowsEnvironmentOverride = false
    #endif

    init(storage: APIKeyStorage = KeychainStore(), legacyDefaults: UserDefaults? = nil,
         allowsEnvironment: Bool = APIKeyStore.allowsEnvironmentOverride,
         environment: @escaping () -> [String: String] = { ProcessInfo.processInfo.environment },
         address: @escaping @MainActor (String) -> URL? = { _ in nil }) {
        self.storage = storage
        self.legacyDefaults = legacyDefaults
        self.allowsEnvironment = allowsEnvironment
        self.environment = environment
        self.address = address
    }

    // MARK: Environment

    /// The environment variable that overrides a provider's key: GLIDE_<PRESET ID>_API_KEY with the id
    /// uppercased and "-" turned into "_", e.g. GLIDE_OPENROUTER_API_KEY, GLIDE_CUSTOM_OPENAI_API_KEY.
    nonisolated static func environmentVariable(for presetID: String) -> String {
        "GLIDE_\(presetID.uppercased().replacingOccurrences(of: "-", with: "_"))_API_KEY"
    }

    /// The value of the environment override; always nil in a release build. The debug modes use it alone when
    /// `--base-url` sends the key to a server the user named. Never written anywhere.
    func environmentKey(for presetID: String) -> String? {
        guard allowsEnvironment else { return nil }
        let value = environment()[Self.environmentVariable(for: presetID)]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return value.isEmpty ? nil : value
    }

    /// The environment override for a request to `address`: only where requests went when the app started. An
    /// address entered since then, saved or not, gets no key from the environment; a saved key still counts there.
    private func environmentKey(for presetID: String, address: URL?) -> String? {
        guard let key = environmentKey(for: presetID), let address,
              let allowed = startupBindings[presetID]
                ?? ModelPreset.preset(id: presetID).flatMap({ KeyBinding(provider: presetID, url: $0.baseURL) }),
              KeyBinding(provider: presetID, url: address) == allowed else { return nil }
        return key
    }

    /// Call it at launch, before anything can be edited. Providers left out have their preset's own address.
    func recordStartupAddresses(_ addresses: [String: URL]) {
        guard allowsEnvironment, startupBindings.isEmpty else { return }
        for (presetID, url) in addresses { startupBindings[presetID] = KeyBinding(provider: presetID, url: url) }
    }

    // MARK: Reading

    /// The key for a request to `address`, "" when there is none. Throws when there is one that can't be
    /// used: the request must not go out at all.
    func requestKey(for presetID: String, address: URL, provider: String) throws -> String {
        if let env = environmentKey(for: presetID, address: address) { return env }
        guard usesKeychain else { return "" }
        switch read(presetID) {
        case .failed:
            throw APIKeyAccessError.unreadable(provider: provider)
        case .notFound:
            return ""
        case let .found(value, stored):
            guard allows(stored, presetID: presetID, address: address) else {
                throw APIKeyAccessError.otherAddress(provider: provider)
            }
            return value
        }
    }

    /// The key for a test or a model list from a draft in which the user allowed the key saved for `saved` (nil:
    /// an unknown address) at `address`, before anything is written. Only that pair: a key saved for any other
    /// address by now throws, as does one the Keychain refuses. "" when there is no key any more.
    func requestKey(for presetID: String, address: URL, consentedFrom saved: KeyBinding?, provider: String) throws -> String {
        if let env = environmentKey(for: presetID, address: address) { return env }
        guard usesKeychain else { return "" }
        switch read(presetID) {
        case .failed:
            throw APIKeyAccessError.unreadable(provider: provider)
        case .notFound:
            return ""
        case let .found(value, stored):
            if allows(stored, presetID: presetID, address: address) { return value }
            guard KeyBinding(provider: presetID, url: address) != nil, binding(stored, presetID: presetID) == saved else {
                throw APIKeyAccessError.otherAddress(provider: provider)
            }
            return value
        }
    }

    /// The state of the key for `address`. Doesn't read the value from the Keychain (no access prompt): menus
    /// and setup checks call this for every provider; the value is read when a request needs it.
    func status(for presetID: String, address: URL?) -> APIKeyStatus {
        if environmentKey(for: presetID, address: address) != nil { return .environment }
        guard usesKeychain else { return .absent }
        if readFailures[presetID] != nil { return .unreadable }
        switch lookUp(presetID) {
        case .failed: return .unreadable
        case .absent: return .absent
        case let .present(stored):
            if let address, allows(stored, presetID: presetID, address: address) { return .present }
            return .otherAddress(binding(stored, presetID: presetID))
        }
    }

    func status(for presetID: String) -> APIKeyStatus { status(for: presetID, address: address(presetID)) }

    /// Whether a key is available for `address`, as far as can be told without reading it.
    func hasKey(for presetID: String, address: URL?) -> Bool {
        if environmentKey(for: presetID, address: address) != nil { return true }
        guard usesKeychain, let address, case let .present(stored) = lookUp(presetID) else { return false }
        return allows(stored, presetID: presetID, address: address)
    }

    func hasKey(for presetID: String) -> Bool { hasKey(for: presetID, address: address(presetID)) }

    /// Asks the Keychain again at once, whatever failed a moment ago: the user pressed Try again. Anything but the same
    /// key for the same address, a refusal included, is another connection than conversations were held with.
    @discardableResult
    func retry(_ presetID: String) -> APIKeyStatus {
        guard usesKeychain else { return status(for: presetID) }
        let before = cache[presetID]
        forget(presetID)
        let after = read(presetID)
        if let before, before != after { credentialRevisions[presetID, default: 0] += 1 }
        return status(for: presetID)
    }

    /// Goes up whenever the provider's key changes. Says nothing about the key.
    func credentialRevision(for presetID: String) -> UInt64 { credentialRevisions[presetID] ?? 0 }

    private func read(_ presetID: String) -> KeychainStore.ReadResult {
        if let cached = cache[presetID] { return cached }
        if let failed = readFailures[presetID], failed.duration(to: .now) < readRetryInterval {
            return .failed(errSecInteractionNotAllowed)
        }
        var result = storage.readValue(account: presetID)
        if case .failed = result {
            // Not cached: the key is still in the Keychain, and a later request asks again.
            noteFailure(.now, in: \.readFailures, for: presetID)
            return result
        }
        // A key from 0.5.1 gets the address it was used with then; the key itself isn't rewritten.
        if case .found(let value, .none) = result, let legacy = legacyBinding(for: presetID),
           storage.bind(legacy, account: presetID) {
            result = .found(value, .bound(legacy))
            forgetLegacyBinding(for: presetID)
        }
        cache[presetID] = result
        noteFailure(nil, in: \.readFailures, for: presetID)
        return result
    }

    private func lookUp(_ presetID: String) -> KeychainStore.Presence {
        switch cache[presetID] {
        case let .found(_, stored)?: return .present(stored)
        case .notFound?: return .absent
        case .failed?, nil: break
        }
        if let known = presence[presetID] { return known }
        if let failed = lookUpFailures[presetID], failed.duration(to: .now) < readRetryInterval {
            return .failed(errSecInteractionNotAllowed)
        }
        let found = storage.lookUp(account: presetID)
        if case .failed = found {
            noteFailure(.now, in: \.lookUpFailures, for: presetID)
        } else {
            presence[presetID] = found
            noteFailure(nil, in: \.lookUpFailures, for: presetID)
        }
        return found
    }

    /// Remembers (or clears) a failure. Observers hear about it only when the state changes, and later:
    /// a view may be asking while it draws itself.
    private func noteFailure(_ instant: ContinuousClock.Instant?,
                             in failures: ReferenceWritableKeyPath<APIKeyStore, [String: ContinuousClock.Instant]>,
                             for presetID: String) {
        let changed = (self[keyPath: failures][presetID] != nil) != (instant != nil)
        self[keyPath: failures][presetID] = instant
        guard changed else { return }
        Task { [weak self] in self?.revision += 1 }
    }

    private func forget(_ presetID: String) {
        cache.removeValue(forKey: presetID)
        presence.removeValue(forKey: presetID)
        noteFailure(nil, in: \.readFailures, for: presetID)
        noteFailure(nil, in: \.lookUpFailures, for: presetID)
    }

    private func allows(_ stored: KeychainStore.StoredBinding, presetID: String, address: URL) -> Bool {
        guard let owner = binding(stored, presetID: presetID) else { return false }
        return owner == KeyBinding(provider: presetID, url: address)
    }

    private func binding(_ stored: KeychainStore.StoredBinding, presetID: String) -> KeyBinding? {
        switch stored {
        case let .bound(binding): return binding
        case .none: return legacyBinding(for: presetID)
        case .invalid: return nil
        }
    }

    // MARK: Changing

    /// Saves the key for `address`, both in one Keychain item and one call.
    func save(_ value: String, for presetID: String, address: URL?) -> APIKeyChange {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let address, let binding = KeyBinding(provider: presetID, url: address) else { return .noAddress }
        let outcome = change(presetID) { storage.save(trimmed, binding: binding, account: presetID) }
        if outcome == .done { cache[presetID] = .found(trimmed, .bound(binding)) }
        return outcome
    }

    /// Removes the key together with its address.
    func remove(_ presetID: String) -> APIKeyChange {
        change(presetID) { storage.delete(account: presetID) }
    }

    /// The user agreed that the key saved for `saved` (nil: an unknown address) is sent to `address` from now
    /// on. Covers exactly that pair: anything else in the Keychain by now refuses. The key isn't rewritten.
    func allow(_ address: URL, for presetID: String, insteadOf saved: KeyBinding?) -> APIKeyChange {
        guard let binding = KeyBinding(provider: presetID, url: address) else { return .noAddress }
        guard usesKeychain else { return .keychainRefused }
        switch storage.lookUp(account: presetID) {
        case let .present(stored):
            guard self.binding(stored, presetID: presetID) == saved else {
                noteReplaced(presetID)
                return .changedMeanwhile
            }
        case .absent:
            noteReplaced(presetID)
            return .changedMeanwhile
        case .failed:
            return .keychainRefused
        }
        return change(presetID) { storage.bind(binding, account: presetID) }
    }

    /// The Keychain holds something else than Hyperglide knew of.
    private func noteReplaced(_ presetID: String) {
        forget(presetID)
        credentialRevisions[presetID, default: 0] += 1
        revision += 1
    }

    private func change(_ presetID: String, _ write: () -> Bool) -> APIKeyChange {
        guard usesKeychain else { return .keychainRefused }
        guard !isInUse(presetID) else { return .inUse }
        let ok = write()
        // Whatever happened, the Keychain knows: the next use reads the pair it holds.
        forget(presetID)
        if ok {
            forgetLegacyBinding(for: presetID)
            credentialRevisions[presetID, default: 0] += 1
        }
        revision += 1
        return ok ? .done : .keychainRefused
    }

    // MARK: Keys from 0.5.1

    nonisolated static let legacyBindingsKey = "apiKeyLegacyAddresses"

    /// Writes down, once, the address each provider had when keys didn't carry one yet. Call it at launch,
    /// after `LegacyDataMigration` and before anything can be edited. Later launches keep the first answer, so
    /// an address entered since then never becomes the address of an old key.
    func recordLegacyAddresses(_ addresses: [String: URL]) {
        guard let legacyDefaults, legacyDefaults.object(forKey: Self.legacyBindingsKey) == nil else { return }
        var encoded: [String: Data] = [:]
        for (presetID, url) in addresses {
            encoded[presetID] = KeyBinding(provider: presetID, url: url)?.encoded
        }
        legacyDefaults.set(encoded, forKey: Self.legacyBindingsKey)
    }

    private func legacyBinding(for presetID: String) -> KeyBinding? {
        guard let data = legacyDefaults?.dictionary(forKey: Self.legacyBindingsKey)?[presetID] as? Data,
              let binding = KeyBinding(encoded: data), binding.provider == presetID else { return nil }
        return binding
    }

    private func forgetLegacyBinding(for presetID: String) {
        guard var saved = legacyDefaults?.dictionary(forKey: Self.legacyBindingsKey), saved[presetID] != nil else { return }
        saved.removeValue(forKey: presetID)
        legacyDefaults?.set(saved, forKey: Self.legacyBindingsKey)
    }
}
