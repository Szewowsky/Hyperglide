import Foundation

/// The model backend for OpenCode (opencode.ai): runs `opencode serve` in the background
/// (`OpenCodeServerProcess`) and talks to it over its local HTTP API. A drop-in replacement for
/// `ClaudeSession`, with the same contract as `HTTPModelSession`:
/// - every `send` produces exactly one `.result`, in order, even on failure;
/// - a `send` while a turn is running is queued and runs after it;
/// - `interrupt()` aborts the running turn, which then reports `.result(subtype: "interrupted")`;
/// - `restart` / `shutdown` drop everything silently;
/// - every tool permission request (`permission.asked`) is rejected; the agent's only tool, `read`, never
///   runs (see `OpenCodeCLI.agentPermissions` for why it is offered at all).
///
/// OpenCode keeps the conversation (one OpenCode session per Glide conversation). The configuration is
/// an `HTTPModelConfig` of the `.opencode` preset: its `model` is an OpenCode model id, its system prompt
/// and example exchange become the "glide" agent's prompt (a changed prompt relaunches the server).
/// OpenCode's own retries are not waited for: a turn that OpenCode starts retrying (rate limit, the free
/// tier's limit, a server error) fails at once with OpenCode's message.
@MainActor
public final class OpenCodeSession: ClaudeSessioning {
    public var eventHandler: ((ClaudeEvent) -> Void)?
    /// Never called: a server that exits fails every pending turn (`loseServer`), and the next `start` launches another.
    public var terminationHandler: ((String?) -> Void)?
    public private(set) var isRunning = false

    private let configProvider: @MainActor () -> HTTPModelConfig?
    private let locate: @Sendable () async -> String?
    private let supportDirectory: URL
    private let signInFile: URL
    private let urlSession: URLSession
    private let streamSession: URLSession

    private var server: OpenCodeServerProcess?
    /// The sign-ins as they were when the conversation began, just before its server was launched. A server relaunched
    /// in the middle of a conversation doesn't replace them. nil: there was no conversation yet.
    private var signIns: OpenCodeSignInMark?
    /// Whether `server` is of a version whose sign-ins show in `signInFile`; nil until it was asked.
    private var signInsAreInFile: Bool?
    /// Something of the conversation was sent, so adding to it needs proof that the account is the same.
    private var conversationStarted = false
    /// Why the server, and the conversation with it, is gone: whatever is sent before the next conversation begins
    /// (`start` or `restart`) fails with it. Warming up launches a server, but begins nothing.
    private var lossMessage: String?
    private var launchTask: Task<Void, Never>?
    private var eventTask: Task<Void, Never>?
    private var sessionID: String?
    /// The conversation is about a task from an agent.
    private var isAgentTask = false
    private var generation: UInt64 = 0

    private var queue: [QueuedTurn] = []
    private var active: ActiveTurn?
    private var nextTurnID: UInt64 = 0
    private var outbox: [ClaudeEvent] = []
    private var isFlushing = false
    private var flushScheduled = false

    private struct QueuedTurn {
        let id: UInt64
        let text: String
        let imageJPEG: Data?
    }

    private final class ActiveTurn {
        let id: UInt64
        let config: HTTPModelConfig
        var reader: OpenCodeTurnReader
        let startedAt = ContinuousClock.now
        var promptTask: Task<Void, Never>?
        /// Its message was handed to the server, or may have been.
        var wentOut = false
        var sawBusy = false
        var messageStarted = false
        var text = ""
        var input: Int?
        var output: Int?
        var cacheRead: Int?
        var finish: String?
        /// Tools the model tried to call this turn (each one rejected).
        var rejectedTools: [String] = []

        init(id: UInt64, config: HTTPModelConfig, sessionID: String) {
            self.id = id
            self.config = config
            self.reader = OpenCodeTurnReader(sessionID: sessionID)
        }

        var durationMs: Int { HTTPModelSession.milliseconds(startedAt.duration(to: .now)) }
    }

    public convenience init(configProvider: @escaping @MainActor () -> HTTPModelConfig?) {
        self.init(configProvider: configProvider, locate: { await OpenCodeCLI.resolve() },
                  supportDirectory: OpenCodeCLI.supportDirectory(), signInFile: OpenCodeCLI.signInFile())
    }

