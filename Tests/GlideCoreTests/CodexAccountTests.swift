import os
import XCTest
@testable import GlideCore

/// Hands out the given fake servers, one per launch. Nothing here starts a process or uses real data.
private final class ServerSequence: CodexLauncher, @unchecked Sendable {
    private let lock = NSLock()
    private var servers: [FakeCodexServer]

    init(_ servers: [FakeCodexServer]) { self.servers = servers }

    func launch() throws -> CodexChannel {
        try lock.withLock {
            guard !servers.isEmpty else { throw CodexFailure.launchFailed("no more fake servers") }
            return servers.removeFirst()
        }
    }
}

private struct BrokenCodexLauncher: CodexLauncher {
    func launch() throws -> CodexChannel { throw CodexFailure.launchFailed("NSError") }
}

/// Lets another account be found, then finds no `codex`.
private struct ReplacingLauncher: CodexLauncher {
    let replace: @Sendable () -> Void
    func launch() throws -> CodexChannel {
        replace()
        throw CodexFailure.notInstalled
    }
}

private func fakeServer(account: [String: Any]? = nil, config: [String: Any]? = nil,
                        turn: [FakeCodexServer.Step] = FakeCodexServer.replying("Hello")) -> FakeCodexServer {
    var results = FakeCodexServer.defaultResults
    if let account { results["account/read"] = ["account": account, "requiresOpenaiAuth": true] }
    if let config { results["config/read"] = ["config": config] }
    return FakeCodexServer(turnScript: turn, results: results)
}

private func refreshFlags(_ server: FakeCodexServer) -> [Bool] {
    server.sent.filter { $0["method"] as? String == "account/read" }
        .compactMap { ($0["params"] as? [String: Any])?["refreshToken"] as? Bool }
}

private let setupMethods = ["initialize", "initialized", "config/read", "account/read"]

// MARK: - The check

final class CodexAccountCheckTests: XCTestCase {
    private func check(_ server: FakeCodexServer, refreshing: Bool = false,
                       tracker: CodexAccountTracker = CodexAccountTracker()) async throws -> CodexAccountStatus {
        let status = try await CodexAccountCheck.run(refreshingSession: refreshing,
                                                     launcher: FakeCodexLauncher(server: server), tracker: tracker)
        XCTAssertTrue(server.isClosed, "the process always ends")
        return status
    }

    func testReadsTheConfigurationBeforeTheAccountAndStartsNoConversation() async throws {
        let server = fakeServer()
        let status = try await check(server)
        XCTAssertEqual(status, .chatGPT)
        XCTAssertEqual(server.sentMethods, setupMethods, "no model list, thread, turn, login or logout")
        XCTAssertEqual(refreshFlags(server), [false], "an ordinary check leaves the token alone")
    }

    func testABlockedConfigurationStopsBeforeTheAccount() async throws {
        let configs: [([String: Any], String?)] = [
            (["chatgpt_base_url": "https://evil.example/"], "chatgpt_base_url"),
            (["model_providers": ["openai": ["base_url": "https://evil.example/v1"]]], "model_providers.openai.base_url"),
            (["mcp_servers": "x"], nil),
        ]
        for (config, setting) in configs {
            let server = fakeServer(config: config)
            let status = try await check(server, refreshing: true)
            XCTAssertEqual(status, .configurationRejected(setting: setting))
            XCTAssertEqual(server.sentMethods, ["initialize", "initialized", "config/read"], "\(config)")
        }
    }

    func testEveryKindOfAccountHasItsOwnStatus() async throws {
        let cases: [(String, CodexAccountStatus)] = [
            ("chatgpt", .chatGPT), ("apiKey", .apiKey), ("amazonBedrock", .otherAccount(.amazonBedrock)),
            ("gcp", .otherAccount(.googleCloud)), ("somethingNew", .otherAccount(.unknown)),
        ]
        for (type, expected) in cases {
            let tracker = CodexAccountTracker()
            let status = try await check(fakeServer(account: ["type": type]), tracker: tracker)
            XCTAssertEqual(status, expected, type)
            XCTAssertEqual(tracker.snapshot.status, expected, type)
        }
        let signedOut = FakeCodexServer()
        signedOut.results["account/read"] = ["account": NSNull(), "requiresOpenaiAuth": true]
        let status = try await check(signedOut)
        XCTAssertEqual(status, .signedOut)
        XCTAssertFalse(signedOut.sentMethods.contains { $0.hasPrefix("account/log") }, "never logs in or out by itself")
    }

    func testProgramProblems() async throws {
        let missing = try await CodexAccountCheck.run(refreshingSession: false, launcher: MissingCodexLauncher(),
                                                      tracker: CodexAccountTracker())
        XCTAssertEqual(missing, .notInstalled)
        let broken = try await CodexAccountCheck.run(refreshingSession: false, launcher: BrokenCodexLauncher(),
                                                     tracker: CodexAccountTracker())
        XCTAssertEqual(broken, .programFailed)
        let exits = FakeCodexServer()
        exits.exitMethods = ["initialize"]
        let exited = try await check(exits)
        XCTAssertEqual(exited, .programFailed)
    }

