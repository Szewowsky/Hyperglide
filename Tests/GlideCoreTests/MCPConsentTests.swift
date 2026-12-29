import XCTest
@testable import GlideCore

/// Consents, requests and disconnecting as two controlled clients see them, each with the real helper process.
final class MCPConsentTests: MCPTestCase {
    private func clients() throws -> (MCPTestClient, MCPTestClient) {
        (try MCPTestClient(directory, era: .initialize), try MCPTestClient(directory, era: .metadata))
    }

    private func id(_ answer: MCPTestClient.Answer) -> String { answer.body["request_id"]?.string ?? "" }
    private func status(_ client: MCPTestClient, _ request: String) -> MCPTestClient.Answer {
        client.call("request_status", ["request_id": .string(request)])
    }
    private func cancel(_ client: MCPTestClient, _ request: String, session: String, key: String? = nil) -> MCPTestClient.Answer {
        client.call("request_cancel", ["request_id": .string(request), "session": .string(session),
                                       "request_key": .string(key ?? "cancel-" + request)])
    }
    /// The connection of the only approved channel with these consents.
    private func connection(_ app: MCPTestApp, _ grants: Set<MCPGrant>) throws -> MCPConnection.ID {
        try XCTUnwrap(app.access.connections.first { $0.isApproved && $0.grants == grants }?.id)
    }

    // MARK: Consents

    func testEveryCombinationOfConsentsForTwoClientsAtOnce() throws {
        let app = try MCPTestApp(directory)
        let tools: [(MCPGrant, String)] = [(.shelf, "test_shelf"), (.skills, "test_skills"), (.recording, "test_recording")]
        for bits in 0..<8 {
            let mine = Set(MCPGrant.ordinary.enumerated().filter { bits & (1 << $0.offset) != 0 }.map(\.element))
            let theirs = Set(MCPGrant.ordinary).subtracting(mine)
            let (a, b) = try clients()
            for (client, grants) in [(a, mine), (b, theirs)] {
                let before = client.pairStatus()
                XCTAssertNil(before.body["access"])
                XCTAssertTrue(eventually { app.card?.code == before.code })
                XCTAssertEqual(app.card?.offered, MCPGrant.ordinary)
                let paired = app.answer(client, approve: true, grants: grants)
                XCTAssertEqual(paired.state, "paired")
                XCTAssertEqual(paired.body["access"], .object(Dictionary(uniqueKeysWithValues: MCPGrant.ordinary.map { ($0.rawValue, .bool(grants.contains($0))) })))
            }
            for (client, grants) in [(a, mine), (b, theirs), (a, mine)] {
                for (grant, tool) in tools {
                    let answer = client.call(tool)
                    XCTAssertEqual(answer.code, grants.contains(grant) ? nil : "permission_required", "\(tool) with \(grants)")
                }
                let session = client.pairStatus()
                XCTAssertEqual(client.call("test_add", Self.change(session, key: "add")).isError, !grants.contains(.shelf))
                // A skill started with entries of the Shelf needs both.
                var run = Self.change(session, key: "run")
                run["materials"] = .string("x")
                XCTAssertEqual(client.call("test_run", run).isError, !grants.isSuperset(of: [.shelf, .skills]), "\(grants)")
            }
            a.close()
            b.close()
        }
        XCTAssertEqual(app.done("shelf"), 12)
        XCTAssertEqual(app.done("add"), 8, "the repeated one isn't added again")
        app.server.stop()
    }

    func testApprovingWithoutAnyConsentAllowsNothingAndRefusalSaysNothingPrivate() throws {
        let app = try MCPTestApp(directory)
        let (a, b) = try clients()
        app.answer(a, approve: true)
        app.answer(b, approve: true, grants: [.shelf])
        let refused = a.call("test_shelf")
        XCTAssertEqual(refused, .init(isError: true, body: .object(["code": .string("permission_required"),
                                                                    "message": .string(MCPErrorCode.permissionRequired.text)])))
        XCTAssertEqual(app.done("shelf"), 0)
        XCTAssertEqual(b.call("test_shelf").body["text"], .string("PRIVATE"))
        a.close()
        b.close()
    }

