import Foundation
import os
import XCTest
@testable import GlideCore

/// `skills_propose` between real helper processes and the server: what is taken in, what the client hears and when a
/// proposal stops counting. The user's side is a controlled store; the library itself is tested with the window.
final class MCPSkillProposalTests: MCPTestCase {
    private var store: ControlledSkillStore!
    private var access: MCPAccess!
    private var server: MCPServer!
    private let card = OSAllocatedUnfairLock<MCPPairingCard?>(initialState: nil)

    override func setUpWithError() throws {
        try super.setUpWithError()
        store = ControlledSkillStore()
        access = MCPAccess(storage: MCPTestStorage())
        server = MCPServer(directory: directory, access: access, trust: MCPPeerTrust(requirement: nil), shelf: ControlledShelfStore(), skills: store) { [card] new in
            card.withLock { $0 = new }
        }
        try server.start()
    }

    override func tearDownWithError() throws {
        server.stop()
        server = nil
        try super.tearDownWithError()
    }

    private static func markdown(_ name: String, _ body: String = "Prepare three fields.") -> String {
        "---\nname: \"\(name)\"\ndescription: \"Synthetic.\"\n---\n\n\(body)\n"
    }

    private func pair(_ client: MCPTestClient, _ grants: Set<MCPGrant> = [.skills], line: UInt = #line) -> String {
        let status = client.pairStatus()
        XCTAssertTrue(eventually { self.card.withLock { $0 }?.code == status.code }, line: line)
        if let shown = card.withLock({ $0 }) { XCTAssertTrue(server.answer(shown.id, approve: true, grants: grants), line: line) }
        XCTAssertEqual(client.pairStatus().state, "paired", line: line)
        return status.session
    }

    private func add(_ session: String, key: String, name: String = "film", body: String = "Prepare three fields.") -> [String: MCPJSON] {
        ["session": .string(session), "request_key": .string(key), "operation": .string("add"), "name": .string(name),
         "instructions": .string(Self.markdown(name, body))]
    }

    private func id(_ answer: MCPTestClient.Answer) -> String { answer.body["request_id"]?.string ?? "" }

    private func status(_ client: MCPTestClient, _ id: String) -> MCPTestClient.Answer { client.call("request_status", ["request_id": .string(id)]) }

    func testBothErasGetTheIdAtOnceAndTheDecisionLater() throws {
        for (index, era) in MCPTestClient.Era.allCases.enumerated() {
            let client = try MCPTestClient(directory, name: "Agent \(era)", era: era)
            defer { client.close() }
            let session = pair(client)
            let sent = client.call("skills_propose", add(session, key: "1", body: "PRIVATE-BODY"))
            XCTAssertFalse(sent.isError)
            XCTAssertEqual(sent.state, "waiting")
            XCTAssertNotNil(UUID(uuidString: id(sent)))
            XCTAssertEqual(sent.body, .object(["request_id": .string(id(sent)), "state": .string("waiting")]))
            XCTAssertEqual(store.proposals[index], MCPSkillProposal(name: "film", change: .add(markdown: Self.markdown("film", "PRIVATE-BODY"))))
            XCTAssertEqual(store.senders[index].author, "Agent \(era)")

            store.senders[index].report(.inReview)
            XCTAssertTrue(eventually { self.status(client, self.id(sent)).state == "in_review" })
            store.senders[index].report(.waiting)
            XCTAssertTrue(eventually { self.status(client, self.id(sent)).state == "waiting" })
            let outcome: MCPSkillProposalOutcome = index == 0 ? .done : .denied
            store.decide(index, outcome)
            XCTAssertTrue(eventually { self.status(client, self.id(sent)).state == (index == 0 ? "done" : "denied") })
            let last = status(client, id(sent))
            XCTAssertEqual(last.body, .object(["request_id": .string(id(sent)), "state": .string(index == 0 ? "done" : "denied")]))
            // A late report changes nothing.
            store.senders[index].report(.waiting)
            XCTAssertEqual(status(client, id(sent)), last)
        }
    }

