import os
import XCTest
@testable import GlideCore

/// Stands for the user and the app: keeps every start it was asked for, and ends it only when told.
private final class ControlledStarter: MCPSkillStarter, @unchecked Sendable {
    private struct Asked {
        let start: MCPSkillStart
        let permit: @Sendable () -> Bool
        let report: @Sendable (MCPSkillStage) -> Void
        var end: MCPSkillEnd?
    }

    private let lock = NSLock()
    private var asked: [Asked] = []

    var starts: [MCPSkillStart] { lock.withLock { asked.map(\.start) } }
    func isAllowed(_ index: Int) -> Bool { lock.withLock { asked[index].permit }() }
    func report(_ index: Int, _ stage: MCPSkillStage) { lock.withLock { asked[index].report }(stage) }
    func finish(_ index: Int, _ end: MCPSkillEnd) { lock.withLock { asked[index].end = end } }

    func startSkillForMCP(_ start: MCPSkillStart, checkPermit: @escaping @Sendable () -> Bool,
                          report: @escaping @Sendable (MCPSkillStage) -> Void) async -> MCPSkillEnd {
        let index = lock.withLock {
            asked.append(Asked(start: start, permit: checkPermit, report: report))
            return asked.count - 1
        }
        while checkPermit() {
            if let end = lock.withLock({ asked[index].end }) { return end }
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
        return .interrupted
    }
}

/// `skills_run` from two controlled clients, each the real helper as its own process, to the app's side with a user that is
/// played here. No window, Shelf or skill is real.
final class MCPSkillStartTests: MCPTestCase {
    private let starter = ControlledStarter()
    private let shown = OSAllocatedUnfairLock<MCPPairingCard?>(initialState: nil)
    private var access: MCPAccess!
    private var server: MCPServer!
    private static let entry = UUID().uuidString.lowercased()

    override func tearDownWithError() throws {
        server?.stop()
        L10n.setSelection(.system)
        try super.tearDownWithError()
    }

    private func begin(starter: MCPSkillStarter?) throws {
        access = MCPAccess(storage: MCPTestStorage())
        server = MCPServer(directory: directory, access: access, trust: MCPPeerTrust(requirement: nil), shelf: ControlledShelfStore(),
                           skills: ControlledSkillStore(), starter: starter) { [shown] card in shown.withLock { $0 = card } }
        try server.start()
    }

    private func paired(_ grants: Set<MCPGrant>, name: String = "Klient") throws -> (client: MCPTestClient, session: String) {
        let client = try MCPTestClient(directory, name: name)
        let status = client.pairStatus()
        XCTAssertTrue(eventually { self.shown.withLock { $0?.code } == status.code })
        XCTAssertTrue(server.answer(try XCTUnwrap(shown.withLock { $0?.id }), approve: true, grants: grants))
        return (client, client.pairStatus().session)
    }

    private func start(_ session: String, key: String = "1", changing changes: [String: MCPJSON?] = [:]) -> [String: MCPJSON] {
        var arguments: [String: MCPJSON] = ["session": .string(session), "request_key": .string(key), "name": .string("youtube-studio"),
                                            "revision": .int(2), "version_id": .string("znacznik-2"), "goal": .string("SEKRET-CEL")]
        for (name, value) in changes { arguments[name] = value }
        return arguments
    }

    private static func material(_ key: String = "title", _ type: String = "text", _ id: String = entry) -> MCPJSON {
        .object(["key": .string(key), "type": .string(type), "id": .string(id)])
    }

    private func status(_ client: MCPTestClient, _ request: MCPTestClient.Answer) -> MCPTestClient.Answer {
        client.call("request_status", ["request_id": request.body["request_id"] ?? .null])
    }