    func testTakingAConsentBackStopsOnlyWhatDependsOnIt() throws {
        for era in MCPTestClient.Era.allCases {
            let app = try MCPTestApp(directory)
            let client = try MCPTestClient(directory, era: era), other = try MCPTestClient(directory, era: era)
            let session = app.answer(client, approve: true, grants: [.shelf, .skills])
            app.answer(other, approve: true, grants: [.shelf])
            var withShelf = Self.change(session, key: "shelf")
            withShelf["materials"] = .string("x")
            let dependent = client.call("test_run", withShelf), independent = client.call("test_run", Self.change(session, key: "alone"))
            XCTAssertEqual(dependent.state, "running", "started, not waited for")
            XCTAssertTrue(eventually { app.done("first step") == 2 })

            app.access.set(.shelf, false, for: try connection(app, [.shelf, .skills]))
            XCTAssertTrue(eventually { app.done("stopped") == 1 })
            XCTAssertEqual(client.call("test_shelf").code, "permission_required")
            for answer in [status(client, id(dependent)), cancel(client, id(dependent), session: session.session), client.call("test_run", withShelf)] {
                XCTAssertEqual(answer.code, "permission_required", "neither its state nor a repetition")
            }
            XCTAssertEqual(status(client, id(independent)).state, "running")
            XCTAssertFalse(other.call("test_shelf").isError, "another client keeps its own")
            app.letSlowFinish()
            XCTAssertTrue(eventually { self.status(client, self.id(independent)).state == "done" })
            XCTAssertEqual(app.done("second step"), 1)

            // Given again: the interrupted request stays interrupted.
            app.access.set(.shelf, true, for: try connection(app, [.skills]))
            XCTAssertEqual(status(client, id(dependent)).state, "interrupted")
            XCTAssertEqual(client.call("test_run", withShelf).state, "interrupted")
            XCTAssertEqual(app.done("first step"), 2)
            client.close()
            other.close()
            app.server.stop()
        }
    }

    func testOffAndOnAgainDoesNotLetOldWorkContinue() throws {
        let app = try MCPTestApp(directory)
        let client = try MCPTestClient(directory)
        let session = app.answer(client, approve: true, grants: [.skills])
        let run = client.call("test_run", Self.change(session, key: "1"))
        XCTAssertTrue(eventually { app.done("first step") == 1 })
        let connection = try connection(app, [.skills])
        app.access.set(.skills, false, for: connection)
        app.access.set(.skills, true, for: connection)
        app.letSlowFinish()
        XCTAssertTrue(eventually { self.status(client, self.id(run)).state == "interrupted" })
        XCTAssertEqual(app.done("second step"), 0)
        client.close()
    }

    /// The work can't be stopped any more. Its result still doesn't leave the app.
    func testAResultIsNotGivenBackAfterTheConsentIsGone() throws {
        let app = try MCPTestApp(directory)
        let client = try MCPTestClient(directory)
        let session = app.answer(client, approve: true, grants: [.shelf])
        let read = client.sendCall("test_stubborn_read"), add = client.sendCall("test_stubborn_add", Self.change(session, key: "1"))
        XCTAssertTrue(eventually { app.done("stubborn") == 2 })
        let connection = try connection(app, [.shelf])
        app.access.set(.shelf, false, for: connection)
        for call in [read, add] {
            let answer = client.answer(to: call)
            XCTAssertEqual(answer.code, "permission_required", "at once, not when the work ends")
            XCTAssertFalse(String(describing: answer.body).contains("PRIVATE"))
        }
        app.letSlowFinish()
        XCTAssertTrue(eventually { app.done("add") == 1 && app.done("stubborn end") == 1 })
        XCTAssertEqual(client.call("test_stubborn_add", Self.change(session, key: "1")).code, "permission_required")
        // The entry was made before it could be stopped: after a new consent the client learns that, instead of adding it twice.
        app.access.set(.shelf, true, for: connection)
        let known = client.call("test_stubborn_add", Self.change(session, key: "1"))
        XCTAssertEqual(known.state, "done")
        XCTAssertEqual(known.body["result_ids"], .array(app.madeIDs.map(MCPJSON.string)))
        XCTAssertEqual(app.done("add"), 1)
        client.close()
    }

