import CryptoKit
import os
import Foundation
import XCTest
@testable import GlideCore

/// In-memory controlled `MCPShelfStore` for verifying `MCPShelfTools` + `MCPServer` + real `hyperglide-mcp` processes.
final class ControlledShelfStore: MCPShelfStore, @unchecked Sendable {
    struct StoredEntry {
        let id: UUID
        let isFromAgent: Bool
        let type: String
        var author: String?
        let source: String?
        let agentNumber: Int?
        let created: Date
        var text: String
        var exists = true
        var corrupt = false

        var digest: SHA256.Digest {
            SHA256.hash(data: Data("\(id.uuidString)\n\(author ?? "")\n\(text)".utf8))
        }
    }

    private let lock = NSLock()
    private var entries: [StoredEntry] = []
    private var nextAgentNumber = 1
    var maxEntries = MCPShelfLimits.maxAgentEntries
    var maxBytes = MCPShelfLimits.maxAgentGroupBytes
    var simulatedUsedBytes: Int64 = 0
    var failFull = false
    var addCalls = 0
    var listCalls = 0
    var getCalls = 0
    var verifyCalls = 0
    var beforeList: (() -> Void)?
    var beforeGet: (() -> Void)?
    var beforeAddCommit: (() -> Void)?
    var afterAddCommit: ((UUID) -> Void)?
    var beforeVerify: (() -> Void)?

    func addUserText(_ text: String, source: String = "Notes") -> UUID {
        let id = UUID()
        lock.withLock {
            entries.append(StoredEntry(id: id, isFromAgent: false, type: "text", author: nil, source: source,
                                       agentNumber: nil, created: Date(), text: text))
        }
        return id
    }

    func delete(_ id: UUID) {
        lock.withLock {
            if let idx = entries.firstIndex(where: { $0.id == id }) { entries[idx].exists = false }
        }
    }

    func markCorrupt(_ id: UUID) {
        lock.withLock {
            if let idx = entries.firstIndex(where: { $0.id == id }) { entries[idx].corrupt = true }
        }
    }

    func replaceValidEntry(_ id: UUID, text: String, author: String? = nil) {
        lock.withLock {
            if let idx = entries.firstIndex(where: { $0.id == id }) {
                entries[idx].text = text
                if let author { entries[idx].author = author }
            }
        }
    }

    func agentEntries() -> [StoredEntry] {
        lock.withLock { entries.filter { $0.isFromAgent && $0.exists } }
    }

    func listForMCP(checkPermit: @escaping @Sendable () -> Bool) async -> Result<MCPShelfList, MCPShelfError> {
        let hook = lock.withLock { () -> (() -> Void)? in
            listCalls += 1
            return beforeList
        }
        hook?()
        guard checkPermit() else { return .failure(.cancelled) }
        return lock.withLock {
            let live = entries.filter(\.exists)
            var userPos = 0
            let mapped = live.map { item -> MCPShelfEntry in
                if !item.isFromAgent { userPos += 1 }
                return MCPShelfEntry(
                    id: item.id, isFromAgent: item.isFromAgent, type: item.type,
                    author: item.author,
                    position: item.isFromAgent ? nil : userPos,
                    typePosition: item.isFromAgent ? nil : userPos,
                    agentNumber: item.agentNumber, created: item.created,
                    byteSize: item.text.utf8.count
                )
            }
            let agents = live.filter(\.isFromAgent)
            let bytes = simulatedUsedBytes + agents.reduce(Int64(0)) { $0 + Int64($1.text.utf8.count) }
            return .success(MCPShelfList(entries: mapped, agentCount: agents.count, agentLimit: maxEntries,
                                         agentBytes: bytes, agentBytesLimit: maxBytes))
        }
    }

    func getForMCP(id: UUID, checkPermit: @escaping @Sendable () -> Bool) async -> Result<MCPShelfEntry, MCPShelfError> {
        let hook = lock.withLock { () -> (() -> Void)? in
            getCalls += 1
            return beforeGet
        }
        hook?()
        guard checkPermit() else { return .failure(.cancelled) }
        return lock.withLock {
            guard let item = entries.first(where: { $0.id == id && $0.exists }) else { return .failure(.notFound) }
            guard !item.corrupt else { return .failure(.unavailable) }
            return .success(MCPShelfEntry(
                id: item.id, isFromAgent: item.isFromAgent, type: item.type,
                author: item.author,
                position: nil, typePosition: nil, agentNumber: item.agentNumber,
                created: item.created, byteSize: item.text.utf8.count,
                text: item.text
            ))
        }
    }