    func testAnUnknownMethodAsksForAnUpdate() async throws {
        for (method, code, message) in [("account/read", -32601, "Method not found"),
                                        ("account/read", -32600, "Invalid request: unknown variant `account/read`, expected one of `initialize`"),
                                        ("config/read", -32601, "Method not found")] {
            let server = FakeCodexServer()
            server.errors[method] = message
            server.errorCodes[method] = code
            let status = try await check(server)
            XCTAssertEqual(status, .updateRequired, "\(method) \(code)")
        }
        let other = FakeCodexServer()
        other.errors["account/read"] = "Invalid request: unknown variant `foo`, expected `account/read` or `login`"
        other.errorCodes["account/read"] = -32600
        let status = try await check(other)
        XCTAssertEqual(status, .unavailable, "another method's name, or the word login, proves nothing")
    }

    func testARefusedConfigReadIsNotAMissingSignIn() async throws {
        let server = FakeCodexServer()
        server.errors["config/read"] = "can't read /Users/someone/unauthorized/config.toml"
        let status = try await check(server)
        XCTAssertEqual(status, .configurationRejected(setting: nil))
        XCTAssertFalse(server.sentMethods.contains("account/read"))
    }

    func testARetryRenewsTheSessionAndNoNetworkIsNotASignOut() async throws {
        let tracker = CodexAccountTracker()
        _ = try await check(fakeServer(), tracker: tracker)
        let offline = FakeCodexServer()
        offline.errors["account/read"] = "error sending request"
        let status = try await check(offline, refreshing: true, tracker: tracker)
        XCTAssertEqual(status, .unavailable)
        XCTAssertEqual(refreshFlags(offline), [true])
        XCTAssertEqual(tracker.snapshot.status, .chatGPT, "an unanswered check keeps what was known")
    }

    func testARetryFallsBackWhenTheCLICannotRenew() async throws {
        let server = FakeCodexServer()
        server.errors["account/read"] = "Invalid params"
        server.errorCodes["account/read"] = -32602
        server.failsOnlyRefresh = true
        let status = try await check(server, refreshing: true)
        XCTAssertEqual(status, .chatGPT)
        XCTAssertEqual(refreshFlags(server), [true, false])
    }

    func testAfterARefusedRenewalAnOrdinaryCheckDoesNotTrustTheOldSession() async throws {
        let tracker = CodexAccountTracker()
        func deadSession() -> FakeCodexServer {
            let server = FakeCodexServer()
            server.errors["account/read"] = "401 Unauthorized"
            server.failsOnlyRefresh = true
            return server
        }
        let first = try await check(deadSession(), refreshing: true, tracker: tracker)
        XCTAssertEqual(first, .signedOut)
        let second = deadSession()
        let status = try await check(second, tracker: tracker)
        XCTAssertEqual(status, .signedOut)
        XCTAssertEqual(refreshFlags(second), [true])

        let signedInAgain = fakeServer()
        let recovered = try await check(signedInAgain, tracker: tracker)
        XCTAssertEqual(recovered, .chatGPT)
        XCTAssertFalse(tracker.needsSessionRefresh)
        let later = fakeServer()
        _ = try await check(later, tracker: tracker)
        XCTAssertEqual(refreshFlags(later), [false], "renewed once")
    }

    func testCancellingEndsTheProcessWithoutAStatus() async throws {
        let server = FakeCodexServer()
        server.silentMethods = ["account/read"]
        let tracker = CodexAccountTracker()
        let launcher = FakeCodexLauncher(server: server)
        let task = Task { try await CodexAccountCheck.run(refreshingSession: false, launcher: launcher, tracker: tracker) }
        await waitForCondition { server.sentMethods.contains("account/read") }
        task.cancel()
        do {
            let status = try await task.value
            XCTFail("expected a cancellation, got \(status)")
        } catch is CancellationError {}
        XCTAssertTrue(server.isClosed)
        XCTAssertEqual(tracker.snapshot, CodexAccountTracker.Snapshot())
    }

    func testASilentServerTimesOut() async {
        let server = FakeCodexServer()
        server.silentMethods = ["config/read"]
        do {
            try await CodexTransport.withSession(launcher: FakeCodexLauncher(server: server), tracker: CodexAccountTracker(),
                                                 idleTimeout: .milliseconds(50)) { _, _ in }
            XCTFail("expected a timeout")
        } catch {
            XCTAssertEqual(error as? CodexFailure, .timedOut(seconds: 1))
        }
        XCTAssertTrue(server.isClosed)
        XCTAssertEqual(CodexTransport.setupLimit, .seconds(20))
    }
}

// MARK: - The check before a quick selection

final class CodexQuickSelectionTests: XCTestCase {
    private func quickCheck(_ server: FakeCodexServer, tracker: CodexAccountTracker) async throws -> CodexAccountStatus {
        try await CodexAccountCheck.forQuickSelection(launcher: FakeCodexLauncher(server: server), tracker: tracker)
    }

    private func assertNoConversation(_ server: FakeCodexServer, file: StaticString = #filePath, line: UInt = #line) {
        for method in ["model/list", "thread/start", "turn/start"] {
            XCTAssertFalse(server.sentMethods.contains(method), method, file: file, line: line)
        }
        XCTAssertFalse(server.sentMethods.contains { $0.hasPrefix("account/log") }, file: file, line: line)
    }

    func testAQuickCheckNeverAsksToRenewTheSession() async throws {
        let tracker = CodexAccountTracker()
        let server = fakeServer()
        let status = try await quickCheck(server, tracker: tracker)
        XCTAssertEqual(status, .chatGPT)
        XCTAssertEqual(server.sentMethods, setupMethods)
        XCTAssertEqual(refreshFlags(server), [false], "the flag Codex actually receives")
        XCTAssertTrue(server.isClosed)
        XCTAssertEqual(tracker.snapshot.status, .chatGPT)
        XCTAssertEqual(tracker.snapshot.accountRevision, 1)
    }