    func testRetriesConflictsAndASecondClient() throws {
        let a = try MCPTestClient(directory, name: "Ten sam", connection: "id"), b = try MCPTestClient(directory, name: "Ten sam", connection: "id")
        defer { a.close(); b.close() }
        let mine = pair(a), theirs = pair(b)
        let arguments = add(mine, key: "1")
        let calls = (0..<10).map { _ in a.sendCall("skills_propose", arguments) }
        let answers = calls.map { a.answer(to: $0) }
        XCTAssertEqual(Set(answers.map(id)).count, 1)
        XCTAssertFalse(answers.contains(where: \.isError))
        XCTAssertEqual(store.proposals.count, 1)
        // After a lost answer the client only repeats itself.
        let again = a.call("skills_propose", arguments)
        XCTAssertEqual(again.state, "waiting")
        XCTAssertEqual(id(again), id(answers[0]))

        XCTAssertEqual(a.call("skills_propose", add(mine, key: "1", body: "Other.")).code, "request_conflict")
        XCTAssertEqual(b.call("skills_propose", arguments).code, "session_mismatch")
        XCTAssertEqual(status(b, id(again)).code, "request_not_found")
        XCTAssertEqual(b.call("request_cancel", ["session": .string(theirs), "request_id": .string(id(again)), "request_key": .string("c")]).code,
                       "request_not_found")
        XCTAssertEqual(store.proposals.count, 1)
        // The same key of another session is another request, and both come from different connections.
        XCTAssertEqual(b.call("skills_propose", add(theirs, key: "1")).state, "waiting")
        XCTAssertEqual(Set(store.senders.map(\.connection)).count, 2)
        store.decide(0, .denied)
        XCTAssertTrue(eventually { self.status(a, self.id(again)).state == "denied" })
        XCTAssertEqual(a.call("skills_propose", arguments).state, "denied", "a repetition proposes nothing")
        XCTAssertEqual(store.proposals.count, 2)
        XCTAssertEqual(store.endedProposals, 1)
    }

    func testOnlyTheExactArgumentsOfAnOperationAreTakenIn() throws {
        let client = try MCPTestClient(directory)
        defer { client.close() }
        let session = pair(client)
        let text = MCPJSON.string(Self.markdown("film")), mark = MCPJSON.string("mark")
        let cases: [(String, [String: MCPJSON])] = [
            ("invalid_arguments", [:]),
            ("invalid_arguments", ["operation": .string("replace"), "name": .string("film"), "instructions": text]),
            ("invalid_arguments", ["operation": .string("add"), "name": .string("film")]),
            ("invalid_arguments", ["operation": .string("add"), "name": .string("../film"), "instructions": text]),
            ("invalid_arguments", ["operation": .string("add"), "name": .string("film"), "instructions": text, "revision": .int(1)]),
            ("invalid_arguments", ["operation": .string("add"), "name": .string("film"), "instructions": text, "revision": .int(1), "version_id": mark]),
            ("invalid_arguments", ["operation": .string("add"), "name": .string("film"), "instructions": text, "files": .array([])]),
            ("invalid_arguments", ["operation": .string("add"), "name": .string("film"), "instructions": text, "assignments": .object([:])]),
            ("invalid_arguments", ["operation": .string("update"), "name": .string("film"), "instructions": text]),
            ("invalid_arguments", ["operation": .string("update"), "name": .string("film"), "instructions": text, "revision": .int(0), "version_id": mark]),
            ("invalid_arguments", ["operation": .string("update"), "name": .string("film"), "instructions": text, "revision": .string("1"), "version_id": mark]),
            ("invalid_arguments", ["operation": .string("update"), "name": .string("film"), "instructions": text, "revision": .int(1)]),
            ("invalid_arguments", ["operation": .string("update"), "name": .string("film"), "instructions": text, "version_id": mark]),
            ("invalid_arguments", ["operation": .string("update"), "name": .string("film"), "instructions": text, "revision": .int(1), "version_id": .string("")]),
            ("invalid_arguments", ["operation": .string("update"), "name": .string("film"), "instructions": text, "revision": .int(1), "version_id": .int(1)]),
            ("invalid_arguments", ["operation": .string("update"), "name": .string("film"), "instructions": text, "revision": .int(1), "version_id": .string(String(repeating: "a", count: 129))]),
            ("invalid_arguments", ["operation": .string("update"), "name": .string("film"), "revision": .int(1), "version_id": mark]),
            ("invalid_arguments", ["operation": .string("remove"), "name": .string("film")]),
            ("invalid_arguments", ["operation": .string("remove"), "name": .string("film"), "revision": .int(1)]),
            ("invalid_arguments", ["operation": .string("remove"), "name": .string("film"), "version_id": mark]),
            ("invalid_arguments", ["operation": .string("remove"), "name": .string("film"), "revision": .int(1), "version_id": mark, "instructions": text]),
            ("skill_invalid", ["operation": .string("add"), "name": .string("inny"), "instructions": text]),
            ("skill_invalid", ["operation": .string("add"), "name": .string("film"), "instructions": .string("PRIVATE without a header")]),
            ("skill_invalid", ["operation": .string("update"), "name": .string("film"), "revision": .int(1), "version_id": mark,
                               "instructions": .string(Self.markdown("film", String(repeating: "a", count: SkillLimits.maxInstructionBytes)))]),
        ]
        for (index, (code, arguments)) in cases.enumerated() {
            let answer = client.call("skills_propose", arguments.merging(["session": .string(session), "request_key": .string("k\(index)")]) { $1 })
            XCTAssertTrue(answer.isError, "\(index)")
            XCTAssertEqual(answer.code, code, "\(index)")
            XCTAssertFalse(String(describing: answer.body).contains("PRIVATE"))
        }
        XCTAssertEqual(client.call("skills_propose", ["operation": .string("add"), "name": .string("film"), "instructions": text]).code, "session_mismatch")
        XCTAssertEqual(client.call("skills_propose", ["session": .string(session), "operation": .string("add"), "name": .string("film"),
                                                      "instructions": text]).code, "request_key_required")
        XCTAssertEqual(store.proposals.count, 0)

        let taken: [(MCPSkillProposal.Change, [String: MCPJSON])] = [
            (.update(MCPSkillVersion(revision: 3, id: "mark"), markdown: Self.markdown("film")),
             ["operation": .string("update"), "revision": .int(3), "version_id": mark, "instructions": text]),
            (.remove(MCPSkillVersion(revision: 2, id: "mark")), ["operation": .string("remove"), "revision": .int(2), "version_id": mark]),
        ]
        for (index, (change, arguments)) in taken.enumerated() {
            let more: [String: MCPJSON] = ["session": .string(session), "request_key": .string("ok\(index)"), "name": .string("film")]
            XCTAssertEqual(client.call("skills_propose", arguments.merging(more) { $1 }).state, "waiting")
            XCTAssertEqual(store.proposals.last?.change, change)
        }
    }