    func addAgentTextForMCP(text: String, author: String?,
                            checkPermit: @escaping @Sendable () -> Bool) async -> Result<MCPShelfSaved, MCPShelfError> {
        let before = lock.withLock { () -> (() -> Void)? in
            addCalls += 1
            return beforeAddCommit
        }
        before?()
        guard checkPermit() else { return .failure(.cancelled) }
        let result: Result<MCPShelfSaved, MCPShelfError> = lock.withLock {
            if failFull { return .failure(.shelfFull) }
            let agents = entries.filter { $0.isFromAgent && $0.exists }
            guard agents.count < maxEntries else { return .failure(.shelfFull) }
            let used = simulatedUsedBytes + agents.reduce(Int64(0)) { $0 + Int64($1.text.utf8.count) }
            guard Int64(text.utf8.count) <= maxBytes - used else { return .failure(.shelfFull) }
            let id = UUID()
            let num = nextAgentNumber
            nextAgentNumber += 1
            let entry = StoredEntry(id: id, isFromAgent: true, type: "text", author: author, source: nil,
                                    agentNumber: num, created: Date(), text: text)
            entries.append(entry)
            return .success(MCPShelfSaved(id: id, digest: entry.digest))
        }
        if case .success(let saved) = result {
            let after = lock.withLock { afterAddCommit }
            after?(saved.id)
        }
        return result
    }

    func addAgentImageForMCP(_ data: Data, author: String?,
                             checkPermit: @escaping @Sendable () -> Bool) async -> Result<MCPShelfSaved, MCPShelfError> {
        .failure(.unavailable)
    }
    func verifyAgentEntriesForMCP(ids: [UUID], expectedDigests: [UUID: SHA256.Digest],
                                  checkPermit: @escaping @Sendable () -> Bool) async -> Bool {
        let hook = lock.withLock { () -> (() -> Void)? in
            verifyCalls += 1
            return beforeVerify
        }
        hook?()
        guard checkPermit(), !ids.isEmpty else { return false }
        return lock.withLock {
            ids.allSatisfy { id in
                guard let expected = expectedDigests[id],
                      let entry = entries.first(where: { $0.id == id && $0.exists && !$0.corrupt && $0.isFromAgent }) else {
                    return false
                }
                return entry.digest == expected
            }
        }
    }
}

final class MCPShelfToolsTests: MCPTestCase {
    private func makeServer(store: MCPShelfStore, storage: MCPTestStorage = MCPTestStorage())
        throws -> (MCPAccess, MCPServer, () -> MCPPairingCard?) {
        let current = OSAllocatedUnfairLock<MCPPairingCard?>(initialState: nil)
        let access = MCPAccess(storage: storage)
        let server = MCPServer(
            directory: directory, access: access, trust: MCPPeerTrust(requirement: nil),
            version: MCPBridge.version, tools: MCPShelfTools.make(store: store),
            clock: MCPClock.now, makeCode: MCPPairing.randomCode, cardLifetime: MCPPairing.cardLifetime
        ) { card in
            current.withLock { $0 = card }
        }
        try server.start()
        return (access, server, { current.withLock { $0 } })
    }

    @discardableResult
    private func pair(_ client: MCPTestClient, server: MCPServer, card: () -> MCPPairingCard?,
                      approve: Bool = true, grants: Set<MCPGrant>) -> MCPTestClient.Answer {
        let status = client.pairStatus()
        XCTAssertEqual(status.state, "waiting")
        XCTAssertTrue(eventually { card()?.code == status.code })
        if let shown = card() { XCTAssertTrue(server.answer(shown.id, approve: approve, grants: grants)) }
        return client.pairStatus()
    }

    private func connection(_ access: MCPAccess, grants: Set<MCPGrant>) throws -> MCPConnection.ID {
        try XCTUnwrap(access.connections.first { $0.isApproved && $0.grants == grants }?.id)
    }