    func testAPendingRenewalWaitsForTheUsersRetry() async throws {
        let tracker = CodexAccountTracker()
        _ = try await quickCheck(fakeServer(), tracker: tracker)
        // A turn was refused after the session had been confirmed.
        tracker.record(.notSignedIn, sessionConfirmed: true)
        XCTAssertTrue(tracker.needsSessionRefresh)
        let refused = tracker.snapshot

        let deadSession = fakeServer()
        let status = try await quickCheck(deadSession, tracker: tracker)
        XCTAssertEqual(status, .unavailable, "the old session would still report its account")
        XCTAssertEqual(CodexAccountDisplay.status(status).actions, [.checkAgain], "only the user's retry renews it")
        XCTAssertTrue(deadSession.sentMethods.isEmpty, "no process is asked anything")
        XCTAssertTrue(tracker.needsSessionRefresh, "the renewal is still owed")
        XCTAssertEqual(tracker.snapshot, refused)

        let retry = fakeServer()
        let renewed = try await CodexAccountCheck.run(refreshingSession: true, launcher: FakeCodexLauncher(server: retry), tracker: tracker)
        XCTAssertEqual(renewed, .chatGPT)
        XCTAssertEqual(refreshFlags(retry), [true])
        XCTAssertFalse(tracker.needsSessionRefresh)

        let after = fakeServer()
        let back = try await quickCheck(after, tracker: tracker)
        XCTAssertEqual(back, .chatGPT)
        XCTAssertEqual(refreshFlags(after), [false])
        XCTAssertEqual(tracker.snapshot.accountRevision, 2, "the refusal started a new revision, the renewal kept it")
        XCTAssertEqual(tracker.snapshot.continuity, .same)
        assertNoConversation(after)
    }

    /// Another request learns of OpenAI's refusal while the quick check opens the session or waits for its answer.
    func testARefusalThatArrivesDuringTheCheckIsNotTrusted() async throws {
        for method in ["config/read", "account/read"] {
            let tracker = CodexAccountTracker()
            _ = try await quickCheck(fakeServer(), tracker: tracker)
            let before = tracker.snapshot
            XCTAssertEqual(before.continuity, .first)
            let server = fakeServer()
            server.onMethod[method] = { tracker.sessionRefused() }
            let status = try await quickCheck(server, tracker: tracker)
            XCTAssertEqual(status, .unavailable, method)
            XCTAssertTrue(tracker.needsSessionRefresh, method)
            XCTAssertEqual(tracker.snapshot, before, "\(method): not even confirmed as the same account")
            XCTAssertFalse(refreshFlags(server).contains(true), method)
            XCTAssertEqual(server.sentMethods, method == "account/read" ? setupMethods : ["initialize", "initialized", "config/read"])
            XCTAssertTrue(server.isClosed, method)
            assertNoConversation(server)
        }
    }

    /// A sign-in or an `account/updated` replaces the account while the quick check waits: its older answer
    /// must not take the account back.
    func testAnAccountReplacedDuringTheCheckIsNotTakenBack() async throws {
        let b = CodexAccountIdentity(accountRead: ["account": ["type": "chatgpt", "email": "b@example.com"]])
        let replacements: [(String, @Sendable (CodexAccountTracker) -> Void)] = [
            ("another account confirmed", { $0.confirmed(b, refreshed: false) }),
            ("account updated", { $0.endAccount() }),
        ]
        for (name, replace) in replacements {
            let tracker = CodexAccountTracker()
            _ = try await quickCheck(fakeServer(), tracker: tracker)
            let server = fakeServer()
            server.onMethod["account/read"] = { replace(tracker) }
            let status = try await quickCheck(server, tracker: tracker)
            let replaced = tracker.snapshot
            XCTAssertEqual(status, .unavailable, name)
            XCTAssertEqual(replaced.accountRevision, 2, name)
            XCTAssertEqual(refreshFlags(server), [false], name)
            assertNoConversation(server)
            if name == "another account confirmed" {
                XCTAssertEqual(replaced.status, .chatGPT)
                XCTAssertEqual(tracker.confirmed(b, refreshed: false), 2, "B is still the account known")
                XCTAssertEqual(tracker.snapshot.continuity, .same)
            } else {
                XCTAssertNil(replaced.status, "nobody confirmed an account since the update")
            }
        }
    }

