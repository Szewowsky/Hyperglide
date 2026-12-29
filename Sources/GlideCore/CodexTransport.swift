import Foundation
import os

private let codexLog = Logger(subsystem: "app.hyperglide", category: "codex")

/// One Codex request: the model, the instructions that replace Codex's own system prompt, the input and
/// the limits.
struct CodexTurnRequest: Sendable {
    var model: String
    var baseInstructions: String
    var input: [CodexInput]
    /// `low`, `medium`, … (the model's default when nil).
    var effort: String?
    /// Fails the request when nothing arrives from Codex for this long.
    var idleTimeout: Duration
    /// Fails the request when it runs longer than this, whatever arrives.
    var totalTimeout: Duration
    /// The account revision (`CodexAccountTracker.Snapshot.accountRevision`) the earlier conversation in
    /// `input` belongs to. When Codex turns out to be signed in with another account, the request fails with
    /// `accountChanged` before anything is sent. nil = no earlier conversation, or not checked.
    var expectedAccountRevision: UInt64?
}

/// Runs model requests through a local `codex app-server` signed in with the user's ChatGPT account.
///
/// Every request gets its own server process, its own empty working directory and an ephemeral thread,
/// and both are gone when the request ends (reply, failure, timeout or cancellation): nothing outlives a
/// request, nothing is written to disk by Glide, and no conversation is kept by Codex. Glide's own
/// history (`HTTPModelSession`) is sent with each request as a transcript.
///
/// Nothing the user says or sees is logged: only the kind of failure.
enum CodexTransport {
    // MARK: Launcher

    private static let launcherOverride = OSAllocatedUnfairLock<CodexLauncher?>(initialState: nil)

    /// The launcher requests use: the real `codex` process, unless a test installed a fake.
    static var launcher: CodexLauncher {
        launcherOverride.withLock { $0 } ?? CodexProcessLauncher()
    }

    /// Tests only: replaces the process (nil restores it).
    static func setLauncherForTesting(_ launcher: CodexLauncher?) {
        launcherOverride.withLock { $0 = launcher }
    }

    // MARK: HTTPModelSession requests

    /// Sends `plan` (Glide's system prompt and conversation) to Codex and reports the reply to `emit`, in
    /// the same events an HTTP stream produces. Called by `HTTPModelTransport.run` for `.codex`.
    static func run(_ plan: HTTPModelRequestPlan, expectedAccountRevision: UInt64? = nil,
                    emit: (HTTPStreamEvent) -> Void) async throws {
        let config = plan.config
        let idle = max(config.requestTimeout, 5)
        let request = CodexTurnRequest(
            model: config.model.trimmingCharacters(in: .whitespacesAndNewlines),
            baseInstructions: config.systemPrompt,
            input: input(for: plan),
            effort: config.reasoningEffort,
            idleTimeout: .seconds(idle),
            totalTimeout: .seconds(max(idle * 5, 300)),
            expectedAccountRevision: expectedAccountRevision)
        try await runTurn(request, launcher: launcher, emit: emit)
    }

    /// The conversation as Codex input: earlier turns (and the example exchange) as one transcript, then the
    /// newest user message with its screenshot. Screenshots of earlier turns are never sent again.
    static func input(for plan: HTTPModelRequestPlan) -> [CodexInput] {
        var messages = plan.messages
        // Codex sees a single user message. Move just the active rules ahead of both the example and the transcript.
        var preamble = ""
        if let start = HTTPModelHistory.agentTaskTurn(in: messages).indices.first,
           case let .text(first)? = messages[start].blocks.first, let separator = first.range(of: "\n\n") {
            preamble = String(first[..<separator.upperBound])
            messages[start].blocks[0] = .text(String(first[separator.upperBound...]))
        }
        let latest: HTTPChatMessage
        if let last = messages.last, last.role == .user {
            latest = messages.removeLast()
        } else {
            latest = .user([.text("Continue.")])
        }
        let config = plan.config
        if !config.exampleUser.isEmpty, !config.exampleReply.isEmpty {
            preamble += "<example_exchange>\n[User]\n\(config.exampleUser)\n[Assistant]\n\(config.exampleReply)\n</example_exchange>\n\n"
        }
        if !messages.isEmpty {
            preamble += "<conversation_so_far>\n"
            for message in messages {
                preamble += message.role == .user ? "[User]\n" : "[Assistant]\n"
                for block in message.blocks {
                    switch block {
                    case let .text(text): preamble += text + "\n"
                    case .jpeg: preamble += HTTPModelHistory.omittedScreenshotNote + "\n"
                    }
                }
            }
            preamble += "</conversation_so_far>\n\nThe newest user message follows; reply to it.\n\n"
        }
        var images: [CodexInput] = []
        var text = preamble
        for block in latest.blocks {
            switch block {
            case let .text(part):
                text += (text.isEmpty || text.hasSuffix("\n") ? "" : "\n\n") + part
            case let .jpeg(data):
                if plan.sendsImages {
                    images.append(.jpeg(data))
                } else {
                    text += (text.isEmpty || text.hasSuffix("\n") ? "" : "\n\n") + HTTPModelHistory.imageUnsupportedNote
                }
            }
        }
        return TurnMessage.orderedParts(for: text, texts: [.text(text)], images: images, backend: .codex)
    }

