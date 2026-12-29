import Darwin
import Foundation

/// The MCP server a client starts, over stdio. It answers what needs no app by itself and passes tool calls to the app.
/// It never starts the app, decides nothing about access and never repeats a call.
///
/// Speaks both eras of MCP: 2026-07-28, where every request carries its version in `_meta`, and the earlier ones that
/// begin with `initialize`.
public final class MCPHelper: @unchecked Sendable {
    static let modern = "2026-07-28"
    /// Newest first. 2025-03-26 is left out: it alone requires JSON-RPC batches.
    static let legacy = ["2025-11-25", "2025-06-18", "2024-11-05"]

    /// Larger than a frame to the app, whose limit then answers with an error instead of ending the client's session.
    static let messageLimit = 1024 * 1024

    private struct Pending {
        let request: MCPJSON
        let tool: String
        let modern: Bool
    }

    private let directory: URL
    private let trust: MCPPeerTrust?
    private let connection: String?
    private let secret: String?
    private let conversation: String?
    private let input: Int32
    private let output: Int32

    // Only the thread of `run`.
    private var initialized = false
    private var client: String?
    /// Version and cards only from `initialize`.
    private var clientVersion: String?
    private var showsCards = false

    /// Guards the channel and its requests. The socket is closed only when nobody sends.
    private let lock = NSLock()
    private var socket: Int32?
    private var pending: [Int: Pending] = [:]
    // A client cancelling its wait doesn't cancel the frame already coming from the app.
    private var shelfReads: Set<Int> = []
    private var lastID = 0

    private let outputLock = NSLock()

    /// - Parameters:
    ///   - trust: what the app must be signed with; nil when this copy can't tell, and then no app is contacted.
    ///   - connection: public name of the connection from the client's configuration. Gives no access.
    ///   - secret: of a permanent connection, from the client's private storage. Goes only to the app.
    ///   - conversation: number of the T3 Code conversation this helper was started for; nil or empty outside T3.
    public init(directory: URL = MCPBridge.directory, trust: MCPPeerTrust?, connection: String?, secret: String? = nil, conversation: String? = nil,
                input: Int32 = STDIN_FILENO, output: Int32 = STDOUT_FILENO) {
        self.directory = directory
        self.trust = trust
        self.connection = connection
        self.secret = secret
        self.conversation = conversation.flatMap { $0.isEmpty ? nil : $0 }
        self.input = input
        self.output = output
    }