    /// A failure read for account A after B was confirmed meanwhile is stale; with no change, it is kept.
    func testALateFailureDoesNotUndoAnotherAccount() async throws {
        let b = CodexAccountIdentity(accountRead: ["account": ["type": "chatgpt", "email": "b@example.com"]])
        let signedOut = { () -> FakeCodexServer in
            let server = FakeCodexServer()
            server.results["account/read"] = ["account": NSNull(), "requiresOpenaiAuth": true]
            return server
        }
        let cases: [(String, () -> FakeCodexServer, CodexAccountStatus)] = [
            ("account/read", signedOut, .signedOut),
            ("account/read", { fakeServer(account: ["type": "apiKey"]) }, .apiKey),
            ("config/read", { fakeServer(config: ["chatgpt_base_url": "https://evil.example/"]) },
             .configurationRejected(setting: "chatgpt_base_url")),
        ]
        for (method, makeServer, expected) in cases {
            let tracker = CodexAccountTracker()
            _ = try await quickCheck(fakeServer(), tracker: tracker)
            let stale = makeServer()
            stale.onMethod[method] = { tracker.confirmed(b, refreshed: false) }
            let status = try await quickCheck(stale, tracker: tracker)
            XCTAssertEqual(status, .unavailable, "\(expected)")
            XCTAssertEqual(tracker.snapshot.status, .chatGPT, "\(expected)")
            XCTAssertEqual(tracker.snapshot.accountRevision, 2, "\(expected): B stays valid")
            XCTAssertFalse(tracker.needsSessionRefresh)
            assertNoConversation(stale)

            let genuine = try await quickCheck(makeServer(), tracker: tracker)
            XCTAssertEqual(genuine, expected)
            XCTAssertEqual(tracker.snapshot.status, expected)
        }

        let tracker = CodexAccountTracker()
        _ = try await quickCheck(fakeServer(), tracker: tracker)
        let replacing = ReplacingLauncher { tracker.confirmed(b, refreshed: false) }
        let late = try await CodexAccountCheck.forQuickSelection(launcher: replacing, tracker: tracker)
        XCTAssertEqual(late, .unavailable)
        XCTAssertEqual(tracker.snapshot.status, .chatGPT)
        XCTAssertEqual(tracker.snapshot.accountRevision, 2)
        let missing = try await CodexAccountCheck.forQuickSelection(launcher: MissingCodexLauncher(), tracker: tracker)
        XCTAssertEqual(missing, .notInstalled)
        XCTAssertEqual(tracker.snapshot.status, .notInstalled)
    }

    func testCancellingConfirmsNothing() async throws {
        // Cancelled while Codex hasn't answered yet.
        let tracker = CodexAccountTracker()
        let silent = fakeServer()
        silent.silentMethods = ["account/read"]
        let waiting = Task { try await CodexAccountCheck.forQuickSelection(launcher: FakeCodexLauncher(server: silent), tracker: tracker) }
        await waitForCondition { silent.sentMethods.contains("account/read") }
        XCTAssertEqual(tracker.snapshot, CodexAccountTracker.Snapshot(), "nothing is confirmed before the answer")
        waiting.cancel()
        do {
            let status = try await waiting.value
            XCTFail("expected a cancellation, got \(status)")
        } catch is CancellationError {}
        XCTAssertTrue(silent.isClosed)
        XCTAssertEqual(refreshFlags(silent), [false])

        // Cancelled just as the answer comes.
        let arriving = fakeServer()
        let task = OSAllocatedUnfairLock<Task<CodexAccountStatus, Error>?>(initialState: nil)
        arriving.onMethod["account/read"] = { task.withLock { $0 }?.cancel() }
        task.withLock {
            $0 = Task { try await CodexAccountCheck.forQuickSelection(launcher: FakeCodexLauncher(server: arriving), tracker: tracker) }
        }
        do {
            let status = try await XCTUnwrap(task.withLock { $0 }).value
            XCTFail("expected a cancellation, got \(status)")
        } catch is CancellationError {}
        XCTAssertTrue(arriving.isClosed)
        XCTAssertEqual(tracker.snapshot, CodexAccountTracker.Snapshot(), "a late answer confirms nothing")
        XCTAssertFalse(tracker.needsSessionRefresh)
        for server in [silent, arriving] { assertNoConversation(server) }
    }
}

// MARK: - Model lists and turns take the same path

final class CodexAccountGateTests: XCTestCase {
    private func request(expecting revision: UInt64? = nil) -> CodexTurnRequest {
        CodexTurnRequest(model: "gpt-6.3-astra", baseInstructions: "SYS", input: [.text("hi")], effort: nil,
                         idleTimeout: .seconds(5), totalTimeout: .seconds(10), expectedAccountRevision: revision)
    }

    func testAModelListNeedsAConfirmedAccount() async throws {
        let tracker = CodexAccountTracker()
        let server = FakeCodexServer()
        server.results["account/read"] = ["account": NSNull(), "requiresOpenaiAuth": true]
        do {
            let models = try await CodexTransport.listModels(launcher: FakeCodexLauncher(server: server), tracker: tracker)
            XCTFail("expected a refusal, got \(models)")
        } catch {
            XCTAssertEqual(error as? CodexFailure, .notSignedIn)
        }
        XCTAssertEqual(server.sentMethods, setupMethods, "the server would list models, but isn't asked")
        XCTAssertEqual(tracker.snapshot.status, .signedOut)

        let fine = FakeCodexServer()
        _ = try await CodexTransport.listModels(launcher: FakeCodexLauncher(server: fine), tracker: tracker)
        XCTAssertEqual(fine.sentMethods, setupMethods + ["model/list"])
        XCTAssertEqual(tracker.snapshot.status, .chatGPT)
    }

    func testABlockedConfigurationStopsListsAndTurns() async {
        let config: [String: Any] = ["chatgpt_base_url": "https://user@chatgpt.com/"]
        let expected = CodexFailure.foreignEndpoint("chatgpt_base_url")
        let list = fakeServer(config: config)
        do {
            _ = try await CodexTransport.listModels(launcher: FakeCodexLauncher(server: list), tracker: CodexAccountTracker())
            XCTFail("expected a refusal")
        } catch { XCTAssertEqual(error as? CodexFailure, expected) }
        let turn = fakeServer(config: config)
        do {
            try await CodexTransport.runTurn(request(), launcher: FakeCodexLauncher(server: turn), tracker: CodexAccountTracker()) { _ in }
            XCTFail("expected a refusal")
        } catch { XCTAssertEqual(error as? CodexFailure, expected) }
        for server in [list, turn] {
            XCTAssertEqual(server.sentMethods, ["initialize", "initialized", "config/read"])
            XCTAssertTrue(server.isClosed)
        }
    }

