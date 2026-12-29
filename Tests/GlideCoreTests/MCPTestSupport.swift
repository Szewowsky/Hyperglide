import Foundation
import Security
import XCTest
@testable import GlideCore

extension MCPGrant {
    /// What any connection can be allowed. Tasks are only for T3 Code: `MCPTaskToolsTests`.
    static let ordinary = allCases.filter { $0 != .tasks }
}

/// A controlled MCP client: starts the real helper as its own process and talks to it over stdio.
final class MCPTestClient {
    /// What Claude Code says about cards.
    static let cards: MCPJSON = .object(["extensions": .object(["io.modelcontextprotocol/ui": .object([
        "mimeTypes": .array([.string("text/html;profile=mcp-app")]),
    ])])])

    enum Era: String, CaseIterable { case initialize = "2025-11-25", metadata = "2026-07-28" }

    struct Answer: Equatable {
        var isError: Bool
        var body: MCPJSON
        var image: Data? = nil
        var state: String? { body["state"]?.string }
        var code: String? { body["code"]?.string }
        var session: String { body["session"]?.string ?? "" }
    }

    static var helper: URL {
        Bundle(for: MCPTestClient.self).bundleURL.deletingLastPathComponent().appending(path: "hyperglide-mcp")
    }

    let process = Process()
    private let name: String
    private let version: String?
    private let capabilities: MCPJSON
    private var era: Era
    /// The helper's answer to `initialize`.
    private(set) var greeting: MCPJSON?
    private let toHelper = Pipe(), fromHelper = Pipe()
    private let arrived = NSCondition()
    private var paused = false
    func pauseReading(_ value: Bool) {
        arrived.withLock {
            paused = value
            arrived.broadcast()
        }
    }
    private var answers: [String: MCPJSON] = [:]
    private var lastID = 0