    /// The result is ready and only waits its turn when the consent goes: the last check is right before it leaves.
    func testAResultThatIsAlreadyOnItsWayIsHeldBackToo() throws {
        let app = try MCPTestApp(directory)
        let (a, b) = try clients()
        app.answer(a, approve: true, grants: [.shelf])
        let connection = try connection(app, [.shelf])
        let read = a.sendCall("test_stubborn_read")
        XCTAssertTrue(eventually { app.done("stubborn") == 1 })
        let isBusy = DispatchSemaphore(value: 0), goOn = DispatchSemaphore(value: 0)
        app.onClock = { [weak app] in
            app?.onClock = nil
            isBusy.signal()
            goOn.wait()
        }
        let asking = b.sendCall("pair_status")
        XCTAssertEqual(isBusy.wait(timeout: .now() + 10), .success)
        app.letSlowFinish()
        XCTAssertTrue(eventually { app.done("stubborn end") == 1 })
        usleep(100_000) // until the finished work is in the queue
        app.access.set(.shelf, false, for: connection)
        goOn.signal()
        XCTAssertEqual(a.answer(to: read).code, "permission_required")
        XCTAssertEqual(b.answer(to: asking).state, "waiting")
        a.close()
        b.close()
    }

    // MARK: Requests

    func testOnlyTheOwnerSeesAndCancelsARequest() throws {
        let app = try MCPTestApp(directory)
        let (a, b) = try clients()
        let mine = app.answer(a, approve: true, grants: [.skills]), theirs = app.answer(b, approve: true, grants: [.skills])
        let run = a.call("test_run", Self.change(mine, key: "1"))
        XCTAssertTrue(eventually { app.done("first step") == 1 })
        XCTAssertNotNil(UUID(uuidString: id(run)))

        // The other client's request can't be told from one that never was.
        let unknown = status(b, UUID().uuidString)
        XCTAssertEqual(unknown.code, "request_not_found")
        XCTAssertEqual(status(b, id(run)), unknown)
        XCTAssertEqual(cancel(b, id(run), session: theirs.session), unknown)
        XCTAssertEqual(cancel(b, id(run), session: mine.session).code, "session_mismatch")
        XCTAssertEqual(cancel(a, id(run), session: theirs.session).code, "session_mismatch")
        XCTAssertEqual(status(a, "not an id").code, "request_not_found")
        XCTAssertEqual(status(a, id(run)).state, "running")

        XCTAssertEqual(cancel(a, id(run), session: mine.session).body["cancelling"], .bool(true))
        XCTAssertTrue(eventually { app.done("stopped") == 1 })
        app.letSlowFinish()
        XCTAssertTrue(eventually { self.cancel(a, self.id(run), session: mine.session).state == "interrupted" })
        XCTAssertEqual(status(a, id(run)).state, "interrupted")
        XCTAssertEqual(a.call("test_run", Self.change(mine, key: "1")).state, "interrupted", "a repetition starts nothing")
        XCTAssertEqual(app.done("first step"), 1)
        XCTAssertEqual(app.done("second step"), 0)

        // Cancelling what is finished changes nothing.
        let added = a.call("test_effect", Self.change(mine, key: "2"))
        XCTAssertEqual(cancel(a, id(added), session: mine.session), added)
        a.close()
        b.close()
    }

    func testCancellingAnswersTheCallThatStillWaits() throws {
        let app = try MCPTestApp(directory)
        let client = try MCPTestClient(directory)
        let session = app.answer(client, approve: true)
        let waiting = client.sendCall("test_slow", Self.change(session, key: "1"))
        XCTAssertTrue(eventually { app.done("first step") == 1 })
        // The id of a call without an answer comes from repeating it.
        let known = client.call("test_slow", Self.change(session, key: "1"))
        XCTAssertEqual(known.state, "running")
        XCTAssertEqual(cancel(client, id(known), session: session.session).body["cancelling"], .bool(true))
        XCTAssertEqual(client.answer(to: waiting).state, "interrupted")
        XCTAssertTrue(eventually { app.done("stopped") == 1 })
        client.close()
    }

