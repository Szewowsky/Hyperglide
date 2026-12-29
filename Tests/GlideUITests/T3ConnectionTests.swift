import AppKit
import GlideTestSupport
import SwiftUI
import XCTest
@testable import Glide
@testable import GlideCore

/// A clipboard in memory. The real one is never touched.
@MainActor
final class FakeBoard: SecretBoard {
    private(set) var changeCount = 7
    private(set) var values: [NSPasteboard.PasteboardType: String] = [:]
    private(set) var onlyThisMac = false
    /// Everything Hyperglide ever put here.
    private(set) var written: [[NSPasteboard.PasteboardType: String]] = []
    var refuses = false
    var refusesBeforeChange = false
    var text: String? { values[.string] }

    func replace(with values: [NSPasteboard.PasteboardType: String], onlyThisMac: Bool) -> Int? {
        guard !refusesBeforeChange else { return nil }
        changeCount += 1
        self.values = [:]
        guard !refuses else { return nil }
        self.values = values
        self.onlyThisMac = onlyThisMac
        written.append(values)
        return changeCount
    }

    func empty() {
        changeCount += 1
        values = [:]
    }

    /// Another app copies something.
    func copyElsewhere(_ text: String) {
        changeCount += 1
        values = [.string: text]
    }
}

/// Time that passes only when told to.
final class HandClock: @unchecked Sendable {
    private let lock = NSLock()
    private var now = Duration.zero
    private var waits: [UUID: (until: Duration, continuation: CheckedContinuation<Void, Error>)] = [:]

    @Sendable
    func sleep(_ time: Duration) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let isCancelled = lock.withLock { () -> Bool in
                    if Task.isCancelled { return true }
                    waits[id] = (until: now + time, continuation: continuation)
                    return false
                }
                if isCancelled { continuation.resume(throwing: CancellationError()) }
            }
        } onCancel: {
            let wait = lock.withLock { waits.removeValue(forKey: id) }
            wait?.continuation.resume(throwing: CancellationError())
        }
    }

    @MainActor
    func pass(_ time: Duration) async {
        // Sleeps asked for just now have to be registered first.
        for _ in 0..<20 { await Task.yield() }
        let due = lock.withLock { () -> [CheckedContinuation<Void, Error>] in
            now += time
            let due = waits.filter { $0.value.until <= now }
            due.keys.forEach { waits[$0] = nil }
            return due.values.map(\.continuation)
        }
        due.forEach { $0.resume() }
        for _ in 0..<20 { await Task.yield() }
    }
}

/// Connecting T3 Code from the first press in Settings to disconnecting it, on simulated T3, clients, clipboard, stores
/// and time. Nothing appears on the desktop and no real T3 tool is called.
@MainActor
final class T3ConnectionTests: XCTestCase {
    private var root: URL!
    private var storage: MemoryStorage!
    private var access: MCPAccess!
    private var connections: MCPConnections!
    private var card: MCPPairingWindowController!
    private var t3: T3Connection!
    private var clipboard: SecretClipboard!
    private var board: FakeBoard!
    private var clock: HandClock!
    private var clients: [PipeClient] = []
    private var trusted = true
    private let helper = URL(fileURLWithPath: "/Programy testowe/O'Hyperglide.app/Contents/Helpers/hyperglide-mcp")
    private var skills: SkillLibraryStore { SkillLibraryStore(root: root.appending(path: "skills"), keychain: FakeSkillIntegrityKeychain()) }
    private var directory: URL { root.appending(path: "m", directoryHint: .isDirectory) }

    override func setUp() async throws {
        usePolishInterface()
        root = FileManager.default.temporaryDirectory.appending(path: "t3c-\(UUID().uuidString.prefix(6))", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        storage = MemoryStorage()
        board = FakeBoard()
        clock = HandClock()
        launch()
    }

    override func tearDown() async throws {
        AccessibleTexts.enable(false)
        AppearanceStore.shared.set(AppearanceStyle())
        clients.forEach { $0.close() }
        clients = []
        quit()
        try FileManager.default.removeItem(at: root)
    }

    /// The app starts, with what the last one left in its stores.
    private func launch() {
        access = MCPAccess(storage: storage, supportedProjects: [.all])
        let access = access!, directory = directory, skills = skills, archive = NoteArchive(root: root.appending(path: "polka"))
        connections = MCPConnections(access: access) {
            MCPServer(directory: directory, access: access, trust: .controlled(requirement: nil), shelf: archive, skills: skills, onCard: $0)
        }
        XCTAssertTrue(connections.start())
        card = MCPPairingWindowController(connections: connections, offscreen: true)
        card.uptime = { 1000 }
        card.isVoiceOverRunning = { false }
        card.announce = { _ in }
        card.reduceMotion = { true }
        clipboard = SecretClipboard(board: board, sleep: clock.sleep(_:))
        t3 = T3Connection(connections: connections, clipboard: clipboard, helper: helper) { [weak self] in self?.trusted == true }
    }

    private func quit() {
        MCPAgents(connections: connections, card: card, t3: t3).stop()
        card.panelForTesting.close()
    }

    private func session(_ id: String, _ key: String? = nil, in folder: URL? = nil) -> PipeClient {
        let client = PipeClient(directory, name: "T3 Code", connection: id, secret: key, asProcess: true, workingDirectory: folder)
        clients.append(client)
        return client
    }

    private func until(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        for _ in 0..<500 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition(), file: file, line: line)
    }

