import XCTest
@testable import GlideCore

/// Trial 4 of Preview 11: two controlled clients, each with the real helper process, and the app's end of the socket.
/// Both give the same name and connection id. One speaks MCP from before 2026-07-28, the other the current one.
final class MCPChannelTests: MCPTestCase {
    private func clients() throws -> (MCPTestClient, MCPTestClient) {
        (try MCPTestClient(directory, era: .initialize), try MCPTestClient(directory, era: .metadata))
    }

    func testBeforePairingEveryToolIsListedButOnlyPairStatusWorks() throws {
        for era in MCPTestClient.Era.allCases {
            let app = try MCPTestApp(directory)
            let client = try MCPTestClient(directory, era: era)
            let before = client.request("tools/list")["result"]?["tools"]
            // Only what is ready: the test's own tools aren't advertised.
            guard case .array(let tools)? = before else { return XCTFail("no tools") }
            XCTAssertEqual(tools.map { $0["name"]?.string },
                           ["pair_status", "request_status", "request_cancel", "shelf_list", "shelf_get", "shelf_add",
                            "skills_list", "skills_get", "skills_propose", "skills_run"])

            for tool in ["test_effect", "test_read", "shelf_list", "skills_run", "no_such_tool"] {
                XCTAssertEqual(client.call(tool).code, "pairing_required", tool)
            }
            XCTAssertNil(app.card, "only pair_status asks the user")

            // Neither the public id nor the code opens anything.
            let status = client.pairStatus()
            let guess: [String: MCPJSON] = ["connection": .string("wspolne-id"), "code": .string(status.code ?? ""),
                                            "session": .string(status.session), "request_key": .string("k")]
            XCTAssertEqual(client.call("pair_status", guess).state, "waiting")
            XCTAssertEqual(client.call("test_effect", guess).code, "pairing_required")

            XCTAssertEqual(app.answer(client, approve: true).state, "paired")
            XCTAssertEqual(client.request("tools/list")["result"]?["tools"], before, "the list depends on no consent")
            XCTAssertFalse(client.call("test_read").isError)
            XCTAssertEqual(client.call("no_such_tool").code, "-32602")
            XCTAssertEqual(app.done("effect"), 0)
            client.close()
            app.server.stop()
        }
    }

    func testApprovingOneClientDoesNotOpenTheOtherWithTheSameNameAndID() throws {
        let app = try MCPTestApp(directory)
        let (a, b) = try clients()

        let first = a.pairStatus()
        XCTAssertEqual(first.code?.count, 6)
        XCTAssertTrue(first.code?.allSatisfy(\.isASCII) == true && Int(first.code ?? "") != nil)
        XCTAssertEqual(first.body["expires_in_seconds"], .int(60))
        // One card. The second client gets no code and doesn't wait in a queue.
        let busy = b.pairStatus()
        XCTAssertEqual(busy.state, "busy")
        XCTAssertNil(busy.code)
        XCTAssertEqual(app.answer(a, approve: true).state, "paired")
        XCTAssertEqual(app.shown.count, 1)
        XCTAssertNil(app.card)

        XCTAssertFalse(a.call("test_effect", Self.change(first, key: "1")).isError)
        XCTAssertEqual(b.call("test_effect", Self.change(busy, key: "1")).code, "pairing_required")
        // Not even with the session of the approved one.
        XCTAssertEqual(b.call("test_effect", Self.change(first, key: "1")).code, "pairing_required")
        XCTAssertEqual(app.done("effect"), 1)

        // The second needs its own code and approval, and even then the first one's session isn't its own.
        XCTAssertEqual(app.answer(b, approve: true).state, "paired")
        XCTAssertNotEqual(first.session, busy.session)
        XCTAssertEqual(b.call("test_effect", Self.change(first, key: "2")).code, "session_mismatch")
        XCTAssertEqual(app.done("effect"), 1)
        XCTAssertFalse(b.call("test_effect", Self.change(busy, key: "1")).isError, "keys belong to a session")
        XCTAssertEqual(app.done("effect"), 2)

        // One ends, the other stays.
        a.close()
        XCTAssertEqual(b.pairStatus().state, "paired")
        XCTAssertEqual(Set(app.shown.map(\.clientName)), ["Klient testowy"])
        XCTAssertEqual(Set(app.shown.map(\.connectionID)), ["wspolne-id"])
        b.close()
    }