    func testAStartAnswersAtOnceAndARepeatedOneStartsNothingAgain() throws {
        try begin(starter: starter)
        let (a, mine) = try paired([.skills, .shelf], name: "SEKRET-KLIENT"), (b, other) = try paired([.skills, .shelf])
        let arguments = start(mine, changing: ["arguments": .object(["b": .string("SEKRET-2"), "a": .string("SEKRET-1")]),
                                               "materials": .array([Self.material(), Self.material("thumbnail", "image")])])
        let first = a.call("skills_run", arguments)
        XCTAssertFalse(first.isError)
        XCTAssertEqual(first.state, "waiting", "nobody has answered yet")
        let id = try XCTUnwrap(first.body["request_id"]?.string.flatMap(UUID.init(uuidString:)))
        XCTAssertTrue(eventually { self.starter.starts.count == 1 })
        XCTAssertEqual(starter.starts[0], MCPSkillStart(
            client: "SEKRET-KLIENT", name: "youtube-studio", version: MCPSkillVersion(revision: 2, id: "znacznik-2"), goal: "SEKRET-CEL",
            arguments: [.init(name: "a", value: "SEKRET-1"), .init(name: "b", value: "SEKRET-2")],
            materials: [.init(role: .title, id: UUID(uuidString: Self.entry)!), .init(role: .thumbnail, id: UUID(uuidString: Self.entry)!)]))

        // The lost answer, asked for again, also at the same time.
        let again = (0..<5).map { _ in a.sendCall("skills_run", arguments) }.map { a.answer(to: $0) }
        XCTAssertEqual(Set(again.compactMap { $0.body["request_id"]?.string }), [id.uuidString.lowercased()])
        XCTAssertEqual(a.call("skills_run", start(mine, changing: ["goal": .string("inny")])).code, "request_conflict")
        for request in ["request_status", "request_cancel"] {
            XCTAssertEqual(b.call(request, ["session": .string(other), "request_id": .string(id.uuidString), "request_key": .string("x")]).code, "request_not_found")
        }
        XCTAssertEqual(b.call("skills_run", arguments).code, "session_mismatch")

        for (stage, name) in [(MCPSkillStage.inReview, "in_review"), (.running, "running"), (.inReview, "in_review")] {
            starter.report(0, stage)
            XCTAssertTrue(eventually { self.status(a, first).state == name }, name)
        }
        starter.finish(0, .yourTurn)
        XCTAssertTrue(eventually { self.status(a, first).state == "your_turn" })
        starter.report(0, .running)
        XCTAssertEqual(a.call("skills_run", arguments).body, .object(["request_id": .string(id.uuidString.lowercased()), "state": .string("your_turn")]))
        XCTAssertEqual(starter.starts.count, 1, "nothing was started twice")
    }

    func testEveryEndIsOnlyAStateAndAGeneralCodeInBothLanguages() throws {
        try begin(starter: starter)
        let (client, session) = try paired([.skills, .shelf])
        let ends: [(MCPSkillEnd, String, String?)] = [
            (.denied, "denied", nil), (.expired, "expired", nil), (.yourTurn, "your_turn", nil), (.interrupted, "interrupted", nil),
            (.failed(.busy), "error", "busy"), (.failed(.unsupported), "error", "start_unsupported"), (.failed(.skillUnavailable), "error", "skill_unavailable"),
            (.failed(.skillChanged), "error", "skill_changed"), (.failed(.roleRefused), "error", "role_refused"), (.failed(.incomplete), "error", "skill_incomplete"),
        ]
        var index = 0
        for language in [InterfaceLanguage.polish, .english] {
            L10n.setSelection(language)
            for (end, state, code) in ends {
                let request = client.call("skills_run", start(session, key: "\(index)", changing: ["materials": .array([Self.material()])]))
                XCTAssertTrue(eventually { self.starter.starts.count == index + 1 })
                starter.finish(index, end)
                XCTAssertTrue(eventually { self.status(client, request).state == state }, state)
                let answer = status(client, request)
                XCTAssertEqual(answer.isError, code != nil)
                XCTAssertEqual(answer.code, code)
                guard case .object(let body) = answer.body else { return XCTFail("no object") }
                XCTAssertTrue(Set(body.keys).isSubset(of: ["request_id", "state", "code", "message"]), "\(body.keys)")
                let text = String(decoding: MCPJSON.line(answer.body), as: UTF8.self)
                for secret in ["SEKRET", "youtube-studio", "znacznik", Self.entry, "/"] { XCTAssertFalse(text.contains(secret), "\(secret) in \(text)") }
                index += 1
            }
        }
    }