    private nonisolated static let click = DeliberateDecisionInput(kind: .click, timestamp: 99.9)
    private func copySecret(_ input: DeliberateDecisionInput? = T3ConnectionTests.click) { t3.copySecret(input: input, now: 100, voiceOver: false) }

    private func approve(_ client: PipeClient, grants: Set<MCPGrant> = [.shelf]) async throws {
        let asked = await client.call("pair_status")
        XCTAssertEqual(asked?["state"], .string("waiting"))
        try await until { self.connections.card != nil }
        let shown = try XCTUnwrap(connections.card)
        XCTAssertEqual(asked?["code"], .string(shown.code))
        XCTAssertTrue(shown.isPermanent)
        XCTAssertEqual(connections.answer(shown.id, approve: true, grants: grants), .accepted)
    }

    private func state(_ client: PipeClient) async -> String? { await client.call("pair_status")?["state"]?.string }
    private func code(_ client: PipeClient, _ tool: String) async -> String? { await client.call(tool)?["code"]?.string }

    // MARK: The whole way

    func testManualSetupThroughThreeSessionsToDisconnecting() async throws {
        XCTAssertTrue(t3.remember)
        t3.begin()
        let fields = t3.fields()
        let id = try XCTUnwrap(fields.first { $0.id == "t3.field.id" }?.value)
        XCTAssertEqual(fields.map(\.value), ["hyperglide", helper.path, "--connection", id, MCPBridge.secretVariable])
        for field in fields {
            t3.copyField(field)
            XCTAssertEqual(board.text, field.value)
            XCTAssertFalse(clipboard.holdsSecret)
        }
        t3.copyField(t3.prompt)
        XCTAssertEqual(board.text, L10n.tr("t3.ask.prompt"))
        XCTAssertTrue(storage.isEmpty)
        copySecret()
        let secret = try XCTUnwrap(board.text)
        XCTAssertTrue(board.onlyThisMac)
        XCTAssertNotNil(board.values[SecretClipboard.concealed])
        XCTAssertTrue(access.secretToHandOver(of: try XCTUnwrap(UUID(uuidString: id))) == secret)
        XCTAssertEqual(t3.connection?.projects, .all)
        XCTAssertEqual(t3.connection?.connectionID, id)

        // Registered isn't connected, and neither is approved.
        XCTAssertEqual(t3.connection?.isApproved, false)
        let first = session(id, secret)
        let refusedYet = await code(first, "shelf_list")
        XCTAssertEqual(refusedYet, "pairing_required")
        try await approve(first)
        XCTAssertEqual(t3.connection?.isApproved, true)
        XCTAssertEqual(t3.connection?.liveChannels, 0)
        let paired = await first.call("pair_status")
        XCTAssertEqual(paired?["state"], .string("paired"))
        try await until { self.t3.connection?.liveChannels == 1 }
        XCTAssertFalse(t3.isSettingUp)
        XCTAssertNil(board.text, "the secret did its job and left the clipboard")

        // Three sessions one after another, each its own, none with a card or the previous one's session.
        var sessions = Set([try XCTUnwrap(paired?["session"]?.string)])
        first.close()
        for _ in 0..<2 {
            try await until { self.t3.connection?.openChannels == 0 }
            XCTAssertEqual(t3.connection?.liveChannels, 0)
            let next = session(id, secret)
            let status = await next.call("pair_status")
            XCTAssertEqual(status?["state"], .string("paired"))
            XCTAssertNil(status?["code"])
            sessions.insert(try XCTUnwrap(status?["session"]?.string))
            let old = await next.call("shelf_add", #"{"session":"\#(paired?["session"]?.string ?? "")","request_key":"1","text":"stara sesja"}"#)
            XCTAssertEqual(old?["code"], .string("session_mismatch"))
            let list = await next.call("shelf_list")
            XCTAssertEqual(list?["agent_count"], .int(0))
            next.close()
        }
        XCTAssertEqual(sessions.count, 3)
        XCTAssertNil(connections.card)

        // Consents change under open sessions, both at once.
        let worktree = root.appending(path: "osobny katalog")
        try FileManager.default.createDirectory(at: worktree, withIntermediateDirectories: true)
        let a = session(id, secret, in: root), b = session(id, secret, in: worktree)
        for client in [a, b] {
            let status = await client.call("pair_status")
            XCTAssertEqual(status?["state"], .string("paired"))
            sessions.insert(try XCTUnwrap(status?["session"]?.string))
        }
        XCTAssertEqual(sessions.count, 5)
        try await until { self.t3.connection?.liveChannels == 2 }
        access.set(.shelf, false, for: .permanent(try XCTUnwrap(UUID(uuidString: id))))
        for client in [a, b] {
            let answer = await code(client, "shelf_list")
            XCTAssertEqual(answer, "permission_required")
        }
        access.set(.shelf, true, for: .permanent(try XCTUnwrap(UUID(uuidString: id))))
        let again = await code(a, "shelf_list")
        XCTAssertNil(again)

        // Disconnecting ends the open sessions, the next ones and the secret. T3's own entry is T3's to remove.
        connections.disconnect(.permanent(try XCTUnwrap(UUID(uuidString: id))))
        for client in [a, b, session(id, secret)] {
            let answer = await state(client)
            XCTAssertEqual(answer, "disconnected")
            let list = await code(client, "shelf_list")
            XCTAssertEqual(list, "pairing_required")
        }
        XCTAssertNil(connections.card)
        XCTAssertNil(t3.connection)
        XCTAssertEqual(t3.disconnectedID?.uuidString, id)
        XCTAssertFalse(fields.contains { $0.value.contains(secret) })
        XCTAssertFalse(L10n.tr("t3.ask.prompt").contains(secret))
        XCTAssertFalse(storage.files.contains(secret), "the registry")
        for entry in board.written where entry.values.contains(where: { $0.contains(secret) }) {
            XCTAssertNotNil(entry[SecretClipboard.concealed], "a copy without the mark")
            XCTAssertEqual(entry[.string], secret, "mixed with other text")
        }
        assertShelfExcludes(secret)
    }

    private func assertShelfExcludes(_ secret: String) {
        let shelf = root.appending(path: "polka")
        for case let url as URL in FileManager.default.enumerator(at: shelf, includingPropertiesForKeys: nil) ?? .init() {
            XCTAssertFalse((try? String(contentsOf: url, encoding: .utf8))?.contains(secret) ?? false)
        }
    }

    func testPendingKeyResumesAndDisconnectSurvivesRestart() async throws {
        t3.begin()
        copySecret()
        let id = try XCTUnwrap(t3.connection?.connectionID)
        let key = try XCTUnwrap(board.text)
        quit()
        launch()
        t3.begin()
        copySecret(.init(kind: .space, timestamp: 100))
        XCTAssertTrue(board.text == key)
        XCTAssertEqual(connections.connections.count, 1)
        XCTAssertEqual(t3.connection?.connectionID, id)
        let first = session(id, key)
        let denied = await code(first, "skills_list")
        XCTAssertEqual(denied, "pairing_required")
        _ = await state(first)
        try await until { self.connections.card != nil }
        XCTAssertEqual(connections.answer(try XCTUnwrap(connections.card?.id), approve: false), .accepted)
        let answer = await state(first)
        XCTAssertEqual(answer, "denied")
        let next = session(id, key)
        _ = await state(next)
        try await until { self.connections.card != nil }
        connections.disconnect(try XCTUnwrap(t3.connection?.id))
        try await until { self.connections.card == nil }
        XCTAssertTrue(storage.secrets.isEmpty)
        XCTAssertNil(board.text)
        quit()
        launch()
        let disconnected = await state(session(id, key))
        XCTAssertEqual(disconnected, "disconnected")
        XCTAssertNil(connections.card)
        t3.begin()
        copySecret()
        XCTAssertNotEqual(t3.connection?.connectionID, id)
        XCTAssertTrue(board.text != key)
        XCTAssertEqual(t3.disconnectedID?.uuidString, id)
        try await approve(session(try XCTUnwrap(t3.connection?.connectionID), try XCTUnwrap(board.text)))
        quit()
        launch()
        XCTAssertEqual(t3.disconnectedID?.uuidString, id)
    }

    func testInactiveEntrySurvivesDisconnectDamageAndRestartUntilAcknowledged() async throws {
        for damage in [false, true] {
            t3.begin()
            copySecret()
            let id = try XCTUnwrap(t3.connection?.connectionID)
            if damage {
                quit()
                XCTAssertTrue(storage.write(Data("{".utf8), to: .registry))
                launch()
                XCTAssertEqual(connections.problem, .unconfirmed)
                connections.saveAgain()
            } else {
                connections.disconnect(try XCTUnwrap(t3.connection?.id))
            }
            for _ in 0..<2 {
                quit()
                launch()
                XCTAssertEqual(t3.disconnectedID?.uuidString, id)
                XCTAssertNil(t3.connection)
            }
            t3.dismissLeftInT3()
            quit()
            launch()
            XCTAssertNil(t3.disconnectedID)
        }
    }

    func testUnreadableOrChangedRemindersSurviveFollowAndDismissal() throws {
        quit()
        let old = UUID(), current = UUID()
        let saved = try JSONEncoder().encode([old])
        XCTAssertTrue(storage.write(saved, to: .t3Entries))
        XCTAssertNotNil(MCPAccess(storage: storage).addPermanent(name: T3Connection.name, id: current, projects: .all))
        storage.entriesUnreadable = true
        launch()
        XCTAssertNil(t3.disconnectedID)
        XCTAssertNil(connections.t3Entries)
        t3.begin()
        copySecret()
        XCTAssertEqual(t3.problem, .entriesUnavailable)
        XCTAssertNil(board.text)
        storage.entriesUnreadable = false
        XCTAssertEqual(storage.read(.t3Entries), .data(saved))
        quit()
        let damaged = Data("[".utf8)
        XCTAssertTrue(storage.write(damaged, to: .t3Entries))
        launch()
        XCTAssertNil(t3.disconnectedID)
        XCTAssertEqual(storage.read(.t3Entries), .data(damaged))
        quit()
        XCTAssertTrue(storage.write(saved, to: .t3Entries))
        launch()
        XCTAssertEqual(t3.disconnectedID, old)
        XCTAssertEqual(connections.t3Entries, [old, current])
        storage.entriesUnreadable = true
        t3.dismissLeftInT3()
        storage.entriesUnreadable = false
        XCTAssertEqual(connections.t3Entries, [old, current])
        XCTAssertTrue(storage.write(saved, to: .t3Entries))
        t3.dismissLeftInT3()
        XCTAssertEqual(storage.read(.t3Entries), .data(saved))
    }

    func testOldSelectedEntryOffersOnlyDisconnect() async throws {
        quit()
        let old = MCPAccess(storage: storage)
        let made = try XCTUnwrap(old.addPermanent(name: "T3 Code", projects: .selected))
        let channel = UUID()
        XCTAssertTrue(old.open(channel, name: "T3", connectionID: made.id.uuidString, secret: made.secret))
        XCTAssertTrue(old.approve(channel, grants: [.shelf]))
        launch()
        XCTAssertEqual(t3.connection?.isApproved, false)
        XCTAssertEqual(t3.connection?.projects, .selected)
        t3.begin()
        XCTAssertFalse(t3.isSettingUp)
        let pane = window(MCPConnectionsView(connections: connections, t3: t3))
        defer { pane.close() }
        let shown = try await texts(pane)
        XCTAssertTrue(shown.contains { $0.contains(L10n.tr("t3.unsupported.title")) })
        XCTAssertTrue(shown.contains { $0.contains(L10n.tr("mcp.settings.disconnect")) })
        XCTAssertFalse(shown.contains(L10n.tr("t3.remember")))
        XCTAssertFalse(shown.contains(L10n.tr("t3.resume")))
        connections.disconnect(.permanent(made.id))
        XCTAssertTrue(storage.secrets.isEmpty)
    }

    func testOneTimeUsesOnlyPublicFieldsAndLeavesNoActiveGrantOrSecret() async throws {
        t3.remember = false
        t3.begin()
        let fields = t3.fields()
        let id = try XCTUnwrap(fields.last?.value)
        XCTAssertEqual(fields.map(\.value), ["hyperglide", helper.path, "--connection", id])
        copySecret()
        XCTAssertTrue(storage.isEmpty)
        XCTAssertNil(board.text)
        let one = session(id)
        _ = await state(one)
        try await until { self.connections.card != nil }
        let card = try XCTUnwrap(connections.card)
        XCTAssertFalse(card.isPermanent)
        XCTAssertEqual(connections.answer(card.id, approve: true, grants: [.shelf]), .accepted)
        XCTAssertTrue(storage.secrets.isEmpty)
        guard case .data(let data) = storage.read(.registry) else { return XCTFail() }
        let registry = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual((registry["permanent"] as? [Any])?.count, 0)
        let profiles = try XCTUnwrap(registry["profiles"] as? [[String: Any]])
        XCTAssertEqual(profiles.count, 1)
        XCTAssertEqual(profiles.first?["id"] as? String, id)
        XCTAssertNil(profiles.first?["grants"])
        XCTAssertNil(profiles.first?["isApproved"])
        XCTAssertNil(profiles.first?["folder"])
        quit()
        launch()
        XCTAssertTrue(connections.connections.allSatisfy { !$0.isApproved && $0.grants.isEmpty })
        let again = await code(session(id), "shelf_list")
        XCTAssertEqual(again, "pairing_required")
    }

    func testOnlyDeliberatePressWithListenerAndTrustedHelperCopiesKey() throws {
        t3.begin()
        for input: DeliberateDecisionInput? in [nil, .init(kind: .key, timestamp: 100), .init(kind: .other, timestamp: 100),
                                               .init(kind: .space, timestamp: 100, isRepeat: true),
                                               .init(kind: .click, timestamp: 100, isSynthetic: true), .init(kind: .click, timestamp: 90)] {
            t3.copySecret(input: input, now: 100, voiceOver: true)
            XCTAssertEqual(t3.problem, .notDeliberate)
            XCTAssertTrue(storage.isEmpty)
        }
        trusted = false
        copySecret()
        XCTAssertEqual(t3.problem, .untrusted)
        XCTAssertTrue(storage.isEmpty)
        trusted = true
        connections.stop()
        copySecret()
        XCTAssertEqual(t3.problem, .notListening)
        XCTAssertTrue(storage.isEmpty)
        XCTAssertNil(board.text)
        XCTAssertTrue(connections.start())
        storage.refuses = true
        copySecret()
        XCTAssertEqual(t3.problem, .notSaved)
        XCTAssertNil(t3.connection)
        storage.refuses = false
        board.refuses = true
        copySecret()
        XCTAssertEqual(t3.problem, .notCopied)
        XCTAssertNil(t3.connection)
        XCTAssertTrue(storage.secrets.isEmpty)
    }

    func testLosingListenerDuringSaveRollsBackOnlyTheNewConnection() throws {
        t3.begin()
        storage.onSave = { [weak self] in self?.connections.stop() }
        copySecret()
        XCTAssertNil(t3.connection)
        XCTAssertNil(board.text)
        XCTAssertTrue(storage.secrets.isEmpty)
        XCTAssertTrue(MCPAccess(storage: storage).connections.isEmpty)
        storage.onSave = nil
        XCTAssertTrue(connections.start())
        t3.begin()
        copySecret()
        let pending = try XCTUnwrap(t3.connection?.id)
        trusted = false
        copySecret()
        XCTAssertEqual(t3.connection?.id, pending)
        XCTAssertEqual(storage.secrets.count, 1)
    }

    func testFailedSecondCopyDoesNotDisarmTheFirstSecretsTimer() async {
        for secret in [true, false] {
            board.refusesBeforeChange = false
            XCTAssertTrue(clipboard.copySecret("syntetyczny"))
            board.refusesBeforeChange = true
            XCTAssertFalse(secret ? clipboard.copySecret("drugi") : clipboard.copy("tekst"))
            await clock.pass(.seconds(61))
            XCTAssertNil(board.text)
        }
    }

    func testTheClipboardEntryIsMarkedAndGoesAfterAMinuteUnlessSomethingNewerIsThere() async {
        XCTAssertTrue(clipboard.copySecret("syntetyczny-1"))
        XCTAssertEqual(Set(board.values.keys), [.string, SecretClipboard.concealed])
        XCTAssertTrue(board.onlyThisMac, "not on the user's other devices")
        await clock.pass(.seconds(59))
        XCTAssertEqual(board.text, "syntetyczny-1")
        await clock.pass(.seconds(1))
        XCTAssertNil(board.text)
        XCTAssertFalse(clipboard.holdsSecret)

        // Something newer stays, also when it reads the same.
        for newer in ["nowszy wpis", "syntetyczny-2"] {
            XCTAssertTrue(clipboard.copySecret("syntetyczny-2"))
            await clock.pass(.seconds(30))
            board.copyElsewhere(newer)
            await clock.pass(.seconds(30))
            XCTAssertEqual(board.text, newer)
            XCTAssertFalse(clipboard.holdsSecret)
        }

        // Copied again: a new minute, and the old timer doesn't cut it short.
        XCTAssertTrue(clipboard.copySecret("syntetyczny-3"))
        await clock.pass(.seconds(40))
        XCTAssertTrue(clipboard.copySecret("syntetyczny-3"))
        await clock.pass(.seconds(40))
        XCTAssertEqual(board.text, "syntetyczny-3")
        await clock.pass(.seconds(20))
        XCTAssertNil(board.text)
        // An instruction copied over a secret isn't taken away.
        XCTAssertTrue(clipboard.copySecret("syntetyczny-4"))
        XCTAssertTrue(clipboard.copy("instrukcja"))
        await clock.pass(.seconds(120))
        XCTAssertEqual(board.text, "instrukcja")
        XCTAssertFalse(board.onlyThisMac)
    }

    // MARK: In the app

    func testLiveNeedsALastingHelperAndPublisher() throws {
        let settings = AppSettings(defaults: nil), shelf = NoteArchive(root: root.appending(path: "polka"))
        func made(bundle: URL, folder: URL?, trust: MCPPeerTrust?) -> MCPAgents? {
            .live(bundle: bundle, folder: folder, settings: settings, shelf: shelf, skills: skills, trust: { trust })
        }
        let bundle = root.appending(path: "Hyperglide.app"), file = bundle.appending(path: "Contents/Helpers/hyperglide-mcp")
        XCTAssertNil(MCPAgents.helper(in: bundle), "today's package has none")
        XCTAssertNil(made(bundle: bundle, folder: root, trust: .controlled(requirement: nil)))
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\n".utf8).write(to: file)
        XCTAssertNil(MCPAgents.helper(in: bundle), "not a program")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        XCTAssertEqual(MCPAgents.helper(in: bundle), file)
        XCTAssertFalse(MCPAgents.signedHelper(file))
        // Everything but one, each time. With all of them the real Keychain would be asked, so that isn't tried here.
        XCTAssertNil(made(bundle: bundle, folder: nil, trust: .controlled(requirement: nil)))
        XCTAssertNil(made(bundle: bundle, folder: root, trust: nil))
        XCTAssertNil(MCPAgents.helper(in: URL(fileURLWithPath: "/Volumes/Hyperglide/Hyperglide.app")))
        XCTAssertNil(MCPAgents.helper(in: root.appending(path: "AppTranslocation/Hyperglide.app")))
    }

    func testTheSectionIsNinthAndOnlyWhereAgentsCanConnect() {
        let without = SettingsNavigationModel(initialSection: .permissions), with = SettingsNavigationModel(initialSection: .permissions, hasAgents: true)
        XCTAssertFalse(without.sections.contains(.agents))
        XCTAssertFalse(without.selectShortcutNumber(9, canceling: nil))
        without.moveSelection(by: 1, canceling: nil)
        XCTAssertEqual(without.selectedSection, .permissions)
        with.moveSelection(by: 1, canceling: nil)
        XCTAssertEqual(with.selectedSection, .agents)
        with.moveSelection(by: -1, canceling: nil)
        XCTAssertEqual(with.selectedSection, .permissions)
        XCTAssertTrue(with.selectShortcutNumber(9, canceling: nil))
        XCTAssertEqual(with.selectedSection, .agents)
        XCTAssertEqual(SettingsSection.agents.shortcutNumber, 9)
    }

    /// Only a copy that can connect agents has a private folder to show in Settings.
    func testSettingsStayOutOfRecordingsWhereAgentsCanConnect() {
        @MainActor
        final class Granted: PermissionsProviding {
            func state(_ kind: PermissionKind) -> PermissionState { .granted }
            func request(_ kind: PermissionKind) async -> PermissionState { .granted }
            func openSystemSettings(_ kind: PermissionKind) {}
        }
        let keys = APIKeyStore(allowsEnvironment: false, environment: { [:] }, address: { _ in nil })
        keys.usesKeychain = false
        for agents in [MCPAgents(connections: connections, card: card, t3: t3), nil] {
            let controller = SettingsWindowController(settings: AppSettings(defaults: InMemoryDefaults()), permissions: Granted(), keys: keys,
                                                      codexStatusProvider: { nil }, agents: agents, autosavesFrame: false)
            defer { controller.forceCloseForTesting() }
            XCTAssertEqual(controller.windowForTesting.sharingType == .none, agents != nil)
        }
    }

    func testACopyThatCannotListenSaysSo() async throws {
        let second = MCPConnections(access: MCPAccess(storage: MemoryStorage())) { [directory, root, skills] in
            MCPServer(directory: directory, access: MCPAccess(storage: MemoryStorage()), trust: .controlled(requirement: nil),
                      shelf: NoteArchive(root: root!.appending(path: "druga")), skills: skills, onCard: $0)
        }
        XCTAssertFalse(second.start())
        XCTAssertEqual(second.isListening, false)
        let window = window(MCPConnectionsView(connections: second))
        defer { window.close() }
        let shown = try await texts(window)
        XCTAssertTrue(shown.contains { $0.contains("Agenci nie mogą się połączyć") }, "\(shown)")
        quit()
        XCTAssertTrue(second.start())
        XCTAssertEqual(second.isListening, true)
        second.stop()
        launch()
    }

    // MARK: On screen

    private func window(_ view: some View) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 456, height: 500), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = SettingsTheme.nsCanvas
        window.contentView = NSHostingView(rootView: view.background(SettingsTheme.canvas).tint(Color.uiAccent).followsLook())
        // The pane beside the sidebar in the smallest Settings window.
        window.setContentSize(NSSize(width: 456, height: 500))
        return window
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

