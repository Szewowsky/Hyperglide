import AppKit
import GlideCore

extension HTTPModelConfig {
    /// CLI providers use stdio. Their placeholder URL is never contacted. The address is printed without
    /// user name, password, query or fragment (`redactedBaseURL`): an address saved before those were refused
    /// may still carry a secret.
    var debugProvider: String {
        switch backend {
        case .codex, .openCode, .claudeCode: return providerName
        default: return "\(providerName) (\(redactedBaseURL))"
        }
    }
}

/// Options shared by the debug modes (`--bench`, `--dry-run`, `--run-task`, `--list-models`, `--transcribe-bench`).
struct DebugOptions {
    /// The flags that start a debug mode instead of the app. They read the screen, act on it, use saved
    /// keys or write files, so only debug builds accept them (see `AppDelegate`).
    static let modeFlags = ["--bench", "--list-models", "--dry-run", "--run-task", "--dump-screen", "--panel-snapshot",
                            "--transcribe-bench", "--limit-demo"]

    static var isDebugBuild: Bool {
        #if DEBUG
        true
        #else
        false
        #endif
    }

    /// Returns the stderr rejection message when a release build receives a debug-only mode flag.
    static func releaseRejection(for arguments: [String], isDebugBuild: Bool = Self.isDebugBuild) -> String? {
        guard !isDebugBuild, let flag = modeFlags.first(where: arguments.contains) else { return nil }
        return "\(flag) is only available in debug builds: swift run Glide \(flag) …\n"
    }

    /// `--model <id>`: "haiku" / "sonnet" / "opus" or "<preset>/<model>" (e.g. "openrouter/moonshotai/kimi-k3").
    var modelID: String?
    /// `--base-url <url>`: replaces the provider's base URL for API models.
    var baseURL: URL?
    /// Set when `--base-url` was given but `AppSettings.parseBaseURL` refuses it. The value isn't repeated:
    /// it may hold a password, a token in the query or another secret.
    var problem: String?

    init(arguments: [String]) {
        modelID = Self.value(after: "--model", in: arguments)
        if let raw = Self.value(after: "--base-url", in: arguments) {
            baseURL = AppSettings.parseBaseURL(raw)
            if baseURL == nil {
                problem = "--base-url needs an http:// or https:// URL with only a host, port and path "
                    + "(no user name, password, query or fragment)"
            }
        }
    }

    /// The argument after `flag`, unless it is missing or another flag.
    static func value(after flag: String, in arguments: [String]) -> String? {
        guard let i = arguments.firstIndex(of: flag), i + 1 < arguments.count else { return nil }
        let value = arguments[i + 1]
        return value.hasPrefix("--") ? nil : value
    }

    /// The key to use for a provider: the environment override, else the Keychain, for the address saved in
    /// `settings`. With `--base-url` only the environment variable counts: a saved key is never sent to a
    /// server named on the command line. Throws when the saved key belongs to another address.
    @MainActor
    static func apiKey(for preset: ModelPreset, baseURL: URL?, settings: AppSettings, keys: APIKeyStore? = nil) throws -> String {
        guard preset.usesSavedKey else { return "" }
        let keys = keys ?? .shared
        if baseURL != nil { return keys.environmentKey(for: preset.id) ?? "" }
        return try settings.requestKey(for: preset, keys: keys)
    }

    /// The configuration for an API model id with its key (see `apiKey(for:baseURL:)`), or an
    /// explanation of what is missing. nil config and nil problem = a Claude Code model.
    @MainActor
    static func apiConfig(for modelID: String, baseURL: URL?, settings: AppSettings,
                          keys: APIKeyStore? = nil) -> (config: HTTPModelConfig?, problem: String?) {
        guard let preset = ModelChoice.apiPreset(for: modelID) else {
            if modelID.contains("/") {
                let known = ModelPreset.all.map(\.id).joined(separator: ", ")
                return (nil, "unknown provider in \(modelID). Use <provider>/<model> with one of: \(known)")
            }
            return (nil, nil)
        }
        let key: String
        do {
            key = try apiKey(for: preset, baseURL: baseURL, settings: settings, keys: keys)
        } catch {
            return (nil, (error as? LocalizedError)?.errorDescription ?? "can't use the \(preset.title) API key")
        }
        guard let config = settings.apiModelConfig(for: modelID, apiKey: key, baseURLOverride: baseURL) else {
            return (nil, "no configuration for \(modelID)")
        }
        if baseURL == nil, settings.needsBaseURL(preset) {
            return (nil, "\(preset.title) needs a base URL: save it in Settings or pass --base-url <url>")
        }
        if config.requiresAPIKey, config.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let variable = APIKeyStore.environmentVariable(for: preset.id)
            if baseURL != nil {
                return (nil, "--base-url never uses a saved key: set \(variable) for this run")
            }
            return (nil, "no \(preset.title) API key (save it in Settings, or set \(variable))")
        }
        if let problem = config.validationError() {
            return (nil, problem.errorDescription ?? "invalid configuration")
        }
        return (config, nil)
    }
}