    func testCancellationWaitsForAnUnstoppableEffectAndSharesTheKeySpace() throws {
        let app = try MCPTestApp(directory)
        let client = try MCPTestClient(directory)
        defer { app.letSlowFinish(); client.close() }
        let session = app.answer(client, approve: true, grants: [.shelf])
        let args = Self.change(session, key: "add")
        let call = client.sendCall("test_stubborn_add", args)
        XCTAssertTrue(eventually { app.done("stubborn") == 1 })
        let request = id(client.call("test_stubborn_add", args))
        XCTAssertEqual(client.call("request_cancel", ["session": .string(session.session), "request_id": .string(request)]).code,
                       "request_key_required")
        XCTAssertEqual(cancel(client, request, session: session.session, key: "add").code, "request_conflict")
        XCTAssertNil(status(client, request).body["cancelling"])
        let stopping = cancel(client, request, session: session.session, key: "stop")
        XCTAssertEqual(stopping.state, "running")
        XCTAssertEqual(stopping.body["cancelling"], .bool(true))
        XCTAssertEqual(status(client, request), stopping)
        XCTAssertEqual(client.call("test_stubborn_add", args), stopping)
        XCTAssertEqual(cancel(client, request, session: session.session, key: "stop"), stopping)
        XCTAssertEqual(client.call("test_effect", Self.change(session, key: "stop")).code, "request_conflict")
        app.letSlowFinish()
        let done = client.answer(to: call)
        XCTAssertEqual(done.state, "done")
        XCTAssertNil(done.body["cancelling"])
        XCTAssertEqual(done.body["result_ids"], .array(app.madeIDs.map(MCPJSON.string)))
        XCTAssertEqual(cancel(client, request, session: session.session, key: "stop"), done)
        XCTAssertEqual(client.call("test_stubborn_add", args), done)
        XCTAssertEqual(app.done("add"), 1)
    }

    func testProgressCanBeCancelledAndCannotOutliveWithdrawal() throws {
        let app = try MCPTestApp(directory)
        let client = try MCPTestClient(directory)
        defer { app.letSlowFinish(); client.close() }
        let session = app.answer(client, approve: true, grants: [.skills])
        let one = id(client.call("test_review", Self.change(session, key: "A")))
        let two = id(client.call("test_review", Self.change(session, key: "B")))
        XCTAssertTrue(eventually { self.status(client, one).state == "in_review" && self.status(client, two).state == "in_review" })
        XCTAssertEqual(cancel(client, one, session: session.session).body["cancelling"], .bool(true))
        XCTAssertTrue(eventually { self.status(client, one).state == "interrupted" })
        let connection = try connection(app, [.skills])
        app.access.set(.skills, false, for: connection)
        XCTAssertTrue(eventually { app.done("stopped") == 2 })
        app.access.set(.skills, true, for: connection)
        XCTAssertTrue(eventually { self.status(client, two).state == "interrupted" })
        XCTAssertEqual(app.done("second step"), 0)
    }

    func testDisconnectDuringAReadDoesNotReturnItsContent() throws {
        let app = try MCPTestApp(directory)
        let client = try MCPTestClient(directory)
        defer { app.letSlowFinish(); client.close() }
        app.answer(client, approve: true, grants: [.shelf])
        let call = client.sendCall("test_stubborn_read")
        XCTAssertTrue(eventually { app.done("stubborn") == 1 })
        app.access.disconnect(try connection(app, [.shelf]))
        let reply = client.answer(to: call)
        XCTAssertEqual(reply.code, "pairing_required")
        XCTAssertNil(reply.body["text"])
        app.letSlowFinish()
        XCTAssertTrue(eventually { app.done("stubborn end") == 1 })
    }

    func testParallelDuplicatesAConflictAndALostAnswer() throws {
        for era in MCPTestClient.Era.allCases {
            let app = try MCPTestApp(directory)
            let client = try MCPTestClient(directory, era: era)
            let session = app.answer(client, approve: true, grants: [.shelf])
            let calls = (0..<10).map { _ in client.sendCall("test_add", Self.change(session, key: "1")) }
            let answers = calls.map { client.answer(to: $0) }
            XCTAssertEqual(Set(answers.map(id)).count, 1)
            XCTAssertEqual(app.done("add"), 1)
            XCTAssertTrue(answers.allSatisfy { !$0.isError && ["running", "done"].contains($0.state) })

            // The client gave up before the answer came, and asks again.
            let lost = client.sendCall("test_add", Self.change(session, key: "2"))
            client.cancel(lost)
            XCTAssertTrue(eventually { client.call("test_add", Self.change(session, key: "2")).state == "done" })
            let again = client.call("test_add", Self.change(session, key: "2"))
            XCTAssertEqual(again.body["result_ids"], .array([.string(app.madeIDs[1])]))
            XCTAssertEqual(status(client, id(again)), again)

            for conflict in [client.call("test_add", Self.change(session, key: "2", value: "other")),
                             client.call("test_effect", Self.change(session, key: "2"))] {
                XCTAssertEqual(conflict.code, "request_conflict")
            }
            XCTAssertEqual(app.done("add"), 2)
            XCTAssertEqual(app.done("effect"), 0)
            client.close()
            app.server.stop()
        }
    }

