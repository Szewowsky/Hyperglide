import AppKit
import Darwin
import os
import GlideTestSupport
import SwiftUI
import XCTest
@testable import Glide
@testable import GlideCore

/// In-memory consent storage for end-to-end tests of MCP Shelf tools with the real `NoteArchive` and `NoteShelfView`.
final class ShelfMCPMemoryStorage: MCPAccessStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [MCPAccessItem: Data] = [:]
    private var blocked = false
    let markersDamaged = false

    var isBlocked: Bool { lock.withLock { blocked } }
    func setBlocked(_ blocked: Bool) { lock.withLock { self.blocked = blocked } }
    func read(_ item: MCPAccessItem) -> MCPStored { lock.withLock { items[item].map(MCPStored.data) ?? .none } }
    func write(_ data: Data, to item: MCPAccessItem) -> Bool { lock.withLock { items[item] = data; return true } }
    func delete(_ item: MCPAccessItem) -> Bool { lock.withLock { items[item] = nil; return true } }
}

/// Controlled MCP client speaking stdio to the real `MCPHelper` code on a background thread.
final class ShelfPipeClient: @unchecked Sendable {
    private let toHelper = Pipe(), fromHelper = Pipe()
    private let arrived = NSCondition()
    private var answers: [Int64: MCPJSON] = [:]
    private var lastID: Int64 = 0

    init(_ directory: URL, name: String, connection: String) {
        let input = toHelper.fileHandleForReading.fileDescriptor
        let output = fromHelper.fileHandleForWriting.fileDescriptor
        Thread.detachNewThread { [self] in
            MCPHelper(directory: directory, trust: .controlled(requirement: nil), connection: connection,
                      input: input, output: output).run()
            try? self.fromHelper.fileHandleForWriting.close()
        }
        Thread.detachNewThread { [self] in
            var buffer = MCPLineBuffer(limit: 1 << 24)
            while case let data = fromHelper.fileHandleForReading.availableData, !data.isEmpty {
                for line in (try? buffer.append(data)) ?? [] {
                    guard let msg = try? JSONDecoder().decode(MCPJSON.self, from: line),
                          case .int(let id)? = msg["id"] else { continue }
                    arrived.withLock {
                        answers[id] = msg
                        arrived.broadcast()
                    }
                }
            }
        }
        _ = request("initialize", .object([
            "protocolVersion": .string("2025-11-25"),
            "capabilities": .object([:]),
            "clientInfo": .object(["name": .string(name), "version": .string("1")]),
        ]))
    }

    private func request(_ method: String, _ params: MCPJSON) -> MCPJSON? {
        lastID += 1
        let id = lastID
        let line = MCPJSON.line(MCPJSON.object([
            "jsonrpc": .string("2.0"), "id": .int(id), "method": .string(method), "params": params,
        ])) + [10]
        try? toHelper.fileHandleForWriting.write(contentsOf: line)
        return arrived.withLock {
            let end = Date(timeIntervalSinceNow: 10)
            while answers[id] == nil { guard arrived.wait(until: end) else { return nil } }
            return answers[id]
        }
    }

    func call(_ tool: String, _ arguments: [String: MCPJSON] = [:]) async -> (isError: Bool, body: MCPJSON, image: Data?) {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                let result = self.request("tools/call", .object([
                    "name": .string(tool), "arguments": .object(arguments),
                ]))?["result"]
                let isError = result?["isError"] == .bool(true)
                if result?["structuredContent"] == nil, case .array(let content)? = result?["content"], content.count == 2,
                   let text = content[0]["text"]?.string, let body = try? JSONDecoder().decode(MCPJSON.self, from: Data(text.utf8)) {
                    continuation.resume(returning: (isError, body, content[1]["data"]?.string.flatMap { Data(base64Encoded: $0) }))
                } else {
                    continuation.resume(returning: (isError, result?["structuredContent"] ?? .null, nil))
                }
            }
        }
    }

    func close() { try? toHelper.fileHandleForWriting.close() }
}

