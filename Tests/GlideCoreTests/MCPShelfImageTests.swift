import CryptoKit
import Foundation
import os
import XCTest
@testable import GlideCore

/// Keeps what it is given. Whether the bytes are an image is up to the app's own store.
private final class ImageStore: MCPShelfStore, @unchecked Sendable {
    private let lock = NSLock()
    private var kept: [(id: UUID, data: Data)] = []
    /// Before the commit, and after it.
    var beforeSave: (() -> Void)?
    var afterSave: (() -> Void)?
    var preview = Data([0xFF, 0xD8, 0xFF])

    var images: [(id: UUID, data: Data)] { lock.withLock { kept } }
    func delete(_ id: UUID) { lock.withLock { kept.removeAll { $0.id == id } } }

    func listForMCP(checkPermit: @escaping @Sendable () -> Bool) async -> Result<MCPShelfList, MCPShelfError> {
        .success(MCPShelfList(entries: [], agentCount: images.count, agentLimit: 200, agentBytes: 0, agentBytesLimit: 1))
    }

    func getForMCP(id: UUID, checkPermit: @escaping @Sendable () -> Bool) async -> Result<MCPShelfEntry, MCPShelfError> {
        guard images.contains(where: { $0.id == id }) else { return .failure(.notFound) }
        return .success(MCPShelfEntry(id: id, isFromAgent: true, type: "image", author: "A", position: nil, typePosition: nil, agentNumber: 1,
                                      created: Date(), byteSize: 3, hasImage: true, preview: preview,
                                      original: MCPShelfOriginal(format: "png", width: 4000, height: 3000, byteSize: 3)))
    }

    func addAgentTextForMCP(text: String, author: String?, checkPermit: @escaping @Sendable () -> Bool) async -> Result<MCPShelfSaved, MCPShelfError> {
        checkPermit() ? .success(MCPShelfSaved(id: UUID(), digest: SHA256.hash(data: Data(text.utf8)))) : .failure(.cancelled)
    }

    func addAgentImageForMCP(_ data: Data, author: String?, checkPermit: @escaping @Sendable () -> Bool) async -> Result<MCPShelfSaved, MCPShelfError> {
        beforeSave?()
        guard checkPermit() else { return .failure(.cancelled) }
        let id = UUID()
        lock.withLock { kept.append((id, data)) }
        afterSave?()
        return .success(MCPShelfSaved(id: id, digest: SHA256.hash(data: data)))
    }

    func verifyAgentEntriesForMCP(ids: [UUID], expectedDigests: [UUID: SHA256.Digest], checkPermit: @escaping @Sendable () -> Bool) async -> Bool {
        ids.allSatisfy { id in images.contains { $0.id == id && SHA256.hash(data: $0.data) == expectedDigests[id] } }
    }
}

/// Images over MCP with the real helper as its own process: the folder, the file and what a repeated request means.
final class MCPShelfImageTests: MCPTestCase {
    private var store: ImageStore!
    private var access: MCPAccess!
    private var server: MCPServer!
    private let card = OSAllocatedUnfairLock<MCPPairingCard?>(initialState: nil)
    private var shared: URL { root.appending(path: "obrazy", directoryHint: .isDirectory) }

