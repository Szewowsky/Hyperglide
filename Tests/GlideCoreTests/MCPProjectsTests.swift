import XCTest
@testable import GlideCore

/// A connection declared for selected T3 projects beside one that works in all of them. Two controlled clients, real
/// helper processes, no T3.
final class MCPProjectsTests: MCPTestCase {
    private func limited(_ app: MCPTestApp, _ projects: MCPProjects?, grants: Set<MCPGrant>, era: MCPTestClient.Era) throws -> (id: UUID, client: MCPTestClient) {
        let made = try XCTUnwrap(app.access.addPermanent(name: "T3 Code", projects: projects))
        let client = try MCPTestClient(directory, name: "T3 Code", connection: made.id.uuidString, era: era, secret: made.secret)
        XCTAssertEqual(app.answer(client, approve: true, grants: grants).state, "paired")
        return (made.id, client)
    }

    private func grants(_ access: MCPAccess, _ id: UUID) -> Set<MCPGrant>? { access.connections.first { $0.id == .permanent(id) }?.grants }

    func testAnIndependentClientTakesTheSameConsentAndOnlyThatOne() throws {
        for era in MCPTestClient.Era.allCases {
            let app = try MCPTestApp(directory)
            defer { app.server.stop() }
            let (id, t3) = try limited(app, .selected, grants: [.shelf, .skills], era: era)
            let codex = try MCPTestClient(directory, name: "Codex", connection: "codex", era: era)
            defer { t3.close(); codex.close() }
            // Work that began under the old consent doesn't get its answer.
            let running = t3.sendCall("test_stubborn_read")
            XCTAssertTrue(eventually { app.done("stubborn") == 1 })
            XCTAssertTrue(app.access.connections.independent(of: .permanent(id)).isEmpty)
            XCTAssertEqual(app.answer(codex, approve: true, grants: [.shelf]).state, "paired")
            XCTAssertEqual(t3.answer(to: running).code, "permission_required")
            app.letSlowFinish()
            XCTAssertEqual(t3.call("test_shelf").code, "permission_required", "an open session")
            XCTAssertFalse(t3.call("test_skills").isError, "nobody else has this one")
            XCTAssertFalse(codex.call("test_shelf").isError)
            XCTAssertEqual(app.access.connections.independent(of: .permanent(id)).map(\.name), ["Codex"])

            // Not back by a press, and not by itself after the other one is gone.
            app.access.set(.shelf, true, for: .permanent(id))
            XCTAssertEqual(t3.call("test_shelf").code, "permission_required")
            app.access.disconnect(try XCTUnwrap(app.access.connections.first { $0.name == "Codex" }).id)
            XCTAssertEqual(t3.call("test_shelf").code, "permission_required")
            app.access.set(.shelf, true, for: .permanent(id))
            XCTAssertFalse(t3.call("test_shelf").isError)
        }
    }

    func testAConsentTheOtherOneHasIsNotGivenOnTheCardEither() throws {
        let app = try MCPTestApp(directory)
        defer { app.server.stop() }
        let codex = try MCPTestClient(directory, name: "Codex", connection: "codex")
        defer { codex.close() }
        _ = app.answer(codex, approve: true, grants: [.shelf])
        let (id, t3) = try limited(app, .selected, grants: [.shelf, .skills], era: .metadata)
        defer { t3.close() }
        XCTAssertEqual(grants(app.access, id), [.skills])
        XCTAssertEqual(t3.call("test_shelf").code, "permission_required")
        // The other one gets more later, from the list.
        app.access.set(.skills, true, for: try XCTUnwrap(app.access.connections.first { $0.name == "Codex" }).id)
        XCTAssertEqual(t3.call("test_skills").code, "permission_required")
        XCTAssertEqual(grants(app.access, id), [])
    }

    /// Every project was the declared choice, so nothing is taken. The other one is still named as independent.
    func testAConnectionForAllProjectsOrWithoutAnyKeepsItsConsents() throws {
        for projects in [MCPProjects.all, nil] {
            let app = try MCPTestApp(directory)
            defer { app.server.stop() }
            let (id, t3) = try limited(app, projects, grants: [.shelf], era: .initialize)
            let codex = try MCPTestClient(directory, name: "Codex", connection: "codex")
            defer { t3.close(); codex.close() }
            _ = app.answer(codex, approve: true, grants: [.shelf])
            XCTAssertFalse(t3.call("test_shelf").isError)
            XCTAssertEqual(app.access.connections.first { $0.id == .permanent(id) }?.projects, projects)
            XCTAssertEqual(app.access.connections.independent(of: .permanent(id)).count, 1)
        }
    }