    // MARK: Session

    /// Codex has to answer each request that comes before the conversation within this long.
    static let setupLimit: Duration = .seconds(20)
    /// Maximum time to wait for `account/rateLimits/read` after a `usageLimit` failure.
    static let rateLimitsReadLimit: Duration = .seconds(5)

    /// What is known once a server may be used.
    struct Session {
        var cwd: String
        var mcpServers: [String]
        var plugins: [String]
        var accountRevision: UInt64
    }

    /// The first steps on every new server: `initialize`, then the configuration. One that sends data
    /// elsewhere stops everything before Codex touches the account.
    static func prepare(_ connection: CodexConnection,
                        limit: Duration = setupLimit) async throws -> (cwd: String, mcpServers: [String], plugins: [String]) {
        _ = try await connection.request("initialize", CodexAppServer.initializeParams(), limit: limit)
        try connection.channel.send(CodexAppServer.notificationLine(method: "initialized"))

        let cwd = (connection.channel as? CodexProcessChannel)?.workDirectory.path ?? NSTemporaryDirectory()
        // Fails closed on a missing or malformed config: servers Glide can't name can't be switched off.
        let names = try CodexAppServer.configuredNames(
            inConfigRead: try await connection.request(CodexAppServer.configReadMethod, ["cwd": cwd], limit: limit))
        return (cwd, names.mcpServers, names.plugins)
    }

    /// Takes a new server to the point where it may be used: prepared, then the account checked. Anything but
    /// a ChatGPT account stops before content or a model list.
    private static func openSession(_ connection: CodexConnection, tracker: CodexAccountTracker, refreshingSession: Bool,
                                    quickSelectionBaseline: CodexAccountTracker.Snapshot?) async throws -> Session {
        let server = try await prepare(connection)
        let revision: UInt64
        if let quickSelectionBaseline {
            revision = try await confirmQuickSelection(connection, tracker: tracker, baseline: quickSelectionBaseline)
        } else {
            let refresh = refreshingSession || tracker.needsSessionRefresh
            let account = try await readAccount(connection, tracker: tracker, refreshingSession: refresh)
            try CodexAppServer.checkAccount(inAccountRead: account)
            revision = tracker.confirmed(CodexAccountIdentity(accountRead: account), refreshed: refresh)
        }
        connection.sessionConfirmed = true
        return Session(cwd: server.cwd, mcpServers: server.mcpServers, plugins: server.plugins, accountRevision: revision)
    }

    /// A quick selection's account step: never renews; a refused session may still report its account.
    private static func confirmQuickSelection(_ connection: CodexConnection, tracker: CodexAccountTracker,
                                              baseline: CodexAccountTracker.Snapshot) async throws -> UInt64 {
        guard !tracker.needsSessionRefresh else { throw CodexQuickSelectionNotTrusted() }
        let account = try await readAccount(connection, tracker: tracker, refreshingSession: false)
        try CodexAppServer.checkAccount(inAccountRead: account)
        try Task.checkCancellation()
        guard let revision = tracker.confirmed(CodexAccountIdentity(accountRead: account), unchangedSince: baseline) else {
            throw CodexQuickSelectionNotTrusted()
        }
        return revision
    }

