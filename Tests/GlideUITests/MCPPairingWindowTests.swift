import AppKit
import GlideTestSupport
import SwiftUI
import XCTest
@testable import Glide
@testable import GlideCore

/// The consents in memory, for the window and the list. Can refuse to save.
final class MemoryStorage: MCPAccessStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [MCPAccessItem: Data] = [:]
    private var blocked = false
    var onSave: (() -> Void)?
    var refuses = false
    var entriesUnreadable = false
    private(set) var writes = 0
    var isEmpty: Bool { lock.withLock { items.isEmpty } }
    var secrets: [String] { lock.withLock { items.compactMap { if case .secret = $0.key { String(decoding: $0.value, as: UTF8.self) } else { nil } } } }
    /// Everything kept outside the Keychain.
    var files: String { lock.withLock { items.filter { if case .secret = $0.key { false } else { true } }.values.map { String(decoding: $0, as: UTF8.self) }.joined() } }
    var markersDamaged = false

    var isBlocked: Bool { lock.withLock { blocked } }
    func setBlocked(_ blocked: Bool) { lock.withLock { self.blocked = blocked } }
    func read(_ item: MCPAccessItem) -> MCPStored {
        if item == .t3Entries && entriesUnreadable { return .failed }
        return lock.withLock { items[item].map(MCPStored.data) ?? .none }
    }
    func write(_ data: Data, to item: MCPAccessItem) -> Bool {
        if item == .registry { onSave?() }
        return lock.withLock {
            writes += 1
            if !refuses { items[item] = data }
            return !refuses
        }
    }
    func delete(_ item: MCPAccessItem) -> Bool { lock.withLock { items[item] = nil; return !refuses } }
}

/// A controlled MCP client: the helper's own code on a thread, spoken to through pipes. As a process of its own when the
/// end of a session matters: only a process that ends closes its channel to the app.
final class PipeClient: @unchecked Sendable {
    private let toHelper = Pipe(), fromHelper = Pipe()
    private let arrived = NSCondition()
    private var answers: [Int64: MCPJSON] = [:]
    private var lastID: Int64 = 0

