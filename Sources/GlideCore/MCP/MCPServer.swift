import CryptoKit
import Darwin
import Foundation

/// A tool the app offers besides those about pairing and requests.
struct MCPTool: Sendable {
    enum Work: Sendable {
        case read(@Sendable (MCPJSON, MCPPermit) async -> MCPJSON)
        /// Read that can return a structured error code (e.g. `entry_not_found`).
        case readReply(@Sendable (MCPJSON, MCPPermit) async -> MCPReply)
        /// Every call needs the current `session` and a `request_key`, and a repeated request isn't done again.
        case change(@Sendable (MCPJSON, MCPPermit) async -> MCPOutcome)
        /// The same for something long: the client gets the request's id at once and asks for its state later.
        case start(@Sendable (MCPJSON, MCPPermit) async -> MCPOutcome)
        /// The same for something that may be turned away at once: the client hears back when the work first reports progress,
        /// which means it was taken in, or when it ends before that.
        case submit(@Sendable (MCPJSON, MCPPermit) async -> MCPOutcome)
    }

    /// A change made with a file the arguments only name. Its bytes belong to the request: they are read once, before it is
    /// registered, and the same ones are saved.
    struct File: Sendable {
        let isNamed: @Sendable (MCPJSON) -> Bool
        let read: @Sendable (MCPJSON, MCPPermit) async -> Swift.Result<Data, MCPErrorCode>
        let save: @Sendable (Data, MCPPermit) async -> MCPOutcome
    }

    let name: String
    /// All of them are needed, from the first moment to the answer.
    var grants: Set<MCPGrant> = []
    /// What these arguments need on top of that: a skill started with entries of the Shelf also depends on the Shelf.
    var alsoNeeds: @Sendable (MCPJSON) -> Set<MCPGrant> = { _ in [] }
    /// Called on retries and `request_status` of a `done` request that produced `ids`. False answers `unavailable`
    /// without repeating the effect.
    var verify: (@Sendable ([UUID], [UUID: SHA256.Digest], MCPPermit) async -> Bool)? = nil
    /// Instead of `work` when the arguments name a file.
    var file: File? = nil
    /// Its answer tells where the shared folder is.
    var tellsFolder = false
    /// The user took something back. For what the tool still keeps after its channel closed (`MCPPermit.isKept`).
    var onWithdrawal: (@Sendable () -> Void)? = nil
    /// The call came in. In the order in which the server hears of calls, cancellations and closed channels, which `work` doesn't keep.
    var onCall: (@Sendable (MCPJSON, MCPPermit) -> Void)? = nil
    /// The client cancelled this very call while it was going on. Without it that changes nothing.
    var onCancel: (@Sendable (MCPJSON, MCPPermit) -> Void)? = nil
    /// A channel closed (`MCPPermit.channel`), and the permits of its calls are stopped by then. For what an earlier call left running.
    var onClose: (@Sendable (UUID) -> Void)? = nil
    /// What is wrong with the arguments by themselves. Such a call becomes no request and reads nothing.
    var refuse: @Sendable (MCPJSON) -> MCPErrorCode? = { _ in nil }
    /// Nothing runs before the user answers, so its request begins as `waiting`.
    var asksFirst = false
    /// Only for clients that show the card (`MCPTaskCaller.isSupported`). Then `refuse` also comes before a read.
    var isForTaskClients = false
    /// Cancelled when the channel closes, the user takes a consent back or the client cancels. It has to ask its
    /// `MCPPermit` before every read, effect and step.
    let work: Work
}

/// Whether a call may go on. The answer can change at any moment.
final class MCPPermit: @unchecked Sendable {
    /// Displayable author derived from the authenticated connection (never from tool arguments).
    let author: String?
    let conversation: String?
    /// The folder the user shares with the connection, only for a call that may use it. Taking it back ends the call.
    let folder: MCPFolder?
    /// Whose consent the call uses.
    let connection: MCPConnection.ID
    /// Where the call came from.
    let channel: UUID?
    private let lock = NSLock()
    private var isStopped = false
    /// Stopped by anything but the end of the channel.
    private var isTakenBack = false
    private let isAllowed: @Sendable () -> Bool
    private let isStillGranted: @Sendable () -> Bool

    private let report: @Sendable (MCPRequestState) -> Void

    init(_ ticket: MCPAccess.Ticket, of access: MCPAccess, author: String?, conversation: String? = nil, channel: UUID? = nil,
         report: @escaping @Sendable (MCPRequestState) -> Void = { _ in }) {
        self.author = author
        self.conversation = conversation
        folder = ticket.folder
        connection = ticket.connection
        self.channel = channel
        isAllowed = { access.isValid(ticket) }
        isStillGranted = { access.isStillGranted(ticket) }
        self.report = report
    }