    static func readAccount(_ connection: CodexConnection, tracker: CodexAccountTracker, refreshingSession: Bool,
                            limit: Duration = setupLimit) async throws -> [String: Any] {
        func read(refresh: Bool) async throws -> [String: Any] {
            try await connection.request(CodexAppServer.accountReadMethod, ["refreshToken": refresh], limit: limit)
        }
        guard refreshingSession else { return try await read(refresh: false) }
        do {
            return try await read(refresh: true)
        } catch CodexFailure.requestRefused(_, -32602) {
            // A CLI that can't be asked to renew the session still says who is signed in.
            return try await read(refresh: false)
        } catch CodexFailure.notSignedIn {
            // Codex may keep the dead session and report its account to a read that doesn't renew it.
            tracker.sessionRefused()
            throw CodexFailure.notSignedIn
        }
    }

    /// Starts a server, opens a session and runs `body` on it; always ends the server. What the session or
    /// `body` proves about the CLI and the account goes to `tracker`.
    ///
    /// - Parameter quickSelectionBaseline: a quick selection's (`tracker.quickSelectionBaseline`): never renews, and
    ///   an answer that no longer matches throws `CodexQuickSelectionNotTrusted` without changing `tracker`.
    static func withSession<T>(launcher: CodexLauncher, tracker: CodexAccountTracker, refreshingSession: Bool = false,
                               quickSelectionBaseline: CodexAccountTracker.Snapshot? = nil,
                               idleTimeout: Duration = setupLimit, totalTimeout: Duration = .seconds(30),
                               onCancel: @escaping @Sendable (CodexChannel) -> Void = { _ in },
                               _ body: (CodexConnection, Session) async throws -> T) async throws -> T {
        try Task.checkCancellation()
        /// A quick selection's failure counts only if nothing changed since its baseline.
        func keep(_ failure: CodexFailure, sessionConfirmed: Bool) throws {
            guard let quickSelectionBaseline else { tracker.record(failure, sessionConfirmed: sessionConfirmed); return }
            if Task.isCancelled { throw CancellationError() }
            guard tracker.record(failure, sessionConfirmed: sessionConfirmed, unchangedSince: quickSelectionBaseline) else {
                throw CodexQuickSelectionNotTrusted()
            }
        }
        let channel: CodexChannel
        do {
            channel = try launcher.launch()
        } catch let failure as CodexFailure {
            try keep(failure, sessionConfirmed: false)
            throw failure
        }
        defer { channel.close() }
        let connection = CodexConnection(channel: channel, idleTimeout: idleTimeout, totalTimeout: totalTimeout)
        do {
            return try await withTaskCancellationHandler {
                let session = try await openSession(connection, tracker: tracker, refreshingSession: refreshingSession,
                                                    quickSelectionBaseline: quickSelectionBaseline)
                return try await body(connection, session)
            } onCancel: {
                onCancel(channel)
                channel.close()
            }
        } catch {
            if Task.isCancelled { throw CancellationError() }
            if let failure = error as? CodexFailure { try keep(failure, sessionConfirmed: connection.sessionConfirmed) }
            throw error
        }
    }

    // MARK: Model list

    /// The models the signed-in account can use (`model/list`), default first. Codex lists models without an
    /// account too, so the list is only asked for once the account is confirmed.
    static func listModels(launcher: CodexLauncher = launcher, tracker: CodexAccountTracker = .shared) async throws -> [String] {
        try await withSession(launcher: launcher, tracker: tracker) { connection, _ in
            let result = try await connection.request("model/list", ["includeHidden": false], limit: setupLimit)
            let entries = result["data"] as? [[String: Any]] ?? []
            let sorted = entries.sorted { ($0["isDefault"] as? Bool ?? false) && !($1["isDefault"] as? Bool ?? false) }
            return sorted.compactMap { $0["id"] as? String ?? $0["model"] as? String }
        }
    }

    // MARK: One turn

