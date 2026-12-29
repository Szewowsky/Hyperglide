import Foundation
import XCTest
@testable import GlideCore

/// What connecting T3 Code needs from the server and the helper: the Shelf's tools, a secret read away from everyone
/// else, and "connected" only after contact. Real helper processes, own folders.
final class MCPT3ConnectionTests: MCPTestCase {
    func testBadArgumentsExplainTheErrorOnStderrWithoutValues() throws {
        for args in [["--connection"], ["--connection", ""], ["--synthetic", "PRIVATE"]] {
            let process = Process(), errors = Pipe(), output = Pipe()
            process.executableURL = MCPTestClient.helper
            process.arguments = args
            process.environment = ["HYPERGLIDE_MCP_TEST_DIRECTORY": directory.path, "CFFIXED_USER_HOME": directory.path,
                                   MCPBridge.secretVariable: "PRIVATE"]
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = output
            process.standardError = errors
            try process.run()
            process.waitUntilExit()
            XCTAssertNotEqual(process.terminationStatus, 0)
            XCTAssertTrue(output.fileHandleForReading.readDataToEndOfFile().isEmpty)
            let message = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            XCTAssertEqual(message.split(separator: "\n").count, 1)
            XCTAssertFalse(message.contains("PRIVATE") || message.contains("--synthetic"))
        }
    }

    func testMissingKeyForPendingGlobalEntryNeverOpensOneTimeCard() throws {
        let app = try MCPTestApp(directory)
        let made = try XCTUnwrap(app.access.addPermanent(name: "T3 Code", projects: .all))
        let client = try MCPTestClient(directory, connection: made.id.uuidString.lowercased())
        defer { client.close() }
        XCTAssertEqual(client.pairStatus().code, "missing_secret")
        XCTAssertTrue(app.shown.isEmpty)
    }

    func testThePublicServerOffersExactlyTheAnnouncedTools() throws {
        let store = ControlledShelfStore()
        let mine = store.addUserText("Syntetyczna notatka")
        let access = MCPAccess(storage: MCPTestStorage())
        nonisolated(unsafe) var cards: [MCPPairingCard?] = []
        let lock = NSLock()
        let server = MCPServer(directory: directory, access: access, trust: MCPPeerTrust(requirement: nil), shelf: store, skills: ControlledSkillStore()) { card in
            lock.withLock { cards.append(card) }
        }
        let all = MCPBridge.tools + MCPTaskTools.tools
        let announced = Set(all.compactMap { $0["name"]?.string })
        XCTAssertEqual(announced, server.toolNames)
        XCTAssertEqual(announced.count, all.count)
        XCTAssertEqual(server.offered, [.shelf, .skills, .tasks])

        try server.start()
        defer { server.stop() }
        for era in MCPTestClient.Era.allCases {
            let client = try MCPTestClient(directory, connection: "id-\(era)", era: era)
            defer { client.close() }
            let status = client.pairStatus()
            XCTAssertTrue(eventually { lock.withLock { cards.last ?? nil }?.code == status.code })
            XCTAssertTrue(server.answer(try XCTUnwrap(lock.withLock { cards.last ?? nil }).id, approve: true, grants: [.shelf]))
            let session = client.pairStatus().session
            XCTAssertFalse(client.call("shelf_list").isError)
            XCTAssertEqual(client.call("shelf_get", ["id": .string(mine.uuidString)]).body["text"], .string("Syntetyczna notatka"))
            let added = client.call("shelf_add", ["session": .string(session), "request_key": .string("1"), "text": .string("Od agenta")])
            XCTAssertEqual(added.state, "done")
            // Every announced name is known to the app: none ends as an unknown tool.
            for name in announced { XCTAssertNotEqual(client.call(name).code, "-32602", name) }
        }
    }

    // MARK: The Keychain

