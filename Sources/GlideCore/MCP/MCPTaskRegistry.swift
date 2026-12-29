import CryptoKit
import Foundation
import os

private let taskLog = Logger(subsystem: "app.hyperglide", category: "tasks")

/// What the card may see of the running task's app right now.
public enum MCPTaskPicture: Equatable, Sendable {
    /// Why there is none. The card takes away what it showed.
    public enum Note: String, Sendable {
        case protectedApp = "protected_app", notInFront = "not_in_front", off
    }

    /// A JPEG and its age in milliseconds.
    case frame(Data, age: Int64)
    /// Allowed, but not there yet.
    case waiting
    case none(Note)
}

/// One registry for the app, independent of the lifetime of helper channels.
@MainActor
public final class MCPTaskRegistry {
    private struct Owner: Hashable {
        let connection: MCPConnection.ID
        let conversation: Data

        init?(_ permit: MCPPermit) {
            guard case .permanent = permit.connection, let conversation = permit.conversation, !conversation.isEmpty else { return nil }
            connection = permit.connection
            self.conversation = Data(conversation.utf8)
        }
    }

    private struct Key: Hashable {
        let owner: Owner
        let digest: SHA256.Digest
    }

    private struct Entry {
        let owner: Owner
        let id: UUID
        /// Its end is the end of the task. Whoever reads the task later comes from any channel of the owner.
        let channel: UUID?
        let start: UInt64
        var end: UInt64?
        var task: AgentTask

        func reply(card: Bool = false, picture: MCPTaskPicture? = nil, now: UInt64) -> MCPReply {
            let status = task.status
            var body: [String: MCPJSON] = [
                "task_id": .string(id.uuidString.lowercased()), "state": .string(status.state.rawValue),
                "reason": status.reason.map { .string($0.rawValue) } ?? .null,
                "changed": status.changed.map { .string($0.rawValue) } ?? .null
            ]
            if card {
                let language = L10n.currentLanguage
                func shown(_ text: String) -> MCPJSON { .string(MCPTaskRegistry.visible(text)) }
                body["app"] = shown(task.app.name)
                body["lang"] = .string(language.rawValue)
                body["elapsed_s"] = .int(Int64(((end ?? now) - start) / NSEC_PER_SEC))
                body["answer"] = task.answer.map(shown) ?? .null
                body["your_step"] = task.yourStep.map(shown) ?? .null
                body["steps"] = .array(task.steps.map { .string($0.text(in: language)) })
                // Nowhere else, and never with an ended task: the registry keeps no picture.
                body["frame"] = .null
                body["frame_note"] = .null
                switch task.isRunning ? picture ?? .none(.off) : .none(.off) {
                case .frame(let jpeg, let age): body["frame"] = .object(["jpeg": .string(jpeg.base64EncodedString()), "age_ms": .int(age)])
                case .waiting: break
                case .none(let note): body["frame_note"] = .string(note.rawValue)
                }
            }
            return MCPReply(isError: false, body: .object(body))
        }
    }

    /// The user passes on to an agent what the card shows, so nothing may be in it without being seen. Stricter than a question on the
    /// Mac, which nobody passes on: no flags spelled with invisible letters. What no font has to know shows that something is there.
    nonisolated static func visible(_ text: String) -> String {
        // Parts of an emoji and of Arabic or Indic words, which are still there only where they belong.
        let joins: Set<Unicode.Scalar> = ["\u{200C}", "\u{200D}", "\u{FE0E}", "\u{FE0F}"]
        var result = String.UnicodeScalarView()
        for scalar in ConsentGuard.sanitizeDisplay(text, preserveNewlines: true).text.unicodeScalars {
            if scalar.properties.isDefaultIgnorableCodePoint {
                if joins.contains(scalar) { result.append(scalar) }
            } else if [.unassigned, .privateUse].contains(scalar.properties.generalCategory) {
                result.append("\u{FFFD}")
            } else {
                result.append(scalar)
            }
        }
        return String(result)
    }

