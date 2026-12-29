import AppKit
import GlideTestSupport
import SwiftUI
import XCTest
@testable import Glide
@testable import GlideCore

/// The 41 entry starts a helper with no arguments. Only the user edits T3. The test drives both launches through pipes.
@MainActor
final class MCPMigrationTests: XCTestCase {
    private var disk: FakeSettingsDisk!
    private let keys = AgentKeychain()
    private var board: FakeBoard!
    private let skillKeys = FakeSkillIntegrityKeychain()
    private let helper = URL(fileURLWithPath: "/Test folder/Hyperglide.app/Contents/Helpers/hyperglide-mcp")
    private var directory: URL!
    private var agents: MCPAgents!
    private var settings: AppSettings!
    private var clients: [PipeClient] = []
    private var connections: MCPConnections { agents.connections }
    private var t3: T3Connection { agents.t3 }
    private var shelf: NoteArchive { NoteArchive(root: disk.folder.appending(path: "Shelf")) }
    private var skills: SkillLibraryStore { SkillLibraryStore(root: disk.folder.appending(path: "Skills"), keychain: skillKeys) }

    override func setUp() async throws {
        usePolishInterface()
        disk = try FakeSettingsDisk()
        board = FakeBoard()
        directory = FileManager.default.temporaryDirectory.appending(path: "mg-\(UUID().uuidString.prefix(6))", directoryHint: .isDirectory)
    }

    override func tearDown() async throws {
        AccessibleTexts.enable(false)
        clients.forEach { $0.close() }
        agents?.stop()
        agents?.card.panelForTesting.close()
        disk.cleanup()
        try? FileManager.default.removeItem(at: directory)
        AppLocalization.shared.resetToSystem()
    }

    private func launch(expecting problem: MCPAccess.Problem? = nil) {
        agents?.stop()
        agents?.card.panelForTesting.close()
        settings = AppSettings(defaults: disk.defaults, preferredLanguages: ["pl-PL"])
        let store = MCPAccessStore(folder: disk.folder, settings: settings, calls: keys.calls)
        let access = MCPAccess(storage: store, supportedProjects: [.all])
        let connections = MCPConnections(access: access) { [directory, shelf, skills] in
            MCPServer(directory: directory!, access: access, trust: .controlled(requirement: nil), shelf: shelf, skills: skills, onCard: $0)
        }
        let card = MCPPairingWindowController(connections: connections, offscreen: true)
        card.isVoiceOverRunning = { false }
        card.announce = { _ in }
        card.reduceMotion = { true }
        let setup = T3Connection(connections: connections, clipboard: SecretClipboard(board: board), helper: helper, trusted: { true })
        agents = MCPAgents(connections: connections, card: card, t3: setup)
        agents.start()
        XCTAssertEqual(connections.isListening, true)
        XCTAssertEqual(connections.problem, problem)
    }

    private func client(_ id: String? = nil, _ key: String? = nil) -> PipeClient {
        let client = PipeClient(directory, name: "T3 Code", connection: id, secret: key, asProcess: true)
        clients.append(client)
        return client
    }

    private func copyKey() throws -> String {
        t3.copySecret(input: .init(kind: .space, timestamp: 100), now: 100, voiceOver: false)
        XCTAssertNil(t3.problem)
        return try XCTUnwrap(board.text)
    }

    @discardableResult
    private func ask(_ client: PipeClient, permanent: Bool) async throws -> UUID {
        let result = await client.call("pair_status")
        XCTAssertEqual(result?["state"], .string("waiting"))
        let code = try XCTUnwrap(result?["code"]?.string)
        for _ in 0..<200 where agents.card.model.card?.code != code { try await Task.sleep(for: .milliseconds(10)) }
        let card = try XCTUnwrap(agents.card.model.card)
        XCTAssertEqual(card.code, code)
        XCTAssertEqual(card.isPermanent, permanent)
        XCTAssertEqual(agents.card.model.allowed, [])
        return card.id
    }