    func testAKeychainThatHangsHoldsUpOnlyChannelsWithASecret() throws {
        let storage = MCPTestStorage()
        let app = try MCPTestApp(directory, storage: storage)
        let made = try XCTUnwrap(app.access.addPermanent(name: "T3 Code"))
        let hang = DispatchSemaphore(value: 0), asked = DispatchSemaphore(value: 0)
        storage.onRead = { item in
            guard case .secret = item else { return }
            asked.signal()
            hang.wait()
        }
        let t3 = try MCPTestClient(directory, connection: made.id.uuidString, secret: made.secret)
        let waiting = t3.sendCall("pair_status")
        XCTAssertEqual(asked.wait(timeout: .now() + 5), .success)

        // Meanwhile the server answers everybody else, from the first word to a tool.
        let other = try MCPTestClient(directory, name: "Inny")
        let began = Date()
        app.answer(other, approve: true, grants: [.shelf])
        XCTAssertFalse(other.call("test_shelf").isError)
        XCTAssertLessThan(Date().timeIntervalSince(began), 2)

        // The one that waits hears why, before it gives up itself, and gets no access.
        XCTAssertEqual(t3.answer(to: waiting).code, "verification_unavailable")
        storage.onRead = nil
        hang.signal()
        // The late answer opens nothing.
        XCTAssertTrue(eventually { t3.pairStatus().state == "waiting" })
        XCTAssertEqual(app.access.connections.first { $0.id == .permanent(made.id) }?.openChannels, 1)
        t3.close()
        XCTAssertTrue(eventually { app.access.connections.first { $0.id == .permanent(made.id) }?.openChannels == 0 })
        other.close()
    }

    func testDisconnectingWhileTheSecretIsBeingReadWins() throws {
        let storage = MCPTestStorage()
        let app = try MCPTestApp(directory, storage: storage)
        let made = try XCTUnwrap(app.access.addPermanent(name: "T3 Code"))
        let hang = DispatchSemaphore(value: 0), asked = DispatchSemaphore(value: 0)
        storage.onRead = { item in
            guard case .secret = item else { return }
            asked.signal()
            hang.wait()
        }
        let t3 = try MCPTestClient(directory, connection: made.id.uuidString, secret: made.secret)
        let waiting = t3.sendCall("pair_status")
        XCTAssertEqual(asked.wait(timeout: .now() + 5), .success)
        app.access.disconnect(.permanent(made.id))
        storage.onRead = nil
        hang.signal()
        XCTAssertEqual(t3.answer(to: waiting).state, "disconnected")
        XCTAssertNil(app.card)
        t3.close()
    }

    func testCatalogAndConcurrentPairingDuringApproval() throws {
        let storage = MCPTestStorage()
        let app = try MCPTestApp(directory, storage: storage)
        let made = try XCTUnwrap(app.access.addPermanent(name: "T3 Code", projects: .all))
        let first = try MCPTestClient(directory, connection: made.id.uuidString, secret: made.secret)
        let other = try MCPTestClient(directory, connection: made.id.uuidString, secret: made.secret)
        defer { first.close(); other.close() }
        XCTAssertNotNil(first.request("tools/list")["result"]?["tools"])
        XCTAssertTrue(app.shown.isEmpty)
        XCTAssertEqual(app.access.connections.first?.openChannels, 0)
        let waiting = first.pairStatus()
        XCTAssertEqual(waiting.code?.count, 6)
        XCTAssertTrue(eventually { app.card != nil })
        XCTAssertEqual(other.pairStatus().state, "busy")
        app.advance(seconds: 60)
        let retry = first.pairStatus()
        XCTAssertEqual(retry.state, "waiting")
        XCTAssertTrue(eventually { app.shown.count == 2 && app.card?.code == retry.code })
        let card = try XCTUnwrap(app.card)
        storage.onWrite = {
            let reply = other.pairStatus()
            XCTAssertEqual(reply.state, "busy")
            XCTAssertNil(reply.code)
        }
        XCTAssertTrue(app.server.answer(card.id, approve: true, grants: [.shelf]))
        storage.onWrite = nil
        XCTAssertEqual(app.access.connections.first?.liveChannels, 0)
        XCTAssertNotNil(other.request("tools/list")["result"]?["tools"])
        XCTAssertEqual(app.access.connections.first?.liveChannels, 0)
        XCTAssertEqual(other.pairStatus().state, "paired")
        XCTAssertEqual(app.shown.count, 2)
        XCTAssertTrue(eventually { app.card == nil })
    }