    func progress(_ state: MCPRequestState) {
        if isValid && !state.isFinal { report(state) }
    }

    var isValid: Bool { !lock.withLock { isStopped } && !Task.isCancelled && isAllowed() }

    /// Whether something handed to the user may still take effect. As `isValid`, but a permanent connection may have closed the
    /// channel meanwhile.
    var isKept: Bool { !lock.withLock { isTakenBack } && isStillGranted() }

    /// For good.
    func stop(channelClosed: Bool = false) {
        lock.withLock {
            isStopped = true
            if !channelClosed { isTakenBack = true }
        }
    }
}

/// The app's end of the MCP connection: accepts helpers, asks the user to pair each channel, runs tools for the paired
/// ones.
///
/// A channel is one open connection of one helper. Session and requests belong to it and end with it, and so does the
/// approval, unless the connection is a permanent one: after a restart of either side nothing is replayed.
public final class MCPServer: @unchecked Sendable {
    /// A call being worked on.
    private final class Call: @unchecked Sendable {
        let id = UUID()
        let frame: Int
        let request: UUID?
        let ticket: MCPAccess.Ticket
        let permit: MCPPermit
        /// Keeps a whole file in memory.
        let holdsFile: Bool
        var task: Task<Void, Never>?
        var onCancel: (() -> Void)?
        var isAnswered = false

        init(frame: Int, request: UUID?, ticket: MCPAccess.Ticket, permit: MCPPermit, holdsFile: Bool = false) {
            self.holdsFile = holdsFile
            self.frame = frame
            self.request = request
            self.ticket = ticket
            self.permit = permit
        }

        func stop(channelClosed: Bool = false) {
            permit.stop(channelClosed: channelClosed)
            task?.cancel()
        }
    }

    private enum Result: Sendable {
        case value(MCPJSON)
        case reply(MCPReply)
        case outcome(MCPOutcome)
    }

    private final class Channel: @unchecked Sendable {
        let id = UUID()
        /// Given by the app, new for every channel. The client gets it from `pair_status`.
        let session = UUID().uuidString.lowercased()
        let socket: Int32
        let source: DispatchSourceRead
        var buffer = MCPLineBuffer(limit: MCPBridge.frameLimit)
        var greeted = false
        /// Its secret is being compared, away from the server's queue. Nothing may arrive meanwhile.
        var isProving = false
        var client: String?
        /// The same name exactly as it came, not as it is shown.
        var greetedName: String?
        var connection: String?
        var requests = MCPRequestLedger()
        var calls: [UUID: Call] = [:]

        init(socket: Int32, queue: DispatchQueue) {
            self.socket = socket
            source = DispatchSource.makeReadSource(fileDescriptor: socket, queue: queue)
            source.setCancelHandler { Darwin.close(socket) }
        }
    }

    /// Remote access is made after the server, because it follows the consents the server works with.
    private final class TaskGate: @unchecked Sendable {
        private let lock = NSLock()
        private var gate: MCPTaskGate?
        var current: MCPTaskGate? { lock.withLock { gate } }
        func set(_ gate: MCPTaskGate) { lock.withLock { self.gate = gate } }
    }

    static let channelLimit = 32
    /// Files read or saved at the same time, of all channels together.
    static let fileLimit = 8

    private let directory: URL
    private let access: MCPAccess
    private let trust: MCPPeerTrust
    private let version: Int
    private let tools: [String: MCPTool]
    private let clock: @Sendable () -> UInt64
    private let makeCode: @Sendable () -> String
    private let onCard: @Sendable (MCPPairingCard?) -> Void
    private var taskGate: TaskGate?
    /// The one for tasks, so that remote access reads through it too: never two reads at once.
    public private(set) var appsReader: AllowedAppsReader?

    /// Everything below is used only on this queue.
    private let queue = DispatchQueue(label: "app.hyperglide.mcp")
    /// Cards are reported in order, and the receiver may call `answer` straight away.
    private let reports = DispatchQueue(label: "app.hyperglide.mcp.cards")
    /// Reads secrets. The Keychain can keep its caller waiting, and only channels that bring a secret may wait for it.
    private let proving = DispatchQueue(label: "app.hyperglide.mcp.secrets")
    /// Saves when a connection was last used. The disk can keep its caller waiting too, and a closed channel ends a task at once.
    private let saving = DispatchQueue(label: "app.hyperglide.mcp.use")
    private var lock: Int32?
    private var listener: DispatchSourceRead?
    private var channels: [UUID: Channel] = [:]
    private var pairing: MCPPairing
    private var reported: MCPPairingCard?
    /// Its approval is being saved. A question asked meanwhile must not bring up another card.
    private var settling: UUID?
    private var isHeld = false