    func testFrom41ThroughApprovalAndBackWithoutChangingUserData() async throws {
        let original = AppSettings(defaults: disk.defaults)
        original.voiceLocale = "pl-PL"
        original.maxStepsPerTask = 47
        try disk.flushToDisk()
        let snapshot = try Data(contentsOf: disk.plistURL)
        disk.defaults.removePersistentDomain(forName: disk.domain)
        for (key, value) in try XCTUnwrap(SettingsFile.read(disk.plistURL).values) { disk.defaults.set(value, forKey: key) }
        let note = ClipNote(created: Date(timeIntervalSince1970: 41), kind: .text, source: "", caption: "Próba 41")
        try await shelf.save(note)
        let skill = try await skills.approve(markdown: "---\nname: build-test\ndescription: Check the sample.\n---\n\nRead the sample.\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: disk.folder.appending(path: MCPAccessStore.registryName).path))
        launch()
        XCTAssertTrue(connections.connections.isEmpty)
        let old = client()
        let once = try await ask(old, permanent: false)
        XCTAssertFalse(agents.card.model.separateFromT3)
        XCTAssertEqual(connections.answer(once, approve: true, grants: [.shelf]), .accepted)
        XCTAssertFalse(keys.items.keys.contains { $0.contains("/connection.") })
        launch()
        XCTAssertTrue(connections.connections.isEmpty)
        t3.begin()
        let key = try copyKey()
        let id = try XCTUnwrap(t3.connection?.connectionID)
        let permanent = client(id, key)
        let pending = try await ask(permanent, permanent: true)
        XCTAssertEqual(agents.card.model.card?.lastGrants, [])
        XCTAssertEqual(connections.answer(pending, approve: true, grants: [.skills]), .accepted)
        launch()
        let saved = client(id, key)
        let state = await saved.call("pair_status")
        XCTAssertEqual(state?["access"], .object(["shelf": .bool(false), "skills": .bool(true)]))
        let copiedID = await client(id).call("pair_status")
        XCTAssertEqual(copiedID?["code"], .string("missing_secret"))
        XCTAssertNil(connections.card)
        for (language, tag) in [(InterfaceLanguage.polish, "pl"), (.english, "en")] {
            let unkeyed = client()
            AppLocalization.shared.setSelection(language)
            XCTAssertNotNil(unkeyed.listTools())
            for tool in MCPBridge.tools.compactMap({ $0["name"]?.string }) where tool != MCPBridge.pairStatus {
                let denied = await unkeyed.call(tool)
                XCTAssertEqual(denied?["code"], .string("pairing_required"), tool)
            }
            XCTAssertNil(connections.card)
            let separate = try await ask(unkeyed, permanent: false)
            XCTAssertTrue(agents.card.model.separateFromT3)
            try await picture(agents.card.panelForTesting, "separate-\(tag)", ["mcp.card.separate_t3"])
            XCTAssertEqual(connections.answer(separate, approve: false), .accepted)
            let stillPaired = await saved.call("pair_status")
            XCTAssertEqual(stillPaired?["state"], .string("paired"))
        }
        connections.disconnect(try XCTUnwrap(t3.connection?.id))
        launch()
        let revoked = await client(id, key).call("pair_status")
        XCTAssertEqual(revoked?["state"], .string("disconnected"))
        XCTAssertNil(connections.card)
        let again = client()
        let fresh = try await ask(again, permanent: false)
        XCTAssertFalse(agents.card.model.separateFromT3)
        XCTAssertEqual(connections.answer(fresh, approve: true, grants: []), .accepted)
        XCTAssertFalse(keys.items.keys.contains { $0.contains("/connection.") })
        XCTAssertEqual(settings.voiceLocale, "pl-PL")
        XCTAssertEqual(settings.maxStepsPerTask, 47)
        XCTAssertEqual(try Data(contentsOf: disk.plistURL), snapshot)
        let notes = try await shelf.list(), verified = try await skills.readVerified(name: "build-test")
        XCTAssertEqual(notes, [note])
        XCTAssertEqual(verified, skill)
    }

    func testSeparateConnectionWarningDuringSetupAndReapprovalButNotForAProfile() async throws {
        launch()
        t3.remember = false
        t3.begin()
        let once = client(try XCTUnwrap(t3.fields().last?.value))
        let first = try await ask(once, permanent: false)
        XCTAssertFalse(agents.card.model.separateFromT3)
        XCTAssertEqual(connections.answer(first, approve: true), .accepted)
        once.close()
        launch()
        guard case .profile? = connections.connections.first?.id else { return XCTFail("expected only a one-time profile") }
        let profile = try await ask(client(), permanent: false)
        XCTAssertFalse(agents.card.model.separateFromT3)
        XCTAssertEqual(connections.answer(profile, approve: false), .accepted)

        t3.begin()
        let key = try copyKey()
        let id = try XCTUnwrap(t3.connection?.connectionID)
        for (language, tag) in [(InterfaceLanguage.polish, "pl"), (.english, "en")] {
            AppLocalization.shared.setSelection(language)
            let pending = try await ask(client(), permanent: false)
            XCTAssertTrue(agents.card.model.separateFromT3, "pending \(tag)")
            try await picture(agents.card.panelForTesting, "pending-\(tag)", ["mcp.card.separate_t3"])
            XCTAssertEqual(connections.answer(pending, approve: false), .accepted)
        }
        let approval = try await ask(client(id, key), permanent: true)
        XCTAssertFalse(agents.card.model.separateFromT3)
        XCTAssertEqual(connections.answer(approval, approve: true, grants: [.shelf]), .accepted)
        keys.isLocked = true
        launch(expecting: .unavailable)
        keys.isLocked = false
        launch(expecting: .reapprove)
        let retry = try await ask(client(), permanent: false)
        XCTAssertTrue(agents.card.model.separateFromT3, "reapproval")
        XCTAssertEqual(connections.answer(retry, approve: false), .accepted)
    }

    func testAfterKeychainRecoveryAskForACodeWithoutCopyingAnotherKey() async throws {
        launch()
        t3.begin()
        let key = try copyKey()
        let id = try XCTUnwrap(t3.connection?.connectionID)
        let first = try await ask(client(id, key), permanent: true)
        XCTAssertEqual(connections.answer(first, approve: true, grants: [.shelf]), .accepted)
        keys.isLocked = true
        launch(expecting: .unavailable)
        keys.isLocked = false
        launch(expecting: .reapprove)
        t3.begin()
        t3.copySecret(input: .init(kind: .space, timestamp: 100), now: 100, voiceOver: false)
        XCTAssertEqual(t3.problem, .access(.reapprove))
        XCTAssertNil(board.text)
        t3.restart()

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 456, height: 900), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = SettingsTheme.nsCanvas
        window.contentView = NSHostingView(rootView: MCPConnectionsView(connections: connections, t3: t3)
            .background(SettingsTheme.canvas).tint(Color.uiAccent).followsLook())
        window.setContentSize(NSSize(width: 456, height: 900))
        for (language, tag) in [(InterfaceLanguage.polish, "pl"), (.english, "en")] {
            AppLocalization.shared.setSelection(language)
            try await picture(window, "reapprove-\(tag)", ["mcp.settings.problem.reapprove", "t3.request_code", "t3.ask.prompt"])
            let words = AccessibleTexts.all(in: window)
            for name in ["t3.resume", "t3.secret.action", "t3.problem.untrusted"] {
                XCTAssertFalse(words.contains(L10n.tr(name)))
            }
        }
        t3.copyField(t3.prompt)
        XCTAssertEqual(board.text, t3.prompt.value)
        connections.saveAgain()
        XCTAssertNil(connections.problem)
        XCTAssertTrue(t3.awaitingCode)
        let again = try await ask(client(id, key), permanent: true)
        XCTAssertEqual(connections.answer(again, approve: true, grants: []), .accepted)
        XCTAssertTrue(t3.connection?.isApproved == true)
        XCTAssertEqual(t3.connection?.grants, [])
    }