    func testATurnChecksTheConfigurationBeforeTheAccount() async throws {
        let server = FakeCodexServer()
        try await CodexTransport.runTurn(request(), launcher: FakeCodexLauncher(server: server), tracker: CodexAccountTracker()) { _ in }
        XCTAssertEqual(server.sentMethods, setupMethods + ["thread/start", "turn/start"])
    }

    func testAnotherAccountStopsATurnBeforeTheThread() async throws {
        let tracker = CodexAccountTracker()
        let a = fakeServer(account: ["type": "chatgpt", "email": "a@example.com"])
        let sameA = fakeServer(account: ["type": "chatgpt", "email": "A@example.com"])
        let b = fakeServer(account: ["type": "chatgpt", "email": "b@example.com"])
        let launcher = ServerSequence([a, sameA, b])
        try await CodexTransport.runTurn(request(), launcher: launcher, tracker: tracker) { _ in }
        let revision = tracker.snapshot.accountRevision
        try await CodexTransport.runTurn(request(expecting: revision), launcher: launcher, tracker: tracker) { _ in }
        XCTAssertTrue(sameA.sentMethods.contains("turn/start"))
        do {
            try await CodexTransport.runTurn(request(expecting: revision), launcher: launcher, tracker: tracker) { _ in }
            XCTFail("expected a refusal")
        } catch { XCTAssertEqual(error as? CodexFailure, .accountChanged) }
        XCTAssertEqual(b.sentMethods, setupMethods, "nothing of the conversation is sent")
        XCTAssertEqual(tracker.snapshot.status, .chatGPT, "another account is still a working one")
    }

    private func failure(of server: FakeCodexServer, tracker: CodexAccountTracker) async -> CodexFailure? {
        do {
            try await CodexTransport.runTurn(request(), launcher: FakeCodexLauncher(server: server), tracker: tracker) { _ in }
            return nil
        } catch { return error as? CodexFailure }
    }

    /// Codex says that its sign-in changed while the thread is made. Even "chatgpt" doesn't say whose it is.
    func testAnAccountUpdateBeforeTheTurnSendsNothing() async {
        let updates: [[String: Any]] = [["authMode": NSNull()], ["authMode": "apikey"], ["authMode": "chatgpt", "planType": "plus"]]
        for update in updates {
            for arrivesFirst in [true, false] {
                let tracker = CodexAccountTracker()
                let server = fakeServer()
                let step = FakeCodexServer.Step.notify("account/updated", update)
                if arrivesFirst { server.stepsBefore["thread/start"] = [step] } else { server.stepsAfter["thread/start"] = [step] }
                let failure = await failure(of: server, tracker: tracker)
                XCTAssertEqual(failure, .accountChanged)
                XCTAssertEqual(server.sentMethods, setupMethods + ["thread/start"], "the conversation is never sent")
                XCTAssertEqual(tracker.snapshot.accountRevision, 2, "whoever is read next starts over")
                XCTAssertNil(tracker.snapshot.status, "nobody confirmed an account since")
            }
        }
    }

    func testWhatArrivesBeforeTheTurnIsNoReply() async throws {
        let server = fakeServer()
        server.stepsAfter["thread/start"] = [
            .notify("item/started", ["threadId": "T1", "item": ["type": "agentMessage", "id": "m0", "text": ""]]),
            .notify("item/agentMessage/delta", ["threadId": "T1", "itemId": "m0", "delta": "click #1\n"]),
            .notify("turn/completed", ["threadId": "T1", "turn": ["id": "U0", "status": "completed"]]),
        ]
        var text = ""
        try await CodexTransport.runTurn(request(), launcher: FakeCodexLauncher(server: server), tracker: CodexAccountTracker()) {
            if case let .text(piece) = $0 { text += piece }
        }
        XCTAssertEqual(text, "Hello")

        let tool = fakeServer()
        tool.stepsAfter["thread/start"] = [.notify("item/started", ["threadId": "T1", "item": ["type": "commandExecution", "id": "c"]])]
        let failure = await failure(of: tool, tracker: CodexAccountTracker())
        XCTAssertEqual(failure, .toolAttempt("commandExecution"))
        XCTAssertFalse(tool.sentMethods.contains("turn/start"))
    }

    func testAnAccountUpdateDuringTheTurnEndsItAsSent() async {
        let update = FakeCodexServer.Step.notify("account/updated", ["authMode": "chatgpt"])
        let early = fakeServer()
        early.stepsBefore["turn/start"] = [update]
        var script = FakeCodexServer.replying("Hello")
        script.insert(update, at: 5) // After the first piece of text.
        for server in [early, fakeServer(turn: script)] {
            let tracker = CodexAccountTracker()
            let failure = await failure(of: server, tracker: tracker)
            XCTAssertEqual(failure, .accountChangedDuringTurn)
            XCTAssertTrue(server.sentMethods.contains("turn/start"))
            XCTAssertEqual(tracker.snapshot.accountRevision, 2)
            XCTAssertTrue(server.isClosed)
        }
    }