    /// The consents some tool ready in this version needs. The others aren't offered, and not every connection can have each of
    /// these (`MCPConnection.admits`).
    public let offered: [MCPGrant]

    /// With every tool `MCPBridge.tools` and `MCPTaskTools.tools` announce.
    /// - Parameter starter: nil where this copy can't start skills. Then `skills_run` only says so.
    /// - Parameter apps: where tasks may work. nil allows none.
    /// - Parameter onCard: the card to show, or nil when there is none to answer any more.
    public convenience init(directory: URL = MCPBridge.directory, access: MCPAccess, trust: MCPPeerTrust,
                            shelf: MCPShelfStore, skills: MCPSkillStore, starter: MCPSkillStarter? = nil, apps: AllowedApps? = nil,
                            onCard: @escaping @Sendable (MCPPairingCard?) -> Void) {
        let gate = TaskGate(), reader = apps.map { AllowedAppsReader($0) }
        self.init(directory: directory, access: access, trust: trust, version: MCPBridge.version,
                  tools: MCPShelfTools.make(store: shelf) + MCPSkillTools.make(store: skills, starter: starter)
                    + MCPTaskTools.make(apps: reader, gate: { gate.current }),
                  clock: MCPClock.now, makeCode: MCPPairing.randomCode, cardLifetime: MCPPairing.cardLifetime, onCard: onCard)
        taskGate = gate
        appsReader = reader
    }

    init(directory: URL, access: MCPAccess, trust: MCPPeerTrust, version: Int, tools: [MCPTool], clock: @escaping @Sendable () -> UInt64,
         makeCode: @escaping @Sendable () -> String, cardLifetime: UInt64,
         onCard: @escaping @Sendable (MCPPairingCard?) -> Void) {
        self.directory = directory
        self.access = access
        self.trust = trust
        self.version = version
        self.tools = Dictionary(uniqueKeysWithValues: tools.map { ($0.name, $0) })
        self.clock = clock
        self.makeCode = makeCode
        self.onCard = onCard
        pairing = MCPPairing(lifetime: cardLifetime)
        let needed = tools.reduce(into: Set<MCPGrant>()) { $0.formUnion($1.grants) }
        offered = MCPGrant.allCases.filter(needed.contains)
        access.onWithdrawal = { [weak self] in
            guard let self else { return }
            self.queue.async { self.stopWithdrawn() }
        }
    }

    // Not through the queue: the last reference may go away on it.
    deinit { close() }

    // MARK: For the app

    public func start() throws {
        try queue.sync {
            guard listener == nil else { return }
            try MCPSocket.prepare(directory)
            let lock = try MCPSocket.lock(directory)
            do {
                let socket = try MCPSocket.listen(in: directory)
                let source = DispatchSource.makeReadSource(fileDescriptor: socket, queue: queue)
                source.setCancelHandler { Darwin.close(socket) }
                source.setEventHandler { [weak self] in self?.acceptAll(socket) }
                source.resume()
                listener = source
                self.lock = lock
            } catch {
                Darwin.close(lock)
                throw error
            }
        }
    }

    /// Ends every channel with its approval.
    public func stop() {
        queue.sync { close() }
        saving.sync {}
    }

    private func close() {
        guard let listener, let lock else { return }
        listener.cancel()
        channels.values.forEach(end)
        MCPSocket.remove(in: directory)
        Darwin.close(lock)
        self.listener = nil
        self.lock = nil
    }

    /// The user's answer to a card, with what they turned on. False when that card no longer waits, or when the consent
    /// couldn't be saved (`MCPAccess.problem`): then nothing is allowed. On the main thread.
    @discardableResult
    public func answer(_ card: UUID, approve: Bool, grants: Set<MCPGrant> = []) -> Bool {
        let channel = queue.sync {
            defer { reportCard() }
            let channel = pairing.answer(card, approve: approve, now: clock())
            if approve { settling = channel }
            return channel
        }
        guard let channel else { return false }
        guard approve else { return true }
        // Not on the queue: saving is slow, and the others go on meanwhile.
        defer { queue.sync { settling = nil } }
        return access.approve(channel, grants: grants.intersection(offered))
    }

    /// From now on tasks ask this remote access. Without one it is off for them.
    public func setTaskGate(_ gate: MCPTaskGate) { taskGate?.set(gate) }

    /// While Hyperglide asks the user something else: new cards wait, and their clients hear that it is busy. A card
    /// already shown stays.
    public func holdCards(_ held: Bool) {
        queue.async { self.isHeld = held }
    }

