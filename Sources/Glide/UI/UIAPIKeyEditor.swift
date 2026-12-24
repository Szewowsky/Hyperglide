import AppKit
import Combine
import SwiftUI
import GlideCore

/// A decision about the saved key that the user confirmed in a draft. Nothing is written until the draft is
/// saved (`UIProviderSetupState.commitKeyDecision`), and discarding the draft drops it.
enum StagedKeyDecision: Equatable {
    /// Remove the key together with its address.
    case remove
    /// Send the key saved for `saved` (nil: an address that isn't known) to `target` from now on. Covers exactly
    /// that pair: another address in the draft, or another key in the Keychain by then, cancels it.
    case allowAddress(saved: KeyBinding?, target: KeyBinding)
}

/// Why a draft can't be saved or used yet. Holds no key.
enum ProviderDraftIssue: Equatable {
    /// A running task uses the connection.
    case inUse
    case invalidAddress
    /// A key was typed, but there is no address yet to save it for.
    case noAddress
    /// The address changes while a key is saved for another one: enter a new key, remove it or allow the new address.
    case keyNeedsDecision(saved: KeyBinding?, target: KeyBinding)
    /// The typed key was typed for another address (nil: while there was no valid one) than the draft's now.
    case typedKeyForAnotherAddress(typedFor: KeyBinding?, target: KeyBinding)
    /// The model list answered 401/403 for this connection: the server's own message.
    case accessDenied(String)
    /// What `setupProblem` says still keeps the draft from being used.
    case notReady(String)
    /// The Keychain didn't take the change; the previous key and settings are untouched.
    case keyChangeFailed(APIKeyChange)

    var message: String {
        switch self {
        case .inUse: return L10n.tr("provider.key.in_use")
        case .invalidAddress: return L10n.tr("provider.ui.base_url_error")
        case .noAddress: return L10n.tr("provider.key.no_address")
        case let .keyNeedsDecision(saved, target):
            guard let saved else { return L10n.format("provider.key.unknown_address.detail", target.address) }
            return L10n.format("provider.key.other_address.detail", saved.address, target.address)
        case let .typedKeyForAnotherAddress(typedFor, target):
            guard let typedFor else { return L10n.tr("provider.key.no_address") }
            return L10n.format("provider.key.other_address.detail", typedFor.address, target.address)
        case let .accessDenied(problem): return problem
        case let .notReady(problem): return problem
        case let .keyChangeFailed(change): return change.problem ?? L10n.tr("provider.ui.keychain_save_failed")
        }
    }
}

/// What the current model list of a local server (Ollama, LM Studio) says about the draft's model. Only a list the
/// server sent for the draft's address, after its last change and with nothing dropping it since (another address
/// or key, a failed or cancelled refresh), counts. LM Studio's `/v1/models` says which models are visible, not
/// which are loaded: `.listed` means it may answer, `.confirmed` that a test of exactly this model answered with
/// text once (not that it stays loaded).
enum LocalModelAvailability: Equatable {
    /// No current list for this address: never asked, cancelled, or dropped by another address or key.
    case notChecked
    case loading
    /// The server sent no list (not running, unreachable, refused, or another error): its message.
    case serverUnavailable(String)
    /// The server answered with no models.
    case emptyList
    /// The list is current, but the draft has no model yet.
    case noModelSelected
    /// The list is current and doesn't have the draft's model (as typed, picked or the preset's default).
    case modelMissing(String)
    /// On the current list, under the name the server listed (Ollama may add `:latest`).
    case listed(String)
    /// On the current list, and a connection test of this model answered.
    case confirmed(String)

    /// What to tell the user, with the next step; nil while the model may be used.
    func message(presetID: String) -> String? {
        let title = ModelPreset.preset(id: presetID)?.localizedTitle ?? presetID
        let isOllama = presetID == ModelPreset.ollama.id
        let isOpenCode = presetID == ModelPreset.opencode.id
        switch self {
        case .notChecked:
            return L10n.format("provider.local.not_checked", title)
        case .loading:
            return L10n.format("provider.local.loading", title)
        case let .serverUnavailable(problem):
            return problem
        case .emptyList:
            if isOpenCode { return L10n.tr("provider.opencode.empty_list") }
            return L10n.tr(isOllama ? "provider.local.empty_list.ollama" : "provider.local.empty_list.lmstudio")
        case .noModelSelected:
            return L10n.tr("provider.local.no_model")
        case let .modelMissing(model):
            if isOpenCode { return L10n.format("provider.opencode.model_missing", model) }
            return L10n.format(isOllama ? "provider.local.model_missing.ollama" : "provider.local.model_missing.lmstudio", model)
        case .listed, .confirmed:
            return nil
        }
    }
}

/// Transient state of the provider editor (drafts, the model list, the last connection test). Owned by
/// the window that shows the editor and reset whenever the user picks another provider, so a result or a
/// half-typed key never carries over to the next provider.
///
/// The one draft API for Settings and onboarding: the typed key, the staged key decision, the address and the
/// model are tested and listed from here (`testDraft`, `refreshDraftModels`) without writing anything, and reach
/// the Keychain only through `commitKeyDecision`, called by the screen's explicit Save or Use model.
@MainActor
final class UIProviderSetupState: ObservableObject {
    typealias ConnectionTester = @Sendable (HTTPModelConfig) async -> ModelConnectionTest
    typealias ModelsLister = @Sendable (HTTPModelConfig, URL?) async throws -> [String]