    /// Opens a session, then a locked-down ephemeral thread, runs one turn and ends the server. Text arrives
    /// as `.text` events as it streams; `.finished` once the turn completed. `readsPlanLimitReset`: a used-up plan is
    /// announced at once and its reset date is read before the failure is thrown; without it the failure comes at once.
    static func runTurn(_ request: CodexTurnRequest, launcher: CodexLauncher, tracker: CodexAccountTracker = .shared,
                        readsPlanLimitReset: Bool = true, rateLimitsLimit: Duration = rateLimitsReadLimit,
                        now: @Sendable () -> Date = { Date() },
                        emit: (HTTPStreamEvent) -> Void) async throws {
        // While it runs, the session it uses can't be replaced by a sign-in.
        tracker.beginTurn()
        defer { tracker.endTurn() }
        let ids = CodexTurnIDs()
        // Stop the model first (best effort), then end the process.
        let interrupt: @Sendable (CodexChannel) -> Void = { channel in
            if let line = ids.interruptLine() { try? channel.send(line) }
        }
        do {
            try await withSession(launcher: launcher, tracker: tracker, idleTimeout: request.idleTimeout,
                                  totalTimeout: request.totalTimeout, onCancel: interrupt) { connection, session in
                do {
                    try await drive(request, connection: connection, session: session, tracker: tracker, ids: ids,
                                    rateLimitsLimit: readsPlanLimitReset ? rateLimitsLimit : nil, now: now, emit: emit)
                } catch let failure as CodexFailure {
                    if connection.accountWasUpdated { tracker.endAccount() }
                    // A turn may still be running on the server: stop it before the process goes.
                    if !Task.isCancelled { interrupt(connection.channel) }
                    throw failure
                }
            }
        } catch let failure as CodexFailure {
            codexLog.error("Codex request failed: \(failure.logDescription, privacy: .public)")
            throw failure
        }
    }

    private static func drive(_ request: CodexTurnRequest, connection: CodexConnection, session: Session,
                              tracker: CodexAccountTracker, ids: CodexTurnIDs,
                              rateLimitsLimit: Duration?, now: @Sendable () -> Date,
                              emit: (HTTPStreamEvent) -> Void) async throws {
        if let expected = request.expectedAccountRevision, expected != session.accountRevision {
            throw CodexFailure.accountChanged
        }
        connection.changeOfAccount = .accountChanged
        let thread = try await connection.request("thread/start", CodexAppServer.threadStartParams(
            model: request.model, baseInstructions: request.baseInstructions, cwd: session.cwd,
            mcpServers: session.mcpServers, plugins: session.plugins))
        // The thread exists but nothing was sent yet: a substituted model or a project instruction file
        // stops the request here.
        let threadID = try CodexAppServer.checkThreadStart(thread, model: request.model,
                                                            codexHome: CodexAppServer.codexHome())
        ids.setThread(threadID)
        // Nothing was asked yet: text that comes now answers nobody. Only a tool or a hook that starts counts.
        let early = CodexTurnState(threadID: threadID, model: request.model)
        try await connection.readArrived { _ = try early.handle($0, $1) }
        // Another request may have found a different account, or none, while this one waited for its thread.
        guard tracker.snapshot.accountRevision == session.accountRevision else { throw CodexFailure.accountChanged }
        let turn = CodexTurnState(threadID: threadID, model: request.model)
        connection.changeOfAccount = .accountChangedDuringTurn
        let started = try await connection.request(
            "turn/start", CodexAppServer.turnStartParams(threadID: threadID, input: request.input, effort: request.effort),
            onNotification: { try turn.handle($0, $1).forEach(emit) })
        if let turnID = (started["turn"] as? [String: Any])?["id"] as? String { ids.setTurn(turnID) }

        while !turn.isDone {
            switch try await connection.next() {
            case let .notification(method, params):
                try turn.handle(method, params).forEach(emit)
            case let .request(id, method):
                try connection.reject(id, method: method)
            case .response, .errorResponse:
                continue
            }
        }
        do {
            try turn.finish().forEach(emit)
        } catch let failure as CodexFailure {
            guard case .usageLimit = failure, let rateLimitsLimit else { throw failure }
            if connection.accountWasUpdated || tracker.snapshot.accountRevision != session.accountRevision {
                throw CodexFailure.accountChangedDuringTurn
            }
            // Signal the limit at once so callers can freeze queued actions before the reset lookup finishes.
            emit(.planLimitDetected)
            let resetsAt = try await readPlanLimitReset(connection: connection, session: session, tracker: tracker,
                                                        limit: rateLimitsLimit, now: now)
            emit(.planLimitReset(resetsAt))
            throw failure
        }
    }