    private static let lifetime = 86400 * NSEC_PER_SEC
    private static let longestSilence = 180 * NSEC_PER_SEC
    private var keys: [Key: (arguments: SHA256.Digest, id: UUID, expires: UInt64)] = [:]
    private var entries: [Entry] = []
    private var expiry: Task<Void, Never>?
    private var silence: Task<Void, Never>?
    private var waiters: [UUID: AsyncStream<Void>.Continuation] = [:]
    private var grant: MCPPermit?
    public var onWithdrawal: (() -> Void)?
    /// The task the loop works on right now, for its steps. The registry itself holds a task as it began, and then as it ended.
    public var live: (() -> AgentTask?)?
    /// The picture for the card, asked for with every question of the owner's card about the running task. That is also what keeps
    /// pictures coming.
    public var picture: ((UUID) -> MCPTaskPicture)?
    /// What only the agent's side knows: a stop, the end of the channel that asked, silence. The loop ends the task and calls `finish`.
    public var onEnd: ((AgentTaskReason) -> Void)?
    var log: (String) -> Void = { taskLog.info("\($0, privacy: .public)") }
    private let now: @MainActor () -> UInt64
    private let sleep: @MainActor (Duration) async -> Void
    private let start: @MainActor (UUID, AllowedApps.Installation, String) -> Void

    public init(now: @escaping @MainActor () -> UInt64 = MCPClock.now,
                sleep: @escaping @MainActor (Duration) async -> Void = { try? await Task.sleep(for: $0) },
                begin: @escaping @MainActor (UUID, AllowedApps.Installation, String) -> Void) {
        self.now = now
        self.sleep = sleep
        self.start = begin
    }

    public var runningID: UUID? { entries.last.flatMap { $0.task.isRunning ? $0.id : nil } }
    var waiterCount: Int { waiters.count }

    /// The one permanent T3 connection can lose and regain the grant between two visits to the main actor.
    @discardableResult
    public func clearIfWithdrawn() -> Bool {
        guard grant?.isKept == false else { return false }
        clear()
        onWithdrawal?()
        return true
    }

    public func clear() {
        expiry?.cancel()
        expiry = nil
        grant = nil
        keys.removeAll()
        entries.removeAll()
        wake()
        listenForAgent()
    }

    private func expire() {
        let time = now()
        entries.removeAll { !$0.task.isRunning && $0.start + Self.lifetime <= time }
        keys = keys.filter { $0.value.expires > time }
        expiry = nil
        if let next = keys.values.map(\.expires).min() { scheduleExpiry(next) }
    }

    private func scheduleExpiry(_ deadline: UInt64) {
        expiry = Task { [weak self, now, sleep] in
            while !Task.isCancelled {
                let time = now()
                if time >= deadline { self?.expire(); return }
                await sleep(.nanoseconds(Int64(deadline - time)))
            }
        }
    }

    func known(_ arguments: MCPJSON, _ permit: MCPPermit) -> MCPReply? {
        clearIfWithdrawn()
        guard let owner = Owner(permit), let key = arguments["request_key"]?.string else { return .failure(.clientUnsupported) }
        guard let used = keys[Key(owner: owner, digest: SHA256.hash(data: Data(key.utf8)))], used.expires > now() else { return nil }
        guard used.arguments == SHA256.hash(data: MCPJSON.line(arguments)) else { return .failure(.requestConflict) }
        if used.id == runningID { listenForAgent() } // This, too, answers `task_start`.
        return entry(used.id, owner)?.reply(now: now()) ?? .failure(.taskNotFound)
    }

    /// Called in the same main actor turn as the last check of the key and all start conditions.
    func begin(_ copy: AllowedApps.Installation, arguments: MCPJSON, permit: MCPPermit) -> MCPReply {
        guard let owner = Owner(permit), let key = arguments["request_key"]?.string,
              let instruction = arguments["instruction"]?.string else { return .failure(.invalidArguments) }
        let app = TaskApp(bundleID: copy.app.id, name: copy.app.name, otherNames: [copy.app.fileName])
        let entry = Entry(owner: owner, id: UUID(), channel: permit.channel, start: now(), task: AgentTask(app: app))
        let deadline = entry.start + Self.lifetime
        grant = permit
        keys[Key(owner: owner, digest: SHA256.hash(data: Data(key.utf8)))] = (SHA256.hash(data: MCPJSON.line(arguments)), entry.id, deadline)
        if expiry == nil { scheduleExpiry(deadline) }
        if entries.count == 50 { entries.removeFirst() }
        entries.append(entry)
        log("\(entry.id) running \(entry.start)")
        start(entry.id, copy, instruction)
        listenForAgent()
        return entry.reply(now: now())
    }