    /// - Parameter connection: nil starts the helper without arguments.
    init(_ directory: URL, name: String, connection: String? = "wspolne-id", secret: String? = nil, asProcess: Bool = false, workingDirectory: URL? = nil) {
        let input = toHelper.fileHandleForReading.fileDescriptor, output = fromHelper.fileHandleForWriting.fileDescriptor
        if asProcess {
            let process = Process()
            process.executableURL = Bundle(for: PipeClient.self).bundleURL.deletingLastPathComponent().appending(path: "hyperglide-mcp")
            if let workingDirectory { process.currentDirectoryURL = workingDirectory }
            process.arguments = connection.map { ["--connection", $0] } ?? []
            // Nothing from this process's environment, and a home of its own.
            process.environment = ["HYPERGLIDE_MCP_TEST_DIRECTORY": directory.path, "CFFIXED_USER_HOME": directory.path]
            process.environment?[MCPBridge.secretVariable] = secret
            process.standardInput = toHelper
            process.standardOutput = fromHelper
            process.standardError = FileHandle.nullDevice
            _ = fcntl(toHelper.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
            XCTAssertNoThrow(try process.run())
        } else {
            Thread.detachNewThread { [self] in
                MCPHelper(directory: directory, trust: .controlled(requirement: nil), connection: connection, secret: secret, input: input, output: output).run()
                try? fromHelper.fileHandleForWriting.close()
            }
        }
        Thread.detachNewThread { [self] in
            var buffer = MCPLineBuffer(limit: 1 << 24)
            while case let data = fromHelper.fileHandleForReading.availableData, !data.isEmpty {
                for line in (try? buffer.append(data)) ?? [] {
                    guard let message = try? JSONDecoder().decode(MCPJSON.self, from: line), case .int(let id)? = message["id"] else { continue }
                    arrived.withLock {
                        answers[id] = message
                        arrived.broadcast()
                    }
                }
            }
        }
        _ = request("initialize", #"{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"\#(name)","version":"1"}}"#)
    }

    private func request(_ method: String, _ params: String) -> MCPJSON? {
        lastID += 1
        let id = lastID
        try? toHelper.fileHandleForWriting.write(contentsOf: Data(#"{"jsonrpc":"2.0","id":\#(id),"method":"\#(method)","params":\#(params)}"#.utf8 + [10]))
        return arrived.withLock {
            let end = Date(timeIntervalSinceNow: 10)
            while answers[id] == nil { guard arrived.wait(until: end) else { return nil } }
            return answers[id]
        }
    }

    func listTools() -> MCPJSON? { request("tools/list", "{}")?["result"]?["tools"] }

    /// Off the main thread, which the app needs meanwhile.
    func call(_ tool: String, _ arguments: String = "{}") async -> MCPJSON? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(returning: self.request("tools/call", #"{"name":"\#(tool)","arguments":\#(arguments)}"#)?["result"]?["structuredContent"])
            }
        }
    }

    func close() { try? toHelper.fileHandleForWriting.close() }
}

/// The card and the list of connected agents, from a controlled client to what it gets. Nothing appears on the desktop.
@MainActor
final class MCPPairingWindowTests: XCTestCase {
    private var root: URL!
    private var storage: MemoryStorage!
    private var access: MCPAccess!
    private var connections: MCPConnections!
    private var controller: MCPPairingWindowController!
    private var announced: [String] = []
    private var now: TimeInterval = 1000
    private var event: NSEvent?
    private var clients: [PipeClient] = []
    private nonisolated(unsafe) var cardClock: UInt64 = 0

    override func setUp() async throws {
        usePolishInterface()
        root = FileManager.default.temporaryDirectory.appending(path: "mcpw-\(UUID().uuidString.prefix(6))", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        storage = MemoryStorage()
        try begin()
    }

    override func tearDown() async throws {
        AccessibleTexts.enable(false)
        AppearanceStore.shared.set(AppearanceStyle())
        end()
        try FileManager.default.removeItem(at: root)
    }

    private func begin(offering grants: [MCPGrant] = MCPGrant.allCases) throws {
        access = MCPAccess(storage: storage)
        let tools = grants.map { grant in
            MCPTool(name: "test_\(grant.rawValue)", grants: [grant], work: .read { _, _ in .object(["text": .string("wynik \(grant.rawValue)")]) })
        }
        let directory = root.appending(path: "m", directoryHint: .isDirectory)
        connections = MCPConnections(access: access) { [access] onCard in
            MCPServer(directory: directory, access: access!, trust: .controlled(requirement: nil), version: MCPBridge.version, tools: tools,
                      clock: { [weak self] in self?.cardClock ?? 0 }, makeCode: { "042917" }, cardLifetime: MCPPairing.cardLifetime, onCard: onCard)
        }
        XCTAssertTrue(connections.start())
        controller = MCPPairingWindowController(connections: connections, offscreen: true)
        controller.uptime = { [weak self] in self?.now ?? 0 }
        controller.cardNow = { [weak self] in self?.cardClock ?? 0 }
        controller.currentInputEvent = { [weak self] in self?.event }
        controller.isVoiceOverRunning = { false }
        controller.announce = { [weak self] in self?.announced.append($0) }
        controller.reduceMotion = { true }
    }

    private func end() {
        clients.forEach { $0.close() }
        clients = []
        connections.stop()
        controller.panelForTesting.close()
    }

    private func client(_ name: String = "Klient testowy") async -> PipeClient {
        let directory = root.appending(path: "m", directoryHint: .isDirectory)
        let client = await Task.detached { PipeClient(directory, name: name) }.value
        clients.append(client)
        return client
    }

    private func until(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        for _ in 0..<500 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition(), file: file, line: line)
    }

    private func asking() async throws -> PipeClient {
        let client = await client()
        let status = await client.call("pair_status")
        XCTAssertEqual(status?["code"], .string("042917"))
        try await until { self.controller.isOpen && self.controller.model.card != nil }
        return client
    }

    private func key(_ code: UInt16, _ characters: String = "", _ flags: NSEvent.ModifierFlags = [], repeats: Bool = false) throws {
        let pressed = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: now, windowNumber: 0, context: nil,
                                                     characters: characters, charactersIgnoringModifiers: characters, isARepeat: repeats, keyCode: code))
        event = pressed
        controller.panelForTesting.sendEvent(pressed)
        event = nil
    }

    private func click(_ control: MCPPairingModel.Control, synthetic: Bool = false) throws {
        let pressed = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseUp, location: .zero, modifierFlags: [], timestamp: now, windowNumber: 0, context: nil,
                                                       eventNumber: 0, clickCount: 1, pressure: 0))
        if synthetic {
            let copy = try XCTUnwrap(CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: .zero, mouseButton: .left))
            copy.setIntegerValueField(.eventSourceUserData, value: SyntheticInput.eventTag)
            event = NSEvent(cgEvent: copy)
        } else {
            event = pressed
        }
        if case .grant(let grant) = control { controller.model.onToggle(grant) } else { controller.model.onPress(control) }
        event = nil
    }

    /// As the user goes on: a press a second after each step came up.
    private func goOn(to step: MCPPairingModel.Step, file: StaticString = #filePath, line: UInt = #line) throws {
        while controller.model.step.rawValue < step.rawValue {
            let before = controller.model.step
            now += 1
            try click(.next)
            guard controller.model.step != before else { return XCTFail("still at \(before)", file: file, line: line) }
        }
        now += 1
    }

    /// Everything the card says, step by step. Leaves it at the question.
    private func textsOfEveryStep() async throws -> [MCPPairingModel.Step: [String]] {
        var shown: [MCPPairingModel.Step: [String]] = [:]
        for step in MCPPairingModel.Step.allCases {
            try goOn(to: step)
            shown[step] = try await texts(controller.panelForTesting)
        }
        return shown
    }

    private func settle(_ window: NSWindow) async throws {
        for _ in 0..<4 {
            window.contentView?.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(25))
        }
    }

    private func texts(_ window: NSWindow) async throws -> [String] {
        AccessibleTexts.enable(true)
        _ = AccessibleTexts.all(in: window)
        try await settle(window)
        return AccessibleTexts.all(in: window)
    }

    // MARK: From the client to the result

    func testFromAControlledClientThroughTheCardToTheResult() async throws {
        let client = try await asking()
        let refused = await client.call("test_shelf")
        XCTAssertEqual(refused?["code"], .string("pairing_required"))
        XCTAssertEqual(controller.model.allowed, [], "every consent is off at first")
        XCTAssertEqual(controller.model.step, .code)
        try goOn(to: .access)
        XCTAssertEqual(controller.model.allowed, [], "the code alone turns nothing on")
        try click(.grant(.shelf))
        try goOn(to: .consent)
        XCTAssertTrue(connections.connections.isEmpty, "nothing before the last answer")
        try click(.approve)
        XCTAssertFalse(controller.isOpen)
        let shelf = await client.call("test_shelf"), skills = await client.call("test_skills")
        XCTAssertEqual(shelf?["text"], .string("wynik shelf"))
        XCTAssertEqual(skills?["code"], .string("permission_required"))

        let id = try XCTUnwrap(connections.connections.first?.id)
        XCTAssertEqual(connections.connections.first?.grants, [.shelf])
        // Turned on in the list: only by a press of the user happening now.
        let press = DeliberateDecisionInput(kind: .click, timestamp: 50)
        connections.set(.skills, true, for: id, input: nil, now: 50, voiceOver: false)
        connections.set(.skills, true, for: id, input: press, now: 60, voiceOver: false)
        connections.set(.skills, true, for: id, input: DeliberateDecisionInput(kind: .click, timestamp: 50, isSynthetic: true), now: 50, voiceOver: false)
        connections.set(.shelf, false, for: id, input: nil, now: 50, voiceOver: false)
        XCTAssertEqual(connections.connections.first?.grants, [])
        connections.set(.skills, true, for: id, input: press, now: 50, voiceOver: false)
        let shelfLater = await client.call("test_shelf"), skillsLater = await client.call("test_skills")
        XCTAssertEqual(shelfLater?["code"], .string("permission_required"))
        XCTAssertEqual(skillsLater?["text"], .string("wynik skills"))
        connections.disconnect(id)
        let gone = await client.call("pair_status")
        XCTAssertEqual(gone?["state"], .string("disconnected"))
        XCTAssertTrue(connections.connections.isEmpty)
    }

    func testOnlyConsentsForReadyToolsAreOffered() async throws {
        end()
        try begin(offering: [.shelf])
        _ = try await asking()
        XCTAssertEqual(controller.model.card?.offered, [.shelf])
        try goOn(to: .access)
        let shown = try await texts(controller.panelForTesting)
        XCTAssertTrue(shown.contains { $0.contains("Półka") }, "\(shown)")
        XCTAssertFalse(shown.contains { $0.contains("Skille") || $0.contains("nagranie") }, "\(shown)")
        // The public server includes both independent grants, and tasks for the connection with T3 Code.
        let server = MCPServer(directory: root, access: MCPAccess(storage: MemoryStorage()), trust: .controlled(requirement: nil),
                               shelf: NoteArchive(root: root.appending(path: "polka")),
                               skills: SkillLibraryStore(root: root.appending(path: "skills"), keychain: FakeSkillIntegrityKeychain())) { _ in }
        XCTAssertEqual(server.offered, [.shelf, .skills, .tasks])
    }

    // MARK: Answers

    func testApprovingNeedsADeliberatePressAndDecliningWorksAtOnce() async throws {
        let client = try await asking()
        // Each step has its own first 0.4 s.
        try click(.next)
        XCTAssertEqual(controller.model.step, .code, "in the first 0.4 s")
        XCTAssertTrue(controller.model.isAttemptRefused)
        now += 1
        try click(.next, synthetic: true)
        controller.model.onPress(.next)
        XCTAssertEqual(controller.model.step, .code)
        try click(.next)
        XCTAssertEqual(controller.model.step, .access)
        XCTAssertFalse(controller.model.isAttemptRefused)
        try click(.grant(.shelf))
        XCTAssertEqual(controller.model.allowed, [], "in the first 0.4 s")
        XCTAssertTrue(controller.model.isAttemptRefused)
        now += 1
        try click(.grant(.shelf), synthetic: true)
        controller.model.onToggle(.shelf)
        XCTAssertEqual(controller.model.allowed, [])
        try click(.next)
        XCTAssertEqual(controller.model.step, .consent)
        try click(.approve)
        XCTAssertTrue(controller.isOpen, "in the first 0.4 s")
        XCTAssertTrue(controller.model.isAttemptRefused)
        now += 0.39
        try click(.approve)
        XCTAssertTrue(controller.isOpen, "still in the first 0.4 s")
        now += 1
        try click(.approve, synthetic: true)
        controller.model.onPress(.approve) // no event at all, as from another program
        XCTAssertTrue(controller.isOpen)
        XCTAssertTrue(connections.connections.isEmpty)
        try click(.decline)
        XCTAssertFalse(controller.isOpen)
        let denied = await client.call("pair_status")
        XCTAssertEqual(denied?["state"], .string("denied"))

        // A second client's card starts from the beginning.
        announced = []
        let other = try await asking()
        XCTAssertFalse(controller.model.isAttemptRefused)
        XCTAssertEqual(controller.model.allowed, [])
        XCTAssertEqual(controller.model.step, .code)
        XCTAssertEqual(announced.count, 1)
        try click(.decline)
        XCTAssertFalse(controller.isOpen, "no waiting to decline")
        let deniedToo = await other.call("pair_status")
        XCTAssertEqual(deniedToo?["state"], .string("denied"))
    }

    /// Silence after the second press would sound like an answer.
    func testEveryRefusedPressIsSaid() async throws {
        _ = try await asking()
        announced = []
        for _ in 0..<2 { try click(.next) }
        now += 1
        try key(36, "\r")
        try key(36, "\r", repeats: true)
        XCTAssertEqual(announced.count, 3, "a held Return says it once: \(announced)")
        XCTAssertEqual(Set(announced).count, 1)
        XCTAssertEqual(controller.model.step, .code)
    }

    func testVoiceOverGoesThroughTheWholeCard() async throws {
        let client = try await asking()
        controller.isVoiceOverRunning = { true }
        func press(_ control: MCPPairingModel.Control, last: NSEvent?) {
            event = last
            if case .grant(let grant) = control { controller.model.onToggle(grant) } else { controller.model.onPress(control) }
            event = nil
        }
        func space(_ flags: NSEvent.ModifierFlags) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: now, windowNumber: 0, context: nil,
                                           characters: " ", charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49))
        }
        press(.next, last: nil)
        XCTAssertEqual(controller.model.step, .code, "in the first 0.4 s")
        now += 1
        press(.next, last: try space([.control, .option]))
        XCTAssertEqual(controller.model.step, .access)
        now += 1
        press(.grant(.shelf), last: nil)
        XCTAssertEqual(controller.model.allowed, [.shelf])
        press(.next, last: nil)
        XCTAssertEqual(controller.model.step, .consent)
        now += 1
        press(.approve, last: try space([.control, .option]))
        XCTAssertFalse(controller.isOpen)
        let shelf = await client.call("test_shelf")
        XCTAssertEqual(shelf?["text"], .string("wynik shelf"))

        // An ordinary Space in one step, then VoiceOver in the next. If macOS still gives that Space as the current event,
        // the shared rule refuses each time. Whether it does is to be seen with the real VoiceOver.
        _ = try await asking()
        now += 1
        let old = try space([])
        press(.next, last: old)
        XCTAssertEqual(controller.model.step, .access)
        now += 5
        XCTExpectFailure("until the trial with the real VoiceOver") {
            press(.next, last: old)
            XCTAssertEqual(controller.model.step, .consent)
        }
    }

    func testTheKeyboardReachesEverythingAndReturnNeverApproves() async throws {
        let client = try await asking()
        now += 1
        func order(_ count: Int) throws -> [MCPPairingModel.Control] {
            try (0..<count).map { _ in
                try key(48, "\t")
                return try XCTUnwrap(controller.model.focus)
            }
        }
        try key(36, "\r")
        XCTAssertTrue(controller.isOpen)
        XCTAssertTrue(controller.model.isAttemptRefused)
        XCTAssertEqual(try order(3), [.decline, .next, .decline])
        try key(48, "\t", .shift)
        XCTAssertEqual(controller.model.focus, .next)
        try key(36, "\r")
        try key(76, "\r")
        XCTAssertEqual(controller.model.step, .code, "Return doesn't say that the codes match either")
        try key(49, " ")
        XCTAssertEqual(controller.model.step, .access)
        XCTAssertEqual(controller.model.focus, .grant(.shelf), "the keyboard goes along")
        XCTAssertEqual(try order(7), [.grant(.skills), .grant(.recording), .decline, .back, .next, .step(.code), .grant(.shelf)])
        now += 1
        try key(36, "\r")
        XCTAssertEqual(controller.model.allowed, [], "Return turns nothing on")
        try key(49, " ")
        try key(49, " ", repeats: true)
        XCTAssertEqual(controller.model.allowed, [.shelf])
        XCTAssertEqual(try order(5).last, .next)
        try key(49, " ", repeats: true)
        XCTAssertEqual(controller.model.step, .access)
        try key(49, " ")
        XCTAssertEqual(controller.model.step, .consent)
        XCTAssertEqual(controller.model.focus, .decline, "never on what approves")
        XCTAssertEqual(try order(5), [.back, .approve, .step(.code), .step(.access), .decline])
        try key(48, "\t")
        try key(48, "\t")
        now += 1
        try key(36, "\r")
        try key(76, "\r")
        try key(49, " ", repeats: true)
        XCTAssertTrue(controller.isOpen, "not even on the button")
        XCTAssertTrue(connections.connections.isEmpty)
        try key(49, " ")
        XCTAssertFalse(controller.isOpen)
        let shelf = await client.call("test_shelf")
        XCTAssertEqual(shelf?["text"], .string("wynik shelf"))

        let other = try await asking()
        try key(53, "\u{1b}")
        XCTAssertFalse(controller.isOpen)
        let denied = await other.call("pair_status")
        XCTAssertEqual(denied?["state"], .string("denied"))
    }

    func testALateApprovalAndACardThatIsGoneAllowNothing() async throws {
        let client = try await asking()
        try goOn(to: .access)
        try click(.grant(.shelf))
        try goOn(to: .consent)
        cardClock = 60 * NSEC_PER_SEC
        announced = []
        try click(.approve)
        XCTAssertTrue(connections.connections.isEmpty)
        // It must not look like a success.
        XCTAssertEqual(controller.model.failure, .expired)
        XCTAssertEqual(announced, ["Kod wygasł. Ten klient nie dostał dostępu. Poproś w nim o połączenie jeszcze raz."])
        try await until { self.connections.card == nil }
        XCTAssertTrue(controller.isOpen, "it stays until the user has seen it")
        let shown = try await texts(controller.panelForTesting)
        XCTAssertTrue(shown.contains("Kod wygasł"), "\(shown)")
        XCTAssertFalse(shown.contains("Połącz"))
        try await picture(controller.panelForTesting, "karta-kod-wygasl")
        now += 1
        try click(.approve)
        XCTAssertTrue(connections.connections.isEmpty)
        try click(.decline)
        XCTAssertFalse(controller.isOpen)
        let refused = await client.call("test_shelf")
        XCTAssertEqual(refused?["code"], .string("pairing_required"))

        // The channel ends (the helper's own thread here can't be killed as its process would be): its card goes too.
        _ = try await asking()
        connections.stop()
        try await until { !self.controller.isOpen }
        XCTAssertNil(controller.model.card)
    }

    /// The card goes away by itself on time. Only whoever has begun to answer is told.
    func testACardThatExpiresOnTheWayToTheAnswerSaysSo() async throws {
        for step in [MCPPairingModel.Step.code, .consent] {
            cardClock = 0
            _ = try await asking()
            try goOn(to: step)
            cardClock = 60 * NSEC_PER_SEC
            try await until { self.connections.card == nil }
            XCTAssertEqual(controller.model.failure, step == .code ? nil : .expired)
            XCTAssertEqual(controller.isOpen, step == .consent)
            XCTAssertTrue(connections.connections.isEmpty)
            if step == .consent { try click(.decline) }
            XCTAssertFalse(controller.isOpen)
        }
    }

    func testMarkerDamageWhileTheCardIsOpenRefusesApproval() async throws {
        let client = try await asking()
        try goOn(to: .access)
        try click(.grant(.skills))
        try goOn(to: .consent)
        storage.markersDamaged = true
        try click(.approve)
        XCTAssertEqual(controller.model.failure, .notSaved)
        XCTAssertTrue(storage.isBlocked)
        let answer = await client.call("test_skills")
        XCTAssertEqual(answer?["code"], .string("pairing_required"))
    }

    func testAConsentThatCannotBeSavedSaysSo() async throws {
        let client = try await asking()
        try goOn(to: .consent)
        storage.refuses = true
        try click(.approve)
        XCTAssertTrue(controller.isOpen)
        XCTAssertEqual(controller.model.failure, .notSaved)
        try await until { self.connections.card == nil }
        XCTAssertTrue(controller.isOpen, "it stays until the user has seen it")
        let shown = try await texts(controller.panelForTesting)
        XCTAssertTrue(shown.contains { $0.contains("Nie udało się zapisać zgody") }, "\(shown)")
        XCTAssertFalse(shown.contains("Połącz"))
        XCTAssertEqual(connections.problem, .notSaved)
        let refused = await client.call("test_shelf")
        XCTAssertEqual(refused?["code"], .string("pairing_required"))
        try key(53, "\u{1b}")
        XCTAssertFalse(controller.isOpen)
        storage.refuses = false
        connections.saveAgain()
        XCTAssertNil(connections.problem)
    }

    // MARK: The panel

    func testItNeverTakesTheKeyboardAndAsksToBeLeftOutOfRecordings() async throws {
        let panel = controller.panelForTesting
        XCTAssertEqual(panel.sharingType, .none, "before there is anything to show")
        for shows in [true, false] {
            let studio = GlideStudioMode(defaults: InMemoryDefaults())
            studio.showConfirmationInCapture = shows
            studio.showCommandBarInCapture = shows
            let client = try await asking()
            XCTAssertEqual(panel.sharingType, .none)
            XCTAssertTrue(panel.styleMask.contains(.nonactivatingPanel))
            XCTAssertFalse(panel.isKeyWindow)
            XCTAssertTrue(panel.canBecomeKey, "after a click")
            XCTAssertNil(controller.model.focus)
            controller.takeKeyboard()
            XCTAssertEqual(controller.model.focus, .decline)
            for step in [MCPPairingModel.Step.access, .consent] {
                try goOn(to: step)
                XCTAssertEqual(controller.model.focus, step == .access ? .grant(.shelf) : .decline)
                XCTAssertEqual(panel.sharingType, .none)
                XCTAssertFalse(panel.isKeyWindow)
            }
            try click(.decline)
            client.close()
        }
    }

    func testItSaysWhatVoiceOverNeedsInBothLanguages() async throws {
        for (language, title, words, headings) in [
            (InterfaceLanguage.polish, "Połączyć „Klient testowy” z Hyperglide?",
             [MCPPairingModel.Step.code: ["Czy „Klient testowy” pokazuje ten sam kod?", "Kod do porównania", "0 4 2 9 1 7", "Nazwę podał sam klient", "Sam kod nie daje dostępu", "Odmów",
                                          "Kod się zgadza", "Kod wygaśnie za 60 s", "Poproszono o ukrycie", "1. Kod", "2. Dostęp", "3. Zgoda"],
              .access: ["Na co pozwalasz „Klient testowy”?", "Teraz: Bez dostępu. Po połączeniu: Bez dostępu", "Półka", "Skille", "Prośby o nagranie", "Odmów", "Wróć", "Dalej",
                        "Wróć do etapu: Kod", "Kod wygaśnie za 60 s", "Poproszono o ukrycie"],
              .consent: ["Połączyć „Klient testowy” z Hyperglide?", "Teraz: Bez dostępu. Po połączeniu: Bez dostępu", "Kod do porównania", "0 4 2 9 1 7", "Odmów", "Wróć", "Połącz",
                         "Bez odpowiedzi przez 60 s", "Kod wygaśnie za 60 s", "Poproszono o ukrycie", "inne rozmowy korzystające z tego samego połączenia"]],
             ["Na co pozwalasz „Klient testowy”?", "Połączyć „Klient testowy” z Hyperglide? Po połączeniu: Bez dostępu"]),
            (.english, "Connect “Klient testowy” to Hyperglide?",
             [.code: ["Does “Klient testowy” show the same code?", "Code to compare", "0 4 2 9 1 7", "The client chose this name itself", "The code alone gives no access", "Deny",
                      "Codes match", "Code expires in 60 s", "Asked macOS to hide", "1. Code", "2. Access", "3. Approval"],
              .access: ["What may “Klient testowy” do?", "Now: No access. After connecting: No access", "Shelf", "Skills", "Recording requests", "Deny", "Back", "Continue",
                        "Back to step: Code", "Code expires in 60 s", "Asked macOS to hide"],
              .consent: ["Connect “Klient testowy” to Hyperglide?", "Now: No access. After connecting: No access", "Code to compare", "0 4 2 9 1 7", "Deny", "Back", "Connect",
                         "within 60 s", "Code expires in 60 s", "Asked macOS to hide", "other conversations using this connection"]],
             ["What may “Klient testowy” do?", "Connect “Klient testowy” to Hyperglide? After connecting: No access"]),
        ] {
            AppLocalization.shared.setSelection(language)
            announced = []
            let client = try await asking()
            XCTAssertEqual(announced, ["\(title) 0 4 2 9 1 7"])
            let shown = try await textsOfEveryStep()
            XCTAssertEqual(announced, ["\(title) 0 4 2 9 1 7"] + [headings[0], headings[1] + ". " + L10n.tr("mcp.card.scope.channel")], "each step once")
            XCTAssertEqual(controller.panelForTesting.accessibilityTitle(), title)
            for (step, words) in words {
                let shown = shown[step] ?? []
                for word in words { XCTAssertTrue(shown.contains { $0.contains(word) }, "\(step): \(word) in \(shown)") }
            }
            try click(.decline)
            client.close()
        }
    }

    func testOnALowScreenOnlyTheChoicesScroll() async throws {
        _ = try await asking()
        let panel = controller.panelForTesting
        for (step, buttons) in [(MCPPairingModel.Step.code, ["Odmów", "Kod się zgadza"]), (.access, ["Odmów", "Wróć", "Dalej"]), (.consent, ["Odmów", "Wróć", "Połącz"])] {
            try goOn(to: step)
            controller.model.maxHeight = .infinity
            try await settle(panel)
            let tall = panel.frame.height
            controller.model.maxHeight = 340
            try await settle(panel)
            XCTAssertLessThan(panel.frame.height, tall)
            XCTAssertLessThanOrEqual(panel.frame.height, 380)
            let shown = try await texts(panel)
            for word in buttons + ["Poproszono o ukrycie"] { XCTAssertTrue(shown.contains(word), "\(step): \(word) in \(shown)") }
            if step == .consent {
                func scroll(_ view: NSView?) -> NSScrollView? { view as? NSScrollView ?? view?.subviews.lazy.compactMap(scroll).first }
                let list = try XCTUnwrap(scroll(panel.contentView))
                let top = list.documentVisibleRect.minY
                for (down, up) in [(UInt16(125), UInt16(126)), (UInt16(121), UInt16(116))] {
                    try key(down)
                    try await settle(panel)
                    XCTAssertGreaterThan(list.documentVisibleRect.minY, top)
                    try key(up)
                    try await settle(panel)
                    XCTAssertEqual(list.documentVisibleRect.minY, top)
                }
            }
            // The keyboard still gets to a choice that is scrolled away.
            if step == .access {
                controller.takeKeyboard()
                try key(48, "\t")
                try key(48, "\t")
                XCTAssertEqual(controller.model.focus, .grant(.recording))
                try await settle(panel)
                func scroll(_ view: NSView?) -> NSScrollView? { view as? NSScrollView ?? view?.subviews.lazy.compactMap(scroll).first }
                let list = try XCTUnwrap(scroll(panel.contentView)), whole = try XCTUnwrap(list.documentView).frame.height
                XCTAssertGreaterThan(whole, list.documentVisibleRect.height)
                XCTAssertGreaterThan(list.documentVisibleRect.maxY, whole - 13, "the whole last choice is on screen")
            }
            try await picture(panel, "karta-niski-ekran-\(step.rawValue + 1)")
        }
    }

    // MARK: Three steps, one deadline

    func testNoStepOrWayBackStartsTheTimeAgain() async throws {
        let client = try await asking()
        XCTAssertEqual(controller.model.secondsLeft, 60)
        let deadline = controller.model.card?.deadline
        cardClock = 20 * NSEC_PER_SEC
        XCTAssertEqual(controller.model.secondsLeft, 40)
        try goOn(to: .access)
        try click(.grant(.shelf))
        try goOn(to: .consent)
        XCTAssertEqual(controller.model.secondsLeft, 40)
        cardClock = 45 * NSEC_PER_SEC + 1
        try click(.back)
        XCTAssertEqual(controller.model.step, .access, "back needs no waiting")
        XCTAssertEqual(controller.model.allowed, [.shelf], "the choice stays")
        try click(.step(.code))
        XCTAssertEqual(controller.model.step, .code)
        XCTAssertEqual(controller.model.secondsLeft, 15)
        let again = await client.call("pair_status")
        XCTAssertEqual(again?["code"], .string("042917"))
        XCTAssertEqual(controller.model.card?.deadline, deadline)
        try goOn(to: .consent)
        XCTAssertEqual(controller.model.secondsLeft, 15)
        try click(.step(.code))
        now += 1
        cardClock = 60 * NSEC_PER_SEC
        XCTAssertEqual(controller.model.secondsLeft, 0)
        try click(.next)
        XCTAssertEqual(controller.model.failure, .expired, "nothing goes on after the deadline")
        XCTAssertEqual(controller.model.step, .code)
        XCTAssertTrue(connections.connections.isEmpty)
        // Too late isn't a "no": the client may ask again, with a new deadline and nothing turned on.
        let fresh = await client.call("pair_status")
        XCTAssertEqual(fresh?["state"], .string("waiting"))
        try await until { self.controller.isOpen && self.controller.model.failure == nil }
        XCTAssertEqual(controller.model.secondsLeft, 60)
        XCTAssertEqual(controller.model.step, .code)
        XCTAssertEqual(controller.model.allowed, [])
    }

    func testOnlyTheLastStepApprovesAndOnlyTheSecondChooses() async throws {
        _ = try await asking()
        now += 1
        try click(.approve)
        try click(.grant(.shelf))
        try click(.back)
        try click(.step(.consent))
        XCTAssertEqual(controller.model.step, .code)
        XCTAssertEqual(controller.model.allowed, [])
        try goOn(to: .access)
        try click(.approve)
        try click(.step(.consent))
        XCTAssertEqual(controller.model.step, .access)
        try click(.grant(.shelf))
        try goOn(to: .consent)
        try click(.grant(.skills))
        try click(.grant(.shelf))
        try click(.next)
        XCTAssertEqual(controller.model.allowed, [.shelf])
        XCTAssertTrue(controller.isOpen)
        XCTAssertTrue(connections.connections.isEmpty)
        // The question that comes up again waits its 0.4 s again.
        try click(.back)
        now += 1
        try click(.next)
        now += 0.1
        try click(.approve)
        XCTAssertTrue(controller.isOpen)
        now += 1
        try click(.approve)
        XCTAssertFalse(controller.isOpen)
        XCTAssertEqual(connections.connections.first?.grants, [.shelf])
    }

    func testEscapeAndDenyWorkAtOnceInEveryStep() async throws {
        for step in MCPPairingModel.Step.allCases {
            for escapes in [true, false] {
                let client = try await asking()
                try goOn(to: step)
                // Right as the step came up.
                if step != .code {
                    try click(.back)
                    now += 1
                    try click(.next)
                }
                XCTAssertEqual(controller.model.step, step)
                if escapes { try key(53, "\u{1b}") } else { try click(.decline) }
                XCTAssertFalse(controller.isOpen)
                let denied = await client.call("pair_status")
                XCTAssertEqual(denied?["state"], .string("denied"))
                XCTAssertTrue(connections.connections.isEmpty)
                client.close()
            }
        }
    }

    func testEveryStepHasItsOwnHeight() async throws {
        _ = try await asking()
        let panel = controller.panelForTesting
        var heights: [MCPPairingModel.Step: CGFloat] = [:]
        for step in MCPPairingModel.Step.allCases {
            try goOn(to: step)
            try await settle(panel)
            heights[step] = panel.frame.height
        }
        for step in [MCPPairingModel.Step.access, .code] {
            try click(.back)
            try await settle(panel)
            XCTAssertEqual(panel.frame.height, heights[step], "\(step)")
        }
        try goOn(to: .consent)
        try await settle(panel)
        XCTAssertEqual(panel.frame.height, heights[.consent])
        XCTAssertLessThan(try XCTUnwrap(heights[.consent]), try XCTUnwrap(heights[.access]), "nothing left of the step before")
    }

    func testTheSummaryFollowsTheChoices() async throws {
        _ = try await asking()
        try goOn(to: .access)
        try click(.grant(.skills))
        try click(.grant(.shelf))
        let chosen = try await texts(controller.panelForTesting)
        XCTAssertTrue(chosen.contains("Teraz: Bez dostępu. Po połączeniu: Półka, Skille"), "\(chosen)")
        try click(.grant(.skills))
        try goOn(to: .consent)
        let asked = try await texts(controller.panelForTesting)
        XCTAssertTrue(asked.contains("Teraz: Bez dostępu. Po połączeniu: Półka"), "\(asked)")
        XCTAssertTrue(asked.contains { $0.contains("dostawcy jego modelu") }, "\(asked)")
    }

    // MARK: Pictures

    private var folder: URL {
        URL(fileURLWithPath: ProcessInfo.processInfo.environment["HG_RENDERS"] ?? root.path, isDirectory: true)
    }

    private func forEveryLook(_ body: (String) async throws -> Void) async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for (language, code) in [(InterfaceLanguage.polish, "pl"), (.english, "en")] {
            AppLocalization.shared.setSelection(language)
            for (name, appearance) in [("ciemny", NSAppearance.Name.darkAqua), ("jasny", .aqua)] {
                NSApplication.shared.appearance = NSAppearance(named: appearance)
                defer { NSApplication.shared.appearance = nil }
                try await body("\(code)-\(name)")
            }
        }
    }

    private func picture(_ window: NSWindow, _ name: String) async throws {
        try await settle(window)
        let url = folder.appendingPathComponent("mcp-\(name).png")
        XCTAssertTrue(window.uiDebugSnapshot(to: url).hasPrefix("window "))
        XCTAssertGreaterThan(try Data(contentsOf: url).count, 5_000, name)
    }

    func testSkillGrantOnlyDescribesReadingAndProposalsInBothLanguagesAndLooks() async throws {
        end()
        try begin(offering: [.shelf, .skills])
        try await forEveryLook { name in
            let client = try await asking()
            let panel = controller.panelForTesting
            try goOn(to: .access)
            let shown = try await texts(panel).joined(separator: " ")
            XCTAssertTrue(shown.contains(name.hasPrefix("pl") ? "Czyta listę i instrukcje" : "Reads the list and instructions"))
            XCTAssertTrue(shown.contains(name.hasPrefix("pl") ? "Półka" : "Shelf"))
            XCTAssertTrue(shown.contains(name.hasPrefix("pl") ? "Może zaproponować dodanie, zmianę lub usunięcie skilla."
                                         : "Can propose adding, changing or removing a skill."))
            XCTAssertTrue(shown.contains(name.hasPrefix("pl") ? "Każdą propozycję zatwierdzasz osobno."
                                         : "You approve each proposal separately."))
            XCTAssertFalse(shown.contains(name.hasPrefix("pl") ? "poprosić o start" : "ask to start"))
            try await picture(panel, "skille-\(name)")
            try click(.decline)
            client.close()
        }
    }

    /// For looking at, in `HG_RENDERS`.
    func testPicturesOfTheCard() async throws {
        let panel = controller.panelForTesting
        try await forEveryLook { name in
            let light = name.hasSuffix("jasny")
            panel.backgroundColor = light ? .white : NSColor(white: 0.12, alpha: 1)
            storage.refuses = false
            let client = try await asking()
            try await picture(panel, "karta-1-kod-\(name)")
            try goOn(to: .access)
            try await picture(panel, "karta-2-dostep-\(name)")
            try click(.grant(.shelf))
            try key(36, "\r")
            for _ in 0..<3 { try key(48, "\t") }
            try await picture(panel, "karta-2-dostep-wybor-\(name)")
            try goOn(to: .consent)
            try await picture(panel, "karta-3-zgoda-\(name)")
            try key(48, "\t")
            try key(48, "\t")
            try key(36, "\r")
            try await picture(panel, "karta-3-zgoda-return-\(name)")
            storage.refuses = true
            try click(.approve)
            try await picture(panel, "karta-blad-\(name)")
            try click(.decline)
            client.close()
        }
        storage.refuses = false
        AppLocalization.shared.setSelection(.polish)
        for preset in [AppearanceStyle.Preset.aurora, .notebook] {
            var look = AppearanceStyle()
            look.apply(preset)
            AppearanceStore.shared.set(look)
            let client = try await asking()
            try goOn(to: .access)
            try click(.grant(.skills))
            try await picture(panel, "karta-wyglad-\(preset.rawValue)")
            try click(.decline)
            client.close()
        }
    }

    // MARK: The folder for images

    private func press(_ type: NSEvent.EventType = .leftMouseUp, code: UInt16 = 0) throws -> DeliberateDecisionInput {
        if type == .leftMouseUp { return DeliberateDecisionInput(kind: .click, timestamp: now) }
        return DeliberateDecisionInput(kind: code == 49 ? .space : .key, timestamp: now)
    }

    func testAFolderIsSharedOnlyByADeliberatePressAndGoesWithTheShelf() async throws {
        let folder = root.appending(path: "obrazy", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let client = try await asking()
        try goOn(to: .access)
        try click(.grant(.shelf))
        try goOn(to: .consent)
        try click(.approve)
        try await until { self.connections.connections.count == 1 }
        let id = try XCTUnwrap(connections.connections.first?.id)
        func shared() -> MCPFolder? { access.connections.first?.folder }

        connections.propose(folder, for: id, now: now)
        XCTAssertEqual(connections.folderQuestion?.folder.path.hasSuffix("/obrazy"), true)
        XCTAssertNil(shared(), "only a question")
        connections.shareProposedFolder(input: try press(), now: now + 0.1, voiceOver: false)
        XCTAssertNil(shared(), "too early")
        now += 1
        connections.shareProposedFolder(input: try press(.keyDown, code: 36), now: now, voiceOver: false)
        connections.shareProposedFolder(input: DeliberateDecisionInput(kind: .click, timestamp: now, isSynthetic: true), now: now, voiceOver: false)
        connections.shareProposedFolder(input: nil, now: now, voiceOver: false)
        XCTAssertNil(shared(), "Return, Hyperglide's own click and no press at all")
        connections.declineProposedFolder()
        connections.shareProposedFolder(input: try press(), now: now, voiceOver: false)
        XCTAssertNil(shared(), "declined")

        connections.propose(folder, for: id, now: now)
        now += 1
        connections.shareProposedFolder(input: try press(), now: now, voiceOver: false)
        XCTAssertEqual(shared()?.path.hasSuffix("/obrazy"), true)
        XCTAssertNil(connections.folderQuestion)

        // Asking about another one changes nothing yet; replaced in the meantime, it isn't shared.
        let other = root.appending(path: "inny", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        connections.propose(other, for: id, now: now)
        XCTAssertEqual(shared()?.path.hasSuffix("/obrazy"), true)
        try FileManager.default.removeItem(at: other)
        try FileManager.default.createDirectory(at: root.appending(path: "zajmij numer"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        now += 1
        connections.shareProposedFolder(input: try press(), now: now, voiceOver: false)
        XCTAssertEqual(connections.folderProblem?.reason, .changed)
        XCTAssertEqual(shared()?.path.hasSuffix("/obrazy"), true)
        connections.propose(URL(filePath: "/"), for: id, now: now)
        XCTAssertEqual(connections.folderProblem?.reason, .tooBroad)
        connections.propose(root.appending(path: "brak"), for: id, now: now)
        XCTAssertEqual(connections.folderProblem?.reason, .unreadable)

        connections.stopSharingFolder(with: id)
        XCTAssertNil(shared())
        XCTAssertNil(connections.folderProblem)
        XCTAssertEqual(access.connections.first?.grants, [.shelf])
        connections.propose(folder, for: id, now: now)
        connections.set(.shelf, false, for: id, input: nil, now: now, voiceOver: false)
        XCTAssertNil(connections.folderQuestion, "gone with the Shelf")
        now += 1
        connections.shareProposedFolder(input: try press(), now: now, voiceOver: false)
        XCTAssertNil(shared())
        client.close()
    }

    func testTheFolderInBothLanguagesAndPictures() async throws {
        let folder = root.appending(path: "Obrazy od agenta", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        _ = try await asking()
        try goOn(to: .access)
        try click(.grant(.shelf))
        try goOn(to: .consent)
        try click(.approve)
        try await until { self.connections.connections.count == 1 }
        let id = try XCTUnwrap(connections.connections.first?.id)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 620), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = SettingsTheme.nsCanvas
        window.contentView = NSHostingView(rootView: MCPConnectionsView(connections: connections, pickFolder: { nil })
            .background(SettingsTheme.canvas).tint(Color.uiAccent).followsLook())
        window.setContentSize(NSSize(width: 640, height: 620))
        defer { window.close() }
        try await forEveryLook { name in
            let polish = name.hasPrefix("pl")
            func expect(_ words: [String], _ picture: String) async throws {
                let shown = try await texts(window)
                for word in words { XCTAssertTrue(shown.contains { $0.contains(word) }, "\(word) in \(shown)") }
                try await self.picture(window, "folder-\(picture)-\(name)")
            }
            connections.stopSharingFolder(with: id)
            try await expect(polish ? ["Folder na obrazy", "Bez folderu agent nie doda obrazów", "Wybierz folder…"]
                             : ["Folder for images", "Without a folder", "Choose folder…"], "brak")
            connections.propose(folder, for: id, now: now)
            try await expect(polish ? ["Udostępnić ten folder połączeniu „Klient testowy”?", "Obrazy od agenta", "dostawcy swojego modelu", "Udostępnij folder", "Anuluj"]
                             : ["Share this folder with “Klient testowy”?", "Obrazy od agenta", "its model's provider", "Share folder", "Cancel"], "pytanie")
            now += 1
            connections.shareProposedFolder(input: try press(), now: now, voiceOver: false)
            try await expect(polish ? ["Agent zna tę ścieżkę", "Obrazy od agenta", "Zmień folder…", "Cofnij dostęp"]
                             : ["The agent knows this path", "Obrazy od agenta", "Change folder…", "Stop sharing"], "udostepniony")
            connections.propose(URL(filePath: "/"), for: id, now: now)
            try await expect([polish ? "obejmuje za dużo" : "covers too much"], "odmowa")
        }
    }

    func testTheListInBothLanguagesAndPictures() async throws {
        let once = try await asking()
        try goOn(to: .access)
        try click(.grant(.shelf))
        try goOn(to: .consent)
        try click(.approve)
        _ = await once.call("test_shelf")
        XCTAssertNotNil(access.addPermanent(name: "T3 Code"))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 500), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = SettingsTheme.nsCanvas
        window.contentView = NSHostingView(rootView: MCPConnectionsView(connections: connections).background(SettingsTheme.canvas).tint(Color.uiAccent).followsLook())
        window.setContentSize(NSSize(width: 640, height: 500))
        defer { window.close() }
        try await until { self.connections.connections.count == 2 }
        try await forEveryLook { name in
            let shown = try await texts(window)
            let words = name.hasPrefix("pl") ? ["T3 Code", "Klient testowy", "Półka", "Odłącz", "Ostatnio użyty", "Bez dostępu", "dopóki klient nie zamknie"]
                : ["T3 Code", "Klient testowy", "Shelf", "Disconnect", "Last used", "No access", "until the client closes"]
            for word in words { XCTAssertTrue(shown.contains { $0.contains(word) }, "\(word) in \(shown)") }
            try await picture(window, "lista-\(name)")
        }
        // The empty list, and the one after a save that failed.
        storage.refuses = true
        connections.disconnect(try XCTUnwrap(connections.connections.first { $0.isApproved }?.id))
        AppLocalization.shared.setSelection(.polish)
        let failed = try await texts(window)
        XCTAssertTrue(failed.contains { $0.contains("Agenci nie mają dostępu") } && failed.contains("Spróbuj ponownie"), "\(failed)")
        try await picture(window, "lista-blad-pl")
        storage.refuses = false
        connections.saveAgain()
        for connection in connections.connections { connections.disconnect(connection.id) }
        let empty = try await texts(window)
        XCTAssertTrue(empty.contains { $0.contains("Żaden agent nie jest połączony") }, "\(empty)")
        XCTAssertFalse(empty.contains { $0.contains("Agenci nie mają dostępu") })
        try await picture(window, "lista-pusta-pl")
    }
}
