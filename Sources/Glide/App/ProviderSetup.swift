import Foundation
import GlideCore

extension ModelPreset {
    /// Whether requests carry a key saved in Glide: not for Codex and OpenCode, which have their own sign-in,
    /// nor for Ollama, which takes none.
    var usesSavedKey: Bool { backend == .anthropicAPI || backend == .openAI }
}

extension ModelMenuSection {
    /// Codex without a confirmed ChatGPT session (`AppSettings.modelMenuSections`): no model to pick, the view offers
    /// "Check account" instead and runs that check itself.
    var offersCodexAccountCheck: Bool { id == ModelPreset.codex.id && choices.isEmpty }
}

/// What the user can do right away about a key that keeps the selected provider from working.
enum APIKeyRepair: Equatable {
    case enterKey
    case retryRead

    var title: String {
        switch self {
        case .enterKey: return L10n.tr("bar.hint.enter_key")
        case .retryRead: return L10n.tr("bar.hint.retry_key")
        }
    }

    /// Localization key of what the step does, for VoiceOver.
    var hintKey: String {
        switch self {
        case .enterKey: return "bar.hint.choose_ai.a11y_hint"
        case .retryRead: return "bar.hint.retry_key.a11y_hint"
        }
    }
}

/// What a startup hint about the selected local server stands for (`AppSettings.automaticLocalServerCheck`):
/// a late answer may set the hint only while this is unchanged. Holds no key, only its revision.
struct LocalServerCheck: Equatable {
    let connection: ConnectionIdentity
    let model: String
}

/// Why a provider is on the list of connections and in both bars' menus (`AppSettings.connectionEvidence`),
/// strongest first. `previouslyUsed` says nothing about whether it works.
enum ProviderEvidence: Equatable {
    case active
    case configured
    case detected
    case previouslyUsed
}

/// Provider state shared by Settings, onboarding, the command bar's menu and the setup hint:
/// which API providers are usable right now, and what the selected one still needs.
@MainActor
extension AppSettings {
    /// True when the provider has what it needs locally: a base URL (generic presets) and a key
    /// (unless it takes none). Says nothing about whether the server answers.
    func isProviderUsable(_ preset: ModelPreset, keys: APIKeyStore) -> Bool {
        !needsBaseURL(preset) && (!requiresAPIKey(preset) || keys.hasKey(for: preset.id, address: keyAddress(for: preset)))
    }

    /// What the selected API model still needs, or nil (also nil for Claude Code models).
    func apiSetupProblem(keys: APIKeyStore, menubarHint: Bool = false) -> String? {
        guard let preset = apiPreset else { return nil }
        return setupProblem(preset, model: ModelChoice.apiModel(for: model), keys: keys, menubarHint: menubarHint)
    }

    /// The step that fixes `apiSetupProblem` when the key is the problem; nil when it isn't. `preset`: another
    /// service than the active one (a model picked but not ready).
    func apiKeyRepair(keys: APIKeyStore, for preset: ModelPreset? = nil) -> APIKeyRepair? {
        guard let preset = preset ?? apiPreset, preset.usesSavedKey, !needsBaseURL(preset) else { return nil }
        switch keys.status(for: preset.id, address: keyAddress(for: preset)) {
        case .unreadable: return .retryRead
        case .otherAddress: return .enterKey
        case .absent: return requiresAPIKey(preset) ? .enterKey : nil
        case .present, .environment: return nil
        }
    }

    /// `providerSetupProblem` with the state of the key for the provider's address: one the Keychain won't
    /// give, or saved for another address, stops the provider even when its server takes requests without a key.
    func setupProblem(_ preset: ModelPreset, model: String, keys: APIKeyStore, menubarHint: Bool) -> String? {
        if preset.usesSavedKey, !needsBaseURL(preset),
           let problem = APIKeyAccessError(keys.status(for: preset.id, address: keyAddress(for: preset)),
                                           provider: keyProviderName(preset)) {
            return problem.errorDescription
        }
        let hasKey = requiresAPIKey(preset) && keys.hasKey(for: preset.id, address: keyAddress(for: preset))
        return providerSetupProblem(preset, model: model, hasKey: hasKey, menubarHint: menubarHint)
    }

