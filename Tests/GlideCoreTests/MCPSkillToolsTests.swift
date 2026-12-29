import Foundation
import os
import XCTest
@testable import GlideCore

/// In-memory controlled `MCPSkillStore` for verifying `MCPSkillTools` + `MCPServer` + real `hyperglide-mcp` processes.
final class ControlledSkillStore: MCPSkillStore, @unchecked Sendable {
    struct Entry {
        var detail: MCPSkillDetail
        var verified = true
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    var listCalls = 0
    var getCalls = 0
    var listError: MCPSkillError?
    var beforeList: (() -> Void)?
    var beforeGet: (() -> Void)?

    func put(_ detail: MCPSkillDetail, verified: Bool = true) {
        lock.withLock { entries[detail.name] = Entry(detail: detail, verified: verified) }
    }

    func setVerified(_ name: String, _ verified: Bool) {
        lock.withLock { entries[name]?.verified = verified }
    }

    func listSkillsForMCP(checkPermit: @escaping @Sendable () -> Bool) async -> Result<[MCPSkillSummary], MCPSkillError> {
        let hook = lock.withLock { () -> (() -> Void)? in
            listCalls += 1
            return beforeList
        }
        hook?()
        guard checkPermit() else { return .failure(.cancelled) }
        return lock.withLock {
            if let listError { return .failure(listError) }
            let summaries = entries.values
                .filter(\.verified)
                .map { MCPSkillSummary(name: $0.detail.name, description: $0.detail.description) }
                .sorted { $0.name < $1.name }
            return .success(summaries)
        }
    }

    func getSkillForMCP(name: String, checkPermit: @escaping @Sendable () -> Bool) async -> Result<MCPSkillDetail, MCPSkillError> {
        let hook = lock.withLock { () -> (() -> Void)? in
            getCalls += 1
            return beforeGet
        }
        hook?()
        guard checkPermit() else { return .failure(.cancelled) }
        return lock.withLock {
            guard let entry = entries[name], entry.verified else { return .failure(.unavailable) }
            return .success(entry.detail)
        }
    }

    // MARK: Proposals. They wait until the test decides, as they do for the user.

    private struct Waiting {
        let proposal: MCPSkillProposal
        let sender: MCPSkillProposalSender
        var answer: CheckedContinuation<MCPSkillProposalOutcome, Never>?
        /// What the sender was allowed at the very moment its call was cancelled.
        var isAllowedOnCancel: Bool?
    }

    private var waiting: [Waiting] = []
    /// Turns the next proposals away before they are taken in.
    var refusal: MCPSkillProposalOutcome?
    private(set) var withdrawals = 0

    var proposals: [MCPSkillProposal] { lock.withLock { waiting.map(\.proposal) } }
    var senders: [MCPSkillProposalSender] { lock.withLock { waiting.map(\.sender) } }
    var allowedOnCancel: [Bool?] { lock.withLock { waiting.map(\.isAllowedOnCancel) } }
    var endedProposals: Int { lock.withLock { waiting.count { $0.answer == nil } } }

    func proposeSkillForMCP(_ proposal: MCPSkillProposal, from sender: MCPSkillProposalSender) async -> MCPSkillProposalOutcome {
        if let refusal = lock.withLock({ refusal }) { return refusal }
        let index = lock.withLock {
            waiting.append(Waiting(proposal: proposal, sender: sender))
            return waiting.count - 1
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { answer in
                lock.withLock { waiting[index].answer = answer }
                sender.report(.waiting)
                if Task.isCancelled { decide(index, .interrupted) }
            }
        } onCancel: {
            let isAllowed = sender.isAllowed()
            lock.withLock { waiting[index].isAllowedOnCancel = isAllowed }
            decide(index, .interrupted)
        }
    }

    func decide(_ index: Int, _ outcome: MCPSkillProposalOutcome) {
        let answer = lock.withLock {
            defer { waiting[index].answer = nil }
            return waiting[index].answer
        }
        answer?.resume(returning: outcome)
    }

    func dropWithdrawnProposalsForMCP() { lock.withLock { withdrawals += 1 } }
}

final class MCPSkillToolsTests: MCPTestCase {
    private static let studioMarkdown = """
        ---
        name: "youtube-studio"
        description: "Prepare title, tags and thumbnail without saving."
        ---

        Fill title, tags and thumbnail, then stop before Save.
        """