    func testTwoClientsOnlyShelfPermissionCanListGetAndAddWithAuthorFromConnection() throws {
        for era in MCPTestClient.Era.allCases {
            let store = ControlledShelfStore()
            let userID = store.addUserText("Notatka użytkownika")
            let (_, server, card) = try makeServer(store: store)
            defer { server.stop() }

            let allowed = try MCPTestClient(directory, name: "Agent Alfa", connection: "id-a", era: era)
            let denied = try MCPTestClient(directory, name: "Agent Beta", connection: "id-b", era: era)
            defer { allowed.close(); denied.close() }

            let sAllowed = pair(allowed, server: server, card: card, grants: [.shelf])
            let sDenied = pair(denied, server: server, card: card, grants: [.skills])

            // Denied client learns nothing and triggers zero store calls.
            for (tool, args) in [
                ("shelf_list", [String: MCPJSON]()),
                ("shelf_get", ["id": .string(userID.uuidString)]),
                ("shelf_add", ["session": .string(sDenied.session), "request_key": .string("k1"), "text": .string("forbidden")]),
            ] {
                let res = denied.call(tool, args)
                XCTAssertEqual(res.code, "permission_required", "\(tool) \(era)")
                XCTAssertFalse(String(describing: res.body).contains("Notatka"))
            }
            XCTAssertEqual(store.listCalls, 0)
            XCTAssertEqual(store.getCalls, 0)
            XCTAssertEqual(store.addCalls, 0)

            // Spoofing author via arguments is rejected.
            let spoof = allowed.call("shelf_add", [
                "session": .string(sAllowed.session), "request_key": .string("spoof"),
                "text": .string("hello"), "author": .string("Fake Author"),
            ])
            XCTAssertEqual(spoof.code, "invalid_arguments")
            XCTAssertTrue(store.agentEntries().isEmpty)

            // Valid add captures author from the connection.
            let added = allowed.call("shelf_add", [
                "session": .string(sAllowed.session), "request_key": .string("a1"), "text": .string("Tytuł odcinka"),
            ])
            XCTAssertEqual(added.state, "done")
            let createdID = try XCTUnwrap(added.body["result_ids"]?.stringArray?.first)
            XCTAssertNotNil(UUID(uuidString: createdID))

            // `shelf_list` reports user and agent entries with folder_status = none and no text body.
            let list = allowed.call("shelf_list")
            XCTAssertFalse(list.isError)
            XCTAssertEqual(list.body["folder"], .null)
            XCTAssertEqual(list.body["folder_status"], .string("none"))
            XCTAssertEqual(list.body["agent_count"], .int(1))
            guard case .array(let entries)? = list.body["entries"] else { return XCTFail("no entries") }
            XCTAssertEqual(entries.count, 2)
            let agentRow = try XCTUnwrap(entries.first { $0["group"]?.string == "agent" })
            XCTAssertEqual(agentRow["author"], .string("Agent Alfa"))
            XCTAssertEqual(agentRow["label"], .string("A1"))
            XCTAssertNil(agentRow["text"], "shelf_list must not include full bodies")
            XCTAssertNil(agentRow["title"], "shelf_list must not include body-derived titles")
            XCTAssertNil(agentRow["source"], "shelf_list must not include private sources")
            let userRow = try XCTUnwrap(entries.first { $0["group"]?.string == "user" })
            XCTAssertNil(userRow["title"], "shelf_list must not leak user entry titles")
            XCTAssertNil(userRow["source"], "shelf_list must not leak private user sources")
            XCTAssertEqual(list.body["next_cursor"], .null)

            // `shelf_get` returns exact body and author.
            let got = allowed.call("shelf_get", ["id": .string(createdID)])
            XCTAssertFalse(got.isError)
            XCTAssertEqual(got.body["text"], .string("Tytuł odcinka"))
            XCTAssertEqual(got.body["author"], .string("Agent Alfa"))

            // Unknown or malformed UUID.
            XCTAssertEqual(allowed.call("shelf_get", ["id": .string(UUID().uuidString)]).code, "entry_not_found")
            XCTAssertEqual(allowed.call("shelf_get", ["id": .string("not-a-uuid")]).code, "invalid_arguments")

            // Denied client still cannot probe existence of the newly created entry.
            XCTAssertEqual(denied.call("shelf_get", ["id": .string(createdID)]).code, "permission_required")
        }
    }