    func testCleanSetupInterruptedAtEachFieldAndEachCardStep() async throws {
        launch()
        XCTAssertTrue(keys.items.isEmpty)
        t3.begin()
        for index in t3.fields().indices {
            t3.copyField(t3.fields()[index])
            launch()
            XCTAssertNil(t3.connection)
            XCTAssertTrue(keys.items.isEmpty)
            t3.begin()
        }
        let key = try copyKey()
        let id = try XCTUnwrap(t3.connection?.connectionID)
        launch()
        for step in MCPPairingModel.Step.allCases {
            t3.begin()
            XCTAssertEqual(t3.connection?.connectionID, id)
            XCTAssertTrue(try copyKey() == key)
            let pending = client(id, key)
            try await ask(pending, permanent: true)
            var now = ProcessInfo.processInfo.systemUptime + 1
            agents.card.uptime = { now }
            agents.card.currentInputEvent = {
                NSEvent.mouseEvent(with: .leftMouseUp, location: .zero, modifierFlags: [], timestamp: now,
                                   windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 0)
            }
            for _ in 0..<step.rawValue {
                now += 1
                agents.card.model.onPress(.next)
                if agents.card.model.step == .access { now += 1; agents.card.model.onToggle(.shelf) }
            }
            XCTAssertEqual(agents.card.model.step, step)
            if step != .code { XCTAssertEqual(agents.card.model.allowed, [.shelf]) }
            launch()
            XCTAssertEqual(connections.connections.count, 1)
            XCTAssertEqual(t3.connection?.isApproved, false)
            XCTAssertNil(connections.card)
            XCTAssertNil(board.text)
        }
        let resumed = client(id, key)
        let approval = try await ask(resumed, permanent: true)
        XCTAssertEqual(connections.answer(approval, approve: true, grants: []), .accepted)
        launch()
        let paired = await client(id, key).call("pair_status")
        XCTAssertEqual(paired?["state"], .string("paired"))
        XCTAssertEqual(t3.connection?.grants, [])
        XCTAssertNil(connections.card)
    }