    /// What a call can reach, for comparing with the announced list.
    var toolNames: Set<String> { Set(tools.keys).union([MCPBridge.pairStatus, MCPBridge.requestStatus, MCPBridge.requestCancel]) }

    // MARK: Channels

    private func acceptAll(_ listener: Int32) {
        while let socket = MCPSocket.accept(listener) {
            guard channels.count < Self.channelLimit else {
                Darwin.close(socket)
                continue
            }
            // Before reading anything it sends.
            guard trust.accepts(peerOf: socket) else {
                refuse(socket, .helperUntrusted)
                Darwin.close(socket)
                continue
            }
            let channel = Channel(socket: socket, queue: queue)
            channels[channel.id] = channel
            channel.source.setEventHandler { [weak self, weak channel] in
                guard let self, let channel else { return }
                self.read(channel)
            }
            channel.source.resume()
            queue.asyncAfter(deadline: .now() + MCPBridge.handshakeTimeout) { [weak self, weak channel] in
                guard let self, let channel, !channel.greeted, !channel.isProving else { return }
                self.end(channel)
            }
        }
    }

    private func end(_ channel: Channel) {
        guard channels.removeValue(forKey: channel.id) != nil else { return }
        channel.source.cancel()
        // Before the calls hear of it: whoever is cancelled asks at once whether what it left with the user may stay.
        access.revoke(channel.id)
        channel.calls.values.forEach { $0.stop(channelClosed: true) }
        tools.values.forEach { $0.onClose?(channel.id) }
        saving.async { [access] in access.saveLastUsed() }
        pairing.close(channel.id)
        reportCard()
    }

    private func read(_ channel: Channel) {
        guard channels[channel.id] != nil else { return }
        switch MCPSocket.receive(from: channel.socket) {
        case .nothingYet: return
        case .end: end(channel)
        case .data(let data):
            guard let lines = try? channel.buffer.append(data) else { return end(channel) }
            for line in lines where channels[channel.id] != nil {
                guard let frame = try? JSONDecoder().decode(MCPFrame.self, from: line) else { return end(channel) }
                receive(frame, on: channel)
            }
        }
    }

    private func receive(_ frame: MCPFrame, on channel: Channel) {
        switch frame.kind {
        case .hello where !channel.greeted && !channel.isProving:
            guard frame.version == version else {
                refuse(channel.socket, .versionMismatch)
                return end(channel)
            }
            guard frame.tool == nil, frame.code == nil else { return end(channel) }
            channel.client = MCPPairing.displayable(frame.client)
            channel.greetedName = frame.client
            channel.connection = MCPPairing.displayable(frame.connection)
            guard let secret = frame.secret else {
                return greet(channel, isOpen: access.open(channel.id, name: channel.client, connectionID: channel.connection, secret: nil))
            }
            prove(secret, on: channel)
        case .call where channel.greeted:
            guard let id = frame.id, let tool = frame.tool else { return end(channel) }
            call(tool, frame.arguments ?? .object([:]), caller: frame.caller, id: id, on: channel)
        case .cancel where channel.greeted:
            guard let id = frame.id else { return end(channel) }
            // One that has just ended isn't there any more.
            channel.calls.values.first { $0.frame == id }?.onCancel?()
        default:
            end(channel)
        }
    }

    private func greet(_ channel: Channel, isOpen: Bool) {
        guard isOpen else {
            refuse(channel.socket, .verificationUnavailable)
            return end(channel)
        }
        if access.standing(of: channel.id) == .missingSecret {
            refuse(channel.socket, .missingSecret)
            return end(channel)
        }
        channel.greeted = true
        send(MCPFrame(kind: .welcome, version: version), on: channel)
    }

    /// The others go on while the Keychain answers. The client hears that it couldn't be checked before it gives up itself.
    private func beginProof(on channel: Channel) {
        channel.isProving = true
        queue.asyncAfter(deadline: .now() + MCPBridge.handshakeTimeout - 1) { [weak self, weak channel] in
            guard let self, let channel, channel.isProving, self.channels[channel.id] != nil else { return }
            self.greet(channel, isOpen: false)
        }
    }

    private func prove(_ secret: String, on channel: Channel) {
        beginProof(on: channel)
        let id = channel.id, name = channel.client, connection = channel.connection
        proving.async { [weak self, access] in
            let isOpen = access.open(id, name: name, connectionID: connection, secret: secret)
            guard let self else { return access.close(id) }
            self.queue.async {
                // Gone or given up meanwhile: it must not stay known as open.
                guard let channel = self.channels[id] else { return access.revoke(id) }
                channel.isProving = false
                self.greet(channel, isOpen: isOpen)
            }
        }
    }