    func testRefusalHasNoEffectAndFreesTheCard() throws {
        for era in MCPTestClient.Era.allCases {
            let app = try MCPTestApp(directory)
            let a = try MCPTestClient(directory, era: era)
            let b = try MCPTestClient(directory, era: era)
            let refused = app.answer(a, approve: false)
            XCTAssertEqual(refused.state, "denied")
            XCTAssertNil(refused.code)
            XCTAssertEqual(a.call("test_effect", Self.change(refused, key: "1")).code, "pairing_required")
            XCTAssertEqual(a.pairStatus().state, "denied", "a refused client can't keep asking")
            XCTAssertEqual(app.shown.count, 1)
            XCTAssertEqual(app.done("effect"), 0)

            XCTAssertEqual(app.answer(b, approve: true).state, "paired")
            XCTAssertEqual(a.pairStatus().state, "denied")
            a.close()
            b.close()
            app.server.stop()
        }
    }

    func testCodeLastsSixtySecondsHoweverOftenItIsRead() throws {
        let app = try MCPTestApp(directory)
        let (a, b) = try clients()
        let first = a.pairStatus()
        app.advance(seconds: 59)
        let again = a.pairStatus()
        XCTAssertEqual(again.code, first.code)
        XCTAssertEqual(again.body["expires_in_seconds"], .int(1))
        XCTAssertEqual(b.pairStatus().state, "busy")
        XCTAssertTrue(eventually { app.card != nil })
        let old = try XCTUnwrap(app.card)

        app.advance(seconds: 1)
        XCTAssertFalse(app.server.answer(old.id, approve: true), "a click after the time")
        XCTAssertEqual(a.call("test_effect", Self.change(first, key: "1")).code, "pairing_required")
        // The place is free for the other, whose card a late click on the old one doesn't answer.
        let other = b.pairStatus()
        XCTAssertEqual(other.state, "waiting")
        XCTAssertEqual(other.body["expires_in_seconds"], .int(60))
        XCTAssertFalse(app.server.answer(old.id, approve: true))
        XCTAssertEqual(a.pairStatus().state, "busy")

        app.advance(seconds: 60)
        XCTAssertEqual(app.answer(a, approve: true).state, "paired", "a fresh code after the time")
        XCTAssertEqual(app.shown.count, 3)
        a.close()
        b.close()
    }

    func testUnansweredCardGoesAwayByItself() throws {
        let app = try MCPTestApp(directory, cardLifetime: 300 * NSEC_PER_MSEC)
        let client = try MCPTestClient(directory)
        XCTAssertEqual(client.pairStatus().state, "waiting")
        XCTAssertTrue(eventually { app.shown.count == 1 && app.card == nil })
        client.close()
    }

    func testThreeSessionsInARowEachNeedTheirOwnApproval() throws {
        let app = try MCPTestApp(directory)
        for era in MCPTestClient.Era.allCases {
            var sessions: Set<String> = []
            for _ in 1...3 {
                let client = try MCPTestClient(directory, era: era)
                XCTAssertEqual(client.call("test_read").code, "pairing_required")
                let status = app.answer(client, approve: true)
                XCTAssertEqual(status.state, "paired")
                XCTAssertFalse(client.call("test_effect", Self.change(status, key: "1")).isError)
                for old in sessions {
                    let stale: [String: MCPJSON] = ["session": .string(old), "request_key": .string("1")]
                    XCTAssertEqual(client.call("test_effect", stale).code, "session_mismatch")
                }
                sessions.insert(status.session)
                client.close()
            }
            XCTAssertEqual(sessions.count, 3)
        }
        XCTAssertEqual(app.done("effect"), 6)
        XCTAssertEqual(app.shown.count, 6)
    }

    func testThreeSessionsAtOnceStaySeparate() throws {
        for era in MCPTestClient.Era.allCases {
            let app = try MCPTestApp(directory)
            let all = try (1...3).map { _ in try MCPTestClient(directory, era: era) }
            let approved = app.answer(all[1], approve: true)
            XCTAssertEqual(app.answer(all[2], approve: false).state, "denied")
            // Each in the middle of something else.
            let slow = all[1].sendCall("test_slow", Self.change(approved, key: "1"))
            XCTAssertEqual(all[0].pairStatus().state, "waiting")
            XCTAssertEqual(all[2].call("test_read").code, "pairing_required")
            XCTAssertEqual(all[1].pairStatus().state, "paired", "a channel answers while its own work goes on")
            app.letSlowFinish()
            XCTAssertEqual(all[1].answer(to: slow).state, "done")
            XCTAssertEqual(all[0].call("test_read").code, "pairing_required")
            XCTAssertEqual(app.done("read"), 0)
            all.forEach { $0.close() }
            app.server.stop()
        }
    }