    // MARK: Time and restart

    func testALateApprovalGivesNoConsent() throws {
        let app = try MCPTestApp(directory)
        let client = try MCPTestClient(directory)
        let session = client.pairStatus()
        XCTAssertTrue(eventually { app.card != nil })
        let card = try XCTUnwrap(app.card)
        app.advance(seconds: 60)
        XCTAssertFalse(app.server.answer(card.id, approve: true, grants: [.shelf]))
        XCTAssertEqual(client.call("test_shelf").code, "pairing_required")
        XCTAssertTrue(app.access.connections.isEmpty)
        XCTAssertNotEqual(client.pairStatus().code, session.code)
        // In time, at the last moment.
        app.advance(seconds: 59)
        app.answer(client, approve: true, grants: [.shelf])
        // The deadline is about the card, not about the consent.
        app.advance(seconds: 3600)
        XCTAssertFalse(client.call("test_shelf").isError)
        client.close()
    }

    func testAfterARestartOldRequestsAreUnknownAndAOneTimeConsentIsGone() throws {
        let storage = MCPTestStorage()
        let app = try MCPTestApp(directory, storage: storage)
        let client = try MCPTestClient(directory)
        let old = app.answer(client, approve: true, grants: [.shelf, .skills])
        let run = client.call("test_run", Self.change(old, key: "1"))
        XCTAssertTrue(eventually { app.done("first step") == 1 })
        app.server.stop()
        XCTAssertTrue(eventually { app.done("stopped") == 1 })

        let next = try MCPTestApp(directory, storage: storage)
        XCTAssertTrue(eventually { client.call("test_shelf").code == "pairing_required" })
        XCTAssertEqual(status(client, id(run)).code, "pairing_required")
        _ = client.pairStatus()
        XCTAssertTrue(eventually { next.card != nil })
        XCTAssertEqual(next.card?.lastGrants, [.shelf, .skills], "a reminder")
        let new = next.answer(client, approve: true)
        XCTAssertEqual(new.body["access"]?["shelf"], .bool(false), "and nothing more")
        next.access.set(.skills, true, for: try connection(next, []))
        XCTAssertEqual(status(client, id(run)).code, "request_not_found")
        XCTAssertEqual(client.call("test_run", Self.change(old, key: "1")).code, "session_mismatch")
        XCTAssertEqual(next.done("first step"), 0)
        client.close()
    }

    func testAskingWhileTheApprovalIsBeingSavedBringsNoSecondCard() throws {
        let storage = MCPTestStorage()
        let app = try MCPTestApp(directory, storage: storage)
        let client = try MCPTestClient(directory)
        var meanwhile: [MCPTestClient.Answer] = []
        XCTAssertEqual(client.pairStatus().state, "waiting")
        XCTAssertTrue(eventually { app.card != nil })
        storage.onWrite = { meanwhile += [client.pairStatus(), client.call("test_shelf")] }
        XCTAssertTrue(app.server.answer(try XCTUnwrap(app.card).id, approve: true, grants: [.shelf]))
        storage.onWrite = nil
        XCTAssertEqual(meanwhile.count, 4)
        XCTAssertEqual(app.access.connections.first?.liveChannels, 0)
        for index in [0, 2] {
            XCTAssertEqual(meanwhile[index].state, "waiting")
            XCTAssertNil(meanwhile[index].code)
            XCTAssertEqual(meanwhile[index + 1].code, "pairing_required", "nothing is allowed before it is saved")
        }
        XCTAssertEqual(client.pairStatus().state, "paired")
        XCTAssertEqual(app.shown.count, 1)
        XCTAssertNil(app.card)
        client.close()
    }

    // MARK: Disconnecting and permanent connections