    private func refuse(_ socket: Int32, _ code: MCPErrorCode) {
        _ = MCPSocket.send(MCPJSON.line(MCPFrame(kind: .refused, version: version, code: code.rawValue)), to: socket)
    }

    private func send(_ frame: MCPFrame, on channel: Channel, confirmsContact: Bool = true) {
        guard channels[channel.id] != nil else { return }
        var line = MCPJSON.line(frame)
        let oversized = line.count > (frame.reply?.image == nil ? MCPBridge.frameLimit : MCPBridge.imageFrameLimit)
        if oversized {
            line = MCPJSON.line(MCPFrame(kind: .result, id: frame.id, reply: .failure(.resultTooLarge)))
        }
        guard MCPSocket.send(line, to: channel.socket) else { return end(channel) }
        if confirmsContact, !oversized, frame.reply?.isError == false {
            access.markContact(channel.id)
        }
    }

    // MARK: Tools

    private func call(_ name: String, _ arguments: MCPJSON, caller: MCPTaskCaller?, id: Int, on channel: Channel) {
        func reply(_ reply: MCPReply) { send(MCPFrame(kind: .result, id: id, reply: reply), on: channel) }

        if name == MCPBridge.pairStatus {
            let status = pairStatus(of: channel)
            // Approval can finish between preparing a waiting response and sending it.
            return send(MCPFrame(kind: .result, id: id, reply: status), on: channel,
                        confirmsContact: status.body["state"] == .string("paired"))
        }
        // Before anything about the call itself, so an unpaired client learns nothing, not even which tools exist.
        guard case .paired = access.standing(of: channel.id) else { return reply(.failure(.pairingRequired)) }
        if name == MCPBridge.requestStatus || name == MCPBridge.requestCancel {
            ownRequest(arguments, cancel: name == MCPBridge.requestCancel, frame: id, on: channel)
            return
        }
        guard let tool = tools[name] else { return reply(.failure(.unknownTool)) }
        // Also for a repeated request: a result isn't given back without the consent it needed.
        let needs = tool.grants.union(tool.alsoNeeds(arguments))
        let file = tool.file.flatMap { $0.isNamed(arguments) ? $0 : nil }
        guard let ticket = access.ticket(for: needs, withFolder: tool.tellsFolder || file != nil, on: channel.id) else {
            return reply(.failure(.permissionRequired))
        }
        access.markUsed(channel.id)
        if tool.isForTaskClients {
            // Also not somebody else than the one who opened this channel.
            guard let caller, caller.isSupported, caller.name == channel.greetedName else { return reply(.failure(.clientUnsupported)) }
            if let code = tool.refuse(arguments) { return reply(.failure(code)) }
        }

        let work: @Sendable (MCPJSON, MCPPermit) async -> MCPOutcome
        let author = access.permanentName(of: channel.id) ?? channel.client
        switch tool.work {
        case .read(let read):
            begin(Call(frame: id, request: nil, ticket: ticket, permit: permit(for: ticket, author: author)), on: channel) {
                .value(await read(arguments, $0))
            }
            return
        case .readReply(let read):
            let permit = MCPPermit(ticket, of: access, author: author, conversation: caller?.conversation, channel: channel.id)
            let call = Call(frame: id, request: nil, ticket: ticket, permit: permit)
            call.onCancel = tool.onCancel.map { cancel in { cancel(arguments, permit) } }
            tool.onCall?(arguments, permit)
            begin(call, on: channel) {
                .reply(await read(arguments, $0))
            }
            return
        case .change(let change), .start(let change), .submit(let change): work = change
        }
        guard arguments["session"]?.string == channel.session else { return reply(.failure(.sessionMismatch)) }
        guard let key = arguments["request_key"]?.string, (1...128).contains(key.utf8.count) else {
            return reply(.failure(.requestKeyRequired))
        }
        if let code = tool.refuse(arguments) { return reply(.failure(code)) }
        let change = Change(tool: tool, arguments: arguments, key: key, needs: needs, ticket: ticket, author: author, frame: id)
        if let file {
            read(file, for: change, on: channel)
        } else {
            register(change, on: channel) { await work(arguments, $0) }
        }
    }

    /// A call that changes something, before it is known whether it is a new one.
    private struct Change: Sendable {
        let tool: MCPTool
        let arguments: MCPJSON
        let key: String
        let needs: Set<MCPGrant>
        let ticket: MCPAccess.Ticket
        let author: String?
        let frame: Int
    }

