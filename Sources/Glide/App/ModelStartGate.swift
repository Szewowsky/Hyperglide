import Foundation
import GlideCore

/// The app's `AgentController.mayStartAI` and what a refusal leads to; synchronous, no I/O. A model may not start
/// while a quick choice is checked, while the active connection's own setup says no (a key for its address, an
/// address), while Codex has no account confirmed now (`CodexMedia.accountBinding`: not read since launch, signed out,
/// another kind, a program that failed, no answer or an account that may have changed all stop it), or while the app's
/// last status check of this very connection found it not ready (Claude Code missing or signed out, OpenCode missing,
/// a local server unreachable). Nothing here launches, lists models or checks anything again.
@MainActor
final class ModelStartGate {
    enum Repair: Equatable {
        /// A picked model is still checked: the bar shows that, the words wait in the field.
        case waitForCheck
        /// The key of that service, active or not: entered in its settings, or read again.
        case key(APIKeyRepair, provider: String)
        case provider(String)
        case codexAccount
        /// The last status check said no: the service's settings, and that check again once it is due.
        case recheck(String)
    }

    struct Refusal: Equatable {
        let message: String
        let repair: Repair
    }

    /// The model, Claude Code's path and the connection one status answer is about.
    struct Target: Equatable {
        let model: String
        let claudePath: String
        let connection: ConnectionIdentity?

        init(_ current: AgentSettings) {
            model = current.model
            claudePath = current.claudePath
            connection = current.connection
        }
    }

    /// What Codex's account is known to be now, without a request. Tests replace it.
    var codexAccount: @MainActor () -> CodexAccountTracker.Snapshot = { CodexAccountTracker.shared.snapshot }

    private var lastProblem: (target: Target, message: String)?

    /// The active model is Codex and no account is confirmed now. Never for another service or skipped AI.
    func lacksCodexAccount(settings: AppSettings) -> Bool {
        settings.isAIActivated && settings.apiPreset?.backend == .codex && CodexMedia.accountBinding(codexAccount()) == nil
    }

    /// `lacksCodexAccount` because nothing was learned of the account since launch, as after every restart: what
    /// `CodexStartupCheck` reads by itself. An answer (signed out, an API key, Codex missing…) ends it.
    func hasUnreadCodexAccount(settings: AppSettings) -> Bool {
        let account = codexAccount()
        return lacksCodexAccount(settings: settings) && account.status == nil && account.continuity == .notRead
    }

    /// What the app's own status check found for `current`: a problem, or nil once it found it ready.
    func recordCheck(_ problem: String?, for current: AgentSettings) {
        lastProblem = problem.map { (Target(current), $0) }
    }

    func refusal(_ current: AgentSettings, settings: AppSettings, keys: APIKeyStore) -> Refusal? {
        if settings.checkingModelID != nil {
            return Refusal(message: L10n.tr("settings.claude.checking"), repair: .waitForCheck)
        }
        guard current.aiActivated else { return nil } // The agent asks for an AI itself.
        if let preset = ModelChoice.apiPreset(for: current.model) {
            let modelName = ModelChoice.apiModel(for: current.model)
            if let problem = settings.setupProblem(preset, model: modelName, keys: keys, menubarHint: true) {
                return Refusal(message: problem, repair: settings.apiKeyRepair(keys: keys, for: preset)
                    .map { .key($0, provider: preset.id) } ?? .provider(preset.id))
            }
            if preset.backend == .codex {
                let account = codexAccount()
                if CodexMedia.accountBinding(account) == nil {
                    return Refusal(message: AstraClipPolicy.accountRefusal(account), repair: .codexAccount)
                }
            }
        }
        if let lastProblem, lastProblem.target == Target(current) {
            let providerID = ModelChoice.apiPreset(for: current.model)?.id ?? AppSettings.claudeProviderID
            return Refusal(message: lastProblem.message, repair: .recheck(providerID))
        }
        return nil
    }

    /// A model a quick choice or a command couldn't activate (`AppSettings.requestModelSelection`), with the step for
    /// its own service, active or not: Codex's account, the key, or the service's settings.
    static func choiceRefusal(_ problem: String, target: SettingsAITarget, settings: AppSettings,
                              keys: APIKeyStore) -> Refusal {
        guard case .provider(let id) = target else { return Refusal(message: problem, repair: .provider(AppSettings.claudeProviderID)) }
        guard let preset = ModelPreset.preset(id: id) else { return Refusal(message: problem, repair: .provider(id)) }
        if preset.backend == .codex { return Refusal(message: problem, repair: .codexAccount) }
        let repair = settings.apiKeyRepair(keys: keys, for: preset).map { Repair.key($0, provider: id) }
        return Refusal(message: problem, repair: repair ?? .provider(id))
    }

    /// `AppSettings.isConnectionInUse` and `APIKeyStore.isInUse`: the service a task or pause runs on (its pinned
    /// connection, else the active one: also while it looks for the CLI or before anything was launched), any provider
    /// held by an active handover (predecessor until the card closes; successor from the card until the task ends),
    /// and Codex while a clip holds it (`AstraClipController.isConnectionInUse`). Any other service may be saved.
    static func isInUse(_ providerID: String, agentBusy: Bool, taskProvider: String?, activeProvider: String?,
                        clipHoldsConnection: Bool, handoverProviders: Set<String> = []) -> Bool {
        if handoverProviders.contains(providerID) { return true }
        if agentBusy, providerID == taskProvider || providerID == activeProvider { return true }
        return clipHoldsConnection && providerID == ModelPreset.codex.id
    }
}