    func testARefusalSaysOnlyItsCodeInTheFirstAnswer() throws {
        let client = try MCPTestClient(directory)
        defer { client.close() }
        let session = pair(client)
        let codes: [(MCPSkillProposalOutcome.Failure, String)] = [
            (.tooMany, "too_many_proposals"), (.exists, "skill_exists"), (.outdated, "skill_changed"), (.unchanged, "skill_unchanged"),
            (.unavailable, "skill_unavailable"), (.unreadable, "skills_unreadable"),
        ]
        for (failure, code) in codes {
            store.refusal = .failed(failure)
            let answer = client.call("skills_propose", add(session, key: code))
            XCTAssertTrue(answer.isError)
            XCTAssertEqual(answer.code, code)
            XCTAssertEqual(answer.state, "error")
            XCTAssertEqual(status(client, id(answer)).code, code)
        }
        XCTAssertEqual(store.proposals.count, 0)
    }

    func testCancellingEndsOnlyTheOwnProposal() throws {
        let client = try MCPTestClient(directory)
        defer { client.close() }
        let session = pair(client)
        let first = client.call("skills_propose", add(session, key: "1")), second = client.call("skills_propose", add(session, key: "2", name: "inny"))
        XCTAssertTrue(store.senders.allSatisfy { $0.isAllowed() })
        _ = client.call("request_cancel", ["session": .string(session), "request_id": .string(id(first)), "request_key": .string("c")])
        XCTAssertFalse(store.senders[0].isAllowed(), "at once, before the user's side hears about it")
        XCTAssertTrue(store.senders[1].isAllowed())
        XCTAssertTrue(eventually { self.status(client, self.id(first)).state == "interrupted" })
        XCTAssertEqual(status(client, id(second)).state, "waiting")
        XCTAssertEqual(store.endedProposals, 1)
    }

