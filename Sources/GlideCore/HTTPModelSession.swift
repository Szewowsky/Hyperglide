import Foundation
import os

private let modelLog = Logger(subsystem: "app.hyperglide", category: "model-http")

/// The model backend for HTTP APIs: any Anthropic Messages-compatible endpoint (MiniMax, Anthropic, DeepSeek,
/// Kimi, OpenRouter, …), any OpenAI Chat Completions-compatible endpoint (OpenAI, Gemini, Groq, LM Studio, …)
/// or a local Ollama server. A drop-in replacement for `ClaudeSession`: `AgentController` works unchanged.
///
/// Behaves like the persistent CLI process:
/// - every `send` produces exactly one `.result`, in order, even on failure;
/// - a `send` while a turn is running is queued and runs after it;
/// - `interrupt()` aborts the running turn, which then reports `.result(subtype: "interrupted")`;
/// - `restart` / `shutdown` drop everything silently (no results), like killing the process.
///
/// Events are never delivered from inside a call into the session (`send`, `interrupt`, …): they arrive
/// on the main actor afterwards, in order. Responses are read and parsed off the main actor on one
/// long-lived `URLSession`, so the TLS/HTTP-2 connection stays warm between turns.
@MainActor
public final class HTTPModelSession: ClaudeSessioning {
    public var eventHandler: ((ClaudeEvent) -> Void)?
    /// Never called: there is no process that could exit.
    public var terminationHandler: ((String?) -> Void)?
    /// Called when the built-in Anthropic preset rejects Opus 5.6 for lacking 30-day data retention.
    /// Returns a replacement user-facing message (e.g. confirming the switch to Opus 5.5), or nil to keep the default.
    public var onDataRetentionRefusal: (@MainActor (HTTPModelConfig) -> String?)?
    public private(set) var isRunning = false

    private let configProvider: @MainActor () throws -> HTTPModelConfig?
    private let lease: URLSessionLease

    private var history: [HTTPChatMessage] = []
    /// The server and key `history` was collected with. A turn for another one starts without it.
    private var historyConnection: Connection?
    /// The Codex account `history` was collected with (Codex only).
    private var historyAccount: CodexConversationAccount?
    /// Tests replace it (requests themselves always report to the shared one).
    var codexAccounts: CodexAccountTracker = .shared
    private var queue: [QueuedTurn] = []
    private var active: ActiveTurn?
    private var nextTurnID: UInt64 = 0

    /// Events waiting to be delivered, in order.
    private var outbox: [ClaudeEvent] = []
    private var isFlushing = false
    private var flushScheduled = false

    private var lastWarmUp: (key: String, at: ContinuousClock.Instant)?
    /// Per optional feature, the models (keyed by backend, host and model) whose server rejected it this
    /// session (the thinking setting, `reasoning_effort`, images).
    private var rejectedFeatures: [HTTPModelFeature: Set<String>] = [:]
    /// Per model (keyed like `rejectedFeatures`), the `reasoning_effort` the ladder stepped down to after
    /// the server rejected a lower one. Mirrored in `effortStore` so the next launch starts there.
    private var loweredEffort: [String: String] = [:]
    private let effortStore: ReasoningEffortStore