    func testDisconnectingOneClientLeavesTheOther() throws {
        let app = try MCPTestApp(directory)
        let (a, b) = try clients()
        let session = app.answer(a, approve: true, grants: [.skills])
        app.answer(b, approve: true, grants: [.shelf])
        let run = a.call("test_run", Self.change(session, key: "1"))
        let waiting = a.sendCall("test_slow", Self.change(session, key: "2"))
        XCTAssertTrue(eventually { app.done("first step") == 2 })
        app.access.disconnect(try connection(app, [.skills]))
        XCTAssertEqual(a.answer(to: waiting).code, "pairing_required")
        XCTAssertTrue(eventually { app.done("stopped") == 2 })
        XCTAssertEqual(status(a, id(run)).code, "pairing_required")
        XCTAssertEqual(a.pairStatus().state, "disconnected")
        XCTAssertEqual(a.pairStatus().state, "disconnected", "no new card on this channel")
        XCTAssertEqual(app.shown.count, 2)
        XCTAssertFalse(b.call("test_shelf").isError)
        a.close()
        b.close()
        XCTAssertEqual(app.done("second step"), 0)
    }

    func testIssuingAKeyEndsEarlierOneTimeWorkAndWaitingCardForThatID() throws {
        let app = try MCPTestApp(directory)
        let id = UUID()
        let old = try MCPTestClient(directory, connection: id.uuidString)
        let waiting = try MCPTestClient(directory, connection: id.uuidString)
        defer { app.letSlowFinish(); old.close(); waiting.close() }
        let session = app.answer(old, approve: true, grants: [.shelf, .skills])
        let run = old.call("test_run", Self.change(session, key: "before"))
        XCTAssertTrue(eventually { app.done("first step") == 1 })
        let code = waiting.pairStatus().code
        XCTAssertTrue(eventually { app.card?.code == code })
        let card = try XCTUnwrap(app.card)

        let made = try XCTUnwrap(app.access.addPermanent(name: "T3 Code", id: id, projects: .all))
        XCTAssertTrue(eventually(timeout: 2) { app.card == nil && app.done("stopped") == 1 })
        XCTAssertFalse(app.server.answer(card.id, approve: true, grants: [.shelf]))
        XCTAssertEqual(old.pairStatus().state, "disconnected")
        XCTAssertEqual(waiting.pairStatus().state, "disconnected")
        XCTAssertEqual(status(old, self.id(run)).code, "pairing_required")
        let current = try MCPTestClient(directory, connection: id.uuidString, secret: made.secret)
        defer { current.close() }
        XCTAssertEqual(app.answer(current, approve: true, grants: [.shelf]).state, "paired")
        XCTAssertFalse(current.call("test_shelf").isError)
        XCTAssertEqual(old.call("test_shelf").code, "pairing_required")
        XCTAssertTrue(app.access.disconnect(.permanent(id)))
        for client in [old, waiting, current] {
            XCTAssertEqual(client.pairStatus().state, "disconnected")
            XCTAssertEqual(client.call("test_shelf").code, "pairing_required")
        }
        XCTAssertNil(app.card)
    }

