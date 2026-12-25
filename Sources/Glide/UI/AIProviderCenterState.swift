import AppKit
import Combine
import Foundation
import GlideCore

/// Pending exit/navigation target awaiting confirmation when an AI provider draft has unsaved changes.
enum AIProviderDiscardAction: Equatable {
    case closeWindow
    case switchSection(SettingsSection)
    case navigateAI(SettingsAITarget)
    case backToHub
}

/// Visual status summary for a single provider row in the hub or five-path catalog.
struct AIProviderRowStatus: Equatable {
    let badgeText: String
    let detailText: String
    let tone: SettingsBadgeTone
    let actionTitle: String
    let actionProminent: Bool
}

/// One provider's configuration as a draft edits it, without any secret: the model, the stored address, image input
/// and the Codex reasoning level, or Claude Code's model, effort and path. Equal snapshots of the same provider mean
/// nothing a draft of it edits differs. Taken from saved settings, it is what a draft started from; from a draft,
/// what it would save. nil for an id that names no provider.
struct ProviderConfigSnapshot: Equatable, CustomStringConvertible {
    let model: String
    let baseURL: String
    let imageMode: String
    let effort: String
    let claudePath: String

    @MainActor
    init?(_ settings: AppSettings, providerID id: String) {
        if id == AppSettings.claudeProviderID {
            model = settings.apiPreset == nil ? settings.model : (settings.providerModels[id] ?? "sonnet")
            baseURL = ""
            imageMode = ""
            effort = settings.effort
            claudePath = settings.claudePath
            return
        }
        guard let preset = ModelPreset.preset(id: id) else { return nil }
        let name = settings.apiPreset?.id == id ? ModelChoice.apiModel(for: settings.model) : settings.lastModel(for: preset)
        model = name
        baseURL = settings.providerBaseURLs[id] ?? ""
        imageMode = settings.imageMode(for: preset).rawValue
        effort = preset.backend == .codex ? settings.reasoningEffort(for: ModelChoice.apiID(preset: preset, model: name)) : ""
        claudePath = ""
    }

    /// Leaves the address out: an old one may still hold a user name and password.
    var description: String { "ProviderConfigSnapshot(model: \(model), imageMode: \(imageMode), effort: \(effort))" }
}

/// The Codex account a draft started under, from non-secret marks only: the tracker's account revision and whether it
/// holds a ChatGPT session. Settings and setup take it with their baseline: another account, even one signed in with
/// ChatGPT too, is a change made elsewhere. The first account read (0 to 1) and the user's own sign-in on the revision
/// a sign-out kept for it (`CodexAccountTracker.endAccount`) are the same account, as `UIProviderSetupState` reads it.
struct CodexAccountMark: Equatable {
    let revision: UInt64
    let signedIn: Bool

    /// The tracker's mark now, read without a request.
    @MainActor
    static func current() -> CodexAccountMark {
        let snapshot = CodexAccountTracker.shared.snapshot
        return CodexAccountMark(revision: snapshot.accountRevision, signedIn: snapshot.status == .chatGPT)
    }

    /// Whether `now` is still the account this mark was taken under.
    func continues(to now: CodexAccountMark) -> Bool {
        if revision == now.revision { return signedIn == now.signedIn || !signedIn }
        return revision == 0 && now.revision == 1
    }
}

/// Coordinates the AI Settings hub, five-path catalog, working in-memory draft, and discard confirmation.
/// Owned by `SettingsWindowController` (or `SettingsView` in isolated previews) so window close, section
/// switching, and bar re-entry share a single guard without premature writes to `AppSettings`.
@MainActor
final class AIProviderCenterState: ObservableObject {
    let liveSettings: AppSettings
    let keys: APIKeyStore
    let claude: UIClaudeStatusModel
    let providerState: UIProviderSetupState
    /// Read on every use (`codexStatus`), never kept: a status read before the user went to the browser or a terminal
    /// says nothing about the account there is now.
    private let codexStatusProvider: @MainActor () -> CodexAccountStatus?
    /// Codex's account mark (no secret): another account, even one also signed in with ChatGPT, is a change saved
    /// elsewhere for a Codex draft (`hasConflictingSavedChange`).
    private let codexAccount: @MainActor () -> CodexAccountMark

    @Published private(set) var draftSettings: AppSettings
    @Published private(set) var inspectedProviderID: String?
    @Published var isCatalogExpanded: Bool
    @Published var focusedPath: ProviderCatalogPath?
    @Published var scrollToLimitCounter: UInt64 = 0
    @Published var pendingDiscardAction: AIProviderDiscardAction?
    /// Why the last save or use stopped, in the interface language of now: a language change shows it again in the
    /// new one without a restart. nil after a success, a discard or another provider.
    var saveError: String? {
        switch saveFailure {
        case nil: return nil
        case let .text(key)?: return L10n.tr(key)
        case let .issue(issue, _)?: return issue.message
        case let .blocker(message)?: return message
        }
    }
    @Published private var saveFailure: SaveFailure?
    /// Codex's account status as it is now, read again on every use (readiness, the banner's click, a save). The
    /// views redraw on Codex's notice and on the return to the app (`refreshCodexStatus`).
    var codexStatus: CodexAccountStatus? { codexStatusProvider() }
    @Published private(set) var revision: UInt64 = 0

    var onCloseWindow: (() -> Void)?
    var onSwitchSection: ((SettingsSection) -> Void)?