    func testTextSizeBoundariesEscapingAndEmptyRefusal() throws {
        let store = ControlledShelfStore()
        let (_, server, card) = try makeServer(store: store)
        defer { server.stop() }
        let client = try MCPTestClient(directory, name: "Size Client")
        defer { client.close() }
        let session = pair(client, server: server, card: card, grants: [.shelf])

        // Empty / whitespace refused.
        XCTAssertEqual(client.call("shelf_add", [
            "session": .string(session.session), "request_key": .string("empty"), "text": .string("   \n\t "),
        ]).code, "invalid_arguments")

        // Exact 64 KiB ASCII.
        let exactASCII = String(repeating: "a", count: MCPShelfLimits.maxTextBytes)
        let okASCII = client.call("shelf_add", [
            "session": .string(session.session), "request_key": .string("ok-ascii"), "text": .string(exactASCII),
        ])
        XCTAssertEqual(okASCII.state, "done")
        let asciiID = try XCTUnwrap(okASCII.body["result_ids"]?.stringArray?.first)
        XCTAssertEqual(client.call("shelf_get", ["id": .string(asciiID)]).body["text"], .string(exactASCII))

        // Exact 64 KiB multibyte UTF-8 ("ę" = 2 bytes).
        let exactUTF8 = String(repeating: "ę", count: MCPShelfLimits.maxTextBytes / 2)
        XCTAssertEqual(exactUTF8.utf8.count, 65_536)
        XCTAssertEqual(client.call("shelf_add", [
            "session": .string(session.session), "request_key": .string("ok-utf8"), "text": .string(exactUTF8),
        ]).state, "done")

        // 64 KiB + 1 byte refused.
        XCTAssertEqual(client.call("shelf_add", [
            "session": .string(session.session), "request_key": .string("too-big-ascii"), "text": .string(exactASCII + "x"),
        ]).code, "text_too_large")
        XCTAssertEqual(client.call("shelf_add", [
            "session": .string(session.session), "request_key": .string("too-big-utf8"), "text": .string(exactUTF8 + "z"),
        ]).code, "text_too_large")

        // 64 KiB of JSON-escaped control chars round-trips inside frameLimit.
        let escaped = String(repeating: "\u{1B}", count: MCPShelfLimits.maxTextBytes)
        let okEsc = client.call("shelf_add", [
            "session": .string(session.session), "request_key": .string("ok-esc"), "text": .string(escaped),
        ])
        XCTAssertEqual(okEsc.state, "done")
        let escID = try XCTUnwrap(okEsc.body["result_ids"]?.stringArray?.first)
        XCTAssertEqual(client.call("shelf_get", ["id": .string(escID)]).body["text"], .string(escaped))
        XCTAssertEqual(store.agentEntries().count, 3)
    }

    func testRetryConflictParallelLostAnswerDeletedAndUnverifiable() throws {
        let store = ControlledShelfStore()
        let (_, server, card) = try makeServer(store: store)
        defer { server.stop() }
        let client = try MCPTestClient(directory, name: "Retry Client")
        defer { client.close() }
        let session = pair(client, server: server, card: card, grants: [.shelf])

        func add(_ key: String, _ text: String) -> [String: MCPJSON] {
            ["session": .string(session.session), "request_key": .string(key), "text": .string(text)]
        }

        // 10 parallel duplicates -> one entry, same request_id & UUID.
        let calls = (0..<10).map { _ in client.sendCall("shelf_add", add("dup", "Wspólna treść")) }
        let answers = calls.map { client.answer(to: $0) }
        XCTAssertEqual(Set(answers.map { $0.body["request_id"]?.string ?? "" }).count, 1)
        let firstUUID = try XCTUnwrap(answers.compactMap { $0.body["result_ids"]?.stringArray?.first }.first)
        XCTAssertEqual(store.agentEntries().count, 1)
        XCTAssertEqual(store.addCalls, 1)

        // Repeat returns original UUID without adding again.
        let repeatRes = client.call("shelf_add", add("dup", "Wspólna treść"))
        XCTAssertEqual(repeatRes.state, "done")
        XCTAssertEqual(repeatRes.body["result_ids"], .array([.string(firstUUID)]))
        XCTAssertEqual(store.addCalls, 1)

        // Conflict on same key with different text or different tool.
        XCTAssertEqual(client.call("shelf_add", add("dup", "Inna treść")).code, "request_conflict")
        XCTAssertEqual(store.addCalls, 1)

        // Lost answer -> retry returns original UUID.
        let lost = client.sendCall("shelf_add", add("lost", "Po utracie"))
        client.cancel(lost)
        XCTAssertTrue(eventually { store.agentEntries().count == 2 })
        let recovered = client.call("shelf_add", add("lost", "Po utracie"))
        XCTAssertEqual(recovered.state, "done")
        let lostUUID = try XCTUnwrap(recovered.body["result_ids"]?.stringArray?.first)
        let lostReqID = try XCTUnwrap(recovered.body["request_id"]?.string)
        XCTAssertEqual(store.agentEntries().count, 2)

        // Delete entry before retry -> returns `unavailable` on BOTH retry and `request_status`, no re-creation!
        let parsedLost = try XCTUnwrap(UUID(uuidString: lostUUID))
        store.delete(parsedLost)
        let afterDelete = client.call("shelf_add", add("lost", "Po utracie"))
        XCTAssertTrue(afterDelete.isError)
        XCTAssertEqual(afterDelete.code, "unavailable")
        let statusAfterDelete = client.call("request_status", ["request_id": .string(lostReqID)])
        XCTAssertTrue(statusAfterDelete.isError)
        XCTAssertEqual(statusAfterDelete.code, "unavailable")
        XCTAssertEqual(store.agentEntries().count, 1, "must never recreate deleted entry")

        // Corrupt / unverifiable entry before retry -> `unavailable`, no re-creation!
        let parsedFirst = try XCTUnwrap(UUID(uuidString: firstUUID))
        store.markCorrupt(parsedFirst)
        XCTAssertEqual(client.call("shelf_add", add("dup", "Wspólna treść")).code, "unavailable")
        XCTAssertEqual(store.addCalls, 2)
    }