    /// Reads the file first, also for a repeated request: only its bytes tell whether it is the same one.
    private func read(_ file: MCPTool.File, for change: Change, on channel: Channel) {
        let isFull = channels.values.reduce(0) { $0 + $1.calls.values.filter(\.holdsFile).count } >= Self.fileLimit
        guard !isFull else {
            return send(MCPFrame(kind: .result, id: change.frame, reply: .failure(.tooManyRequests)), on: channel)
        }
        let call = Call(frame: change.frame, request: nil, ticket: change.ticket, permit: permit(for: change.ticket, author: change.author), holdsFile: true)
        channel.calls[call.id] = call
        call.task = Task { [weak self, weak channel, permit = call.permit] in
            let result = permit.isValid ? await file.read(change.arguments, permit) : .failure(.permissionRequired)
            let content = (try? result.get()).map { SHA256.hash(data: $0) }
            guard let self else { return }
            self.queue.async {
                guard let channel, self.channels[channel.id] != nil, channel.calls.removeValue(forKey: call.id) != nil else { return }
                // The consent may have gone while the file was being read. Then not even a conflict is reported.
                guard self.access.isValid(change.ticket) else {
                    return self.answer(call, self.refusal(of: change.ticket, on: channel), on: channel)
                }
                switch result {
                case .success(let data):
                    self.register(change, content: content, on: channel) { await file.save(data, $0) }
                case .failure(let code):
                    // Without the bytes nobody can say that this is the same request, and it must not be done again.
                    let codes: [MCPRequestLedger.Recalled: MCPErrorCode] = [.unknown: code, .same: .unavailable, .conflict: .requestConflict]
                    let recalled = channel.requests.recall(key: change.key, tool: change.tool.name, arguments: change.arguments)
                    self.answer(call, .failure(codes[recalled] ?? code), on: channel)
                }
            }
        }
    }

    /// Does a new request and only answers a known one.
    private func register(_ change: Change, content: SHA256.Digest? = nil, on channel: Channel,
                          _ work: @escaping @Sendable (MCPPermit) async -> MCPOutcome) {
        func reply(_ reply: MCPReply) { send(MCPFrame(kind: .result, id: change.frame, reply: reply), on: channel) }
        let ticket = change.ticket
        switch channel.requests.register(key: change.key, tool: change.tool.name, arguments: change.arguments, content: content, needs: change.needs,
                                          state: change.tool.asksFirst ? .waiting : .running) {
        case .new(let request):
            let isSubmitted = if case .submit = change.tool.work { true } else { false }
            let permit = MCPPermit(ticket, of: access, author: change.author) { [weak self, weak channel] state in
                self?.queue.async { [weak self, weak channel] in
                    guard let self, let channel, self.access.isValid(ticket) else { return }
                    channel.requests.progress(request.id, state)
                    guard isSubmitted, let call = channel.calls.values.first(where: { $0.request == request.id }),
                          let current = channel.requests[request.id] else { return }
                    self.answer(call, Self.reply(current), on: channel)
                }
            }
            let call = Call(frame: change.frame, request: request.id, ticket: ticket, permit: permit, holdsFile: content != nil)
            if case .start = change.tool.work { answer(call, Self.reply(request), on: channel) }
            begin(call, on: channel) { .outcome(await work($0)) }
        case .known(let request):
            guard access.isValid(ticket) else { return reply(refusal(of: ticket, on: channel)) }
            if request.state == .done, !request.ids.isEmpty, let verify = change.tool.verify {
                verifyAndReply(request, verify: verify, frame: change.frame, ticket: ticket, author: change.author, on: channel)
            } else {
                reply(Self.reply(request))
            }
        case .conflict: reply(.failure(.requestConflict))
        case .full: reply(.failure(.tooManyRequests))
        }
    }

    private func permit(for ticket: MCPAccess.Ticket, author: String? = nil) -> MCPPermit {
        MCPPermit(ticket, of: access, author: author)
    }

    private func verifyAndReply(_ request: MCPRequestLedger.Request,
                                verify: @escaping @Sendable ([UUID], [UUID: SHA256.Digest], MCPPermit) async -> Bool,
                                frame: Int, ticket: MCPAccess.Ticket, author: String?, on channel: Channel) {
        begin(Call(frame: frame, request: nil, ticket: ticket, permit: permit(for: ticket, author: author)), on: channel) { permit in
            guard permit.isValid else { return .reply(.failure(.permissionRequired)) }
            let exists = await verify(request.ids, request.resultDigests, permit)
            guard permit.isValid else { return .reply(.failure(.permissionRequired)) }
            return .reply(exists ? Self.reply(request) : .failure(.unavailable))
        }
    }