    @Published private(set) var presetID = ""
    /// A new key, typed and not saved. Typing one replaces a staged removal or address consent, and is another
    /// connection: the model list and the test no longer apply. Lives only here, never in settings or logs.
    /// It belongs to the address in the field when typing started (`keyDraftAddress`): another address drops it.
    @Published var keyDraft = "" {
        didSet {
            guard keyDraft != oldValue, !isClearingDrafts else { return }
            if keyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                keyDraftAddress = nil
            } else {
                stagedKeyDecision = nil
                if oldValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    keyDraftAddress = binding(forAddress: baseURLDraft)
                }
            }
            connectionChanged()
        }
    }
    /// The one server the typed key may go to: the address in the field when it was typed. nil while that
    /// address was missing or invalid: such a key goes nowhere and is dropped once an address is entered.
    private(set) var keyDraftAddress: KeyBinding?
    /// Removal or address consent confirmed for the saved key, waiting for Save.
    @Published private(set) var stagedKeyDecision: StagedKeyDecision?
    /// The outcome of the last attempt to save, remove or re-address the key.
    @Published var keyChange: APIKeyChange?
    /// The address being typed wasn't stored: a running task uses the provider.
    @Published var addressIsLocked = false
    @Published var baseURLDraft = "" {
        didSet {
            guard baseURLDraft != oldValue, !isClearingDrafts else { return }
            dropAddressConsentIfMoved()
            dropTypedKeyIfMoved(to: binding(forAddress: baseURLDraft))
        }
    }
    @Published var customModel = ""
    // The list and the test are kept with the account they were made under (`heldAccount`): read through the
    // properties below, they are gone as soon as another account shows, before anything is cleared.
    @Published private var listedNames: [String] = []
    @Published private(set) var refreshing = false
    @Published private var listMessage: String?
    @Published private var listReason: ModelListingError.Reason?
    @Published private(set) var testing = false
    @Published private var testOutcome: ModelConnectionTest?
    @Published private(set) var testModel: String?
    @Published private var listedServer: URL?
    /// The key of why the last list or test stopped without an answer: the account changed, or OpenCode's sign-in
    /// file couldn't be looked at, while it ran. Shown in place of the list's error, whatever the account is by now,
    /// until the next attempt; never a refusal (`.accessDenied`) nor an empty list, and never tried again on its own.
    @Published private var interruptionKey: String?

    var fetchedModels: [String] { accountUnchanged ? listedNames : [] }
    var listError: String? { interruptionKey.map { L10n.tr($0) } ?? (accountUnchanged ? listMessage : nil) }
    /// Why the last list request failed; nil after a list or before any. A refusal (`.accessDenied`) holds, with
    /// its message in `listError`, until a list goes through, the server refuses again or the connection changes:
    /// a retry that is still running, cancelled, timed out or stopped here says nothing about the key.
    var listFailure: ModelListingError.Reason? { accountUnchanged ? listReason : nil }
    var testResult: ModelConnectionTest? { accountUnchanged ? testOutcome : nil }
    /// The address the latest list request went to, while its outcome (`refreshing`, else `listFailure` and
    /// `listError`, else `fetchedModels`) is the server's own answer for this connection. nil once another address,
    /// key or account, a cancel or a stop here leaves no answer that counts. Another model or option keeps it, so a
    /// choice from the same list needs no new request.
    var listServer: URL? { accountUnchanged ? listedServer : nil }

    private let testConnection: ConnectionTester
    private let listProviderModels: ModelsLister
    private var testGeneration: UInt64 = 0
    private var testTask: Task<Void, Never>?
    private var refreshGeneration: UInt64 = 0
    private var refreshTask: Task<Void, Never>?
    /// Set while `reset` and `cancelPendingOperations` clear the drafts, which are not edits.
    private var isClearingDrafts = false
    /// Goes up whenever the draft's model or its options change, so a late test result for an earlier choice is
    /// dropped even when the user went back to it meanwhile.
    private var optionsRevision: UInt64 = 0
    private var draftObservation: AnyCancellable?
    private var keyStoreObservation: AnyCancellable?
    private var observedBaseURL: String?
    private var observedCredentialRevision: UInt64?
    /// The key store's credential revision when the staged decision was confirmed: the decision covers that key
    /// only. Another key saved meanwhile (another window, Try again), even for the same address, cancels it.
    private var stagedRevision: UInt64?
    private weak var observedKeys: APIKeyStore?

    /// The account behind a provider's list and test, from non-secret marks only: Codex's account revision and
    /// whether its tracker holds a ChatGPT account, the metadata of OpenCode's sign-in file (never its contents).
    /// Other providers have none here: their key and address are followed by `observeKeyStore` and `observeDraft`.
    /// Only a different mark counts: an equal one confirms no session, and says nothing about an OpenCode that keeps
    /// its sign-ins elsewhere (OpenCode 2). A sign-out keeps Codex's revision for the next account
    /// (`CodexAccountTracker.endAccount`), so `signedIn` tells a result from before that sign-in apart.
    private enum AccountMark: Equatable {
        case none
        case codex(revision: UInt64, signedIn: Bool)
        case openCode(OpenCodeSignInMark)

        /// OpenCode's sign-in file couldn't be looked at: nothing is known of the account, not even that it stayed
        /// the same (an absent file is known: OpenCode without a sign-in).
        var isUnverified: Bool { self == .openCode(.unknown) }
    }

    /// The account the list and the test belong to: taken when the provider is picked and whenever the connection
    /// changes, which a request started under another account does first.
    private var heldAccount = AccountMark.none
    private let codexAccount: @MainActor () -> (revision: UInt64, signedIn: Bool)
    private let openCodeSignIn: @MainActor () -> OpenCodeSignInMark
    private var accountObservation: AnyCancellable?

    init(testConnection: @escaping ConnectionTester = { config in
        config.backend == .openCode
            ? await OpenCodeSession.testConnection(config)
            : await HTTPModelSession.testConnection(config)
    },
    listProviderModels: @escaping ModelsLister = { config, modelsURL in
        config.backend == .openCode
            ? try await OpenCodeCLI.listModels()
            : try await HTTPModelSession.listModels(config, modelsURL: modelsURL)
    },
    codexAccount: @escaping @MainActor () -> (revision: UInt64, signedIn: Bool) = {
        let snapshot = CodexAccountTracker.shared.snapshot
        return (revision: snapshot.accountRevision, signedIn: snapshot.status == .chatGPT)
    },
    openCodeSignIn: @escaping @MainActor () -> OpenCodeSignInMark = { OpenCodeCLI.currentSignInMark() },
    notifications: NotificationCenter = .default) {
        self.testConnection = testConnection
        self.listProviderModels = listProviderModels
        self.codexAccount = codexAccount
        self.openCodeSignIn = openCodeSignIn
        // Codex tells of another account; OpenCode only shows it in its file, typically changed in a terminal while
        // the app was in the background. Both only drop what no longer applies: nothing is listed or tested anew.
        accountObservation = Publishers.Merge(
            notifications.publisher(for: CodexAccountTracker.didChange),
            notifications.publisher(for: NSApplication.didBecomeActiveNotification)
        )
        .receive(on: DispatchQueue.main)
        .sink { [weak self] _ in
            MainActor.assumeIsolated { self?.revalidateAccount() }
        }
    }

    /// Starts over for `preset` (drafts cleared, the saved base URL loaded).
    func reset(for preset: ModelPreset, settings: AppSettings) {
        testTask?.cancel()
        testTask = nil
        testGeneration &+= 1
        refreshTask?.cancel()
        refreshTask = nil
        refreshGeneration &+= 1
        presetID = preset.id
        heldAccount = currentAccount()
        isClearingDrafts = true
        keyDraft = ""
        baseURLDraft = settings.providerBaseURLs[preset.id] ?? ""
        isClearingDrafts = false
        keyDraftAddress = nil
        stagedKeyDecision = nil
        keyChange = nil
        addressIsLocked = false
        customModel = ""
        listedNames = []
        refreshing = false
        listMessage = nil
        listReason = nil
        listedServer = nil
        interruptionKey = nil
        testing = false
        testOutcome = nil
        testModel = nil
        observedBaseURL = settings.providerBaseURLs[preset.id] ?? ""
        observedCredentialRevision = observedKeys?.credentialRevision(for: preset.id)
    }

    /// Cancels in-flight connection tests and model-list requests and clears secret/custom-model input drafts
    /// and any staged key decision: nothing of the draft is left to be saved.
    func cancelPendingOperations() {
        testTask?.cancel()
        testTask = nil
        testGeneration &+= 1
        refreshTask?.cancel()
        refreshTask = nil
        refreshGeneration &+= 1
        isClearingDrafts = true
        keyDraft = ""
        isClearingDrafts = false
        keyDraftAddress = nil
        stagedKeyDecision = nil
        keyChange = nil
        addressIsLocked = false
        customModel = ""
        refreshing = false
        // The typed key the list may have been fetched with is gone, and a stopped request answered nothing.
        listedServer = nil
        interruptionKey = nil
        testing = false
    }

    /// Sends a one-word request with `config` and shows the latency or the exact error.
    func test(_ config: HTTPModelConfig) {
        revalidateAccount()
        interruptionKey = nil
        testTask?.cancel()
        testGeneration &+= 1
        let generation = testGeneration
        let id = presetID
        let model = Self.normalizedModel(config.model)
        let options = optionsRevision
        let account = currentAccount()
        testing = true
        testOutcome = nil
        testModel = model
        let runTest = testConnection
        testTask = Task { @MainActor [weak self] in
            // Runs after the click: no test goes out once cancelled, replaced or for another account.
            guard !Task.isCancelled, self?.testGeneration == generation,
                  self?.mayStillSend(preset: id, startedUnder: account) == true else { return }
            let outcome = await runTest(config)
            guard let self, !Task.isCancelled, self.presetID == id, self.testGeneration == generation,
                  self.testModel == model, self.optionsRevision == options else { return }
            // Another account signed in meanwhile, even if its notice hasn't come yet: the answer is about the
            // earlier one, and the list goes with it.
            guard self.acceptReply(startedUnder: account, failed: !outcome.ok) else { return }
            self.testing = false
            self.testOutcome = outcome
        }
    }

    func clearTestResult() {
        testTask?.cancel()
        testTask = nil
        testGeneration &+= 1
        testing = false
        testOutcome = nil
        testModel = nil
    }

    /// Another address, key or account: neither the model list nor the test says anything about it. What comes
    /// next belongs to the account there is now.
    func connectionChanged() {
        clearTestResult()
        refreshTask?.cancel()
        refreshTask = nil
        refreshGeneration &+= 1
        refreshing = false
        listedNames = []
        listMessage = nil
        listReason = nil
        listedServer = nil
        heldAccount = currentAccount()
    }

    // MARK: Account

    /// The account mark of the provider being edited, read now: Codex's revision without a request, OpenCode's
    /// sign-in file metadata without opening it. `.none` for every other provider.
    private func currentAccount() -> AccountMark {
        guard let backend = ModelPreset.preset(id: presetID)?.backend else { return .none }
        if backend == .codex {
            let account = codexAccount()
            return .codex(revision: account.revision, signedIn: account.signedIn)
        }
        if backend == .openCode { return .openCode(openCodeSignIn()) }
        return .none
    }

    /// Whether a request that began under `earlier` may still answer under `now`, after its `await`: the account a
    /// list or a test finds itself is the one it began with, just not known yet: Codex's first account read (0 to
    /// 1, as `ConnectionIdentity.continues` reads it) or a sign-in confirmed on the revision a sign-out kept for it.
    /// A `failed` reply also stands when it found the session gone itself: the account signed in when it began, none
    /// now, at most one revision on (the one a sign-out takes). Any other difference is, or may be, another account,
    /// and an error of an earlier one says nothing about it.
    private static func sameAccount(_ earlier: AccountMark, _ now: AccountMark, failed: Bool = false) -> Bool {
        guard !earlier.isUnverified, !now.isUnverified else { return false }
        guard earlier != now else { return true }
        guard case let .codex(before, wasSignedIn) = earlier, case let .codex(after, isSignedIn) = now else {
            return false
        }
        if failed, wasSignedIn, !isSignedIn, after == before || after == before &+ 1 { return true }
        // The rule the Settings hub and onboarding read a Codex account by.
        return CodexAccountMark(revision: before, signedIn: wasSignedIn)
            .continues(to: CodexAccountMark(revision: after, signedIn: isSignedIn))
    }

    /// Whether the list and the test kept are about the account there is now: the very mark they were answered
    /// under, so a "not signed in" from before any account was read goes once one is. Only reads, so a view and a
    /// check before a save may ask it, also before the notice of a change has come.
    private var accountUnchanged: Bool {
        let now = currentAccount()
        return heldAccount == now && !now.isUnverified
    }

    /// Another account signed in, or may have: the list and the test go, with their late replies, as for another
    /// key. The draft, the key and the model chosen stay, and nothing is listed or tested again on its own.
    /// Called on Codex's notice, when the app becomes active and before a list or a test starts. A request still
    /// running for the account it began with (Codex's first read) goes on: its reply settles what is kept.
    func revalidateAccount() {
        guard !Self.sameAccount(heldAccount, currentAccount()) else { return }
        let interrupted = refreshing || testing
        connectionChanged()
        if interrupted { noteInterruption() }
    }

    /// The list or test running was stopped by the account (`interruptionKey`): the user refreshes or tries again.
    private func noteInterruption() {
        interruptionKey = currentAccount().isUnverified
            ? "provider.opencode.account_unverified" : "provider.account.changed_during_check"
    }

    /// Whether a request queued for `id` under `started` may go out now that its task runs: not for another
    /// provider, nor once the account mark moved at all since the click, even unannounced, even a first read or
    /// sign-in, which this request hasn't made yet (the list and the test then start over).
    private func mayStillSend(preset id: String, startedUnder started: AccountMark) -> Bool {
        guard presetID == id else { return false }
        let now = currentAccount()
        guard started == now, !now.isUnverified else {
            connectionChanged()
            noteInterruption()
            return false
        }
        return true
    }

    /// Whether the reply of a request that began under `started` may be kept: not once another account signed in,
    /// whose list and test then start over. Kept under the mark there is now; what was kept under an earlier one
    /// (before Codex's first read or sign-in) goes first, without stopping a request still running.
    private func acceptReply(startedUnder started: AccountMark, failed: Bool = false) -> Bool {
        let now = currentAccount()
        guard Self.sameAccount(started, now, failed: failed) else {
            connectionChanged()
            noteInterruption()
            return false
        }
        interruptionKey = nil
        guard now != heldAccount else { return true }
        listedNames = []
        listMessage = nil
        listReason = nil
        testOutcome = nil
        heldAccount = now
        return true
    }

    /// The list couldn't be asked for.
    func showListError(_ message: String, reason: ModelListingError.Reason = .other) {
        refreshTask?.cancel()
        refreshGeneration &+= 1
        refreshing = false
        // Stopped here, not answered by the server: no list counts until the next one.
        listedServer = nil
        interruptionKey = nil
        recordListFailure(message, reason: reason)
    }

    /// The user stopped the list request: its late answer is dropped, the list and the draft stay, and a refusal
    /// the server gave this connection before still holds. The list shown is out of date from now on.
    func cancelModelRefresh() {
        showListError(L10n.tr("provider.ui.refresh_cancelled"))
    }

    /// Only the server's own 401/403 replaces a refusal: a cancel, a timeout, a 404 or a key stopped here proves
    /// nothing about the key, and must not turn into a hint to type an id. A refusal also outdates a test that went
    /// through before it (or is still running): only a test started after it counts (`commitIssue`).
    private func recordListFailure(_ message: String, reason: ModelListingError.Reason) {
        guard listReason != .accessDenied || reason == .accessDenied else { return }
        listMessage = message
        listReason = reason
        if reason == .accessDenied { clearTestResult() }
    }

    /// The model or one of its options (image input, reasoning level) changed: only the test is about another
    /// choice now, also its late reply, even if the user goes back. The model list stays.
    func modelOptionsChanged() {
        optionsRevision &+= 1
        clearTestResult()
    }

    /// The model list answered 404: the server may still take an id typed by hand. Not after a refused key or
    /// account (401/403), where a typed id would fail the same way, and never for a local server (Ollama, LM
    /// Studio), whose model must come from its current list.
    var offersManualModelID: Bool {
        listFailure == .notFound && ModelPreset.preset(id: presetID)?.isLocal != true
    }

    func clearTestResultIfModelChanged(_ model: String) {
        let normalized = Self.normalizedModel(model)
        guard let activeModel = testModel, activeModel != normalized else { return }
        clearTestResult()
    }

    func testResult(for model: String) -> ModelConnectionTest? {
        testModel == Self.normalizedModel(model) ? testResult : nil
    }

    func isTesting(model: String) -> Bool {
        testing && testModel == Self.normalizedModel(model)
    }

    private static func normalizedModel(_ model: String) -> String {
        model.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Fetches the provider's model list; `onLoaded` gets the names (only if the provider didn't change).
    func refreshModels(_ config: HTTPModelConfig, modelsURL: URL?, onLoaded: @escaping ([String]) -> Void = { _ in }) {
        revalidateAccount()
        interruptionKey = nil
        refreshTask?.cancel()
        refreshGeneration &+= 1
        let generation = refreshGeneration
        let id = presetID
        let needsList = ModelPreset.preset(id: id).map(Self.needsCurrentList) == true
        let account = currentAccount()
        refreshing = true
        listedServer = config.baseURL
        // A refusal stays shown and in force while the retry runs.
        if listReason != .accessDenied {
            listMessage = nil
            listReason = nil
        }
        let fetchModels = listProviderModels
        refreshTask = Task { @MainActor [weak self] in
            // Runs after the click: no list is asked for once cancelled, replaced or for another account.
            guard !Task.isCancelled, self?.refreshGeneration == generation,
                  self?.mayStillSend(preset: id, startedUnder: account) == true else { return }
            do {
                let names = try await fetchModels(config, modelsURL)
                guard let self, !Task.isCancelled, self.presetID == id, self.refreshGeneration == generation else { return }
                // Listed for the account the request began with: another one since, even unannounced, gets no list
                // of it, nor a choice made from it (`onLoaded`).
                guard self.acceptReply(startedUnder: account) else { return }
                self.listedNames = names
                self.listReason = nil
                // A local server's empty list is `LocalModelAvailability.emptyList`: no id typed by hand instead.
                self.listMessage = names.isEmpty && !needsList
                    ? L10n.format("provider.ui.no_models_listed", config.providerName) : nil
                self.refreshing = false
                onLoaded(names)
            } catch {
                guard let self, !Task.isCancelled, self.presetID == id, self.refreshGeneration == generation else { return }
                // A refusal or failure of the earlier account says nothing about this one.
                guard self.acceptReply(startedUnder: account, failed: true) else { return }
                self.refreshing = false
                self.recordListFailure((error as? LocalizedError)?.errorDescription ?? error.localizedDescription,
                                       reason: (error as? ModelListingError)?.reason ?? .other)
            }
        }
    }

    // MARK: Local servers

    /// The draft's model as the editor shows it: the selected one, else the one remembered for `preset`.
    private static func draftModel(for preset: ModelPreset, settings: AppSettings) -> String {
        let name = settings.apiPreset?.id == preset.id ? ModelChoice.apiModel(for: settings.model) : settings.lastModel(for: preset)
        return name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Local servers and OpenCode: a model only from the current list (OpenCode: the program found and the model
    /// listed, no paid test).
    nonisolated static func needsCurrentList(_ preset: ModelPreset) -> Bool { preset.isLocal || preset.backend == .openCode }

    /// The listed name `model` is on `names` under: OpenCode's "x" is "opencode/x" (`OpenCodeCLI.split`).
    nonisolated static func listedModel(_ preset: ModelPreset, matching model: String, in names: [String]) -> String? {
        guard preset.backend == .openCode else { return preset.listedModel(matching: model, in: names) }
        let wanted = OpenCodeCLI.split(model: model)
        return names.first { OpenCodeCLI.split(model: $0) == wanted }
    }

    /// What the current model list of the local server or OpenCode being edited says about `settings`' model at
    /// `settings`' address. Reads only this state (asks no server, runs no CLI). `.notChecked` for any other provider.
    func localModelAvailability(for preset: ModelPreset, settings: AppSettings) -> LocalModelAvailability {
        // A list or a failure counts only for the address it was asked of (the field may hold another by now).
        guard Self.needsCurrentList(preset), preset.id == presetID, let listServer, listServer == settings.baseURL(for: preset) else {
            return .notChecked
        }
        if refreshing { return .loading }
        if listFailure != nil, let listError { return .serverUnavailable(listError) }
        guard !fetchedModels.isEmpty else { return .emptyList }
        let model = Self.draftModel(for: preset, settings: settings)
        guard !model.isEmpty else { return .noModelSelected }
        guard let listed = Self.listedModel(preset, matching: model, in: fetchedModels) else { return .modelMissing(model) }
        // Only a test that got text back confirms it (`firstTokenMs`); a failed or empty one leaves the choice as is.
        let answered = testResult(for: model).map { $0.ok && $0.firstTokenMs != nil } ?? false
        return answered ? .confirmed(listed) : .listed(listed)
    }

    /// Whether `draft` leaves the connection `saved` uses now as it is: the same local server, model and key. A
    /// typed key or an address consent is another connection; removing the key (#8) is not, it stays selected.
    private func keepsActiveLocalConnection(_ preset: ModelPreset, draft: AppSettings, saved: AppSettings?) -> Bool {
        guard let saved, saved.isAIActivated, saved.apiPreset?.id == preset.id,
              saved.baseURL(for: preset) == draft.baseURL(for: preset),
              Self.draftModel(for: preset, settings: saved) == Self.draftModel(for: preset, settings: draft) else { return false }
        let typesKey = !keyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return !typesKey && (stagedKeyDecision == nil || stagedKeyDecision == .remove)
    }

    /// Why `settings`' model of the local server `preset` can't be used yet: it has to be on the server's current
    /// list for the draft's address (typed, picked or the preset's default alike). nil when it is, or when `preset`
    /// isn't local or OpenCode. The connection in use left as it is (`keepsActiveLocalConnection`) needs no new request, so
    /// entering setup or coming back only for macOS permissions asks the server nothing, but a current answer that
    /// leaves its model out still stops it. The one rule for Settings and onboarding, which `commitIssue` checks
    /// again right before anything is written.
    func localActivationIssue(for preset: ModelPreset, settings: AppSettings, saved: AppSettings?) -> ProviderDraftIssue? {
        guard Self.needsCurrentList(preset) else { return nil }
        let availability = localModelAvailability(for: preset, settings: settings)
        switch availability {
        case .listed, .confirmed:
            return nil
        case .notChecked, .loading, .serverUnavailable:
            // OpenCode in use: only entering unchanged; a running or failed refresh stops it (the choice stays saved).
            let kept = preset.backend != .openCode || availability == .notChecked
            if kept, keepsActiveLocalConnection(preset, draft: settings, saved: saved) { return nil }
        case .emptyList, .noModelSelected, .modelMissing:
            break
        }
        return .notReady(availability.message(presetID: preset.id) ?? L10n.format("provider.local.not_checked", preset.localizedTitle))
    }

    // MARK: Draft key

    /// The user confirmed removing the saved key. Takes effect on Save; the typed key and any consent are dropped.
    func stageKeyRemoval() {
        clearKeyDraft()
        stagedRevision = observedKeys?.credentialRevision(for: presetID)
        stagedKeyDecision = .remove
        keyChange = nil
        connectionChanged()
    }

    /// The user confirmed, with both addresses shown, that the key saved for `saved` may go to `address`. Takes
    /// effect on Save, and only while the draft's address is still `address`.
    @discardableResult
    func stageAddressConsent(saved: KeyBinding?, for address: URL) -> Bool {
        guard let target = KeyBinding(provider: presetID, url: address) else { return false }
        clearKeyDraft()
        stagedRevision = observedKeys?.credentialRevision(for: presetID)
        stagedKeyDecision = .allowAddress(saved: saved, target: target)
        keyChange = nil
        connectionChanged()
        return true
    }

    /// Takes back a staged removal or consent (the user's own Undo); the saved key stays as it is.
    func clearStagedKeyDecision() {
        guard stagedKeyDecision != nil else { return }
        stagedKeyDecision = nil
        connectionChanged()
    }

    /// Whether the draft holds a key change for Save: a typed key, a removal or an address consent.
    var hasPendingKeyChange: Bool {
        !keyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || stagedKeyDecision != nil
    }

    private func dropAddressConsentIfMoved() {
        guard case let .allowAddress(_, target)? = stagedKeyDecision else { return }
        if binding(forAddress: baseURLDraft) != target {
            stagedKeyDecision = nil
            connectionChanged()
        }
    }

    /// The typed key is for another server now (or was typed while there was no valid address): it is forgotten,
    /// never carried over. The user types it again once the address is the one it is meant for.
    private func dropTypedKeyIfMoved(to binding: KeyBinding?) {
        guard !keyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, binding != keyDraftAddress else { return }
        clearKeyDraft()
        connectionChanged()
    }

    private func clearKeyDraft() {
        isClearingDrafts = true
        keyDraft = ""
        isClearingDrafts = false
        keyDraftAddress = nil
    }

    /// Where requests of the provider being edited go for an address as typed in the field or saved in the draft,
    /// the way `AppSettings.keyAddress` reads it, except that an invalid address is none (not the preset's).
    private func binding(forAddress text: String) -> KeyBinding? {
        guard let preset = ModelPreset.preset(id: presetID) else { return nil }
        let typed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let url: URL?
        if preset.allowsCustomBaseURL, !typed.isEmpty {
            url = AppSettings.parseBaseURL(typed)
        } else {
            url = preset == .custom || preset == .customOpenAI ? nil : preset.baseURL
        }
        return url.flatMap { KeyBinding(provider: presetID, url: $0) }
    }

    /// Whether the staged decision is still about the key it was confirmed for. Asked of the store itself, not
    /// of its notifications: Try again can replace the key before observers hear of it. Without a store being
    /// followed (`observeKeyStore`) no decision counts.
    private func decisionIsCurrent(_ keys: APIKeyStore) -> Bool {
        guard let stagedRevision else { return false }
        return keys.credentialRevision(for: presetID) == stagedRevision
    }

    /// Whether the typed key may go to `address`: only to the one it was typed for.
    private func typedKeyFits(_ address: URL?) -> Bool {
        guard let keyDraftAddress, let address else { return false }
        return KeyBinding(provider: presetID, url: address) == keyDraftAddress
    }

    /// What the draft's key will be once saved, for the address the draft points at. Reads nothing from the
    /// Keychain beyond `APIKeyStore.status` (no value, no prompt).
    func draftKeyStatus(for preset: ModelPreset, settings: AppSettings, keys: APIKeyStore) -> APIKeyStatus {
        let address = settings.keyAddress(for: preset)
        let saved = keys.status(for: preset.id, address: address)
        guard preset.usesSavedKey, preset.id == presetID, saved != .environment else { return saved }
        if !keyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            // A key typed for another address (or for none) is never this address's key.
            return typedKeyFits(address) ? .present : .otherAddress(keyDraftAddress)
        }
        // A decision about a key that has been replaced since says nothing about the key there is now.
        guard decisionIsCurrent(keys) else { return saved }
        switch stagedKeyDecision {
        case nil:
            return saved
        case .remove:
            return .absent
        case let .allowAddress(from, target):
            guard let address, KeyBinding(provider: preset.id, url: address) == target,
                  case let .otherAddress(current) = saved, current == from else { return saved }
            return .present
        }
    }

    /// The key a test or a model list of the draft sends: the typed one, the saved one for this address, or the
    /// one the user allowed here in this draft. "" when there is none or the provider takes none. Throws when there
    /// is a key that may not go there: nothing is sent then.
    func draftRequestKey(for preset: ModelPreset, settings: AppSettings, keys: APIKeyStore) throws -> String {
        guard preset.usesSavedKey, preset.id == presetID, let address = settings.keyAddress(for: preset) else {
            return try settings.requestKey(for: preset, keys: keys)
        }
        let typed = keyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let provider = settings.keyProviderName(preset)
        if !typed.isEmpty {
            guard typedKeyFits(address) else { throw APIKeyAccessError.otherAddress(provider: provider) }
            return typed
        }
        // The key was replaced after the user decided about it: neither the old nor the new one is sent until
        // the decision is taken back and made again (`observeKeyStore` takes it back).
        if stagedKeyDecision != nil, !decisionIsCurrent(keys) { throw HTTPModelSessionError.connectionChanged }
        switch stagedKeyDecision {
        case nil:
            return try keys.requestKey(for: preset.id, address: address, provider: provider)
        case .remove:
            return ""
        case let .allowAddress(saved, target):
            guard KeyBinding(provider: preset.id, url: address) == target else {
                return try keys.requestKey(for: preset.id, address: address, provider: provider)
            }
            return try keys.requestKey(for: preset.id, address: address, consentedFrom: saved, provider: provider)
        }
    }

    /// What keeps the draft from being used, as `AppSettings.setupProblem` says it, with the draft's key.
    func draftSetupProblem(for preset: ModelPreset, settings: AppSettings, keys: APIKeyStore,
                           menubarHint: Bool = false) -> String? {
        let model = ModelChoice.apiModel(for: settings.model)
        guard preset.usesSavedKey, preset.id == presetID else {
            return settings.setupProblem(preset, model: model, keys: keys, menubarHint: menubarHint)
        }
        return settings.setupProblem(preset, model: model,
                                     draftKeyStatus: draftKeyStatus(for: preset, settings: settings, keys: keys),
                                     menubarHint: menubarHint)
    }

    // MARK: Draft requests

    /// Tests the draft as it is now (address, typed or allowed key, model, image input), on request only. Writes
    /// nothing. A key that may not go to the address stops it before anything is sent.
    func testDraft(for preset: ModelPreset, settings: AppSettings, keys: APIKeyStore) {
        guard preset.id == presetID, let config = draftConfig(for: preset, settings: settings, keys: keys) else { return }
        test(config)
    }

    /// Lists the provider's models for the draft, on request only. Writes nothing; `onLoaded` runs only for the
    /// draft that asked.
    func refreshDraftModels(for preset: ModelPreset, settings: AppSettings, keys: APIKeyStore,
                            onLoaded: @escaping ([String]) -> Void = { _ in }) {
        guard preset.id == presetID else { return }
        let apiKey: String
        do {
            apiKey = try draftRequestKey(for: preset, settings: settings, keys: keys)
        } catch {
            // Refused here (Keychain, key for another address), not by the server: `.other`, so a successful
            // Try again isn't held back like a server's 401/403.
            return showListError((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
        }
        let model = ModelChoice.apiModel(for: settings.model)
        let current = settings.apiPreset?.id == preset.id ? model : settings.lastModel(for: preset)
        guard let config = settings.apiModelConfig(for: ModelChoice.apiID(preset: preset, model: current), apiKey: apiKey)
        else { return }
        refreshModels(config, modelsURL: preset.modelsURL, onLoaded: onLoaded)
    }

    private func draftConfig(for preset: ModelPreset, settings: AppSettings, keys: APIKeyStore) -> HTTPModelConfig? {
        guard let apiKey = try? draftRequestKey(for: preset, settings: settings, keys: keys) else { return nil }
        let current = settings.apiPreset?.id == preset.id ? ModelChoice.apiModel(for: settings.model) : settings.lastModel(for: preset)
        return settings.apiModelConfig(for: ModelChoice.apiID(preset: preset, model: current), apiKey: apiKey)
    }

    // MARK: Following the draft

    /// Follows the draft settings the editor edits, synchronously: another model, image input or reasoning level
    /// drops the test (`modelOptionsChanged`), another address of this provider also the list. Call it again
    /// whenever the draft instance is replaced.
    func observeDraft(_ settings: AppSettings) {
        observedBaseURL = presetID.isEmpty ? nil : (settings.providerBaseURLs[presetID] ?? "")
        // `@Published` publishes in willSet, on the main thread: the counters move before any later call can
        // start a test. nil = the model or an option; a dictionary = the addresses.
        draftObservation = Publishers.MergeMany(
            settings.$model.dropFirst().map { _ -> [String: String]? in nil }.eraseToAnyPublisher(),
            settings.$providerImageModes.dropFirst().map { _ -> [String: String]? in nil }.eraseToAnyPublisher(),
            settings.$effort.dropFirst().map { _ -> [String: String]? in nil }.eraseToAnyPublisher(),
            settings.$codexEfforts.dropFirst().map { _ -> [String: String]? in nil }.eraseToAnyPublisher(),
            settings.$providerBaseURLs.dropFirst().map { Optional($0) }.eraseToAnyPublisher()
        )
        .sink { [weak self] urls in
            MainActor.assumeIsolated {
                guard let self else { return }
                guard let urls else { return self.modelOptionsChanged() }
                guard !self.presetID.isEmpty else { return }
                let next = urls[self.presetID] ?? ""
                let moved = self.observedBaseURL != nil && self.observedBaseURL != next
                self.observedBaseURL = next
                guard moved else { return }
                // Also when the address changed without the field: a typed key never follows it elsewhere.
                self.dropTypedKeyIfMoved(to: self.binding(forAddress: next))
                self.connectionChanged()
            }
        }
    }

    /// Follows the key store: a key replaced, removed or re-addressed outside this draft (another window, Try again)
    /// is another connection for the provider being edited.
    func observeKeyStore(_ keys: APIKeyStore) {
        observedKeys = keys
        keyStoreObservation = keys.$revision.dropFirst().sink { [weak self, weak keys] _ in
            MainActor.assumeIsolated {
                guard let self, let keys, !self.presetID.isEmpty else { return }
                let revision = keys.credentialRevision(for: self.presetID)
                defer { self.observedCredentialRevision = revision }
                guard let seen = self.observedCredentialRevision, seen != revision else { return }
                // A removal or address consent was about the key there was: take it back. This writes nothing
                // to the store, so it can't call itself again.
                if self.stagedKeyDecision != nil, !self.decisionIsCurrent(keys) { self.stagedKeyDecision = nil }
                self.connectionChanged()
            }
        }
        if !presetID.isEmpty { observedCredentialRevision = keys.credentialRevision(for: presetID) }
    }

    // MARK: Saving

    /// Why the draft can't be saved (`activating == false`) or saved and used now; nil when it can. Checked again
    /// right before every write: whatever happened since the button was enabled counts.
    ///
    /// - Parameters:
    ///   - settings: the draft settings, with the address the user typed.
    ///   - savedAddress: where requests go now (the saved settings), to tell an address change.
    ///   - isInUse: whether a running task uses a provider's connection.
    ///   - savedModel: the provider's model as saved (nil: unknown), to tell a model id typed or picked in this draft.
    ///   - activating: the model is to be used now ("Use model", "Save and use", onboarding's Start).
    ///   - saved: the saved settings, to tell a local server's active connection left as it is (no list needed) from
    ///     one the draft uses anew or moves to another server (`localActivationIssue`). nil: every use needs a list.
    func commitIssue(for preset: ModelPreset, settings: AppSettings, savedAddress: URL?, savedModel: String?,
                     keys: APIKeyStore, activating: Bool, saved: AppSettings? = nil,
                     isInUse: @MainActor (String) -> Bool) -> ProviderDraftIssue? {
        guard preset.id == presetID else { return .notReady(L10n.tr("provider.key.changed_meanwhile")) }
        if isInUse(preset.id) { return .inUse }
        let typed = baseURLDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        if preset.allowsCustomBaseURL, !typed.isEmpty, AppSettings.parseBaseURL(typed) == nil { return .invalidAddress }
        // The server refused this connection's key or account (401/403): a model id typed by hand doesn't get
        // around that, nor does using the model, until a list goes through, a test of that model started after the
        // refusal goes through (the refusal drops earlier ones) or the connection changes. A retry that is running,
        // cancelled or failed otherwise keeps it. Removing or replacing the key stays possible: that is another
        // connection, and a Save that neither uses nor changes the model isn't held back.
        // A model id taken with "Use" before or after the refusal is in the draft's model, not in `customModel`.
        let model = ModelChoice.apiModel(for: settings.model).trimmingCharacters(in: .whitespacesAndNewlines)
        let changesModel = savedModel.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) != model } ?? true
        let typesModel = !customModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if listFailure == .accessDenied, activating || changesModel || typesModel {
            if testResult(for: model)?.ok != true {
                return .accessDenied(listError ?? L10n.tr("http.error.check_settings"))
            }
        }
        // A local server's model only from its current list (a test after a 404 doesn't stand in for it), for a use
        // and for a save that moves the active connection to another server.
        if Self.needsCurrentList(preset),
           activating || (saved?.isAIActivated == true && saved?.apiPreset?.id == preset.id
                          && saved?.baseURL(for: preset) != settings.baseURL(for: preset)),
           let issue = localActivationIssue(for: preset, settings: settings, saved: saved) {
            return issue
        }
        guard preset.usesSavedKey else { return nil }
        let address = settings.keyAddress(for: preset)
        if !keyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard let address, let target = KeyBinding(provider: preset.id, url: address) else { return .noAddress }
            return typedKeyFits(address) ? nil : .typedKeyForAnotherAddress(typedFor: keyDraftAddress, target: target)
        }
        if stagedKeyDecision != nil, !decisionIsCurrent(keys) { return .keyChangeFailed(.changedMeanwhile) }
        if case let .allowAddress(saved, target)? = stagedKeyDecision {
            guard let address, KeyBinding(provider: preset.id, url: address) == target else {
                return .keyNeedsDecision(saved: saved, target: target)
            }
            return nil
        }
        guard stagedKeyDecision == nil, let address, let target = KeyBinding(provider: preset.id, url: address),
              target != savedAddress.flatMap({ KeyBinding(provider: preset.id, url: $0) }),
              case let .otherAddress(saved) = keys.status(for: preset.id, address: address) else { return nil }
        // Saving the new address alone would leave a key for the old one: the user decides what happens to it.
        return .keyNeedsDecision(saved: saved, target: target)
    }

    /// Writes the draft's key change, if any, in one Keychain call: the typed key with the draft's address, the
    /// removal, or the consent for exactly the staged pair. Call it after `commitIssue` returned nil and before any
    /// preference is written. nil when there was nothing to write; anything but `.done` changed nothing and keeps
    /// the draft for another try.
    func commitKeyDecision(for preset: ModelPreset, settings: AppSettings, keys: APIKeyStore) -> APIKeyChange? {
        guard preset.usesSavedKey, preset.id == presetID else { return nil }
        let address = settings.keyAddress(for: preset)
        let typed = keyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        var outcome = APIKeyChange.changedMeanwhile
        if !typed.isEmpty {
            // Only for the address it was typed for, whatever the draft says by now.
            if typedKeyFits(address) { outcome = keys.save(typed, for: preset.id, address: address) }
        } else if stagedKeyDecision != nil, !decisionIsCurrent(keys) {
            // Checked right before the write, on the main actor: nothing can replace the key in between. A key
            // saved meanwhile is neither removed nor moved to another address.
            outcome = .changedMeanwhile
        } else {
            switch stagedKeyDecision {
            case nil:
                return nil
            case .remove:
                outcome = keys.remove(preset.id)
            case let .allowAddress(saved, target):
                if let address, KeyBinding(provider: preset.id, url: address) == target {
                    outcome = keys.allow(address, for: preset.id, insteadOf: saved)
                }
            }
        }
        keyChange = outcome
        if outcome == .done {
            clearKeyDraft()
            stagedKeyDecision = nil
        }
        return outcome
    }
}