    func testCreatedDespiteCancellationReturnsDoneWithUUID() throws {
        let store = ControlledShelfStore()
        let (_, server, card) = try makeServer(store: store)
        defer { server.stop() }
        let client = try MCPTestClient(directory, name: "Cancel Client")
        defer { client.close() }
        let session = pair(client, server: server, card: card, grants: [.shelf])

        let entered = DispatchSemaphore(value: 0)
        let proceed = DispatchSemaphore(value: 0)
        store.beforeAddCommit = {
            entered.signal()
            proceed.wait()
        }
        // Cancel arrives right AFTER commit point inside the store — entry exists on disk!
        let args: [String: MCPJSON] = ["session": .string(session.session), "request_key": .string("race"), "text": .string("Powstało")]
        let callID = client.sendCall("shelf_add", args)
        XCTAssertEqual(entered.wait(timeout: .now() + 5), .success)
        let reqID = try XCTUnwrap(client.call("shelf_add", args).body["request_id"]?.string)
        // Simulate commit completing right before cancel takes effect (permit checked true before move, cancel arrives during return).
        let afterDone = DispatchSemaphore(value: 0)
        let releaseReturn = DispatchSemaphore(value: 0)
        store.afterAddCommit = { _ in
            afterDone.signal()
            releaseReturn.wait()
        }
        proceed.signal()
        XCTAssertEqual(afterDone.wait(timeout: .now() + 5), .success)
        let cancelling = client.call("request_cancel", [
            "session": .string(session.session), "request_id": .string(reqID), "request_key": .string("cancel-race"),
        ])
        XCTAssertEqual(cancelling.state, "running")
        XCTAssertEqual(cancelling.body["cancelling"], .bool(true))
        releaseReturn.signal()

        let finalReply = client.answer(to: callID)
        XCTAssertEqual(finalReply.state, "done", "committed entry must report done, never interrupted")
        let uuid = try XCTUnwrap(finalReply.body["result_ids"]?.stringArray?.first)
        XCTAssertEqual(store.agentEntries().map { $0.id.uuidString.lowercased() }, [uuid])
        let status = client.call("request_status", ["request_id": .string(reqID)])
        XCTAssertEqual(status.state, "done")
        XCTAssertEqual(status.body["result_ids"], .array([.string(uuid)]))
    }