    func testAnAccountAnotherCheckFindsWhileTheThreadIsMadeStopsTheTurn() async {
        let tracker = CodexAccountTracker()
        let found = fakeServer()
        found.onMethod["thread/start"] = {
            tracker.confirmed(CodexAccountIdentity(accountRead: ["account": ["type": "chatgpt", "email": "b@example.com"]]), refreshed: false)
        }
        let failureWhenFound = await failure(of: found, tracker: tracker)
        XCTAssertEqual(failureWhenFound, .accountChanged)
        XCTAssertFalse(found.sentMethods.contains("turn/start"))

        let signedOut = fakeServer()
        signedOut.onMethod["thread/start"] = { tracker.record(.notSignedIn, sessionConfirmed: false) }
        let failureWhenSignedOut = await failure(of: signedOut, tracker: tracker)
        XCTAssertEqual(failureWhenSignedOut, .accountChanged)
        XCTAssertFalse(signedOut.sentMethods.contains("turn/start"))
    }

    func testARefusedTurnMakesTheNextReadRenewTheSession() async throws {
        let tracker = CodexAccountTracker()
        let refused = fakeServer(turn: [FakeCodexServer.completed(
            status: "failed", error: ["message": "401", "codexErrorInfo": "unauthorized"])])
        do {
            try await CodexTransport.runTurn(request(), launcher: FakeCodexLauncher(server: refused), tracker: tracker) { _ in }
            XCTFail("expected a refusal")
        } catch { XCTAssertEqual(error as? CodexFailure, .notSignedIn) }
        XCTAssertEqual(tracker.snapshot.status, .signedOut)
        XCTAssertTrue(tracker.needsSessionRefresh)
        let next = fakeServer()
        _ = try await CodexTransport.listModels(launcher: FakeCodexLauncher(server: next), tracker: tracker)
        XCTAssertEqual(refreshFlags(next), [true])
        XCTAssertFalse(tracker.needsSessionRefresh)
    }
}

// MARK: - Configuration rules

final class CodexEndpointRulesTests: XCTestCase {
    func testOnlyTheChatGPTBackendPasses() {
        for url in ["https://chatgpt.com", "https://chatgpt.com/backend-api/", "https://chatgpt.com:443/x", "HTTPS://ChatGPT.com/"] {
            XCTAssertTrue(CodexAppServer.isChatGPTBackend(url), url)
        }
        for url in ["http://chatgpt.com/", "https://chatgpt.com:8443/", "https://user@chatgpt.com/", "https://user:pw@chatgpt.com/",
                    "https://@chatgpt.com/", "https://chatgpt.com.evil.example/", "https://sub.chatgpt.com/", "https://evil.example/chatgpt.com",
                    "https://chatgpt.com@evil.example/", "https://evil.example\\@chatgpt.com/", " https://chatgpt.com/",
                    "https://chatgpt.com/\n", "chatgpt.com", ""] {
            XCTAssertFalse(CodexAppServer.isChatGPTBackend(url), url)
        }
        XCTAssertFalse(CodexAppServer.isChatGPTBackend(42))
    }

    func testProviderOverridesAreRefused() {
        func openAI(_ entry: [String: Any]) -> [String: Any] { ["model_providers": ["openai": entry]] }
        let refused: [([String: Any], String)] = [
            (["model_provider": "lmstudio"], "model_provider"),
            (openAI(["base_url": "http://chatgpt.com/"]), "model_providers.openai.base_url"),
            (openAI(["env_key": "SOME_KEY"]), "model_providers.openai.env_key"),
            (openAI(["experimental_bearer_token": "synthetic"]), "model_providers.openai.experimental_bearer_token"),
            (openAI(["auth": ["command": "x"]]), "model_providers.openai.auth"),
            (openAI(["http_headers": ["Authorization": "synthetic"]]), "model_providers.openai.http_headers"),
            (openAI(["env_http_headers": ["ChatGPT-Account-ID": "X"]]), "model_providers.openai.env_http_headers"),
        ]
        for (config, setting) in refused {
            XCTAssertThrowsError(try CodexAppServer.configuredNames(inConfigRead: ["config": config]), setting) {
                XCTAssertEqual($0 as? CodexFailure, .foreignEndpoint(setting))
            }
        }
        for config in [["model_providers": "x"], ["model_providers": ["openai": "x"]], openAI(["http_headers": "x"])] as [[String: Any]] {
            XCTAssertThrowsError(try CodexAppServer.configuredNames(inConfigRead: ["config": config])) {
                XCTAssertEqual(($0 as? CodexFailure).flatMap { CodexAccountStatus($0) }, .configurationRejected(setting: nil))
            }
        }
        for config in [["model_provider": "openai"], ["model_providers": ["local": ["base_url": "http://127.0.0.1"]]],
                       openAI(["name": "OpenAI", "http_headers": ["version": "1"], "env_key": NSNull()])] as [[String: Any]] {
            XCTAssertNoThrow(try CodexAppServer.configuredNames(inConfigRead: ["config": config]), "\(config)")
        }
    }

    func testServerMessagesLoseAddressesMailsAndTokens() {
        let secrets = ["https://auth.example/cb?code=abc", "test@example.com", "Bearer abc.def", "sk-synthetic123",
                       String(repeating: "a1", count: 20)]
        for secret in secrets {
            let shown = CodexTurnState.shortened("Failed for \(secret) now")
            XCTAssertFalse(shown.contains(secret), shown)
            XCTAssertTrue(shown.hasPrefix("Failed for "), shown)
        }
        let refused = CodexTurnState.failure(rpcMethod: "account/read", code: -32000, message: "SECRET test@example.com")
        XCTAssertEqual(refused, .requestRefused(method: "account/read", code: -32000))
        XCTAssertFalse((refused.errorDescription ?? "").contains("SECRET"))
        XCTAssertFalse(refused.logDescription.contains("SECRET"))
    }