    /// Bound once in `init`: live settings, provider setup, key store, Claude status and Codex notifications.
    private var stableSubscriptions: Set<AnyCancellable> = []
    /// Rebound whenever `draftSettings` is replaced, so they always follow the current draft instance.
    private var draftSubscriptions: Set<AnyCancellable> = []
    private var isInternalSync = false
    /// The inspected provider's saved configuration when the draft was last built from the saved settings: what
    /// `hasUnsavedChanges` compares the draft with, and what a save checks the saved settings against.
    private var baseline: ProviderConfigSnapshot?
    /// Codex's account when `baseline` was taken (nil: not inspecting Codex).
    private var baselineCodexAccount: CodexAccountMark?
    /// `AppSettings.modelSelectionGeneration` of an in-flight quick selection started from Settings.
    private(set) var ownedModelSelectionGeneration: UInt64?

    /// What a save or use stopped on, kept so the message follows the interface language.
    private enum SaveFailure {
        /// A message of its own (`L10n` key).
        case text(String)
        /// What `draftCommitIssue(activating:)` found; asked again on a language change.
        case issue(ProviderDraftIssue, activating: Bool)
        /// What `activationBlockerMessage` found; asked again on a language change.
        case blocker(String)
    }

    /// - Parameters:
    ///   - codexAccount: nil = `CodexAccountMark.current()`.
    ///   - notifications: where Codex's account notice and the app's return to the foreground come from.
    init(
        liveSettings: AppSettings,
        keys: APIKeyStore,
        claude: UIClaudeStatusModel,
        providerState: UIProviderSetupState? = nil,
        codexStatusProvider: (@MainActor () -> CodexAccountStatus?)? = nil,
        codexAccount: (@MainActor () -> CodexAccountMark)? = nil,
        notifications: NotificationCenter = .default
    ) {
        let resolvedProviderState = providerState ?? UIProviderSetupState()
        let resolvedCodexStatus = codexStatusProvider ?? { CodexAccountTracker.shared.snapshot.status }

        self.liveSettings = liveSettings
        self.keys = keys
        self.claude = claude
        self.providerState = resolvedProviderState
        self.codexStatusProvider = resolvedCodexStatus
        self.codexAccount = codexAccount ?? { CodexAccountMark.current() }
        self.draftSettings = AppSettings.makeInMemoryDraft(copying: liveSettings)
        self.isCatalogExpanded = !liveSettings.isAIActivated

        resolvedProviderState.observeKeyStore(keys)
        observeStableChanges(notifications: notifications)
        observeDraftChanges()

        // A path typed waits for Re-check: only the saved one is checked without asking.
        claude.currentPath = { [weak self] in self?.draftSettings.claudePath ?? "" }
        claude.mayCheckWithoutAsking = { [weak self] path in
            guard let self else { return false }
            return UIClaudeStatusModel.normalized(path) == UIClaudeStatusModel.normalized(self.liveSettings.claudePath)
        }
        claude.pathDidChange()
    }

    private func observeDraftChanges() {
        // The test and the model list follow the draft instance being edited (replaced on every rebuild).
        providerState.observeDraft(draftSettings)

        // Keep `inspectedProviderID` aligned if an embedded view (such as `codexAuthRow` -> OpenAI API)
        // switches provider on `draftSettings`.
        draftSettings.$model
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                if !self.isInternalSync,
                   let current = self.inspectedProviderID,
                   self.draftSettings.providerID != current {
                    let nextID = self.draftSettings.providerID
                    self.inspectedProviderID = nextID
                    self.takeBaseline(for: nextID)
                    self.saveFailure = nil
                    if let preset = ModelPreset.preset(id: nextID), self.providerState.presetID != preset.id {
                        self.providerState.reset(for: preset, settings: self.draftSettings)
                    }
                }
                self.revision &+= 1
            }
            .store(in: &draftSubscriptions)