    private func studioDetail(revision: Int = 1) -> MCPSkillDetail {
        MCPSkillDetail(
            name: "youtube-studio",
            description: "Prepare title, tags and thumbnail without saving.",
            version: MCPSkillVersion(revision: revision, id: "mark-\(revision)"),
            instructions: Self.studioMarkdown,
            roles: MCPSkillRoleSpec.from(assignments: SkillLocalAssignments(
                requiredData: ["Tytuł", "Tagi", "Miniatura", "SECRET-LOCAL-LABEL"],
                apps: ["com.secret.browser"]
            ))
        )
    }

    private func makeServer(skills: MCPSkillStore, shelf: MCPShelfStore? = nil, storage: MCPTestStorage = MCPTestStorage())
        throws -> (MCPAccess, MCPServer, () -> MCPPairingCard?) {
        let current = OSAllocatedUnfairLock<MCPPairingCard?>(initialState: nil)
        let access = MCPAccess(storage: storage)
        var tools = MCPSkillTools.make(store: skills)
        if let shelf { tools += MCPShelfTools.make(store: shelf) }
        let server = MCPServer(
            directory: directory, access: access, trust: MCPPeerTrust(requirement: nil),
            version: MCPBridge.version, tools: tools,
            clock: MCPClock.now, makeCode: MCPPairing.randomCode, cardLifetime: MCPPairing.cardLifetime
        ) { card in
            current.withLock { $0 = card }
        }
        try server.start()
        return (access, server, { current.withLock { $0 } })
    }

    @discardableResult
    private func pair(_ client: MCPTestClient, server: MCPServer, card: () -> MCPPairingCard?,
                      grants: Set<MCPGrant>) -> MCPTestClient.Answer {
        let status = client.pairStatus()
        XCTAssertEqual(status.state, "waiting")
        XCTAssertTrue(eventually { card()?.code == status.code })
        if let shown = card() { XCTAssertTrue(server.answer(shown.id, approve: true, grants: grants)) }
        return client.pairStatus()
    }