/// Everything one API provider needs, as form rows: setup note, base URL (when the preset allows one),
/// API key, model (suggested + listed by the provider + any typed name), screenshots, a "Test connection"
/// button and a "Get a key" link. Shared by Settings and onboarding (`compact` leaves out the model list
/// refresh and the screenshot choice). Picking a model sets `settings.model`.
struct UIProviderSetup: View {
    let preset: ModelPreset
    @ObservedObject var settings: AppSettings
    @ObservedObject var keys: APIKeyStore
    @ObservedObject var state: UIProviderSetupState
    var compact = false
    var onUseOpenAIAPI: (() -> Void)? = nil

    @FocusState private var baseURLFocused: Bool
    @ObservedObject private var l10n = AppLocalization.shared

    var currentModel: String {
        settings.apiPreset?.id == preset.id ? ModelChoice.apiModel(for: settings.model) : settings.lastModel(for: preset)
    }

    var isCodex: Bool { preset.backend == .codex }
    /// The key the draft will have once saved (typed, removed or allowed here): what the test and the list use.
    private var draftKeyStatus: APIKeyStatus {
        preset.usesSavedKey ? state.draftKeyStatus(for: preset, settings: settings, keys: keys) : .absent
    }
    private var hasKey: Bool { draftKeyStatus == .present || draftKeyStatus == .environment }
    private var requiresKey: Bool { settings.requiresAPIKey(preset) }
    /// Local LM Studio servers can require an API key on the local network too, so the optional key field is
    /// shown even before any key is saved. Ollama and Codex never take an API key; OpenCode keeps its CLI note.
    var showsKeyField: Bool { preset.usesSavedKey || preset.backend == .openCode }
    var showsRefreshModels: Bool { !compact || preset.models.isEmpty || UIProviderSetupState.needsCurrentList(preset) }