    // Tunables (internal so tests can lower them).
    var warmUpInterval: Duration = .seconds(20)
    var historyTurnLimit = 60
    var historyTrimTarget = 50
    var retryPolicy: HTTPRetryPolicy = .standard
    var retrySleep: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }

    /// Kept in memory only; never printed or logged.
    private struct Connection: Equatable {
        let backend: ModelBackend
        let baseURL: URL
        let apiKey: String

        init(_ config: HTTPModelConfig) {
            backend = config.backend
            baseURL = config.baseURL
            apiKey = config.trimmedAPIKey
        }
    }

    private struct QueuedTurn {
        let id: UInt64
        /// What it was meant for when it was handed over; nil when nothing could be sent then.
        let connection: Connection?
        let blocks: [HTTPChatMessage.Block]
    }

    private final class ActiveTurn {
        let id: UInt64
        var config: HTTPModelConfig
        let startedAt = ContinuousClock.now
        var consumer: Task<Void, Never>?
        var producer: Task<Void, Never>?
        /// A request of the turn was sent (not tracked for Codex, whose failures say so).
        var wentOut = false
        /// false: the last check before a request (`confirmConnection`) didn't find the connection usable.
        var isConfirmed = true
        var messageStarted = false
        var finished = false
        var text = ""
        var usage = HTTPUsage()
        var stopReason: String?
        /// Reset date reported by Codex after `.planLimitDetected` (nil when unavailable or unreliable).
        var planLimitReset: Date?
        /// The features left out of the request (grows when the server rejects one mid-turn).
        var disabledFeatures: Set<HTTPModelFeature>

        init(id: UInt64, config: HTTPModelConfig, disabledFeatures: Set<HTTPModelFeature>) {
            self.id = id
            self.config = config
            self.disabledFeatures = disabledFeatures
        }

        /// The config with the output limit the request actually used, for error messages.
        var effectiveConfig: HTTPModelConfig {
            var effective = config
            effective.maxTokens = HTTPModelRequestPlan(config: config, messages: [],
                                                       disabledFeatures: disabledFeatures).outputTokenLimit
            return effective
        }

        var durationMs: Int { HTTPModelSession.milliseconds(startedAt.duration(to: .now)) }
    }

    /// - Parameters:
    ///   - configProvider: Read at `start()`, `restart`, `warmUp()` and the start of every turn; keep it cheap
    ///     (cache the Keychain value). nil means no provider is configured; an error it throws (a key that can't
    ///     be used for this server) fails the start or the turn before anything is sent.
    ///   - urlSession: Tests inject a stubbed session. By default one ephemeral session is created and kept
    ///     for the lifetime of this object.
    ///   - effortStore: Where the `reasoning_effort` a model settled on is remembered across launches.
    public init(configProvider: @escaping @MainActor () throws -> HTTPModelConfig?, urlSession: URLSession? = nil,
                effortStore: ReasoningEffortStore = .standard) {
        self.configProvider = configProvider
        self.effortStore = effortStore
        self.lease = URLSessionLease(session: urlSession ?? Self.makeURLSession(), owned: urlSession == nil)
    }

    deinit {
        lease.retire()
    }

    /// An ephemeral session tuned for streaming: no caches, cookies or credential storage; connections are
    /// reused (HTTP/2 multiplexing over one TLS connection per host). Redirects to another origin are
    /// refused (`HTTPRedirectGuard`), so the API key never follows one.
    public nonisolated static func makeURLSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.waitsForConnectivity = false
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 600
        configuration.httpMaximumConnectionsPerHost = 4
        configuration.networkServiceType = .responsiveData
        return URLSession(configuration: configuration, delegate: HTTPRedirectGuard.shared, delegateQueue: nil)
    }

    // MARK: ClaudeSessioning

    /// Called at the start of every task, also while running.
    public func start() throws {
        guard !isRunning else {
            // A task the user starts now is meant for the account known now, unless it continues a conversation.
            // One whose account can't be identified is never continued.
            if active == nil, queue.isEmpty, history.isEmpty || historyAccount?.isUnidentified == true {
                forgetConversation()
                adoptKnownAccount()
            }
            return
        }
        let config = try validConfig()
        isRunning = true
        adoptKnownAccount()
        deliverLater([.initialized(sessionID: UUID().uuidString, model: config.model)])
        warmUp()
    }

    public func send(text: String, imageJPEG: Data?, priority: MessagePriority?) throws {
        if !isRunning { try start() }
        nextTurnID += 1
        let blocks: [HTTPChatMessage.Block] = TurnMessage.orderedParts(for: text, texts: [.text(text)],
                                                                     images: imageJPEG.map { [.jpeg($0)] } ?? [])
        queue.append(QueuedTurn(id: nextTurnID, connection: (try? validConfig()).map { Connection($0) }, blocks: blocks))
        if priority == .now, active != nil {
            interrupt() // Also starts the next queued turn.
        } else {
            startNextTurnIfIdle()
        }
    }

    public func interrupt() {
        guard let turn = active else { return }
        active = nil
        cancelTasks(of: turn)
        if !turn.text.isEmpty { history.append(.assistant(turn.text)) }
        dropHistoryOfUnknownAccount()
        var events: [ClaudeEvent] = []
        if turn.messageStarted { events.append(.messageStop) }
        events.append(.result(TurnResult(isError: false, subtype: "interrupted",
                                         text: turn.text.isEmpty ? nil : turn.text,
                                         durationMs: turn.durationMs, inputTokens: turn.usage.input,
                                         outputTokens: turn.usage.output, cacheReadTokens: turn.usage.cacheRead,
                                         terminalReason: "interrupted")))
        deliverLater(events)
        startNextTurnIfIdle()
    }

    /// Drops the conversation (in-flight and queued turns end silently, without results) and keeps running
    /// with the current configuration. The `ClaudeLaunchConfig` argument is ignored.
    public func restart(config: ClaudeLaunchConfig?) throws {
        dropEverything()
        let current: HTTPModelConfig
        do {
            current = try validConfig()
        } catch {
            isRunning = false
            throw error
        }
        isRunning = true
        adoptKnownAccount()
        deliverLater([.initialized(sessionID: UUID().uuidString, model: current.model)])
        warmUp()
    }

    public func shutdown() {
        dropEverything()
        isRunning = false
    }

    /// Codex accounts only: the server and key of the other providers are part of the agent's `ConnectionIdentity`.
    /// A request checks the account again before it goes out.
    public var accountHasChanged: Bool {
        historyConnection?.backend == .codex && historyAccount?.hasChanged(codexAccounts.snapshot) == true
    }

    /// Also true once something went to a Codex account that can't be identified, even while its reply arrives: the
    /// first reply still counts (`accountHasChanged`), but nothing may follow it, and "Try again" doesn't repeat it.
    public var accountMayHaveChanged: Bool {
        historyConnection?.backend == .codex && historyAccount?.mayHaveChanged(codexAccounts.snapshot) == true
    }

    // MARK: Warm-up

    /// Opens (or keeps open) the connection to the configured server so the next turn doesn't pay for DNS,
    /// TCP and TLS; for Ollama, loads the model into memory. Free (never a billed message), fire-and-forget,
    /// errors ignored, at most once per 20 s for the same server and model. Call it when the user is likely
    /// to start a task soon (panel opened, hotkey pressed, voice started).
    public func warmUp() {
        guard let config = try? configProvider(), config.validationError() == nil,
              let request = HTTPModelWire.warmUpRequest(for: config) else { return }
        let key = "\(config.backend.rawValue)|\(config.baseURL.absoluteString)|\(config.model)"
        let now = ContinuousClock.now
        if let last = lastWarmUp, last.key == key, last.at.duration(to: now) < warmUpInterval { return }
        lastWarmUp = (key, now)
        let lease = self.lease
        Task.detached(priority: .utility) {
            _ = try? await lease.withSession { try await $0.data(for: request, delegate: HTTPRedirectGuard.shared) }
        }
    }

    // MARK: Settings helpers

    /// Sends a tiny one-line prompt (thinking disabled) and reports whether it worked and how fast, with the
    /// same error messages a failed turn shows. For Settings' Test button.
    public nonisolated static func testConnection(_ config: HTTPModelConfig, urlSession: URLSession? = nil) async -> ModelConnectionTest {
        if let problem = config.validationError() {
            return ModelConnectionTest(ok: false, firstTokenMs: nil, totalMs: nil,
                                       message: problem.errorDescription ?? L10n.tr("http.error.check_settings"))
        }
        var probe = config
        probe.systemPrompt = "You are a connection test. Reply with exactly one word."
        // A neutral probe: no example exchange (`agentConfig` adds Glide's, a sample task with a screen).
        probe.exampleUser = ""
        probe.exampleReply = ""
        // Reasoning models spend output tokens on reasoning before the first visible one; the request plan
        // raises the limit further whenever reasoning may be on (also after a rejected "don't think" setting).
        probe.maxTokens = config.backend == .openAI ? 512 : 64
        probe.disableThinking = true
        probe.promptCaching = false
        probe.compactOlderScreens = false
        let plan = HTTPModelRequestPlan(config: probe, messages: [.user([.text("Reply with the word: ready")])])
        let session = urlSession ?? makeURLSession()
        defer { if urlSession == nil { session.finishTasksAndInvalidate() } }

        let clock = ContinuousClock()
        let started = clock.now
        var firstTokenMs: Int?
        var reply = ""
        do {
            try await HTTPModelTransport.run(plan, session: session, retry: .none) { event in
                guard case let .text(text) = event else { return }
                if firstTokenMs == nil { firstTokenMs = milliseconds(started.duration(to: clock.now)) }
                reply += text
            }
        } catch {
            return ModelConnectionTest(ok: false, firstTokenMs: firstTokenMs,
                                       totalMs: milliseconds(started.duration(to: clock.now)),
                                       message: HTTPModelErrors.message(for: error, config: config),
                                       reason: HTTPModelErrors.reason(for: error, config: config))
        }
        let totalMs = milliseconds(started.duration(to: clock.now))
        var message = L10n.format("http.test.connected", config.providerName, config.model)
        if let firstTokenMs {
            message += L10n.format("http.test.first_token", String(firstTokenMs))
        } else {
            message += L10n.tr("http.test.empty_reply")
        }
        return ModelConnectionTest(ok: true, firstTokenMs: firstTokenMs, totalMs: totalMs, message: message)
    }

    /// Names of the models installed in Ollama (`GET /api/tags`); empty on any error.
    public nonisolated static func ollamaModels(baseURL: URL, urlSession: URLSession? = nil) async -> [String] {
        let session = urlSession ?? makeURLSession()
        defer { if urlSession == nil { session.finishTasksAndInvalidate() } }
        var request = URLRequest(url: HTTPModelWire.ollamaURL(baseURL, path: "/api/tags"),
                                 cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 5)
        request.httpMethod = "GET"
        guard let (data, response) = try? await session.data(for: request, delegate: HTTPRedirectGuard.shared),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let models = object["models"] as? [[String: Any]] else { return [] }
        return models.compactMap { $0["name"] as? String ?? $0["model"] as? String }
    }

    /// The models the provider offers, sorted and deduplicated, for Settings' model picker:
    /// - `modelsURL` given: an OpenAI-format list (`data[].id`) fetched from it (with the key as a bearer
    ///   token when there is one);
    /// - `.openAI`: `GET {base}/models`; `.anthropicAPI`: `GET {base}/v1/models` with the config's key
    ///   headers; `.ollama`: `GET /api/tags`.
    ///
    /// The model name in `config` may be empty. Throws `ModelListingError` with the same kind of actionable
    /// message a failed turn shows (never containing the key).
    public nonisolated static func listModels(_ config: HTTPModelConfig, modelsURL: URL? = nil,
                                              urlSession: URLSession? = nil) async throws -> [String] {
        if config.backend == .codex {
            do {
                return try await CodexTransport.listModels()
            } catch let failure as CodexFailure {
                throw ModelListingError(message: failure.errorDescription ?? L10n.tr("http.error.codex_list_failed"))
            }
        }
        if let problem = config.endpointValidationError(), modelsURL == nil || problem != .missingAPIKey(provider: config.providerName) {
            throw ModelListingError(message: problem.errorDescription ?? L10n.tr("http.error.check_settings"))
        }
        // The key belongs to the base URL's server: a list published elsewhere is asked without it.
        var listing = config
        if let modelsURL, !HTTPRedirectGuard.allowsRedirect(from: config.baseURL, to: modelsURL) { listing.apiKey = "" }
        let request = HTTPModelWire.modelsRequest(for: listing, modelsURL: modelsURL)
        let session = urlSession ?? makeURLSession()
        defer { if urlSession == nil { session.finishTasksAndInvalidate() } }
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request, delegate: HTTPRedirectGuard.shared)
        } catch let error as URLError {
            throw ModelListingError(message: HTTPModelErrors.transportMessage(code: error.code.rawValue, config: config))
        }
        guard let http = response as? HTTPURLResponse else {
            throw ModelListingError(message: HTTPModelErrors.message(for: HTTPModelFailure.invalidResponse, config: config))
        }
        if let redirect = HTTPRedirectGuard.failure(for: http, request: request) {
            throw ModelListingError(message: HTTPModelErrors.message(for: redirect, config: config))
        }
        let body = String(decoding: data, as: UTF8.self)
        guard (200..<300).contains(http.statusCode) else {
            throw ModelListingError(message: HTTPModelErrors.listingMessage(status: http.statusCode, body: body,
                                                                            url: request.url, config: config),
                                    reason: ModelListingError.reason(forStatus: http.statusCode))
        }
        guard let names = HTTPModelWire.modelNames(inListBody: data, listURL: request.url ?? config.baseURL) else {
            throw ModelListingError(message: L10n.format("http.error.list_unreadable", config.providerName))
        }
        return Array(Set(names)).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    // MARK: Test hooks

    /// A copy of the conversation as it will be sent next.
    var historySnapshot: [HTTPChatMessage] { history }

    /// Change lists need the full element list they build on. Older screens are compacted or dropped only
    /// once the history outgrows its budget (`HTTPModelHistory.budgeted`; the newest full list is spared from
    /// compaction), so this turns false when the history passes 60% of the budget, well before that.
    public var keepsEarlierScreens: Bool {
        guard let config = try? configProvider() else { return true }
        return HTTPModelHistory.estimatedTokens(history) < config.effectiveHistoryTokenBudget * 6 / 10
    }
    var queuedTurnCount: Int { queue.count }
    var hasActiveTurn: Bool { active != nil }

    // MARK: Turns

    private func validConfig() throws -> HTTPModelConfig {
        guard let config = try configProvider() else { throw HTTPModelSessionError.notConfigured }
        if let problem = config.validationError() { throw problem }
        return config
    }

    private func modelKey(_ config: HTTPModelConfig) -> String {
        "\(config.backend.rawValue)|\(config.baseURL.host ?? "")|\(config.model)"
    }

    /// The features left out of requests for `config`'s model: those its server rejected, and images when
    /// the model can't read them.
    private func disabledFeatures(for config: HTTPModelConfig) -> Set<HTTPModelFeature> {
        let key = modelKey(config)
        var disabled = Set(rejectedFeatures.compactMap { $0.value.contains(key) ? $0.key : nil })
        if !config.sendsImages { disabled.insert(.images) }
        return disabled
    }

    /// The configured `reasoning_effort`, or the lower step the ladder reached for this model earlier (this
    /// session or a previous launch). Applied to the whole config so the output limit matches it.
    private func effectiveReasoningEffort(for config: HTTPModelConfig) -> String? {
        let remembered = loweredEffort[modelKey(config)] ?? effortStore.effort(for: config)
        return ReasoningEffortLadder.resolved(configured: config.reasoningEffort, remembered: remembered)
    }

    private func startNextTurnIfIdle() {
        while active == nil, isRunning, !queue.isEmpty {
            let next = queue.removeFirst()
            let config: HTTPModelConfig
            do {
                config = try validConfig()
            } catch HTTPModelSessionError.connectionChanged {
                connectionChanged(HTTPModelSessionError.connectionChanged, wasSent: false, durationMs: 0, usage: HTTPUsage())
                return
            } catch {
                // The provider changed under us (key removed…): this turn fails, the next one may still run.
                // Its text isn't kept either: nothing says which connection it would be sent on later.
                let message = (error as? LocalizedError)?.errorDescription ?? L10n.tr("http.error.check_model_settings")
                deliverLater(failureEvents(message: message, durationMs: 0, usage: HTTPUsage()))
                continue
            }
            begin(next, config: config)
        }
    }

    private func begin(_ next: QueuedTurn, config original: HTTPModelConfig) {
        let connection = Connection(original)
        // It waited behind another turn, and the connection changed meanwhile: it stays with the one it was meant for.
        guard next.connection == connection else {
            connectionChanged(HTTPModelSessionError.connectionChanged, wasSent: false, durationMs: 0, usage: HTTPUsage())
            return
        }
        // `AgentController` starts a new conversation when the connection changes; whatever it misses stops here.
        if historyConnection != connection { forgetConversation() }
        historyConnection = connection

        var account: CodexConversationAccount?
        var expectedAccount: UInt64?
        if original.backend == .codex {
            let known = codexAccounts.snapshot
            let owner = historyAccount ?? CodexConversationAccount(launchedWith: known)
            historyAccount = owner
            switch owner.continuation(known) {
            case let .expect(revision):
                expectedAccount = revision
            case .changed:
                connectionChanged(CodexFailure.accountChanged, wasSent: false, durationMs: 0, usage: HTTPUsage())
                return
            }
            account = owner
        }

        var config = original
        config.reasoningEffort = effectiveReasoningEffort(for: original)
        let disabled = disabledFeatures(for: config)
        // A model that can't see images keeps the note in the history, not the screenshot.
        let blocks = disabled.contains(.images) ? HTTPModelHistory.withoutImages(next.blocks) : next.blocks
        history = HTTPModelHistory.appendingUser(blocks, to: history, compactOlderScreens: config.compactOlderScreens)
        history = HTTPModelHistory.trimmed(history, maxTurns: historyTurnLimit, targetTurns: historyTrimTarget)
        history = HTTPModelHistory.budgeted(history, budgetTokens: config.effectiveHistoryTokenBudget)
        if blocks != next.blocks, next.blocks.contains(where: { if case .jpeg = $0 { return true } else { return false } }),
           HTTPModelHistory.isAgentTask(history) {
            deliverLater([.pictureNotRead])
        }

        let codexAccount = account
        let expectedRevision = expectedAccount
        let accounts = codexAccounts
        let turn = ActiveTurn(id: next.id, config: config, disabledFeatures: disabled)
        active = turn
        let plan = HTTPModelRequestPlan(config: config, messages: history, disabledFeatures: disabled)
        let (stream, continuation) = AsyncThrowingStream.makeStream(of: HTTPStreamEvent.self)
        let lease = self.lease
        let retry = retryPolicy
        let sleep = retrySleep
        let confirmConnection: @Sendable () async throws -> Void = { [weak self] in
            guard let self else { throw CancellationError() }
            try await self.confirmConnection(connection, turnID: next.id)
        }
        let producer = Task.detached(priority: .userInitiated) {
            do {
                if let codexAccount {
                    // The account is read again in the process that runs the turn, before it gets anything.
                    // Another one than expected ends the turn: only the user can send it there.
                    try await CodexTransport.run(plan, expectedAccountRevision: expectedRevision) { event in
                        codexAccount.noteAnswer(accounts.snapshot)
                        continuation.yield(event)
                    }
                    continuation.finish()
                    return
                }
                try await lease.withSession { session in
                    try await HTTPModelTransport.run(plan, session: session, retry: retry, sleep: sleep,
                                                     beforeSending: confirmConnection) {
                        continuation.yield($0)
                    }
                }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
        continuation.onTermination = { _ in producer.cancel() }
        turn.producer = producer
        let turnID = turn.id
        turn.consumer = Task { [weak self] in
            do {
                for try await event in stream {
                    guard let self else { return }
                    self.receive(event, turnID: turnID)
                }
                self?.streamEnded(turnID: turnID, error: nil)
            } catch {
                self?.streamEnded(turnID: turnID, error: error)
            }
        }
    }

    /// The turn `turnID` if it is still the one running.
    private func liveTurn(_ turnID: UInt64) -> ActiveTurn? {
        guard let turn = active, turn.id == turnID, !turn.finished else { return nil }
        return turn
    }

    private func receive(_ event: HTTPStreamEvent, turnID: UInt64) {
        guard let turn = liveTurn(turnID) else { return }
        switch event {
        case .started:
            if !turn.messageStarted {
                turn.messageStarted = true
                outbox.append(.messageStart)
            }
        case let .text(text):
            if !turn.messageStarted {
                turn.messageStarted = true
                outbox.append(.messageStart)
            }
            turn.text += text
            outbox.append(.textDelta(text))
        case let .usage(usage):
            turn.usage.merge(usage)
        case let .stopReason(reason):
            turn.stopReason = reason
        case let .featureRejected(feature):
            rejectedFeatures[feature, default: []].insert(modelKey(turn.config))
            turn.disabledFeatures.insert(feature)
            if feature == .images {
                history = HTTPModelHistory.withoutImages(history)
                if HTTPModelHistory.isAgentTask(history) { outbox.append(.pictureNotRead) }
            }
            if feature == .reasoningEffort {
                // Every step of the ladder was rejected: the field is left out, and nothing is remembered.
                loweredEffort[modelKey(turn.config)] = nil
                effortStore.forget(for: turn.config)
            }
            modelLog.info("\(turn.config.providerName, privacy: .public) rejected \(feature.rawValue, privacy: .public) for \(turn.config.model, privacy: .public); sending without it")
        case let .effortLowered(effort):
            loweredEffort[modelKey(turn.config)] = effort
            effortStore.remember(effort, for: turn.config)
            turn.config.reasoningEffort = effort
            modelLog.info("\(turn.config.providerName, privacy: .public) rejected the reasoning effort for \(turn.config.model, privacy: .public); trying \(effort, privacy: .public)")
        case .planLimitDetected:
            outbox.append(.planLimitDetected)
        case let .planLimitReset(resetsAt):
            turn.planLimitReset = resetsAt
        case .finished:
            complete(turn)
        }
        flushOutbox()
    }

    private func streamEnded(turnID: UInt64, error: Error?) {
        guard let turn = liveTurn(turnID) else { return }
        fail(turn, error: error ?? HTTPModelFailure.truncated)
        flushOutbox()
    }

    private func complete(_ turn: ActiveTurn) {
        guard !turn.text.isEmpty else {
            fail(turn, error: HTTPModelFailure.emptyReply(stopReason: turn.stopReason))
            return
        }
        turn.finished = true
        active = nil
        history.append(.assistant(turn.text))
        // A reply cut off by the output limit mid-line is not a complete message: its last line must not run
        // (`click #1` of `click #12`), so no `messageStop` (which would parse it) and a reason saying why.
        // (Ollama reports the limit as "length".)
        let hitLimit = turn.stopReason == "max_tokens" || turn.stopReason == "length"
        let cutOffMidLine = hitLimit && !turn.text.hasSuffix("\n")
        if turn.messageStarted, !cutOffMidLine { outbox.append(.messageStop) }
        outbox.append(.assistant(text: turn.text, synthetic: false))
        outbox.append(.result(TurnResult(isError: false, subtype: "success", text: turn.text,
                                         durationMs: turn.durationMs, inputTokens: turn.usage.input,
                                         outputTokens: turn.usage.output, cacheReadTokens: turn.usage.cacheRead,
                                         terminalReason: cutOffMidLine ? TurnResult.outputLimitReason : "completed")))
        // The producer may still be reading the stream's last bytes; let it finish on its own so the
        // connection stays reusable.
        startNextTurnIfIdle()
    }

    private func fail(_ turn: ActiveTurn, error: Error) {
        turn.finished = true
        active = nil
        cancelTasks(of: turn)
        let effective = turn.effectiveConfig
        var message = HTTPModelErrors.message(for: error, config: effective)
        let codexFailure = error as? CodexFailure
        if codexFailure == .accountChanged || codexFailure == .accountChangedDuringTurn
            || error as? HTTPModelSessionError == .connectionChanged {
            let wasSent = turn.wentOut || codexFailure == .accountChangedDuringTurn
            modelLog.info("The connection changed (turn sent: \(wasSent, privacy: .public)): nothing more is sent")
            connectionChanged(error, wasSent: wasSent, durationMs: turn.durationMs, usage: turn.usage)
            return
        }
        let reason: String
        if HTTPModelErrors.reason(for: error, config: effective) == .dataRetentionRequired {
            reason = TurnResult.dataRetentionRefusalReason
            if let overrideMessage = onDataRetentionRefusal?(effective) {
                message = overrideMessage
            }
        } else {
            reason = TurnResult.modelAPIErrorReason
        }
        modelLog.error("Turn failed (\(turn.config.providerName, privacy: .public), \(turn.config.model, privacy: .public)): \(Self.logDescription(error), privacy: .public)")
        // Keep roles alternating: partial output stays as the assistant's reply; with none, the next user
        // message merges into this one.
        if !turn.text.isEmpty { history.append(.assistant(turn.text)) }
        // The key or the configuration is gone: nothing says which connection the conversation would go on with.
        if !turn.isConfirmed { forgetConversation() }
        dropHistoryOfUnknownAccount()
        let errorKind: TurnErrorKind?
        if case .usageLimit = codexFailure {
            errorKind = .planLimit(resetsAt: turn.planLimitReset)
        } else {
            errorKind = nil
        }
        outbox.append(contentsOf: failureEvents(message: message, durationMs: turn.durationMs, usage: turn.usage,
                                                reason: reason, errorKind: errorKind))
        startNextTurnIfIdle()
    }

    /// The conversation may belong to another account: drops it and fails the turn, and every queued one, which are
    /// never sent. `wasSent`: the turn itself had gone out already.
    private func connectionChanged(_ error: Error, wasSent: Bool, durationMs: Int, usage: HTTPUsage) {
        let message = (error as? LocalizedError)?.errorDescription ?? L10n.tr("http.error.check_settings")
        let unsent = queue.count
        queue.removeAll()
        forgetConversation()
        historyAccount = .refusing() // Until the next `start()`: the user's next task.
        let reasons = [wasSent ? TurnResult.connectionLostReason : TurnResult.connectionChangedReason]
            + Array(repeating: TurnResult.connectionChangedReason, count: unsent)
        for reason in reasons {
            deliverLater(failureEvents(message: message, durationMs: durationMs, usage: usage, reason: reason))
        }
    }

    /// Called before every request of a turn, the first included: throws unless it still goes out on `connection`, the
    /// one the turn was begun with.
    private func confirmConnection(_ connection: Connection, turnID: UInt64) throws {
        guard let turn = liveTurn(turnID) else { throw CancellationError() }
        turn.isConfirmed = false
        guard Connection(try validConfig()) == connection else { throw HTTPModelSessionError.connectionChanged }
        turn.isConfirmed = true
        turn.wentOut = true
    }

    private func forgetConversation() {
        history.removeAll()
        historyConnection = nil
    }

    private func adoptKnownAccount() { historyAccount = CodexConversationAccount(launchedWith: codexAccounts.snapshot) }

    /// A Codex turn ended before any answer while no account was known: nothing says whom its text was for, or
    /// whether the first account read from now on is the same one. When that read couldn't identify the account, the
    /// turn may have gone to it: the conversation then counts as one with an unidentified account.
    private func dropHistoryOfUnknownAccount() {
        guard historyConnection?.backend == .codex, historyAccount?.isUndetermined == true else { return }
        history.removeAll()
        historyAccount = CodexConversationAccount.afterUnansweredTurn(codexAccounts.snapshot)
    }

    private func failureEvents(message: String, durationMs: Int, usage: HTTPUsage,
                               reason: String = TurnResult.modelAPIErrorReason,
                               errorKind: TurnErrorKind? = nil) -> [ClaudeEvent] {
        [.assistant(text: message, synthetic: true),
         .result(TurnResult(isError: true, subtype: "error", text: message, durationMs: durationMs,
                            inputTokens: usage.input, outputTokens: usage.output, cacheReadTokens: usage.cacheRead,
                            terminalReason: reason, errorKind: errorKind))]
    }

    private func cancelTasks(of turn: ActiveTurn) {
        turn.consumer?.cancel()
        turn.producer?.cancel()
    }

    /// Cancels the running and queued turns and pending events without reporting anything.
    private func dropEverything() {
        if let turn = active {
            turn.finished = true
            cancelTasks(of: turn)
        }
        active = nil
        queue.removeAll()
        outbox.removeAll()
        forgetConversation()
    }

    // MARK: Event delivery

    /// Queues events and delivers them on a later main-actor turn (never from inside the caller's call).
    private func deliverLater(_ events: [ClaudeEvent]) {
        outbox.append(contentsOf: events)
        guard !flushScheduled else { return }
        flushScheduled = true
        Task { [weak self] in
            guard let self else { return }
            self.flushScheduled = false
            self.flushOutbox()
        }
    }

    /// Delivers queued events in order. Re-entrant calls (a handler calling back into the session) only
    /// queue; the outer loop delivers them after the handler returns.
    private func flushOutbox() {
        guard !isFlushing else { return }
        isFlushing = true
        defer { isFlushing = false }
        while !outbox.isEmpty {
            let event = outbox.removeFirst()
            eventHandler?(event)
        }
    }

    // MARK: Helpers

    private static func logDescription(_ error: Error) -> String {
        switch error {
        case let failure as HTTPModelFailure:
            switch failure {
            case let .api(status, type, _, code):
                return "api status=\(status.map(String.init) ?? "-") type=\(type ?? "-") code=\(code.map(String.init) ?? "-")"
            case let .transport(code): return "transport \(code)"
            case .truncated: return "truncated"
            case let .emptyReply(reason): return "empty reply (\(reason ?? "-"))"
            case .invalidResponse: return "invalid response"
            case .invalidRequest: return "invalid request"
            case .redirected: return "redirected to another origin"
            }
        case let error as HTTPModelSessionError:
            return "config: \(error)"
        case let error as CodexFailure:
            return "codex: \(error.logDescription)"
        default:
            return String(describing: type(of: error))
        }
    }

    nonisolated static func milliseconds(_ duration: Duration) -> Int {
        let parts = duration.components
        return Int(parts.seconds) * 1000 + Int(parts.attoseconds / 1_000_000_000_000_000)
    }
}

/// Why `HTTPModelSession.listModels` failed, as a message for the user.
public struct ModelListingError: Error, LocalizedError, Equatable, Sendable {
    /// What the server said, as far as it matters for the next step. Never derived from the key.
    public enum Reason: Sendable, Equatable {
        /// The list address answered 404: the server may still take a model id typed by hand.
        case notFound
        /// 401 or 403: the key or account may not list (or use) models. Typing an id doesn't get around that.
        case accessDenied
        case other
    }

    public var message: String
    public var reason: Reason

    public init(message: String, reason: Reason = .other) {
        self.message = message
        self.reason = reason
    }

    /// The reason a failed list request with this HTTP status has.
    public static func reason(forStatus status: Int) -> Reason {
        switch status {
        case 404: return .notFound
        case 401, 403: return .accessDenied
        default: return .other
        }
    }

    public var errorDescription: String? { message }
}

/// The `URLSession` shared by one `HTTPModelSession`'s turns and warm-ups. Creating a task on an invalidated
/// `URLSession` raises an Objective-C exception (a crash), so an owned session is invalidated only once no
/// request is about to use it, and a retired lease refuses new work.
private final class URLSessionLease: @unchecked Sendable {
    private let session: URLSession
    private let owned: Bool
    private let lock = NSLock()
    private var users = 0
    private var retired = false

    init(session: URLSession, owned: Bool) {
        self.session = session
        self.owned = owned
    }

    /// Runs `body` with the session; throws `CancellationError` once the lease is retired.
    func withSession<T>(_ body: (URLSession) async throws -> T) async throws -> T {
        guard checkOut() else { throw CancellationError() }
        defer { checkIn() }
        return try await body(session)
    }

    /// No new work starts; an owned session is invalidated as soon as the last request finishes.
    func retire() {
        lock.lock()
        retired = true
        let idle = users == 0
        lock.unlock()
        if idle, owned { session.invalidateAndCancel() }
    }

    private func checkOut() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !retired else { return false }
        users += 1
        return true
    }

    private func checkIn() {
        lock.lock()
        users -= 1
        let invalidate = retired && users == 0
        lock.unlock()
        if invalidate, owned { session.invalidateAndCancel() }
    }
}
