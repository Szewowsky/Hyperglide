import AppKit
import GlideCore

/// `Glide --dry-run "task" [--model <id>] [--base-url <url>]`: reads the real screen (read-only), asks
/// the model, and prints the commands it would run without executing any of them. One model turn; nothing
/// is clicked or typed. Works with Claude Code models and any "<preset>/<model>" id (keys come from
/// GLIDE_<PRESET>_API_KEY or the Keychain).
@MainActor
enum DryRun {
    static func run(task: String, options: DebugOptions, settings: AppSettings, perception: PerceptionEngine) async -> Int32 {
        setvbuf(stdout, nil, _IOLBF, 0)
        if let problem = options.problem {
            print(problem)
            return 2
        }
        let modelID = options.modelID ?? settings.model
        var agentSettings = settings.agentSettings
        agentSettings.model = modelID
        let session: ClaudeSessioning
        let api = DebugOptions.apiConfig(for: modelID, baseURL: options.baseURL, settings: settings)
        if let problem = api.problem {
            print("error: \(problem)")
            return 2
        }
        if let config = api.config {
            print("model: \(config.model) on \(config.debugProvider), screenshots \(config.sendsImages ? "on" : "off")\n")
            session = makeAPISession(config)
        } else {
            _ = await ClaudeCLI.status(override: settings.claudePath) // finds the CLI off the main thread
            let launch = agentSettings
            session = ClaudeSession(configProvider: { ClaudeCLI.makeLaunchConfig(settings: launch) },
                                    prewarmStandby: false)
        }
        defer { session.shutdown() }
        let executor = PrintingExecutor()
        let ui = PrintingUI()
        agentSettings.maxStepsPerTask = 0 // stop after the first reply
        agentSettings.instantCommands = false // these modes test the model
        let frozen = agentSettings
        let agent = AgentController(session: session, perception: perception, executor: executor, ui: ui,
                                    settings: { frozen })

        let observation = await perception.observe(includeScreenshot: false)
        print(ObservationFormatter.format(observation))
        print("\nUser: \(task)\n")

        let start = DispatchTime.now()
        executor.start = start
        agent.submit(task, source: .typed)
        // Wait for the loop to settle back to idle or error (max 60 s).
        for _ in 0..<600 {
            try? await Task.sleep(nanoseconds: 100_000_000)
            if !agent.phase.isBusy { break }
        }
        if let m = agent.lastMetrics {
            print("\nfirst token: \(m.firstTokenMs.map { "\($0) ms" } ?? "—")   first command: \(m.firstActionMs.map { "\($0) ms" } ?? "—")   turn: \(m.turnMs.map { "\($0) ms" } ?? "—")")
        }
        if case let .error(message) = agent.phase {
            print("error: \(message)")
            return 1
        }
        return 0
    }
}

/// Prints actions instead of performing them.
@MainActor
private final class PrintingExecutor: ActionExecuting {
    func modelHandedOver() {}
    weak var delegate: ActionExecutorDelegate?
    var isPaused = false
    var start = DispatchTime.now()

    func enqueue(_ action: Action) {
        let ms = (DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000
        print(String(format: "%6d ms  ", ms) + action.shortDescription)
    }

    func drain() async {}
    func cancelAll() {}
    func takeFeedback() -> [String] { [] }
}

@MainActor
private final class PrintingUI: AgentUI {
    func agentPhaseChanged(_ phase: AgentPhase) {}
    func agentActivity(_ text: String?) {}
    func agentSaid(_ text: String) { print("          say: \(text)") }
    func agentError(_ text: String) { print("error: \(text)") }
    func agentConfirm(_ question: String) async -> Bool {
        print("          confirm: \(question) → (dry run: declined)")
        return false
    }
    func agentMetrics(_ metrics: TurnMetrics) {}
    func agentTaskStarted(_ instruction: String) {}
}
