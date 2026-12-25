import XCTest
@testable import GlideCore

/// Runs `ClaudeSession` against `Fixtures/fake-claude.py`, a scripted stand-in for the CLI.
@MainActor
final class ClaudeSessionTests: XCTestCase {

    private static let fakeCLI = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures/fake-claude.py").path

    private var session: ClaudeSession!
    private var events: [ClaudeEvent] = []
    private var terminations: [String?] = []
    private var config: ClaudeLaunchConfig?
    /// Made up: these tests never look at the sign-in of the Mac they run on.
    private var account = ClaudeAccountMark.account(Data([1]))
    /// Injected clock so rate-limit expiry tests never depend on wall-clock time.
    private var fakeNow = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUp() async throws {
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: Self.fakeCLI)
        config = makeConfig()
        events = []
        terminations = []
        fakeNow = Date(timeIntervalSince1970: 1_800_000_000)
    }

    override func tearDown() async throws {
        session?.shutdown()
        session = nil
    }

    private func makeConfig(model: String = "fake-model") -> ClaudeLaunchConfig {
        ClaudeLaunchConfig(executablePath: Self.fakeCLI, model: model, effort: "low",
                           systemPrompt: SystemPrompt.build(), workingDirectory: NSTemporaryDirectory())
    }

    private func makeSession(prewarm: Bool) -> ClaudeSession {
        let session = ClaudeSession(configProvider: { [unowned self] in self.config },
                                    readAccount: { [unowned self] in self.account }, prewarmStandby: prewarm,
                                    standbyDelayAfterInit: .milliseconds(30),
                                    standbyDelayAfterPromotion: .milliseconds(30),
                                    now: { [unowned self] in self.fakeNow })
        session.eventHandler = { [unowned self] in self.events.append($0) }
        session.terminationHandler = { [unowned self] in self.terminations.append($0) }
        self.session = session
        return session
    }

    private func sendScript(_ session: ClaudeSession, _ objects: [[String: Any]]) throws {
        let data = try JSONSerialization.data(withJSONObject: objects)
        try session.send(text: "RL_SCRIPT " + String(decoding: data, as: UTF8.self), imageJPEG: nil, priority: nil)
    }

    private func rateLimitEvent(status: String, resetsAt: TimeInterval? = nil) -> [String: Any] {
        var info: [String: Any] = ["status": status, "rateLimitType": "five_hour"]
        if let resetsAt { info["resetsAt"] = resetsAt }
        return ["type": "rate_limit_event", "rate_limit_info": info]
    }

    private func failingResult(text: String = "API Error", subtype: String = "error_during_execution",
                               apiErrorStatus: Int? = nil, errorCode: String? = nil,
                               terminalReason: String = "api_error") -> [String: Any] {
        var obj: [String: Any] = ["type": "result", "subtype": subtype, "is_error": true,
                                  "result": text, "terminal_reason": terminalReason]
        if let apiErrorStatus { obj["api_error_status"] = apiErrorStatus }
        if let errorCode { obj["error"] = errorCode }
        return obj
    }

    private func syntheticAssistant(text: String = "Limit reached", errorCode: String? = nil,
                                    apiErrorStatus: Int? = nil) -> [String: Any] {
        var obj: [String: Any] = [
            "type": "assistant",
            "message": ["id": "m", "model": "<synthetic>", "role": "assistant",
                        "content": [["type": "text", "text": text]]],
        ]
        if let errorCode { obj["error"] = errorCode }
        if let apiErrorStatus { obj["api_error_status"] = apiErrorStatus }
        return obj
    }

    private func successResult(_ text: String = "done") -> [String: Any] {
        ["type": "result", "subtype": "success", "is_error": false, "result": text, "terminal_reason": "completed"]
    }

    private var results: [TurnResult] {
        events.compactMap { if case let .result(r) = $0 { return r } else { return nil } }
    }

    private func deltas(after index: Int = 0) -> String {
        events.dropFirst(index).compactMap { if case let .textDelta(t) = $0 { return t } else { return nil } }.joined()
    }

    private func isAlive(_ pid: Int32) -> Bool { kill(pid, 0) == 0 }

    // MARK: Tests

    func testSpawnAndOrderedStreaming() async throws {
        let session = makeSession(prewarm: false)
        XCTAssertFalse(session.isRunning)
        try session.send(text: "hello world", imageJPEG: nil, priority: nil)
        XCTAssertTrue(session.isRunning)
        await waitUntil("result") { results.count == 1 }

        XCTAssertEqual(deltas(), "say \"hello\"\ndone")
        guard case let .initialized(sessionID, model)? = events.first else { return XCTFail("init first") }
        XCTAssertEqual(model, "fake-model")
        XCTAssertEqual(sessionID, "fake-\(try XCTUnwrap(session.activePID))")
        func index(_ match: (ClaudeEvent) -> Bool) -> Int { events.firstIndex(where: match) ?? -1 }
        let start = index { $0 == .messageStart }
        let firstDelta = index { if case .textDelta = $0 { return true } else { return false } }
        let stop = index { $0 == .messageStop }
        let assistant = index { if case .assistant = $0 { return true } else { return false } }
        let result = index { if case .result = $0 { return true } else { return false } }
        XCTAssertTrue(0 < start && start < firstDelta && firstDelta < assistant && assistant < stop && stop < result,
                      "events arrive in order: \(events)")
        XCTAssertEqual(results.first?.isError, false)
        XCTAssertNil(session.standbyPID, "no standby without prewarming")
        XCTAssertTrue(terminations.isEmpty)
    }

    func testMessagesStayInOrderAndImagesAndHugeLinesWork() async throws {
        let session = makeSession(prewarm: false)
        let image = Data((0..<300_000).map { UInt8($0 & 0xFF) })
        try session.send(text: "BIG first", imageJPEG: image, priority: nil)
        try session.send(text: "second", imageJPEG: nil, priority: nil)
        await waitUntil("two results") { results.count == 2 }
        XCTAssertTrue(events.contains(.other(type: "big_payload")), "a 3 MB line is decoded")
        XCTAssertEqual(deltas(), "say \"BIG +image\"\ndonesay \"second\"\ndone")
    }

    func testInterrupt() async throws {
        let session = makeSession(prewarm: false)
        try session.send(text: "SLOW please", imageJPEG: nil, priority: nil)
        await waitUntil("first delta") { !deltas().isEmpty }
        session.interrupt()
        await waitUntil("interrupted result") { results.count == 1 }
        XCTAssertEqual(results.first?.terminalReason, "interrupted")
        XCTAssertEqual(results.first?.subtype, "error_during_execution")
        XCTAssertTrue(events.contains { if case .controlResponse(_, true, _) = $0 { return true } else { return false } })
        XCTAssertFalse(deltas().contains("step 39"), "the turn stopped early")
        XCTAssertTrue(session.isRunning)
    }

    func testControlRequestsAreDeclinedAutomaticallyAndForwarded() async throws {
        let session = makeSession(prewarm: false)
        try session.send(text: "CONTROL", imageJPEG: nil, priority: nil)
        await waitUntil("result") { results.count == 1 }
        XCTAssertTrue(events.contains(.controlRequest(requestID: "req-1", subtype: "can_use_tool")))
        XCTAssertEqual(deltas(), "say \"got error\"\ndone")
    }

    func testRestartPromotesTheWarmStandby() async throws {
        let session = makeSession(prewarm: true)
        try session.start()
        await waitUntil("standby ready") { session.standbyIsInitialized }
        let firstPID = try XCTUnwrap(session.activePID)
        let standbyPID = try XCTUnwrap(session.standbyPID)
        XCTAssertNotEqual(firstPID, standbyPID)
        XCTAssertEqual(events.filter { if case .initialized = $0 { return true } else { return false } }.count, 1,
                       "the standby's events are not forwarded")

        let mark = events.count
        try session.restart(config: nil)
        XCTAssertEqual(session.activePID, standbyPID, "promoted instantly")
        await waitUntil("re-emitted init") { events.count > mark }
        XCTAssertEqual(events[mark], .initialized(sessionID: "fake-\(standbyPID)", model: "fake-model"))
        await waitUntil("old process gone") { !isAlive(firstPID) }

        try session.send(text: "promoted", imageJPEG: nil, priority: nil)
        await waitUntil("result") { results.count == 1 }
        XCTAssertEqual(deltas(after: mark), "say \"promoted\"\ndone")

        await waitUntil("next standby") { session.standbyPID != nil && session.standbyPID != standbyPID }
        XCTAssertTrue(terminations.isEmpty, "intentional restarts are not reported")
    }

    func testRestartWithDifferentConfigLaunchesFresh() async throws {
        let session = makeSession(prewarm: true)
        try session.start()
        await waitUntil("standby ready") { session.standbyIsInitialized }
        let standbyPID = try XCTUnwrap(session.standbyPID)
        config = makeConfig(model: "other-model")
        try session.restart(config: nil)
        XCTAssertNotEqual(session.activePID, standbyPID)
        await waitUntil("stale standby gone") { !isAlive(standbyPID) }
        await waitUntil("new init") { events.contains(.initialized(sessionID: "fake-\(session.activePID ?? 0)", model: "other-model")) }
        XCTAssertTrue(terminations.isEmpty)
    }

    func testAStandbyOfAnotherAccountIsNeverPromoted() async throws {
        let session = makeSession(prewarm: true)
        try session.start()
        await waitUntil("standby ready") { session.standbyIsInitialized }
        let old = [try XCTUnwrap(session.activePID), try XCTUnwrap(session.standbyPID)]
        XCTAssertFalse(session.accountHasChanged)
        account = .account(Data([2]))
        XCTAssertTrue(session.accountHasChanged)
        XCTAssertTrue(session.accountMayHaveChanged)

        try session.restart(config: nil)
        XCTAssertFalse(old.contains(try XCTUnwrap(session.activePID)), "a process that starts under the account there is now")
        XCTAssertFalse(session.accountMayHaveChanged)
        await waitUntil("the old processes are gone") { old.allSatisfy { !isAlive($0) } }
        try session.send(text: "fresh", imageJPEG: nil, priority: nil)
        await waitUntil("result") { results.count == 1 }
        XCTAssertTrue(terminations.isEmpty)
    }

    func testAnAccountNobodyCanTellGetsOneMessagePerProcess() async throws {
        account = .unknown
        let session = makeSession(prewarm: false)
        try session.start()
        XCTAssertFalse(session.accountMayHaveChanged, "warming up says nothing to anyone")
        try session.send(text: "one", imageJPEG: nil, priority: nil)
        XCTAssertTrue(session.accountMayHaveChanged)
        XCTAssertFalse(session.accountHasChanged, "its reply still counts")
        await waitUntil("result") { results.count == 1 }
        XCTAssertThrowsError(try session.send(text: "two", imageJPEG: nil, priority: nil)) {
            XCTAssertEqual($0 as? ClaudeSessionError, .accountChanged)
        }
        let first = session.activePID
        try session.restart(config: nil)
        XCTAssertNotEqual(session.activePID, first)
        XCTAssertFalse(session.accountMayHaveChanged)
        account = .account(Data([1]))
        XCTAssertTrue(session.accountHasChanged, "signed in since the launch")
    }

    /// The process died and its exit wasn't reported yet: a message for its conversation must not start another one.
    func testAMessageIsNotHandedToAReplacementOfAnotherAccount() async throws {
        let session = makeSession(prewarm: false)
        try session.send(text: "SECRET-A", imageJPEG: nil, priority: nil)
        await waitUntil("result") { results.count == 1 }
        let pid = try XCTUnwrap(session.activePID)
        account = .account(Data([2]))
        kill(pid, SIGKILL)
        for _ in 0..<10_000 where session.isRunning { usleep(1_000) } // The main thread is kept, so is the report.
        XCTAssertFalse(session.isRunning)
        XCTAssertThrowsError(try session.send(text: "next", imageJPEG: nil, priority: nil)) {
            XCTAssertEqual($0 as? ClaudeSessionError, .accountChanged)
        }
        XCTAssertEqual(session.activePID, pid, "nothing was launched for it")
        XCTAssertEqual(results.count, 1)
    }

    /// Even with the same account: the conversation the message belongs to died with the process.
    func testAMessageForADeadProcessStartsNoOther() async throws {
        let session = makeSession(prewarm: false)
        try session.send(text: "first", imageJPEG: nil, priority: nil)
        await waitUntil("result") { results.count == 1 }
        let pid = try XCTUnwrap(session.activePID)
        kill(pid, SIGKILL)
        for _ in 0..<10_000 where session.isRunning { usleep(1_000) }
        XCTAssertThrowsError(try session.send(text: "second", imageJPEG: nil, priority: nil)) {
            XCTAssertEqual($0 as? ClaudeSessionError, .notRunning)
        }
        XCTAssertEqual(session.activePID, pid)
        await waitUntil("the report") { terminations.count == 1 }
        try session.start()
        XCTAssertNotEqual(session.activePID, pid, "a new conversation may")
    }

    func testShutdownTerminatesEverything() async throws {
        let session = makeSession(prewarm: true)
        try session.start()
        await waitUntil("standby ready") { session.standbyIsInitialized }
        let pids = [try XCTUnwrap(session.activePID), try XCTUnwrap(session.standbyPID)]
        session.shutdown()
        XCTAssertFalse(session.isRunning)
        XCTAssertNil(session.standbyPID)
        await waitUntil("processes exit") { pids.allSatisfy { !isAlive($0) } }
        await settle(50)
        XCTAssertTrue(terminations.isEmpty, "shutdown is not reported as a crash")
    }

    func testUnexpectedExitReportsStderrAndRelaunches() async throws {
        let session = makeSession(prewarm: false)
        try session.send(text: "CRASH now", imageJPEG: nil, priority: nil)
        await waitUntil("termination") { terminations.count == 1 }
        XCTAssertTrue(terminations[0]?.contains("fake crash: something went wrong") == true)
        XCTAssertFalse(session.isRunning)

        try session.send(text: "again", imageJPEG: nil, priority: nil)
        await waitUntil("result after relaunch") { results.count == 1 }
        XCTAssertEqual(results.first?.isError, false)
    }

    func testMissingCLI() {
        config = nil
        let session = makeSession(prewarm: false)
        XCTAssertThrowsError(try session.send(text: "hi", imageJPEG: nil, priority: nil)) { error in
            XCTAssertEqual(error as? ClaudeSessionError, .cliNotFound)
        }
        XCTAssertThrowsError(try session.restart(config: nil))
        var bad = makeConfig()
        bad.executablePath = "/nonexistent/claude"
        XCTAssertThrowsError(try session.restart(config: bad)) { error in
            guard case .launchFailed? = error as? ClaudeSessionError else { return XCTFail("\(error)") }
        }
        XCTAssertFalse(session.isRunning)
        session.interrupt() // No-op when nothing runs.
    }

    func testPlanLimitRequiresRejectedAndLimitFailureAndPersistsAcrossTwoFailures() async throws {
        let session = makeSession(prewarm: false)
        let reset = fakeNow.addingTimeInterval(3600)
        // One rejected event followed by two limit failures (status 429, then assistant error code).
        try sendScript(session, [
            rateLimitEvent(status: "rejected", resetsAt: reset.timeIntervalSince1970),
            failingResult(text: "original 429 text", apiErrorStatus: 429),
        ])
        await waitUntil("first limit result") { results.count == 1 }
        XCTAssertEqual(results[0].errorKind, .planLimit(resetsAt: reset))
        XCTAssertEqual(results[0].text, "original 429 text", "error text stays unchanged")
        XCTAssertEqual(results[0].apiErrorStatus, 429)

        try sendScript(session, [
            syntheticAssistant(text: "second limit text", errorCode: "rate_limit"),
            failingResult(text: "second limit text"),
        ])
        await waitUntil("second limit result") { results.count == 2 }
        XCTAssertEqual(results[1].errorKind, .planLimit(resetsAt: reset), "one event covers repeated failures")
        XCTAssertEqual(results[1].errorCode, "rate_limit")
        XCTAssertEqual(results[1].text, "second limit text")

        // Prose mentioning "rate limit" without a typed code or 429 is NOT a limit.
        try sendScript(session, [
            failingResult(text: "Rate limit exceeded, please try later"),
        ])
        await waitUntil("prose-only result") { results.count == 3 }
        XCTAssertNil(results[2].errorKind, "must not parse message prose")
    }

    func testPlanLimitClearsOnNextEventSuccessExpiryAccountChangeAndRestart() async throws {
        let session = makeSession(prewarm: false)
        let reset = fakeNow.addingTimeInterval(600)

        // Next event replaces rejected state.
        try sendScript(session, [
            rateLimitEvent(status: "rejected", resetsAt: reset.timeIntervalSince1970),
            rateLimitEvent(status: "allowed_warning", resetsAt: reset.timeIntervalSince1970),
            failingResult(text: "warning 429", apiErrorStatus: 429),
        ])
        await waitUntil("warning result") { results.count == 1 }
        XCTAssertNil(results[0].errorKind, "allowed_warning is not a plan limit")

        // Successful reply clears rejected state.
        try sendScript(session, [
            rateLimitEvent(status: "rejected", resetsAt: reset.timeIntervalSince1970),
            successResult(),
        ])
        await waitUntil("success result") { results.count == 2 }
        try sendScript(session, [failingResult(apiErrorStatus: 429)])
        await waitUntil("post-success 429") { results.count == 3 }
        XCTAssertNil(results[2].errorKind, "success clears remembered limit state")

        // User interruption keeps rejected state active; advancing the clock to resetsAt clears it.
        try sendScript(session, [
            rateLimitEvent(status: "rejected", resetsAt: reset.timeIntervalSince1970),
            failingResult(apiErrorStatus: 429, terminalReason: "interrupted"),
        ])
        await waitUntil("interrupted result") { results.count == 4 }
        XCTAssertNil(results[3].errorKind, "interruption is not a limit")

        try sendScript(session, [failingResult(errorCode: "rate_limit")])
        await waitUntil("still rejected after interrupt") { results.count == 5 }
        XCTAssertEqual(results[4].errorKind, .planLimit(resetsAt: reset))

        fakeNow = reset
        try sendScript(session, [failingResult(apiErrorStatus: 429)])
        await waitUntil("expired result") { results.count == 6 }
        XCTAssertNil(results[5].errorKind, "expired reset date clears state")

        // Restart drops remembered state even if rejected was just received.
        let laterReset = fakeNow.addingTimeInterval(700)
        try sendScript(session, [rateLimitEvent(status: "rejected", resetsAt: laterReset.timeIntervalSince1970)])
        await waitUntil("rejected event received") {
            events.contains { if case .rateLimit(let info) = $0 { return info.isRejected && info.resetsAt == laterReset } else { return false } }
        }
        try session.restart(config: nil)
        try sendScript(session, [failingResult(apiErrorStatus: 429)])
        await waitUntil("post-restart 429") { results.count == 7 }
        XCTAssertNil(results[6].errorKind, "process restart drops remembered limit state")
    }

    func testPlanLimitAccountChangeClearsRememberedStateOnSameProcess() async throws {
        let session = makeSession(prewarm: false)
        let reset = fakeNow.addingTimeInterval(600)
        try sendScript(session, [
            rateLimitEvent(status: "rejected", resetsAt: reset.timeIntervalSince1970),
            failingResult(apiErrorStatus: 429),
        ])
        await waitUntil("initial limit") { results.count == 1 }
        XCTAssertEqual(results[0].errorKind, .planLimit(resetsAt: reset))

        // Wait for the next turn to start before flipping account so the reply lands on the same process.
        try sendScript(session, [
            syntheticAssistant(text: "delayed"),
            failingResult(apiErrorStatus: 429),
        ])
        account = .account(Data([2]))
        await waitUntil("changed account result") { results.count == 2 }
        XCTAssertNil(results[1].errorKind, "account change drops remembered limit state")
    }

    func testARejectionWithoutAReliableDateCountsForAnHour() async throws {
        let session = makeSession(prewarm: false)
        try sendScript(session, [
            rateLimitEvent(status: "rejected", resetsAt: fakeNow.addingTimeInterval(-60).timeIntervalSince1970),
            failingResult(apiErrorStatus: 429),
        ])
        await waitUntil("limit") { results.count == 1 }
        fakeNow = fakeNow.addingTimeInterval(PlanLimitReset.fallbackInterval - 1)
        try sendScript(session, [failingResult(apiErrorStatus: 429)])
        await waitUntil("within the hour") { results.count == 2 }
        XCTAssertEqual(results[1].errorKind, .planLimit(resetsAt: nil))
        fakeNow = fakeNow.addingTimeInterval(1)
        try sendScript(session, [failingResult(apiErrorStatus: 429)])
        await waitUntil("after the hour") { results.count == 3 }
        XCTAssertNil(results[2].errorKind, "a stale rejection without a date must not turn an ordinary 429 into a limit")
    }

    func testPlanLimitUnreliableDatesAndNonLimitFailures() async throws {
        let session = makeSession(prewarm: false)
        let past = fakeNow.addingTimeInterval(-60).timeIntervalSince1970
        let tooFar = fakeNow.addingTimeInterval(PlanLimitReset.maxInterval + 60).timeIntervalSince1970

        try sendScript(session, [
            rateLimitEvent(status: "rejected", resetsAt: past),
            failingResult(apiErrorStatus: 429),
        ])
        await waitUntil("past date") { results.count == 1 }
        XCTAssertEqual(results[0].errorKind, .planLimit(resetsAt: nil), "past reset date is unreliable")

        try sendScript(session, [
            rateLimitEvent(status: "rejected", resetsAt: tooFar),
            failingResult(apiErrorStatus: 429),
        ])
        await waitUntil("too far date") { results.count == 2 }
        XCTAssertEqual(results[1].errorKind, .planLimit(resetsAt: nil), ">8d reset date is unreliable")

        // Non-limit failures even while rejected.
        let validReset = fakeNow.addingTimeInterval(600)
        try sendScript(session, [
            rateLimitEvent(status: "rejected", resetsAt: validReset.timeIntervalSince1970),
            failingResult(text: "Network offline"),
        ])
        await waitUntil("network error") { results.count == 3 }
        XCTAssertNil(results[2].errorKind)

        try sendScript(session, [
            syntheticAssistant(text: "Not logged in · Please run /login", errorCode: "authentication_failed"),
            failingResult(text: "Not logged in · Please run /login", apiErrorStatus: 401),
        ])
        await waitUntil("auth error") { results.count == 4 }
        XCTAssertNil(results[3].errorKind)

        try sendScript(session, [
            syntheticAssistant(text: "Internal server error", errorCode: "server_error"),
            failingResult(text: "Internal server error", apiErrorStatus: 500),
        ])
        await waitUntil("server error") { results.count == 5 }
        XCTAssertNil(results[4].errorKind)

        try sendScript(session, [
            failingResult(text: "Max turns reached", subtype: "error_max_turns", apiErrorStatus: 429),
        ])
        await waitUntil("max turns") { results.count == 6 }
        XCTAssertNil(results[5].errorKind)

        // Assistant error code from one turn must not leak into the next.
        try sendScript(session, [
            syntheticAssistant(text: "rate limit", errorCode: "rate_limit"),
            failingResult(text: "first"),
        ])
        await waitUntil("leak check turn 1") { results.count == 7 }
        XCTAssertEqual(results[6].errorKind, .planLimit(resetsAt: validReset))

        try sendScript(session, [failingResult(text: "second unrelated")])
        await waitUntil("leak check turn 2") { results.count == 8 }
        XCTAssertNil(results[7].errorKind)
    }

    func testTransient429WithoutRejectedIsNotPlanLimit() async throws {
        let session = makeSession(prewarm: false)
        try sendScript(session, [
            failingResult(text: "Too many requests", apiErrorStatus: 429),
        ])
        await waitUntil("transient 429") { results.count == 1 }
        XCTAssertNil(results[0].errorKind)
    }
}

