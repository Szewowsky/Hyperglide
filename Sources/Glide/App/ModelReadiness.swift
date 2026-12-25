import Foundation
import GlideCore

/// What `AppSettings.modelReadinessProblem` asks outside Glide's own state, replaceable in tests. Nothing here signs
/// in, renews a token or starts a conversation.
struct ModelReadinessServices {
    /// `ClaudeCLI.status(override:exactPath: true)` for the configured path (empty = the usual lookup).
    var claudeStatus: @Sendable (String) async -> ClaudeStatus
    /// `CodexAccountCheck.forQuickSelection`: throws only `CancellationError`.
    var codexAccount: @Sendable () async throws -> CodexAccountStatus
    var codexAccountMark: @MainActor () -> CodexAccountMark
    /// `OpenCodeCLI.listModels`: finds the program itself (`OpenCodeError.notInstalled`), runs `opencode models` once.
    var listOpenCodeModels: @Sendable () async throws -> [String]
    /// Metadata only, the file is never opened.
    var openCodeSignIn: @MainActor () -> OpenCodeSignInMark
    var listModels: @Sendable (HTTPModelConfig, URL?) async throws -> [String]

    static let live = ModelReadinessServices(
        claudeStatus: { path in await ClaudeCLI.status(override: path, exactPath: true) },
        codexAccount: { try await CodexAccountCheck.forQuickSelection() },
        codexAccountMark: { CodexAccountMark.current() },
        listOpenCodeModels: { try await OpenCodeCLI.listModels() },
        openCodeSignIn: { OpenCodeCLI.currentSignInMark() },
        listModels: { config, modelsURL in try await HTTPModelSession.listModels(config, modelsURL: modelsURL) }
    )
}

/// What one readiness answer is about, from local state and non-secret marks: the model, the provider's configuration
/// (`ProviderConfigSnapshot`: remembered model, entered address, image input, effort, Claude Code's path), where its
/// requests go, its key's state and revision, and the account (Codex's mark, OpenCode's sign-in file). Taken before
/// and after every wait: an answer stands only for the target it was asked for.
struct ModelReadinessTarget: Equatable {
    let modelID: String
    let providerID: String
    let config: ProviderConfigSnapshot?
    let destination: URL?
    let needsAddress: Bool
    let keyStatus: APIKeyStatus?
    let credentialRevision: UInt64
    let codexAccount: CodexAccountMark?
    let openCodeSignIn: OpenCodeSignInMark?

    /// Everything but the account: model, configuration, address and key.
    func configurationMatches(_ later: ModelReadinessTarget) -> Bool {
        modelID == later.modelID && providerID == later.providerID && config == later.config
            && destination == later.destination && needsAddress == later.needsAddress
            && keyStatus == later.keyStatus && credentialRevision == later.credentialRevision
    }

    /// Codex: the first account read and a sign-in on a kept revision continue (`CodexAccountMark.continues`); a check
    /// that found Codex not ready (`failed`) also stands for the sign-out it saw itself, as `UIProviderSetupState` reads
    /// a failed reply. OpenCode: the very same sign-in file, known.
    func accountContinues(to later: ModelReadinessTarget, failed: Bool = false) -> Bool {
        switch (codexAccount, later.codexAccount) {
        case (nil, nil): break
        case let (before?, after?):
            let ended = failed && before.signedIn && !after.signedIn
                && (after.revision == before.revision || after.revision == before.revision &+ 1)
            guard before.continues(to: after) || ended else { return false }
        default: return false
        }
        switch (openCodeSignIn, later.openCodeSignIn) {
        case (nil, nil): return true
        case let (before?, after?): return before == after && after != .unknown
        default: return false
        }
    }
}

@MainActor
extension AppSettings {
    /// The one readiness rule before a model is used (both bars, Settings, onboarding, local commands, Astra clips):
    /// nil when ready, else a localized problem. Changes nothing and runs nothing in the background; activation, busy
    /// checks and the draft are the caller's.
    ///
    /// After `setupProblem(forModel:keys:)`: Claude Code needs the configured path checked as given with a confirmed
    /// session; Codex a ChatGPT account (`forQuickSelection`, no token renewal); OpenCode a readable, unchanged sign-in
    /// file and the model on the list its installed program gives now; Ollama and LM Studio the model on the current
    /// list of the configured address, asked with that server's own key (both as `UIProviderSetupState.listedModel`
    /// reads a list, no paid test); other API providers nothing more.
    ///
    /// - Throws: only `CancellationError`.
    func modelReadinessProblem(forModel modelID: String, keys: APIKeyStore) async throws -> String? {
        try await modelReadinessProblem(forModel: modelID, keys: keys, services: .live)
    }

    func modelReadinessProblem(forModel modelID: String, keys: APIKeyStore,
                               services: ModelReadinessServices) async throws -> String? {
        try Task.checkCancellation()
        let id = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        if let problem = setupProblem(forModel: id, keys: keys) { return problem }
        let preset = ModelChoice.apiPreset(for: id)
        guard preset.map({ $0.backend == .codex || $0.backend == .openCode || $0.isLocal }) ?? true else { return nil }

        let before = readinessTarget(for: id, keys: keys, services: services)
        // A sign-in file that can't be looked at says nothing of the account: nothing is run for it.
        if before.openCodeSignIn == .unknown { return L10n.tr("provider.opencode.account_unverified") }
        let found: String?
        if let preset {
            switch preset.backend {
            case .codex: found = try await codexReadinessProblem(services)
            default: found = try await listedModelProblem(preset, modelID: id, keys: keys, services: services)
            }
        } else {
            found = try await claudeReadinessProblem(services)
        }
        try Task.checkCancellation()
        let after = readinessTarget(for: id, keys: keys, services: services)
        guard before.accountContinues(to: after, failed: found != nil) else {
            return L10n.tr("provider.account.changed_during_check")
        }
        guard before.configurationMatches(after) else { return L10n.tr("provider.detail.changed_elsewhere") }
        return found ?? setupProblem(forModel: id, keys: keys)
    }