    func testTwoClientsPermissionsIsolatedStaticSchemasAndShelfIntact() throws {
        for era in MCPTestClient.Era.allCases {
            let skills = ControlledSkillStore()
            skills.put(studioDetail(), verified: true)
            skills.put(MCPSkillDetail(
                name: "draft-only",
                description: "SECRET-DRAFT-DESCRIPTION",
                version: MCPSkillVersion(revision: 1, id: "mark-1"),
                instructions: "SECRET-DRAFT-BODY",
                roles: []
            ), verified: false)
            let shelf = ControlledShelfStore()

            let (_, server, card) = try makeServer(skills: skills, shelf: shelf)
            defer { server.stop() }
            XCTAssertEqual(Set(server.offered), [.shelf, .skills])

            // Same display name and public connection ID must NOT inherit rights.
            let skillsClient = try MCPTestClient(directory, name: "Wspólny Agent", connection: "same-id", era: era)
            let shelfClient = try MCPTestClient(directory, name: "Wspólny Agent", connection: "same-id", era: era)
            defer { skillsClient.close(); shelfClient.close() }

            let beforeTools = skillsClient.request("tools/list")["result"]?["tools"]
            guard case .array(let listed)? = beforeTools else { return XCTFail("no tools") }
            XCTAssertTrue(listed.contains { $0["name"]?.string == "skills_list" })
            XCTAssertTrue(listed.contains { $0["name"]?.string == "skills_get" })
            let rawTools = String(decoding: MCPJSON.line(beforeTools), as: UTF8.self)
            XCTAssertFalse(rawTools.contains("youtube-studio"))
            XCTAssertFalse(rawTools.contains("SECRET-DRAFT"))

            // Unpaired client gets pairing_required and triggers zero store calls.
            XCTAssertEqual(skillsClient.call("skills_list").code, "pairing_required")
            XCTAssertEqual(skillsClient.call("skills_get", ["name": .string("youtube-studio")]).code, "pairing_required")
            XCTAssertEqual(skills.listCalls, 0)
            XCTAssertEqual(skills.getCalls, 0)

            _ = pair(skillsClient, server: server, card: card, grants: [.skills])
            let shelfSession = pair(shelfClient, server: server, card: card, grants: [.shelf])

            XCTAssertEqual(skillsClient.request("tools/list")["result"]?["tools"], beforeTools)
            XCTAssertEqual(shelfClient.request("tools/list")["result"]?["tools"], beforeTools)

            // Client without .skills learns nothing — not even the list or existence.
            let deniedList = shelfClient.call("skills_list")
            let deniedGet = shelfClient.call("skills_get", ["name": .string("youtube-studio")])
            XCTAssertEqual(deniedList.code, "permission_required")
            XCTAssertEqual(deniedGet.code, "permission_required")
            XCTAssertFalse(String(describing: deniedList.body).contains("youtube-studio"))
            XCTAssertFalse(String(describing: deniedGet.body).contains("youtube-studio"))
            XCTAssertEqual(skills.listCalls, 0)
            XCTAssertEqual(skills.getCalls, 0)

            // Client without .shelf cannot touch Shelf tools.
            XCTAssertEqual(skillsClient.call("shelf_list").code, "permission_required")
            XCTAssertEqual(shelf.listCalls, 0)

            // Client with .shelf still uses Shelf normally.
            let added = shelfClient.call("shelf_add", [
                "session": .string(shelfSession.session), "request_key": .string("t1"), "text": .string("Mój tytuł"),
            ])
            XCTAssertEqual(added.state, "done")
            XCTAssertEqual(shelf.addCalls, 1)

            // Client with .skills sees only verified skills in skills_list.
            let list = skillsClient.call("skills_list")
            XCTAssertFalse(list.isError)
            guard case .array(let items)? = list.body["skills"] else { return XCTFail("missing skills array") }
            XCTAssertEqual(items.count, 1)
            XCTAssertEqual(items[0]["name"], .string("youtube-studio"))
            XCTAssertEqual(items[0]["description"], .string("Prepare title, tags and thumbnail without saving."))
            let rawList = String(decoding: MCPJSON.line(list.body), as: UTF8.self)
            XCTAssertFalse(rawList.contains("draft-only"))
            XCTAssertFalse(rawList.contains("SECRET-DRAFT"))
            XCTAssertFalse(rawList.contains("instructions"))

            // Client with .skills gets exact revision, instructions, and fixed roles (title, tags, thumbnail).
            let got = skillsClient.call("skills_get", ["name": .string("youtube-studio")])
            XCTAssertFalse(got.isError)
            XCTAssertEqual(got.body["name"], .string("youtube-studio"))
            XCTAssertEqual(got.body["description"], .string("Prepare title, tags and thumbnail without saving."))
            XCTAssertEqual(got.body["revision"], .int(1))
            XCTAssertEqual(got.body["version_id"], .string("mark-1"))
            XCTAssertEqual(got.body["instructions"], .string(Self.studioMarkdown))
            XCTAssertEqual(got.body["roles"], .array([
                .object(["key": .string("title"), "type": .string("text"), "required": .bool(true)]),
                .object(["key": .string("tags"), "type": .string("text"), "required": .bool(true)]),
                .object(["key": .string("thumbnail"), "type": .string("image"), "required": .bool(true)]),
            ]))
            let rawGet = String(decoding: MCPJSON.line(got.body), as: UTF8.self)
            for forbidden in ["SECRET-LOCAL-LABEL", "com.secret.browser", "Tytuł", "Tagi", "Miniatura", "files", "attachments"] {
                XCTAssertFalse(rawGet.contains(forbidden), "unexpected leak: \(forbidden)")
            }
        }
    }

    func testEveryCombinationOfShelfAndSkillsOnThePublicServer() throws {
        let access = MCPAccess(storage: MCPTestStorage())
        let shelf = ControlledShelfStore(), skills = ControlledSkillStore()
        let card = OSAllocatedUnfairLock<MCPPairingCard?>(initialState: nil)
        let server = MCPServer(directory: directory, access: access, trust: MCPPeerTrust(requirement: nil),
                               shelf: shelf, skills: skills) { shown in card.withLock { $0 = shown } }
        try server.start()
        defer { server.stop() }
        let combinations: [Set<MCPGrant>] = [[], [.skills], [.shelf], [.shelf, .skills]]
        for grants in combinations {
            let client = try MCPTestClient(directory)
            defer { client.close() }
            pair(client, server: server, card: { card.withLock { $0 } }, grants: grants)
            for (tool, grant) in [("shelf_list", MCPGrant.shelf), ("skills_list", .skills)] {
                let result = client.call(tool)
                XCTAssertEqual(result.isError, !grants.contains(grant))
                if result.isError { XCTAssertEqual(result.code, "permission_required") }
            }
        }
        XCTAssertEqual(skills.listCalls, 2)
        XCTAssertEqual(shelf.listCalls, 2)
    }