    func testWrongArgumentsAreRefusedAtOnceWithoutAskingAnyone() throws {
        try begin(starter: starter)
        let (client, session) = try paired([.skills, .shelf])
        let refused: [(String, [String: MCPJSON?], String)] = [
            ("no name", ["name": MCPJSON?.none], "invalid_arguments"), ("path as a name", ["name": .string("../sekret")], "invalid_arguments"),
            ("no revision", ["revision": MCPJSON?.none], "invalid_arguments"), ("revision 0", ["revision": .int(0)], "invalid_arguments"),
            ("revision as text", ["revision": .string("2")], "invalid_arguments"), ("half a revision", ["revision": .double(1.5)], "invalid_arguments"),
            ("no mark", ["version_id": MCPJSON?.none], "invalid_arguments"), ("empty mark", ["version_id": .string("")], "invalid_arguments"),
            ("a number as a mark", ["version_id": .int(2)], "invalid_arguments"), ("too long a mark", ["version_id": .string(String(repeating: "x", count: 129))], "invalid_arguments"),
            ("no goal", ["goal": MCPJSON?.none], "invalid_arguments"), ("blank goal", ["goal": .string(" \n")], "invalid_arguments"),
            ("unknown field", ["command": .string("rm")], "invalid_arguments"), ("arguments as a list", ["arguments": .array([])], "invalid_arguments"),
            ("a number as an argument", ["arguments": .object(["a": .int(1)])], "invalid_arguments"),
            ("nameless argument", ["arguments": .object([" ": .string("x")])], "invalid_arguments"),
            ("too long together", ["goal": .string(String(repeating: "ż", count: 2000)), "arguments": .object(["a": .string(String(repeating: "x", count: 96))])], "start_too_long"),
            ("unknown role", ["materials": .array([Self.material("category")])], "role_refused"),
            ("label instead of a key", ["materials": .array([Self.material("Tytuł")])], "role_refused"),
            ("text as a thumbnail", ["materials": .array([Self.material("thumbnail", "text")])], "role_refused"),
            ("image as a title", ["materials": .array([Self.material("title", "image")])], "role_refused"),
            ("unknown type", ["materials": .array([Self.material("title", "video")])], "role_refused"),
            ("the same role twice", ["materials": .array([Self.material(), Self.material()])], "role_refused"),
            ("path instead of an identifier", ["materials": .array([Self.material("title", "text", "/etc/passwd")])], "invalid_arguments"),
            ("value instead of an identifier", ["materials": .array([.object(["key": .string("title"), "type": .string("text"), "value": .string("SEKRET")])])], "invalid_arguments"),
            ("materials as an object", ["materials": .object(["title": .string(Self.entry)])], "invalid_arguments"),
        ]
        for (index, (name, changes, code)) in refused.enumerated() {
            let answer = client.call("skills_run", start(session, key: "zla-\(index)", changing: changes))
            XCTAssertTrue(answer.isError, name)
            XCTAssertEqual(answer.code, code, name)
            XCTAssertNil(answer.body["request_id"], "\(name) is no request")
            XCTAssertFalse(String(decoding: MCPJSON.line(answer.body), as: UTF8.self).contains("SEKRET"), name)
        }
        XCTAssertEqual(client.call("skills_run", start("obca")).code, "session_mismatch")
        XCTAssertEqual(client.call("skills_run", start(session, changing: ["request_key": MCPJSON?.none])).code, "request_key_required")
        XCTAssertEqual(starter.starts, [])
        // Exactly 4 KiB is still accepted.
        let edge = client.call("skills_run", start(session, key: "ok", changing: [
            "goal": .string(String(repeating: "ż", count: 2000)), "arguments": .object(["a": .string(String(repeating: "x", count: 95))])]))
        XCTAssertEqual(edge.state, "waiting")
        XCTAssertTrue(eventually { self.starter.starts.count == 1 })
    }