    func testRepeatedRequestIsNotDoneAgain() throws {
        let app = try MCPTestApp(directory)
        for era in MCPTestClient.Era.allCases {
            let client = try MCPTestClient(directory, era: era)
            let status = app.answer(client, approve: true)
            let before = app.done("effect")
            let result = client.call("test_effect", Self.change(status, key: "1"))
            XCTAssertEqual(client.call("test_effect", Self.change(status, key: "1")), result)
            XCTAssertEqual(client.call("test_effect", Self.change(status, key: "1", value: "b")).code, "request_conflict")
            XCTAssertEqual(client.call("test_slow", Self.change(status, key: "1")).code, "request_conflict")
            for incomplete in [["session": MCPJSON.string(status.session)], ["request_key": .string("2")], [:]] {
                XCTAssertTrue(client.call("test_effect", incomplete).isError)
            }
            XCTAssertEqual(app.done("effect"), before + 1)
            client.close()
        }
    }

    /// The client stops waiting, as at the end of its turn. Only closing the connection stops the work.
    func testEndOfTurnKeepsWorkGoingAndClosingStopsIt() throws {
        for era in MCPTestClient.Era.allCases {
            let app = try MCPTestApp(directory)
            var client = try MCPTestClient(directory, era: era)
            var status = app.answer(client, approve: true)
            let slow = client.sendCall("test_slow", Self.change(status, key: "1"))
            XCTAssertTrue(eventually { app.done("first step") == 1 })
            client.cancel(slow)
            XCTAssertEqual(client.call("test_slow", Self.change(status, key: "1")).state, "running", "the next turn asks again")
            app.letSlowFinish()
            XCTAssertTrue(eventually { app.done("second step") == 1 })
            XCTAssertTrue(eventually { client.call("test_slow", Self.change(status, key: "1")).state == "done" })
            XCTAssertNil(client.message(id: .int(Int64(slow)), timeout: 0), "a cancelled request gets no answer")
            XCTAssertEqual(app.done("first step"), 1)
            client.close()
            app.server.stop()

            let next = try MCPTestApp(directory)
            client = try MCPTestClient(directory, era: era)
            status = next.answer(client, approve: true)
            _ = client.sendCall("test_slow", Self.change(status, key: "1"))
            XCTAssertTrue(eventually { next.done("first step") == 1 })
            client.close()
            XCTAssertTrue(eventually { next.done("stopped") == 1 })
            XCTAssertEqual(next.done("second step"), 0)
            next.server.stop()
        }
    }

    func testKilledHelperTakesItsCardAndWorkWithIt() throws {
        for era in MCPTestClient.Era.allCases {
            let app = try MCPTestApp(directory)
            let asking = try MCPTestClient(directory, era: era)
            XCTAssertEqual(asking.pairStatus().state, "waiting")
            XCTAssertTrue(eventually { app.card != nil })
            let card = try XCTUnwrap(app.card)
            asking.kill()
            XCTAssertTrue(eventually { app.card == nil })
            XCTAssertFalse(app.server.answer(card.id, approve: true))

            let working = try MCPTestClient(directory, era: era)
            let status = app.answer(working, approve: true)
            _ = working.sendCall("test_slow", Self.change(status, key: "1"))
            XCTAssertTrue(eventually { app.done("first step") == 1 })
            working.kill()
            XCTAssertTrue(eventually { app.done("stopped") == 1 })
            XCTAssertEqual(app.done("second step"), 0)

            // The client starts a new helper: nothing of the old one is left to it.
            let restarted = try MCPTestClient(directory, era: era)
            XCTAssertEqual(restarted.call("test_slow", Self.change(status, key: "1")).code, "pairing_required")
            XCTAssertEqual(app.done("first step"), 1)
            restarted.close()
            app.server.stop()
        }
    }