    func testRevokingShelfDuringTwoReadsKeepsSkillsAndNeverResumesOldReads() throws {
        let app = try MCPTestApp(directory)
        let made = try XCTUnwrap(app.access.addPermanent(name: "T3 Code", projects: .all))
        let first = try MCPTestClient(directory, connection: made.id.uuidString, secret: made.secret)
        let second = try MCPTestClient(directory, connection: made.id.uuidString, secret: made.secret)
        defer { app.letSlowFinish(); first.close(); second.close() }
        app.answer(first, approve: true, grants: [.shelf, .skills])
        let pending = [first, second].map { ($0, $0.sendCall("test_stubborn_read")) }
        XCTAssertTrue(eventually { app.done("stubborn") == 2 })
        XCTAssertTrue(app.access.set(.shelf, false, for: .permanent(made.id)))
        XCTAssertTrue(app.access.set(.shelf, true, for: .permanent(made.id)))
        app.letSlowFinish()
        for (client, call) in pending {
            let denied = client.answer(to: call)
            XCTAssertEqual(denied.code, "permission_required")
            XCTAssertNil(denied.body["text"])
            XCTAssertFalse(client.call("test_skills").isError)
            XCTAssertFalse(client.call("test_shelf").isError)
        }
        XCTAssertEqual(app.shown.count, 1)
    }

    func testInterruptedDisconnectCannotOpenACardAfterRestart() throws {
        for steps in 1...5 {
            let storage = MCPTestStorage()
            var app = try MCPTestApp(directory, storage: storage)
            let made = try XCTUnwrap(app.access.addPermanent(name: "T3 Code", projects: .all))
            let first = try MCPTestClient(directory, connection: made.id.uuidString, secret: made.secret)
            app.answer(first, approve: true, grants: [.shelf])
            storage.kill(after: steps)
            app.access.disconnect(.permanent(made.id))
            first.close()
            app.server.stop()
            storage.kill(after: nil)
            app = try MCPTestApp(directory, storage: storage)
            let next = try MCPTestClient(directory, connection: made.id.uuidString, secret: made.secret)
            XCTAssertEqual(next.pairStatus().state, "disconnected", "after \(steps) changes")
            XCTAssertTrue(app.shown.isEmpty)
            next.close()
            app.server.stop()
        }
    }

    func testRememberedKeyStillRequiresCompatibleVersionAndSignedPeers() throws {
        let storage = MCPTestStorage()
        var app = try MCPTestApp(directory, storage: storage)
        let made = try XCTUnwrap(app.access.addPermanent(name: "T3 Code", projects: .all))
        func client(_ requirement: String? = nil) throws -> MCPTestClient {
            try MCPTestClient(directory, connection: made.id.uuidString, secret: made.secret, appRequirement: requirement)
        }
        let first = try client()
        let session = app.answer(first, approve: true, grants: [.skills]).session
        first.close()
        app.server.stop()
        app = try MCPTestApp(directory, version: MCPBridge.version + 1, storage: storage)
        let old = try client()
        XCTAssertEqual(old.pairStatus().code, "version_mismatch")
        XCTAssertTrue(app.shown.isEmpty)
        old.close()
        app.server.stop()
        let other = #"identifier "ktos.inny""#
        app = try MCPTestApp(directory, trust: MCPPeerTrust(requirement: other), storage: storage)
        let refused = try client()
        XCTAssertEqual(refused.pairStatus().code, "helper_untrusted")
        refused.close()
        app.server.stop()
        app = try MCPTestApp(directory, storage: storage)
        let stranger = try client(other)
        XCTAssertEqual(stranger.pairStatus().code, "app_untrusted")
        stranger.close()
        let next = try client()
        XCTAssertEqual(next.pairStatus().state, "paired")
        XCTAssertNotEqual(next.pairStatus().session, session)
        XCTAssertTrue(app.shown.isEmpty)
        next.close()
    }

    // MARK: Contact