/// `Glide --list-models <preset id | model id> [--base-url <url>]`: prints the models the provider
/// offers (the list behind Settings' "Refresh models"), one per line. With `--base-url` only the key from
/// the environment is sent.
@MainActor
enum ModelListing {
    typealias ModelsLister = @Sendable (HTTPModelConfig, URL?) async throws -> [String]

    static func run(
        arguments: [String],
        settings: AppSettings,
        keys: APIKeyStore? = nil,
        listProviderModels: ModelsLister? = nil,
        emit: (String) -> Void = { print($0) }
    ) async -> Int32 {
        setvbuf(stdout, nil, _IOLBF, 0)
        let options = DebugOptions(arguments: arguments)
        if let problem = options.problem {
            emit(problem)
            return 2
        }
        let target = DebugOptions.value(after: "--list-models", in: arguments) ?? settings.model
        let presetID = target.split(separator: "/", maxSplits: 1).first.map(String.init) ?? target
        guard let preset = ModelPreset.preset(id: presetID), preset.backend != .claudeCode else {
            emit("Unknown provider \(presetID). Providers: \(ModelPreset.all.map(\.id).joined(separator: ", "))")
            return 2
        }
        let model = target.contains("/") ? ModelChoice.apiModel(for: target) : settings.lastModel(for: preset)
        do {
            let key = try DebugOptions.apiKey(for: preset, baseURL: options.baseURL, settings: settings, keys: keys)
            guard let config = settings.apiModelConfig(for: ModelChoice.apiID(preset: preset, model: model), apiKey: key,
                                                       baseURLOverride: options.baseURL) else { return 2 }
            let modelsURL = options.baseURL == nil ? preset.modelsURL : nil
            let names: [String]
            if let listProviderModels {
                names = try await listProviderModels(config, modelsURL)
            } else if preset.backend == .openCode {
                names = try await OpenCodeCLI.listModels()
            } else {
                names = try await HTTPModelSession.listModels(config, modelsURL: modelsURL)
            }
            emit("\(names.count) models from \(config.debugProvider):")
            names.forEach { emit($0) }
            return 0
        } catch {
            emit("error: \((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)")
            return 1
        }
    }
}

/// `Glide --run-task "<instruction>" [--model <id>] [--base-url <url>]`: runs ONE real task end to end
/// with the app's normal wiring (perception, the model, real clicks and typing), prints every action as it
/// runs and everything the agent says, declines every confirmation, and exits once the agent is idle
/// (or after 120 s). Pressing Escape twice, or moving the mouse or typing, stops it (as in the app; key
/// presses need the Accessibility permission for the process running it).
/// Exit codes: 0 = finished, 1 = the agent reported an error, 2 = bad arguments, 3 = timed out,
/// 4 = stopped at a confirmation (declined), 5 = stopped by the user.
@MainActor
enum TaskRunner {
    static let timeoutSeconds = 120
    static let exitDeclined: Int32 = 4
    static let exitStoppedByUser: Int32 = 5