    func readinessTarget(for modelID: String, keys: APIKeyStore, services: ModelReadinessServices) -> ModelReadinessTarget {
        let preset = ModelChoice.apiPreset(for: modelID)
        let providerID = preset?.id ?? Self.claudeProviderID
        let saved = preset.map { $0.usesSavedKey } ?? false
        return ModelReadinessTarget(
            modelID: modelID,
            providerID: providerID,
            config: ProviderConfigSnapshot(self, providerID: providerID),
            destination: preset.map { baseURL(for: $0) },
            needsAddress: preset.map(needsBaseURL) ?? false,
            keyStatus: saved ? preset.map { keys.status(for: $0.id, address: keyAddress(for: $0)) } : nil,
            credentialRevision: saved ? keys.credentialRevision(for: providerID) : 0,
            codexAccount: preset?.backend == .codex ? services.codexAccountMark() : nil,
            openCodeSignIn: preset?.backend == .openCode ? services.openCodeSignIn() : nil)
    }

    /// Complete non-secret identity bound to a handover successor (provider, model, server address,
    /// key revision, Claude binary path, and account mark for Codex / Claude / OpenCode).
    func handoverIdentity(for successor: HandoverSuccessor, keys: APIKeyStore,
                          codexAccounts: CodexAccountTracker = .shared,
                          services: ModelReadinessServices = .live,
                          claudeAccountMark: (@MainActor () -> HandoverAccountMark)? = nil) -> HandoverIdentity? {
        let modelID = successor.modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !modelID.isEmpty else { return nil }
        let snapshot = agentSettings(forModel: modelID, keys: keys, codexAccounts: codexAccounts)
        guard let connection = snapshot.connection else { return nil }
        let preset = ModelChoice.apiPreset(for: modelID)
        let accountMark: HandoverAccountMark
        let claudePathValue: String
        if let preset {
            claudePathValue = ""
            switch preset.backend {
            case .codex:
                accountMark = HandoverAccountMark.codex(snapshot: codexAccounts.snapshot)
            case .openCode:
                accountMark = HandoverAccountMark.openCode(services.openCodeSignIn())
            default:
                accountMark = .none
            }
        } else {
            claudePathValue = claudePath.trimmingCharacters(in: .whitespacesAndNewlines)
            accountMark = (claudeAccountMark ?? { HandoverAccountMark.currentClaude() })()
        }
        return HandoverIdentity(
            modelID: modelID,
            connection: connection,
            accountMark: accountMark,
            claudePath: claudePathValue
        )
    }

    // MARK: Per provider

    private func claudeReadinessProblem(_ services: ModelReadinessServices) async throws -> String? {
        let status = await services.claudeStatus(claudePath.trimmingCharacters(in: .whitespacesAndNewlines))
        try Task.checkCancellation()
        guard status.isInstalled else { return status.detail ?? L10n.tr("claude.status.not_installed_detail") }
        return status.loggedIn ? nil : (status.detail ?? L10n.tr("app.hint.claude_signed_out"))
    }

    private func codexReadinessProblem(_ services: ModelReadinessServices) async throws -> String? {
        let status: CodexAccountStatus
        do {
            status = try await services.codexAccount()
        } catch {
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
            status = .unavailable
        }
        try Task.checkCancellation()
        return status == .chatGPT ? nil : CodexAccountDisplay.status(status).title
    }

    /// OpenCode, Ollama, LM Studio: the model on the one list asked for now, read as Settings reads it after 07.
    private func listedModelProblem(_ preset: ModelPreset, modelID: String, keys: APIKeyStore,
                                    services: ModelReadinessServices) async throws -> String? {
        let model = ModelChoice.apiModel(for: modelID)
        let isOpenCode = preset.backend == .openCode
        let unchecked = isOpenCode ? L10n.tr("opencode.error.list_failed")
            : L10n.format("provider.local.not_checked", preset.localizedTitle)
        let availability: LocalModelAvailability
        do {
            let names: [String]
            if isOpenCode {
                names = try await services.listOpenCodeModels()
            } else {
                let apiKey = try requestKey(for: preset, keys: keys)
                guard let config = apiModelConfig(for: modelID, apiKey: apiKey) else { return unchecked }
                names = try await services.listModels(config, preset.modelsURL)
            }
            try Task.checkCancellation()
            if names.isEmpty {
                availability = .emptyList
            } else if let listed = UIProviderSetupState.listedModel(preset, matching: model, in: names) {
                availability = .listed(listed)
            } else {
                availability = .modelMissing(model)
            }
        } catch {
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
            // Only Glide's own classified words; anything else (a raw URL or server text) is never shown.
            if (error as? OpenCodeError) == .notInstalled { return L10n.tr("opencode.error.not_installed") }
            let known = (error as? ModelListingError)?.errorDescription ?? (error as? APIKeyAccessError)?.errorDescription
            availability = .serverUnavailable(known ?? unchecked)
        }
        return availability.message(presetID: preset.id)
    }
}