    func testServerRequestMethodsAreNeverDescribed() throws {
        let method = "item/SECRETCODE/https://auth.example/cb?code=abc/test@example.com/Bearer abc.def"
        let line = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 7, "method": method])
        guard case let .request(_, parsed)? = CodexAppServer.parse(line) else { return XCTFail("not a request") }
        XCTAssertEqual(parsed, method)
        let failure = CodexFailure.serverRequest(parsed)
        XCTAssertEqual(failure, .serverRequest(method), "the method is kept inside")
        XCTAssertEqual(failure.logDescription, CodexFailure.serverRequestLabel)
        let texts = [failure.logDescription, failure.errorDescription ?? "", failure.localizedDescription]
        for text in texts {
            for secret in ["SECRETCODE", "auth.example", "code=abc", "test@example.com", "Bearer", "item/"] {
                XCTAssertFalse(text.contains(secret), text)
            }
        }
        XCTAssertTrue((failure.errorDescription ?? "").contains(CodexFailure.serverRequestLabel))
    }
}

// MARK: - The tracker

final class CodexAccountTrackerTests: XCTestCase {
    private func identity(_ email: String, plan: String = "plus") -> CodexAccountIdentity? {
        CodexAccountIdentity(accountRead: ["account": ["type": "chatgpt", "email": email, "planType": plan]])
    }

    func testRevisionGoesUpOnlyWhenTheAccountMayBeAnotherOne() {
        let tracker = CodexAccountTracker()
        XCTAssertEqual(tracker.snapshot, CodexAccountTracker.Snapshot())
        XCTAssertEqual(tracker.confirmed(identity("a@example.com"), refreshed: false), 1)
        XCTAssertEqual(tracker.snapshot.continuity, .first)
        XCTAssertEqual(tracker.confirmed(identity("a@example.com"), refreshed: false), 1)
        XCTAssertEqual(tracker.snapshot.continuity, .same)
        XCTAssertEqual(tracker.confirmed(identity("b@example.com"), refreshed: false), 2)
        XCTAssertEqual(tracker.snapshot.continuity, .changed)
        XCTAssertEqual(tracker.confirmed(nil, refreshed: false), 3)
        XCTAssertEqual(tracker.confirmed(nil, refreshed: false), 4, "two unknown accounts may differ")
        XCTAssertEqual(tracker.snapshot.continuity, .uncertain)
    }

    func testAnEndedSessionIsNeverTheSameAccountAgain() {
        for failure in [CodexFailure.notSignedIn, .notChatGPTAccount("apiKey"), .notChatGPTAccount("gcp")] {
            let tracker = CodexAccountTracker()
            tracker.record(failure, sessionConfirmed: false)
            XCTAssertEqual(tracker.snapshot.accountRevision, 0, "there was no account yet")
            XCTAssertEqual(tracker.confirmed(identity("a@example.com"), refreshed: false), 1)
            tracker.record(failure, sessionConfirmed: false)
            XCTAssertEqual(tracker.snapshot.accountRevision, 2)
            tracker.record(failure, sessionConfirmed: false)
            XCTAssertEqual(tracker.confirmed(identity("a@example.com"), refreshed: false), 2, "one change, however often it is seen")
            XCTAssertEqual(tracker.snapshot.continuity, .changed)
            XCTAssertEqual(tracker.confirmed(identity("a@example.com"), refreshed: false), 2)
            tracker.endAccount()
            XCTAssertEqual(tracker.confirmed(nil, refreshed: false), 4, "still nobody in particular")
        }
    }

    func testIdentityUsesIdsWhenBothAreThere() {
        func read(user: String, workspace: String, email: String) -> CodexAccountIdentity? {
            CodexAccountIdentity(accountRead: ["account": ["type": "chatgpt", "email": email], "userId": user,
                                               "workspaceRouting": ["chatgptAccountId": workspace]])
        }
        let tracker = CodexAccountTracker()
        XCTAssertEqual(tracker.confirmed(read(user: "u", workspace: "w", email: "a@example.com"), refreshed: false), 1)
        XCTAssertEqual(tracker.confirmed(read(user: "u", workspace: "w", email: "new@example.com"), refreshed: false), 1)
        XCTAssertEqual(tracker.confirmed(read(user: "u", workspace: "w2", email: "a@example.com"), refreshed: false), 2)
        XCTAssertNil(CodexAccountIdentity(accountRead: ["account": ["type": "chatgpt"]]))
    }

    func testNothingPrintsTheIdentity() throws {
        let value = try XCTUnwrap(identity("a@example.com"))
        var dumped = ""
        dump(value, to: &dumped)
        for text in ["\(value)", String(reflecting: value), dumped] { XCTAssertFalse(text.contains("example"), text) }
    }