    static func run(arguments: [String], settings: AppSettings, perception: PerceptionEngine,
                    executor: ActionExecuting, permissions: PermissionsProviding) async -> Int32 {
        setvbuf(stdout, nil, _IOLBF, 0)
        let options = DebugOptions(arguments: arguments)
        if let problem = options.problem {
            print(problem)
            return 2
        }
        guard let instruction = DebugOptions.value(after: "--run-task", in: arguments)?
            .trimmingCharacters(in: .whitespacesAndNewlines), !instruction.isEmpty else {
            print("usage: Glide --run-task \"<instruction>\" [--model <id>] [--base-url <url>]")
            return 2
        }
        let modelID = options.modelID ?? settings.model
        var agentSettings = settings.agentSettings
        agentSettings.model = modelID
        agentSettings.instantCommands = false // this mode tests the model
        let frozen = agentSettings

        let session: ClaudeSessioning
        let api = DebugOptions.apiConfig(for: modelID, baseURL: options.baseURL, settings: settings)
        if let problem = api.problem {
            print("error: \(problem)")
            return 2
        }
        if let config = api.config {
            session = makeAPISession(config)
            print("model: \(config.model) on \(config.debugProvider), screenshots \(config.sendsImages ? "on" : "off")")
        } else {
            _ = await ClaudeCLI.status(override: settings.claudePath) // finds the CLI off the main thread
            guard ClaudeCLI.makeLaunchConfig(settings: frozen) != nil else {
                print("error: Claude Code CLI not found. Install Claude Code, then run claude in Terminal once to sign in.")
                return 2
            }
            session = ClaudeSession(configProvider: { ClaudeCLI.makeLaunchConfig(settings: frozen) }, prewarmStandby: false)
            print("model: \(modelID) via Claude Code")
        }
        defer { session.shutdown() }

        for kind in [PermissionKind.accessibility, .screenRecording] where permissions.state(kind) != .granted {
            print("warning: \(kind.displayName) isn't granted to this process; actions or screenshots may fail.")
        }

        let ui = TaskRunnerUI()
        let proxy = PrintingExecutorProxy(inner: executor)
        let agent = AgentController(session: session, perception: perception, executor: proxy, ui: ui,
                                    settings: { frozen })

        // The kill switch: this run clicks and types into other apps, so Ctrl-C in the terminal may not
        // reach it. Stopping (not pausing) is the safe choice when nobody is watching the panel.
        let activity = UserActivityMonitor()
        var stoppedBy: String?
        func stopByUser(_ reason: String) {
            guard agent.phase.isBusy, stoppedBy == nil else { return }
            stoppedBy = reason
            agent.stop()
            print("          stopped by \(reason)")
        }
        activity.onDoubleEscape = { stopByUser("double Escape") }
        activity.onUserTakeover = { stopByUser("mouse or keyboard input") }
        defer { activity.stop() }

        var wasBusy = false
        agent.onPhaseChange = { phase in
            if phase.isBusy { wasBusy = true }
            activity.agentActive = phase.isBusy
            print("          [\(Self.describe(phase))]")
        }

        activity.start()
        print("To abort: press Escape twice, or move the mouse or type.")
        print("task: \(instruction)")
        let start = DispatchTime.now()
        proxy.start = start
        agent.submit(instruction, source: .typed)
        let deadline = start.uptimeNanoseconds + UInt64(timeoutSeconds) * 1_000_000_000
        while DispatchTime.now().uptimeNanoseconds < deadline {
            try? await Task.sleep(nanoseconds: 100_000_000)
            if wasBusy, !agent.phase.isBusy { break }
            if !wasBusy, case .error = agent.phase { break }
        }
        let seconds = Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e9
        if agent.phase.isBusy {
            agent.stop()
            print(String(format: "timed out after %.0f s; stopped the agent", seconds))
            return 3
        }
        if case let .error(message) = agent.phase {
            print(String(format: "error after %.1f s: ", seconds) + message)
            return 1
        }
        if let reason = stoppedBy {
            print(String(format: "stopped by %@ after %.1f s, %d actions", reason, seconds, proxy.performed))
            return exitStoppedByUser
        }
        if ui.declined > 0 {
            print(String(format: "stopped at a confirmation (declined) after %.1f s, %d actions", seconds, proxy.performed))
            return exitDeclined
        }
        print(String(format: "done in %.1f s, %d actions", seconds, proxy.performed))
        return 0
    }

    private static func describe(_ phase: AgentPhase) -> String {
        switch phase {
        case .idle: return "idle"
        case .starting: return "starting"
        case .thinking: return "thinking"
        case .acting: return "acting"
        case .confirming: return "confirming"
        case .paused: return "paused"
        case .error: return "error"
        }
    }
}

/// What the diagnostic run prints for an action. `Action.shortDescription` shows the text of `type`, `set`
/// and `key`, which the executor may have hidden or refused, so those print only the executor's description.
enum ActionLogLine {
    static func performed(_ action: Action, description: String) -> String {
        if let kind = action.textEntryKind { return "\(kind)  (\(description))" }
        return action.shortDescription + (description == action.shortDescription ? "" : "  (\(description))")
    }