    private func picture(_ window: NSWindow, _ name: String, _ expected: [String]) async throws {
        AccessibleTexts.enable(true)
        for _ in 0..<5 {
            window.contentView?.layoutSubtreeIfNeeded()
            _ = AccessibleTexts.all(in: window)
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTAssertFalse(window.isVisible)
        let words = AccessibleTexts.all(in: window).joined(separator: "\n")
        for key in expected { XCTAssertTrue(words.contains(L10n.tr(key)), "\(name) missing \(key) in \(words)") }
        if let folder = ProcessInfo.processInfo.environment["HG_RENDERS"] {
            let url = URL(fileURLWithPath: folder, isDirectory: true).appending(path: "09-\(name).png")
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            XCTAssertTrue(window.uiDebugSnapshot(to: url).hasPrefix("window "))
        }
    }

    func testAgentsInSettingsAtMinimumWidthInBothLanguages() async throws {
        @MainActor
        final class Granted: PermissionsProviding {
            func state(_ kind: PermissionKind) -> PermissionState { .granted }
            func request(_ kind: PermissionKind) async -> PermissionState { .granted }
            func openSystemSettings(_ kind: PermissionKind) {}
        }
        launch()
        let isolated = APIKeyStore(allowsEnvironment: false, environment: { [:] }, address: { _ in nil })
        isolated.usesKeychain = false
        for (language, tag) in [(InterfaceLanguage.polish, "pl"), (.english, "en")] {
            settings.interfaceLanguage = language
            AppLocalization.shared.setSelection(language)
            let controller = SettingsWindowController(settings: settings, permissions: Granted(), keys: isolated,
                                                      codexStatusProvider: { nil }, agents: agents, autosavesFrame: false)
            defer { controller.forceCloseForTesting() }
            controller.selectSection(.agents)
            let window = controller.windowForTesting
            window.setContentSize(SettingsWindowController.minimumContentSize)
            try await picture(window, "agents-\(tag)", ["t3.remember", "mcp.guide.title"])
            t3.begin()
            window.setContentSize(NSSize(width: 640, height: 1450))
            try await picture(window, "setup-\(tag)", ["t3.previous.title", "t3.manual.detail", "t3.secret.action", "t3.ask.title",
                                                      "t3.ask.detail", "mcp.guide.title"])
            let expanded = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 456, height: 1650), styleMask: [.titled], backing: .buffered, defer: true)
            expanded.isReleasedWhenClosed = false
            defer { expanded.close() }
            expanded.appearance = NSAppearance(named: .darkAqua)
            expanded.backgroundColor = SettingsTheme.nsCanvas
            expanded.contentView = NSHostingView(rootView: Form { T3SetupView(t3: t3, showsExisting: true) }
                .settingsForm().background(SettingsTheme.canvas).tint(Color.uiAccent).followsLook())
            expanded.setContentSize(NSSize(width: 456, height: 1650))
            try await picture(expanded, "existing-\(tag)", ["t3.previous.detail", "t3.previous.project", "t3.previous.match"])
            t3.restart()
        }
    }
}