    func testRevocationDuringReadAddAndVerifyWithholdsDataAndRestartRejectsOldSession() throws {
        let store = ControlledShelfStore()
        var (access, server, card) = try makeServer(store: store)
        let client = try MCPTestClient(directory, name: "Revoke Client")
        defer { client.close() }
        let oldSession = pair(client, server: server, card: card, grants: [.shelf])
        let conn = try connection(access, grants: [.shelf])

        store.beforeAddCommit = { [access] in _ = access.set(.shelf, false, for: conn) }
        let denied = client.call("shelf_add", [
            "session": .string(oldSession.session), "request_key": .string("revoked"), "text": .string("must not be saved"),
        ])
        XCTAssertEqual(denied.code, "permission_required")
        XCTAssertTrue(store.agentEntries().isEmpty)
        store.beforeAddCommit = nil
        access.set(.shelf, true, for: conn)

        // Seed one entry first.
        let seeded = client.call("shelf_add", [
            "session": .string(oldSession.session), "request_key": .string("seed"), "text": .string("SECRET-TEXT"),
        ])
        let seedID = try XCTUnwrap(seeded.body["result_ids"]?.stringArray?.first)

        // Revoke while `shelf_get` is in flight -> no text leaks!
        let enteredGet = DispatchSemaphore(value: 0)
        let releaseGet = DispatchSemaphore(value: 0)
        store.beforeGet = {
            enteredGet.signal()
            releaseGet.wait()
        }
        let getCall = client.sendCall("shelf_get", ["id": .string(seedID)])
        XCTAssertEqual(enteredGet.wait(timeout: .now() + 5), .success)
        access.set(.shelf, false, for: conn)
        releaseGet.signal()
        let getReply = client.answer(to: getCall)
        XCTAssertEqual(getReply.code, "permission_required")
        XCTAssertFalse(String(describing: getReply.body).contains("SECRET-TEXT"))
        store.beforeGet = nil

        // Re-grant, revoke while `verify` on retry is in flight -> permission_required, not done/unavailable.
        access.set(.shelf, true, for: conn)
        let enteredVerify = DispatchSemaphore(value: 0)
        let releaseVerify = DispatchSemaphore(value: 0)
        store.beforeVerify = {
            enteredVerify.signal()
            releaseVerify.wait()
        }
        let retryCall = client.sendCall("shelf_add", [
            "session": .string(oldSession.session), "request_key": .string("seed"), "text": .string("SECRET-TEXT"),
        ])
        XCTAssertEqual(enteredVerify.wait(timeout: .now() + 5), .success)
        access.set(.shelf, false, for: conn)
        releaseVerify.signal()
        XCTAssertEqual(client.answer(to: retryCall).code, "permission_required")
        store.beforeVerify = nil

        // Restart server: old session and pairing are gone.
        server.stop()
        (access, server, card) = try makeServer(store: store)
        defer { server.stop() }
        XCTAssertEqual(client.call("shelf_list").code, "pairing_required")
        let newSession = pair(client, server: server, card: card, grants: [.shelf])
        XCTAssertNotEqual(newSession.session, oldSession.session)
        XCTAssertEqual(client.call("shelf_add", [
            "session": .string(oldSession.session), "request_key": .string("seed"), "text": .string("SECRET-TEXT"),
        ]).code, "session_mismatch")
        XCTAssertEqual(store.agentEntries().count, 1)
    }

    func testLimitsRefuseWithoutDeleting() throws {
        let store = ControlledShelfStore()
        store.maxEntries = 2
        let (_, server, card) = try makeServer(store: store)
        defer { server.stop() }
        let client = try MCPTestClient(directory, name: "Limit Client")
        defer { client.close() }
        let session = pair(client, server: server, card: card, grants: [.shelf])

        let first = client.call("shelf_add", ["session": .string(session.session), "request_key": .string("1"), "text": .string("one")])
        let second = client.call("shelf_add", ["session": .string(session.session), "request_key": .string("2"), "text": .string("two")])
        XCTAssertEqual(first.state, "done")
        XCTAssertEqual(second.state, "done")
        let third = client.call("shelf_add", ["session": .string(session.session), "request_key": .string("3"), "text": .string("three")])
        XCTAssertEqual(third.code, "shelf_full")
        XCTAssertEqual(store.agentEntries().count, 2, "nothing is automatically deleted")
        // Repeat of refused key stays refused with same error.
        XCTAssertEqual(client.call("shelf_add", ["session": .string(session.session), "request_key": .string("3"), "text": .string("three")]).code, "shelf_full")
    }