    func testTheShelfIsNeededOnlyWithItsEntriesAndAllTheTime() throws {
        try begin(starter: starter)
        for grants in [Set<MCPGrant>(), [.shelf], [.skills], [.shelf, .skills]] {
            let (client, session) = try paired(grants), before = starter.starts.count
            // Whether the entries exist, or are written correctly, isn't told without the Shelf.
            for (index, wrong) in [Self.material(), Self.material("category"), .string("x")].enumerated() {
                let answer = client.call("skills_run", start(session, key: "z\(index)", changing: ["materials": .array([wrong])]))
                if grants != [.shelf, .skills] { XCTAssertEqual(answer.code, "permission_required", "\(grants)") }
            }
            let alone = client.call("skills_run", start(session, key: "bez", changing: ["materials": .array([])]))
            XCTAssertEqual(alone.isError, !grants.contains(.skills), "\(grants)")
            let expected = grants == [.skills] ? 1 : grants == [.shelf, .skills] ? 2 : 0
            XCTAssertTrue(eventually { self.starter.starts.count == before + expected }, "\(grants)")
            client.close()
        }
    }

    func testTakingAConsentBackCancellingAndLeavingStopOnlyWhatDependsOnIt() throws {
        try begin(starter: starter)
        let (client, session) = try paired([.skills, .shelf])
        let connection = try XCTUnwrap(access.connections.first?.id)
        let dependent = client.call("skills_run", start(session, key: "polka", changing: ["materials": .array([Self.material()])]))
        XCTAssertTrue(eventually { self.starter.starts.count == 1 })
        let independent = client.call("skills_run", start(session, key: "sam"))
        XCTAssertTrue(eventually { self.starter.starts.count == 2 })

        access.set(.shelf, false, for: connection)
        XCTAssertFalse(starter.isAllowed(0), "at once, before anything else runs")
        XCTAssertTrue(starter.isAllowed(1))
        XCTAssertEqual(status(client, dependent).code, "permission_required")
        XCTAssertEqual(status(client, independent).state, "waiting")
        access.set(.shelf, true, for: connection)
        XCTAssertFalse(starter.isAllowed(0), "given again is another consent")
        XCTAssertTrue(eventually { self.status(client, dependent).state == "interrupted" })

        let cancelled = client.call("request_cancel", ["session": .string(session), "request_id": independent.body["request_id"]!, "request_key": .string("stop")])
        XCTAssertFalse(cancelled.isError)
        XCTAssertFalse(starter.isAllowed(1))
        XCTAssertTrue(eventually { self.status(client, independent).state == "interrupted" })
        starter.finish(1, .yourTurn)
        XCTAssertEqual(client.call("skills_run", start(session, key: "sam")).state, "interrupted", "the old key starts nothing")
        XCTAssertEqual(starter.starts.count, 2)

        _ = client.call("skills_run", start(session, key: "rozlaczenie"))
        XCTAssertTrue(eventually { self.starter.starts.count == 3 })
        client.close()
        XCTAssertTrue(eventually { !self.starter.isAllowed(2) })
    }

    func testWithoutAStarterTheToolOnlySaysSo() throws {
        try begin(starter: nil)
        let (client, session) = try paired([.skills])
        let answer = client.call("skills_run", start(session))
        XCTAssertEqual(answer.code, "start_unsupported")
        XCTAssertNil(answer.body["request_id"])
        XCTAssertEqual(server.offered, [.shelf, .skills, .tasks])
        let tool = try XCTUnwrap(MCPBridge.tools.first { $0["name"] == .string("skills_run") })
        XCTAssertEqual(tool["inputSchema"]?["additionalProperties"], .bool(false))
        guard case .object(let properties)? = tool["inputSchema"]?["properties"] else { return XCTFail("no properties") }
        XCTAssertEqual(Set(properties.keys), ["session", "request_key", "name", "revision", "version_id", "goal", "arguments", "materials"])
        XCTAssertEqual(tool["inputSchema"]?["required"], .array(["session", "request_key", "name", "revision", "version_id", "goal"].map(MCPJSON.string)))
        XCTAssertEqual(tool["inputSchema"]?["properties"]?["materials"]?["items"]?["properties"]?["key"]?["enum"],
                       .array(["title", "tags", "thumbnail", "description", "search"].map(MCPJSON.string)))
    }
}