    func testConnectedMeansContactAfterTheApproval() throws {
        for era in MCPTestClient.Era.allCases {
            let storage = MCPTestStorage()
            var app = try MCPTestApp(directory, storage: storage)
            let made = try XCTUnwrap(app.access.addPermanent(name: "T3 Code"))
            func shown() -> MCPConnection? { app.access.connections.first { $0.id == .permanent(made.id) } }
            XCTAssertEqual(shown()?.openChannels, 0)

            var client = try MCPTestClient(directory, connection: made.id.uuidString, era: era, secret: made.secret)
            XCTAssertEqual(client.pairStatus().state, "waiting")
            XCTAssertEqual(shown()?.openChannels, 1)
            XCTAssertTrue(eventually { app.card != nil })
            XCTAssertTrue(app.server.answer(try XCTUnwrap(app.card).id, approve: true, grants: [.shelf]))
            XCTAssertEqual(shown()?.isApproved, true)
            XCTAssertEqual(shown()?.liveChannels, 0, "approved, but it has heard nothing yet")
            XCTAssertEqual(client.pairStatus().state, "paired")
            XCTAssertEqual(shown()?.liveChannels, 1)
            client.kill()
            XCTAssertTrue(eventually { shown()?.openChannels == 0 && shown()?.liveChannels == 0 })

            // After a restart the consent is back, the contact isn't.
            app.server.stop()
            app = try MCPTestApp(directory, storage: storage)
            XCTAssertEqual(shown()?.isApproved, true)
            XCTAssertEqual(shown()?.liveChannels, 0)
            client = try MCPTestClient(directory, connection: made.id.uuidString, era: era, secret: made.secret)
            XCTAssertEqual(client.call("test_effect", ["session": .string("wrong")]).code, "session_mismatch")
            XCTAssertEqual(shown()?.liveChannels, 0, "a refused request did not establish contact")
            XCTAssertFalse(client.call("test_shelf").isError)
            XCTAssertEqual(shown()?.liveChannels, 1)

            // A refused call is no contact worth showing, and everything taken back ends it.
            app.access.disconnect(.permanent(made.id))
            XCTAssertNil(shown())
            XCTAssertEqual(client.pairStatus().state, "disconnected")
            client.close()
            app.server.stop()
        }
    }

    func testOneConnectionPerNameAndItsSecretOnlyUntilTheApproval() throws {
        let storage = MCPTestStorage()
        let app = try MCPTestApp(directory, storage: storage)
        let made = try XCTUnwrap(app.access.addPermanent(name: "T3 Code"))
        storage.clearLog()
        XCTAssertNil(app.access.addPermanent(name: "T3 Code"))
        XCTAssertEqual(storage.log, [], "nothing was written for a second one")
        XCTAssertEqual(app.access.connections.count, 1)
        XCTAssertEqual(app.access.secretToHandOver(of: made.id), made.secret)
        XCTAssertNil(app.access.secretToHandOver(of: UUID()))

        let client = try MCPTestClient(directory, connection: made.id.uuidString, secret: made.secret)
        app.answer(client, approve: true, grants: [])
        XCTAssertNil(app.access.secretToHandOver(of: made.id))
        app.access.disconnect(.permanent(made.id))
        XCTAssertNil(app.access.secretToHandOver(of: made.id))
        XCTAssertNil(storage[.secret(made.id)])

        // The next one starts from nothing: another id, another secret, no consent.
        let next = try XCTUnwrap(app.access.addPermanent(name: "T3 Code"))
        XCTAssertNotEqual(next.id, made.id)
        XCTAssertNotEqual(next.secret, made.secret)
        XCTAssertEqual(client.pairStatus().state, "disconnected")
        let mixed = try MCPTestClient(directory, connection: next.id.uuidString, secret: made.secret)
        XCTAssertEqual(mixed.pairStatus().state, "disconnected")
        [client, mixed].forEach { $0.close() }
    }

    func testNoNewCardWhileTheUserIsAskedSomethingElse() throws {
        let app = try MCPTestApp(directory)
        let client = try MCPTestClient(directory)
        app.server.holdCards(true)
        let held = client.pairStatus()
        XCTAssertEqual(held.state, "busy")
        XCTAssertNil(held.body["code"])
        XCTAssertTrue(app.shown.isEmpty)
        app.server.holdCards(false)
        let asked = client.pairStatus()
        XCTAssertEqual(asked.state, "waiting")
        // A card already on screen stays answerable, and an expired one doesn't come back while held.
        app.server.holdCards(true)
        XCTAssertEqual(client.pairStatus().code, asked.code)
        app.advance(seconds: 61)
        XCTAssertEqual(client.pairStatus().state, "busy")
        XCTAssertTrue(eventually { app.card == nil })
        XCTAssertEqual(app.shown.count, 1)
        client.close()
    }
}