    func testShelfListPaginationAndFrameBudgetSafeMetadataOnly() throws {
        let store = ControlledShelfStore()
        store.maxEntries = 300
        for i in 1...230 {
            _ = store.addUserText("SECRET-USER-\(i)", source: "PrivateApp-\(i)")
        }
        let (_, server, card) = try makeServer(store: store)
        defer { server.stop() }
        let client = try MCPTestClient(directory, name: "Page Client")
        defer { client.close() }
        let session = pair(client, server: server, card: card, grants: [.shelf])

        // Add agent entries with heavily JSON-escaped author names (control chars) to stress frame budget.
        let escapedAuthor = String(repeating: "\u{1B}", count: 256)
        _ = store.addUserText("TAIL")
        let added = client.call("shelf_add", [
            "session": .string(session.session), "request_key": .string("p1"), "text": .string("SECRET-AGENT"),
        ])
        XCTAssertEqual(added.state, "done")
        let agentID = try XCTUnwrap(UUID(uuidString: try XCTUnwrap(added.body["result_ids"]?.stringArray?.first)))
        store.replaceValidEntry(agentID, text: "SECRET-AGENT", author: escapedAuthor)

        let pageBeforeChange = client.call("shelf_list", ["limit": .int(2)])
        guard case .array(let pairRows)? = pageBeforeChange.body["entries"], pairRows.count == 2,
              let first = pairRows.first?["id"]?.string.flatMap(UUID.init(uuidString:)),
              let second = pairRows.last?["id"]?.string.flatMap(UUID.init(uuidString:)),
              let cursorBefore = pageBeforeChange.body["next_cursor"] else { return XCTFail("missing cursor") }
        store.delete(first)
        let next = client.call("shelf_list", ["cursor": cursorBefore, "limit": .int(1)])
        guard case .array(let nextPage)? = next.body["entries"] else { return XCTFail("missing next page") }
        XCTAssertEqual(nextPage.first?["position"], .int(2))
        store.delete(second)
        XCTAssertEqual(client.call("shelf_list", ["cursor": cursorBefore]).code, "invalid_arguments")
        _ = store.addUserText("replacement 1")
        _ = store.addUserText("replacement 2")

        // Invalid cursors / limits rejected.
        XCTAssertEqual(client.call("shelf_list", ["cursor": .string("-1")]).code, "invalid_arguments")
        XCTAssertEqual(client.call("shelf_list", ["cursor": .string("abc")]).code, "invalid_arguments")
        XCTAssertEqual(client.call("shelf_list", ["limit": .int(0)]).code, "invalid_arguments")
        XCTAssertEqual(client.call("shelf_list", ["limit": .int(101)]).code, "invalid_arguments")
        XCTAssertEqual(client.call("shelf_list", ["extra": .string("nope")]).code, "invalid_arguments")

        // Walk all pages with default limit (100) and verify zero leaks and exact coverage.
        var cursor: String? = nil
        var seenIDs = [String]()
        var pages = 0
        repeat {
            var args: [String: MCPJSON] = [:]
            if let cursor { args["cursor"] = .string(cursor) }
            let res = client.call("shelf_list", args)
            XCTAssertFalse(res.isError)
            let rawText = String(decoding: MCPJSON.line(res.body), as: UTF8.self)
            XCTAssertFalse(rawText.contains("SECRET-USER"))
            XCTAssertFalse(rawText.contains("SECRET-AGENT"))
            XCTAssertFalse(rawText.contains("PrivateApp"))
            guard case .array(let page)? = res.body["entries"] else { return XCTFail("no entries") }
            XCTAssertLessThanOrEqual(page.count, MCPShelfLimits.maxListPageSize)
            for row in page {
                XCTAssertNil(row["title"])
                XCTAssertNil(row["source"])
                XCTAssertNil(row["text"])
                if let id = row["id"]?.string { seenIDs.append(id) }
            }
            cursor = res.body["next_cursor"]?.string
            pages += 1
        } while cursor != nil

        XCTAssertGreaterThanOrEqual(pages, 3)
        XCTAssertEqual(seenIDs.count, 232)
        XCTAssertEqual(Set(seenIDs).count, 232)
        client.close()
        server.stop()

        // Direct test of byte-budget splitting inside MCPShelfTools (512 KiB frame limit).
        let hugeAuthor = String(repeating: "\u{1B}", count: 3000) // ~18 KiB JSON-escaped per row
        let hugeEntries = (0..<40).map { i in
            MCPShelfEntry(id: UUID(), isFromAgent: true, type: "text", author: hugeAuthor,
                          position: nil, typePosition: nil, agentNumber: i + 1,
                          created: Date(), byteSize: 10)
        }
        let hugeStore = HugeListStore(entries: hugeEntries)
        let (_, hugeServer, hugeCard) = try makeServer(store: hugeStore)
        defer { hugeServer.stop() }
        let hugeClient = try MCPTestClient(directory, name: "Huge Client")
        defer { hugeClient.close() }
        _ = pair(hugeClient, server: hugeServer, card: hugeCard, grants: [.shelf])

        var hCursor: String? = nil
        var hSeen = 0
        var hPages = 0
        repeat {
            var args: [String: MCPJSON] = ["limit": .int(100)]
            if let hCursor { args["cursor"] = .string(hCursor) }
            let res = hugeClient.call("shelf_list", args)
            XCTAssertFalse(res.isError, "page \(hPages) must fit in 512 KiB frame: \(res.body)")
            let frameSize = MCPJSON.line(MCPFrame(kind: .result, id: 1, reply: MCPReply(isError: false, body: res.body))).count
            XCTAssertLessThanOrEqual(frameSize, MCPBridge.frameLimit)
            guard case .array(let page)? = res.body["entries"] else { return XCTFail("no entries") }
            XCTAssertFalse(page.isEmpty)
            hSeen += page.count
            hCursor = res.body["next_cursor"]?.string
            hPages += 1
        } while hCursor != nil
        XCTAssertGreaterThan(hPages, 1, "huge escaped list must split into multiple pages")
        XCTAssertEqual(hSeen, 40)
    }