    func testInvalidArgumentsUniformUnavailableAndRoleValidation() throws {
        let skills = ControlledSkillStore()
        skills.put(studioDetail(), verified: true)
        skills.put(MCPSkillDetail(
            name: "draft-skill", description: "HIDDEN-DESC", version: MCPSkillVersion(revision: 1, id: "mark-1"), instructions: "HIDDEN-BODY", roles: []
        ), verified: false)
        // Store returning forbidden/mismatched roles must be blocked by MCPSkillTools defense-in-depth.
        skills.put(MCPSkillDetail(
            name: "bad-role-key", description: "Valid description", version: MCPSkillVersion(revision: 1, id: "mark-1"), instructions: "Body",
            roles: [MCPSkillRoleSpec(key: "local-secret", type: .text, required: true)]
        ), verified: true)
        skills.put(MCPSkillDetail(
            name: "bad-role-type", description: "Valid description", version: MCPSkillVersion(revision: 1, id: "mark-1"), instructions: "Body",
            roles: [MCPSkillRoleSpec(key: "thumbnail", type: .text, required: true)]
        ), verified: true)
        skills.put(MCPSkillDetail(
            name: "dup-role", description: "Valid description", version: MCPSkillVersion(revision: 1, id: "mark-1"), instructions: "Body",
            roles: [
                MCPSkillRoleSpec(key: "title", type: .text, required: true),
                MCPSkillRoleSpec(key: "title", type: .text, required: false),
            ]
        ), verified: true)

        // An agent couldn't act on a version it can't name.
        for (name, version) in [("no-mark", MCPSkillVersion(revision: 1, id: "")), ("no-number", MCPSkillVersion(revision: 0, id: "mark"))] {
            skills.put(MCPSkillDetail(name: name, description: "Valid description", version: version, instructions: "Body", roles: []))
        }

        let (_, server, card) = try makeServer(skills: skills)
        defer { server.stop() }
        let client = try MCPTestClient(directory, name: "Validation Client")
        defer { client.close() }
        _ = pair(client, server: server, card: card, grants: [.skills])

        // Invalid arguments never reach the store.
        XCTAssertEqual(client.call("skills_list", ["extra": .bool(true)]).code, "invalid_arguments")
        XCTAssertEqual(client.call("skills_get", [:]).code, "invalid_arguments")
        XCTAssertEqual(client.call("skills_get", ["name": .string("youtube-studio"), "extra": .string("x")]).code, "invalid_arguments")
        XCTAssertEqual(client.call("skills_get", ["name": .int(1)]).code, "invalid_arguments")
        for badName in ["../secret", "YouTube-Studio", "bad/name", "-leading", "a--b", ""] {
            XCTAssertEqual(client.call("skills_get", ["name": .string(badName)]).code, "invalid_arguments", badName)
        }
        XCTAssertEqual(skills.listCalls, 0)
        XCTAssertEqual(skills.getCalls, 0)

        // Missing skill and unverified/tampered skill return the exact same error (no oracle).
        let missing = client.call("skills_get", ["name": .string("missing-skill")])
        let draft = client.call("skills_get", ["name": .string("draft-skill")])
        XCTAssertTrue(missing.isError)
        XCTAssertEqual(missing.code, "skill_unavailable")
        XCTAssertEqual(draft, missing)
        XCTAssertFalse(String(describing: draft.body).contains("HIDDEN"))

        // Bad role metadata rejected cleanly.
        for name in ["bad-role-key", "bad-role-type", "dup-role", "no-mark", "no-number"] {
            let reply = client.call("skills_get", ["name": .string(name)])
            XCTAssertEqual(reply.code, "skill_unavailable", name)
            XCTAssertFalse(String(describing: reply.body).contains("local-secret"))
        }

        // Unreadable library error on skills_list.
        skills.listError = .unreadable
        XCTAssertEqual(client.call("skills_list").code, "skills_unreadable")
    }

    func testRoleMappingNormalizesAndExcludesUnknownLocalEntries() {
        let assignments = SkillLocalAssignments(
            requiredData: ["  OPIS\u{00A0}", "SZUKAJ", "Title", "TYTUŁ", "tags", "Miniatura", "prywatna-sciezka.txt", "SECRET-123"],
            apps: ["com.private.app"]
        )
        let roles = MCPSkillRoleSpec.from(assignments: assignments)
        XCTAssertEqual(roles, [
            MCPSkillRoleSpec(key: "description", type: .text, required: true),
            MCPSkillRoleSpec(key: "search", type: .text, required: true),
            MCPSkillRoleSpec(key: "title", type: .text, required: true),
            MCPSkillRoleSpec(key: "tags", type: .text, required: true),
            MCPSkillRoleSpec(key: "thumbnail", type: .image, required: true),
        ])
    }