/// Whom Claude Code is signed in as, read from made-up settings in a temporary folder.
@MainActor
final class ClaudeAccountReaderTests: XCTestCase {
    private var folder: URL!
    private var file: URL { folder.appendingPathComponent(".claude.json") }
    private var settingsFile: URL { folder.appendingPathComponent(".claude/settings.json") }
    private var managedFile: URL { folder.appendingPathComponent("managed-settings.json") }

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("glide-claude-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder.appendingPathComponent(".claude"), withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: folder)
    }

    private func makeReader(_ environment: [String: String] = [:]) -> ClaudeAccountReader {
        ClaudeAccountReader(environment: ["HOME": folder.path].merging(environment) { _, new in new }, managedSettings: managedFile)
    }

    private func write(_ object: [String: Any], to file: URL) throws {
        try JSONSerialization.data(withJSONObject: object).write(to: file, options: .atomic)
    }

    private func signIn(_ user: String?, organization: String = "org-1", launches: Int = 1) throws {
        var state: [String: Any] = ["numStartups": launches]
        if let user { state["oauthAccount"] = ["accountUuid": user, "organizationUuid": organization, "emailAddress": "a@example.com"] }
        try write(state, to: file)
    }

    func testOnlyTheAccountAndTheOrganizationCount() throws {
        let reader = makeReader()
        XCTAssertEqual(reader.read(), .unknown, "nothing there yet")
        try signIn("user-1")
        let first = reader.read()
        XCTAssertNotEqual(first, .unknown)
        try signIn("user-1", launches: 2)
        XCTAssertEqual(reader.read(), first, "Claude Code rewrites the file all the time")
        try signIn("user-1", organization: "org-2")
        XCTAssertNotEqual(reader.read(), first)
        try signIn("user-2")
        XCTAssertNotEqual(reader.read(), first)
        try signIn(nil)
        XCTAssertEqual(reader.read(), .unknown, "signed out")
        try signIn("user-1")
        XCTAssertEqual(reader.read(), first)
        try Data("{".utf8).write(to: file, options: .atomic)
        XCTAssertEqual(reader.read(), .unknown)
    }