    /// Designated initializer with the CLI and its folders replaceable (tests run a scripted server).
    init(configProvider: @escaping @MainActor () -> HTTPModelConfig?, locate: @escaping @Sendable () async -> String?,
         supportDirectory: URL, signInFile: URL) {
        self.configProvider = configProvider
        self.locate = locate
        self.supportDirectory = supportDirectory
        self.signInFile = signInFile
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForRequest = 30
        urlSession = URLSession(configuration: configuration)
        let streaming = URLSessionConfiguration.ephemeral
        streaming.urlCache = nil
        streaming.httpCookieStorage = nil
        streaming.urlCredentialStorage = nil
        streaming.timeoutIntervalForRequest = 60 // The server sends a heartbeat every 10 s.
        streaming.timeoutIntervalForResource = 7 * 24 * 3600
        streamSession = URLSession(configuration: streaming)
    }

    deinit {
        server?.stop()
    }

    // MARK: ClaudeSessioning

    public func start() throws {
        guard !isRunning else { return }
        _ = try validConfig()
        lossMessage = nil
        isRunning = true
        launchIfNeeded()
    }

    public func send(text: String, imageJPEG: Data?, priority: MessagePriority?) throws {
        if let lossMessage {
            // It may belong to the conversation that is gone, so it doesn't start another one.
            deliverLater(failureEvents(message: lossMessage, durationMs: 0, reason: TurnResult.connectionUnavailableReason))
            return
        }
        try start()
        nextTurnID += 1
        queue.append(QueuedTurn(id: nextTurnID, text: text, imageJPEG: imageJPEG))
        if priority == .now, active != nil {
            interrupt()
        } else {
            startNextTurnIfIdle()
        }
    }

    public func interrupt() {
        guard let turn = active else { return }
        active = nil
        turn.promptTask?.cancel()
        abortOpenCodeSession()
        var events: [ClaudeEvent] = []
        if turn.messageStarted { events.append(.messageStop) }
        events.append(.result(TurnResult(isError: false, subtype: "interrupted", text: turn.text.isEmpty ? nil : turn.text,
                                         durationMs: turn.durationMs, inputTokens: turn.input, outputTokens: turn.output,
                                         cacheReadTokens: turn.cacheRead, terminalReason: "interrupted")))
        deliverLater(events)
        startNextTurnIfIdle()
    }

    /// Drops the conversation and continues in a new OpenCode session (relaunching the server if the
    /// prompt or OpenCode's sign-ins changed). The `ClaudeLaunchConfig` argument is ignored.
    public func restart(config: ClaudeLaunchConfig?) throws {
        dropTurns()
        do {
            _ = try validConfig()
        } catch {
            isRunning = false
            throw error
        }
        isRunning = true
        let sameAccount = !signInMayHaveChanged
        lossMessage = nil
        sessionID = nil
        conversationStarted = false
        isAgentTask = false
        if let server, server.isRunning, server.agentPrompt == currentAgentPrompt(), sameAccount {
            createSession(generation: generation, server: server)
        } else {
            stopServer()
            launchIfNeeded()
        }
    }

    public func shutdown() {
        dropTurns()
        stopServer()
        isRunning = false
        lossMessage = nil
        conversationStarted = false
        isAgentTask = false
        signIns = nil
    }

    /// `shutdown`, then waits until the server it had, or was starting, exited, for at most `limit` (a connection test
    /// removes its folder after). A launch whose lookup of the binary returns later starts nothing: it was cancelled.
    func shutdownAndWait(limit: Duration = .seconds(5)) async {
        let server = self.server
        let launch = launchTask
        shutdown()
        let done = OpenCodeFirst<Void>()
        Task.detached {
            await launch?.value
            await server?.stopped()
            done.resolve(())
        }
        let timer = Task.detached {
            try? await Task.sleep(for: limit)
            done.resolve(())
        }
        await done.value()
        timer.cancel()
    }

    /// Starts the server ahead of the first task (it takes about a second, and OpenCode's first step pays
    /// for loading its model catalog).
    public func warmUp() {
        guard isRunning || (try? validConfig()) != nil else { return }
        isRunning = true
        launchIfNeeded()
    }

    // MARK: Server