    /// Reads `account/rateLimits/read` once on the open connection before it closes.
    /// Account changes and cancellations propagate; unsupported methods, timeouts and unreadable replies yield nil
    /// so an older CLI is never marked `.updateRequired` and a hung read never blocks past `limit`.
    private static func readPlanLimitReset(connection: CodexConnection, session: Session,
                                           tracker: CodexAccountTracker, limit: Duration,
                                           now: @Sendable () -> Date) async throws -> Date? {
        let result: [String: Any]
        do {
            result = try await connection.request(CodexAppServer.rateLimitsReadMethod, [:], limit: limit)
        } catch let error as CancellationError {
            throw error
        } catch let failure as CodexFailure {
            if Task.isCancelled { throw CancellationError() }
            switch failure {
            case .accountChanged, .accountChangedDuringTurn, .notSignedIn:
                throw failure
            default:
                if connection.accountWasUpdated || tracker.snapshot.accountRevision != session.accountRevision {
                    throw CodexFailure.accountChangedDuringTurn
                }
                return nil
            }
        } catch {
            if Task.isCancelled { throw CancellationError() }
            if connection.accountWasUpdated || tracker.snapshot.accountRevision != session.accountRevision {
                throw CodexFailure.accountChangedDuringTurn
            }
            return nil
        }
        if connection.accountWasUpdated || tracker.snapshot.accountRevision != session.accountRevision {
            throw CodexFailure.accountChangedDuringTurn
        }
        return CodexAppServer.planLimitResetDate(inRateLimitsRead: result, now: now())
    }
}

/// A quick selection's answer no longer matches the tracker: says nothing about the session.
struct CodexQuickSelectionNotTrusted: Error {}

/// The ids needed to interrupt the running turn, readable from the cancellation handler.
final class CodexTurnIDs: @unchecked Sendable {
    private let lock = NSLock()
    private var threadID: String?
    private var turnID: String?

    func setThread(_ id: String) { lock.withLock { threadID = id } }
    func setTurn(_ id: String) { lock.withLock { turnID = id } }

    /// `turn/interrupt` for the running turn, once its ids are known.
    func interruptLine() -> Data? {
        let (thread, turn) = lock.withLock { (threadID, turnID) }
        guard let thread, let turn else { return nil }
        return try? CodexAppServer.requestLine(id: 999_999, method: "turn/interrupt",
                                               params: ["threadId": thread, "turnId": turn])
    }
}

/// Requests and replies on one channel, with the request's time limits.
final class CodexConnection {
    let channel: CodexChannel
    let idleTimeout: Duration
    /// `account/read` found a ChatGPT account on this connection.
    var sessionConfirmed = false
    /// Set once the checked account is relied on: what `account/updated` means from then on. It says that the sign-in
    /// changed and at most of what kind it is now, never whose, so nothing after it counts as the same account.
    var changeOfAccount: CodexFailure?
    /// An `account/updated` ended the request.
    private(set) var accountWasUpdated = false
    private let deadline: ContinuousClock.Instant
    private let totalSeconds: Int
    private var nextID = 1
    /// The id of the newest request.
    var lastRequestID: Int { nextID - 1 }

    init(channel: CodexChannel, idleTimeout: Duration, totalTimeout: Duration) {
        self.channel = channel
        self.idleTimeout = idleTimeout
        self.deadline = ContinuousClock.now + totalTimeout
        self.totalSeconds = Int(totalTimeout.components.seconds)
    }

    /// The next JSON-RPC message (other lines are skipped). Throws `processExited` at the end of the output,
    /// `timedOut` past either limit, or past `limit` after `start` when there is one.
    func next(limit: Duration? = nil, since start: ContinuousClock.Instant = .now) async throws -> CodexMessage {
        while true {
            let now = ContinuousClock.now
            guard now < deadline else { throw CodexFailure.timedOut(seconds: totalSeconds) }
            var remaining = now.duration(to: deadline)
            if let limit {
                guard now < start + limit else { throw CodexFailure.timedOut(seconds: Int(limit.components.seconds)) }
                remaining = min(remaining, now.duration(to: start + limit))
            }
            guard let line = try await channel.nextLine(timeout: min(idleTimeout, remaining)) else {
                try Task.checkCancellation()
                throw CodexFailure.processExited
            }
            if let message = try read(line) { return message }
        }
    }