    var body: some View {
        let options = modelOptions
        let selection = pickerSelection(in: options)
        Group {
            if !preset.localizedSetupNote.isEmpty {
                Text(preset.localizedSetupNote)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if preset.allowsCustomBaseURL { baseURLRow }
            if isCodex {
                codexAuthRow
            } else if showsKeyField {
                keyRow
            }
            modelRows(options: options, selection: selection)
            if !compact && (!UIProviderSetupState.needsCurrentList(preset) || !selection.isEmpty) { imageRow }
            if !UIProviderSetupState.needsCurrentList(preset) || !selection.isEmpty || state.isTesting(model: currentModel) { testRow }
        }
        .onChange(of: currentModel) { _, newModel in
            state.clearTestResultIfModelChanged(newModel)
        }
    }

    // MARK: Base URL

    private var baseURLRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            LabeledContent(l10n.tr("provider.ui.base_url")) {
                TextField(l10n.tr("provider.ui.base_url"), text: $state.baseURLDraft,
                          prompt: Text(preset.baseURL.absoluteString))
                    .labelsHidden()
                    .multilineTextAlignment(.leading)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12, design: .monospaced))
                    .focused($baseURLFocused)
                    .onSubmit { commitBaseURL() }
                    .onChange(of: baseURLFocused) { _, focused in if !focused { commitBaseURL() } }
                    // Buttons don't take focus on macOS: save every valid edit, so "Test connection",
                    // "Refresh models" and the agent use what the field shows (the settings observer debounces).
                    .onChange(of: state.baseURLDraft) { _, _ in commitBaseURL() }
                    .onDisappear { commitBaseURL() }
            }
            if let problem = baseURLProblem {
                SettingsFieldError(problem, accessibilityText: l10n.format("provider.a11y.repair_needed", problem))
            } else if state.addressIsLocked {
                let inUse = l10n.tr("provider.key.in_use")
                SettingsFieldError(inUse, accessibilityText: l10n.format("provider.a11y.repair_needed", inUse))
            }
        }
    }

    private var baseURLProblem: String? {
        let draft = state.baseURLDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !draft.isEmpty, AppSettings.parseBaseURL(draft) == nil else { return nil }
        return L10n.tr("provider.ui.base_url_error")
    }

    /// Saves the draft when it is a valid address (or empty: the preset's own URL). Only for the preset the
    /// state belongs to: after a provider switch the draft holds the next provider's URL. Returns whether the
    /// stored address is the one in the field: if not, nothing is tested, listed or saved for it.
    @discardableResult
    private func commitBaseURL() -> Bool {
        guard state.presetID == preset.id else { return true }
        guard baseURLProblem == nil else { return false }
        let draft = state.baseURLDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard draft != (settings.providerBaseURLs[preset.id] ?? "") else {
            state.addressIsLocked = false
            return true
        }
        let stored = settings.setBaseURL(draft, for: preset)
        state.addressIsLocked = !stored
        if stored {
            state.keyChange = nil
            state.connectionChanged()
        }
        return stored
    }

    // MARK: Key

    private var codexAuthRow: some View {
        let id = preset.id
        let keys = self.keys
        return CodexAccountStatusView(
            compact: compact, helpURL: preset.keyHelpURL,
            onUseOpenAIAPI: onUseOpenAIAPI ?? { settings.selectProvider(ModelPreset.openai.id) },
            // Without the "Refresh models" row, a failed list and its retry are shown with the account.
            models: CodexModelList(isLoading: state.refreshing, problem: showsRefreshModels ? nil : state.listError,
                                   load: refreshModels),
            isSessionInUse: { keys.isInUse(id) })
    }

    private var keyRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            if preset.backend == .openCode {
                // OpenCode needs no key here: accounts and keys are managed in OpenCode CLI outside Hyperglide.
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text(l10n.tr("provider.ui.opencode_no_key"))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if let url = preset.keyHelpURL {
                        Link(l10n.tr("provider.ui.get_opencode"), destination: url)
                            .foregroundStyle(Color.uiSoft)
                            .fixedSize()
                    }
                    Spacer(minLength: 0)
                }
                .font(.system(size: 11.5))
            } else {
                APIKeyFieldView(preset: preset, address: settings.keyAddress(for: preset), requiresKey: requiresKey,
                                compact: compact, keys: keys, state: state, commitAddress: { commitBaseURL() },
                                currentAddress: { settings.keyAddress(for: preset) },
                                onChanged: { state.connectionChanged() })
            }
        }
    }

    /// Why the saved key can't be used for the provider's address, when there is one that can't.
    private var keyProblem: String? {
        guard preset.usesSavedKey, !settings.needsBaseURL(preset) else { return nil }
        return APIKeyAccessError(draftKeyStatus, provider: settings.keyProviderName(preset))?.errorDescription
    }

    // MARK: Model

    @ViewBuilder
    private func modelRows(options: [String], selection: String) -> some View {
        if !UIProviderSetupState.needsCurrentList(preset) || !options.isEmpty {
            Picker(l10n.tr("settings.ai.model"), selection: modelBinding) {
                if selection.isEmpty {
                    Text(l10n.tr("provider.ui.choose_model")).tag("")
                }
                ForEach(options, id: \.self) { Text($0).tag($0) }
            }
        }
        if !UIProviderSetupState.needsCurrentList(preset) {
            // Onboarding keeps the custom model field (OpenRouter's note says to type any id) but leaves out
            // the list refresh for providers that ship suggestions.
            customModelField
        }
        if showsRefreshModels {
            refreshModelsRow
        }
    }

    private var customModelField: some View {
        LabeledContent(l10n.tr("provider.ui.custom_model")) {
            HStack(spacing: 8) {
                TextField(l10n.tr("provider.ui.custom_model"), text: $state.customModel, prompt: Text(l10n.tr("provider.ui.custom_model_placeholder")))
                    .labelsHidden()
                    .multilineTextAlignment(.leading)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(useCustomModel)
                Button(l10n.tr("provider.ui.use"), action: useCustomModel)
                    .disabled(state.customModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
    }

    @ViewBuilder
    private var refreshModelsRow: some View {
        if UIProviderSetupState.needsCurrentList(preset) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 10) {
                    refreshModelsControls
                    Spacer(minLength: 0)
                }
                localModelStatus
            }
        } else {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                refreshModelsControls
                modelListStatus
                Spacer(minLength: 0)
            }
        }
    }

    @ViewBuilder
    private var refreshModelsControls: some View {
        Button(l10n.tr(state.refreshing ? "provider.ui.refreshing" : "provider.ui.refresh_models"), action: refreshModels)
            .disabled(state.refreshing || !canList)
            .help(canList ? l10n.format("provider.ui.refresh_help", preset.localizedTitle) : l10n.tr("provider.ui.refresh_disabled_help"))
        if state.refreshing {
            ProgressView().controlSize(.small)
                .accessibilityHidden(true)
            Button(l10n.tr("provider.key.cancel")) {
                cancelRefreshModels()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .fixedSize()
        }
    }

    @ViewBuilder
    private var localModelStatus: some View {
        if let listError = state.listError {
            listErrorView(listError)
        } else {
            let availability = state.localModelAvailability(for: preset, settings: settings)
            if case let .serverUnavailable(problem) = availability {
                SettingsFieldError(problem, accessibilityText: l10n.format("provider.a11y.repair_needed", problem))
                    .textSelection(.enabled)
            } else {
                let (text, color, isRepair, selectable) = Self.localStatusDisplay(
                    for: preset,
                    availability: availability,
                    listFailure: state.listFailure,
                    fetchedModelsCount: state.fetchedModels.count
                )
                let label = Text(text)
                    .font(.system(size: 11))
                    .foregroundStyle(color)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel(isRepair ? l10n.format("provider.a11y.repair_needed", text) : text)
                if selectable {
                    label.textSelection(.enabled)
                } else {
                    label
                }
            }
        }
    }

    static func inlineLocalMessage(for preset: ModelPreset, settings: AppSettings, state: UIProviderSetupState) -> String? {
        guard UIProviderSetupState.needsCurrentList(preset) else { return nil }
        if let listError = state.listError { return listError }
        return localStatusDisplay(
            for: preset,
            availability: state.localModelAvailability(for: preset, settings: settings),
            listFailure: state.listFailure,
            fetchedModelsCount: state.fetchedModels.count
        ).text
    }

    private static func localStatusDisplay(
        for preset: ModelPreset,
        availability: LocalModelAvailability,
        listFailure: ModelListingError.Reason?,
        fetchedModelsCount: Int
    ) -> (text: String, color: Color, isRepair: Bool, selectable: Bool) {
        switch availability {
        case .notChecked, .loading:
            return (availability.message(presetID: preset.id) ?? L10n.format("provider.local.not_checked", preset.localizedTitle),
                    .secondary, false, false)
        case let .serverUnavailable(problem):
            return (problem, .red, true, true)
        case .emptyList, .noModelSelected, .modelMissing:
            return (availability.message(presetID: preset.id) ?? L10n.format("provider.local.not_checked", preset.localizedTitle),
                    .uiNotice, true, false)
        case .listed:
            if preset.backend == .openCode {
                return (L10n.format("provider.ui.models_count", String(fetchedModelsCount), preset.localizedTitle),
                        .secondary, false, false)
            }
            let key = preset.id == ModelPreset.ollama.id ? "provider.local.listed.ollama" : "provider.local.listed.lmstudio"
            return (L10n.tr(key), .secondary, false, false)
        case .confirmed:
            return (L10n.tr("provider.local.confirmed"), .secondary, false, false)
        }
    }

    @ViewBuilder
    private func listErrorView(_ error: String) -> some View {
        let isCancelled = error == l10n.tr("provider.ui.refresh_cancelled")
        if isCancelled {
            Text(error)
                .font(.system(size: 11))
                .foregroundStyle(Color.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .accessibilityLabel(error)
        } else {
            SettingsFieldError(error, accessibilityText: l10n.format("provider.a11y.repair_needed", error))
                .textSelection(.enabled)
        }
    }

    @ViewBuilder
    private var modelListStatus: some View {
        if let error = state.listError {
            listErrorView(error)
        } else if !state.fetchedModels.isEmpty {
            Text(l10n.format("provider.ui.models_count", String(state.fetchedModels.count), preset.localizedTitle))
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        } else if !canList {
            let requirement = l10n.tr(settings.needsBaseURL(preset) ? "provider.ui.models_need_url" : "provider.ui.models_need_key")
            Text(requirement)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .accessibilityLabel(l10n.format("provider.a11y.repair_needed", requirement))
        }
    }

    var modelOptions: [String] {
        if UIProviderSetupState.needsCurrentList(preset) {
            guard state.presetID == preset.id,
                  let listServer = state.listServer,
                  listServer == settings.baseURL(for: preset),
                  !state.refreshing,
                  state.listFailure == nil else {
                return []
            }
            var seen = Set<String>()
            return state.fetchedModels.compactMap { raw in
                let candidate = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !candidate.isEmpty else { return nil }
                let key: String
                switch preset.backend {
                case .ollama:
                    key = ModelPreset.ollamaModelKey(candidate)
                case .openCode:
                    let parts = OpenCodeCLI.split(model: candidate)
                    key = "\(parts.providerID)/\(parts.modelID)"
                default:
                    key = candidate
                }
                return seen.insert(key).inserted ? candidate : nil
            }
        }
        var seen = Set<String>()
        return (preset.models + state.fetchedModels + [currentModel]).filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    private func pickerSelection(in options: [String]) -> String {
        UIProviderSetupState.needsCurrentList(preset)
            ? (UIProviderSetupState.listedModel(preset, matching: currentModel, in: options) ?? "")
            : currentModel
    }

    private var modelBinding: Binding<String> {
        Binding(get: { pickerSelection(in: modelOptions) },
                set: { newValue in
                    guard newValue != pickerSelection(in: modelOptions) else { return }
                    selectModel(newValue)
                })
    }

    func selectModel(_ name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        settings.model = ModelChoice.apiID(preset: preset, model: trimmed)
        state.clearTestResult()
    }

    func useCustomModel() {
        selectModel(state.customModel)
        state.customModel = ""
    }

    /// Listing works without a key only where the provider's list is public (an explicit models URL) or
    /// doesn't take an API key (local servers, OpenCode, Codex).
    var canList: Bool {
        !settings.needsBaseURL(preset) && keyProblem == nil && (hasKey || !requiresKey || preset.modelsURL != nil)
    }

    /// Lists the models for the draft (address, typed or allowed key), on request only; writes nothing saved.
    func refreshModels() {
        guard commitBaseURL() else { return }
        state.refreshDraftModels(for: preset, settings: settings, keys: keys) { names in
            // A local server with no model chosen yet: take the first one it serves.
            if currentModel.isEmpty, let first = names.first { selectModel(first) }
        }
    }

    private func cancelRefreshModels() {
        state.cancelModelRefresh()
        AccessibilityNotification.Announcement(l10n.tr("provider.ui.refresh_cancelled")).post()
    }

    // MARK: Screenshots

    private var imageRow: some View {
        Picker(l10n.tr("provider.ui.image_input"), selection: Binding(get: { settings.imageMode(for: preset) },
                                                 set: { settings.setImageMode($0, for: preset) })) {
            ForEach(ProviderImageMode.allCases) { Text($0.displayName).tag($0) }
        }
        .help(preset.isTextOnly(model: currentModel)
              ? l10n.format("provider.ui.image_help_text_only", currentModel)
              : l10n.tr("provider.ui.image_help_auto"))
    }

    // MARK: Test

    private var testRow: some View {
        let isTestingCurrent = state.isTesting(model: currentModel)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Button(l10n.tr(isTestingCurrent ? "provider.ui.testing" : "provider.ui.test_connection"), action: runTest)
                    .disabled(isTestingCurrent || testBlocker != nil)
                if isTestingCurrent {
                    ProgressView().controlSize(.small)
                    Button(l10n.tr("provider.key.cancel")) {
                        cancelTest()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .fixedSize()
                }
                if let blocker = testBlocker, !isTestingCurrent {
                    Text(blocker).font(.system(size: 11)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityLabel(l10n.format("provider.a11y.repair_needed", blocker))
                }
                Spacer(minLength: 0)
            }
            Text(testNotice)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let result = state.testResult(for: currentModel) {
                Label(result.message, systemImage: result.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .font(.system(size: 11.5))
                    .foregroundStyle(result.ok ? Color.green : Color.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                    .accessibilityLabel(result.ok ? result.message : l10n.format("provider.a11y.repair_needed", result.message))
            }
        }
        .onChange(of: state.testResult) { _, newResult in
            guard let newResult, state.testResult(for: currentModel) == newResult else { return }
            AccessibilityNotification.Announcement(newResult.message).post()
        }
    }

    private var testNotice: String {
        if isCodex {
            return l10n.tr("provider.ui.test_note_codex")
        }
        if preset.isLocal && AppSettings.isLoopback(settings.baseURL(for: preset)) {
            return l10n.tr("provider.ui.test_note_local")
        }
        return l10n.tr("provider.ui.test_note")
    }

    private func cancelTest() {
        state.clearTestResult()
        AccessibilityNotification.Announcement(l10n.tr("provider.ui.test_cancelled")).post()
    }

    /// Why the test can't run yet (nothing to test with).
    var testBlocker: String? {
        if let keyProblem { return keyProblem }
        if UIProviderSetupState.needsCurrentList(preset),
           !settings.needsBaseURL(preset),
           (!requiresKey || hasKey),
           let localProblem = state.localModelAvailability(for: preset, settings: settings).message(presetID: preset.id) {
            return localProblem
        }
        return settings.providerSetupProblem(preset, model: currentModel, hasKey: hasKey, includeSettingsLocation: false)
    }

    func runTest() {
        // A key that can't be read or belongs to another address stops here; `testBlocker` says why.
        guard commitBaseURL(), testBlocker == nil else { return }
        state.testDraft(for: preset, settings: settings, keys: keys)
    }
}

extension AppSettings {
    /// One sentence on where the screen goes with this provider, for Settings and onboarding.
    func privacyNote(for preset: ModelPreset) -> String {
        let url = baseURL(for: preset)
        if preset.backend == .openCode {
            return L10n.tr("provider.privacy.opencode")
        }
        if preset.backend == .codex {
            return L10n.tr("provider.privacy.codex")
        }
        if preset.isLocal, Self.isLoopback(url) {
            return L10n.tr("provider.privacy.local")
        }
        let keyNote = preset.isLocal ? "" : L10n.tr("provider.privacy.keychain_prefix")
        let destination: String
        if needsBaseURL(preset) {
            destination = L10n.tr("provider.privacy.dest.entered")
        } else if preset.isLocal {
            // A local preset pointed at another machine: say where the screen really goes.
            destination = L10n.format("provider.privacy.dest.local_server", preset.localizedTitle, Self.hostDescription(url))
        } else {
            destination = preset.makeConfig(model: lastModel(for: preset), systemPrompt: "", baseURL: url).providerName
        }
        let plainHTTP = url.scheme?.lowercased() == "http" && !Self.isLoopback(url) && !needsBaseURL(preset)
        let transport = plainHTTP ? L10n.tr("provider.privacy.http_transport") : ""
        return L10n.format("provider.privacy.body", keyNote, destination, transport)
    }

    /// `host` or `host:port` of a base URL.
    nonisolated static func hostDescription(_ url: URL) -> String {
        let host = url.host ?? url.absoluteString
        return url.port.map { "\(host):\($0)" } ?? host
    }
}