    func testRestartOfTheAppNeedsPairingAgainAndRepeatsNothing() throws {
        for era in MCPTestClient.Era.allCases {
            let app = try MCPTestApp(directory)
            let client = try MCPTestClient(directory, era: era)
            let old = app.answer(client, approve: true)
            let slow = client.sendCall("test_slow", Self.change(old, key: "1"))
            XCTAssertTrue(eventually { app.done("first step") == 1 })
            app.server.stop()
            XCTAssertEqual(client.answer(to: slow).code, "channel_lost")
            XCTAssertEqual(client.pairStatus().code, "app_not_running")

            let restarted = try MCPTestApp(directory)
            XCTAssertEqual(client.call("test_slow", Self.change(old, key: "1")).code, "pairing_required")
            let new = restarted.answer(client, approve: true)
            XCTAssertNotEqual(new.session, old.session)
            XCTAssertEqual(client.call("test_slow", Self.change(old, key: "1")).code, "session_mismatch")
            XCTAssertEqual(restarted.done("first step"), 0)
            XCTAssertEqual(app.done("second step"), 0)
            client.close()
            restarted.server.stop()
        }
    }

    /// The app was updated under a helper that keeps running, then a matching one came back.
    func testDifferentVersionsRefuseEachOther() throws {
        for era in MCPTestClient.Era.allCases {
            let app = try MCPTestApp(directory)
            let client = try MCPTestClient(directory, era: era)
            let old = app.answer(client, approve: true)
            app.server.stop()
            for version in [MCPBridge.version + 1, MCPBridge.version - 1] {
                let other = try MCPTestApp(directory, version: version)
                XCTAssertEqual(client.pairStatus().code, "version_mismatch")
                XCTAssertEqual(client.call("test_effect", Self.change(old, key: "1")).code, "version_mismatch")
                XCTAssertTrue(other.shown.isEmpty)
                XCTAssertEqual(other.done("effect"), 0)
                other.server.stop()
            }
            let same = try MCPTestApp(directory)
            XCTAssertEqual(client.pairStatus().state, "waiting", "no approval survives")
            client.close()
            same.server.stop()
        }
    }

    func testWithoutTheAppTheHelperOnlySaysSo() throws {
        for era in MCPTestClient.Era.allCases {
            let client = try MCPTestClient(directory, era: era)
            XCTAssertNotNil(client.request("tools/list")["result"]?["tools"])
            XCTAssertEqual(client.pairStatus().code, "app_not_running")
            XCTAssertEqual(client.call("test_effect").code, "app_not_running")
            XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path), "it creates nothing")
            client.close()
        }
    }

    // MARK: MCP itself

    func testBothErasOfTheProtocol() throws {
        let current = try MCPTestClient(directory, era: .metadata)
        let found = current.request("server/discover")["result"]
        XCTAssertEqual(found?["supportedVersions"], .array((["2026-07-28"] + MCPHelper.legacy).map(MCPJSON.string)))
        XCTAssertEqual(found?["resultType"], .string("complete"))
        let list = current.request("tools/list")["result"]
        XCTAssertEqual(list?["cacheScope"], .string("private"))
        XCTAssertEqual(list?["ttlMs"], .int(0))
        XCTAssertEqual(current.request("prompts/list")["error"]?["code"], .int(-32601))

        let meta = #""io.modelcontextprotocol/protocolVersion""#
        for (line, id, code) in [
            (#"{"jsonrpc":"2.0","id":"v","method":"tools/list","params":{"_meta":{\#(meta):"1900-01-01"}}}"#, MCPJSON.string("v"), -32022),
            (#"{"jsonrpc":"2.0","id":"c","method":"tools/list","params":{"_meta":{\#(meta):"2026-07-28"}}}"#, .string("c"), -32602),
            (#"{"jsonrpc":"2.0","id":"n","method":"tools/call","params":{"name":"pair_status"}}"#, .string("n"), -32602),
            ("{nonsense", .null, -32700),
        ] {
            current.writeRaw(line)
            XCTAssertEqual(current.message(id: id)?["error"]?["code"], .int(Int64(code)), line)
        }
        current.close()

        for (asked, given) in [("2025-06-18", "2025-06-18"), ("2025-03-26", "2025-11-25"), ("1900-01-01", "2025-11-25")] {
            let client = try MCPTestClient(directory, era: .initialize)
            XCTAssertEqual(client.request("initialize", ["protocolVersion": .string(asked)])["result"]?["protocolVersion"], .string(given))
            XCTAssertEqual(client.request("ping")["result"], .object([:]))
            client.close()
        }
    }
}