        Publishers.MergeMany(
            draftSettings.$providerBaseURLs.map { _ in () }.eraseToAnyPublisher(),
            draftSettings.$providerImageModes.map { _ in () }.eraseToAnyPublisher(),
            draftSettings.$effort.map { _ in () }.eraseToAnyPublisher(),
            draftSettings.$codexEfforts.map { _ in () }.eraseToAnyPublisher(),
            draftSettings.$claudePath.map { _ in () }.eraseToAnyPublisher()
        )
        .receive(on: DispatchQueue.main)
        .sink { [weak self] in
            self?.revision &+= 1
        }
        .store(in: &draftSubscriptions)
    }

    private func observeStableChanges(notifications: NotificationCenter) {
        // Everything the editor state publishes (drafts, list, test, account) in one subscription; the rows and the
        // detail read it again after the change is stored (the next turn of the main queue). Nothing is scanned here.
        Publishers.MergeMany(
            providerState.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
            keys.$revision.map { _ in () }.eraseToAnyPublisher(),
            claude.$status.map { _ in () }.eraseToAnyPublisher(),
            claude.$isChecking.map { _ in () }.eraseToAnyPublisher(),
            // Hidden, saved or restored elsewhere (the other bar, another window): the rows change, no draft does.
            liveSettings.providerListChanges
        )
        .receive(on: DispatchQueue.main)
        .sink { [weak self] in
            self?.revision &+= 1
        }
        .store(in: &stableSubscriptions)

        // Another interface language without a restart: the rows read it on their own; a stop message is said again
        // in the new language, about the draft as it is now.
        AppLocalization.shared.$revision
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.relocalizeSaveFailure()
            }
            .store(in: &stableSubscriptions)

        // `@Published` replays its current value to every new subscriber. That replay is not a live change,
        // so each publisher skips it; only later writes to `liveSettings` may refresh a clean draft.
        Publishers.MergeMany(
            liveSettings.$model.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            liveSettings.$aiActivationState.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            liveSettings.$providerBaseURLs.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            liveSettings.$providerImageModes.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            liveSettings.$providerModels.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            liveSettings.$effort.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            liveSettings.$codexEfforts.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            liveSettings.$claudePath.dropFirst().map { _ in () }.eraseToAnyPublisher()
        )
        .receive(on: DispatchQueue.main)
        .sink { [weak self] in
            guard let self else { return }
            self.followSavedSettings()
            self.revision &+= 1
        }
        .store(in: &stableSubscriptions)

        // Codex's notice of another account, and the return to the app (a sign-in or another account in a terminal
        // or the browser meanwhile): the status is read again, a list or test of the earlier account no longer
        // counts, and a clean Codex draft follows the account there is now. Nothing is checked, listed or tested.
        Publishers.Merge(
            notifications.publisher(for: CodexAccountTracker.didChange),
            notifications.publisher(for: NSApplication.didBecomeActiveNotification)
        )
        .receive(on: DispatchQueue.main)
        .sink { [weak self] _ in
            guard let self else { return }
            self.providerState.revalidateAccount()
            self.refreshCodexStatus()
            if self.hasConflictingSavedChange { self.followSavedSettings() }
        }
        .store(in: &stableSubscriptions)
    }

    /// Redraws what shows Codex's status (read again then, `codexStatus`).
    func refreshCodexStatus() {
        revision &+= 1
    }

    private func relocalizeSaveFailure() {
        switch saveFailure {
        case let .issue(_, activating)?:
            if let fresh = draftCommitIssue(activating: activating) { saveFailure = .issue(fresh, activating: activating) }
        case .blocker?:
            if let fresh = activationBlockerMessage() { saveFailure = .blocker(fresh) }
        case .text?, nil:
            break
        }
        revision &+= 1
    }

    /// The baseline of `id` and, for Codex, the account it belongs to.
    private func takeBaseline(for id: String?) {
        baseline = id.flatMap { ProviderConfigSnapshot(liveSettings, providerID: $0) }
        baselineCodexAccount = id.flatMap { ModelPreset.preset(id: $0) }?.backend == .codex ? codexAccount() : nil
    }

    /// Whether Codex's account is, or may be, another one than the baseline's (`CodexAccountMark.continues`).
    private var codexAccountChangedSinceBaseline: Bool {
        guard let before = baselineCodexAccount else { return false }
        return !before.continues(to: codexAccount())
    }

    // MARK: - Catalog & Connections Lists

    var activeEntry: ProviderCatalogEntry? {
        guard liveSettings.isAIActivated else { return nil }
        return ProviderCatalog.entry(id: liveSettings.providerID)
    }

    /// The list of connections below the active one: what `AppSettings.connectionEvidence` lists, from exactly what
    /// both bars' menus read (saved state and `cliInstallCheck`'s files), in catalog order, without the active provider
    /// and without hidden ones. No server is asked and no CLI process runs. A check run in this window (Claude Code's
    /// session) shows in its row and editor, never adds a provider to the list here alone.
    var otherConnectionEntries: [ProviderCatalogEntry] {
        ProviderCatalog.entries.filter { entry in
            guard let evidence = liveSettings.connectionEvidence(for: entry.id, keys: keys) else { return false }
            return evidence != .active
        }
    }

    /// "Hide from list" on a row of the list of connections, checked again on the click: only a provider the list
    /// shows now, inactive (the bar may have activated it meanwhile), not being edited here and not used by a running
    /// task. Its key, address, models and session stay; the full catalog still shows it, with Restore. Hidden from
    /// both bars too (`AppSettings.modelMenuSections`). False, changing nothing, when it can't be hidden now.
    @discardableResult
    func hideProvider(_ id: String) -> Bool {
        defer { revision &+= 1 }
        guard inspectedProviderID != id, let evidence = liveSettings.connectionEvidence(for: id, keys: keys), evidence != .active else { return false }
        return liveSettings.hideProvider(id)
    }

    /// "Restore" in the catalog: the hidden provider is listed again (also in both bars), without activating it,
    /// saving a draft or recording a save. Nothing happens for one that isn't hidden (any more).
    func restoreProvider(_ id: String) {
        guard liveSettings.isProviderHidden(id) else { return }
        liveSettings.restoreProvider(id)
        revision &+= 1
    }

    /// A row of the list of connections or of the catalog. Configuration, session and test stay apart: a saved
    /// configuration says "configured" (complete data, not that it works), a program found "detected", a model only
    /// remembered from 0.5.1 "used earlier, unchecked"; only a current positive check of Claude Code's or ChatGPT's
    /// session says it is signed in. A hidden inactive provider (catalog only) says so.
    func rowStatus(for entry: ProviderCatalogEntry) -> AIProviderRowStatus {
        let isActive = liveSettings.isActiveProvider(entry.id)
        let preset = entry.preset
        let modelName = preset.map { isActive ? ModelChoice.apiModel(for: liveSettings.model) : liveSettings.lastModel(for: $0) }
        let detail = rowDetail(for: entry, isActive: isActive, modelName: modelName)

        if !isActive, liveSettings.isProviderHidden(entry.id) {
            return row("provider.status.hidden", .neutral, detail)
        }
        if entry.isClaude {
            if let status = claude.status(for: liveSettings.claudePath) {
                if !status.isInstalled { return row("settings.claude.not_installed", .warning, detail, prominent: isActive) }
                if !status.loggedIn { return row("settings.claude.not_signed_in", .warning, detail, prominent: isActive) }
                return row(isActive ? "provider.status.active" : "provider.status.ready", .positive, detail, prominent: isActive)
            }
            if isActive { return row("provider.status.active", .accent, detail, prominent: true) }
            return uncheckedRowStatus(for: entry.id, detail: entry.localizedSummary)
        }
        guard let preset, let modelName else { return row("provider.status.not_configured", .neutral, entry.localizedSummary) }

        if preset.backend == .codex {
            if let status = codexStatus {
                if status == .chatGPT {
                    return row(isActive ? "provider.status.active" : "codex.status.chatgpt", .positive, detail, prominent: isActive)
                }
                return row(text: CodexAccountDisplay.status(status).title, .warning, detail, prominent: true)
            }
            if isActive { return row("codex.status.check", .warning, detail, prominent: true) }
            return uncheckedRowStatus(for: preset.id, detail: detail)
        }
        if preset.backend == .openCode {
            if isActive { return row("provider.status.active", .accent, detail, prominent: true) }
            return uncheckedRowStatus(for: preset.id, detail: detail)
        }

        // A key that can't be read or belongs to another address blocks every request, also to a local server (LM
        // Studio keeps one): repair first, nothing is tried.
        let keyStatus = preset.usesSavedKey ? keys.status(for: preset.id, address: liveSettings.keyAddress(for: preset)) : .absent
        if keyStatus.blocksRequests { return row("provider.status.key_attention", .warning, detail, prominent: true) }
        let evidence: ProviderEvidence? = isActive ? .active : liveSettings.connectionEvidence(for: preset.id, keys: keys)
        // Only remembered from 0.5.1, with no key, address or save: said so, not what it would still need.
        if evidence == .previouslyUsed { return row("provider.status.used_unchecked", .neutral, detail) }
        let missingTone: SettingsBadgeTone = isActive ? .warning : .neutral
        let hasModel = !modelName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if preset.isLocal, evidence == nil { return row("provider.status.local", .neutral, detail) }

        if liveSettings.needsBaseURL(preset) { return row("provider.status.needs_url", missingTone, detail, prominent: isActive) }
        // Also a local server at an address that isn't this Mac's (`requiresAPIKey`).
        if liveSettings.requiresAPIKey(preset) && keyStatus == .absent {
            return row("provider.status.needs_key", missingTone, detail, prominent: isActive)
        }
        if !hasModel { return row("provider.status.needs_model", isActive || !preset.isLocal ? .warning : .neutral, detail, prominent: isActive) }
        if isActive { return row("provider.status.active", .positive, detail, prominent: true) }
        if evidence == .configured { return row("provider.status.configured", .positive, detail) }
        return row("provider.status.not_configured", .neutral, detail)
    }

    /// An inactive provider whose session nothing checked now: what the list of connections knows of it, never ready
    /// on that alone.
    private func uncheckedRowStatus(for id: String, detail: String) -> AIProviderRowStatus {
        switch liveSettings.connectionEvidence(for: id, keys: keys) {
        case .configured?: return row("provider.status.configured", .neutral, detail)
        case .detected?: return row("provider.status.detected", .neutral, detail)
        case .previouslyUsed?: return row("provider.status.used_unchecked", .neutral, detail)
        case .active?, nil: return row("provider.status.not_checked", .neutral, detail)
        }
    }

    /// The model (the one in use, else the one remembered) and the provider's summary.
    private func rowDetail(for entry: ProviderCatalogEntry, isActive: Bool, modelName: String?) -> String {
        guard let preset = entry.preset else {
            let claudeModel = isActive ? liveSettings.model : (liveSettings.providerModels[AppSettings.claudeProviderID] ?? "sonnet")
            return "\(ModelChoice.named(claudeModel).displayName) · \(entry.localizedSummary)"
        }
        guard let modelName, !modelName.isEmpty else { return entry.localizedSummary }
        return "\(ModelChoice.shortName(model: modelName, preset: preset)) · \(entry.localizedSummary)"
    }

    private func row(_ key: String, _ tone: SettingsBadgeTone, _ detail: String, prominent: Bool = false) -> AIProviderRowStatus {
        row(text: L10n.tr(key), tone, detail, prominent: prominent)
    }

    private func row(text: String, _ tone: SettingsBadgeTone, _ detail: String, prominent: Bool = false) -> AIProviderRowStatus {
        AIProviderRowStatus(badgeText: text, detailText: detail, tone: tone,
                            actionTitle: L10n.tr("provider.center.action.configure"), actionProminent: prominent)
    }

    // MARK: - Draft State

    var hasUnsavedChanges: Bool {
        guard let id = inspectedProviderID else { return false }
        if providerState.hasPendingKeyChange { return true }
        if !providerState.customModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return true }

        // Compared with what the draft started from, not with the saved settings as they are now: a change saved
        // elsewhere (setup, the bar, another window) is no edit of this draft.
        guard let base = baseline ?? ProviderConfigSnapshot(liveSettings, providerID: id),
              let draft = ProviderConfigSnapshot(draftSettings, providerID: id) else { return false }
        if draft != base { return true }
        guard id != AppSettings.claudeProviderID else { return false }
        return providerState.baseURLDraft.trimmingCharacters(in: .whitespacesAndNewlines) != base.baseURL
    }

    /// Whether the inspected provider was saved elsewhere (setup, the bar, another window) after the draft started
    /// from it, or, for Codex, another account signed in (also one with ChatGPT again). Read from the saved settings
    /// and the account themselves: it holds before their notice reaches the main queue.
    var hasConflictingSavedChange: Bool {
        guard let id = inspectedProviderID, let baseline else { return false }
        return ProviderConfigSnapshot(liveSettings, providerID: id) != baseline || codexAccountChangedSinceBaseline
    }

    /// Stops a save, before anything is written, when the provider changed elsewhere since the draft started: the
    /// saved values are never replaced by the older ones still in the draft. Edits stay in the draft as they are; a
    /// draft without edits takes the saved values now, so what is shown is what a retry would save.
    private func refuseSaveIfChangedElsewhere() -> Bool {
        guard hasConflictingSavedChange else { return false }
        followSavedSettings()
        saveFailure = .text("provider.detail.changed_elsewhere")
        revision &+= 1
        return true
    }

    var isInspectingActiveProvider: Bool {
        guard let id = inspectedProviderID else { return false }
        return liveSettings.isActiveProvider(id)
    }

    var inspectedEntry: ProviderCatalogEntry? {
        inspectedProviderID.flatMap { ProviderCatalog.entry(id: $0) }
    }

    var inspectedDraftModelName: String {
        guard let id = inspectedProviderID else { return "" }
        if id == AppSettings.claudeProviderID {
            return ModelChoice.named(draftSettings.model).displayName
        }
        guard let preset = ModelPreset.preset(id: id) else { return "" }
        let raw = draftSettings.apiPreset?.id == id
            ? ModelChoice.apiModel(for: draftSettings.model)
            : draftSettings.lastModel(for: preset)
        return raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var inspectedImageSupport: AIImageSupportSummary? {
        guard let id = inspectedProviderID else { return nil }
        if id == AppSettings.claudeProviderID {
            return AIImageSupportSummary.evaluate(providerID: id, modelName: draftSettings.model, imageModeRaw: "automatic")
        }
        guard let preset = ModelPreset.preset(id: id) else { return nil }
        return AIImageSupportSummary.evaluate(
            providerID: id,
            modelName: inspectedDraftModelName,
            imageModeRaw: draftSettings.imageMode(for: preset).rawValue
        )
    }

    var hasValidDraftBaseURL: Bool {
        guard let id = inspectedProviderID, let preset = ModelPreset.preset(id: id), preset.allowsCustomBaseURL else {
            return true
        }
        let typed = providerState.baseURLDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        return typed.isEmpty || AppSettings.parseBaseURL(typed) != nil
    }

    var canActivateInspectedProvider: Bool {
        guard let id = inspectedProviderID else { return false }
        guard hasValidDraftBaseURL else { return false }
        if id == AppSettings.claudeProviderID {
            return isDraftClaudeReady
        }
        let candidate = draftSettingsForActivationCheck(providerID: id)
        guard localModelIssue(candidate, providerID: id) == nil else { return false }
        if let preset = candidate.apiPreset, preset.id == id, preset.usesSavedKey {
            // The key the draft will have (typed, removed or allowed here), not only the saved one.
            return providerState.draftSetupProblem(for: preset, settings: candidate, keys: keys, menubarHint: true) == nil
        }
        return SettingsAISectionView.canExplicitlyActivate(
            settings: candidate,
            keys: keys,
            claudeReady: isDraftClaudeReady,
            codexStatus: codexStatus,
            localModelListed: true
        )
    }

    /// A finished check of the draft's own path found Claude Code installed and signed in.
    var isDraftClaudeReady: Bool {
        draftSettings.apiPreset == nil && claude.isReady(for: draftSettings.claudePath)
    }

    private var draftClaudeBlocker: String? {
        guard !isDraftClaudeReady else { return nil }
        if claude.isChecking { return L10n.tr("settings.claude.checking") }
        guard let status = claude.status(for: draftSettings.claudePath) else {
            return L10n.tr("settings.claude.not_checked")
        }
        return L10n.tr(status.isInstalled ? "app.hint.claude_signed_out" : "app.hint.claude_missing")
    }

    /// Why a local server's or OpenCode's model in `candidate` can't be used yet (`UIProviderSetupState.localActivationIssue`).
    private func localModelIssue(_ candidate: AppSettings, providerID id: String) -> ProviderDraftIssue? {
        guard let preset = ModelPreset.preset(id: id) else { return nil }
        return providerState.localActivationIssue(for: preset, settings: candidate, saved: liveSettings)
    }

    /// Whether the main action of the inspected provider may run: "Use model", or "Save and use" for the active
    /// one. Like `canActivateInspectedProvider`, except that the active provider's key may be removed: it stays
    /// selected, and the bar then offers to enter a key before anything is sent.
    var canCommitInspectedProvider: Bool {
        if canActivateInspectedProvider { return true }
        guard isInspectingActiveProvider, providerState.stagedKeyDecision == .remove, hasValidDraftBaseURL,
              let id = inspectedProviderID, let preset = ModelPreset.preset(id: id) else { return false }
        let candidate = draftSettingsForActivationCheck(providerID: id)
        guard localModelIssue(candidate, providerID: id) == nil else { return false }
        return candidate.providerSetupProblem(preset, model: ModelChoice.apiModel(for: candidate.model), hasKey: true) == nil
    }

    /// Why the inspected draft can't be saved as it is now (address change without a key decision, a running task,
    /// an address that isn't one…); nil when it can. Checked again by every save.
    var draftCommitIssue: ProviderDraftIssue? { draftCommitIssue(activating: isInspectingActiveProvider) }

    /// `draftCommitIssue` for Save (`activating == false`) or for using the model.
    func draftCommitIssue(activating: Bool) -> ProviderDraftIssue? {
        guard let id = inspectedProviderID, let preset = ModelPreset.preset(id: id) else { return nil }
        let savedModel = liveSettings.apiPreset?.id == id
            ? ModelChoice.apiModel(for: liveSettings.model)
            : liveSettings.lastModel(for: preset)
        return providerState.commitIssue(for: preset, settings: draftSettingsForActivationCheck(providerID: id),
                                         savedAddress: liveSettings.keyAddress(for: preset), savedModel: savedModel,
                                         keys: keys, activating: activating, saved: liveSettings,
                                         isInUse: liveSettings.isConnectionInUse)
    }

    private func draftSettingsForActivationCheck(providerID: String) -> AppSettings {
        guard let preset = ModelPreset.preset(id: providerID), preset.allowsCustomBaseURL else {
            return draftSettings
        }
        let typed = providerState.baseURLDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (draftSettings.providerBaseURLs[providerID] ?? "") != typed else {
            return draftSettings
        }
        let copy = AppSettings.makeInMemoryDraft(copying: draftSettings)
        _ = copy.setBaseURL(typed, for: preset)
        return copy
    }

    private func activationBlockerMessage() -> String? {
        guard let id = inspectedProviderID else { return nil }
        if !hasValidDraftBaseURL {
            return L10n.tr("provider.ui.base_url_error")
        }
        if id == AppSettings.claudeProviderID {
            return draftClaudeBlocker ?? L10n.tr("app.hint.claude_signed_out")
        }
        let candidate = draftSettingsForActivationCheck(providerID: id)
        if let issue = localModelIssue(candidate, providerID: id) {
            return issue.message
        }
        if let preset = candidate.apiPreset, preset.id == id, preset.usesSavedKey {
            return providerState.draftSetupProblem(for: preset, settings: candidate, keys: keys, menubarHint: true)
        }
        if let problem = candidate.setupProblem(forModel: candidate.model, keys: keys) {
            return problem
        }
        if let preset = ModelPreset.preset(id: id), preset.backend == .codex {
            let status = codexStatus
            if status != .chatGPT { return status.map { CodexAccountDisplay.status($0).title } ?? L10n.tr("codex.status.not_checked") }
        }
        return nil
    }

    // MARK: - Inspection & Navigation

    func setDraftClaudeModel(_ model: String) {
        guard inspectedProviderID == AppSettings.claudeProviderID else { return }
        if draftSettings.model != model {
            draftSettings.model = model
            revision &+= 1
        }
    }

    func setDraftClaudePath(_ path: String) {
        guard inspectedProviderID == AppSettings.claudeProviderID else { return }
        if draftSettings.claudePath != path {
            draftSettings.claudePath = path
            claude.pathDidChange() // Nothing runs for the new path until Re-check.
            revision &+= 1
        }
    }

    func setDraftEffort(_ level: String) {
        guard inspectedProviderID != nil else { return }
        if draftSettings.selectedEffort != level {
            draftSettings.selectedEffort = level
            revision &+= 1
        }
    }

    func inspectProvider(_ id: String) {
        guard ProviderCatalog.entry(id: id) != nil else { return }
        if inspectedProviderID == id { return }
        if hasUnsavedChanges {
            pendingDiscardAction = .navigateAI(.provider(id))
            return
        }
        applyInspectProvider(id)
    }

    private func applyInspectProvider(_ id: String) {
        saveFailure = nil
        syncDraftFromLiveSettings(preservingInspectedProvider: false)
        isInternalSync = true
        defer { isInternalSync = false }

        inspectedProviderID = id
        cancelOwnedModelSelection()
        // A check from the previous card never answers into this one.
        claude.cancelCheck()
        if id == AppSettings.claudeProviderID {
            draftSettings.selectProvider(AppSettings.claudeProviderID)
            if liveSettings.apiPreset == nil {
                draftSettings.model = liveSettings.model
            }
            providerState.cancelPendingOperations()
            // Entering the card checks the saved path afresh: an older result never activates.
            claude.recheck()
        } else if let preset = ModelPreset.preset(id: id) {
            draftSettings.selectProvider(id)
            if liveSettings.apiPreset?.id == id {
                draftSettings.model = liveSettings.model
            }
            providerState.reset(for: preset, settings: draftSettings)
        }
        takeBaseline(for: id)
        revision &+= 1
    }

    func requestBackToHub() {
        if hasUnsavedChanges {
            pendingDiscardAction = .backToHub
            return
        }
        discardToHub()
    }

    /// Navigation asked for from outside the window (the bars' menus, a setup hint). With unsaved changes it asks
    /// first (`.navigateAI`), also for the provider being edited: Keep editing leaves the draft and its typed key as
    /// they are, Discard drops them and opens the provider as saved now. Without changes, the same provider stays
    /// open and takes what was saved elsewhere meanwhile.
    func requestNavigation(to target: SettingsAITarget) {
        if case let .provider(id) = target, inspectedProviderID == id, !hasUnsavedChanges {
            saveFailure = nil
            if hasConflictingSavedChange { followSavedSettings() }
            revision &+= 1
            return
        }
        if hasUnsavedChanges {
            pendingDiscardAction = .navigateAI(target)
            return
        }
        applyNavigation(target)
    }

    @discardableResult
    func requestSectionSwitch(to section: SettingsSection, currentlyInAI: Bool, onProceed: (SettingsSection) -> Void) -> Bool {
        if currentlyInAI && section != .ai && hasUnsavedChanges {
            pendingDiscardAction = .switchSection(section)
            return false
        }
        if currentlyInAI && section != .ai {
            discardDraft(keepInspected: false)
            claude.reset()
        }
        onProceed(section)
        return true
    }

    @discardableResult
    func requestWindowClose(onClose: () -> Void) -> Bool {
        if hasUnsavedChanges {
            pendingDiscardAction = .closeWindow
            return false
        }
        cleanupOnWindowClose()
        onClose()
        return true
    }

    func requestDiscard(_ action: AIProviderDiscardAction) {
        pendingDiscardAction = action
    }

    func confirmDiscard() {
        guard let action = pendingDiscardAction else { return }
        pendingDiscardAction = nil
        switch action {
        case .closeWindow:
            cleanupOnWindowClose()
            onCloseWindow?()
        case .switchSection(let section):
            discardDraft(keepInspected: false)
            claude.reset()
            onSwitchSection?(section)
        case .navigateAI(let target):
            discardDraft(keepInspected: false)
            applyNavigation(target)
        case .backToHub:
            discardToHub()
        }
    }

    func cancelDiscard() {
        pendingDiscardAction = nil
    }

    func cleanupOnWindowClose() {
        pendingDiscardAction = nil
        cancelOwnedModelSelection()
        discardDraft(keepInspected: false)
        claude.reset() // The window may stay in memory.
    }

    func requestModelSelection(_ id: String, completion: @escaping @MainActor (String?) -> Void) {
        ownedModelSelectionGeneration = nil
        liveSettings.requestModelSelection(id, keys: keys) { [weak self] problem in
            self?.ownedModelSelectionGeneration = nil
            completion(problem)
        }
        if liveSettings.checkingModelID != nil {
            ownedModelSelectionGeneration = liveSettings.modelSelectionGeneration
        }
    }

    func cancelOwnedModelSelection() {
        guard let owned = ownedModelSelectionGeneration else { return }
        ownedModelSelectionGeneration = nil
        if liveSettings.checkingModelID != nil, liveSettings.modelSelectionGeneration == owned {
            liveSettings.cancelModelSelection()
        }
    }

    func cancelCurrentModelSelection() {
        ownedModelSelectionGeneration = nil
        liveSettings.cancelModelSelection()
    }

    func focusCatalogPath(_ path: ProviderCatalogPath) {
        isCatalogExpanded = true
        focusedPath = path
    }

    private func applyNavigation(_ target: SettingsAITarget) {
        switch target {
        case .overview:
            discardToHub()
        case .catalog:
            discardToHub()
            isCatalogExpanded = true
            focusedPath = nil
        case .connections:
            discardToHub()
            isCatalogExpanded = false
            focusedPath = nil
        case .limit:
            discardToHub()
            scrollToLimitCounter &+= 1
        case .provider(let id):
            applyInspectProvider(id)
        }
    }

    private func discardToHub() {
        discardDraft(keepInspected: false)
        focusedPath = nil
    }

    private func discardDraft(keepInspected: Bool) {
        saveFailure = nil
        providerState.cancelPendingOperations()
        claude.cancelCheck()
        syncDraftFromLiveSettings(preservingInspectedProvider: keepInspected)
        if !keepInspected {
            inspectedProviderID = nil
        } else if let id = inspectedProviderID, let preset = ModelPreset.preset(id: id) {
            providerState.reset(for: preset, settings: draftSettings)
        }
        revision &+= 1
    }

    private func syncDraftFromLiveSettings(preservingInspectedProvider: Bool) {
        isInternalSync = true
        defer { isInternalSync = false }

        let targetID = preservingInspectedProvider ? inspectedProviderID : nil
        draftSettings = AppSettings.makeInMemoryDraft(copying: liveSettings)
        if let targetID {
            draftSettings.selectProvider(targetID)
            if liveSettings.providerID == targetID {
                draftSettings.model = liveSettings.model
            }
        }
        takeBaseline(for: targetID)
        observeDraftChangesAfterRebuild()
        claude.pathDidChange()
    }

    /// A change saved elsewhere (setup, the bar, another window) while nothing is edited here: the draft takes it,
    /// the address field included, without a prompt and without writing anything. Another address of the inspected
    /// provider drops its model list and test; another model or option only the test; any other change keeps both.
    /// A draft with edits is left as it is: a save then stops at `refuseSaveIfChangedElsewhere`.
    private func followSavedSettings() {
        guard !hasUnsavedChanges else { return }
        let before = baseline
        syncDraftFromLiveSettings(preservingInspectedProvider: true)
        guard let id = inspectedProviderID, id != AppSettings.claudeProviderID, let preset = ModelPreset.preset(id: id),
              let before, let after = baseline, before != after else { return }
        if before.baseURL != after.baseURL {
            providerState.reset(for: preset, settings: draftSettings)
        } else {
            providerState.modelOptionsChanged()
        }
    }

    private func observeDraftChangesAfterRebuild() {
        // Rebind only draft-specific subscriptions to the newly replaced `draftSettings` instance. Stable
        // subscriptions stay bound, so a rebuild never resubscribes to `liveSettings` and cannot re-trigger itself.
        draftSubscriptions.removeAll()
        observeDraftChanges()
    }

    // MARK: - Save & Activate

    /// Saves changed configuration fields for the inspected provider without activating or switching the live model.
    @discardableResult
    func saveConfiguration() -> Bool {
        guard let id = inspectedProviderID else { return false }
        guard !liveSettings.isConnectionInUse(id) else {
            saveFailure = .text("provider.key.in_use")
            return false
        }
        // A list or test of an account that signed out or changed meanwhile no longer counts, even unannounced.
        providerState.revalidateAccount()
        // Before the draft is touched (the typed model id, the address) and before any write.
        if refuseSaveIfChangedElsewhere() { return false }
        saveFailure = nil
        // Before the typed model id is taken: after a refused key (401/403) it can't be saved either.
        if let issue = draftCommitIssue(activating: false) {
            saveFailure = .issue(issue, activating: false)
            return false
        }
        // Activated meanwhile (the bar, the same model): saving the service in use is "Save and use", with its
        // readiness checks. Refused before the draft or any setting changes, never turned into an activation.
        guard !isInspectingActiveProvider else {
            saveFailure = .text("provider.detail.changed_elsewhere")
            revision &+= 1
            return false
        }
        guard commitCustomModelIfNeeded() else { return false }
        guard hasValidDraftBaseURL else {
            saveFailure = .text("provider.ui.base_url_error")
            return false
        }
        guard commitChangedFields(for: id, activating: false) else { return false }
        // Every step went through: a saved connection, listed again if it was hidden (both bars too).
        liveSettings.markProviderSaved(id)
        syncDraftFromLiveSettings(preservingInspectedProvider: true)
        if let preset = ModelPreset.preset(id: id) {
            providerState.reset(for: preset, settings: draftSettings)
        }
        saveFailure = nil
        revision &+= 1
        return true
    }

    /// Saves changed fields and activates the inspected provider's model.
    @discardableResult
    func saveAndActivate() -> Bool {
        guard let id = inspectedProviderID else { return false }
        guard !liveSettings.isConnectionInUse(liveSettings.providerID),
              !liveSettings.isConnectionInUse(id) else {
            saveFailure = .text("provider.key.in_use")
            return false
        }
        if refuseActivationWhileBusy() { return false }
        providerState.revalidateAccount()
        if refuseSaveIfChangedElsewhere() { return false }
        saveFailure = nil
        if let issue = draftCommitIssue(activating: true) {
            saveFailure = .issue(issue, activating: true)
            return false
        }
        guard commitCustomModelIfNeeded() else { return false }
        syncDraftBaseURLIfValid(for: id)
        guard canCommitInspectedProvider else {
            saveFailure = activationBlockerMessage().map { .blocker($0) }
            return false
        }
        // Again with the model id and the address as they are now, right before the first write.
        if let issue = draftCommitIssue(activating: true) {
            saveFailure = .issue(issue, activating: true)
            return false
        }
        if refuseActivationWhileBusy() { return false }
        guard commitChangedFields(for: id, activating: true) else { return false }
        syncDraftFromLiveSettings(preservingInspectedProvider: true)
        if let preset = ModelPreset.preset(id: id) {
            providerState.reset(for: preset, settings: draftSettings)
        }
        saveFailure = nil
        revision &+= 1
        return true
    }

    /// `AppSettings.activationBusyProblem` for "Use model" and "Save and use", before any write (the key included):
    /// true, with the reason shown and the draft kept. Saving an inactive connection doesn't ask.
    private func refuseActivationWhileBusy() -> Bool {
        guard liveSettings.activationBusyProblem() != nil else { return false }
        saveFailure = .text("local_cmd.busy_task")
        revision &+= 1
        return true
    }

    private func syncDraftBaseURLIfValid(for id: String) {
        guard let preset = ModelPreset.preset(id: id), preset.allowsCustomBaseURL, hasValidDraftBaseURL else {
            return
        }
        let typedURL = providerState.baseURLDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        _ = draftSettings.setBaseURL(typedURL, for: preset)
    }

    private func commitCustomModelIfNeeded() -> Bool {
        let typedCustom = providerState.customModel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !typedCustom.isEmpty, let id = inspectedProviderID else { return true }
        if id == AppSettings.claudeProviderID {
            draftSettings.model = typedCustom
        } else if let preset = ModelPreset.preset(id: id) {
            draftSettings.model = ModelChoice.apiID(preset: preset, model: typedCustom)
        }
        providerState.customModel = ""
        return true
    }

    private func commitChangedFields(for id: String, activating: Bool) -> Bool {
        if id == AppSettings.claudeProviderID {
            // Again right before the first write.
            if activating, let blocker = draftClaudeBlocker {
                saveFailure = .blocker(blocker)
                return false
            }
            if draftSettings.effort != liveSettings.effort {
                liveSettings.effort = draftSettings.effort
            }
            if draftSettings.claudePath != liveSettings.claudePath {
                liveSettings.claudePath = draftSettings.claudePath
            }
            if activating {
                guard liveSettings.activateAI(model: draftSettings.model) else {
                    saveFailure = .text("local_cmd.busy_task")
                    return false
                }
            } else {
                liveSettings.setRememberedModel(draftSettings.model, for: AppSettings.claudeProviderID)
            }
            return true
        }

        guard let preset = ModelPreset.preset(id: id) else { return false }
        // The key and its address first, in one Keychain call: a refusal leaves the old pair and every setting.
        if let change = providerState.commitKeyDecision(for: preset, settings: draftSettingsForActivationCheck(providerID: id),
                                                        keys: keys), change != .done {
            saveFailure = .issue(.keyChangeFailed(change), activating: activating)
            return false
        }
        let typedURL = providerState.baseURLDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        if preset.allowsCustomBaseURL {
            guard liveSettings.setBaseURL(typedURL, for: preset) else {
                saveFailure = .text("provider.key.in_use")
                return false
            }
        }
        let draftMode = draftSettings.imageMode(for: preset)
        if liveSettings.imageMode(for: preset) != draftMode {
            liveSettings.setImageMode(draftMode, for: preset)
        }
        let draftModelName = ModelChoice.apiModel(for: draftSettings.model)
        let fullModelID = ModelChoice.apiID(preset: preset, model: draftModelName)
        if preset.backend == .codex {
            let level = draftSettings.reasoningEffort(for: fullModelID)
            if !level.isEmpty && liveSettings.reasoningEffort(for: fullModelID) != level {
                liveSettings.setReasoningEffort(level, for: fullModelID)
            }
        }
        if activating {
            guard liveSettings.activateAI(model: fullModelID) else {
                saveFailure = .text("local_cmd.busy_task")
                return false
            }
        } else {
            liveSettings.setRememberedModel(draftModelName, for: id)
        }
        return true
    }
}