    /// Handles the messages that have already arrived, without waiting for more. A server that never stops sending
    /// runs into the request's time limit like any other.
    func readArrived(onNotification: (String, [String: Any]) throws -> Void) async throws {
        while true {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw CodexFailure.timedOut(seconds: totalSeconds) }
            let line: Data?
            do { line = try await channel.nextLine(timeout: .zero) } catch CodexFailure.timedOut(_) { return }
            guard let line else { throw CodexFailure.processExited }
            guard let message = try read(line) else { continue }
            switch message {
            case let .request(id, method): try reject(id, method: method)
            case let .notification(method, params): try onNotification(method, params)
            case .response, .errorResponse: continue
            }
        }
    }

    /// nil for a line that isn't a message.
    private func read(_ line: Data) throws -> CodexMessage? {
        let message = CodexAppServer.parse(line)
        if let changeOfAccount, case .notification(CodexAppServer.accountUpdatedMethod, _)? = message {
            accountWasUpdated = true
            throw changeOfAccount
        }
        return message
    }

    /// Sends a request without waiting for its reply; returns its id.
    func send(_ method: String, _ params: [String: Any]) throws -> Int {
        let id = nextID
        nextID += 1
        try channel.send(CodexAppServer.requestLine(id: id, method: method, params: params))
        return id
    }

    /// Sends a request and waits for its reply, at most `limit` (whatever else arrives). Notifications that
    /// arrive first go to `onNotification`; server requests are rejected.
    func request(_ method: String, _ params: [String: Any], limit: Duration? = nil,
                 onNotification: (String, [String: Any]) throws -> Void = { _, _ in }) async throws -> [String: Any] {
        let start = ContinuousClock.now
        let id = try send(method, params)
        while true {
            switch try await next(limit: limit, since: start) {
            case let .response(replyID, result) where replyID == id:
                return result
            case let .errorResponse(replyID, code, message) where replyID == id:
                throw CodexTurnState.failure(rpcMethod: method, code: code, message: message)
            case let .request(requestID, requestMethod):
                try reject(requestID, method: requestMethod)
            case let .notification(name, notificationParams):
                try onNotification(name, notificationParams)
            case .response, .errorResponse:
                continue
            }
        }
    }

    /// Rejects a server request. Anything but a token refresh or attestation also ends the request.
    func reject(_ id: CodexRequestID, method: String) throws {
        if let line = try? CodexAppServer.rejectionLine(id: id) { try? channel.send(line) }
        guard CodexAppServer.harmlessServerRequests.contains(method) else { throw CodexFailure.serverRequest(method) }
    }
}

/// What one turn has produced so far, and the safety checks on what it does.
final class CodexTurnState {
    let threadID: String
    let model: String
    private(set) var isDone = false
    private var status: String?
    private var turnError: [String: Any]?
    private var lastError: [String: Any]?
    private var usage = HTTPUsage()
    private var text = ""
    private var currentMessageID: String?
    private var messagesWithDeltas: Set<String> = []
    /// Events produced by the notification being handled.
    private var events: [HTTPStreamEvent] = []

    init(threadID: String, model: String) {
        self.threadID = threadID
        self.model = model
    }

    var hasText: Bool { !text.isEmpty }

    /// Takes in one notification; returns the events it produces, in order. Throws when the turn started a
    /// tool or a hook.
    func handle(_ method: String, _ params: [String: Any]) throws -> [HTTPStreamEvent] {
        events = []
        defer { events = [] }
        try apply(method, params)
        return events
    }

    private func emit(_ event: HTTPStreamEvent) { events.append(event) }