    /// The same check for a draft, with the state its key will have once saved (`UIProviderSetupState.draftKeyStatus`)
    /// instead of the Keychain's. Only for providers whose requests carry a saved key.
    func setupProblem(_ preset: ModelPreset, model: String, draftKeyStatus status: APIKeyStatus,
                      menubarHint: Bool) -> String? {
        if preset.usesSavedKey, !needsBaseURL(preset),
           let problem = APIKeyAccessError(status, provider: keyProviderName(preset)) {
            return problem.errorDescription
        }
        let hasKey = requiresAPIKey(preset) && (status == .present || status == .environment)
        return providerSetupProblem(preset, model: model, hasKey: hasKey, menubarHint: menubarHint)
    }

    /// The active agent model's configuration with its key, or nil for Claude Code models or inactive AI.
    /// Also nil when its key can't be used for its address.
    func selectedAPIConfig(keys: APIKeyStore) -> HTTPModelConfig? { try? requestAPIConfig(keys: keys) }

    /// Configuration for an explicit `modelID` with its key, or nil when unavailable.
    func selectedAPIConfig(forModel modelID: String, keys: APIKeyStore) -> HTTPModelConfig? {
        try? requestAPIConfig(forModel: modelID, keys: keys)
    }

    /// `selectedAPIConfig`, saying why a key that exists can't be used (`APIKeyAccessError`).
    /// Reads `effectiveAgentModel` (single source of truth for the active agent model).
    func requestAPIConfig(keys: APIKeyStore) throws -> HTTPModelConfig? {
        try requestAPIConfig(forModel: effectiveAgentModel, keys: keys)
    }

    /// Configuration for an explicit `modelID`, saying why a key that exists can't be used (`APIKeyAccessError`).
    func requestAPIConfig(forModel modelID: String, keys: APIKeyStore) throws -> HTTPModelConfig? {
        guard !isAISkipped, let preset = ModelChoice.apiPreset(for: modelID) else { return nil }
        let apiKey = try requestKey(for: preset, keys: keys)
        return apiModelConfig(for: modelID, apiKey: apiKey)
    }

    /// The saved key for a request to the provider's current address; "" when there is none or it takes none.
    func requestKey(for preset: ModelPreset, keys: APIKeyStore) throws -> String {
        guard preset.usesSavedKey, let address = keyAddress(for: preset) else { return "" }
        return try keys.requestKey(for: preset.id, address: address, provider: keyProviderName(preset))
    }