    /// Whether OpenCode's sign-in file changed since the conversation began (`OpenCodeSignInMark`). The server keeps
    /// API keys it read at its start, but reads ChatGPT and Copilot sign-ins again for every request: the old
    /// server can go on with the old account, or hand this conversation to the new one. A renewed token looks the
    /// same as another sign-in, and ends the conversation too.
    public var accountHasChanged: Bool {
        signIns.map { $0 != OpenCodeSignInMark(file: signInFile) } ?? false
    }

    /// Also true once something was sent while nothing proves whose account it is now: the server is gone, the file
    /// can't be looked at, or the server keeps its sign-ins elsewhere or didn't say its version.
    public var accountMayHaveChanged: Bool { lossMessage != nil || signInMayHaveChanged }

    private var signInMayHaveChanged: Bool {
        guard let signIns else { return false }
        let now = OpenCodeSignInMark(file: signInFile)
        return now != signIns || (conversationStarted && !(signInsAreInFile == true && now.isSame(as: signIns)))
    }

    private func validConfig() throws -> HTTPModelConfig {
        guard let config = configProvider() else { throw HTTPModelSessionError.notConfigured }
        if config.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw HTTPModelSessionError.missingModel(provider: "OpenCode")
        }
        return config
    }

    private func currentAgentPrompt() -> String {
        guard let config = configProvider() else { return "" }
        return OpenCodeCLI.agentPrompt(systemPrompt: config.systemPrompt, exampleUser: config.exampleUser,
                                       exampleReply: config.exampleReply)
    }

    private func launchIfNeeded() {
        guard launchTask == nil, server == nil || server?.isRunning == false else { return }
        generation += 1
        let gen = generation
        let prompt = currentAgentPrompt()
        let owner = WeakOwner(self)
        let locate = self.locate
        let supportDirectory = self.supportDirectory
        // Before the launch: a sign-in while the server starts counts as a change. Turns already waiting, and a
        // conversation that goes on, keep the mark they began with.
        if signIns == nil || (queue.isEmpty && !conversationStarted) { signIns = OpenCodeSignInMark(file: signInFile) }
        launchTask = Task { [weak self] in
            do {
                guard let executable = await locate() else { throw OpenCodeError.notInstalled }
                let server = try await OpenCodeServerProcess.launch(executable: executable, agentPrompt: prompt,
                                                                    supportDirectory: supportDirectory) {
                    Task { @MainActor in owner.value?.serverExited(generation: gen) }
                }
                guard let self, self.generation == gen else {
                    server.stop()
                    await server.stopped()
                    return
                }
                self.launchTask = nil
                self.server = server
                self.startEventStream(server: server, generation: gen)
                self.createSession(generation: gen, server: server)
            } catch {
                guard let self, self.generation == gen else { return }
                self.loseServer(message: (error as? LocalizedError)?.errorDescription ?? L10n.tr("opencode.error.not_started"))
            }
        }
    }

    private func createSession(generation gen: UInt64, server: OpenCodeServerProcess) {
        Task { [weak self] in
            do {
                if self?.signInsAreInFile == nil {
                    let version = try? await self?.call(server, "GET", path: "/global/health", timeout: 5)?["version"] as? String
                    guard let self, self.generation == gen else { return }
                    self.signInsAreInFile = OpenCodeCLI.keepsSignInsInFile(version: version)
                }
                let created = try await self?.post(server, path: "/session", body: ["title": "Hyperglide"])
                guard let self, self.generation == gen else { return }
                guard let id = created?["id"] as? String else { throw OpenCodeError.failed(L10n.tr("opencode.error.no_session")) }
                self.sessionID = id
                self.deliverLater([.initialized(sessionID: id, model: (try? self.validConfig().model) ?? "")])
                self.startNextTurnIfIdle()
            } catch {
                guard let self, self.generation == gen else { return }
                // Only an HTTP code or a fixed message: a transport error can quote the server's address.
                self.loseServer(message: error is OpenCodeError ? L10n.format("opencode.error.prefix", (error as? LocalizedError)?.errorDescription ?? "")
                                                                : L10n.tr("opencode.error.no_session"))
            }
        }
    }

    private func stopServer() {
        generation += 1
        launchTask?.cancel()
        launchTask = nil
        eventTask?.cancel()
        eventTask = nil
        server?.stop()
        server = nil
        signInsAreInFile = nil
        sessionID = nil
    }

    private func serverExited(generation gen: UInt64) {
        guard generation == gen else { return }
        // Before it said where it listens, it didn't start: `launch` fails with the same words, whichever comes first.
        loseServer(message: server == nil ? OpenCodeError.launchFailed("").errorDescription ?? L10n.tr("opencode.error.not_started")
                                          : L10n.tr("opencode.error.stopped"))
    }

    /// The server didn't start or is gone, and the conversation with it. Every pending turn fails, once, and none is
    /// sent again: not by itself, and not to the server launched next, which may be signed in with another account.
    private func loseServer(message: String) {
        openCodeLog.error("The OpenCode server is gone; \(self.queue.count, privacy: .public) message(s) were waiting")
        let turn = active
        let unsent = queue.count
        turn?.promptTask?.cancel()
        active = nil
        queue.removeAll()
        stopServer() // Nothing this server still reports counts from here on.
        isRunning = false
        lossMessage = message
        conversationStarted = false
        signIns = nil
        if let turn {
            outbox.append(contentsOf: failureEvents(message: message, durationMs: turn.durationMs, reason: turn.wentOut
                ? TurnResult.connectionLostReason : TurnResult.connectionUnavailableReason))
        }
        for _ in 0..<unsent {
            outbox.append(contentsOf: failureEvents(message: message, durationMs: 0, reason: TurnResult.connectionUnavailableReason))
        }
        flushOutbox()
    }

    // MARK: Events

    private func startEventStream(server: OpenCodeServerProcess, generation gen: UInt64) {
        eventTask?.cancel()
        var request = URLRequest(url: server.url.appendingPathComponent("event"))
        request.setValue(server.authorization, forHTTPHeaderField: "Authorization")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        let session = streamSession
        eventTask = Task { [weak self] in
            do {
                let (bytes, _) = try await session.bytes(for: request)
                for try await line in bytes.lines {
                    guard let self, self.generation == gen else { return }
                    self.receive(line: line)
                }
            } catch {}
            guard let self, self.generation == gen, !Task.isCancelled else { return }
            // The stream ended while the server should be up: the running turn can't finish.
            // Usually because the server just died: its exit is reported any moment.
            if self.active != nil {
                self.loseServer(message: L10n.tr("opencode.error.connection_lost"))
                return
            }
            self.flushOutbox()
            if server.isRunning { self.startEventStream(server: server, generation: gen) }
        }
    }

    private func receive(line: String) {
        guard let turn = active else {
            // A tool request after its turn ended (failed, interrupted): reject it anyway, or OpenCode's session
            // waits for an answer forever and later prompts queue behind it.
            if let sessionID, line.contains("permission") {
                var reader = OpenCodeTurnReader(sessionID: sessionID)
                for case let .permissionAsked(requestID, _) in reader.read(line: line) {
                    rejectPermission(requestID, sessionID: sessionID, withMessage: false)
                }
            }
            return
        }
        #if DEBUG
        if ProcessInfo.processInfo.environment["GLIDE_OPENCODE_DEBUG"] != nil,
           line.contains("permission.asked") || (line.contains("\"tool\"") && line.contains("\"input\"")) {
            // Its kind and size only: an event quotes paths, addresses and what was said.
            let kind = line.contains("permission.asked") ? "permission.asked" : "tool call"
            FileHandle.standardError.write(Data("[opencode] event: \(kind), \(line.utf8.count) bytes\n".utf8))
        }
        #endif
        if line.contains("\"session.status\""), line.contains("\"busy\""), line.contains(turn.reader.sessionID) {
            turn.sawBusy = true
        }
        for signal in turn.reader.read(line: line) {
            guard active === turn else { break }
            switch signal {
            case let .text(text):
                if !turn.messageStarted {
                    turn.messageStarted = true
                    outbox.append(.messageStart)
                }
                turn.text += text
                outbox.append(.textDelta(text))
            case let .usage(input, output, cacheRead, finish):
                turn.input = input ?? turn.input
                turn.output = output ?? turn.output
                turn.cacheRead = cacheRead ?? turn.cacheRead
                turn.finish = finish ?? turn.finish
            case .idle:
                // An idle from the run before this one (an aborted turn) arrives before this turn's "busy".
                if turn.sawBusy { complete(turn) }
            case let .permissionAsked(requestID, permission):
                turn.rejectedTools.append(permission)
                // The first rejection carries a message, which lets the model answer with commands in the same
                // turn; later ones don't, which ends OpenCode's loop instead of letting it call tools forever.
                rejectPermission(requestID, sessionID: turn.reader.sessionID, withMessage: turn.rejectedTools.count == 1)
            case let .failed(message), let .retrying(message):
                #if DEBUG
                if ProcessInfo.processInfo.environment["GLIDE_OPENCODE_DEBUG"] != nil {
                    let kind: String
                    if case .failed = signal { kind = "failed" } else { kind = "retrying" }
                    FileHandle.standardError.write(Data("[opencode] \(kind): \(message.utf8.count) bytes\n".utf8))
                }
                #endif
                abortOpenCodeSession()
                fail(turn, message: Self.userMessage(message))
            }
        }
        flushOutbox()
    }

    // MARK: Turns

    private func startNextTurnIfIdle() {
        while active == nil, isRunning, let server, server.isRunning, let sessionID, !queue.isEmpty {
            let next = queue.removeFirst()
            let config: HTTPModelConfig
            do {
                config = try validConfig()
            } catch {
                deliverLater(failureEvents(message: (error as? LocalizedError)?.errorDescription ?? L10n.tr("opencode.error.check_model"), durationMs: 0))
                continue
            }
            if server.agentPrompt != currentAgentPrompt() {
                // Custom instructions changed: relaunch with the new prompt, then run this turn.
                queue.insert(next, at: 0)
                stopServer()
                launchIfNeeded()
                return
            }
            begin(next, config: config, server: server, sessionID: sessionID)
        }
    }

    private func begin(_ next: QueuedTurn, config: HTTPModelConfig, server: OpenCodeServerProcess, sessionID: String) {
        let turn = ActiveTurn(id: next.id, config: config, sessionID: sessionID)
        active = turn
        let startsAgentTask = TurnMessage.startsAgentTask(next.text)
        if TurnMessage.bringsInstruction(next.text) { isAgentTask = startsAgentTask }
        var images: [[String: Any]] = []
        if let image = next.imageJPEG, config.sendsImages {
            images.append(["type": "file", "mime": "image/jpeg", "filename": "screen.jpg",
                           "url": "data:image/jpeg;base64," + image.base64EncodedString()])
        }
        let text = startsAgentTask && !config.sendsImages ? TurnMessage.withoutImages(next.text) : next.text
        var parts = TurnMessage.orderedParts(for: text, texts: [["type": "text", "text": text]], images: images)
        if isAgentTask, !config.sendsImages, next.imageJPEG != nil {
            // As with API models: the model reads why there is no picture, and the agent loop counts the request.
            parts.append(["type": "text", "text": HTTPModelHistory.imageUnsupportedNote])
            deliverLater([.pictureNotRead])
        }
        let model = OpenCodeCLI.split(model: config.model)
        let body: [String: Any] = [
            "agent": OpenCodeCLI.agentName,
            "model": ["providerID": model.providerID, "modelID": model.modelID],
            "parts": parts,
        ]
        turn.promptTask = Task { [weak self] in
            guard let self, self.active === turn, !Task.isCancelled else { return }
            // The last moment before anything goes out: the turn may have waited for the server or an earlier one.
            guard !self.accountMayHaveChanged else {
                self.refuse(turn)
                return
            }
            self.conversationStarted = true
            turn.wentOut = true
            await self.prompt(turn, body: body, server: server, sessionID: sessionID)
        }
    }

    private func prompt(_ turn: ActiveTurn, body: [String: Any], server: OpenCodeServerProcess, sessionID: String) async {
        do {
            _ = try await post(server, path: "/session/\(sessionID)/prompt_async", body: body)
        } catch {
            guard active === turn, !Task.isCancelled else { return }
            guard error is OpenCodeError else {
                loseServer(message: L10n.tr("opencode.error.connection_lost")) // No answer at all.
                return
            }
            fail(turn, message: L10n.format("opencode.error.message_rejected", (error as? LocalizedError)?.errorDescription ?? error.localizedDescription))
            flushOutbox()
        }
    }

    /// The account is, or may be, another one than the conversation was held with: the turn and every queued one fail
    /// unsent. So does whatever follows, until `restart` or `shutdown`.
    private func refuse(_ turn: ActiveTurn) {
        openCodeLog.info("The sign-in may have changed: nothing was sent")
        active = nil
        let unsent = 1 + queue.count
        queue.removeAll()
        for _ in 0..<unsent {
            deliverLater(failureEvents(message: ConnectionIdentity.changedMessage, durationMs: 0,
                                       reason: TurnResult.connectionChangedReason))
        }
    }

    private func complete(_ turn: ActiveTurn) {
        if turn.text.isEmpty, let tool = turn.rejectedTools.first {
            // The model called a tool instead of writing commands. This line can't parse as a command, so the
            // agent loop reports it and asks for commands, instead of the task ending on an "empty reply".
            turn.text = Self.toolCallPlaceholder(tool)
        }
        guard !turn.text.isEmpty else {
            fail(turn, message: L10n.format("http.error.empty_default", "OpenCode"))
            return
        }
        active = nil
        #if DEBUG
        if ProcessInfo.processInfo.environment["GLIDE_OPENCODE_DEBUG"] != nil {
            FileHandle.standardError.write(Data("[opencode] reply: \(turn.text.utf8.count) bytes, \(turn.rejectedTools.count) tool request(s) rejected\n".utf8))
        }
        #endif
        let cutOffMidLine = turn.finish == "length" && !turn.text.hasSuffix("\n")
        if turn.messageStarted, !cutOffMidLine { outbox.append(.messageStop) }
        outbox.append(.assistant(text: turn.text, synthetic: false))
        outbox.append(.result(TurnResult(isError: false, subtype: "success", text: turn.text, durationMs: turn.durationMs,
                                         inputTokens: turn.input, outputTokens: turn.output, cacheReadTokens: turn.cacheRead,
                                         terminalReason: cutOffMidLine ? TurnResult.outputLimitReason : "completed")))
        startNextTurnIfIdle()
    }

    private func fail(_ turn: ActiveTurn, message: String) {
        guard active === turn else { return }
        active = nil
        turn.promptTask?.cancel()
        openCodeLog.error("An OpenCode turn failed") // Neither the model nor the message: either can name the account.
        outbox.append(contentsOf: failureEvents(message: message, durationMs: turn.durationMs))
        startNextTurnIfIdle()
    }

    private func failureEvents(message: String, durationMs: Int,
                               reason: String = TurnResult.modelAPIErrorReason) -> [ClaudeEvent] {
        [.assistant(text: message, synthetic: true),
         .result(TurnResult(isError: true, subtype: "error", text: message, durationMs: durationMs, terminalReason: reason))]
    }

    /// The fixed message for the kind of error OpenCode reported (a limit, a refused sign-in or key, the model, a busy
    /// or slow provider, anything else). OpenCode's own words are never shown: they can quote a key, an address or a reply.
    nonisolated static func userMessage(_ message: String) -> String {
        let text = message.lowercased()
        func mentions(_ words: [String]) -> Bool { words.contains { text.contains($0) } }
        /// A status code only as the whole message or right after "HTTP", "status" or "error", never digits inside an id.
        func status(_ codes: [String]) -> Bool {
            let pattern = #"(?:^\s*|\b(?:http(?:/[0-9.]+)?|status(?: code)?|error)[\s:]+)(?:"# + codes.joined(separator: "|")
                + #")(?![0-9a-z])"#
            return text.range(of: pattern, options: .regularExpression) != nil
        }
        if mentions(["free usage", "free limit", "free tier"]) { return L10n.tr("opencode.error.free_limit") }
        if mentions(["rate limit", "too many requests", "quota"]) || status(["429"]) {
            return L10n.format("http.error.429", "OpenCode", "")
        }
        if mentions(["unauthorized", "forbidden", "invalid api key", "invalid_api_key", "authentication", "providerautherror"])
            || status(["401", "403"]) {
            return L10n.tr("opencode.error.auth")
        }
        if mentions(["model not found", "model_not_found", "modelnotfound", "unknown model", "no such model"]) {
            return L10n.format("opencode.error.prefix", L10n.tr("opencode.error.check_model"))
        }
        if mentions(["overloaded", "unavailable", "busy"]) || status(["503", "529"]) { return L10n.format("http.error.529", "OpenCode") }
        if mentions(["timeout", "timed out"]) || status(["504"]) { return L10n.tr("opencode.error.timed_out") }
        return L10n.format("http.error.reported", "OpenCode", "")
    }

    /// The reply text for a turn in which the model only called a tool. It starts with "#", so the command
    /// parser reports it as invalid and the agent loop asks the model for commands (a line starting with a
    /// letter would pass as prose and end the task with it shown to the user).
    nonisolated static func toolCallPlaceholder(_ tool: String) -> String {
        "#tool-call \(tool): no tools exist here; write Hyperglide commands as plain lines\n"
    }

    /// Answers a tool's permission request with "reject" (the tool never runs). Falls back to the older
    /// endpoint; a request either endpoint no longer knows (404) was already answered, e.g. by an earlier
    /// reject, which also rejects the session's other pending requests, or by an abort. Only another failure
    /// aborts the run, of the session that asked; an unanswered request never runs the tool either.
    private func rejectPermission(_ requestID: String, sessionID: String, withMessage: Bool) {
        guard let server else { return }
        openCodeLog.info("Rejecting an OpenCode tool permission request")
        var body: [String: Any] = ["reply": "reject"]
        // With a message, OpenCode hands the rejection back to the model in the same turn, so it can still
        // answer with commands (instead of the turn ending with no reply).
        if withMessage { body["message"] = Self.toolRejection }
        Task { [weak self] in
            guard let self else { return }
            do {
                _ = try await self.post(server, path: "/permission/\(requestID)/reply", body: body)
            } catch where Self.isNotFound(error) {
                return
            } catch {
                do {
                    _ = try await self.post(server, path: "/session/\(sessionID)/permissions/\(requestID)", body: ["response": "reject"])
                } catch where Self.isNotFound(error) {
                    return
                } catch {
                    openCodeLog.error("Couldn't reject a tool permission request; aborting the run")
                    self.abortOpenCodeSession(server: server, sessionID: sessionID)
                }
            }
        }
    }

    nonisolated private static func isNotFound(_ error: Error) -> Bool {
        if case let OpenCodeError.failed(message) = error { return message == "HTTP 404" }
        return false
    }

    static let toolRejection = "No tools are available. Reply only with Hyperglide commands, one per line, as plain text."

    private func abortOpenCodeSession() {
        guard let server, let sessionID else { return }
        abortOpenCodeSession(server: server, sessionID: sessionID)
    }

    private func abortOpenCodeSession(server: OpenCodeServerProcess, sessionID: String) {
        Task { [weak self] in _ = try? await self?.post(server, path: "/session/\(sessionID)/abort", body: [:]) }
    }

    private func dropTurns() {
        if active != nil { abortOpenCodeSession() }
        active?.promptTask?.cancel()
        active = nil
        queue.removeAll()
        outbox.removeAll()
    }

    // MARK: HTTP

    private func post(_ server: OpenCodeServerProcess, path: String, body: [String: Any]) async throws -> [String: Any]? {
        try await call(server, "POST", path: path, body: body)
    }

    private func call(_ server: OpenCodeServerProcess, _ method: String, path: String, body: [String: Any]? = nil,
                      timeout: TimeInterval? = nil) async throws -> [String: Any]? {
        var request = URLRequest(url: URL(string: server.url.absoluteString + path)!)
        request.httpMethod = method
        if let timeout { request.timeoutInterval = timeout }
        request.setValue(server.authorization, forHTTPHeaderField: "Authorization")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, response) = try await urlSession.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            throw OpenCodeError.failed("HTTP \(status)") // Its body can quote what was sent, or a key.
        }
        guard !data.isEmpty else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    // MARK: Event delivery

    private func deliverLater(_ events: [ClaudeEvent]) {
        outbox.append(contentsOf: events)
        flushOutboxLater()
    }

    private func flushOutboxLater() {
        guard !flushScheduled else { return }
        flushScheduled = true
        Task { [weak self] in
            guard let self else { return }
            self.flushScheduled = false
            self.flushOutbox()
        }
    }

    private func flushOutbox() {
        guard !isFlushing else { return }
        isFlushing = true
        defer { isFlushing = false }
        while !outbox.isEmpty {
            eventHandler?(outbox.removeFirst())
        }
    }

    /// A weak reference that can cross into the server's exit handler.
    private final class WeakOwner: @unchecked Sendable {
        weak var value: OpenCodeSession?
        init(_ value: OpenCodeSession) { self.value = value }
    }

    // MARK: Settings helpers

    /// Runs one tiny turn through OpenCode and reports whether it worked and how fast (Settings' Test
    /// button). Starts its own server in a folder of its own, which it stops and removes afterwards.
    public static func testConnection(_ config: HTTPModelConfig) async -> ModelConnectionTest {
        await testConnection(config, locate: { await OpenCodeCLI.resolve() }, supportDirectory: OpenCodeCLI.supportDirectory(),
                             signInFile: OpenCodeCLI.signInFile(), timeout: .seconds(60))
    }

    /// `testConnection` with the CLI, its folders and the time limit replaceable (tests). The test's server runs in a new
    /// folder under `supportDirectory`/probes (working folder, config, pid file): it never shares a pid file with the
    /// conversation's server or another test, and stops nothing but its own process. Sign-ins stay where OpenCode keeps
    /// them; nothing is copied. A cancel (also one before anything started) or the time limit ends the test; it returns
    /// once its server is gone and its folder removed, or after `stopLimit`, leaving the folder until the server is gone.
    /// A late reply changes nothing.
    static func testConnection(_ config: HTTPModelConfig, locate: @escaping @Sendable () async -> String?,
                               supportDirectory: URL, signInFile: URL, timeout: Duration,
                               stopLimit: Duration = .seconds(5)) async -> ModelConnectionTest {
        let cancelled = ModelConnectionTest(ok: false, firstTokenMs: nil, totalMs: nil,
                                            message: L10n.format("http.error.cancelled", "OpenCode"))
        guard !Task.isCancelled else { return cancelled }
        var probe = config
        probe.systemPrompt = "Reply with exactly the word: done"
        probe.exampleUser = ""
        probe.exampleReply = ""
        let probes = supportDirectory.appendingPathComponent("probes", isDirectory: true)
        await OpenCodeServerProcess.blocking { OpenCodeServerProcess.removeAbandonedProbes(in: probes) }
        guard let folder = OpenCodeServerProcess.makeProbeFolder(in: probes) else {
            return ModelConnectionTest(ok: false, firstTokenMs: nil, totalMs: nil, message: L10n.tr("opencode.error.not_started"))
        }
        let session = OpenCodeSession(configProvider: { probe }, locate: locate, supportDirectory: folder, signInFile: signInFile)
        let started = ContinuousClock.now
        var firstToken: Int?
        let outcome = OpenCodeFirst<ProbeEnding>()
        var timer: Task<Void, Never>?
        let ending = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<ProbeEnding, Never>) in
                guard outcome.wait(continuation) else { return } // Cancelled already: nothing is started.
                session.eventHandler = { event in
                    switch event {
                    case .textDelta where firstToken == nil:
                        firstToken = HTTPModelSession.milliseconds(started.duration(to: .now))
                    case let .result(result):
                        outcome.resolve(.result(result))
                    default:
                        break
                    }
                }
                do {
                    try session.send(text: "Say done.", imageJPEG: nil, priority: nil)
                } catch {
                    outcome.resolve(.result(TurnResult(isError: true, subtype: "error", text: (error as? LocalizedError)?.errorDescription)))
                }
                let seconds = "\(timeout.components.seconds)"
                timer = Task { @MainActor in
                    try? await Task.sleep(for: timeout)
                    guard !Task.isCancelled else { return }
                    outcome.resolve(.result(TurnResult(isError: true, subtype: "error",
                                                      text: L10n.format("opencode.test.no_answer_within", seconds))))
                }
            }
        } onCancel: {
            outcome.resolve(.cancelled)
        }
        timer?.cancel()
        session.eventHandler = nil
        await session.shutdownAndWait(limit: stopLimit)
        // Not while its server may still run (the wait gave up, or the server was let go when it was lost): the folder
        // and its pid file go once that is over.
        OpenCodeServerProcess.removeProbeFolder(folder)
        let total = HTTPModelSession.milliseconds(started.duration(to: .now))
        guard case let .result(result) = ending else { return cancelled }
        guard !result.isError else {
            return ModelConnectionTest(ok: false, firstTokenMs: firstToken, totalMs: total,
                                       message: result.text ?? L10n.format("http.error.reported", "OpenCode", ""))
        }
        let seconds = String(format: "%.1f", Double(firstToken ?? total) / 1000)
        return ModelConnectionTest(ok: true, firstTokenMs: firstToken, totalMs: total,
                                   message: L10n.format("opencode.test.works", seconds))
    }

    /// How a connection test ended: its turn's result (or the time limit's), or a cancel.
    private enum ProbeEnding: Sendable {
        case result(TurnResult)
        case cancelled
    }
}