    func testAPermanentConnectionFromItsCardToDisconnecting() throws {
        for era in MCPTestClient.Era.allCases {
            let storage = MCPTestStorage()
            var app = try MCPTestApp(directory, storage: storage)
            let made = try XCTUnwrap(app.access.addPermanent(name: "T3 Code"))
            let directory = directory
            func session(secret: String?) throws -> MCPTestClient { try MCPTestClient(directory, connection: made.id.uuidString, era: era, secret: secret) }

            let first = try session(secret: made.secret)
            XCTAssertEqual(first.call("test_shelf").code, "pairing_required", "a secret is no consent")
            XCTAssertEqual(app.answer(first, approve: true, grants: [.shelf, .skills]).state, "paired")
            XCTAssertEqual(app.shown.last?.isPermanent, true)
            XCTAssertEqual(app.shown.last?.clientName, "T3 Code", "the user's name for it, not the client's")

            // New sessions need no card, and nothing passes between them.
            let second = try session(secret: made.secret)
            let status = second.pairStatus()
            XCTAssertEqual(status.state, "paired")
            XCTAssertNil(status.code)
            XCTAssertNotEqual(status.session, first.pairStatus().session)
            let run = first.call("test_run", Self.change(first.pairStatus(), key: "1"))
            XCTAssertEqual(self.status(second, id(run)).code, "request_not_found")
            XCTAssertEqual(app.shown.count, 1)

            // A missing variable must not silently switch a known entry to one-time approval.
            let stranger = try session(secret: nil), liar = try session(secret: "wrong")
            XCTAssertEqual(liar.pairStatus().state, "disconnected")
            XCTAssertEqual(stranger.call("test_shelf").code, "missing_secret")
            XCTAssertEqual(stranger.pairStatus().code, "missing_secret")
            XCTAssertNil(app.card)
            XCTAssertEqual(app.shown.count, 1)

            // One consent less, for every session at once, and after a restart.
            app.access.set(.shelf, false, for: .permanent(made.id))
            for client in [first, second] {
                XCTAssertEqual(client.call("test_shelf").code, "permission_required")
                XCTAssertFalse(client.call("test_skills").isError)
            }
            app.server.stop()
            app = try MCPTestApp(directory, storage: storage)
            XCTAssertTrue(eventually { first.pairStatus().state == "paired" })
            XCTAssertEqual(first.call("test_shelf").code, "permission_required")
            XCTAssertFalse(first.call("test_skills").isError)
            XCTAssertTrue(app.shown.isEmpty)

            app.access.disconnect(.permanent(made.id))
            XCTAssertEqual(first.pairStatus().state, "disconnected")
            let late = try session(secret: made.secret)
            XCTAssertEqual(late.pairStatus().state, "disconnected")
            XCTAssertEqual(late.call("test_skills").code, "pairing_required")
            XCTAssertTrue(app.shown.isEmpty)
            [first, second, stranger, liar, late].forEach { $0.close() }
            app.server.stop()
        }
    }

    func testASecretThatCouldNotBeReadCanBeCheckedAgain() throws {
        let storage = MCPTestStorage()
        let app = try MCPTestApp(directory, storage: storage)
        let made = try XCTUnwrap(app.access.addPermanent(name: "T3 Code"))
        let client = try MCPTestClient(directory, connection: made.id.uuidString, secret: made.secret)
        defer { client.close() }
        storage.hide([.secret])
        XCTAssertEqual(client.pairStatus().code, "verification_unavailable")
        XCTAssertNil(app.card)
        storage.hide([])
        XCTAssertEqual(client.pairStatus().state, "waiting")
    }

    func testDisconnectingTakesAWaitingCardAway() throws {
        let app = try MCPTestApp(directory)
        let made = try XCTUnwrap(app.access.addPermanent(name: "T3 Code"))
        let client = try MCPTestClient(directory, connection: made.id.uuidString, secret: made.secret)
        XCTAssertEqual(client.pairStatus().state, "waiting")
        XCTAssertTrue(eventually { app.card != nil })
        let card = try XCTUnwrap(app.card)
        app.access.disconnect(.permanent(made.id))
        XCTAssertTrue(eventually { app.card == nil })
        XCTAssertFalse(app.server.answer(card.id, approve: true, grants: [.shelf]))
        XCTAssertEqual(client.pairStatus().state, "disconnected")
        client.close()
    }

    func testAConsentThatCannotBeSavedDisconnectsEveryoneUntilApprovedAgain() throws {
        let storage = MCPTestStorage()
        let app = try MCPTestApp(directory, storage: storage)
        let (a, b) = try clients()
        app.answer(a, approve: true, grants: [.shelf])
        XCTAssertEqual(b.pairStatus().state, "waiting")
        XCTAssertTrue(eventually { app.card != nil })
        storage.refuse([.seal])
        XCTAssertFalse(app.server.answer(try XCTUnwrap(app.card).id, approve: true, grants: [.shelf]))
        XCTAssertEqual(app.access.problem, .notSaved)
        XCTAssertEqual(a.call("test_shelf").code, "pairing_required")
        XCTAssertEqual(b.call("test_shelf").code, "pairing_required")
        XCTAssertEqual(app.done("shelf"), 0)
        storage.refuse([])
        app.answer(b, approve: true, grants: [.shelf])
        XCTAssertFalse(b.call("test_shelf").isError)
        XCTAssertEqual(a.call("test_shelf").code, "pairing_required")
        XCTAssertNil(app.access.problem)
        a.close()
        b.close()
    }
}