    /// Until the client closes the input. The process should end then, which closes the channel to the app.
    public func run() {
        var buffer = MCPLineBuffer(limit: Self.messageLimit)
        var bytes = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let count = read(input, &bytes, bytes.count)
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { return }
            let lines = buffer.append(Data(bytes[..<count])) {
                fail(.null, -32700, "Message too long")
            }
            lines.forEach(handle)
        }
    }

    // MARK: MCP

    private func handle(_ line: Data) {
        guard let message = try? JSONDecoder().decode(MCPJSON.self, from: line) else { return fail(.null, -32700, "Parse error") }
        guard let method = message["method"]?.string else { return fail(message["id"] ?? .null, -32600, "Invalid request") }
        let params = message["params"] ?? .object([:])
        guard let id = message["id"] else {
            if method == "notifications/cancelled", let request = params["requestId"] { forget(request) }
            return
        }

        // In T3 every client begins with `initialize`: only there it has to say who it is. And it says it once.
        if conversation != nil {
            if method == "server/discover" { return fail(id, -32601, "Method not found") }
            if method == "initialize", initialized { return fail(id, -32600, "Already initialized") }
        }

        let meta = params["_meta"]
        // After `initialize` the whole process is of the earlier era.
        let declared = initialized ? nil : meta?["io.modelcontextprotocol/protocolVersion"]
        if let declared {
            guard declared.string == Self.modern else {
                return fail(id, -32022, "Unsupported protocol version", data: .object([
                    "supported": .array(([Self.modern] + Self.legacy).map(MCPJSON.string)), "requested": declared,
                ]))
            }
            guard meta?["io.modelcontextprotocol/clientCapabilities"]?.isObject == true else {
                return fail(id, -32602, "Missing client capabilities")
            }
            if let name = meta?["io.modelcontextprotocol/clientInfo"]?["name"]?.string { client = name }
        } else if method == "initialize" {
            initialized = true
            client = params["clientInfo"]?["name"]?.string
            clientVersion = params["clientInfo"]?["version"]?.string
            showsCards = MCPTaskCaller.showsCards(params["capabilities"])
            let wanted = params["protocolVersion"]?.string ?? ""
            var result: [String: MCPJSON] = [
                "protocolVersion": .string(Self.legacy.contains(wanted) ? wanted : Self.legacy[0]),
                "capabilities": Self.capabilities, "serverInfo": Self.serverInfo,
            ]
            if caller.isSupported {
                result["capabilities"] = Self.taskCapabilities
                result["instructions"] = .string(MCPTaskTools.instructions)
            }
            return succeed(id, modern: false, result)
        } else if method == "ping" {
            return succeed(id, modern: false, [:])
        } else if !initialized {
            return fail(id, -32602, "Missing protocol version")
        }

        let modern = declared != nil
        switch method {
        case "server/discover" where modern:
            succeed(id, modern: true, [
                "supportedVersions": .array(([Self.modern] + Self.legacy).map(MCPJSON.string)),
                "capabilities": Self.capabilities, "ttlMs": .int(0), "cacheScope": .string("private"),
            ])
        case "tools/list":
            var result: [String: MCPJSON] = ["tools": .array(MCPBridge.tools + (caller.isSupported ? MCPTaskTools.tools : []))]
            if modern { result.merge(["ttlMs": .int(0), "cacheScope": .string("private")]) { $1 } }
            succeed(id, modern: modern, result)
        case "tools/call":
            guard let tool = params["name"]?.string else { return fail(id, -32602, "Missing tool name") }
            call(tool, params["arguments"] ?? .object([:]), Pending(request: id, tool: tool, modern: modern))
        case "resources/list" where caller.isSupported:
            succeed(id, modern: modern, ["resources": .array([.object([
                "uri": .string(MCPTaskTools.documentURI), "name": .string("hyperglide_task"), "mimeType": .string(MCPTaskTools.documentType),
            ])])])
        case "resources/read" where caller.isSupported:
            guard params["uri"]?.string == MCPTaskTools.documentURI else { return fail(id, -32002, "Resource not found") }
            succeed(id, modern: modern, ["contents": .array([.object([
                "uri": .string(MCPTaskTools.documentURI), "mimeType": .string(MCPTaskTools.documentType), "text": .string(MCPTaskTools.document),
            ])])])
        default:
            fail(id, -32601, "Method not found")
        }
    }

    private var caller: MCPTaskCaller {
        MCPTaskCaller(name: client, version: clientVersion, showsCards: showsCards, conversation: conversation)
    }

    private static let capabilities: MCPJSON = .object(["tools": .object([:])])
    private static let taskCapabilities: MCPJSON = .object([
        "tools": .object([:]), "resources": .object([:]),
        "extensions": .object(["io.modelcontextprotocol/ui": .object(["mimeTypes": .array([.string(MCPTaskTools.documentType)])])]),
    ])
    private static let serverInfo: MCPJSON = .object(["name": .string("hyperglide"), "version": .string(String(MCPBridge.version))])

    private func succeed(_ id: MCPJSON, modern: Bool, _ result: [String: MCPJSON]) {
        var result = result
        if modern {
            result["resultType"] = .string("complete")
            result["_meta"] = .object(["io.modelcontextprotocol/serverInfo": Self.serverInfo])
        }
        write(["id": id, "result": .object(result)])
    }

    private func fail(_ id: MCPJSON, _ code: Int64, _ message: String, data: MCPJSON? = nil) {
        var error: [String: MCPJSON] = ["code": .int(code), "message": .string(message)]
        error["data"] = data
        write(["id": id, "error": .object(error)])
    }

    private func finish(_ pending: Pending, _ reply: MCPReply) {
        if pending.tool == MCPTaskTools.view {
            // Never `isError`: T3 would give the card one general text without the code. And no copy of the data in `content`,
            // which would send every picture to the phone twice.
            let data = reply.isError ? .object(["error": reply.body["code"] ?? .string(MCPErrorCode.unavailable.rawValue)]) : reply.body
            return succeed(pending.request, modern: pending.modern, [
                "structuredContent": data, "content": .array([.object(["type": .string("text"), "text": .string(MCPTaskTools.viewText)])]),
            ])
        }
        if reply.isError, reply.body["code"]?.string == MCPErrorCode.unknownTool.rawValue {
            return fail(pending.request, -32602, reply.body["message"]?.string ?? "Unknown tool")
        }
        let text = String(decoding: MCPJSON.line(reply.body), as: UTF8.self)
        var content: [MCPJSON] = [.object(["type": .string("text"), "text": .string(text)])]
        var result: [String: MCPJSON] = ["isError": .bool(reply.isError)]
        if let image = reply.image {
            // Without `structuredContent`: a client may pass on only that and drop the picture.
            content.append(.object(["type": .string("image"), "mimeType": .string(image.mimeType), "data": .string(image.data.base64EncodedString())]))
        } else {
            result["structuredContent"] = reply.body
        }
        result["content"] = .array(content)
        succeed(pending.request, modern: pending.modern, result)
    }

    private func write(_ message: [String: MCPJSON]) {
        var message = message
        message["jsonrpc"] = .string("2.0")
        var line = MCPJSON.line(MCPJSON.object(message))
        line.append(UInt8(ascii: "\n"))
        outputLock.withLock {
            line.withUnsafeBytes { bytes in
                var sent = 0
                while sent < bytes.count {
                    let count = Darwin.write(output, bytes.baseAddress! + sent, bytes.count - sent)
                    if count < 0, errno == EINTR { continue }
                    guard count > 0 else { return }
                    sent += count
                }
            }
        }
    }

    // MARK: The app

    /// Opens a channel when there is none. The first call after a restart of the app gets a new, unpaired one.
    private func call(_ tool: String, _ arguments: MCPJSON, _ call: Pending) {
        if lock.withLock({ socket == nil }), let problem = connect() { return finish(call, .failure(problem)) }
        let problem = lock.withLock { () -> MCPErrorCode? in
            guard let socket else { return .notConnected }
            lastID += 1
            let isTask = MCPTaskTools.names.contains(tool)
            let frame = MCPJSON.line(MCPFrame(kind: .call, id: lastID, tool: tool, arguments: arguments, caller: isTask ? caller : nil))
            guard frame.count <= MCPBridge.frameLimit else { return .requestTooLarge }
            if tool == MCPBridge.shelfGet {
                guard shelfReads.count < MCPBridge.pendingShelfReads else { return .tooManyRequests }
                shelfReads.insert(lastID)
            }
            pending[lastID] = call
            // Once sent, only the app's answer or the end of the channel finishes the call. It is never sent again.
            if !MCPSocket.send(frame, to: socket) {
                shutdown(socket, SHUT_RDWR) // the reader answers it
            }
            return nil
        }
        if let problem { finish(call, .failure(problem)) }
    }

    private func connect() -> MCPErrorCode? {
        let hello = MCPFrame(kind: .hello, version: MCPBridge.version, client: client.map { String($0.prefix(256)) },
                             connection: connection, secret: secret.map { String($0.prefix(256)) })
        switch greet(hello) {
        case .refused(let problem): return problem
        case .welcome(let socket, let buffer):
            MCPSocket.setTimeout(0, SO_RCVTIMEO, on: socket)
            lock.withLock { self.socket = socket }
            Thread.detachNewThread { [self] in receive(from: socket, buffer) }
            return nil
        }
    }

    private enum Greeting {
        case welcome(Int32, MCPLineBuffer)
        case refused(MCPErrorCode)
    }

    private func greet(_ hello: MCPFrame) -> Greeting {
        guard let trust else { return .refused(.helperUnsigned) }
        let socket: Int32
        do {
            guard let open = try MCPSocket.connect(in: directory) else { return .refused(.appNotRunning) }
            socket = open
        } catch MCPSocketError.unsafe {
            return .refused(.appUntrusted)
        } catch {
            return .refused(.notConnected)
        }
        // Before the first byte goes out.
        guard trust.accepts(peerOf: socket) else {
            close(socket)
            return .refused(.appUntrusted)
        }
        MCPSocket.setTimeout(MCPBridge.handshakeTimeout, SO_RCVTIMEO, on: socket)
        MCPSocket.setTimeout(MCPBridge.handshakeTimeout, SO_SNDTIMEO, on: socket)
        // Sending may fail when the app has already refused and closed: its reason can still be read.
        _ = MCPSocket.send(MCPJSON.line(hello), to: socket)
        var buffer = MCPLineBuffer(limit: MCPBridge.imageFrameLimit)
        guard let first = Self.frames(from: socket, &buffer)?.first else {
            close(socket)
            return .refused(.notConnected)
        }
        guard first.kind == .welcome, first.version == MCPBridge.version else {
            close(socket)
            guard first.version == MCPBridge.version else { return .refused(.versionMismatch) }
            return .refused(first.code.flatMap { MCPErrorCode(rawValue: $0) } ?? .notConnected)
        }
        return .welcome(socket, buffer)
    }

    private func receive(from socket: Int32, _ buffer: MCPLineBuffer) {
        var buffer = buffer
        while let frames = Self.frames(from: socket, &buffer) {
            for frame in frames where frame.kind == .result {
                guard let id = frame.id, let reply = frame.reply else { continue }
                let call = lock.withLock {
                    shelfReads.remove(id)
                    return pending.removeValue(forKey: id)
                }
                guard let call else { continue }
                finish(call, reply)
            }
        }
        let unanswered = lock.withLock { () -> [Pending] in
            self.socket = nil
            shelfReads.removeAll()
            close(socket)
            defer { pending = [:] }
            return pending.sorted { $0.key < $1.key }.map(\.value)
        }
        unanswered.forEach { finish($0, .failure(.channelLost)) }
    }

    /// Waits for at least one frame. nil at the end of the channel, on a timeout and on anything unreadable.
    private static func frames(from socket: Int32, _ buffer: inout MCPLineBuffer) -> [MCPFrame]? {
        while case .data(let data) = MCPSocket.receive(from: socket) {
            guard let lines = try? buffer.append(data) else { return nil }
            let frames = lines.map { try? JSONDecoder().decode(MCPFrame.self, from: $0) }
            guard !frames.contains(where: { $0 == nil }) else { return nil }
            if !frames.isEmpty { return frames.compactMap { $0 } }
        }
        return nil
    }

    /// The client no longer waits for this answer and must not get one. The work goes on: a client also cancels when its
    /// own timeout or turn ends, and asks for the state later with the same `request_key`. Only waiting for a task is
    /// different: whoever cancels that stops the task, so the app hears of it.
    private func forget(_ request: MCPJSON) {
        lock.withLock {
            for (id, call) in pending where call.request == request {
                pending[id] = nil
                guard call.tool == MCPTaskTools.wait, let socket else { continue }
                if !MCPSocket.send(MCPJSON.line(MCPFrame(kind: .cancel, id: id)), to: socket) {
                    shutdown(socket, SHUT_RDWR) // And the end of the channel ends the task.
                }
            }
        }
    }
}