    override func setUpWithError() throws {
        try super.setUpWithError()
        try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: true)
        store = ImageStore()
        access = MCPAccess(storage: MCPTestStorage())
        server = MCPServer(directory: directory, access: access, trust: MCPPeerTrust(requirement: nil), shelf: store, skills: ControlledSkillStore()) {
            [card] shown in card.withLock { $0 = shown }
        }
        try server.start()
    }

    override func tearDownWithError() throws {
        server.stop()
        try super.tearDownWithError()
    }

    private func folder(_ url: URL? = nil) throws -> MCPFolder {
        try MCPFolder.choose(url ?? shared, home: root.appending(path: "home"), data: root.appending(path: "data"))
    }

    /// Paired with the Shelf; `connection` tells this client from the others in `access`.
    private func paired(_ name: String, era: MCPTestClient.Era = .initialize) throws -> (client: MCPTestClient, session: String, id: MCPConnection.ID) {
        let client = try MCPTestClient(directory, name: name, connection: name, era: era)
        let code = client.pairStatus().code
        XCTAssertTrue(eventually { self.card.withLock { $0?.code } == code })
        XCTAssertTrue(server.answer(try XCTUnwrap(card.withLock { $0?.id }), approve: true, grants: [.shelf]))
        return (client, client.pairStatus().session, try XCTUnwrap(access.connections.first { $0.name == name }?.id))
    }

    private func add(_ session: String, _ key: String, _ file: String) -> [String: MCPJSON] {
        ["session": .string(session), "request_key": .string(key), "file": .string(file)]
    }

    private func write(_ name: String, _ text: String) throws { try Data(text.utf8).write(to: shared.appending(path: name)) }

    private func ids(_ answer: MCPTestClient.Answer) -> [String] {
        guard case .array(let ids)? = answer.body["result_ids"] else { return [] }
        return ids.compactMap(\.string)
    }

    func testT3SessionsShareTheApprovedFolderAndLoseItTogether() throws {
        let made = try XCTUnwrap(access.addPermanent(name: "T3 Code"))
        let first = try MCPTestClient(directory, connection: made.id.uuidString, secret: made.secret)
        defer { first.close() }
        let code = try XCTUnwrap(first.pairStatus().code)
        XCTAssertTrue(eventually { self.card.withLock { $0?.code } == code })
        XCTAssertTrue(server.answer(try XCTUnwrap(card.withLock { $0?.id }), approve: true, grants: [.shelf]))
        let second = try MCPTestClient(directory, connection: made.id.uuidString, secret: made.secret)
        defer { second.close() }
        let shared = try folder()
        XCTAssertTrue(access.share(shared, with: .permanent(made.id)))
        try write("a.png", "obraz")
        let firstSession = first.pairStatus().session
        let added = first.call("shelf_add", add(firstSession, "k", "a.png"))
        let entry = try XCTUnwrap(ids(added).first)
        store.preview = Data(repeating: 7, count: MCPShelfLimits.maxPreviewBytes)
        XCTAssertNotEqual(second.pairStatus().session, firstSession)
        XCTAssertEqual(second.call("shelf_list").body["folder"], .string(shared.path))
        XCTAssertEqual(second.call("shelf_get", ["id": .string(entry)]).image, store.preview)
        XCTAssertEqual(access.connections.first?.liveChannels, 2)
        XCTAssertTrue(access.set(.shelf, false, for: .permanent(made.id)))
        for client in [first, second] {
            XCTAssertEqual(client.call("shelf_list").code, "permission_required")
            XCTAssertEqual(client.call("shelf_get", ["id": .string(entry)]).code, "permission_required")
        }
        XCTAssertNil(access.connections.first?.folder)
    }

    func testOnlyTheConnectionWithAFolderLearnsItsPathAndCanImport() throws {
        for era in MCPTestClient.Era.allCases {
            try write("a.png", "obraz")
            let (alpha, alphaSession, alphaID) = try paired("Alfa \(era)", era: era)
            let (beta, betaSession, _) = try paired("Beta \(era)", era: era)
            defer { alpha.close(); beta.close() }
            let before = store.images.count
            for (client, session) in [(alpha, alphaSession), (beta, betaSession)] {
                let list = client.call("shelf_list")
                XCTAssertEqual(list.body["folder"], .null)
                XCTAssertEqual(list.body["folder_status"], .string("none"))
                XCTAssertEqual(client.call("shelf_add", add(session, "bez", "a.png")).code, "folder_not_shared")
            }
            let folder = try folder()
            XCTAssertTrue(access.share(folder, with: alphaID))
            let list = alpha.call("shelf_list")
            XCTAssertEqual(list.body["folder"], .string(folder.path))
            XCTAssertEqual(list.body["folder_status"], .string("ready"))
            XCTAssertEqual(beta.call("shelf_list").body["folder"], .null, "the other connection learns nothing")
            XCTAssertEqual(beta.call("shelf_add", add(betaSession, "b", "a.png")).code, "folder_not_shared")
            XCTAssertEqual(store.images.count, before)
            // A key that did nothing is still free.
            XCTAssertEqual(alpha.call("shelf_add", add(alphaSession, "bez", "a.png")).state, "done")
            XCTAssertEqual(store.images.last?.data, Data("obraz".utf8))
            XCTAssertEqual(try Data(contentsOf: shared.appending(path: "a.png")), Data("obraz".utf8), "the source stays")

            // The path is only in `folder`, never in an error.
            for name in ["brak.png", "../a.png", shared.path + "/a.png"] {
                let refused = alpha.call("shelf_add", add(alphaSession, name, name))
                XCTAssertEqual(refused.code, name == "brak.png" ? "file_not_found" : "file_refused")
                XCTAssertFalse("\(refused.body)".contains(shared.path))
            }
            XCTAssertTrue(access.set(.shelf, false, for: alphaID))
            XCTAssertEqual(alpha.call("shelf_list").code, "permission_required")
            XCTAssertTrue(access.set(.shelf, true, for: alphaID))
            XCTAssertEqual(alpha.call("shelf_list").body["folder"], .null, "not shared again by itself")
        }
    }

    func testAFolderThatWasReplacedIsNeitherToldNorRead() throws {
        try write("a.png", "obraz")
        let (client, session, id) = try paired("Alfa")
        defer { client.close() }
        XCTAssertTrue(access.share(try folder(), with: id))
        try FileManager.default.moveItem(at: shared, to: root.appending(path: "stary"))
        try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: true)
        try write("a.png", "obcy")
        let list = client.call("shelf_list")
        XCTAssertEqual(list.body["folder"], .null)
        XCTAssertEqual(list.body["folder_status"], .string("unavailable"))
        XCTAssertEqual(client.call("shelf_add", add(session, "k", "a.png")).code, "folder_unavailable")
        XCTAssertTrue(store.images.isEmpty)
        XCTAssertTrue(access.share(try folder(), with: id), "approved anew")
        XCTAssertEqual(client.call("shelf_add", add(session, "k", "a.png")).state, "done")
        XCTAssertEqual(store.images.map(\.data), [Data("obcy".utf8)])
    }

    func testARepeatedRequestIsTheSameOnlyWithTheSameBytes() throws {
        try write("a.png", "obraz")
        try write("b.png", "obraz")
        let (client, session, id) = try paired("Alfa")
        defer { client.close() }
        XCTAssertTrue(access.share(try folder(), with: id))

        let calls = (0..<4).map { _ in client.sendCall("shelf_add", add(session, "k1", "a.png")) }
        let answers = calls.map { client.answer(to: $0) }
        XCTAssertEqual(Set(answers.map { $0.body["request_id"]?.string }).count, 1, "parallel duplicates")
        XCTAssertEqual(store.images.count, 1)

        // The answer is lost. The same bytes under another key and name are another entry, and each key keeps its own.
        client.cancel(client.sendCall("shelf_add", add(session, "k2", "b.png")))
        XCTAssertTrue(eventually { self.store.images.count == 2 })
        let first = client.call("shelf_add", add(session, "k1", "a.png")), second = client.call("shelf_add", add(session, "k2", "b.png"))
        XCTAssertEqual(ids(first), [store.images[0].id.uuidString.lowercased()])
        XCTAssertEqual(ids(second), [store.images[1].id.uuidString.lowercased()])

        // Other bytes of the same length under the same name, another name, text instead of a file.
        try write("a.png", "OBRAZ")
        XCTAssertEqual(client.call("shelf_add", add(session, "k1", "a.png")).code, "request_conflict")
        XCTAssertEqual(client.call("shelf_add", add(session, "k1", "b.png")).code, "request_conflict")
        XCTAssertEqual(client.call("shelf_add", add(session, "k1", "brak.png")).code, "request_conflict")
        XCTAssertEqual(client.call("shelf_add", ["session": .string(session), "request_key": .string("k1"), "text": .string("a")]).code, "request_conflict")
        // Without the file nobody can tell.
        try FileManager.default.removeItem(at: shared.appending(path: "a.png"))
        XCTAssertEqual(client.call("shelf_add", add(session, "k1", "a.png")).code, "unavailable")
        try write("a.png", "obraz")
        XCTAssertEqual(ids(client.call("shelf_add", add(session, "k1", "a.png"))), ids(first), "the original again")

        // Deleted from the Shelf: not added again.
        store.delete(store.images[0].id)
        XCTAssertEqual(client.call("shelf_add", add(session, "k1", "a.png")).code, "unavailable")
        XCTAssertEqual(client.call("request_status", ["request_id": first.body["request_id"] ?? .null]).code, "unavailable")
        XCTAssertEqual(store.images.count, 1)

        for wrong in [["file": MCPJSON.string("a.png"), "text": .string("x")], ["file": .null], ["file": .int(1)],
                      ["file": .string("a.png"), "author": .string("ja")], [:]] {
            let arguments = wrong.merging(["session": .string(session), "request_key": .string("zle")]) { $1 }
            XCTAssertTrue(["invalid_arguments", "request_conflict"].contains(client.call("shelf_add", arguments).code), "\(wrong)")
        }
        XCTAssertEqual(client.call("shelf_add", add("obca", "k9", "a.png")).code, "session_mismatch")
        XCTAssertEqual(store.images.count, 1)
    }

    func testTakingBackTheFolderOrTheConnectionStopsTheImport() throws {
        try write("a.png", "obraz")
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        store.beforeSave = { entered.signal(); release.wait() }
        for (index, end) in ["folder", "shelf", "disconnect", "close"].enumerated() {
            let (client, session, id) = try paired("Alfa \(index)")
            XCTAssertTrue(access.share(try folder(), with: id))
            let call = client.sendCall("shelf_add", add(session, "k", "a.png"))
            XCTAssertEqual(entered.wait(timeout: .now() + 5), .success, end)
            switch end {
            case "folder": XCTAssertTrue(access.stopSharingFolder(with: id))
            case "shelf": XCTAssertTrue(access.set(.shelf, false, for: id))
            case "disconnect": XCTAssertTrue(access.disconnect(id))
            default:
                client.kill()
                XCTAssertTrue(eventually { !self.access.connections.contains { $0.id == id } })
            }
            if end != "close" {
                let codes = ["folder": "folder_unavailable", "shelf": "permission_required", "disconnect": "pairing_required"]
                XCTAssertEqual(client.answer(to: call).code, codes[end])
                // What needs no folder goes on without it.
                let text = client.call("shelf_add", ["session": .string(session), "request_key": .string("t"), "text": .string("x")])
                XCTAssertEqual(text.state == "done", end == "folder")
                release.signal()
                client.close()
            } else {
                release.signal()
            }
            Thread.sleep(forTimeInterval: 0.05)
            XCTAssertTrue(store.images.isEmpty, end)
        }
        // Too late to stop: the entry is there, and its state says so once the Shelf may be asked again.
        store.beforeSave = nil
        store.afterSave = { entered.signal(); release.wait() }
        let (client, session, id) = try paired("Alfa późno")
        defer { client.close() }
        XCTAssertTrue(access.share(try folder(), with: id))
        let call = client.sendCall("shelf_add", add(session, "k", "a.png"))
        XCTAssertEqual(entered.wait(timeout: .now() + 5), .success)
        XCTAssertTrue(access.stopSharingFolder(with: id))
        release.signal()
        XCTAssertEqual(client.answer(to: call).code, "folder_unavailable")
        XCTAssertEqual(store.images.count, 1)
        store.afterSave = nil
        XCTAssertTrue(access.share(try folder(), with: id))
        XCTAssertEqual(ids(client.call("shelf_add", add(session, "k", "a.png"))), [store.images[0].id.uuidString.lowercased()])
    }

    func testSlowPreviewReaderKeepsItsPairingAndOtherClientsCanWork() throws {
        try write("a.png", "obraz")
        let (client, session, id) = try paired("Alfa")
        defer { client.close() }
        let other = try paired("Beta")
        defer { other.client.close() }
        XCTAssertTrue(access.share(try folder(), with: id))
        let entry = try XCTUnwrap(ids(client.call("shelf_add", add(session, "k", "a.png"))).first)
        store.preview = Data(repeating: 7, count: MCPShelfLimits.maxPreviewBytes)
        client.pauseReading(true)
        let calls = (0..<8).map { _ in client.sendCall("shelf_get", ["id": .string(entry)]) }
        Thread.sleep(forTimeInterval: 0.4)
        XCTAssertEqual(other.client.pairStatus().session, other.session)
        client.pauseReading(false)
        for id in calls {
            let reply = client.answer(to: id)
            XCTAssertTrue(reply.image == store.preview || reply.code == "too_many_requests", reply.code ?? "missing image")
        }
        XCTAssertEqual(client.pairStatus().session, session)
    }

    func testThePreviewArrivesAsAnImageAndTheToolsSayWhatTheyTake() throws {
        for era in MCPTestClient.Era.allCases {
            try write("a.png", "obraz")
            let (client, session, id) = try paired("Alfa \(era)", era: era)
            defer { client.close() }
            XCTAssertTrue(access.share(try folder(), with: id))
            let added = client.call("shelf_add", add(session, "k", "a.png"))
            // The largest one allowed, several at once, together with everything around them.
            store.preview = Data([0xFF, 0xD8, 0xFF]) + Data((3..<MCPShelfLimits.maxPreviewBytes).map { UInt8(truncatingIfNeeded: $0 &* 131) })
            let calls = (0..<3).map { _ in client.sendCall("shelf_get", ["id": .string(ids(added)[0])]) }
            for call in calls {
                let got = client.answer(to: call)
                XCTAssertFalse(got.isError)
                XCTAssertEqual(got.image, store.preview)
                XCTAssertNil(got.body["data"])
                XCTAssertEqual(got.body["original"]?["width"], .int(4000))
                XCTAssertEqual(got.body["original"]?["format"], .string("png"))
            }
            XCTAssertEqual(client.pairStatus().state, "paired")

            guard case .array(let tools)? = client.request("tools/list")["result"]?["tools"] else { return XCTFail("no tools") }
            let schema = tools.first { $0["name"]?.string == "shelf_add" }?["inputSchema"]
            XCTAssertNotNil(schema?["properties"]?["file"])
            XCTAssertNotNil(schema?["properties"]?["text"])
            XCTAssertEqual(schema?["required"], .array([.string("session"), .string("request_key")]))
        }
    }
}