    private func apply(_ method: String, _ params: [String: Any]) throws {
        if let thread = params["threadId"] as? String, thread != threadID { return }
        switch method {
        case "turn/started":
            emit(.started)
        case "item/started", "item/completed":
            guard let item = params["item"] as? [String: Any], let type = item["type"] as? String else { return }
            guard CodexAppServer.allowedItemTypes.contains(type) else { throw CodexFailure.toolAttempt(type) }
            guard type == "agentMessage", let id = item["id"] as? String else { return }
            if method == "item/started" {
                beginMessage(id)
            } else if !messagesWithDeltas.contains(id), let full = item["text"] as? String, !full.isEmpty {
                // A message that arrived whole, without deltas.
                beginMessage(id)
                append(full, messageID: id)
            }
        case "item/agentMessage/delta":
            guard let delta = params["delta"] as? String, !delta.isEmpty else { return }
            let id = params["itemId"] as? String ?? currentMessageID ?? ""
            if id != currentMessageID { beginMessage(id) }
            append(delta, messageID: id)
        case "hook/started":
            throw CodexFailure.toolAttempt("hook")
        case "thread/tokenUsage/updated":
            if let last = (params["tokenUsage"] as? [String: Any])?["last"] as? [String: Any] {
                usage = HTTPUsage(input: jsonInt(last["inputTokens"]), output: jsonInt(last["outputTokens"]),
                                  cacheRead: jsonInt(last["cachedInputTokens"]))
            }
        case "error":
            if !(params["willRetry"] as? Bool ?? false) { lastError = params["error"] as? [String: Any] }
        case "turn/completed":
            let turn = params["turn"] as? [String: Any] ?? [:]
            status = turn["status"] as? String
            turnError = turn["error"] as? [String: Any]
            isDone = true
        default:
            break
        }
    }

    /// A new agent message: separated from the text before it by a line break, so lines never merge.
    private func beginMessage(_ id: String) {
        guard id != currentMessageID else { return }
        currentMessageID = id
        if !text.isEmpty, !text.hasSuffix("\n") { append("\n", messageID: nil) }
    }

    private func append(_ part: String, messageID: String?) {
        if let messageID { messagesWithDeltas.insert(messageID) }
        text += part
        emit(.text(part))
    }

    /// After `turn/completed`: the closing events, or the failure.
    func finish() throws -> [HTTPStreamEvent] {
        switch status {
        case "completed":
            return [.usage(usage), .stopReason("end_turn"), .finished]
        case "interrupted":
            throw CodexFailure.turnFailed("the turn was interrupted")
        default:
            throw Self.failure(error: turnError ?? lastError, model: model)
        }
    }

    /// The failure a `TurnError` stands for.
    static func failure(error: [String: Any]?, model: String) -> CodexFailure {
        let message = error?["message"] as? String
        let info = error?["codexErrorInfo"]
        let kind = (info as? String) ?? (info as? [String: Any])?.keys.first
        switch kind {
        case "unauthorized": return .notSignedIn
        case "usageLimitExceeded": return .usageLimit(message.map(shortened))
        case "modelNotFound": return .modelNotFound(model)
        case "contextWindowExceeded": return .contextTooLong
        default: return .turnFailed(message.map(shortened) ?? "no details")
        }
    }

    /// A JSON-RPC error reply to `rpcMethod`. The server's message only helps to tell the cases apart.
    static func failure(rpcMethod: String, code: Int?, message: String) -> CodexFailure {
        // Codex answers a method it doesn't know with -32600 and a list of those it does, so the variant it
        // names has to be exactly this method.
        if code == -32601 || (code == -32600 && message.contains("unknown variant `\(rpcMethod)`")) {
            return .unsupportedMethod(rpcMethod)
        }
        // The method is there, but not the sign-in through the browser.
        if rpcMethod == CodexAppServer.loginStartMethod, code == -32600, message.contains("unknown variant `chatgpt`") {
            return .unsupportedMethod(rpcMethod)
        }
        // Neither of these depends on the account: an error there is never a missing sign-in.
        guard rpcMethod != "initialize", rpcMethod != CodexAppServer.configReadMethod else {
            return .requestRefused(method: rpcMethod, code: code)
        }
        let lowered = message.lowercased()
        if lowered.contains("not logged in") || lowered.contains("unauthorized") { return .notSignedIn }
        return .requestRefused(method: rpcMethod, code: code)
    }

    /// The first line of a server message, at most 300 characters, without addresses, e-mails and tokens.
    static func shortened(_ message: String) -> String {
        var line = message.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        for pattern in privatePatterns {
            line = line.replacingOccurrences(of: pattern, with: "[…]", options: [.regularExpression, .caseInsensitive])
        }
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        return trimmed.count > 300 ? String(trimmed.prefix(300)) + "…" : trimmed
    }

    private static let privatePatterns = [
        #"[a-z][a-z0-9+.\-]*://\S+"#,
        #"[^\s@<>"'(]+@[^\s@<>"')]+"#,
        #"\bbearer\s+\S+"#,
        #"\b(sk|sess|rt)[-_][a-z0-9_\-]{6,}"#,
        #"[a-z0-9_\-.]{32,}"#,
    ]
}