    static func failed(_ action: Action, error: String) -> String {
        "FAILED \(action.textEntryKind ?? action.shortDescription): \(error)"
    }
}

/// Forwards to the real executor and prints each action as it is performed (and failures and `say`).
@MainActor
private final class PrintingExecutorProxy: ActionExecuting, ActionExecutorDelegate {
    private let inner: ActionExecuting
    weak var delegate: ActionExecutorDelegate?
    var start = DispatchTime.now()
    private(set) var performed = 0

    init(inner: ActionExecuting) {
        self.inner = inner
        inner.delegate = self
    }

    var isPaused: Bool {
        get { inner.isPaused }
        set { inner.isPaused = newValue }
    }

    func enqueue(_ action: Action) { inner.enqueue(action) }
    func enqueueInstant(_ action: Action) { inner.enqueueInstant(action) }
    func drain() async { await inner.drain() }
    func cancelAll() { inner.cancelAll() }
    func takeFeedback() -> [String] { inner.takeFeedback() }
    func taskEnded() { inner.taskEnded() }
    func taskPausedAtStepLimit() { inner.taskPausedAtStepLimit() }
    var openedAppPID: Int32? { inner.openedAppPID }
    var isIdle: Bool { inner.isIdle }
    var isFrozen: Bool { inner.isFrozen }
    func freeze() async { await inner.freeze() }
    func unfreeze() { inner.unfreeze() }
    var stepLog: ActionStepLog { inner.stepLog }
    func resetStepLog() { inner.resetStepLog() }
    func modelHandedOver() { inner.modelHandedOver() }

    private var elapsed: String {
        String(format: "%6d ms  ", (DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000)
    }

    func executorWillPerform(_ action: Action, description: String) {
        performed += 1
        print(elapsed + ActionLogLine.performed(action, description: description))
        delegate?.executorWillPerform(action, description: description)
    }

    func executorDidFail(_ action: Action, error: String) {
        print(elapsed + ActionLogLine.failed(action, error: error))
        delegate?.executorDidFail(action, error: error)
    }

    func executorNeedsConfirmation(_ message: String) async -> Bool {
        await executorNeedsConfirmation(message, answer: .plain)
    }

    func executorNeedsConfirmation(_ message: String, answer: ConsentAnswer) async -> Bool {
        await executorNeedsConfirmation(message, answer: answer, prompt: nil)
    }

    func executorNeedsConfirmation(_ message: String, answer: ConsentAnswer, prompt: ConsentPrompt?) async -> Bool {
        await executorNeedsConfirmation(message, answer: answer, prompt: prompt, source: .app)
    }

    func executorNeedsConfirmation(_ message: String, answer: ConsentAnswer, prompt: ConsentPrompt?, source: ConsentSource) async -> Bool {
        await delegate?.executorNeedsConfirmation(message, answer: answer, prompt: prompt, source: source) ?? false
    }

    func executorDidSay(_ text: String) {
        delegate?.executorDidSay(text)
    }

    func executorDidRequirePermission(_ requirement: PermissionRequirement) {
        delegate?.executorDidRequirePermission(requirement)
    }

    func executorDidDismissConfirmation() {
        delegate?.executorDidDismissConfirmation()
    }

    func executorDidRecordStep(_ record: ActionStepRecord) {
        delegate?.executorDidRecordStep(record)
    }
}

/// Prints what the panel would show. Every confirmation is declined (and counted).
@MainActor
private final class TaskRunnerUI: AgentUI {
    private(set) var declined = 0

    func agentPhaseChanged(_ phase: AgentPhase) {}
    func agentActivity(_ text: String?) {}
    func agentSaid(_ text: String) { print("          say: \(text)") }
    func agentError(_ text: String) { print("          error: \(text)") }
    func agentConfirm(_ question: String) async -> Bool {
        declined += 1
        print("          confirm: \(question) → declined (--run-task declines every confirmation)")
        return false
    }
    func agentMetrics(_ metrics: TurnMetrics) {
        let parts = [("first token", metrics.firstTokenMs), ("first action", metrics.firstActionMs), ("turn", metrics.turnMs)]
            .compactMap { name, ms in ms.map { "\(name) \($0) ms" } }
        if !parts.isEmpty { print("          metrics: " + parts.joined(separator: ", ")) }
    }
    func agentTaskStarted(_ instruction: String) {}
}