    func testTakingSkillsBackOrDisconnectingEndsProposalsAndNothingBringsThemBack() throws {
        let client = try MCPTestClient(directory, name: "A", connection: "a"), other = try MCPTestClient(directory, name: "B", connection: "b")
        defer { client.close(); other.close() }
        let session = pair(client, [.shelf, .skills]), theirs = pair(other)
        let denied = try MCPTestClient(directory, name: "C", connection: "c")
        defer { denied.close() }
        let without = pair(denied, [.shelf])
        XCTAssertEqual(denied.call("skills_propose", add(without, key: "1")).code, "permission_required")
        XCTAssertEqual(store.proposals.count, 0)

        let sent = client.call("skills_propose", add(session, key: "1"))
        XCTAssertEqual(other.call("skills_propose", add(theirs, key: "1")).state, "waiting")
        let connection = try XCTUnwrap(access.connections.first { $0.name == "A" }?.id)
        // Another consent has nothing to do with it.
        access.set(.shelf, false, for: connection)
        XCTAssertTrue(store.senders[0].isAllowed())
        access.set(.skills, false, for: connection)
        XCTAssertFalse(store.senders[0].isAllowed())
        XCTAssertTrue(store.senders[1].isAllowed())
        XCTAssertTrue(eventually { self.store.endedProposals == 1 && self.store.withdrawals >= 2 })
        XCTAssertEqual(status(client, id(sent)).code, "permission_required")
        access.set(.skills, true, for: connection)
        XCTAssertFalse(store.senders[0].isAllowed(), "a consent given again is another one")
        XCTAssertEqual(client.call("skills_propose", add(session, key: "1")).state, "interrupted")

        XCTAssertEqual(client.call("skills_propose", add(session, key: "2")).state, "waiting")
        access.disconnect(connection)
        XCTAssertFalse(store.senders[2].isAllowed())
        XCTAssertTrue(eventually { self.store.endedProposals == 2 })
        XCTAssertTrue(store.senders[1].isAllowed())
        XCTAssertEqual(client.call("skills_propose", add(session, key: "3")).code, "pairing_required")
        XCTAssertEqual(store.proposals.count, 3)
    }

    /// §4: after its channel closed a proposal may only wait under a permanent pairing, and the old request is over either way.
    func testAClosedChannelEndsAOneTimeProposalButNotAPermanentOne() throws {
        let once = try MCPTestClient(directory, connection: "raz")
        XCTAssertEqual(once.call("skills_propose", add(pair(once), key: "1")).state, "waiting")
        once.close()
        XCTAssertTrue(eventually { !self.store.senders[0].isAllowed() })

        let made = try XCTUnwrap(access.addPermanent(name: "Stałe"))
        let first = try MCPTestClient(directory, connection: made.id.uuidString, secret: made.secret)
        let old = pair(first)
        let sent = first.call("skills_propose", add(old, key: "1"))
        XCTAssertEqual(store.senders[1].connection, .permanent(made.id))
        XCTAssertEqual(store.senders[1].author, "Stałe", "the user's own name for it")
        first.close()
        XCTAssertTrue(eventually { self.store.endedProposals == 2 })
        XCTAssertTrue(store.senders[1].isAllowed())

        // A new channel has the consent, but not the old request.
        let second = try MCPTestClient(directory, connection: made.id.uuidString, secret: made.secret)
        defer { second.close() }
        let new = second.pairStatus()
        XCTAssertEqual(new.state, "paired")
        XCTAssertEqual(status(second, id(sent)).code, "request_not_found")
        XCTAssertEqual(second.call("skills_propose", add(old, key: "1")).code, "session_mismatch")
        XCTAssertEqual(second.call("skills_propose", add(new.session, key: "1")).state, "waiting")

        // The client cancelled before its channel closed: closing doesn't bring that one back.
        let third = try MCPTestClient(directory, connection: made.id.uuidString, secret: made.secret)
        let session = third.pairStatus().session
        let cancelled = third.call("skills_propose", add(session, key: "1"))
        _ = third.call("request_cancel", ["session": .string(session), "request_id": .string(id(cancelled)), "request_key": .string("c")])
        third.close()
        XCTAssertFalse(store.senders[3].isAllowed())

        let withdrawals = store.withdrawals
        access.set(.skills, false, for: .permanent(made.id))
        XCTAssertFalse(store.senders[1].isAllowed(), "also without any channel")
        XCTAssertFalse(store.senders[2].isAllowed())
        XCTAssertTrue(eventually { self.store.withdrawals > withdrawals }, "the store hears about it although no call is open")
    }