    private func begin(_ call: Call, on channel: Channel, _ work: @escaping @Sendable (MCPPermit) async -> Result) {
        channel.calls[call.id] = call
        call.task = Task { [weak self, weak channel, permit = call.permit] in
            let result = permit.isValid ? await work(permit) : .outcome(MCPOutcome(state: .interrupted))
            guard let self else { return }
            self.queue.async {
                guard let channel else { return }
                self.finish(call, result, on: channel)
            }
        }
    }

    private func finish(_ call: Call, _ result: Result, on channel: Channel) {
        guard channels[channel.id] != nil, channel.calls.removeValue(forKey: call.id) != nil else { return }
        if let request = call.request, case .outcome(let outcome) = result { channel.requests.finish(request, outcome) }
        // The last check, right before the result leaves the app.
        guard access.isValid(call.ticket) else { return answer(call, refusal(of: call.ticket, on: channel), on: channel) }
        switch result {
        case .value(let value): answer(call, MCPReply(isError: false, body: value), on: channel)
        case .reply(let reply): answer(call, reply, on: channel)
        case .outcome: answer(call, call.request.flatMap { channel.requests[$0] }.map(Self.reply) ?? refusal(of: call.ticket, on: channel), on: channel)
        }
    }

    private func answer(_ call: Call, _ reply: MCPReply, on channel: Channel) {
        guard !call.isAnswered else { return }
        call.isAnswered = true
        send(MCPFrame(kind: .result, id: call.frame, reply: reply), on: channel)
    }

    private func refusal(of ticket: MCPAccess.Ticket, on channel: Channel) -> MCPReply {
        if access.lostOnlyFolder(ticket) { return .failure(.folderUnavailable) }
        if case .paired = access.standing(of: channel.id) { return .failure(.permissionRequired) }
        return .failure(.pairingRequired)
    }

    /// The user took something back: ends at once whatever depended on it, and the card of a disconnected channel.
    private func stopWithdrawn() {
        for channel in channels.values {
            for call in channel.calls.values where !access.isValid(call.ticket) {
                stop(call, on: channel)
                answer(call, refusal(of: call.ticket, on: channel), on: channel)
            }
            if access.standing(of: channel.id) == .disconnected { pairing.close(channel.id) }
        }
        tools.values.forEach { $0.onWithdrawal?() }
        reportCard()
    }

    /// The call stays listed until its work has really ended, which may still change the request's state.
    private func stop(_ call: Call, on channel: Channel) {
        call.stop()
        if let request = call.request { channel.requests.requestCancellation(request) }
    }

    /// Only requests of this very channel. Another client's request looks the same as one that never was.
    private func ownRequest(_ arguments: MCPJSON, cancel: Bool, frame: Int, on channel: Channel) {
        func reply(_ reply: MCPReply) { send(MCPFrame(kind: .result, id: frame, reply: reply), on: channel) }
        if cancel, arguments["session"]?.string != channel.session { return reply(.failure(.sessionMismatch)) }
        guard let id = arguments["request_id"]?.string.flatMap(UUID.init), let request = channel.requests[id] else {
            return reply(.failure(.requestNotFound))
        }
        guard let ticket = access.ticket(for: request.needs, on: channel.id) else { return reply(.failure(.permissionRequired)) }
        access.markUsed(channel.id)
        if cancel {
            guard let key = arguments["request_key"]?.string, (1...128).contains(key.utf8.count) else { return reply(.failure(.requestKeyRequired)) }
            switch channel.requests.register(key: key, tool: MCPBridge.requestCancel, arguments: arguments, cancellationOf: id) {
            case .conflict: return reply(.failure(.requestConflict))
            case .full: return reply(.failure(.tooManyRequests))
            case .known: break
            case .new:
                if !request.cancelling, let call = channel.calls.values.first(where: { $0.request == id }) { stop(call, on: channel) }
            }
        }
        guard access.isValid(ticket) else { return reply(refusal(of: ticket, on: channel)) }
        let current = channel.requests[id] ?? request
        if current.state == .done, !current.ids.isEmpty, let verify = tools[current.tool]?.verify {
            let author = access.permanentName(of: channel.id) ?? channel.client
            verifyAndReply(current, verify: verify, frame: frame, ticket: ticket, author: author, on: channel)
        } else {
            reply(Self.reply(current))
        }
    }