    /// Before the loop has taken the task, no system command could have changed anything.
    public func finish(_ id: UUID, reason: AgentTaskReason) {
        guard id == runningID, var task = entries.last?.task else { return }
        task.end(.because(reason), changed: .no)
        finish(id, result: task)
    }

    public func finish(_ id: UUID, result: AgentTask) {
        guard id == runningID, !result.isRunning else { return }
        entries[entries.count - 1].task = result
        let end = now()
        entries[entries.count - 1].end = end
        log("\(id) \(result.status.state.rawValue) \(result.status.reason?.rawValue ?? "-") \(end)")
        wake()
        listenForAgent()
    }

    // MARK: Ends from the agent's side

    /// `task_stop`, or a cancelled `task_wait`. Only by the owner, and only while it runs.
    func stop(_ id: UUID, permit: MCPPermit) {
        guard id == runningID, let owner = Owner(permit), entry(id, owner) != nil else { return }
        onEnd?(.stopped)
    }

    func channelClosed(_ channel: UUID) {
        guard runningID != nil, entries.last?.channel == channel else { return }
        onEnd?(.channelClosed)
    }

    /// The one clock of the agent's silence. It starts anew with every answer to `task_start` and `task_wait`, and stands still while a
    /// wait goes on or no task runs. Its time also passes in sleep.
    private func listenForAgent() {
        silence?.cancel()
        silence = nil
        guard runningID != nil, waiters.isEmpty else { return }
        let deadline = now() + Self.longestSilence
        silence = Task { [weak self, now, sleep] in
            while !Task.isCancelled {
                let time = now()
                if time >= deadline { self?.onEnd?(.agentGone); return }
                await sleep(.nanoseconds(Int64(deadline - time)))
            }
        }
    }

    private func wake() {
        for waiter in waiters.values { waiter.finish() }
        waiters.removeAll()
    }

    private func entry(_ id: UUID, _ owner: Owner) -> Entry? {
        entries.first { $0.id == id && $0.owner == owner && $0.start + Self.lifetime > now() }
    }

    func read(_ id: UUID, tool: String, permit: MCPPermit) async -> MCPReply {
        clearIfWithdrawn()
        guard let owner = Owner(permit), entry(id, owner) != nil else { return .failure(.taskNotFound) }
        if tool == MCPTaskTools.stop { stop(id, permit: permit) }
        if tool == MCPTaskTools.wait, id == runningID {
            let token = UUID(), deadline = now() + 45 * NSEC_PER_SEC
            let (stream, waiter) = AsyncStream<Void>.makeStream()
            waiters[token] = waiter
            listenForAgent()
            let timer = Task { [now, sleep] in
                while !Task.isCancelled {
                    let time = now()
                    guard time < deadline else { return waiter.finish() }
                    await sleep(.nanoseconds(Int64(deadline - time)))
                }
            }
            for await _ in stream {}
            timer.cancel()
            // Not when the task ended meanwhile: the clock is about another one then.
            if waiters.removeValue(forKey: token) != nil { listenForAgent() }
        }
        guard permit.isValid else { return .failure(.permissionRequired) }
        let isForCard = tool == MCPTaskTools.view
        // Before the rest is read: looking whether a picture is allowed can find out that the task is over.
        let picture = isForCard && id == runningID ? self.picture?(id) : nil
        guard var entry = entry(id, owner) else { return .failure(.taskNotFound) }
        // Only for the owner's own task and only while it is the running one: an ended task has its steps here.
        if isForCard, id == runningID, let task = live?(), task.isRunning, task.app == entry.task.app { entry.task = task }
        return entry.reply(card: isForCard, picture: picture, now: now())
    }
}

extension AllowedAppsReader {
    public func stillAllows(_ copy: AllowedApps.Installation) async -> Bool? {
        await read { $0.match(copy.app.id) == .app(copy.app, path: copy.path) }
    }
}