    /// The selected local server (Ollama, LM Studio) Glide may list by itself for the startup hint: only at the
    /// preset's built-in address. nil for an address the user entered (even another port on this Mac, or the
    /// built-in one typed in), which is listed only on request, for another provider and while AI isn't active.
    func automaticLocalServerCheck(keys: APIKeyStore) -> LocalServerCheck? {
        guard isAIActivated, let preset = apiPreset, preset.isLocal,
              (providerBaseURLs[preset.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let connection = agentSettings(forModel: model, keys: keys).connection
        else { return nil }
        return LocalServerCheck(connection: connection, model: model)
    }

    /// The address the provider's key is for: where its requests go. nil until a generic preset has one.
    func keyAddress(for preset: ModelPreset) -> URL? { needsBaseURL(preset) ? nil : baseURL(for: preset) }

    func keyAddress(for presetID: String) -> URL? { ModelPreset.preset(id: presetID).flatMap { keyAddress(for: $0) } }

    /// Who gets the key, for messages: the provider at the current address.
    func keyProviderName(_ preset: ModelPreset) -> String {
        preset.makeConfig(model: "", systemPrompt: "", baseURL: baseURL(for: preset)).providerName
    }

    /// The addresses keys saved by 0.5.1 were used with, for `APIKeyStore.recordLegacyAddresses`. Leaves out
    /// providers whose address can't be relied on: none entered, or one that isn't an address.
    var legacyKeyAddresses: [String: URL] {
        var addresses: [String: URL] = [:]
        for preset in ModelPreset.all where preset.usesSavedKey {
            let entered = (providerBaseURLs[preset.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if preset.allowsCustomBaseURL, !entered.isEmpty, customBaseURL(for: preset) == nil { continue }
            addresses[preset.id] = keyAddress(for: preset)
        }
        return addresses
    }

    /// `agentSettings` with the connection they stand for, so that another service, server, key or account
    /// starts a new conversation at the next task, however recent the change.
    /// Targets `effectiveAgentModel` (single source of truth for the active agent model).
    func agentSettings(keys: APIKeyStore, codexAccounts: CodexAccountTracker = .shared) -> AgentSettings {
        agentSettings(forModel: effectiveAgentModel, keys: keys, codexAccounts: codexAccounts,
                      applyModelImagePolicy: isAgentSubstituted)
    }

    /// `agentSettings(forModel:)` with the `ConnectionIdentity` for `modelID`.
    func agentSettings(forModel modelID: String, keys: APIKeyStore,
                       codexAccounts: CodexAccountTracker = .shared,
                       applyModelImagePolicy: Bool = false) -> AgentSettings {
        var snapshot = agentSettings(forModel: modelID, applyModelImagePolicy: applyModelImagePolicy)
        if let preset = ModelChoice.apiPreset(for: modelID) {
            let runsLocally = preset.backend == .codex || preset.backend == .openCode
            snapshot.connection = ConnectionIdentity(
                provider: preset.id, destination: runsLocally ? nil : baseURL(for: preset),
                credentialRevision: preset.usesSavedKey ? keys.credentialRevision(for: preset.id) : 0,
                accountRevision: preset.backend == .codex ? codexAccounts.snapshot.accountRevision : 0)
        } else {
            snapshot.connection = ConnectionIdentity(provider: Self.claudeProviderID)
        }
        return snapshot
    }

    /// Shared local readiness check for activating `modelID` (used by the bar and local commands).
    func setupProblem(forModel modelID: String, keys: APIKeyStore) -> String? {
        let trimmed = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return L10n.tr("app.hint.choose_ai") }
        guard let preset = ModelChoice.apiPreset(for: trimmed) else { return nil }
        return setupProblem(preset, model: ModelChoice.apiModel(for: trimmed), keys: keys, menubarHint: true)
    }

    /// The command bar's model menu (both bars), from the same evidence as the list of connections
    /// (`connectionEvidence`): Claude Code's models, then one section per API provider with its suggested models
    /// (at most 5), the model last used with it and the selected one; none (never an empty model id) for a provider
    /// with no model yet. The active provider always appears; a hidden one doesn't. A provider only remembered from 0.5.1 says so in its title ("Used earlier, unchecked").
    ///
    /// Codex offers its models only with a confirmed ChatGPT session, whatever its evidence: otherwise its section stays,
    /// with no choices (`offersCodexAccountCheck`), and an undetermined status says "Account not checked" in the title.
    ///
    /// - Parameters:
    ///   - codexInstalled: nil = `cliInstallCheck` (files only, never a command).
    ///   - codexStatus: nil = `CodexAccountTracker.shared`'s last status (no request).
    func modelMenuSections(keys: APIKeyStore, codexInstalled: Bool? = nil,
                           codexStatus: (() -> CodexAccountStatus?)? = nil) -> [ModelMenuSection] {
        var sections: [ModelMenuSection] = []
        if let evidence = connectionEvidence(for: Self.claudeProviderID, keys: keys) {
            var claude = ModelChoice.claude
            if usesClaudeCode, !claude.contains(where: { $0.id == model }) { claude.append(ModelChoice.named(model)) }
            sections.append(ModelMenuSection(id: Self.claudeProviderID, title: Self.menuTitle("Claude Code", evidence),
                                             choices: claude, evidence: evidence))
        }
        for preset in ModelPreset.all where preset.backend != .claudeCode {
            guard let evidence = connectionEvidence(for: preset.id, keys: keys, codexInstalled: codexInstalled) else { continue }
            let extra = [ModelChoice.apiID(preset: preset, model: lastModel(for: preset))] + (evidence == .active ? [model] : [])
            // A provider without suggested models (LM Studio, custom servers) keeps its section with no choices
            // until a model is saved for it: the menu lists the same providers as the list of connections.
            var choices = ModelChoice.choices(for: preset, including: extra)
            var title = Self.menuTitle(preset.localizedTitle, evidence)
            if preset.backend == .codex {
                let status = (codexStatus ?? { CodexAccountTracker.shared.snapshot.status })()
                if status != .chatGPT { choices = [] }
                if status == nil || status == .unavailable, evidence != .previouslyUsed {
                    title += " · " + L10n.tr("codex.status.not_checked")
                }
            }
            sections.append(ModelMenuSection(id: preset.id, title: title, choices: choices, evidence: evidence))
        }
        return sections
    }

    private static func menuTitle(_ name: String, _ evidence: ProviderEvidence) -> String {
        evidence == .previouslyUsed ? "\(name) · \(L10n.tr("provider.status.used_unchecked"))" : name
    }

    /// Why a provider belongs on the list of connections and in both bars' menus, from local state only (never a
    /// server, never a CLI process): the strongest of active, configured (saved or activated, a key, an address of
    /// the user's), detected (its CLI's files, `cliInstallCheck`) and previously used (a
    /// model remembered from 0.5.1, with no sign it works). nil = no reason, a hidden inactive provider or an
    /// unknown id. Detection runs only when nothing stronger answers.
    ///
    /// - Parameter codexInstalled: nil = `cliInstallCheck`.
    func connectionEvidence(for providerID: String, keys: APIKeyStore, codexInstalled: Bool? = nil) -> ProviderEvidence? {
        guard Self.isKnownProvider(providerID) else { return nil }
        if isActiveProvider(providerID) { return .active }
        guard !hiddenProviders.contains(providerID) else { return nil }
        let preset = ModelPreset.preset(id: providerID)
        if isConfigured(providerID, preset: preset, keys: keys) { return .configured }
        let detected: Bool
        switch preset?.backend {
        case nil: detected = cliInstallCheck(Self.claudeProviderID)
        case .codex?: detected = codexInstalled ?? cliInstallCheck(providerID)
        case .openCode?: detected = cliInstallCheck(providerID)
        default: detected = false
        }
        if detected { return .detected }
        return previouslyUsedProviders.contains(providerID) ? .previouslyUsed : nil
    }

    /// Saved or activated, a key in any state but absent, or an address (Claude Code: a path) the user entered.
    private func isConfigured(_ providerID: String, preset: ModelPreset?, keys: APIKeyStore) -> Bool {
        if savedProviders.contains(providerID) { return true }
        guard let preset else { return !claudePath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        if preset.usesSavedKey, keys.status(for: preset.id, address: keyAddress(for: preset)) != .absent { return true }
        return preset.allowsCustomBaseURL
            && !(providerBaseURLs[preset.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Whether a provider's CLI sits at one of its usual install paths (`claude`, `codex`, `opencode`). On the
    /// main thread the locators only check files, so this never runs a command.
    static func cliLooksInstalled(_ providerID: String) -> Bool {
        dispatchPrecondition(condition: .onQueue(.main))
        switch providerID {
        case claudeProviderID: return ClaudeCLI.cachedOrWellKnown(override: "") != nil
        case ModelPreset.codex.id: return CodexAppServer.locate() != nil
        case ModelPreset.opencode.id: return OpenCodeCLI.locate() != nil
        default: return false
        }
    }
}