    // MARK: Saved

    private func open(_ access: MCPAccess, _ id: UUID, _ secret: String) -> UUID {
        let channel = UUID()
        access.open(channel, name: "T3 Code", connectionID: id.uuidString, secret: secret)
        return channel
    }

    func testTheChoiceAndWhatWasTakenOutliveARestartAlsoWhenSavingFails() throws {
        for failing in [Set<MCPTestStorage.Store>(), [.registry], [.seal], [.block]] {
            let storage = MCPTestStorage()
            var access = MCPAccess(storage: storage)
            let made = try XCTUnwrap(access.addPermanent(name: "T3 Code", projects: .selected))
            let channel = open(access, made.id, made.secret)
            XCTAssertTrue(access.approve(channel, grants: [.shelf, .skills]))
            let ticket = try XCTUnwrap(access.ticket(for: [.shelf], on: channel))
            nonisolated(unsafe) var withdrawals = 0
            access.onWithdrawal = { withdrawals += 1 }
            let once = UUID()
            access.open(once, name: "Codex", connectionID: "codex", secret: nil)

            storage.refuse(failing)
            let isSaved = access.approve(once, grants: [.shelf])
            XCTAssertEqual(isSaved, failing.isDisjoint(with: [.registry, .seal]), "\(failing)")
            XCTAssertFalse(access.isValid(ticket))
            XCTAssertGreaterThan(withdrawals, 0, "whoever works has to check again")
            XCTAssertEqual(access.ticket(for: [.shelf], on: once) != nil, isSaved)
            storage.refuse([])
            access = MCPAccess(storage: storage)
            // A registry that doesn't match its seal isn't read at all.
            let known = access.connections.first { $0.id == .permanent(made.id) }
            XCTAssertEqual(known?.projects, isSaved ? .selected : nil, "\(failing)")
            XCTAssertEqual(known?.grants ?? [], isSaved ? [.skills] : [], "the one-time client is gone, its effect stays")
            XCTAssertNil(access.ticket(for: [.shelf], on: open(access, made.id, made.secret)))
        }
    }

    func testAnEarlierApprovalCannotEnableAnUnsupportedProjectMode() throws {
        for mode in MCPProjects.allCases {
            let storage = MCPTestStorage()
            let access = MCPAccess(storage: storage)
            let made = try XCTUnwrap(access.addPermanent(name: "T3 Code", projects: mode))
            XCTAssertTrue(access.approve(open(access, made.id, made.secret), grants: [.shelf]))
            let later = MCPAccess(storage: storage, supportedProjects: [mode == .all ? .selected : .all])
            XCTAssertEqual(later.connections.first?.projects, mode)
            XCTAssertEqual(later.connections.first?.isApproved, false)
            XCTAssertNil(later.secretToHandOver(of: made.id))
            XCTAssertNil(later.addPermanent(name: "Another", projects: mode))
            let channel = open(later, made.id, made.secret)
            XCTAssertFalse(later.approve(channel, grants: [.shelf]))
            XCTAssertNil(later.ticket(for: [.shelf], on: channel))
            XCTAssertTrue(later.disconnect(.permanent(made.id)))
        }
    }

    /// Anything the app doesn't know, like a choice of a later version, gives nobody access.
    func testAnUnknownChoiceInTheRegistryAllowsNothing() throws {
        let storage = MCPTestStorage()
        let access = MCPAccess(storage: storage)
        let made = try XCTUnwrap(access.addPermanent(name: "T3 Code", projects: .selected))
        XCTAssertTrue(access.approve(open(access, made.id, made.secret), grants: [.shelf]))
        XCTAssertTrue(storage.registry.contains(#""projects":"selected""#), storage.registry)
        storage[.registry] = Data(storage.registry.replacingOccurrences(of: #""projects":"selected""#, with: #""projects":"wszystko""#).utf8)
        let later = MCPAccess(storage: storage)
        XCTAssertEqual(later.problem, .unconfirmed)
        XCTAssertTrue(later.connections.isEmpty)
    }
}