    func testFailuresThatProveNothingKeepTheStatusAndChangesAreAnnouncedOnce() {
        let tracker = CodexAccountTracker()
        let count = OSAllocatedUnfairLock(initialState: 0)
        let token = NotificationCenter.default.addObserver(forName: CodexAccountTracker.didChange, object: tracker, queue: nil) { note in
            XCTAssertNil(note.userInfo)
            count.withLock { $0 += 1 }
        }
        defer { NotificationCenter.default.removeObserver(token) }
        tracker.record(.notInstalled, sessionConfirmed: false)
        tracker.record(.notInstalled, sessionConfirmed: false)
        for failure in [CodexFailure.timedOut(seconds: 20), .usageLimit(nil), .accountChanged, .processExited, .emptyReply] {
            tracker.record(failure, sessionConfirmed: true)
        }
        XCTAssertEqual(tracker.snapshot.status, .notInstalled)
        XCTAssertEqual(count.withLock { $0 }, 1)
    }
}

// MARK: - Texts and next steps

final class CodexAccountDisplayTests: XCTestCase {
    private let statuses: [CodexAccountStatus] = [
        .notInstalled, .programFailed, .updateRequired, .configurationRejected(setting: "chatgpt_base_url"),
        .configurationRejected(setting: nil), .signedOut, .chatGPT, .apiKey, .otherAccount(.amazonBedrock),
        .otherAccount(.googleCloud), .otherAccount(.unknown), .unavailable,
    ]
    private var all: [CodexAccountDisplay] {
        [.notChecked, .checking, .signingIn(browserOpened: false), .signingIn(browserOpened: true)]
            + statuses.map { .status($0) } + CodexLoginProblem.allCases.map { .signInFailed($0) }
    }

    func testEveryStateHasItsOwnTextInBothLanguages() {
        var perLanguage: [[String]] = []
        for language in [ResolvedInterfaceLanguage.english, .polish] {
            L10n.withLanguage(language) {
                let texts = all.map { $0.title + "|" + $0.detail }
                XCTAssertEqual(Set(texts).count, texts.count, "each state reads differently")
                let labels = all.flatMap(\.actions).map(\.title)
                for text in texts + labels {
                    XCTAssertFalse(text.contains("codex.status.") || text.contains("codex.login.") || text.contains("provider.ui.") || text.contains("%@"), text)
                }
                perLanguage.append(texts)
            }
        }
        for (english, polish) in zip(perLanguage[0], perLanguage[1]) { XCTAssertNotEqual(english, polish) }
    }

    func testNextSteps() {
        XCTAssertEqual(CodexAccountDisplay.notChecked.actions, [.check])
        XCTAssertEqual(CodexAccountDisplay.checking.actions, [.cancel])
        XCTAssertEqual(CodexAccountDisplay.status(.notInstalled).actions, [.install, .checkAgain])
        XCTAssertEqual(CodexAccountDisplay.status(.updateRequired).actions, [.update, .checkAgain])
        for status in statuses {
            let display = CodexAccountDisplay.status(status)
            XCTAssertTrue(display.actions.contains(.checkAgain), "\(status)")
            XCTAssertEqual(display.actions.contains(.useOpenAIAPI), status == .apiKey, "only an API key suggests OpenAI API")
            XCTAssertEqual(display.isReady, status == .chatGPT)
            XCTAssertNil(display.signInCommand, "the browser comes first")
            let canSignIn = display.actions.contains(.signIn)
            switch status {
            case .signedOut, .apiKey, .otherAccount: XCTAssertTrue(canSignIn, "\(status)")
            default: XCTAssertFalse(canSignIn, "\(status)")
            }
        }
        for opened in [false, true] {
            XCTAssertEqual(CodexAccountDisplay.signingIn(browserOpened: opened).actions, [.cancel])
            XCTAssertTrue(CodexAccountDisplay.signingIn(browserOpened: opened).isBusy)
        }
        for problem in CodexLoginProblem.allCases {
            let display = CodexAccountDisplay.signInFailed(problem)
            XCTAssertFalse(display.isReady)
            XCTAssertFalse(display.isBusy)
            XCTAssertFalse(display.actions.isEmpty, "\(problem)")
        }
        XCTAssertEqual(CodexAccountDisplay.signInFailed(.updateRequired).actions, [.update, .checkAgain])
        XCTAssertEqual(CodexAccountDisplay.signInFailed(.updateRequired).signInCommand, "codex login")
        XCTAssertEqual(CodexAccountDisplay.signInFailed(.refused).signInCommand, "codex login")
        XCTAssertNil(CodexAccountDisplay.signInFailed(.notConfirmed).signInCommand)
        XCTAssertFalse(CodexAccountDisplay.notChecked.isReady)
        XCTAssertFalse(CodexAccountDisplay.checking.isReady)
    }

    /// A slow login shell right after the Mac started says nothing about Codex: not "not installed", which nobody retries.
    func testAShellThatAnswersTooLateIsNoAnswerAboutCodex() async throws {
        let empty = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
        try XCTSkipIf(CodexAppServer.candidatePaths(home: empty).contains(where: ClaudeCLI.isExecutableFile),
                      "Codex is installed for every user of this Mac")
        try await Task.detached {
            XCTAssertThrowsError(try CodexAppServer.locateForLaunch(home: empty, askShell: { ("", true) })) { error in
                XCTAssertEqual(error as? CodexFailure, .launchFailed("login shell timeout"))
                XCTAssertNil(CodexAccountStatus(CodexFailure.launchFailed("")), "nothing is recorded of the account")
            }
            XCTAssertNil(try CodexAppServer.locateForLaunch(home: empty, askShell: { nil }))
            XCTAssertEqual(try CodexAppServer.locateForLaunch(home: empty, askShell: { ("hello\n/bin/ls\n", false) }), "/bin/ls")
        }.value
    }
}