    /// The consent for tasks and what to do after an update belong to the connection made here, and to no other.
    func testTasksCanBeAllowedOnlyToT3AndTheListSaysWhatToDoAfterAnUpdate() async throws {
        let folder = URL(fileURLWithPath: ProcessInfo.processInfo.environment["HG_RENDERS"] ?? root.path, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        func picture(_ window: NSWindow, _ name: String) {
            XCTAssertTrue(window.uiDebugSnapshot(to: folder.appendingPathComponent("t3-zadania-\(name).png")).hasPrefix("window "))
        }
        let once = session("jednorazowe")
        _ = await once.call("pair_status")
        try await until { self.connections.card != nil }
        XCTAssertEqual(connections.card?.offered, [.shelf, .skills])
        XCTAssertEqual(connections.answer(try XCTUnwrap(connections.card).id, approve: true, grants: [.shelf, .tasks]), .accepted)
        let channel = try XCTUnwrap(connections.connections.first)
        XCTAssertEqual(channel.grants, [.shelf])
        connections.set(.tasks, true, for: channel.id, input: Self.click, now: 100, voiceOver: false)
        XCTAssertEqual(connections.connections.first?.grants, [.shelf])
        let window = window(MCPConnectionsView(connections: connections, t3: t3))
        defer { window.close() }
        window.setContentSize(NSSize(width: 456, height: 1100))
        for language in [InterfaceLanguage.english, .polish] {
            AppLocalization.shared.setSelection(language)
            let shown = try await texts(window).joined(separator: "\n")
            XCTAssertTrue(shown.contains(L10n.tr("mcp.grant.shelf.detail")), shown)
            XCTAssertFalse(shown.contains(L10n.tr("mcp.grant.tasks.detail")), shown)
            // T3 started this helper too, so the greeting it remembers is as old.
            for key in ["t3.after_update.title", "t3.after_update.detail"] { XCTAssertTrue(shown.contains(L10n.tr(key)), key) }
            picture(window, "jednorazowe-\(language.rawValue)")
        }
        once.close()
        try await until { self.connections.connections.allSatisfy { !$0.isApproved } }
        // After an update nothing of a one-time connection may be left, and that is when it is needed.
        connections.connections.forEach { connections.disconnect($0.id) }
        XCTAssertTrue(connections.connections.isEmpty)
        let empty = try await texts(window)
        XCTAssertEqual(empty.filter { $0.contains(L10n.tr("t3.after_update.detail")) }.count, 1, "\(empty)")

        t3.begin()
        copySecret()
        let client = session(try XCTUnwrap(t3.connection?.connectionID), try XCTUnwrap(board.text))
        _ = await client.call("pair_status")
        try await until { self.card.model.card?.isPermanent == true }
        XCTAssertEqual(card.model.card?.offered, [.shelf, .skills, .tasks])
        XCTAssertEqual(card.model.allowed, [])
        var now: TimeInterval = 1001
        card.uptime = { now }
        card.currentInputEvent = {
            NSEvent.mouseEvent(with: .leftMouseUp, location: .zero, modifierFlags: [], timestamp: now, windowNumber: 0, context: nil,
                               eventNumber: 0, clickCount: 1, pressure: 0)
        }
        card.model.onPress(.next)
        XCTAssertEqual(card.model.step, .access)
        for language in [InterfaceLanguage.english, .polish] {
            AppLocalization.shared.setSelection(language)
            let shown = try await texts(card.panelForTesting).joined(separator: "\n")
            XCTAssertTrue(shown.contains(L10n.tr("mcp.grant.tasks.title")) && shown.contains(L10n.tr("mcp.grant.tasks.detail")), shown)
            picture(card.panelForTesting, "karta-\(language.rawValue)")
        }
        now += 1
        card.model.onPress(.next)
        now += 1
        card.model.onPress(.approve)
        XCTAssertEqual(t3.connection?.isApproved, true)
        XCTAssertEqual(t3.connection?.grants, [], "off until chosen")
        let id = try XCTUnwrap(t3.connection?.id)
        for language in [InterfaceLanguage.english, .polish] {
            AppLocalization.shared.setSelection(language)
            let shown = try await texts(window).joined(separator: "\n")
            for key in ["mcp.grant.tasks.title", "mcp.grant.tasks.detail", "t3.after_update.title", "t3.after_update.detail"] {
                XCTAssertTrue(shown.contains(L10n.tr(key)), "\(key) in \(shown)")
            }
            XCTAssertEqual(shown.components(separatedBy: "Restart agent session").count, 2, "once")
            XCTAssertTrue(shown.contains(language == .polish ? "Przy zadaniach Hyperglide zna numer rozmowy, ale nie projekt." : "For tasks, Hyperglide knows the conversation ID, but not the project."), shown)
            picture(window, "lista-\(language.rawValue)")
        }
        connections.set(.tasks, true, for: id, input: nil, now: 100, voiceOver: false)
        XCTAssertEqual(t3.connection?.grants, [], "only by a deliberate press")
        connections.set(.tasks, true, for: id, input: Self.click, now: 100, voiceOver: false)
        XCTAssertEqual(t3.connection?.grants, [.tasks])
        connections.set(.tasks, false, for: id, input: nil, now: 100, voiceOver: false)
        XCTAssertEqual(t3.connection?.grants, [])
    }

    /// Every step in both languages and both system looks. Pictures go to `HG_RENDERS`.
    func testEveryStepOnScreenNeverShowsTheSecretOrTheCode() async throws {
        let folder = URL(fileURLWithPath: ProcessInfo.processInfo.environment["HG_RENDERS"] ?? root.path, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for (language, tag) in [(InterfaceLanguage.polish, "pl"), (.english, "en")] {
            for (theme, appearance) in [("ciemny", NSAppearance.Name.darkAqua), ("jasny", .aqua)] {
                NSApplication.shared.appearance = NSAppearance(named: appearance)
                defer { NSApplication.shared.appearance = nil }
                AppLocalization.shared.setSelection(language)
                let polish = language == .polish
                let window = window(MCPConnectionsView(connections: connections, t3: t3))
                defer { window.close() }

                func look(_ name: String, _ words: [String], not absent: [String] = []) async throws {
                    let shown = try await texts(window)
                    for word in words { XCTAssertTrue(shown.contains { $0.contains(word) }, "\(name)-\(tag): \(word) in \(shown)") }
                    for word in absent { XCTAssertFalse(shown.contains { $0.contains(word) }, "\(name)-\(tag): \(word) in \(shown)") }
                    let secrets = storage.secrets + [connections.card?.code].compactMap { $0 }
                    for secret in secrets { XCTAssertFalse(shown.contains { $0.contains(secret) }, "\(name): a secret or a code is shown") }
                    let url = folder.appendingPathComponent("t3-\(name)-\(tag)-\(theme).png")
                    XCTAssertTrue(window.uiDebugSnapshot(to: url).hasPrefix("window "))
                    XCTAssertGreaterThan(try Data(contentsOf: url).count, 5_000, name)
                }

                try await look("1-start", [L10n.tr("t3.remember"), L10n.tr("t3.start.action"), L10n.tr("mcp.guide.title")],
                               not: ["claude mcp add", "codex mcp add"])
                t3.remember = false
                t3.begin()
                window.setContentSize(NSSize(width: 456, height: 1100))
                try await look("2-jednorazowe", ["All projects", "Add server", "pair_status", polish ? "nowego połączenia" : "new connection"],
                               not: [MCPBridge.secretVariable, L10n.tr("t3.secret.action")])
                t3.restart()
                t3.remember = true
                t3.begin()
                try await look("3-pola", ["Settings → Tools", "Arguments", "Secret", "Add variable", MCPBridge.secretVariable,
                                          L10n.tr("t3.secret.action"), L10n.tr("t3.scope"), L10n.tr("t3.ask.prompt")])
                window.setContentSize(NSSize(width: 456, height: SettingsWindowController.minimumContentSize.height - 60))
                try await settle(window)
                func scroll(_ view: NSView?) -> NSScrollView? { view as? NSScrollView ?? view?.subviews.lazy.compactMap(scroll).first }
                let list = try XCTUnwrap(scroll(window.contentView)), whole = try XCTUnwrap(list.documentView).frame
                XCTAssertGreaterThan(whole.height, list.documentVisibleRect.height)
                XCTAssertLessThanOrEqual(whole.width, list.contentSize.width + 1)
                window.setContentSize(NSSize(width: 456, height: 1100))
                copySecret()
                try await look("4-klucz", [L10n.tr("ui.copied"), L10n.tr("mcp.settings.disconnect")])
                let client = session(try XCTUnwrap(t3.connection?.connectionID), try XCTUnwrap(board.text))
                try await approve(client)
                window.setContentSize(NSSize(width: 456, height: 500))
                try await look("7-bez-kontaktu", [polish ? "Czeka na pierwszy kontakt" : "Waiting for first contact"],
                               not: [polish ? "Połączono." : "Connected.", L10n.tr("t3.secret.action")])
                _ = await client.call("pair_status")
                try await until { self.t3.connection?.liveChannels == 1 }
                try await look("8-polaczono", polish ? ["Połączono. Otwarte sesje: 1", "Odłącz", "Półka"] : ["Connected. Open sessions: 1", "Disconnect", "Shelf"],
                               not: [L10n.tr("t3.secret.action")])
                client.close()
                try await until { self.t3.connection?.openChannels == 0 }
                try await look("9-bez-sesji", [L10n.tr("mcp.settings.status.idle")], not: [polish ? "Połączono." : "Connected."])
                connections.disconnect(try XCTUnwrap(connections.connections.first?.id))
                let oldID = try XCTUnwrap(t3.disconnectedID)
                try await look("10-odlaczono", ["hyperglide", "Settings → Tools", oldID.uuidString])
                t3.dismissLeftInT3()
            }
        }
    }
}