@MainActor
final class NoteShelfAgentTests: XCTestCase {
    private var root: URL!
    private var mcpDir: URL!
    private var fakeTrash: URL!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("hg20-\(UUID().uuidString.prefix(6))", isDirectory: true)
        mcpDir = root.appendingPathComponent("m", isDirectory: true)
        fakeTrash = root.appendingPathComponent("trash", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: fakeTrash, withIntermediateDirectories: true)
    }

    /// Creates a `NoteArchive` whose `trashItem` moves entries into `fakeTrash` inside the test directory,
    /// never touching the real macOS Trash.
    private func makeArchive(root archiveRoot: URL,
                             agentLimits: NoteArchive.AgentLimits = .default,
                             now: @escaping @Sendable () -> Date = { Date() },
                             availableSpace: @escaping @Sendable (URL) -> Int64? = { NoteArchive.volumeAvailableBytes(for: $0) },
                             writeFile: @escaping @Sendable (Data, URL) throws -> Void = { try NoteArchive.writePrivateFile($0, to: $1) }) -> NoteArchive {
        let trashDir = fakeTrash!
        return NoteArchive(root: archiveRoot, agentLimits: agentLimits, now: now,
                           availableSpace: availableSpace, writeFile: writeFile) { url in
            let dest = trashDir.appendingPathComponent("\(UUID().uuidString)-\(url.lastPathComponent)")
            try FileManager.default.moveItem(at: url, to: dest)
        }
    }

    override func tearDown() async throws {
        AppearanceStore.shared.set(AppearanceStyle())
        AppLocalization.shared.resetToSystem()
        AccessibleTexts.enable(false)
        try? FileManager.default.removeItem(at: root)
    }

    private final class CardBox: @unchecked Sendable {
        private let lock = NSLock()
        private var current: MCPPairingCard?
        func set(_ card: MCPPairingCard?) { lock.withLock { current = card } }
        func get() -> MCPPairingCard? { lock.withLock { current } }
    }

    private func makeServer(archive: NoteArchive, storage: ShelfMCPMemoryStorage = ShelfMCPMemoryStorage())
        throws -> (MCPAccess, MCPServer, @Sendable () -> MCPPairingCard?) {
        let box = CardBox()
        let access = MCPAccess(storage: storage)
        let server = MCPServer(
            directory: mcpDir, access: access, trust: .controlled(requirement: nil),
            version: MCPBridge.version, tools: MCPShelfTools.make(store: archive),
            clock: MCPClock.now, makeCode: MCPPairing.randomCode, cardLifetime: MCPPairing.cardLifetime
        ) { card in
            box.set(card)
        }
        try server.start()
        return (access, server, { box.get() })
    }

    private func pair(_ client: ShelfPipeClient, server: MCPServer, card: @Sendable () -> MCPPairingCard?,
                      grants: Set<MCPGrant>) async throws -> String {
        let waiting = await client.call("pair_status")
        let code = try XCTUnwrap(waiting.body["code"]?.string)
        let deadline = Date(timeIntervalSinceNow: 5)
        while card()?.code != code, Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        let shown = try XCTUnwrap(card())
        XCTAssertTrue(server.answer(shown.id, approve: true, grants: grants))
        let paired = await client.call("pair_status")
        XCTAssertEqual(paired.body["state"], .string("paired"))
        return try XCTUnwrap(paired.body["session"]?.string)
    }

    // MARK: End-to-end with real NoteArchive and two controlled clients

    func testTwoClientsAddEntriesWithSeparateNumberingAndPreserveUserNumbers() async throws {
        let notesRoot = root.appendingPathComponent("notes", isDirectory: true)
        let sharedDate = Date(timeIntervalSince1970: 1_760_000_000)
        // Inject `now: { sharedDate }` so agent entries actually share the exact timestamp of user entry #1.
        let archive = makeArchive(root: notesRoot, now: { sharedDate })
        let userText = ClipNote(created: sharedDate, kind: .text, source: "PrivateSafari", caption: "Pierwszy tekst użytkownika")
        let userImage = ClipNote(created: sharedDate.addingTimeInterval(-10), kind: .screen, source: "PrivateXcode", caption: "Screen 1", hasImage: true)
        try await archive.save(userText)
        try await archive.save(userImage, image: Data([0xFF, 0xD8, 0xFF, 0xE0]))

        var (access, server, card) = try makeServer(archive: archive)
        defer { server.stop() }
        let alpha = ShelfPipeClient(mcpDir, name: "Agent Alfa", connection: "conn-a")
        let beta = ShelfPipeClient(mcpDir, name: "Agent Beta", connection: "conn-b")
        defer { alpha.close(); beta.close() }

        let sAlpha = try await pair(alpha, server: server, card: card, grants: [.shelf])
        let sBeta = try await pair(beta, server: server, card: card, grants: [.shelf])

        let r1 = await alpha.call("shelf_add", [
            "session": .string(sAlpha), "request_key": .string("k1"), "text": .string("Propozycja tytułu"),
        ])
        XCTAssertEqual(r1.body["state"], .string("done"))
        let a1ID = try XCTUnwrap(UUID(uuidString: try XCTUnwrap(r1.body["result_ids"]).firstString!))

        let r2 = await beta.call("shelf_add", [
            "session": .string(sBeta), "request_key": .string("k1"), "text": .string("Propozycja tagów"),
        ])
        XCTAssertEqual(r2.body["state"], .string("done"))
        let a2ID = try XCTUnwrap(UUID(uuidString: try XCTUnwrap(r2.body["result_ids"]).firstString!))

        // Agent entry with exact same timestamp as user entry (via injected `now`) does not break user numbering or resolution.
        let sameTimeAgent = try await archive.saveAgentText(id: UUID(), text: "Ta sama chwila", author: "Clock", checkPermit: { true })
        XCTAssertEqual(sameTimeAgent.created, userText.created, "agent entry must truly share user entry timestamp")

        // `shelf_list` must emit only safe metadata: no `title`, no private `source`, no body.
        let listed = await alpha.call("shelf_list")
        XCTAssertFalse(listed.isError)
        let listedRaw = String(decoding: MCPJSON.line(listed.body), as: UTF8.self)
        XCTAssertFalse(listedRaw.contains("Pierwszy tekst"))
        XCTAssertFalse(listedRaw.contains("PrivateSafari"))
        XCTAssertFalse(listedRaw.contains("PrivateXcode"))
        XCTAssertFalse(listedRaw.contains("Propozycja tytułu"))
        if case .array(let rows)? = listed.body["entries"] {
            for row in rows {
                XCTAssertNil(row["title"])
                XCTAssertNil(row["source"])
                XCTAssertNil(row["text"])
            }
        } else {
            XCTFail("expected entries array")
        }

        let all = try await archive.list(requireComplete: true)
        let userRows = NoteArchive.numbered(all)
        XCTAssertEqual(userRows.map(\.position), [1, 2])
        XCTAssertEqual(userRows.map(\.typePosition), [1, 1])
        XCTAssertEqual(userRows.map(\.note.id), [userText.id, userImage.id])
        let resolvedUser = try await archive.resolvedEntry(at: 1, content: .text, scope: .texts)
        XCTAssertEqual(resolvedUser.note.id, userText.id)

        let agentRows = NoteArchive.agentEntries(in: all)
        XCTAssertEqual(agentRows.map(\.agentNumber), [1, 2, 3])
        XCTAssertEqual(agentRows.first?.note.id, a1ID)
        XCTAssertEqual(agentRows.first?.note.agentAuthor, "Agent Alfa")
        XCTAssertEqual(agentRows[1].note.id, a2ID)
        XCTAssertEqual(agentRows[1].note.agentAuthor, "Agent Beta")

        // Replace A1 `note.json` with another VALID agent entry having the SAME UUID -> retry & status return `unavailable`!
        let originalA1 = try await archive.entry(byID: a1ID)
        var swappedA1 = originalA1
        swappedA1.quote = "Podmieniona poprawna treść"
        try JSONEncoder().encode(swappedA1).write(
            to: archive.directory(for: a1ID).appendingPathComponent("note.json"), options: .atomic
        )
        let retrySwapped = await alpha.call("shelf_add", [
            "session": .string(sAlpha), "request_key": .string("k1"), "text": .string("Propozycja tytułu"),
        ])
        XCTAssertTrue(retrySwapped.isError)
        XCTAssertEqual(retrySwapped.body["code"], .string("unavailable"))
        let reqID = try XCTUnwrap(r1.body["request_id"]?.string)
        let statusSwapped = await alpha.call("request_status", ["request_id": .string(reqID)])
        XCTAssertTrue(statusSwapped.isError)
        XCTAssertEqual(statusSwapped.body["code"], .string("unavailable"))

        // Delete A1 on disk -> retry AND `request_status` return `unavailable` without recreating.
        try await archive.trash(a1ID)
        let retryDeleted = await alpha.call("shelf_add", [
            "session": .string(sAlpha), "request_key": .string("k1"), "text": .string("Propozycja tytułu"),
        ])
        XCTAssertTrue(retryDeleted.isError)
        XCTAssertEqual(retryDeleted.body["code"], .string("unavailable"))
        let statusDeleted = await alpha.call("request_status", ["request_id": .string(reqID)])
        XCTAssertTrue(statusDeleted.isError)
        XCTAssertEqual(statusDeleted.body["code"], .string("unavailable"))
        let stillThereA1 = await archive.contains(a1ID)
        XCTAssertFalse(stillThereA1)

        // Corrupt A2 note.json on disk -> retry returns `unavailable` and conservative limit check refuses blind writes.
        try Data("{broken".utf8).write(to: archive.directory(for: a2ID).appendingPathComponent("note.json"), options: .atomic)
        let retryCorrupt = await beta.call("shelf_add", [
            "session": .string(sBeta), "request_key": .string("k1"), "text": .string("Propozycja tagów"),
        ])
        XCTAssertEqual(retryCorrupt.body["code"], .string("unavailable"))
        do {
            _ = try await archive.saveAgentText(text: "Blocked by corrupt folder", author: "Agent Gamma")
            XCTFail("corrupt folder must block new agent writes conservatively")
        } catch NoteError.unreadable {}
        let brokenList = await alpha.call("shelf_list")
        XCTAssertEqual(brokenList.body["code"], .string("shelf_unreadable"))
        let brokenAdd = await alpha.call("shelf_add", [
            "session": .string(sAlpha), "request_key": .string("corrupt"), "text": .string("refused"),
        ])
        XCTAssertEqual(brokenAdd.body["code"], .string("shelf_unreadable"))
        try await archive.trash(a2ID)

        // Agent entries survive archive restart; user save cannot mutate an agent entry.
        let reloaded = makeArchive(root: notesRoot)
        let thirdID = try await reloaded.saveAgentText(text: "Po restarcie", author: "Agent Gamma").id
        var modified = try await reloaded.entry(byID: thirdID)
        modified.quote = "Podmiana"
        do { try await reloaded.save(modified); XCTFail("agent entry must be read-only") } catch NoteError.agentReadOnly {}

        // Server restart invalidates old session and old requests.
        server.stop()
        (access, server, card) = try makeServer(archive: reloaded)
        _ = access
        let afterRestart = await alpha.call("shelf_list")
        XCTAssertEqual(afterRestart.body["code"], .string("pairing_required"))
    }

    func testRealArchiveEnforces200Entries500MiBConstantPreviewBytesAndDiskSpace() async throws {
        XCTAssertEqual(NoteArchive.AgentLimits.default.maxEntries, 200)
        XCTAssertEqual(NoteArchive.AgentLimits.default.maxGroupBytes, 500 * 1024 * 1024)

        // 1. Real 200 entries limit via MCP -> 201st refused, A1 preserved.
        let countRoot = root.appendingPathComponent("count", isDirectory: true)
        let countArchive = makeArchive(root: countRoot)
        let (_, server, card) = try makeServer(archive: countArchive)
        defer { server.stop() }
        let client = ShelfPipeClient(mcpDir, name: "Bulk", connection: "bulk")
        defer { client.close() }
        let session = try await pair(client, server: server, card: card, grants: [.shelf])

        var firstID: String?
        for i in 1...200 {
            let res = await client.call("shelf_add", [
                "session": .string(session), "request_key": .string("e-\(i)"), "text": .string("Wpis \(i)"),
            ])
            XCTAssertEqual(res.body["state"], .string("done"), "entry \(i)")
            if i == 1 { firstID = res.body["result_ids"]?.firstString }
        }
        let overflow = await client.call("shelf_add", [
            "session": .string(session), "request_key": .string("e-201"), "text": .string("Wpis 201"),
        ])
        XCTAssertTrue(overflow.isError)
        XCTAssertEqual(overflow.body["code"], .string("shelf_full"))
        let usage = try await countArchive.agentGroupUsage()
        XCTAssertEqual(usage.count, 200)
        let firstUUID = try XCTUnwrap(UUID(uuidString: try XCTUnwrap(firstID)))
        let stillThereFirst = await countArchive.contains(firstUUID)
        XCTAssertTrue(stillThereFirst)

        // 2. Group bytes accounting includes preview/attachment files in agent folders.
        let bytesRoot = root.appendingPathComponent("bytes", isDirectory: true)
        let fixedNow = Date(timeIntervalSince1970: 1_760_000_000)
        let bytesArchive = makeArchive(root: bytesRoot, now: { fixedNow })
        let sampleNote = try await bytesArchive.saveAgentText(text: "x", author: "A")
        let jsonSize = try Data(contentsOf: bytesArchive.directory(for: sampleNote.id).appendingPathComponent("note.json")).count
        let previewSize = 1024
        try Data(repeating: 0xAA, count: previewSize).write(
            to: bytesArchive.directory(for: sampleNote.id).appendingPathComponent("preview.png")
        )
        let probe = try await bytesArchive.saveAgentText(text: "y", author: "A")
        let secondJSONSize = try Data(contentsOf: bytesArchive.directory(for: probe.id).appendingPathComponent("note.json")).count
        try await bytesArchive.trash(probe.id)

        let tight = makeArchive(root: bytesRoot, agentLimits: .init(maxEntries: 200, maxGroupBytes: Int64(jsonSize + previewSize + secondJSONSize)), now: { fixedNow })
        let fits = try await tight.saveAgentText(text: "y", author: "A")
        XCTAssertNotNil(fits.id)
        do {
            _ = try await tight.saveAgentText(text: "z", author: "A")
            XCTFail("exceeded group bytes")
        } catch NoteError.agentLimitBytes {}

        // 3. Symlink inside an agent folder is rejected.
        let symlinkTarget = root.appendingPathComponent("outside.txt")
        try Data("secret".utf8).write(to: symlinkTarget)
        try FileManager.default.createSymbolicLink(
            at: tight.directory(for: sampleNote.id).appendingPathComponent("link.txt"),
            withDestinationURL: symlinkTarget
        )
        do {
            _ = try await tight.agentGroupUsage()
            XCTFail("symlink inside agent folder must fail")
        } catch NoteError.unreadable {}

        // 4. Low / unknown disk space refuses without saving.
        let noSpace = makeArchive(root: root.appendingPathComponent("nospace", isDirectory: true), availableSpace: { _ in 10 })
        do { _ = try await noSpace.saveAgentText(text: "hello", author: "A"); XCTFail() } catch NoteError.noDiskSpace {}
        let unknownSpace = makeArchive(root: root.appendingPathComponent("unknownspace", isDirectory: true), availableSpace: { _ in nil })
        do { _ = try await unknownSpace.saveAgentText(text: "hello", author: "A"); XCTFail() } catch NoteError.noDiskSpace {}

        // 5. ENOSPC during write maps to NoteError.noDiskSpace and MCP `shelf_full`, cleaning up staging.
        client.close()
        server.stop()
        let enospcRoot = root.appendingPathComponent("enospc", isDirectory: true)
        let enospcArchive = makeArchive(root: enospcRoot, writeFile: { _, _ in throw POSIXError(.ENOSPC) })
        do {
            _ = try await enospcArchive.saveAgentText(text: "hello", author: "A")
            XCTFail("ENOSPC must throw noDiskSpace")
        } catch NoteError.noDiskSpace {}
        let (_, enospcServer, enospcCard) = try makeServer(archive: enospcArchive)
        defer { enospcServer.stop() }
        let enospcClient = ShelfPipeClient(mcpDir, name: "Space", connection: "space")
        defer { enospcClient.close() }
        let enospcSession = try await pair(enospcClient, server: enospcServer, card: enospcCard, grants: [.shelf])
        let enospcReply = await enospcClient.call("shelf_add", [
            "session": .string(enospcSession), "request_key": .string("sp1"), "text": .string("hello"),
        ])
        XCTAssertTrue(enospcReply.isError)
        XCTAssertEqual(enospcReply.body["code"], .string("shelf_full"))
        let enospcContents = (try? FileManager.default.contentsOfDirectory(atPath: enospcRoot.path)) ?? []
        XCTAssertTrue(enospcContents.isEmpty, "staging dir must be cleaned up on ENOSPC")

        // 6. Symlinks in root, entry folder, `note.json`, and oversized `note.json` are all refused.
        let realRoot = root.appendingPathComponent("real-root", isDirectory: true)
        let realArchive = makeArchive(root: realRoot)
        let realNote = try await realArchive.saveAgentText(text: "ok", author: "A")
        let linkRoot = root.appendingPathComponent("link-root", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: linkRoot, withDestinationURL: realRoot)
        let linkedArchive = makeArchive(root: linkRoot)
        do {
            try await linkedArchive.save(ClipNote(kind: .text, source: "", caption: "through a link"))
            XCTFail("user save followed root link")
        } catch NoteError.unreadable {}
        do { _ = try await linkedArchive.agentGroupUsage(); XCTFail("root symlink") } catch NoteError.unreadable {}
        do { _ = try await linkedArchive.entry(byID: realNote.id); XCTFail("root symlink") } catch NoteError.unreadable {}
        do { _ = try await linkedArchive.list(requireComplete: false); XCTFail("root symlink") } catch NoteError.unreadable {}

        let linkFolderRoot = root.appendingPathComponent("link-folder-root", isDirectory: true)
        try FileManager.default.createDirectory(at: linkFolderRoot, withIntermediateDirectories: true)
        let extFolder = root.appendingPathComponent("ext-folder", isDirectory: true)
        try FileManager.default.copyItem(at: realArchive.directory(for: realNote.id), to: extFolder)
        try FileManager.default.createSymbolicLink(at: linkFolderRoot.appendingPathComponent(realNote.id.uuidString), withDestinationURL: extFolder)
        let linkFolderArchive = makeArchive(root: linkFolderRoot)
        do { _ = try await linkFolderArchive.entry(byID: realNote.id); XCTFail("entry folder symlink") } catch NoteError.unreadable {}
        do { _ = try await linkFolderArchive.agentGroupUsage(); XCTFail("entry folder symlink") } catch NoteError.unreadable {}

        let linkJSONRoot = root.appendingPathComponent("link-json-root", isDirectory: true)
        let linkJSONID = UUID()
        let linkJSONFolder = linkJSONRoot.appendingPathComponent(linkJSONID.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: linkJSONFolder, withIntermediateDirectories: true)
        let extJSON = root.appendingPathComponent("ext.json")
        try JSONEncoder().encode(ClipNote(id: linkJSONID, kind: .text, source: "", caption: "", quote: "hi", origin: .agent, agentNumber: 1)).write(to: extJSON)
        try FileManager.default.createSymbolicLink(at: linkJSONFolder.appendingPathComponent("note.json"), withDestinationURL: extJSON)
        let linkJSONArchive = makeArchive(root: linkJSONRoot)
        do { _ = try await linkJSONArchive.entry(byID: linkJSONID); XCTFail("note.json symlink") } catch NoteError.unreadable {}

        let bigJSONRoot = root.appendingPathComponent("big-json-root", isDirectory: true)
        let bigJSONID = UUID()
        let bigJSONFolder = bigJSONRoot.appendingPathComponent(bigJSONID.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: bigJSONFolder, withIntermediateDirectories: true)
        let oversized = Data(repeating: 0x20, count: Int(NoteArchive.maxNoteJSONBytes) + 1)
        try oversized.write(to: bigJSONFolder.appendingPathComponent("note.json"))
        let bigJSONArchive = makeArchive(root: bigJSONRoot)
        do { _ = try await bigJSONArchive.entry(byID: bigJSONID); XCTFail("oversized note.json") } catch NoteError.unreadable {}

        let fifoRoot = root.appendingPathComponent("fifo-root", isDirectory: true)
        let fifoID = UUID()
        let fifoFolder = fifoRoot.appendingPathComponent(fifoID.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: fifoFolder, withIntermediateDirectories: true)
        let fifoPath = fifoFolder.appendingPathComponent("note.json").path
        XCTAssertEqual(Darwin.mkfifo(fifoPath, 0o600), 0)
        let fifoArchive = makeArchive(root: fifoRoot)
        do { _ = try await fifoArchive.entry(byID: fifoID); XCTFail("FIFO note.json must be refused without blocking") } catch NoteError.unreadable {}

        // 7. `agentNumber == Int.max` never overflows and `agentEntries` never collides.
        let maxRoot = root.appendingPathComponent("max-num", isDirectory: true)
        let maxArchive = makeArchive(root: maxRoot)
        let maxNote = ClipNote(id: UUID(), created: Date(), kind: .text, source: "A", caption: "", quote: "max",
                               origin: .agent, agentAuthor: "A", agentNumber: Int.max)
        let maxFolder = maxArchive.directory(for: maxNote.id)
        try FileManager.default.createDirectory(at: maxFolder, withIntermediateDirectories: true)
        try JSONEncoder().encode(maxNote).write(to: maxFolder.appendingPathComponent("note.json"))
        do {
            _ = try await maxArchive.saveAgentText(text: "after max", author: "B")
            XCTFail("Int.max must not overflow or reuse numbers silently")
        } catch NoteError.unreadable {}
        let nilA = ClipNote(id: UUID(), created: Date(), kind: .text, source: "", caption: "", quote: "a", origin: .agent, agentNumber: nil)
        let twoB = ClipNote(id: UUID(), created: Date(), kind: .text, source: "", caption: "", quote: "b", origin: .agent, agentNumber: 2)
        let dupC = ClipNote(id: UUID(), created: Date(), kind: .text, source: "", caption: "", quote: "c", origin: .agent, agentNumber: 2)
        let numberedAgents = NoteArchive.agentEntries(in: [nilA, twoB, dupC])
        let assignedNums = numberedAgents.compactMap(\.agentNumber)
        XCTAssertEqual(Set(assignedNums).count, 3, "agentEntries must produce unique numbers: \(assignedNums)")
        XCTAssertTrue(assignedNums.allSatisfy { $0 > 0 })
    }

    func testRevocationAtTheEndOfWritingDiscardsStaging() async throws {
        let notes = root.appendingPathComponent("revoked")
        let permitted = OSAllocatedUnfairLock(initialState: true)
        let archive = makeArchive(root: notes, writeFile: { data, url in
            try NoteArchive.writePrivateFile(data, to: url)
            permitted.withLock { $0 = false }
        })
        let result = await archive.addAgentTextForMCP(text: "synthetic", author: "A", checkPermit: { permitted.withLock { $0 } })
        XCTAssertFalse(permitted.withLock { $0 })
        XCTAssertEqual(result, .failure(.cancelled))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: notes.path), [])
    }

    func testUserTextAtTheExistingLimitSurvivesJSONEscaping() async throws {
        let archive = makeArchive(root: root.appendingPathComponent("maximum"))
        let note = ClipNote(kind: .text, source: "Test", caption: String(repeating: "\u{1B}", count: 256_000))
        try await archive.save(note)
        let read = try await archive.entry(byID: note.id)
        XCTAssertEqual(read, note)
    }

    func testNoteReadsRefuseHardLinksAndImageLinks() async throws {
        let archive = makeArchive(root: root.appendingPathComponent("links"))
        let note = try await archive.saveAgentText(text: "test", author: "A")
        let folder = archive.directory(for: note.id)
        let json = folder.appendingPathComponent("note.json")
        let alias = root.appendingPathComponent("other.json")
        try FileManager.default.linkItem(at: json, to: alias)
        let result = await archive.getForMCP(id: note.id, checkPermit: { true })
        XCTAssertEqual(result, .failure(.unavailable))
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("image.jpg"), withDestinationURL: alias)
        do { _ = try await archive.image(for: note.id); XCTFail("followed image link") } catch NoteError.missingImage {}
    }

    func testCopyRefusesChangedTextEvenWhenUnicodeIsEquivalent() async throws {
        let archive = makeArchive(root: root.appendingPathComponent("exact"))
        let original = try await archive.saveAgentText(text: "é", author: "A")
        let row = try await archive.agentEntry(id: original.id)
        var changed = original
        changed.quote = "e\u{301}"
        try JSONEncoder().encode(changed).write(to: archive.directory(for: original.id).appendingPathComponent("note.json"))
        do { _ = try await archive.prepareInsertion(row); XCTFail("positional") } catch NoteError.unreadable {}
        do { _ = try await archive.prepareInsertion(expectedNote: original); XCTFail("manual") } catch NoteError.unreadable {}
    }

    func testPasteAndCopyVerifyCurrentEntryAndContent() async throws {
        let notesRoot = root.appendingPathComponent("paste", isDirectory: true)
        let archive = makeArchive(root: notesRoot)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setString("Zachowaj", forType: .string)

        let agentNote = try await archive.saveAgentText(text: "Pierwotna treść", author: "Agent Alfa")
        let row = try await archive.agentEntry(id: agentNote.id)
        let shelf = NoteShelf(archive: archive, offscreen: true, pasteboard: board) { _ in .init() }

        // User resolve with only agent entries fails — never substitutes an agent entry for "first text".
        do { _ = try await archive.resolvedEntry(at: 1, content: .text, scope: .texts); XCTFail() } catch NoteError.noNote {}

        // Tamper note.json content before copy -> aborted, clipboard untouched.
        var tampered = agentNote
        tampered.quote = "Zmieniona treść"
        try JSONEncoder().encode(tampered).write(
            to: archive.directory(for: agentNote.id).appendingPathComponent("note.json"), options: .atomic
        )
        do {
            try await shelf.copy(agentNote, to: board, expected: row)
            XCTFail("tampered agent entry must abort copy")
        } catch NoteError.unreadable {}
        XCTAssertEqual(board.string(forType: .string), "Zachowaj")

        // Restoring original content allows verified copy.
        try JSONEncoder().encode(agentNote).write(
            to: archive.directory(for: agentNote.id).appendingPathComponent("note.json"), options: .atomic
        )
        try await shelf.copy(agentNote, to: board, expected: row)
        XCTAssertEqual(board.string(forType: .string), "Pierwotna treść")
    }

    func testAuditRegressionsShowSelectionInterpretationPendingInsertionAndManualUserCopy() async throws {
        let notesRoot = root.appendingPathComponent("audit", isDirectory: true)
        let sharedDate = Date(timeIntervalSince1970: 1_760_000_000)
        let archive = makeArchive(root: notesRoot, now: { sharedDate.addingTimeInterval(60) })
        let user1 = ClipNote(created: sharedDate, kind: .text, source: "Safari", caption: "Użytkownik 1")
        try await archive.save(user1)
        // Newer agent entry than user entry #1.
        let agent1 = try await archive.saveAgentText(text: "Nowszy agent", author: "Alfa")

        let domain = "hg20.audit.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(InMemoryDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let studio = GlideStudioMode(defaults: defaults)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let shelf = NoteShelf(archive: archive, studioMode: studio, offscreen: true, pasteboard: board) { _ in .init() }

        // 1. `.show` with a newer agent entry selects user entry #1 first, and `draftPosition(nil) == 1`.
        _ = try await shelf.perform(.show)
        defer { shelf.closeWindowForTesting() }
        XCTAssertEqual(shelf.selectedID, user1.id)
        XCTAssertEqual(try shelf.draftPosition(nil), 1)

        // 2. Adding a new agent entry while Shelf is open does NOT break `interpretationContents()`.
        _ = try await archive.saveAgentText(text: "Kolejny agent", author: "Beta")
        let contents = try await shelf.interpretationContents()
        XCTAssertTrue(contents.entries.contains { $0.id == user1.id })

        // Adding a new user entry on disk while Shelf is open MUST still throw `unreadable`.
        let user2 = ClipNote(created: sharedDate, kind: .text, source: "Notes", caption: "Drugi z tą samą datą")
        try await archive.save(user2)
        do {
            _ = try await shelf.interpretationContents()
            XCTFail("user archive drift must still invalidate interpretation")
        } catch NoteError.unreadable {}

        // 3. `saveAgentText` must NOT invalidate `pendingInsertion` for user or existing agent entry.
        let uniqueRoot = root.appendingPathComponent("pending", isDirectory: true)
        let uniqueArchive = makeArchive(root: uniqueRoot)
        let uniqueUser = ClipNote(created: sharedDate, kind: .text, source: "Safari", caption: "Stabilny wpis")
        try await uniqueArchive.save(uniqueUser)
        let existingAgent = try await uniqueArchive.saveAgentText(text: "Agent A1", author: "Alfa")
        let uniqueUserRow = try await uniqueArchive.resolvedEntry(at: 1)
        let userInsertion = try await uniqueArchive.prepareInsertion(uniqueUserRow)
        _ = try await uniqueArchive.saveAgentText(text: "Agent A2", author: "Beta")
        XCTAssertTrue(userInsertion.perform { true }, "agent write must not invalidate user pendingInsertion")

        let agentRow = try await uniqueArchive.agentEntry(id: existingAgent.id)
        let agentInsertion = try await uniqueArchive.prepareInsertion(agentRow)
        _ = try await uniqueArchive.saveAgentText(text: "Agent A3", author: "Gamma")
        XCTAssertTrue(agentInsertion.perform { true }, "new agent write must not invalidate existing agent pendingInsertion")

        // Trashing an entry STILL invalidates `pendingInsertion`.
        let trashedCheck = try await uniqueArchive.prepareInsertion(uniqueUserRow)
        try await uniqueArchive.trash(existingAgent.id)
        XCTAssertFalse(trashedCheck.perform { true }, "trash must still invalidate pendingInsertion")

        // 4. Manual user copy (`verifyCurrent: true`) succeeds despite a corrupt sibling folder AND duplicate user dates,
        // while still aborting if the target note itself is tampered with on disk.
        let brokenFolder = archive.directory(for: UUID())
        try FileManager.default.createDirectory(at: brokenFolder, withIntermediateDirectories: true)
        try Data("{corrupt".utf8).write(to: brokenFolder.appendingPathComponent("note.json"))
        board.setString("Przed", forType: .string)
        try await shelf.copy(user1, to: board, verifyCurrent: true)
        XCTAssertEqual(board.string(forType: .string), "Użytkownik 1")

        board.setString("Zachowaj", forType: .string)
        var tamperedUser = user1
        tamperedUser.caption = "Podmieniony użytkownik"
        try JSONEncoder().encode(tamperedUser).write(
            to: archive.directory(for: user1.id).appendingPathComponent("note.json"), options: .atomic
        )
        do {
            try await shelf.copy(user1, to: board, verifyCurrent: true)
            XCTFail("tampered target note must abort manual copy")
        } catch NoteError.unreadable {}
        XCTAssertEqual(board.string(forType: .string), "Zachowaj")

        // 5. Permission check inside the `NoteArchive` actor stops `list`, `get`, and `verify` when revoked.
        let listDenied = await uniqueArchive.listForMCP(checkPermit: { false })
        XCTAssertEqual(listDenied, .failure(.cancelled))
        let getDenied = await uniqueArchive.getForMCP(id: uniqueUser.id, checkPermit: { false })
        XCTAssertEqual(getDenied, .failure(.cancelled))
        let savedForVerify = await uniqueArchive.addAgentTextForMCP(text: "Do sprawdzenia", author: "Alfa", checkPermit: { true })
        guard case .success(let saved) = savedForVerify else { return XCTFail("expected success") }
        let verifyDenied = await uniqueArchive.verifyAgentEntriesForMCP(ids: [saved.id], expectedDigests: [saved.id: saved.digest], checkPermit: { false })
        XCTAssertFalse(verifyDenied)
        let verifyMissingDigest = await uniqueArchive.verifyAgentEntriesForMCP(ids: [saved.id], expectedDigests: [:], checkPermit: { true })
        XCTAssertFalse(verifyMissingDigest)
        let verifyAllowed = await uniqueArchive.verifyAgentEntriesForMCP(ids: [saved.id], expectedDigests: [saved.id: saved.digest], checkPermit: { true })
        XCTAssertTrue(verifyAllowed)
        _ = agent1

        // 6. With only agent entries, `.show` falls back to selecting A1.
        let onlyAgentRoot = root.appendingPathComponent("only-agent", isDirectory: true)
        let onlyAgentArchive = makeArchive(root: onlyAgentRoot)
        let onlyA1 = try await onlyAgentArchive.saveAgentText(text: "Jedyny agent", author: "Alfa")
        let onlyAgentShelf = NoteShelf(archive: onlyAgentArchive, studioMode: studio, offscreen: true, pasteboard: board) { _ in .init() }
        _ = try await onlyAgentShelf.perform(.show)
        defer { onlyAgentShelf.closeWindowForTesting() }
        XCTAssertEqual(onlyAgentShelf.selectedID, onlyA1.id)
    }

    // MARK: UI, PL/EN, DESIGN looks, keyboard, accessibility and capture protection

    func testShelfShowsAgentGroupInBothLanguagesAndLooksAtMinimumSizeWithCaptureHidden() async throws {
        let notesRoot = root.appendingPathComponent("ui", isDirectory: true)
        let archive = makeArchive(root: notesRoot)
        let base = Date(timeIntervalSince1970: 1_760_000_000)
        try await archive.save(ClipNote(created: base.addingTimeInterval(20), kind: .text, source: "Safari", caption: "Notatka własna"))
        _ = try await archive.saveAgentText(text: "Tytuł filmu o Hyperglide", author: "T3 Code")
        _ = try await archive.saveAgentText(text: "hyperglide, macos, skille", author: "Klient testowy")

        let renders = ProcessInfo.processInfo.environment["HG_RENDERS"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        if let renders { try FileManager.default.createDirectory(at: renders, withIntermediateDirectories: true) }

        AccessibleTexts.enable(true)
        let minSize = NoteShelfView.minimumContentSize

        for (lang, code) in [(InterfaceLanguage.polish, "pl"), (InterfaceLanguage.english, "en")] {
            AppLocalization.shared.setSelection(lang, preferredLanguages: ["en-US"])
            let l10n = AppLocalization.shared
            let domain = "hg20.ui.\(code).\(UUID().uuidString)"
            let defaults = try XCTUnwrap(InMemoryDefaults(suiteName: domain))
            defer { defaults.removePersistentDomain(forName: domain) }
            let studio = GlideStudioMode(defaults: defaults)
            let shelf = NoteShelf(archive: archive, studioMode: studio, offscreen: true) { _ in .init() }
            try await shelf.reload()

            // Open offscreen window through the real path and verify `sharingType == .none`.
            _ = try await shelf.perform(.show)
            XCTAssertEqual(shelf.windowSharingTypeForTesting, NSWindow.SharingType.none, "Shelf must ask macOS to hide from recordings")
            shelf.closeWindowForTesting()
            // Closing the Shelf clears `notes`; reload before inspecting the rendered views.
            try await shelf.reload()

            // Verify numbering & keyboard walk across both groups.
            XCTAssertEqual(shelf.visibleRows.map(\.position), [1])
            XCTAssertEqual(shelf.agentRows.map(\.agentNumber), [1, 2])
            shelf.selectedID = shelf.visibleRows.first?.note.id
            let second = shelf.moveSelection(by: 1, extending: false)
            XCTAssertEqual(second, shelf.agentRows.first?.note.id)
            shelf.selectedID = shelf.agentRows.first?.note.id

            // Search matches author and A2 badge.
            shelf.query = "A2"
            XCTAssertTrue(shelf.visibleRows.isEmpty)
            XCTAssertEqual(shelf.agentRows.map(\.agentNumber), [2])
            shelf.query = ""
            shelf.selectedID = shelf.agentRows.first?.note.id

            let looks: [(String, AppearanceStyle)] = {
                var styles: [(String, AppearanceStyle)] = []
                for (name, palette) in [("hyperglide", AppearanceStyle.Palette.logo), ("lime", .lime), ("graphite", .graphite)] {
                    var s = AppearanceStyle()
                    s.palette = palette
                    styles.append((name, s))
                }
                var custom = AppearanceStyle()
                custom.palette = .custom
                custom.customHex = "#ffff00"
                styles.append(("ffff00", custom))
                return styles
            }()

            for (lookName, style) in looks {
                AppearanceStore.shared.set(style)
                let host = NSHostingView(rootView: NoteShelfView(shelf: shelf))
                host.sizingOptions = [.minSize]
                host.frame = NSRect(origin: .zero, size: minSize)
                let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: true)
                window.isReleasedWhenClosed = false
                window.appearance = NSAppearance(named: .darkAqua)
                window.backgroundColor = SettingsTheme.nsCanvas
                window.sharingType = .none
                window.alphaValue = 0
                window.ignoresMouseEvents = true
                window.contentView = host
                window.orderFrontRegardless()
                defer { window.close() }
                try await Task.sleep(for: .milliseconds(80))
                host.layoutSubtreeIfNeeded()

                let texts = AccessibleTexts.all(in: window)
                XCTAssertTrue(texts.contains { $0.contains(l10n.tr("notes.agent.group")) }, "\(code)/\(lookName): \(texts)")
                XCTAssertTrue(texts.contains { $0.contains("A1") }, "\(code)/\(lookName)")
                XCTAssertTrue(texts.contains { $0.contains("A2") }, "\(code)/\(lookName)")
                XCTAssertTrue(texts.contains { $0.contains("T3 Code") }, "\(code)/\(lookName)")
                XCTAssertTrue(texts.contains { $0.contains("Klient testowy") }, "\(code)/\(lookName)")
                XCTAssertTrue(texts.contains { $0.contains(l10n.format("notes.row.position_text", "1", "1")) }, "\(code)/\(lookName)")
                XCTAssertFalse(texts.contains(l10n.tr("notes.detail.edit_help")), "agent entries must not expose Edit")

                if let renders {
                    let url = renders.appendingPathComponent("shelf-agents-\(code)-\(lookName).png")
                    XCTAssertTrue(window.uiDebugSnapshot(to: url).hasPrefix("window "))
                    XCTAssertGreaterThan(try Data(contentsOf: url).count, 5_000)
                }
            }
        }
    }
}

private extension MCPJSON {
    var firstString: String? {
        guard case .array(let items) = self else { return nil }
        return items.first?.string
    }
}