    func testTheMarkNamesNobody() throws {
        try signIn("user-1")
        let mark = makeReader().read()
        var dumped = ""
        dump(mark, to: &dumped)
        XCTAssertFalse(dumped.contains("user-1") || "\(mark)".contains("user-1"), dumped)
        XCTAssertNotEqual(mark, makeReader().read(), "worth nothing in another run")
    }

    func testCredentialsThatComeBeforeTheAccount() throws {
        try signIn("user-1")
        XCTAssertEqual(makeReader(["ANTHROPIC_API_KEY": "sk-test"]).read(), .environment)
        XCTAssertNotEqual(makeReader(["ANTHROPIC_API_KEY": ""]).read(), .environment)
        for name in ["CLAUDE_CODE_USE_BEDROCK", "CLAUDE_CODE_USE_VERTEX", "CLAUDE_CODE_USE_FOUNDRY", "ANTHROPIC_PROFILE"] {
            XCTAssertEqual(makeReader([name: "1"]).read(), .unknown, "\(name): that sign-in can change by itself")
            XCTAssertEqual(makeReader([name: "1", "ANTHROPIC_API_KEY": "sk-test"]).read(), .unknown, name)
        }
    }

    func testSettingsThatNameCredentialsProveNothing() throws {
        try signIn("user-1")
        let reader = makeReader()
        XCTAssertNotEqual(reader.read(), .unknown)
        for settings in [settingsFile, managedFile] {
            let others: [[String: Any]] = [["apiKeyHelper": "/bin/key"], ["env": ["CLAUDE_CODE_USE_VERTEX": "1"]],
                                           ["env": ["ANTHROPIC_AUTH_TOKEN": "t"]]]
            for other in others {
                try write(other, to: settings)
                XCTAssertEqual(reader.read(), .unknown, "\(other.keys)")
            }
            try write(["env": ["EDITOR": "vi"]], to: settings)
            XCTAssertNotEqual(reader.read(), .unknown)
        }
    }

    func testOnlyARegularFileOfReasonableSizeIsRead() throws {
        XCTAssertEqual(mkfifo(file.path, 0o600), 0)
        XCTAssertEqual(makeReader().read(), .unknown, "and it doesn't wait for anyone to write")
        try FileManager.default.removeItem(at: file)
        try signIn("user-1")
        let handle = try FileHandle(forWritingTo: file)
        try handle.truncate(atOffset: UInt64(ClaudeAccountReader.sizeLimit) + 1)
        try handle.close()
        XCTAssertEqual(makeReader().read(), .unknown)
    }

    func testTheFilesFollowClaudeCodesFolder() throws {
        try signIn("user-1")
        let elsewhere = folder.appendingPathComponent("elsewhere")
        XCTAssertEqual(makeReader(["CLAUDE_CONFIG_DIR": elsewhere.path]).read(), .unknown)
    }
}