    /// Whoever hears of the cancellation asks at once whether the proposal may stay. For a one-time connection the answer has to
    /// be no already then: nothing asks again later.
    func testTheRightOfAOneTimeConnectionIsGoneBeforeItsCallsAreCancelled() throws {
        let made = try XCTUnwrap(access.addPermanent(name: "Stałe"))
        for index in 0..<10 {
            let isPermanent = index % 2 == 1
            let client = try MCPTestClient(directory, connection: isPermanent ? made.id.uuidString : "raz", secret: isPermanent ? made.secret : nil)
            let status = client.pairStatus()
            let session = status.state == "paired" ? status.session : pair(client)
            XCTAssertEqual(client.call("skills_propose", add(session, key: "1")).state, "waiting")
            client.close()
            XCTAssertTrue(eventually { self.store.allowedOnCancel[index] != nil })
            XCTAssertEqual(store.allowedOnCancel[index], isPermanent, "\(index)")
            XCTAssertEqual(store.senders[index].isAllowed(), isPermanent, "\(index)")
        }
    }

    func testAMarkBelongsToOneVersionAndOneRunAndGivesAwayNoDigest() throws {
        func record(_ body: String = "Body.", revision: Int = 1, apps: [String] = []) throws -> SkillRevisionRecord {
            SkillRevisionRecord(skillName: "film", revision: revision, manifest: try .compute(files: [("SKILL.md", Data(Self.markdown("film", body).utf8))]),
                                assignments: SkillLocalAssignments(requiredData: ["title"], apps: apps), approvedAt: Date(timeIntervalSince1970: 1_700_000_000))
        }
        let key = MCPSkillVersionKey(), known = try record(), version = key.version(of: known)
        XCTAssertTrue(version.isValid)
        XCTAssertEqual(version.revision, 1)
        XCTAssertEqual(key.version(of: try record()), version)
        XCTAssertEqual(MCPSkillVersion.parse(.object(version.arguments)), version)
        let others = [try record("Other."), try record(revision: 2), try record(apps: ["Safari"])].map { key.version(of: $0).id }
        XCTAssertEqual(Set(others + [version.id]).count, 4)
        XCTAssertNotEqual(MCPSkillVersionKey().version(of: known), version, "another run of the app")
        let plain = [known.combinedDigest, known.folderDigest, known.assignmentsDigest]
        let hex = try XCTUnwrap(Data(base64Encoded: version.id)).map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(hex.count, 64)
        XCTAssertFalse(plain.contains(hex))
        XCTAssertNotEqual(hex, SkillFolderManifest.sha256Hex(Data(known.combinedDigest.utf8)), "a plain hash could be guessed")
    }

    func testAuthoringGuideIsAValidStandaloneProposalAndIsSharedWithTheAgent() throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appending(path: "docs/skills/writing-for-agents/SKILL.md")
        let guide = try SkillDocument.parse(data: Data(contentsOf: file), expectedFolderName: "writing-for-agents")
        XCTAssertTrue(guide.invisibleCharacters.isEmpty)
        let client = try MCPTestClient(directory)
        defer { client.close() }
        let session = pair(client)
        let request = client.call("skills_propose", ["session": .string(session), "request_key": .string("guide"),
            "operation": .string("add"), "name": .string(guide.name), "instructions": .string(guide.rawMarkdown)])
        XCTAssertEqual(request.state, "waiting")
        XCTAssertEqual(store.proposals.first?.markdown, guide.rawMarkdown)
        let tool = try XCTUnwrap(MCPBridge.tools.first { $0["name"] == .string("skills_propose") })
        XCTAssertTrue(try XCTUnwrap(tool["description"]?.string).contains(SkillAuthoring.guidance))
    }

    func testTheSchemaNamesExactlyWhatTheToolTakes() throws {
        XCTAssertEqual(MCPBridge.version, 11, "a cancelled wait reaches the app")
        let tool = try XCTUnwrap(MCPBridge.tools.first { $0["name"] == .string("skills_propose") })
        guard case .object(let properties)? = tool["inputSchema"]?["properties"] else { return XCTFail("no properties") }
        XCTAssertEqual(Set(properties.keys), ["session", "request_key", "operation", "name", "revision", "version_id", "instructions"])
        XCTAssertEqual(properties["version_id"]?["type"], .string("string"))
        XCTAssertEqual(tool["inputSchema"]?["additionalProperties"], .bool(false))
        // Told where it comes from and what it is for.
        for name in ["skills_get", "skills_propose", "skills_run"] {
            let description = MCPBridge.tools.first { $0["name"] == .string(name) }?["description"]?.string
            XCTAssertEqual(description?.contains("version_id"), true, name)
        }
        for code in [MCPErrorCode.skillInvalid, .skillExists, .skillChanged, .skillUnchanged, .tooManyProposals] {
            XCTAssertNotEqual(code.text(in: .polish), code.text(in: .english))
        }
    }
}