    func testRetryRejectsReplacedValidEntryWithSameUUID() throws {
        let store = ControlledShelfStore()
        let (_, server, card) = try makeServer(store: store)
        defer { server.stop() }
        let client = try MCPTestClient(directory, name: "Digest Client")
        defer { client.close() }
        let session = pair(client, server: server, card: card, grants: [.shelf])

        let args: [String: MCPJSON] = [
            "session": .string(session.session), "request_key": .string("k-swap"), "text": .string("Oryginał"),
        ]
        let added = client.call("shelf_add", args)
        XCTAssertEqual(added.state, "done")
        let idString = try XCTUnwrap(added.body["result_ids"]?.stringArray?.first)
        let reqID = try XCTUnwrap(added.body["request_id"]?.string)
        let id = try XCTUnwrap(UUID(uuidString: idString))

        // Replace with another VALID agent entry with the SAME UUID.
        store.replaceValidEntry(id, text: "Podmieniona poprawna treść")
        XCTAssertEqual(client.call("shelf_add", args).code, "unavailable")
        XCTAssertEqual(client.call("request_status", ["request_id": .string(reqID)]).code, "unavailable")
        XCTAssertEqual(store.agentEntries().count, 1, "must never recreate")
        XCTAssertEqual(store.addCalls, 1)

        // Same text, different author also invalidates fingerprint.
        store.replaceValidEntry(id, text: "Oryginał", author: "Inny Autor")
        XCTAssertEqual(client.call("shelf_add", args).code, "unavailable")
    }
}

private final class HugeListStore: MCPShelfStore, @unchecked Sendable {
    let entries: [MCPShelfEntry]
    init(entries: [MCPShelfEntry]) { self.entries = entries }
    func listForMCP(checkPermit: @escaping @Sendable () -> Bool) async -> Result<MCPShelfList, MCPShelfError> {
        guard checkPermit() else { return .failure(.cancelled) }
        return .success(MCPShelfList(entries: entries, agentCount: entries.count, agentLimit: 200,
                                     agentBytes: 0, agentBytesLimit: MCPShelfLimits.maxAgentGroupBytes))
    }
    func getForMCP(id: UUID, checkPermit: @escaping @Sendable () -> Bool) async -> Result<MCPShelfEntry, MCPShelfError> {
        .failure(.notFound)
    }
    func addAgentTextForMCP(text: String, author: String?,
                            checkPermit: @escaping @Sendable () -> Bool) async -> Result<MCPShelfSaved, MCPShelfError> {
        .failure(.unavailable)
    }
    func addAgentImageForMCP(_ data: Data, author: String?,
                             checkPermit: @escaping @Sendable () -> Bool) async -> Result<MCPShelfSaved, MCPShelfError> {
        .failure(.unavailable)
    }
    func verifyAgentEntriesForMCP(ids: [UUID], expectedDigests: [UUID: SHA256.Digest],
                                  checkPermit: @escaping @Sendable () -> Bool) async -> Bool { false }
}

private extension MCPJSON {
    var stringArray: [String]? {
        guard case .array(let items) = self else { return nil }
        return items.compactMap(\.string)
    }
}
