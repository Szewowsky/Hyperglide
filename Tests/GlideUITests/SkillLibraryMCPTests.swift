import Darwin
import Foundation
import os
import XCTest
@testable import Glide
@testable import GlideCore

/// End-to-end tests of ticket 25 using the real `SkillLibraryStore`, real `MCPServer(skills:)` public init,
/// real `MCPAccess`, in-memory fake Keychain, and two controlled `MCPHelper` pipe clients.
/// Never touches the real Keychain, user library, real MCP connections, or launches the app.
@MainActor
final class SkillLibraryMCPTests: XCTestCase {
    private var root: URL!
    private var libraryRoot: URL!
    private var mcpDir: URL!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("hg25-\(UUID().uuidString.prefix(6))", isDirectory: true)
        libraryRoot = root.appendingPathComponent("skills", isDirectory: true)
        mcpDir = root.appendingPathComponent("m", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    private func makeServer(store: SkillLibraryStore) throws -> (MCPAccess, MCPServer, () -> MCPPairingCard?) {
        let current = OSAllocatedUnfairLock<MCPPairingCard?>(initialState: nil)
        let access = MCPAccess(storage: ShelfMCPMemoryStorage())
        let server = MCPServer(directory: mcpDir, access: access, trust: .controlled(requirement: nil),
                               shelf: NoteArchive(root: root.appending(path: "shelf")), skills: store) { card in
            current.withLock { $0 = card }
        }
        try server.start()
        return (access, server, { current.withLock { $0 } })
    }

    private func pair(_ client: ShelfPipeClient, server: MCPServer, card: () -> MCPPairingCard?, grants: Set<MCPGrant>) async throws {
        let status = await client.call("pair_status")
        XCTAssertEqual(status.body["state"], .string("waiting"))
        let code = status.body["code"]?.string
        let end = Date(timeIntervalSinceNow: 5)
        while card()?.code != code, Date() < end { try await Task.sleep(nanoseconds: 5_000_000) }
        let shown = try XCTUnwrap(card())
        XCTAssertEqual(shown.code, code)
        XCTAssertTrue(server.answer(shown.id, approve: true, grants: grants))
    }

    private func skillMarkdown(name: String, description: String, body: String) -> String {
        """
        ---
        name: "\(name)"
        description: "\(description)"
        ---

        \(body)
        """
    }

    func testPublicInitExposesOnlyVerifiedStudioRolesWithoutLocalValuesOrAttachments() async throws {
        let keychain = FakeSkillIntegrityKeychain()
        let store = SkillLibraryStore(root: libraryRoot, keychain: keychain, now: { Date(timeIntervalSince1970: 1_700_000_000) })

        let md = skillMarkdown(
            name: "youtube-studio",
            description: "Prepare title, tags and thumbnail in Studio without saving.",
            body: "Prepare the three fields and leave Save to the user."
        )
        try await store.approve(
            markdown: md,
            attachments: [
                "references/secret-note.md": Data("SECRET-ATTACHMENT-BODY".utf8),
                "assets/icon.bin": Data([0x01, 0x02, 0x03, 0x04]),
            ],
            assignments: SkillLocalAssignments(
                requiredData: ["Tytuł", "Tagi", "Miniatura", "SECRET-LOCAL-VALUE"],
                apps: ["com.secret.studio"]
            )
        )

        // Add an unapproved draft folder straight on disk (no revision / no Keychain anchor).
        let draftDir = libraryRoot.appendingPathComponent("items/unapproved-draft", isDirectory: true)
        try FileManager.default.createDirectory(at: draftDir, withIntermediateDirectories: true)
        try Data(skillMarkdown(name: "unapproved-draft", description: "DRAFT-SECRET", body: "DRAFT-BODY").utf8)
            .write(to: draftDir.appendingPathComponent("SKILL.md"))

        // Local library continues to work without any MCP client connected.
        let localEntries = try await store.list()
        XCTAssertEqual(localEntries.filter(\.isVerified).map(\.name), ["youtube-studio"])

        let (_, server, card) = try makeServer(store: store)
        defer { server.stop() }
        XCTAssertEqual(server.offered, [.shelf, .skills, .tasks])

        let allowed = ShelfPipeClient(mcpDir, name: "Client Allowed", connection: "id-a")
        let denied = ShelfPipeClient(mcpDir, name: "Client Denied", connection: "id-b")
        defer { allowed.close(); denied.close() }
        try await pair(allowed, server: server, card: card, grants: [.skills])
        try await pair(denied, server: server, card: card, grants: [])

        // Denied client learns nothing — not even the list.
        let dList = await denied.call("skills_list")
        let dGet = await denied.call("skills_get", ["name": .string("youtube-studio")])
        XCTAssertEqual(dList.body["code"], .string("permission_required"))
        XCTAssertEqual(dGet.body["code"], .string("permission_required"))
        XCTAssertFalse(String(decoding: MCPJSON.line(dList.body), as: UTF8.self).contains("youtube-studio"))

        // Allowed client sees only verified skill in list.
        let list = await allowed.call("skills_list")
        XCTAssertFalse(list.isError)
        XCTAssertEqual(list.body["skills"], .array([
            .object([
                "name": .string("youtube-studio"),
                "description": .string("Prepare title, tags and thumbnail in Studio without saving."),
            ]),
        ]))
        let rawList = String(decoding: MCPJSON.line(list.body), as: UTF8.self)
        XCTAssertFalse(rawList.contains("unapproved-draft"))
        XCTAssertFalse(rawList.contains("DRAFT-SECRET"))

        // Allowed client gets instruction, revision, and exact role specs (title/tags/thumbnail).
        let got = await allowed.call("skills_get", ["name": .string("youtube-studio")])
        XCTAssertFalse(got.isError)
        XCTAssertEqual(got.body["name"], .string("youtube-studio"))
        XCTAssertEqual(got.body["revision"], .int(1))
        XCTAssertEqual(got.body["instructions"], .string(md))
        XCTAssertEqual(got.body["roles"], .array([
            .object(["key": .string("title"), "type": .string("text"), "required": .bool(true)]),
            .object(["key": .string("tags"), "type": .string("text"), "required": .bool(true)]),
            .object(["key": .string("thumbnail"), "type": .string("image"), "required": .bool(true)]),
        ]))
        let rawGet = String(decoding: MCPJSON.line(got.body), as: UTF8.self)
        for forbidden in [
            "SECRET-ATTACHMENT-BODY", "references/secret-note.md", "assets/icon.bin",
            "SECRET-LOCAL-VALUE", "com.secret.studio", "Tytuł", "Tagi", "Miniatura",
            "combinedDigest", "folderDigest", libraryRoot.path,
        ] {
            XCTAssertFalse(rawGet.contains(forbidden), "leaked \(forbidden)")
        }

        // Draft and missing skill return identical refusal.
        let draftGet = await allowed.call("skills_get", ["name": .string("unapproved-draft")])
        let missingGet = await allowed.call("skills_get", ["name": .string("does-not-exist")])
        XCTAssertEqual(draftGet.body["code"], .string("skill_unavailable"))
        XCTAssertEqual(draftGet.isError, missingGet.isError)
        XCTAssertEqual(draftGet.body, missingGet.body)
        XCTAssertEqual(draftGet.image, missingGet.image)

        keychain.readFailure = errSecAuthFailed
        let locked = await allowed.call("skills_list")
        XCTAssertEqual(locked.body["code"], .string("skills_unreadable"))
        XCTAssertNil(locked.body["skills"])
        let lockedGet = await allowed.call("skills_get", ["name": .string("youtube-studio")])
        XCTAssertEqual(lockedGet.body, missingGet.body)
    }

    func testTamperingInstructionAttachmentOrAssignmentsHidesSkillFromListAndGet() async throws {
        let keychain = FakeSkillIntegrityKeychain()
        let store = SkillLibraryStore(root: libraryRoot, keychain: keychain, now: { Date(timeIntervalSince1970: 1_700_000_000) })

        for (name, body, attachments) in [
            ("healthy-skill", "Body AAAA", [String: Data]()),
            ("tamper-instruction", "Body BBBB", [String: Data]()),
            ("tamper-attachment", "Body CCCC", ["references/note.md": Data("ORIG".utf8)]),
            ("tamper-assignments", "Body DDDD", [String: Data]()),
            ("extra-file", "Body EEEE", [String: Data]()),
            ("missing-anchor", "Body FFFF", [String: Data]()),
        ] {
            try await store.approve(
                markdown: skillMarkdown(name: name, description: "DESC-\(name)", body: body),
                attachments: attachments,
                assignments: SkillLocalAssignments(requiredData: ["title"])
            )
        }

        // 1. Replace instruction with same byte count.
        let instrURL = libraryRoot.appendingPathComponent("items/tamper-instruction/SKILL.md")
        let origInstr = try Data(contentsOf: instrURL)
        let swappedInstr = Data(String(decoding: origInstr, as: UTF8.self).replacingOccurrences(of: "Body BBBB", with: "Body XXXX").utf8)
        XCTAssertEqual(origInstr.count, swappedInstr.count)
        try swappedInstr.write(to: instrURL)

        // 2. Replace attachment with same byte count.
        try Data("EVIL".utf8).write(to: libraryRoot.appendingPathComponent("items/tamper-attachment/references/note.md"))

        // 3. Modify local assignments JSON on disk without updating Keychain.
        let revURL = libraryRoot.appendingPathComponent("revisions/tamper-assignments.json")
        let origRev = try String(contentsOf: revURL, encoding: .utf8)
        try origRev.replacingOccurrences(of: "\"title\"", with: "\"tags\"").write(to: revURL, atomically: true, encoding: .utf8)

        // 4. Add unexpected file inside folder.
        try Data("surprise".utf8).write(to: libraryRoot.appendingPathComponent("items/extra-file/rogue.txt"))

        // 5. Remove Keychain anchor.
        let missingAcct = SkillLibraryStore.keychainAccount(for: "missing-anchor")
        let anchor = try XCTUnwrap(keychain.rawValue(for: missingAcct))
        XCTAssertEqual(keychain.removeDigest(expected: anchor, account: missingAcct), .done)

        let (_, server, card) = try makeServer(store: store)
        defer { server.stop() }
        let client = ShelfPipeClient(mcpDir, name: "Tamper Client", connection: "id-t")
        defer { client.close() }
        try await pair(client, server: server, card: card, grants: [.skills])

        let list = await client.call("skills_list")
        XCTAssertFalse(list.isError)
        XCTAssertEqual(list.body["skills"], .array([
            .object(["name": .string("healthy-skill"), "description": .string("DESC-healthy-skill")]),
        ]))
        let rawList = String(decoding: MCPJSON.line(list.body), as: UTF8.self)
        for hidden in ["tamper-instruction", "tamper-attachment", "tamper-assignments", "extra-file", "missing-anchor"] {
            XCTAssertFalse(rawList.contains(hidden))
            let got = await client.call("skills_get", ["name": .string(hidden)])
            XCTAssertEqual(got.body["code"], .string("skill_unavailable"), hidden)
            let rawGot = String(decoding: MCPJSON.line(got.body), as: UTF8.self)
            XCTAssertFalse(rawGot.contains("DESC-\(hidden)"), hidden)
            XCTAssertFalse(rawGot.contains("Body "), hidden)
        }

        // 6. Replace revision JSON with a symlink -> healthy-skill disappears too.
        let healthyRev = libraryRoot.appendingPathComponent("revisions/healthy-skill.json")
        let backupRev = root.appendingPathComponent("healthy.json")
        try FileManager.default.moveItem(at: healthyRev, to: backupRev)
        try FileManager.default.createSymbolicLink(at: healthyRev, withDestinationURL: backupRev)
        let afterSymlinkList = await client.call("skills_list")
        let afterSymlinkGet = await client.call("skills_get", ["name": .string("healthy-skill")])
        XCTAssertEqual(afterSymlinkList.body["skills"], .array([]))
        XCTAssertEqual(afterSymlinkGet.body["code"], .string("skill_unavailable"))

        // 7. Read-only MCP calls must not settle or delete a leftover `pending/` entry.
        let pendingMarker = libraryRoot.appendingPathComponent("pending/healthy-skill/marker")
        try FileManager.default.createDirectory(at: pendingMarker.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: pendingMarker)
        _ = await client.call("skills_list")
        _ = await client.call("skills_get", ["name": .string("healthy-skill")])
        XCTAssertTrue(FileManager.default.fileExists(atPath: pendingMarker.path))
    }

    func testSecondKeychainLookupCannotLeaveAnEarlierSkillOnTheListAfterAnEdit() async throws {
        let keys = FakeSkillIntegrityKeychain()
        let store = SkillLibraryStore(root: libraryRoot, keychain: keys)
        for name in ["alpha", "film"] {
            try await store.approve(markdown: skillMarkdown(name: name, description: "Test", body: "Test."),
                                    attachments: ["assets/cover.bin": Data("good".utf8)])
        }
        let attachment = libraryRoot.appending(path: "items/alpha/assets/cover.bin")
        let count = OSAllocatedUnfairLock(initialState: 0)
        keys.onRead = {
            if count.withLock({ $0 += 1; return $0 }) == 2 {
                do { try Data("swap".utf8).write(to: attachment) } catch { XCTFail("fixture write failed") }
            }
        }
        let result = try await store.listSkillsForMCP { true }.get()
        XCTAssertEqual(count.withLock { $0 }, 2)
        XCTAssertEqual(result.map(\.name), ["film"])
    }

    func testEditingAnAttachmentWhileTheKeychainAnswersInvalidatesBothReads() async throws {
        let keys = FakeSkillIntegrityKeychain()
        let store = SkillLibraryStore(root: libraryRoot, keychain: keys)
        let attachment = libraryRoot.appending(path: "items/film/assets/picture.bin")
        try await store.approve(markdown: skillMarkdown(name: "film", description: "Private", body: "Prepare video."),
                                attachments: ["assets/picture.bin": Data("good".utf8)])
        let (_, server, card) = try makeServer(store: store)
        defer { server.stop() }
        let client = ShelfPipeClient(mcpDir, name: "Reader", connection: "test")
        defer { client.close() }
        try await pair(client, server: server, card: card, grants: [.skills])
        keys.onRead = {
            do { try Data("swap".utf8).write(to: attachment) } catch { XCTFail("fixture write failed") }
        }
        let list = await client.call("skills_list")
        XCTAssertEqual(list.body["skills"], .array([]))
        try Data("good".utf8).write(to: attachment)
        let detail = await client.call("skills_get", ["name": .string("film")])
        XCTAssertEqual(detail.body["code"], .string("skill_unavailable"))
        XCTAssertNil(detail.body["instructions"])
    }

    func testUpdatedRevisionAndRevocationOrDisconnectDuringKeychainReadStopsReply() async throws {
        let keychain = FakeSkillIntegrityKeychain()
        let store = SkillLibraryStore(root: libraryRoot, keychain: keychain, now: { Date(timeIntervalSince1970: 1_700_000_000) })

        let md = skillMarkdown(name: "studio-v2", description: "Studio workflow.", body: "Step one.")
        try await store.approve(markdown: md, assignments: SkillLocalAssignments(requiredData: ["Title", "Tags"]))
        let base = try await store.editBase(name: "studio-v2")
        try await store.update(base: base, markdown: md, assignments: SkillLocalAssignments(requiredData: ["Title", "Tags", "Thumbnail"]))

        let (access, server, card) = try makeServer(store: store)
        defer { server.stop() }
        let clientA = ShelfPipeClient(mcpDir, name: "Client A", connection: "id-a")
        let clientB = ShelfPipeClient(mcpDir, name: "Client B", connection: "id-b")
        defer { clientB.close() }
        try await pair(clientA, server: server, card: card, grants: [.skills])
        try await pair(clientB, server: server, card: card, grants: [.skills])
        let connA = try XCTUnwrap(access.connections.first { $0.name == "Client A" }?.id)

        // Updated assignments reflect revision 2 and all three roles without changing SKILL.md.
        let before = await clientB.call("skills_get", ["name": .string("studio-v2")])
        XCTAssertEqual(before.body["revision"], .int(2))
        XCTAssertEqual(before.body["roles"], .array([
            .object(["key": .string("title"), "type": .string("text"), "required": .bool(true)]),
            .object(["key": .string("tags"), "type": .string("text"), "required": .bool(true)]),
            .object(["key": .string("thumbnail"), "type": .string("image"), "required": .bool(true)]),
        ]))

        // Revoke .skills mid-read inside Keychain verification.
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let gate = OSAllocatedUnfairLock(initialState: true)
        keychain.onRead = {
            if gate.withLock({ let fire = $0; $0 = false; return fire }) {
                entered.signal()
                release.wait()
            }
        }
        let taskA = Task.detached { await clientA.call("skills_get", ["name": .string("studio-v2")]) }
        XCTAssertEqual(entered.wait(timeout: .now() + 5), .success)
        access.set(.skills, false, for: connA)
        release.signal()
        let replyA = await taskA.value
        XCTAssertEqual(replyA.body["code"], .string("permission_required"))
        XCTAssertFalse(String(decoding: MCPJSON.line(replyA.body), as: UTF8.self).contains("Step one."))
        keychain.onRead = nil

        // Client B still reads normally.
        let bAfterRevoke = await clientB.call("skills_get", ["name": .string("studio-v2")])
        XCTAssertEqual(bAfterRevoke.body["revision"], .int(2))

        // Re-grant A, then disconnect mid-read inside Keychain verification.
        access.set(.skills, true, for: connA)
        let discEntered = DispatchSemaphore(value: 0)
        let discRelease = DispatchSemaphore(value: 0)
        let discGate = OSAllocatedUnfairLock(initialState: true)
        keychain.onRead = {
            if discGate.withLock({ let fire = $0; $0 = false; return fire }) {
                discEntered.signal()
                discRelease.wait()
            }
        }
        let discTask = Task.detached { await clientA.call("skills_get", ["name": .string("studio-v2")]) }
        XCTAssertEqual(discEntered.wait(timeout: .now() + 5), .success)
        access.disconnect(connA)
        discRelease.signal()
        let discReply = await discTask.value
        XCTAssertEqual(discReply.body["code"], .string("pairing_required"))
        XCTAssertFalse(String(decoding: MCPJSON.line(discReply.body), as: UTF8.self).contains("Step one."))
        keychain.onRead = nil
        clientA.close()

        let bAfterDisc = await clientB.call("skills_get", ["name": .string("studio-v2")])
        XCTAssertEqual(bAfterDisc.body["revision"], .int(2))
    }
}
