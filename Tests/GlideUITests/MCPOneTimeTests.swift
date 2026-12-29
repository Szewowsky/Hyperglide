import AppKit
import SwiftUI
import XCTest
@testable import Glide
@testable import GlideCore

/// A one-time connection on the ordinary registry, with a clock moved by hand. The client
/// is the helper as its own process, on a socket in the test's folder. No real client, Keychain or clipboard, nothing on screen.
@MainActor
final class MCPOneTimeTests: XCTestCase {
    /// Keep even transient requests for a secret observable.
    private final class Watched: MCPAccessStorage, @unchecked Sendable {
        let storage = MemoryStorage()
        private let lock = NSLock()
        private var asked: [MCPAccessItem] = []
        var secrets: [MCPAccessItem] { lock.withLock { asked.filter { if case .secret = $0 { true } else { false } } } }
        private func note(_ item: MCPAccessItem) { lock.withLock { asked.append(item) } }

        var isBlocked: Bool { storage.isBlocked }
        var markersDamaged: Bool { storage.markersDamaged }
        func setBlocked(_ blocked: Bool) { storage.setBlocked(blocked) }
        func read(_ item: MCPAccessItem) -> MCPStored { note(item); return storage.read(item) }
        func write(_ data: Data, to item: MCPAccessItem) -> Bool { note(item); return storage.write(data, to: item) }
        func delete(_ item: MCPAccessItem) -> Bool { note(item); return storage.delete(item) }
    }

    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var now: UInt64 = 0
        private var codes = 0
        var seconds: Double {
            get { lock.withLock { Double(now) / 1e9 } }
            set { lock.withLock { now = UInt64(newValue * 1e9) } }
        }
        var nanoseconds: UInt64 { lock.withLock { now } }
        func code() -> String { lock.withLock { codes += 1; return String(format: "%06d", 42_916 + codes) } }
    }

    private var root: URL!
    private var storage: Watched!
    private var clock: Clock!
    private var connections: MCPConnections!
    private var controller: MCPPairingWindowController!
    private var clients: [PipeClient] = []
    private var uptime: TimeInterval = 1000
    private var event: NSEvent?
    private var directory: URL { root.appending(path: "m", directoryHint: .isDirectory) }

    override func setUp() async throws {
        usePolishInterface()
        root = FileManager.default.temporaryDirectory.appending(path: "mcpo-\(UUID().uuidString.prefix(6))", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        storage = Watched()
        clock = Clock()
        launch()
    }

    private func launch() {
        let access = MCPAccess(storage: storage, supportedProjects: [.all])
        let shelf = NoteArchive(root: root.appending(path: "polka"))
        let skills = SkillLibraryStore(root: root.appending(path: "skille"), keychain: FakeSkillIntegrityKeychain())
        connections = MCPConnections(access: access) { [directory, clock] onCard in
            MCPServer(directory: directory, access: access, trust: .controlled(requirement: nil), version: MCPBridge.version,
                      tools: MCPShelfTools.make(store: shelf) + MCPSkillTools.make(store: skills), clock: { clock!.nanoseconds },
                      makeCode: { clock!.code() }, cardLifetime: MCPPairing.cardLifetime, onCard: onCard)
        }
        XCTAssertTrue(connections.start())
        controller = MCPPairingWindowController(connections: connections, offscreen: true)
        controller.uptime = { [weak self] in self?.uptime ?? 0 }
        controller.cardNow = { [clock] in clock!.nanoseconds }
        controller.currentInputEvent = { [weak self] in self?.event }
        controller.isVoiceOverRunning = { false }
        controller.announce = { _ in }
        controller.reduceMotion = { true }
    }

    override func tearDown() async throws {
        AccessibleTexts.enable(false)
        clients.forEach { $0.close() }
        clients = []
        connections.stop()
        controller.panelForTesting.close()
        XCTAssertEqual(storage.secrets, [], "no secret is written, read or deleted")
        try FileManager.default.removeItem(at: root)
    }

    private func client(connection: String? = "wspolne-id") async -> PipeClient {
        let client = await Task.detached { [directory] in PipeClient(directory, name: "T3 Code", connection: connection, asProcess: true) }.value
        clients.append(client)
        return client
    }

    private func until(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        for _ in 0..<500 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition(), file: file, line: line)
    }

    /// Asks for a code and waits until the card shows the same one.
    @discardableResult
    private func ask(_ client: PipeClient, file: StaticString = #filePath, line: UInt = #line) async throws -> MCPPairingCard {
        let status = await client.call("pair_status")
        XCTAssertEqual(status?["state"], .string("waiting"), file: file, line: line)
        XCTAssertEqual(status?["expires_in_seconds"], .int(60), file: file, line: line)
        try await until({ self.controller.isOpen && self.controller.model.card.map { MCPJSON.string($0.code) } == status?["code"] }, file: file, line: line)
        XCTAssertEqual(controller.model.step, .code, file: file, line: line)
        XCTAssertEqual(controller.model.allowed, [], "every consent is off on every card", file: file, line: line)
        return try XCTUnwrap(controller.model.card, file: file, line: line)
    }

    private func click(_ control: MCPPairingModel.Control) throws {
        uptime += 1
        event = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseUp, location: .zero, modifierFlags: [], timestamp: uptime, windowNumber: 0, context: nil,
                                                 eventNumber: 0, clickCount: 1, pressure: 0))
        if case .grant(let grant) = control { controller.model.onToggle(grant) } else { controller.model.onPress(control) }
        event = nil
    }

    private func key(_ code: UInt16, _ characters: String) throws {
        uptime += 1
        let pressed = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: uptime, windowNumber: 0, context: nil,
                                                     characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
        event = pressed
        controller.panelForTesting.sendEvent(pressed)
        event = nil
    }

    private func goOn(to step: MCPPairingModel.Step) throws {
        for _ in controller.model.step.rawValue..<step.rawValue { try click(.next) }
        XCTAssertEqual(controller.model.step, step)
    }

    private func approve(_ grants: [MCPGrant]) throws {
        try goOn(to: .access)
        for grant in grants { try click(.grant(grant)) }
        try goOn(to: .consent)
        try click(.approve)
        XCTAssertFalse(controller.isOpen)
    }

    private func expectNothingShared(with client: PipeClient, _ code: String = "pairing_required", file: StaticString = #filePath, line: UInt = #line) async {
        for tool in ["shelf_list", "skills_list"] {
            let reply = await client.call(tool)
            XCTAssertEqual(reply?["code"], .string(code), tool, file: file, line: line)
        }
    }

    /// Files and what is in them. The socket's folder holds only what a listening app needs.
    private func files() throws -> [String: Data] {
        let all = try XCTUnwrap(FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey]))
        return try all.compactMap { $0 as? URL }.filter { try $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true }
            .reduce(into: [:]) { $0[String($1.path.dropFirst(root.path.count))] = try Data(contentsOf: $1) }
    }

    func testNoArgumentsNoInheritedRightsAndOnlyPairStatusAsksForApproval() async throws {
        let before = try files()
        let old = await client(connection: nil)
        XCTAssertNil(connections.card)
        XCTAssertNotNil(old.listTools())
        let tools = MCPBridge.tools.compactMap { $0["name"]?.string }.filter { $0 != MCPBridge.pairStatus }
        XCTAssertGreaterThanOrEqual(tools.count, 9)
        func blocked() async {
            for tool in tools {
                let result = await old.call(tool)
                XCTAssertEqual(result?["code"], .string("pairing_required"), tool)
            }
        }
        await blocked()
        XCTAssertNil(connections.card)
        let card = try await ask(old)
        XCTAssertNil(card.connectionID)
        XCTAssertFalse(card.isPermanent)
        await blocked()
        try approve([.skills])
        let first = await old.call("pair_status")
        let session = try XCTUnwrap(first?["session"]?.string)
        let skills = await old.call("skills_list"), shelf = await old.call("shelf_list")
        XCTAssertNotNil(skills)
        XCTAssertNil(skills?["code"])
        XCTAssertEqual(shelf?["code"], .string("permission_required"))
        let start = await old.call("skills_run", #"{"session":"\#(session)","request_key":"start-1","name":"example"}"#)
        XCTAssertEqual(start?["code"], .string("start_unsupported"), "this server has no starter")
        let second = await client(connection: nil)
        await expectNothingShared(with: second)
        try await ask(second)
        try approve([.shelf])
        XCTAssertEqual(connections.connections.count, 2)
        second.close()
        try await until { self.connections.connections.map(\.grants) == [[.skills]] }
        let restored = MCPAccess(storage: storage.storage)
        XCTAssertNil(restored.problem)
        XCTAssertTrue(restored.connections.isEmpty)
        connections.disconnect(try XCTUnwrap(connections.connections.first?.id))
        await blocked()
        XCTAssertTrue(connections.connections.isEmpty)
        XCTAssertEqual(try files(), before)
    }

    func testBuild41HelperNeedsANewCodeAfterRestartEvenWhenItStaysOpen() async throws {
        let old = await client(connection: nil)
        try await ask(old)
        try approve([.shelf, .skills])
        connections.stop()
        controller.panelForTesting.close()
        launch()
        XCTAssertTrue(connections.connections.isEmpty)
        XCTAssertNil(connections.problem)
        var status = await old.call("pair_status")
        for _ in 0..<50 where status?["state"] == nil {
            try await Task.sleep(for: .milliseconds(20))
            status = await old.call("pair_status")
        }
        XCTAssertEqual(status?["state"], .string("waiting"))
        await expectNothingShared(with: old)
        let next = try await ask(old)
        XCTAssertEqual(next.lastGrants, [])
        try approve([])
        await expectNothingShared(with: old, "permission_required")
        let paired = await old.call("pair_status")
        XCTAssertEqual(paired?["access"], .object(["shelf": .bool(false), "skills": .bool(false)]))
    }

    // MARK: Sixty seconds for the whole card

    func testTheWholeCardEndsAfterSixtySecondsInEveryStep() async throws {
        let client = await client()
        var codes: Set<String> = []
        for step in MCPPairingModel.Step.allCases {
            clock.seconds = 0
            let card = try await ask(client)
            XCTAssertTrue(codes.insert(card.code).inserted, "a new code each time")
            if step != .code {
                try goOn(to: .access)
                clock.seconds = 30
                try click(.grant(.shelf))
                try click(.grant(.skills))
                try goOn(to: step)
            }
            clock.seconds = 59
            // Neither the steps nor asking again give more time.
            let late = await client.call("pair_status")
            XCTAssertEqual(late?["code"], .string(card.code))
            XCTAssertEqual(late?["expires_in_seconds"], .int(1))
            XCTAssertEqual(controller.model.secondsLeft, 1)
            XCTAssertNotNil(connections.card)

            clock.seconds = 60
            try click(step == .consent ? .approve : .next)
            XCTAssertEqual(connections.answer(card.id, approve: true, grants: [.shelf, .skills]), .tooLate)
            XCTAssertEqual(controller.model.failure, .expired)
            try await until { self.connections.card == nil }
            XCTAssertTrue(connections.connections.isEmpty)
            await expectNothingShared(with: client)
            try click(.decline)
            XCTAssertFalse(controller.isOpen)
        }
        // Too late isn't a "no", and the last second still counts.
        clock.seconds = 0
        try await ask(client)
        clock.seconds = 59
        try approve([.shelf])
        let paired = await client.call("pair_status")
        XCTAssertEqual(paired?["state"], .string("paired"))
        clock.seconds = 3600
        let later = await client.call("shelf_list")
        XCTAssertNil(later?["code"], "the time was for the card, not for the approval")
    }

    // MARK: Nothing passes to another process

    func testRefusalDisconnectionAndANewProcessLeaveNoAccessForTheSameNameAndID() async throws {
        let refused = await client()
        try await ask(refused)
        try click(.decline)
        for _ in 0..<2 {
            let state = await refused.call("pair_status")
            XCTAssertEqual(state?["state"], .string("denied"), "for as long as this helper runs")
        }
        await expectNothingShared(with: refused)
        XCTAssertNil(connections.card)

        // Beside it, with the same name and ID.
        let second = await client()
        try await ask(second)
        try approve([.shelf, .skills])
        for tool in ["shelf_list", "skills_list"] {
            let reply = await second.call(tool)
            XCTAssertNotNil(reply)
            XCTAssertNil(reply?["code"], tool)
        }
        await expectNothingShared(with: refused)
        let third = await client()
        await expectNothingShared(with: third)

        connections.disconnect(try XCTUnwrap(connections.connections.first { $0.isApproved }?.id))
        let gone = await second.call("pair_status")
        XCTAssertEqual(gone?["state"], .string("disconnected"))
        await expectNothingShared(with: second)
        XCTAssertNil(connections.card, "a disconnected helper brings up no card")

        // The client closes its helper and starts another one, as it may in the middle of a conversation.
        try await ask(third)
        try approve([.shelf, .skills])
        let session = await third.call("pair_status")
        third.close()
        try await until { !self.connections.connections.contains(where: \.isApproved) }
        let fourth = await client()
        await expectNothingShared(with: fourth)
        let card = try await ask(fourth)
        XCTAssertEqual(card.lastGrants, [.shelf, .skills], "only a reminder, in memory")
        XCTAssertFalse(card.isPermanent)
        await expectNothingShared(with: fourth)
        try approve([])
        await expectNothingShared(with: fourth, "permission_required")
        let status = await fourth.call("pair_status")
        XCTAssertEqual(status?["access"], .object(["shelf": .bool(false), "skills": .bool(false)]))
        XCTAssertNotEqual(status?["session"], session?["session"])
    }

    // MARK: The card

    func testTheKeyboardAloneGoesThroughTheCardAndSpaceApproves() async throws {
        let client = await client()
        try await ask(client)
        func tab(to control: MCPPairingModel.Control, _ count: Int, line: UInt = #line) throws {
            for _ in 0..<count { try key(48, "\t") }
            XCTAssertEqual(controller.model.focus, control, line: line)
        }
        try tab(to: .next, 2)
        try key(49, " ")
        XCTAssertEqual(controller.model.focus, .grant(.shelf))
        try tab(to: .grant(.skills), 1)
        try key(49, " ")
        XCTAssertEqual(controller.model.allowed, [.skills])
        try tab(to: .next, 3)
        try key(49, " ")
        XCTAssertEqual(controller.model.focus, .decline)
        try tab(to: .approve, 2)
        try key(36, "\r")
        XCTAssertTrue(controller.isOpen, "Return never approves")
        XCTAssertTrue(connections.connections.isEmpty)
        try key(49, " ")
        XCTAssertFalse(controller.isOpen)
        XCTAssertEqual(connections.connections.first?.grants, [.skills])

        let other = await self.client()
        try await ask(other)
        try key(53, "\u{1b}")
        XCTAssertFalse(controller.isOpen)
        let denied = await other.call("pair_status")
        XCTAssertEqual(denied?["state"], .string("denied"))
    }

    /// Names of what can be pressed or switched, as VoiceOver reads them.
    private func controls(_ window: NSWindow) -> [String] {
        var names: [String] = [], seen = Set<ObjectIdentifier>()
        func visit(_ object: NSObject) {
            guard seen.insert(ObjectIdentifier(object)).inserted else { return }
            func read(_ name: String) -> Any? { object.responds(to: NSSelectorFromString(name)) ? object.value(forKey: name) : nil }
            let role = (read("accessibilityRole") as? NSAccessibility.Role)?.rawValue ?? read("accessibilityRole") as? String
            if let role, ["AXButton", "AXCheckBox", "AXSwitch"].contains(role) {
                names.append(["accessibilityLabel", "accessibilityTitle"].compactMap { read($0) as? String }.first { !$0.isEmpty } ?? "")
            }
            (read("accessibilityChildren") as? [Any])?.compactMap { $0 as? NSObject }.forEach(visit)
        }
        if let content = window.contentView { visit(content) }
        return names
    }

    private func settle(_ window: NSWindow) async throws {
        for _ in 0..<4 {
            window.contentView?.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(25))
        }
    }

    /// Pictures go to `HG_RENDERS`.
    func testBeforeApprovingTheCardSaysWhenANewCodeIsNeededAndPromisesNothingLasting() async throws {
        let folder = URL(fileURLWithPath: ProcessInfo.processInfo.environment["HG_RENDERS"] ?? root.path, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let panel = controller.panelForTesting
        panel.backgroundColor = NSColor(white: 0.12, alpha: 1)
        AccessibleTexts.enable(true)
        for (language, tag, warning, names) in [
            (InterfaceLanguage.polish, "pl", ["dopóki klient nie zamknie pomocnika Hyperglide", "nawet w trakcie tej samej rozmowy", "potrzebny będzie nowy kod", "inne rozmowy korzystające z tego samego połączenia"],
             [MCPPairingModel.Step.code: ["Odmów", "Kod się zgadza"], .access: ["Wróć do etapu: Kod", "Półka", "Skille", "Odmów", "Wróć", "Dalej"],
              .consent: ["Wróć do etapu: Kod", "Wróć do etapu: Dostęp", "Odmów", "Wróć", "Połącz"]]),
            (.english, "en", ["until the client closes the Hyperglide helper", "even during the same conversation", "a new code is needed", "other conversations using this connection"],
             [.code: ["Deny", "Codes match"], .access: ["Back to step: Code", "Shelf", "Skills", "Deny", "Back", "Continue"],
              .consent: ["Back to step: Code", "Back to step: Access", "Deny", "Back", "Connect"]]),
        ] {
            AppLocalization.shared.setSelection(language)
            let client = await client()
            try await ask(client)
            for step in MCPPairingModel.Step.allCases {
                try goOn(to: step)
                // The room on the smallest Mac screen (1024 × 640) under the menu bar and above the Dock.
                controller.model.maxHeight = 640 - 25 - 80 - 2 * UpdatePlacement.edge
                _ = AccessibleTexts.all(in: panel)
                try await settle(panel)
                let shown = AccessibleTexts.all(in: panel)
                XCTAssertEqual(controls(panel).sorted(), names[step]?.sorted(), "\(tag) \(step)")
                for key in ["mcp.card.scope.permanent", "mcp.card.code_note"] { XCTAssertFalse(shown.contains(L10n.tr(key)), "\(tag) \(step) \(key)") }
                for word in ["zapamięt", "na stałe", "remember", "permanent"] {
                    XCTAssertFalse(shown.contains { $0.lowercased().contains(word) }, "\(tag) \(step): \(word) in \(shown)")
                }
                if step == .consent {
                    for word in warning { XCTAssertTrue(shown.contains { $0.contains(word) }, "\(tag): \(word) in \(shown)") }
                    func scroll(_ view: NSView?) -> NSScrollView? { view as? NSScrollView ?? view?.subviews.lazy.compactMap(scroll).first }
                    XCTAssertNil(scroll(panel.contentView), "the whole question is on screen beside its button")
                }
                let picture = folder.appendingPathComponent("mcp-jednorazowe-\(step.rawValue + 1)-\(tag).png")
                XCTAssertTrue(panel.uiDebugSnapshot(to: picture).hasPrefix("window "))
                XCTAssertGreaterThan(try Data(contentsOf: picture).count, 5_000)
            }
            XCTAssertTrue(connections.connections.isEmpty, "all of it before the approval")
            try click(.decline)
        }
    }
}