    private static func reply(_ request: MCPRequestLedger.Request) -> MCPReply {
        var body: [String: MCPJSON] = ["request_id": .string(request.id.uuidString.lowercased()), "state": .string(request.state.rawValue)]
        if request.cancelling { body["cancelling"] = .bool(true) }
        if !request.ids.isEmpty { body["result_ids"] = .array(request.ids.map { .string($0.uuidString.lowercased()) }) }
        if let code = request.errorCode {
            body["code"] = .string(code.rawValue)
            body["message"] = .string(code.text)
            return MCPReply(isError: true, body: .object(body))
        }
        return MCPReply(isError: false, body: .object(body))
    }

    private func pairStatus(of channel: Channel) -> MCPReply {
        var body: [String: MCPJSON] = ["session": .string(channel.session)]
        let polish = L10n.currentLanguage == .polish
        func say(_ state: String, _ english: String, _ polishText: String) {
            body["state"] = .string(state)
            body["message"] = .string(polish ? polishText : english)
        }
        switch access.standing(of: channel.id) {
        case .paired(let grants):
            // Tasks say themselves what is missing. A client that can't see them shouldn't hear of them here.
            body["access"] = .object(Dictionary(uniqueKeysWithValues: offered.filter { $0 != .tasks }.map { ($0.rawValue, MCPJSON.bool(grants.contains($0))) }))
            if access.permanentName(of: channel.id) != nil {
                say("paired", "Paired. New sessions of this connection don't need a code.", "Sparowano. Nowe sesje tego połączenia nie wymagają kodu.")
            } else {
                say("paired", "Paired until this client closes the connection.", "Sparowano do zamknięcia połączenia przez tego klienta.")
            }
            return MCPReply(isError: false, body: .object(body))
        case .missingSecret: return .failure(.missingSecret)
        case .disconnected:
            say("disconnected", "This connection was disconnected in Hyperglide. Restart the client or connect it again in Hyperglide.",
                "To połączenie odłączono w Hyperglide. Uruchom klienta jeszcze raz albo połącz go tam ponownie.")
            return MCPReply(isError: false, body: .object(body))
        case .unpaired where settling == channel.id:
            say("waiting", "Hyperglide is saving the approval. Call again in a moment.", "Hyperglide zapisuje zgodę. Zapytaj ponownie za chwilę.")
            return MCPReply(isError: false, body: .object(body))
        case .unpaired where settling != nil:
            say("busy", "Another approval is being saved. Try again shortly.", "Trwa zapis innej zgody. Spróbuj za chwilę.")
            return MCPReply(isError: false, body: .object(body))
        case .unpaired where isHeld && pairing.mayAsk(channel.id, now: clock()):
            reportCard()
            say("busy", "Hyperglide is asking about something else. Try again in a moment.",
                "Hyperglide pyta teraz o coś innego. Spróbuj za chwilę.")
            return MCPReply(isError: false, body: .object(body))
        case .unpaired: break
        }

        let permanentName = access.permanentName(of: channel.id)
        let status = pairing.status(of: channel.id, now: clock()) { deadline in
            MCPPairingCard(id: UUID(), code: makeCode(), clientName: permanentName ?? channel.client, connectionID: channel.connection,
                           isPermanent: permanentName != nil, offered: offered.filter { access.admits($0, on: channel.id) },
                           lastGrants: access.lastGrants(of: channel.id), deadline: deadline)
        }
        reportCard()
        switch status {
        case .waiting(let code, let seconds):
            body["code"] = .string(code)
            body["expires_in_seconds"] = .int(Int64(seconds))
            say("waiting", "Compare this code with the card in Hyperglide and approve it there.",
                "Porównaj ten kod z kartą w Hyperglide i zatwierdź go tam.")
        case .denied:
            say("denied", "The user declined. A new code requires a new connection.",
                "Odmówiono. Nowy kod wymaga nowego połączenia.")
        case .busy:
            say("busy", "Another connection is being paired. Try again later.", "Trwa parowanie innego połączenia. Spróbuj później.")
        }
        return MCPReply(isError: false, body: .object(body))
    }

    /// Tells the app about a new card, or that the last one is gone, and takes an unanswered one away on time.
    private func reportCard() {
        let card = pairing.card
        guard card != reported else { return }
        reported = card
        reports.async { [onCard] in onCard(card) }
        if let card { expire(card) }
    }

    /// `answer` checks the time itself; this only takes the card off the screen.
    private func expire(_ card: MCPPairingCard) {
        let now = clock()
        let left = card.deadline > now ? card.deadline - now : 0
        // Recheck after wake without depending on the wall clock.
        queue.asyncAfter(deadline: .now() + .nanoseconds(Int(min(left, NSEC_PER_SEC)))) { [weak self] in
            guard let self, self.pairing.card == card else { return }
            self.pairing.expire(now: self.clock())
            self.pairing.card == nil ? self.reportCard() : self.expire(card)
        }
    }
}