    /// - Parameter thread: number of the T3 conversation, as T3 gives it to every server it starts.
    init(_ directory: URL, name: String = "Klient testowy", version: String? = "1", capabilities: MCPJSON = .object([:]),
         connection: String = "wspolne-id", era: Era = .initialize, secret: String? = nil, thread: String? = nil, appRequirement: String? = nil) throws {
        self.name = name
        self.version = version
        self.capabilities = capabilities
        self.era = era
        process.executableURL = Self.helper
        process.arguments = ["--connection", connection]
        // Nothing from this process's environment, and a home of its own.
        process.environment = ["HYPERGLIDE_MCP_TEST_DIRECTORY": directory.path, "CFFIXED_USER_HOME": directory.path]
        process.environment?["HYPERGLIDE_MCP_TEST_REQUIREMENT"] = appRequirement
        process.environment?["HYPERGLIDE_MCP_SECRET"] = secret
        process.environment?["T3CODE_THREAD_ID"] = thread
        process.standardInput = toHelper
        process.standardOutput = fromHelper
        process.standardError = FileHandle.nullDevice
        _ = fcntl(toHelper.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        try process.run()
        Thread.detachNewThread { [self] in read() }
        if era == .initialize { initialize() }
    }

    private var info: MCPJSON {
        var info: [String: MCPJSON] = ["name": .string(name)]
        info["version"] = version.map(MCPJSON.string)
        return .object(info)
    }

    /// Also what a client of the newer era falls back to. Then it speaks as the earlier ones, without metadata.
    func initialize() {
        era = .initialize
        greeting = request("initialize", ["protocolVersion": .string(Era.initialize.rawValue), "capabilities": capabilities, "clientInfo": info])
        write(["method": .string("notifications/initialized")])
    }

    deinit { if process.isRunning { process.terminate() } }

    private func read() {
        var buffer = MCPLineBuffer(limit: 1 << 24)
        while case let data = fromHelper.fileHandleForReading.availableData, !data.isEmpty {
            arrived.withLock {
                let end = Date(timeIntervalSinceNow: 5)
                while paused && arrived.wait(until: end) {}
            }
            for line in (try? buffer.append(data)) ?? [] {
                let message = (try? JSONDecoder().decode(MCPJSON.self, from: line)) ?? .string("not JSON")
                arrived.withLock {
                    answers[String(describing: message["id"] ?? .null)] = message
                    arrived.broadcast()
                }
            }
        }
    }

    func writeRaw(_ line: String) { try? toHelper.fileHandleForWriting.write(contentsOf: Data((line + "\n").utf8)) }

    private func write(_ message: [String: MCPJSON]) {
        var message = message
        message["jsonrpc"] = .string("2.0")
        writeRaw(String(decoding: MCPJSON.line(MCPJSON.object(message)), as: UTF8.self))
    }

    /// Sends without waiting. The id is for `answer(to:)`.
    func send(_ method: String, _ params: [String: MCPJSON] = [:]) -> Int {
        lastID += 1
        var params = params
        if era == .metadata {
            params["_meta"] = .object(["io.modelcontextprotocol/protocolVersion": .string(era.rawValue),
                                       "io.modelcontextprotocol/clientInfo": info,
                                       "io.modelcontextprotocol/clientCapabilities": capabilities])
        }
        write(["id": .int(Int64(lastID)), "method": .string(method), "params": .object(params)])
        return lastID
    }

    func sendCall(_ tool: String, _ arguments: [String: MCPJSON] = [:]) -> Int {
        send("tools/call", ["name": .string(tool), "arguments": .object(arguments)])
    }

    /// The whole message, or nil after `timeout`.
    func message(id: MCPJSON, timeout: TimeInterval = 5) -> MCPJSON? {
        arrived.withLock {
            let end = Date(timeIntervalSinceNow: timeout)
            while answers[String(describing: id)] == nil { guard arrived.wait(until: end) else { return nil } }
            return answers[String(describing: id)]
        }
    }

    func request(_ method: String, _ params: [String: MCPJSON] = [:]) -> MCPJSON {
        message(id: .int(Int64(send(method, params)))) ?? .string("no answer")
    }

    func answer(to id: Int, file: StaticString = #filePath, line: UInt = #line) -> Answer {
        let message = message(id: .int(Int64(id)))
        if let result = message?["result"], result["structuredContent"] == nil, case .array(let content)? = result["content"],
           let text = content.first?["text"]?.string, let body = try? JSONDecoder().decode(MCPJSON.self, from: Data(text.utf8)) {
            XCTAssertEqual(content.count, 2, file: file, line: line)
            XCTAssertEqual(content.last?["type"], .string("image"), file: file, line: line)
            XCTAssertEqual(content.last?["mimeType"], .string("image/jpeg"), file: file, line: line)
            return Answer(isError: result["isError"] == .bool(true), body: body, image: content.last?["data"]?.string.flatMap { Data(base64Encoded: $0) })
        }
        guard let result = message?["result"], let body = result["structuredContent"] else {
            // An MCP error instead of a result: its number as the code.
            guard case .int(let number)? = message?["error"]?["code"] else {
                XCTFail("no answer from the helper: \(String(describing: message))", file: file, line: line)
                return Answer(isError: true, body: .null)
            }
            return Answer(isError: true, body: .object(["code": .string(String(number))]))
        }
        return Answer(isError: result["isError"] == .bool(true), body: body)
    }

    func call(_ tool: String, _ arguments: [String: MCPJSON] = [:], file: StaticString = #filePath, line: UInt = #line) -> Answer {
        answer(to: sendCall(tool, arguments), file: file, line: line)
    }

    func pairStatus(file: StaticString = #filePath, line: UInt = #line) -> Answer { call("pair_status", file: file, line: line) }

    func cancel(_ id: Int) {
        write(["method": .string("notifications/cancelled"), "params": .object(["requestId": .int(Int64(id))])])
    }

    /// As a client does it: closes the input and waits for the helper to end by itself.
    func close(file: StaticString = #filePath, line: UInt = #line) {
        try? toHelper.fileHandleForWriting.close()
        XCTAssertTrue(eventually(timeout: 5) { !self.process.isRunning }, "the helper outlived its client", file: file, line: line)
    }

    func kill() {
        Darwin.kill(process.processIdentifier, SIGKILL)
        process.waitUntilExit()
    }
}

/// The app's end with tools that only count, a clock moved by hand and cards kept instead of shown.
final class MCPTestApp: @unchecked Sendable {
    private let lock = NSLock()
    private var cards: [MCPPairingCard?] = []
    private var ahead: UInt64 = 0
    private var counts: [String: Int] = [:]
    private var open = false
    private var made: [UUID] = []
    let access: MCPAccess
    /// Runs where the server works, whenever it looks at the time.
    var onClock: (() -> Void)?
    private(set) var server: MCPServer!

    init(_ directory: URL, version: Int = MCPBridge.version, trust: MCPPeerTrust = MCPPeerTrust(requirement: nil),
         storage: MCPTestStorage = MCPTestStorage(), cardLifetime: UInt64 = MCPPairing.cardLifetime) throws {
        access = MCPAccess(storage: storage)
        let start = MCPClock.now()
        let real = cardLifetime != MCPPairing.cardLifetime
        server = MCPServer(directory: directory, access: access, trust: trust, version: version, tools: [
            MCPTool(name: "test_read", work: .read { [weak self] _, _ in self?.count("read"); return .object([:]) }),
            MCPTool(name: "test_large", work: .read { _, _ in
                .object(["x": .string(String(repeating: "a", count: MCPBridge.frameLimit))])
            }),
            MCPTool(name: "test_effect", work: .change { [weak self] _, _ in self?.make("effect") ?? MCPOutcome(state: .failed) }),
            MCPTool(name: "test_slow", work: .change { [weak self] _, permit in
                await self?.steps(permit) ?? MCPOutcome(state: .failed)
            }),
            // The same with consents: reading, adding, and something long that may use the Shelf.
            MCPTool(name: "test_shelf", grants: [.shelf], work: .read { [weak self] _, _ in
                self?.count("shelf")
                return .object(["text": .string("PRIVATE")])
            }),
            MCPTool(name: "test_skills", grants: [.skills], work: .read { [weak self] _, _ in self?.count("skills"); return .object([:]) }),
            MCPTool(name: "test_recording", grants: [.recording], work: .read { [weak self] _, _ in self?.count("recording"); return .object([:]) }),
            MCPTool(name: "test_add", grants: [.shelf], work: .change { [weak self] _, permit in
                guard permit.isValid else { return MCPOutcome(state: .interrupted) }
                return self?.make("add") ?? MCPOutcome(state: .failed)
            }),
            MCPTool(name: "test_run", grants: [.skills], alsoNeeds: { $0["materials"] == nil ? [] : [.shelf] }, work: .start { [weak self] _, permit in
                await self?.steps(permit) ?? MCPOutcome(state: .failed)
            }),
            MCPTool(name: "test_review", grants: [.skills], work: .start { [weak self] _, permit in
                permit.progress(.waiting)
                permit.progress(.inReview)
                return await self?.steps(permit) ?? MCPOutcome(state: .failed)
            }),
            // Never look at the permit: the result comes back only after the consent is gone.
            MCPTool(name: "test_stubborn_read", grants: [.shelf], work: .read { [weak self] _, _ in
                self?.count("stubborn")
                while self?.isOpen == false { usleep(2000) }
                self?.count("stubborn end")
                return .object(["text": .string("PRIVATE")])
            }),
            MCPTool(name: "test_stubborn_add", grants: [.shelf], work: .change { [weak self] _, _ in
                self?.count("stubborn")
                while self?.isOpen == false { usleep(2000) }
                return self?.make("add") ?? MCPOutcome(state: .failed)
            }),
        ], clock: { [weak self] in self?.onClock?(); return real ? MCPClock.now() : start + (self?.lock.withLock { self!.ahead } ?? 0) },
        makeCode: MCPPairing.randomCode, cardLifetime: cardLifetime) { [weak self] card in
            self?.lock.withLock { self?.cards.append(card) }
        }
        try server.start()
    }

    /// Two steps with a wait between them, like a skill.
    private func steps(_ permit: MCPPermit) async -> MCPOutcome {
        count("first step")
        while !isOpen {
            guard permit.isValid else {
                count("stopped")
                return MCPOutcome(state: .interrupted)
            }
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
        guard permit.isValid else { return MCPOutcome(state: .interrupted) }
        count("second step")
        return MCPOutcome(state: .done)
    }

    private func make(_ what: String) -> MCPOutcome {
        let id = UUID()
        lock.withLock {
            counts[what, default: 0] += 1
            made.append(id)
        }
        return MCPOutcome(state: .done, ids: [id])
    }

    private func count(_ what: String) { lock.withLock { counts[what, default: 0] += 1 } }
    private var isOpen: Bool { lock.withLock { open } }

    func done(_ what: String) -> Int { lock.withLock { counts[what] ?? 0 } }
    func letSlowFinish() { lock.withLock { open = true } }
    func advance(seconds: Double) { lock.withLock { ahead += UInt64(seconds * 1e9) } }

    /// What the tools created, as a client reads it.
    var madeIDs: [String] { lock.withLock { made.map { $0.uuidString.lowercased() } } }

    /// Every card ever shown.
    var shown: [MCPPairingCard] { lock.withLock { cards.compactMap { $0 } } }
    /// The card on screen now.
    var card: MCPPairingCard? { lock.withLock { cards.last ?? nil } }

    /// The user compares the client's code with the card and answers.
    @discardableResult
    func answer(_ client: MCPTestClient, approve: Bool, grants: Set<MCPGrant> = [], file: StaticString = #filePath,
                line: UInt = #line) -> MCPTestClient.Answer {
        let status = client.pairStatus(file: file, line: line)
        XCTAssertEqual(status.state, "waiting", file: file, line: line)
        XCTAssertTrue(eventually { self.card?.code == status.code }, "the card shows another code", file: file, line: line)
        if let card { XCTAssertTrue(server.answer(card.id, approve: approve, grants: grants), file: file, line: line) }
        return client.pairStatus(file: file, line: line)
    }
}

/// The stores of the consents, in memory. Each can stop taking changes or stop answering, and all of them outlive a
/// `MCPAccess`, as they do a restart.
final class MCPTestStorage: MCPAccessStorage, @unchecked Sendable {
    enum Store: String, CaseIterable { case block, registry, seal, secret }

    private let lock = NSLock()
    private var blocked = false
    private var items: [MCPAccessItem: Data] = [:]
    private var broken: Set<Store> = [], silent: Set<Store> = []
    private var left: Int?
    private(set) var log: [String] = []
    /// While a store is being written.
    var onWrite: (() -> Void)?
    /// While the time of the last use is being written, as on a disk that keeps its caller waiting.
    var onUse: (() -> Void)?
    /// While a store is being read, as a Keychain that keeps its caller waiting.
    var onRead: ((MCPAccessItem) -> Void)?

    /// Refuse every change, as a full disk or a locked Keychain does.
    func refuse(_ stores: Set<Store>) { lock.withLock { broken = stores } }
    /// Can't be read.
    func hide(_ stores: Set<Store>) { lock.withLock { silent = stores } }
    /// The app is killed after this many more changes: later ones never happen.
    func kill(after changes: Int?) { lock.withLock { left = changes } }
    func clearLog() { lock.withLock { log = [] } }

    subscript(item: MCPAccessItem) -> Data? {
        get { lock.withLock { items[item] } }
        set { lock.withLock { items[item] = newValue } }
    }
    var registry: String { self[.registry].map { String(decoding: $0, as: UTF8.self) } ?? "" }

    private static func store(of item: MCPAccessItem) -> Store {
        switch item {
        case .registry, .lastUsed, .t3Entries: .registry
        case .recheck: .block
        case .seal: .seal
        case .secret: .secret
        }
    }

    private func change(_ store: Store, _ what: String, _ body: () -> Void) -> Bool {
        lock.withLock {
            log.append(what)
            if left == 0 { return false }
            left = left.map { $0 - 1 }
            guard !broken.contains(store) else { return false }
            body()
            return true
        }
    }

    var isBlocked: Bool { lock.withLock { blocked } }
    let markersDamaged = false
    func setBlocked(_ blocked: Bool) { _ = change(.block, "block \(blocked)") { self.blocked = blocked } }
    func read(_ item: MCPAccessItem) -> MCPStored {
        onRead?(item)
        return lock.withLock { silent.contains(Self.store(of: item)) ? .failed : items[item].map(MCPStored.data) ?? .none }
    }
    func write(_ data: Data, to item: MCPAccessItem) -> Bool {
        if item == .lastUsed {
            onUse?()
            self[item] = data
            return true
        }
        onWrite?()
        return change(Self.store(of: item), "write \(Self.store(of: item))") { items[item] = data }
    }
    func delete(_ item: MCPAccessItem) -> Bool { change(Self.store(of: item), "delete \(Self.store(of: item))") { items[item] = nil } }
}

func eventually(timeout: TimeInterval = 10, _ condition: () -> Bool) -> Bool {
    let end = Date(timeIntervalSinceNow: timeout)
    while !condition() {
        guard Date() < end else { return false }
        usleep(2000)
    }
    return true
}

/// A folder for one test, removed after it.
class MCPTestCase: XCTestCase {
    private(set) var root: URL!
    var directory: URL { root.appending(path: "m", directoryHint: .isDirectory) }

    override func setUpWithError() throws {
        // Short: a socket's path has at most 103 bytes.
        root = FileManager.default.temporaryDirectory.appending(path: "mcp-\(UUID().uuidString.prefix(6))", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: MCPTestClient.helper.path), "build the helper first")
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }

    func mode(_ url: URL) -> mode_t {
        var info = stat()
        return lstat(url.path, &info) == 0 ? info.st_mode & 0o7777 : 0
    }

    static func change(_ status: MCPTestClient.Answer, key: String, value: String = "a") -> [String: MCPJSON] {
        ["session": .string(status.session), "request_key": .string(key), "value": .string(value)]
    }
}