    func testRevocationAndDisconnectDuringReadWithholdsReplyWithoutAffectingOtherClient() throws {
        let skills = ControlledSkillStore()
        skills.put(studioDetail(), verified: true)
        let (access, server, card) = try makeServer(skills: skills)
        defer { server.stop() }

        let clientA = try MCPTestClient(directory, name: "Client A", connection: "id-a")
        let clientB = try MCPTestClient(directory, name: "Client B", connection: "id-b")
        defer { clientB.close() }
        _ = pair(clientA, server: server, card: card, grants: [.skills])
        _ = pair(clientB, server: server, card: card, grants: [.skills])
        let connA = try XCTUnwrap(access.connections.first { $0.name == "Client A" }?.id)

        // Revoke during skills_list.
        let listEntered = DispatchSemaphore(value: 0)
        let listRelease = DispatchSemaphore(value: 0)
        skills.beforeList = { listEntered.signal(); listRelease.wait() }
        let listCall = clientA.sendCall("skills_list")
        XCTAssertEqual(listEntered.wait(timeout: .now() + 5), .success)
        access.set(.skills, false, for: connA)
        listRelease.signal()
        let listReply = clientA.answer(to: listCall)
        XCTAssertEqual(listReply.code, "permission_required")
        XCTAssertFalse(String(describing: listReply.body).contains("youtube-studio"))
        skills.beforeList = nil

        // Client B keeps working normally.
        XCTAssertFalse(clientB.call("skills_list").isError)

        // Re-grant A, then revoke during skills_get.
        access.set(.skills, true, for: connA)
        let getEntered = DispatchSemaphore(value: 0)
        let getRelease = DispatchSemaphore(value: 0)
        skills.beforeGet = { getEntered.signal(); getRelease.wait() }
        let getCall = clientA.sendCall("skills_get", ["name": .string("youtube-studio")])
        XCTAssertEqual(getEntered.wait(timeout: .now() + 5), .success)
        access.set(.skills, false, for: connA)
        getRelease.signal()
        let getReply = clientA.answer(to: getCall)
        XCTAssertEqual(getReply.code, "permission_required")
        XCTAssertFalse(String(describing: getReply.body).contains("Fill title"))
        skills.beforeGet = nil

        // Re-grant A, then disconnect during skills_get.
        access.set(.skills, true, for: connA)
        let discEntered = DispatchSemaphore(value: 0)
        let discRelease = DispatchSemaphore(value: 0)
        skills.beforeGet = { discEntered.signal(); discRelease.wait() }
        let discCall = clientA.sendCall("skills_get", ["name": .string("youtube-studio")])
        XCTAssertEqual(discEntered.wait(timeout: .now() + 5), .success)
        access.disconnect(connA)
        discRelease.signal()
        let discReply = clientA.answer(to: discCall)
        XCTAssertEqual(discReply.code, "pairing_required")
        XCTAssertFalse(String(describing: discReply.body).contains("Fill title"))
        skills.beforeGet = nil
        clientA.close()

        // Client B is completely unaffected.
        XCTAssertEqual(clientB.call("skills_get", ["name": .string("youtube-studio")]).body["revision"], .int(1))
    }

    func testRestartRequiresNewPairingAndOversizedInstructionFailsSafely() throws {
        let skills = ControlledSkillStore()
        let huge = String(repeating: "\u{1B}", count: 100_000) // ~600 KiB JSON-escaped > 512 KiB frameLimit
        skills.put(MCPSkillDetail(
            name: "huge-skill", description: "Too big when JSON escaped", version: MCPSkillVersion(revision: 1, id: "mark-1"),
            instructions: huge, roles: []
        ), verified: true)
        skills.put(studioDetail(), verified: true)

        var (_, server, card) = try makeServer(skills: skills)
        let client = try MCPTestClient(directory, name: "Restart Client")
        defer { client.close() }
        _ = pair(client, server: server, card: card, grants: [.skills])

        XCTAssertEqual(client.call("skills_get", ["name": .string("huge-skill")]).code, "result_too_large")
        XCTAssertFalse(client.call("skills_list").isError)

        server.stop()
        (_, server, card) = try makeServer(skills: skills)
        defer { server.stop() }
        XCTAssertEqual(client.call("skills_list").code, "pairing_required")
        XCTAssertEqual(client.call("skills_get", ["name": .string("youtube-studio")]).code, "pairing_required")
    }
}
