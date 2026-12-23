import XCTest
@testable import GlideCore

// MARK: - Harness over fake-claude-shelf.py

/// Drives `ClaudeShelfInterpreter` against `Fixtures/fake-claude-shelf.py` (no real `claude`,
/// no network, no account, no Keychain). All scripting travels in env vars and temp files so the
/// request text and system prompt stay completely clean.
@MainActor
private final class ClaudeShelfHarness: ShelfInterpreterHarness {
    static let fakeCLISource = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures/fake-claude-shelf.py")

    @MainActor
    private final class HarnessState {
        var config: ClaudeShelfLaunchConfig?
        var account: ClaudeAccountMark = .account(Data([1]))

        init(config: ClaudeShelfLaunchConfig?) {
            self.config = config
        }
    }

    static func isGone(_ pid: Int32) -> Bool {
        kill(pid, 0) != 0 && errno == ESRCH
    }

    let tempRoot: URL
    let fakeExecutablePath: String
    let logURL: URL
    let scriptURL: URL
    private let state: HarnessState
    let claudeInterpreter: ClaudeShelfInterpreter

    var config: ClaudeShelfLaunchConfig? {
        get { state.config }
        set { state.config = newValue }
    }
    var account: ClaudeAccountMark {
        get { state.account }
        set { state.account = newValue }
    }

    var interpreter: any ShelfInterpreting { claudeInterpreter }
    let repeatsRequests = false

    init(prewarmStandby: Bool = false, standbyDelayAfterUse: Duration = .milliseconds(50),
         exitGracePeriod: TimeInterval = 2.0,
         replyLimit: Int = ClaudeShelfInterpreter.defaultReplyLimit,
         extraEnvironment: [String: String] = [:]) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("glide-claude-shelf-test-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let copiedCLI = root.appendingPathComponent("fake-claude-shelf.py")
        try? FileManager.default.copyItem(at: Self.fakeCLISource, to: copiedCLI)
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: copiedCLI.path)

        let logURL = root.appendingPathComponent("events.jsonl")
        let scriptURL = root.appendingPathComponent("script.json")
        let state = HarnessState(
            config: ClaudeShelfLaunchConfig(executablePath: copiedCLI.path, model: "sonnet", effort: "low")
        )
        self.tempRoot = root
        self.fakeExecutablePath = copiedCLI.path
        self.logURL = logURL
        self.scriptURL = scriptURL
        self.state = state

        let logPath = logURL.path
        let scriptPath = scriptURL.path
        let rootPath = root.path
        let baseEnv = extraEnvironment
        self.claudeInterpreter = ClaudeShelfInterpreter(
            configProvider: { [weak state] in state?.config },
            readAccount: { [weak state] in state?.account ?? .unknown },
            baseEnvironment: {
                var env = [
                    "HOME": rootPath,
                    "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
                    "LANG": "en_US.UTF-8",
                    "FAKE_CLAUDE_LOG": logPath,
                    "FAKE_CLAUDE_SCRIPT": scriptPath,
                ]
                for (key, value) in baseEnv { env[key] = value }
                return env
            },
            prewarmStandby: prewarmStandby,
            standbyDelayAfterUse: standbyDelayAfterUse,
            exitGracePeriod: exitGracePeriod,
            replyLimit: replyLimit,
            temporaryRoot: root
        )
    }

    func tearDown() async {
        let knownPIDs = Set(
            launchEvents.compactMap { ($0["pid"] as? NSNumber)?.int32Value }
            + claudeInterpreter.activePIDs
            + claudeInterpreter.closingPIDs
            + (claudeInterpreter.standbyPID.map { [$0] } ?? [])
        )
        claudeInterpreter.shutdown()
        let deadline = Date().addingTimeInterval(20)
        while Date() < deadline, knownPIDs.contains(where: { !Self.isGone($0) }) {
            try? await Task.sleep(for: .milliseconds(10))
        }
        let survivors = knownPIDs.filter { !Self.isGone($0) }
        XCTAssertTrue(survivors.isEmpty, "processes still alive at tearDown: \(survivors)")
        try? FileManager.default.removeItem(at: tempRoot)
    }

    func script(_ reply: ScriptedShelfReply) {
        switch reply {
        case .complete(let pieces): enqueueRawScript(["kind": "complete", "pieces": pieces])
        case .cutOff(let text): enqueueRawScript(["kind": "cutOff", "text": text])
        case .refusal(let text): enqueueRawScript(["kind": "refusal", "text": text])
        case .broken(let text): enqueueRawScript(["kind": "broken", "text": text])
        case .serverError: enqueueRawScript(["kind": "serverError"])
        case .endsTwice(let text): enqueueRawScript(["kind": "endsTwice", "text": text])
        case .textAfterEnd(let text, let late): enqueueRawScript(["kind": "textAfterEnd", "text": text, "late": late])
        case .asksForARepetition: enqueueRawScript(["kind": "serverError"])
        case .hanging(let text): enqueueRawScript(["kind": "hanging", "text": text])
        }
    }

    /// Replaces the fake with a child that ignores SIGTERM and copies every byte of its stdin to the returned file.
    /// The fake logs only whole lines, so it would miss a message that was stopped after a few bytes.
    /// The file appears once the child is ready.
    func recordRawInput() throws -> URL {
        let received = tempRoot.appendingPathComponent("received.bin")
        let recorder = tempRoot.appendingPathComponent("record-stdin.sh")
        let script = """
        #!/bin/sh
        trap '' TERM
        exec /bin/cat > "\(received.path)"
        """
        try script.write(to: recorder, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: recorder.path)
        config = ClaudeShelfLaunchConfig(executablePath: recorder.path, model: "sonnet", effort: "low")
        return received
    }

    func enqueueRawScript(_ object: [String: Any]) {
        var existing: [[String: Any]] = []
        if let data = try? Data(contentsOf: scriptURL),
           let decoded = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
            existing = decoded
        }
        existing.append(object)
        if let data = try? JSONSerialization.data(withJSONObject: existing) {
            try? data.write(to: scriptURL, options: .atomic)
        }
    }

    var loggedEvents: [[String: Any]] {
        guard let text = try? String(contentsOf: logURL, encoding: .utf8) else { return [] }
        return text.split(whereSeparator: \.isNewline).compactMap { line in
            guard let data = String(line).data(using: .utf8) else { return nil }
            return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        }
    }

    var launchEvents: [[String: Any]] { loggedEvents.filter { ($0["event"] as? String) == "launch" } }
    var messageEvents: [[String: Any]] { loggedEvents.filter { ($0["event"] as? String) == "message" } }

    var sent: [String] {
        messageEvents.map { event in
            let system = event["systemPrompt"] as? String ?? ""
            let raw = event["raw"] as? String ?? ""
            return system + "\n" + raw
        }
    }

    var sentTexts: [[String]] {
        messageEvents.map { event in
            [event["systemPrompt"] as? String ?? "", event["text"] as? String ?? ""]
        }
    }

    func sendOrdinaryTask(_ text: String) async throws -> String {
        let ordinaryLog = tempRoot.appendingPathComponent("ordinary-\(UUID().uuidString).jsonl")
        let wrapper = tempRoot.appendingPathComponent("fake-ordinary-\(UUID().uuidString).sh")
        let script = """
        #!/bin/sh
        FAKE_CLAUDE_LOG="\(ordinaryLog.path)" FAKE_CLAUDE_SCRIPT="" exec /usr/bin/python3 "\(fakeExecutablePath)" "$@"
        """
        try script.write(to: wrapper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: wrapper.path)
        let config = ClaudeLaunchConfig(
            executablePath: wrapper.path,
            model: "sonnet",
            effort: "low",
            systemPrompt: SystemPrompt.build(customInstructions: ShelfInterpreterContract.userInstructions),
            workingDirectory: tempRoot.path
        )
        let session = ClaudeSession(
            configProvider: { config },
            readAccount: { [weak self] in self?.account ?? .unknown },
            prewarmStandby: false,
            standbyDelayAfterInit: .milliseconds(30),
            standbyDelayAfterPromotion: .milliseconds(30)
        )
        var results: [TurnResult] = []
        session.eventHandler = { event in
            if case let .result(result) = event { results.append(result) }
        }
        defer { session.shutdown() }
        try session.send(text: text, imageJPEG: nil, priority: nil)
        await waitUntil("ordinary task result") { results.count == 1 }
        return (try? String(contentsOf: ordinaryLog, encoding: .utf8)) ?? ""
    }

    func isEveryContextClosed() async -> Bool {
        let pids = messageEvents.compactMap { ($0["pid"] as? NSNumber)?.int32Value }
        guard !pids.isEmpty else { return true }
        let deadline = Date().addingTimeInterval(4.0)
        while Date() < deadline {
            if pids.allSatisfy({ Self.isGone($0) }) { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return pids.allSatisfy { Self.isGone($0) }
    }
}

// MARK: - Contract and Claude CLI tests

@MainActor
final class ClaudeShelfInterpreterTests: XCTestCase {
    private var harnesses: [ClaudeShelfHarness] = []

    override func tearDown() async throws {
        for harness in harnesses { await harness.tearDown() }
        harnesses.removeAll()
    }

    private func makeHarness(prewarmStandby: Bool = false,
                             standbyDelayAfterUse: Duration = .milliseconds(50),
                             exitGracePeriod: TimeInterval = 2.0,
                             replyLimit: Int = ClaudeShelfInterpreter.defaultReplyLimit,
                             extraEnvironment: [String: String] = [:]) -> ClaudeShelfHarness {
        let harness = ClaudeShelfHarness(
            prewarmStandby: prewarmStandby,
            standbyDelayAfterUse: standbyDelayAfterUse,
            exitGracePeriod: exitGracePeriod,
            replyLimit: replyLimit,
            extraEnvironment: extraEnvironment
        )
        harnesses.append(harness)
        return harness
    }

    private func isAlive(_ pid: Int32) -> Bool { !ClaudeShelfHarness.isGone(pid) }

    func testContractOverClaudeCLI() async throws {
        try await ShelfInterpreterContract.checkAll { self.makeHarness(prewarmStandby: false) }
    }

    func testContractOverClaudeCLIWithStandbyEnabled() async throws {
        try await ShelfInterpreterContract.checkAll { self.makeHarness(prewarmStandby: true) }
    }

    func testStandbyIsPromotedOnceClosedAfterOneInterpretationAndReplaced() async throws {
        let harness = makeHarness(prewarmStandby: true)
        harness.claudeInterpreter.prewarm()
        await waitUntil("standby initialized") { harness.claudeInterpreter.standbyIsInitialized }
        let standby1 = try XCTUnwrap(harness.claudeInterpreter.standbyPID)
        XCTAssertTrue(harness.messageEvents.isEmpty, "standby receives nothing before a request")

        harness.script(.complete(["shelf copy k7f2x"]))
        let reply1 = try await harness.interpreter.interpret(ShelfInterpreterContract.request())
        XCTAssertEqual(reply1, "shelf copy k7f2x")
        XCTAssertEqual(harness.messageEvents.last?["pid"] as? Int, Int(standby1), "promoted standby1")
        await waitUntil("first process closed") { !self.isAlive(standby1) }

        await waitUntil("replacement standby ready") {
            harness.claudeInterpreter.standbyIsInitialized && harness.claudeInterpreter.standbyPID != standby1
        }
        let standby2 = try XCTUnwrap(harness.claudeInterpreter.standbyPID)
        XCTAssertNotEqual(standby1, standby2)
        XCTAssertEqual(harness.messageEvents.count, 1, "replacement standby received no list")

        harness.script(.complete(["none"]))
        let reply2 = try await harness.interpreter.interpret(ShelfInterpreterContract.request(ref: "m3q8z", caption: "Okładka"))
        XCTAssertEqual(reply2, "none")
        XCTAssertEqual(harness.messageEvents.last?["pid"] as? Int, Int(standby2), "promoted standby2")
        await waitUntil("second process closed") { !self.isAlive(standby2) }
    }

    func testTwoConsecutiveInterpretationsDoNotSeeEachOther() async throws {
        let harness = makeHarness(prewarmStandby: true)
        harness.script(.complete(["shelf copy k7f2x"]))
        _ = try await harness.interpreter.interpret(ShelfInterpreterContract.request(
            "Weź, proszę, wklej screen jeden z półki", ref: "k7f2x", caption: "Wykres sprzedaży"))
        await waitUntil("next standby ready") { harness.claudeInterpreter.standbyIsInitialized }

        harness.script(.complete(["none"]))
        let second = ShelfInterpreterContract.request("Pokaż okładkę z półki", ref: "m3q8z", caption: "Okładka odcinka")
        _ = try await harness.interpreter.interpret(second)

        XCTAssertEqual(harness.messageEvents.count, 2)
        let firstPID = harness.messageEvents[0]["pid"] as? Int
        let secondPID = harness.messageEvents[1]["pid"] as? Int
        XCTAssertNotEqual(firstPID, secondPID)
        let firstCwd = harness.messageEvents[0]["cwd"] as? String
        let secondCwd = harness.messageEvents[1]["cwd"] as? String
        XCTAssertNotEqual(firstCwd, secondCwd)
        XCTAssertEqual(harness.sentTexts.last, [second.systemPrompt, second.message])
        for word in ["k7f2x", "Wykres sprzedaży", "screen jeden"] {
            XCTAssertFalse(harness.sent.last?.contains(word) ?? true, word)
        }
    }

    func testAccountChangeClosesStandbyAndBlocksBeforeSending() async throws {
        let harness = makeHarness(prewarmStandby: true)
        harness.claudeInterpreter.prewarm()
        await waitUntil("standby initialized") { harness.claudeInterpreter.standbyIsInitialized }
        let oldPID = try XCTUnwrap(harness.claudeInterpreter.standbyPID)

        // Immediate invalidation via syncConfiguration().
        harness.account = .account(Data([2]))
        harness.claudeInterpreter.syncConfiguration()
        XCTAssertNil(harness.claudeInterpreter.standbyPID)
        await waitUntil("old account standby closed") { !self.isAlive(oldPID) }

        // Next standby is launched under account 2; switch to account 3 without calling syncConfiguration().
        harness.claudeInterpreter.prewarm()
        await waitUntil("account 2 standby ready") { harness.claudeInterpreter.standbyIsInitialized }
        let account2PID = try XCTUnwrap(harness.claudeInterpreter.standbyPID)
        harness.account = .account(Data([3]))
        harness.script(.complete(["none"]))
        _ = try await harness.interpreter.interpret(ShelfInterpreterContract.request())
        await waitUntil("account 2 standby closed") { !self.isAlive(account2PID) }
        XCTAssertNotEqual(harness.messageEvents.last?["pid"] as? Int, Int(account2PID))

        // Account change during async beforeSending throws connectionChanged and sends nothing.
        let countBefore = harness.messageEvents.count
        harness.claudeInterpreter.prewarm()
        await waitUntil("account 3 standby ready") { harness.claudeInterpreter.standbyIsInitialized }
        let account3PID = try XCTUnwrap(harness.claudeInterpreter.standbyPID)
        do {
            _ = try await harness.interpreter.interpret(ShelfInterpreterContract.request(), beforeSending: {
                await MainActor.run { harness.account = .account(Data([4])) }
            })
            XCTFail("expected connectionChanged")
        } catch {
            XCTAssertEqual(error as? ShelfInterpretationFailure, .connectionChanged)
        }
        await waitUntil("account 3 standby closed") { !self.isAlive(account3PID) }
        XCTAssertEqual(harness.messageEvents.count, countBefore)

        // Unknown account never prewarms or promotes a standby.
        harness.account = .unknown
        harness.claudeInterpreter.prewarm()
        await settle(100)
        XCTAssertNil(harness.claudeInterpreter.standbyPID)
    }

    func testUnknownAccountRefusesBeforeSendingWithoutLaunching() async {
        let harness = makeHarness(prewarmStandby: true)
        harness.account = .unknown
        var beforeSendingCalled = false
        do {
            _ = try await harness.interpreter.interpret(ShelfInterpreterContract.request(), beforeSending: {
                await MainActor.run { beforeSendingCalled = true }
            })
            XCTFail("expected unavailable")
        } catch {
            XCTAssertEqual(error as? ShelfInterpretationFailure, .unavailable)
        }
        XCTAssertFalse(beforeSendingCalled)
        XCTAssertTrue(harness.launchEvents.isEmpty)
        XCTAssertTrue(harness.messageEvents.isEmpty)
        XCTAssertNil(harness.claudeInterpreter.captureAccountCheck())
    }

    func testModelChangeClosesStandby() async throws {
        let harness = makeHarness(prewarmStandby: true)
        harness.claudeInterpreter.prewarm()
        await waitUntil("sonnet standby ready") { harness.claudeInterpreter.standbyIsInitialized }
        let sonnetPID = try XCTUnwrap(harness.claudeInterpreter.standbyPID)

        harness.config = ClaudeShelfLaunchConfig(executablePath: harness.fakeExecutablePath, model: "opus", effort: "low")
        harness.claudeInterpreter.syncConfiguration()
        XCTAssertNil(harness.claudeInterpreter.standbyPID)
        await waitUntil("sonnet standby closed") { !self.isAlive(sonnetPID) }

        // Also handles model change without syncConfiguration() before interpret().
        harness.claudeInterpreter.prewarm()
        await waitUntil("opus standby ready") { harness.claudeInterpreter.standbyIsInitialized }
        let opusPID = try XCTUnwrap(harness.claudeInterpreter.standbyPID)
        harness.config = ClaudeShelfLaunchConfig(executablePath: harness.fakeExecutablePath, model: "haiku", effort: "low")
        harness.script(.complete(["none"]))
        _ = try await harness.interpreter.interpret(ShelfInterpreterContract.request())
        await waitUntil("opus standby closed") { !self.isAlive(opusPID) }
        let usedLaunch = try XCTUnwrap(harness.launchEvents.last)
        XCTAssertEqual(usedLaunch["model"] as? String, "haiku")
    }

    func testBeforeSendingRejectionWritesNothingToStandby() async throws {
        let harness = makeHarness(prewarmStandby: true)
        harness.claudeInterpreter.prewarm()
        await waitUntil("standby ready") { harness.claudeInterpreter.standbyIsInitialized }
        harness.script(.complete(["shelf copy k7f2x"]))
        do {
            _ = try await harness.interpreter.interpret(ShelfInterpreterContract.request(), beforeSending: {
                throw ShelfInterpretationFailure.connectionChanged
            })
            XCTFail("expected error")
        } catch {
            XCTAssertEqual(error as? ShelfInterpretationFailure, .connectionChanged)
        }
        XCTAssertTrue(harness.messageEvents.isEmpty, "standby never saw the list")
    }

    func testLaunchCommandFlagsEnvironmentAndEmptyTempDirectory() async throws {
        let harness = makeHarness(prewarmStandby: false, extraEnvironment: [
            "CLAUDECODE": "1",
            "CLAUDE_CODE_ENTRYPOINT": "cli",
            "CLAUDE_AGENT_SDK_VERSION": "1",
            "CLAUDE_EFFORT": "max",
            "CLAUDE_CODE_USE_BEDROCK": "1",
        ])
        harness.config = ClaudeShelfLaunchConfig(executablePath: harness.fakeExecutablePath, model: "opus", effort: "low")
        let request = ShelfInterpreterContract.request()
        harness.script(.complete(["none"]))
        _ = try await harness.interpreter.interpret(request)

        let launch = try XCTUnwrap(harness.launchEvents.first)
        let argv = try XCTUnwrap(launch["argv"] as? [String])
        func value(after flag: String) -> String? {
            guard let i = argv.firstIndex(of: flag), i + 1 < argv.count else { return nil }
            return argv[i + 1]
        }
        XCTAssertEqual(argv.first, "-p")
        XCTAssertEqual(value(after: "--input-format"), "stream-json")
        XCTAssertEqual(value(after: "--output-format"), "stream-json")
        XCTAssertTrue(argv.contains("--verbose"))
        XCTAssertTrue(argv.contains("--include-partial-messages"))
        XCTAssertEqual(value(after: "--model"), "opus")
        XCTAssertEqual(value(after: "--effort"), "low")
        XCTAssertEqual(value(after: "--tools"), "")
        XCTAssertTrue(argv.contains("--strict-mcp-config"))
        XCTAssertEqual(value(after: "--mcp-config"), #"{"mcpServers":{}}"#)
        XCTAssertTrue(argv.contains("--safe-mode"))
        XCTAssertTrue(argv.contains("--disable-slash-commands"))
        XCTAssertTrue(argv.contains("--no-session-persistence"))
        XCTAssertEqual(value(after: "--system-prompt"), request.systemPrompt)

        let envKeys = Set(try XCTUnwrap(launch["envKeys"] as? [String]))
        XCTAssertFalse(envKeys.contains("CLAUDECODE"))
        XCTAssertFalse(envKeys.contains("CLAUDE_CODE_ENTRYPOINT"))
        XCTAssertFalse(envKeys.contains("CLAUDE_AGENT_SDK_VERSION"))
        XCTAssertFalse(envKeys.contains("CLAUDE_EFFORT"))
        XCTAssertTrue(envKeys.contains("CLAUDE_CODE_USE_BEDROCK"))

        let cwd = try XCTUnwrap(launch["cwd"] as? String)
        XCTAssertEqual(launch["cwdEntries"] as? [String], [], "must run in an empty directory")
        // The directory is gone by now, so its symlinks no longer resolve: compare both without the /private prefix.
        func plain(_ path: String) -> String { path.hasPrefix("/private/") ? String(path.dropFirst("/private".count)) : path }
        let resolvedCwd = plain(URL(fileURLWithPath: cwd).standardizedFileURL.path)
        let resolvedRoot = plain(harness.tempRoot.standardizedFileURL.path)
        XCTAssertTrue(resolvedCwd.hasPrefix(resolvedRoot + "/"), "\(resolvedCwd) under \(resolvedRoot)")
        await waitUntil("temp cwd deleted after exit") { !FileManager.default.fileExists(atPath: cwd) }
    }

    func testStrictFailuresForBadStreamAndExit() async {
        let cases: [(String, [String: Any])] = [
            ("nonzeroExit", ["kind": "nonzeroExit", "text": "shelf copy k7f2x", "status": 3]),
            ("invalidJSON", ["kind": "invalidJSON", "text": "shelf copy k7f2x"]),
            ("trailingGarbage", ["kind": "trailingGarbage", "text": "shelf copy k7f2x"]),
            ("badUTF8", ["kind": "badUTF8", "text": "shelf copy k7f2x"]),
            ("resultWithoutReason", ["kind": "resultWithoutReason", "text": "shelf copy k7f2x"]),
            ("contradictoryReason", ["kind": "contradictoryReason", "text": "shelf copy k7f2x"]),
            ("syntheticAssistant", ["kind": "syntheticAssistant", "text": "shelf copy k7f2x"]),
            ("controlRequest", ["kind": "controlRequest", "text": "shelf copy k7f2x"]),
            ("toolUseBlock", ["kind": "toolUseBlock", "text": "shelf copy k7f2x"]),
            ("secondAssistant", ["kind": "secondAssistant", "text": "shelf copy k7f2x"]),
            ("textAfterMessageStop", ["kind": "textAfterMessageStop", "text": "shelf copy k7f2x"]),
            ("ignoresEOF", ["kind": "ignoresEOF", "text": "shelf copy k7f2x"]),
        ]
        for (label, script) in cases {
            let harness = makeHarness(prewarmStandby: false, exitGracePeriod: 0.6)
            harness.enqueueRawScript(script)
            do {
                let text = try await harness.interpreter.interpret(ShelfInterpreterContract.request())
                XCTFail("\(label): \(text)")
            } catch {
                XCTAssertTrue(error is ShelfInterpretationFailure, "\(label): \(error)")
            }
            XCTAssertEqual(harness.messageEvents.count, 1, label)
            let closed = await harness.isEveryContextClosed()
            XCTAssertTrue(closed, label)
        }
    }

    func testSeparateThinkingBlockIsLeftOut() async throws {
        let harness = makeHarness(prewarmStandby: false)
        harness.enqueueRawScript(["kind": "separateThinking", "pieces": ["shelf copy k7f2x"], "thinking": "plan"])
        let reply = try await harness.interpreter.interpret(ShelfInterpreterContract.request())
        XCTAssertEqual(reply, "shelf copy k7f2x")
    }

    func testMissingExecutableOrNilConfigReturnsUnavailable() async {
        let harness = makeHarness(prewarmStandby: false)
        harness.config = nil
        do {
            _ = try await harness.interpreter.interpret(ShelfInterpreterContract.request())
            XCTFail("expected unavailable")
        } catch {
            XCTAssertEqual(error as? ShelfInterpretationFailure, .unavailable)
        }

        harness.config = ClaudeShelfLaunchConfig(executablePath: "/definitely/missing/claude", model: "sonnet")
        do {
            _ = try await harness.interpreter.interpret(ShelfInterpreterContract.request())
            XCTFail("expected unavailable")
        } catch {
            XCTAssertEqual(error as? ShelfInterpretationFailure, .unavailable)
        }
        XCTAssertTrue(harness.launchEvents.isEmpty)
    }

    func testShutdownTerminatesStandby() async throws {
        let harness = makeHarness(prewarmStandby: true)
        harness.claudeInterpreter.prewarm()
        await waitUntil("standby ready") { harness.claudeInterpreter.standbyIsInitialized }
        let pid = try XCTUnwrap(harness.claudeInterpreter.standbyPID)
        harness.claudeInterpreter.shutdown()
        XCTAssertNil(harness.claudeInterpreter.standbyPID)
        await waitUntil(timeout: 3, "standby exited") { !self.isAlive(pid) }
    }

    func testAccountChangeBetweenLaunchAndWriteSendsNothing() async throws {
        let harness = makeHarness(prewarmStandby: false)
        harness.claudeInterpreter.beforeWriteHook = {
            await waitUntil("process launched") { harness.launchEvents.count == 1 }
            harness.account = .account(Data([2]))
            harness.claudeInterpreter.beforeWriteHook = nil
        }
        do {
            _ = try await harness.interpreter.interpret(ShelfInterpreterContract.request())
            XCTFail("expected connectionChanged")
        } catch {
            XCTAssertEqual(error as? ShelfInterpretationFailure, .connectionChanged)
        }
        XCTAssertEqual(harness.launchEvents.count, 1)
        XCTAssertTrue(harness.messageEvents.isEmpty, "nothing written after account changed")
        let pid = Int32(try XCTUnwrap(harness.launchEvents.first?["pid"] as? Int))
        await waitUntil("launched process closed") { !self.isAlive(pid) }
        XCTAssertTrue(harness.messageEvents.isEmpty, "nor logged by the time the process is gone")

        // Even if the account flips back after syncConfiguration() invalidated the unsent active process.
        let reverted = makeHarness(prewarmStandby: false)
        reverted.claudeInterpreter.beforeWriteHook = {
            await waitUntil("reverted process launched") { reverted.launchEvents.count == 1 }
            reverted.account = .account(Data([2]))
            reverted.claudeInterpreter.syncConfiguration()
            reverted.account = .account(Data([1]))
            reverted.claudeInterpreter.beforeWriteHook = nil
        }
        do {
            _ = try await reverted.interpreter.interpret(ShelfInterpreterContract.request())
            XCTFail("expected connectionChanged")
        } catch {
            XCTAssertEqual(error as? ShelfInterpretationFailure, .connectionChanged)
        }
        XCTAssertEqual(reverted.launchEvents.count, 1)
        XCTAssertTrue(reverted.messageEvents.isEmpty, "invalidated unsent process never received message")
        let revertedPID = Int32(try XCTUnwrap(reverted.launchEvents.first?["pid"] as? Int))
        await waitUntil("reverted process closed") { !self.isAlive(revertedPID) }
        XCTAssertTrue(reverted.messageEvents.isEmpty, "nor logged by the time the process is gone")
    }

    func testAccountChangeRightBeforeWriteBlockSendsNothing() async throws {
        let harness = makeHarness(prewarmStandby: false)
        harness.claudeInterpreter.writeStepHook = { step in
            guard step == .beforeFirstByte else { return }
            let done = DispatchSemaphore(value: 0)
            Task { @MainActor in
                // The process must have logged its launch before it is closed, or the test sees no launch at all.
                let deadline = Date().addingTimeInterval(20)
                while harness.launchEvents.isEmpty, Date() < deadline { try? await Task.sleep(for: .milliseconds(10)) }
                harness.account = .account(Data([2]))
                harness.claudeInterpreter.syncConfiguration()
                harness.claudeInterpreter.writeStepHook = nil
                done.signal()
            }
            done.wait()
        }
        do {
            _ = try await harness.interpreter.interpret(ShelfInterpreterContract.request())
            XCTFail("expected connectionChanged")
        } catch {
            XCTAssertEqual(error as? ShelfInterpretationFailure, .connectionChanged)
        }
        XCTAssertEqual(harness.launchEvents.count, 1)
        XCTAssertTrue(harness.messageEvents.isEmpty, "nothing written when invalidated right before stdin.write")
        let pid = Int32(try XCTUnwrap(harness.launchEvents.first?["pid"] as? Int))
        await waitUntil("launched process closed") { !self.isAlive(pid) }
        XCTAssertTrue(harness.messageEvents.isEmpty, "nor logged by the time the process is gone")
    }

    /// Runs `work` on the main actor while the write queue waits at `step`.
    private func pauseWrite(of harness: ClaudeShelfHarness, at step: ClaudeShelfWriteStep,
                            _ work: @escaping @MainActor @Sendable () async -> Void) {
        harness.claudeInterpreter.writeStepHook = { reached in
            guard reached == step else { return }
            let done = DispatchSemaphore(value: 0)
            Task { @MainActor in
                await work()
                done.signal()
            }
            done.wait()
        }
    }

    func testAccountChangeInTheWriteWindowSendsNotASingleByte() async throws {
        let harness = makeHarness(prewarmStandby: false)
        let received = try harness.recordRawInput()
        let window = WriteWindow()
        pauseWrite(of: harness, at: .beforeFirstByte) {
            await waitUntil("child reads its input") { FileManager.default.fileExists(atPath: received.path) }
            window.pid = harness.claudeInterpreter.activePIDs.first
            harness.account = .account(Data([2]))
            harness.claudeInterpreter.syncConfiguration()
            // Switching back doesn't revive a message that was already stopped.
            harness.account = .account(Data([1]))
        }
        do {
            _ = try await harness.interpreter.interpret(ShelfInterpreterContract.request())
            XCTFail("expected connectionChanged")
        } catch {
            XCTAssertEqual(error as? ShelfInterpretationFailure, .connectionChanged)
        }
        let pid = try XCTUnwrap(window.pid)
        await waitUntil("child closed") { !self.isAlive(pid) }
        XCTAssertEqual(try Data(contentsOf: received), Data())
    }

    func testUnreportedAccountChangeIsReadAgainBeforeTheFirstByte() async throws {
        let harness = makeHarness(prewarmStandby: false)
        let received = try harness.recordRawInput()
        let window = WriteWindow()
        pauseWrite(of: harness, at: .beforeAccountCheck) {
            await waitUntil("child reads its input") { FileManager.default.fileExists(atPath: received.path) }
            window.pid = harness.claudeInterpreter.activePIDs.first
            harness.account = .account(Data([2])) // no syncConfiguration()
        }
        do {
            _ = try await harness.interpreter.interpret(ShelfInterpreterContract.request())
            XCTFail("expected connectionChanged")
        } catch {
            XCTAssertEqual(error as? ShelfInterpretationFailure, .connectionChanged)
        }
        let pid = try XCTUnwrap(window.pid)
        await waitUntil("child closed") { !self.isAlive(pid) }
        XCTAssertEqual(try Data(contentsOf: received), Data())
    }

    func testAccountChangeRightAfterTheFirstByteCountsAsSent() async throws {
        let harness = makeHarness(prewarmStandby: false)
        harness.script(.complete(["shelf copy k7f2x"]))
        let window = WriteWindow()
        pauseWrite(of: harness, at: .afterFirstByte) {
            window.pid = harness.claudeInterpreter.activePIDs.first
            harness.account = .account(Data([2]))
            harness.claudeInterpreter.syncConfiguration()
            window.activeAfterChange = harness.claudeInterpreter.activePIDs
        }
        let request = ShelfInterpreterContract.request()
        let reply = try await harness.interpreter.interpret(request)
        XCTAssertEqual(reply, "shelf copy k7f2x")
        let pid = try XCTUnwrap(window.pid)
        XCTAssertEqual(window.activeAfterChange, [pid], "a process that is being written to is not invalidated")
        await waitUntil("process closed") { !self.isAlive(pid) }
        XCTAssertEqual(harness.sentTexts, [[request.systemPrompt, request.message]], "the whole message went out once")
    }

    func testProcessGoneBeforeTheStoppedWriteResumesTheCallerOnce() async throws {
        let harness = makeHarness(prewarmStandby: false)
        let window = WriteWindow()
        pauseWrite(of: harness, at: .beforeFirstByte) {
            await waitUntil("process launched") { harness.launchEvents.count == 1 }
            harness.account = .account(Data([2]))
            harness.claudeInterpreter.syncConfiguration()
            // Leaves the list only after the exit was handled, so the exit resumes the caller, not the write queue.
            await waitUntil("exit handled") { harness.claudeInterpreter.closingPIDs.isEmpty }
            window.isReleased = true
        }
        do {
            _ = try await harness.interpreter.interpret(ShelfInterpreterContract.request())
            XCTFail("expected connectionChanged")
        } catch {
            XCTAssertEqual(error as? ShelfInterpretationFailure, .connectionChanged)
        }
        // A second resume by the released write queue would trap in CheckedContinuation.
        await waitUntil("write queue released") { window.isReleased }
        await settle(100)
        XCTAssertTrue(harness.messageEvents.isEmpty)
    }

    func testCancellationInTheWriteWindowSendsNotASingleByte() async throws {
        let harness = makeHarness(prewarmStandby: false)
        let received = try harness.recordRawInput()
        let window = WriteWindow()
        pauseWrite(of: harness, at: .beforeFirstByte) {
            await waitUntil("child reads its input") { FileManager.default.fileExists(atPath: received.path) }
            window.pid = harness.claudeInterpreter.activePIDs.first
            window.task?.cancel()
        }
        let task = Task { try await harness.interpreter.interpret(ShelfInterpreterContract.request()) }
        window.task = task
        let outcome = await waitForTaskResult(task, timeout: 20)
        guard case .failure(let error)? = outcome else {
            return XCTFail("expected CancellationError, got \(String(describing: outcome))")
        }
        XCTAssertTrue(error is CancellationError, "expected CancellationError, got \(error)")
        let pid = try XCTUnwrap(window.pid)
        await waitUntil("child closed") { !self.isAlive(pid) }
        XCTAssertEqual(try Data(contentsOf: received), Data())
    }

    func testShutdownInTheWriteWindowSendsNotASingleByteAndDoesNotDeadlock() async throws {
        // `.beforeAccountCheck`: the write queue waits for the main actor while `shutdown()` holds it.
        for step in [ClaudeShelfWriteStep.beforeAccountCheck, .beforeFirstByte] {
            let harness = makeHarness(prewarmStandby: false)
            let received = try harness.recordRawInput()
            let window = WriteWindow()
            let shutdown: @MainActor @Sendable () -> Void = {
                let started = ContinuousClock.now
                harness.claudeInterpreter.shutdown()
                window.shutdownTime = started.duration(to: .now)
            }
            pauseWrite(of: harness, at: step) {
                await waitUntil("child reads its input") { FileManager.default.fileExists(atPath: received.path) }
                window.pid = harness.claudeInterpreter.activePIDs.first
                if step == .beforeFirstByte {
                    shutdown()
                } else {
                    // Queued on the main queue ahead of the account check.
                    DispatchQueue.main.async { MainActor.assumeIsolated { shutdown() } }
                }
            }
            let task = Task { try await harness.interpreter.interpret(ShelfInterpreterContract.request()) }
            let outcome = await waitForTaskResult(task, timeout: 20)
            guard case .failure(let error)? = outcome else {
                return XCTFail("\(step): expected CancellationError, got \(String(describing: outcome))")
            }
            XCTAssertTrue(error is CancellationError, "\(step): \(error)")
            XCTAssertLessThan(try XCTUnwrap(window.shutdownTime), .seconds(1.5), "\(step)")
            let pid = try XCTUnwrap(window.pid)
            await waitUntil("child closed") { !self.isAlive(pid) }
            XCTAssertEqual(try Data(contentsOf: received), Data(), "\(step)")
        }
    }

    func testShutdownDuringActiveTurnIgnoringSIGTERM() async throws {
        let harness = makeHarness(prewarmStandby: true, standbyDelayAfterUse: .milliseconds(50))
        harness.enqueueRawScript(["kind": "ignoresSIGTERM", "text": "shelf copy k7f2x"])
        let task = Task { try await harness.interpreter.interpret(ShelfInterpreterContract.request()) }
        await waitUntil("process ignoring SIGTERM") {
            harness.loggedEvents.contains { ($0["event"] as? String) == "ignoring_sigterm" }
        }
        let pid = Int32(try XCTUnwrap(harness.messageEvents.first?["pid"] as? Int))
        let cwd = try XCTUnwrap(harness.messageEvents.first?["cwd"] as? String)
        let launchesBeforeShutdown = harness.launchEvents.count

        harness.claudeInterpreter.shutdown()
        await waitUntil(timeout: 2.0, "process killed during shutdown") { ClaudeShelfHarness.isGone(pid) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: cwd), "temp directory must be removed synchronously")

        let outcome = await waitForTaskResult(task, timeout: 2.0)
        guard case .failure(let error)? = outcome else {
            return XCTFail("expected CancellationError, got \(String(describing: outcome))")
        }
        XCTAssertTrue(error is CancellationError, "expected CancellationError, got \(error)")

        await settle(150)
        XCTAssertNil(harness.claudeInterpreter.standbyPID, "no replacement standby after shutdown")
        XCTAssertEqual(harness.launchEvents.count, launchesBeforeShutdown, "no new process after shutdown")

        do {
            _ = try await harness.interpreter.interpret(ShelfInterpreterContract.request())
            XCTFail("expected unavailable after shutdown")
        } catch {
            XCTAssertEqual(error as? ShelfInterpretationFailure, .unavailable)
        }
    }

    func testShutdownWithFullPipeAndIgnoredSIGTERM() async throws {
        let harness = makeHarness(prewarmStandby: false, extraEnvironment: ["FAKE_CLAUDE_NO_READ_STDIN": "1"])
        let oversized = String(repeating: "A", count: 256 * 1024)
        let window = WriteWindow()
        pauseWrite(of: harness, at: .afterFirstByte) { window.isReleased = true }
        let task = Task { try await harness.claudeInterpreter.interpretRawForTesting(message: oversized) }
        await waitUntil("process ignoring SIGTERM without reading stdin") {
            harness.loggedEvents.contains { ($0["event"] as? String) == "ignoring_sigterm_no_read_stdin" }
        }
        let launch = try XCTUnwrap(harness.launchEvents.first)
        let pid = Int32(try XCTUnwrap(launch["pid"] as? Int))
        let cwd = try XCTUnwrap(launch["cwd"] as? String)
        await waitUntil("writing has begun") { window.isReleased }
        await settle(50)

        let started = ContinuousClock.now
        harness.claudeInterpreter.shutdown()
        let elapsed = started.duration(to: .now)
        XCTAssertLessThan(elapsed, .seconds(1.5), "shutdown must not block on full stdin pipe")
        await waitUntil(timeout: 2.0, "process killed") { ClaudeShelfHarness.isGone(pid) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: cwd))
        let outcome = await waitForTaskResult(task, timeout: 2.0)
        guard case .failure? = outcome else {
            return XCTFail("expected failure after shutdown, got \(String(describing: outcome))")
        }
    }

    func testDiscardedStandbyIgnoringSIGTERMIsKilledByShutdown() async throws {
        let harness = makeHarness(prewarmStandby: true, extraEnvironment: ["FAKE_CLAUDE_STANDBY_IGNORE_SIGTERM": "1"])
        harness.claudeInterpreter.prewarm()
        await waitUntil("standby ignoring SIGTERM") {
            harness.loggedEvents.contains { ($0["event"] as? String) == "standby_ignoring_sigterm" }
        }
        let launch = try XCTUnwrap(harness.launchEvents.first)
        let pid = Int32(try XCTUnwrap(launch["pid"] as? Int))
        let cwd = try XCTUnwrap(launch["cwd"] as? String)

        // Reject standby via model change: it moves to `closingProcesses`.
        harness.config = ClaudeShelfLaunchConfig(executablePath: harness.fakeExecutablePath, model: "opus", effort: "low")
        harness.claudeInterpreter.syncConfiguration()
        XCTAssertNil(harness.claudeInterpreter.standbyPID)
        XCTAssertTrue(harness.claudeInterpreter.closingPIDs.contains(pid))

        // Immediate shutdown must kill the discarded standby promptly.
        harness.claudeInterpreter.shutdown()
        await waitUntil(timeout: 2.0, "discarded standby killed by shutdown") { ClaudeShelfHarness.isGone(pid) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: cwd))
    }

    func testProcessClosingStdinEarlyFailsWithoutSIGPIPECrash() async {
        let harness = makeHarness(prewarmStandby: false, extraEnvironment: ["FAKE_CLAUDE_CLOSE_STDIN_ON_INIT": "1"])
        harness.claudeInterpreter.beforeWriteHook = {
            await waitUntil("stdin closed early") {
                harness.loggedEvents.contains { ($0["event"] as? String) == "stdin_closed_early" }
            }
            harness.claudeInterpreter.beforeWriteHook = nil
        }
        harness.script(.complete(["shelf copy k7f2x"]))
        do {
            let text = try await harness.interpreter.interpret(ShelfInterpreterContract.request())
            XCTFail(text)
        } catch {
            XCTAssertTrue(error is ShelfInterpretationFailure, "\(error)")
        }
    }

    /// It neither exits nor says anything, and ignores SIGTERM: the caller still gets an answer.
    func testProcessThatClosesStdinAndStaysSilentIsKilledAndFails() async throws {
        let harness = makeHarness(prewarmStandby: false, extraEnvironment: ["FAKE_CLAUDE_CLOSE_STDIN_ON_INIT": "hang"])
        harness.claudeInterpreter.beforeWriteHook = {
            await waitUntil("stdin closed early") {
                harness.loggedEvents.contains { ($0["event"] as? String) == "stdin_closed_early" }
            }
            harness.claudeInterpreter.beforeWriteHook = nil
        }
        let task = Task { try await harness.interpreter.interpret(ShelfInterpreterContract.request()) }
        let outcome = await waitForTaskResult(task, timeout: 20)
        guard case .failure(let error)? = outcome else {
            harness.claudeInterpreter.shutdown()
            return XCTFail("expected a failure, got \(String(describing: outcome))")
        }
        XCTAssertTrue(error is ShelfInterpretationFailure, "\(error)")
        let pid = Int32(try XCTUnwrap(harness.launchEvents.first?["pid"] as? Int))
        await waitUntil("the silent process is gone") { ClaudeShelfHarness.isGone(pid) }
    }

    func testDuplicateInitAfterStandbyPromotionFails() async throws {
        let harness = makeHarness(prewarmStandby: true)
        harness.claudeInterpreter.prewarm()
        await waitUntil("standby initialized") { harness.claudeInterpreter.standbyIsInitialized }
        let standbyPID = try XCTUnwrap(harness.claudeInterpreter.standbyPID)
        harness.enqueueRawScript(["kind": "secondInit", "text": "shelf copy k7f2x"])
        do {
            let text = try await harness.interpreter.interpret(ShelfInterpreterContract.request())
            XCTFail(text)
        } catch {
            XCTAssertEqual(error as? ShelfInterpretationFailure, .failed)
        }
        XCTAssertEqual(harness.messageEvents.first?["pid"] as? Int, Int(standbyPID))
    }

    func testStandbyWithPartialLineIsNotPromoted() async throws {
        let marker = FileManager.default.temporaryDirectory
            .appendingPathComponent("glide-partial-marker-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: marker) }
        let harness = makeHarness(prewarmStandby: true, extraEnvironment: ["FAKE_CLAUDE_STANDBY_PARTIAL_MARKER": marker])
        harness.claudeInterpreter.prewarm()
        await waitUntil("partial standby initialized") { harness.claudeInterpreter.standbyIsInitialized }
        let partialPID = try XCTUnwrap(harness.claudeInterpreter.standbyPID)
        await waitUntil("standby buffered partial line") { harness.claudeInterpreter.standbyHasBufferedRemainder }
        // Next interpretation must discard the partial-buffer standby and launch a fresh clean one.
        harness.script(.complete(["none"]))
        let reply = try await harness.interpreter.interpret(ShelfInterpreterContract.request())
        XCTAssertEqual(reply, "none")
        await waitUntil("partial standby closed") { !self.isAlive(partialPID) }
        XCTAssertNotEqual(harness.messageEvents.first?["pid"] as? Int, Int(partialPID))
    }

    func testStandbyTaintAndOverflowCloseImmediately() async throws {
        let tainted = makeHarness(prewarmStandby: true, extraEnvironment: ["FAKE_CLAUDE_STANDBY_TAINT": "1"])
        tainted.claudeInterpreter.prewarm()
        await waitUntil("tainted standby launched") { tainted.launchEvents.count == 1 }
        let taintedPID = Int32(try XCTUnwrap(tainted.launchEvents.first?["pid"] as? Int))
        await waitUntil(timeout: 3, "tainted standby closed immediately") { !self.isAlive(taintedPID) }
        XCTAssertTrue(tainted.messageEvents.isEmpty)

        let overflow = makeHarness(prewarmStandby: true, replyLimit: 512,
                                   extraEnvironment: ["FAKE_CLAUDE_STANDBY_OVERFLOW": "1"])
        overflow.claudeInterpreter.prewarm()
        await waitUntil("overflow standby launched") { overflow.launchEvents.count == 1 }
        let overflowPID = Int32(try XCTUnwrap(overflow.launchEvents.first?["pid"] as? Int))
        await waitUntil(timeout: 3, "overflow standby closed immediately") { !self.isAlive(overflowPID) }
        XCTAssertTrue(overflow.messageEvents.isEmpty)
    }

    func testReplyLimitRejectsOverlongOutput() async {
        // Comfortably fits the ~260 B system/init line, rejects the 1200 B reply.
        let harness = makeHarness(prewarmStandby: false, replyLimit: 800)
        harness.script(.complete([String(repeating: "x", count: 1200)]))
        do {
            let text = try await harness.interpreter.interpret(ShelfInterpreterContract.request())
            XCTFail(text)
        } catch {
            XCTAssertEqual(error as? ShelfInterpretationFailure, .failed)
        }
        XCTAssertEqual(harness.messageEvents.count, 1, "limit must trigger on the reply, not on init")
    }

    private func waitForTaskResult<T: Sendable>(_ task: Task<T, Error>, timeout: TimeInterval) async -> Result<T, Error>? {
        let box = TaskResultBox<T>()
        Task {
            let r = await task.result
            box.lock.withLock { box.result = r }
        }
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let result = box.lock.withLock({ box.result }) { return result }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return box.lock.withLock { box.result }
    }

    func testModelIsPassedVerbatimWithoutGuessing() async throws {
        for model in ["sonnet", "opus", "haiku", "claude-sonnet-5-6"] {
            let harness = makeHarness(prewarmStandby: false)
            harness.config = ClaudeShelfLaunchConfig(executablePath: harness.fakeExecutablePath, model: model)
            harness.script(.complete(["none"]))
            _ = try await harness.interpreter.interpret(ShelfInterpreterContract.request())
            XCTAssertEqual(harness.launchEvents.last?["model"] as? String, model)
        }
    }

    // MARK: Pure unit tests for accumulator & line splitter

    func testReplyAccumulatorUnitCases() {
        // Realistic sequence with thinking + text blocks, indices, stops, assistant before message_stop.
        var ok = ClaudeShelfReplyAccumulator()
        _ = ok.ingest(lineData: Data(#"{"type":"system","subtype":"init","session_id":"s1","model":"sonnet"}"#.utf8))
        _ = ok.ingest(lineData: Data(#"{"type":"stream_event","event":{"type":"message_start","message":{"id":"m1","role":"assistant","content":[]}}}"#.utf8))
        _ = ok.ingest(lineData: Data(#"{"type":"stream_event","event":{"type":"content_block_start","index":0,"content_block":{"type":"thinking"}}}"#.utf8))
        _ = ok.ingest(lineData: Data(#"{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"plan"}}}"#.utf8))
        _ = ok.ingest(lineData: Data(#"{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"signature_delta","signature":"sig"}}}"#.utf8))
        _ = ok.ingest(lineData: Data(#"{"type":"stream_event","event":{"type":"content_block_stop","index":0}}"#.utf8))
        _ = ok.ingest(lineData: Data(#"{"type":"stream_event","event":{"type":"content_block_start","index":1,"content_block":{"type":"redacted_thinking"}}}"#.utf8))
        _ = ok.ingest(lineData: Data(#"{"type":"stream_event","event":{"type":"content_block_stop","index":1}}"#.utf8))
        _ = ok.ingest(lineData: Data(#"{"type":"stream_event","event":{"type":"content_block_start","index":2,"content_block":{"type":"text","text":""}}}"#.utf8))
        _ = ok.ingest(lineData: Data(#"{"type":"stream_event","event":{"type":"content_block_delta","index":2,"delta":{"type":"text_delta","text":"shelf copy k7f2x"}}}"#.utf8))
        _ = ok.ingest(lineData: Data(#"{"type":"stream_event","event":{"type":"content_block_stop","index":2}}"#.utf8))
        _ = ok.ingest(lineData: Data(#"{"type":"assistant","message":{"model":"sonnet","content":[{"type":"thinking","thinking":"plan"},{"type":"redacted_thinking","data":"x"},{"type":"text","text":"shelf copy k7f2x"}],"stop_reason":null}}"#.utf8))
        _ = ok.ingest(lineData: Data(#"{"type":"stream_event","event":{"type":"message_delta","delta":{"stop_reason":"end_turn"}}}"#.utf8))
        _ = ok.ingest(lineData: Data(#"{"type":"stream_event","event":{"type":"message_stop"}}"#.utf8))
        let action = ok.ingest(lineData: Data(#"{"type":"result","subtype":"success","is_error":false,"result":"shelf copy k7f2x","terminal_reason":"completed"}"#.utf8))
        XCTAssertTrue(action.shouldCloseStdin)
        XCTAssertEqual(ok.finalize(exitReason: .exit, exitStatus: 0, hadIOError: false), .success("shelf copy k7f2x"))

        // Exact fake-claude.py success sequence (lines 132-161).
        var fakeClaude = ClaudeShelfReplyAccumulator()
        _ = fakeClaude.ingest(lineData: Data(#"{"type":"system","subtype":"init","cwd":"/tmp","session_id":"fake-1","tools":[],"mcp_servers":[],"model":"sonnet","permissionMode":"default","apiKeySource":"none"}"#.utf8))
        _ = fakeClaude.ingest(lineData: Data(#"{"type":"stream_event","event":{"type":"message_start","message":{"id":"msg_1","role":"assistant","content":[]}}}"#.utf8))
        _ = fakeClaude.ingest(lineData: Data(#"{"type":"stream_event","event":{"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}}"#.utf8))
        _ = fakeClaude.ingest(lineData: Data(#"{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"say \"hi\""}}}"#.utf8))
        _ = fakeClaude.ingest(lineData: Data(#"{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"\ndone"}}}"#.utf8))
        _ = fakeClaude.ingest(lineData: Data(#"{"type":"stream_event","event":{"type":"content_block_stop","index":0}}"#.utf8))
        _ = fakeClaude.ingest(lineData: Data(#"{"type":"assistant","session_id":"fake-1","message":{"id":"msg","model":"sonnet","role":"assistant","content":[{"type":"text","text":"say \"hi\"\ndone"}],"stop_reason":null}}"#.utf8))
        _ = fakeClaude.ingest(lineData: Data(#"{"type":"stream_event","event":{"type":"message_delta","delta":{"stop_reason":"end_turn"}}}"#.utf8))
        _ = fakeClaude.ingest(lineData: Data(#"{"type":"stream_event","event":{"type":"message_stop"}}"#.utf8))
        _ = fakeClaude.ingest(lineData: Data(#"{"type":"result","subtype":"success","is_error":false,"duration_ms":1,"duration_api_ms":1,"result":"say \"hi\"\ndone","session_id":"fake-1","total_cost_usd":0.0001,"usage":{"input_tokens":10,"output_tokens":5,"cache_read_input_tokens":0},"terminal_reason":"completed"}"#.utf8))
        XCTAssertEqual(fakeClaude.finalize(exitReason: .exit, exitStatus: 0, hadIOError: false), .success("say \"hi\"\ndone"))

        var mismatch = ClaudeShelfReplyAccumulator()
        _ = mismatch.ingest(lineData: Data(#"{"type":"stream_event","event":{"type":"message_start","message":{"content":[]}}}"#.utf8))
        _ = mismatch.ingest(lineData: Data(#"{"type":"stream_event","event":{"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}}"#.utf8))
        _ = mismatch.ingest(lineData: Data(#"{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"shelf copy k7f2x"}}}"#.utf8))
        _ = mismatch.ingest(lineData: Data(#"{"type":"stream_event","event":{"type":"content_block_stop","index":0}}"#.utf8))
        _ = mismatch.ingest(lineData: Data(#"{"type":"stream_event","event":{"type":"message_stop"}}"#.utf8))
        _ = mismatch.ingest(lineData: Data(#"{"type":"result","subtype":"success","is_error":false,"result":"shelf paste k7f2x here","terminal_reason":"completed"}"#.utf8))
        XCTAssertEqual(mismatch.finalize(exitReason: .exit, exitStatus: 0, hadIOError: false), .failure(.cutOff))

        var nonEmptyStart = ClaudeShelfReplyAccumulator()
        _ = nonEmptyStart.ingest(lineData: Data(#"{"type":"stream_event","event":{"type":"message_start","message":{"content":[]}}}"#.utf8))
        _ = nonEmptyStart.ingest(lineData: Data(#"{"type":"stream_event","event":{"type":"content_block_start","index":0,"content_block":{"type":"text","text":"shelf "}}}"#.utf8))
        _ = nonEmptyStart.ingest(lineData: Data(#"{"type":"result","subtype":"success","is_error":false,"result":"shelf ","terminal_reason":"completed"}"#.utf8))
        XCTAssertEqual(nonEmptyStart.finalize(exitReason: .exit, exitStatus: 0, hadIOError: false), .failure(.cutOff))

        var nonEmptyMessageStartContent = ClaudeShelfReplyAccumulator()
        _ = nonEmptyMessageStartContent.ingest(lineData: Data(#"{"type":"stream_event","event":{"type":"message_start","message":{"content":[{"type":"text","text":"x"}]}}}"#.utf8))
        _ = nonEmptyMessageStartContent.ingest(lineData: Data(#"{"type":"result","subtype":"success","is_error":false,"result":"x","terminal_reason":"completed"}"#.utf8))
        XCTAssertEqual(nonEmptyMessageStartContent.finalize(exitReason: .exit, exitStatus: 0, hadIOError: false), .failure(.cutOff))

        var textBeforeMessageStart = ClaudeShelfReplyAccumulator()
        _ = textBeforeMessageStart.ingest(lineData: Data(#"{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"shelf copy k7f2x"}}}"#.utf8))
        _ = textBeforeMessageStart.ingest(lineData: Data(#"{"type":"result","subtype":"success","is_error":false,"result":"shelf copy k7f2x","terminal_reason":"completed"}"#.utf8))
        XCTAssertEqual(textBeforeMessageStart.finalize(exitReason: .exit, exitStatus: 0, hadIOError: false), .failure(.cutOff))

        var secondStreamTextBlock = ClaudeShelfReplyAccumulator()
        _ = secondStreamTextBlock.ingest(lineData: Data(#"{"type":"stream_event","event":{"type":"message_start","message":{"content":[]}}}"#.utf8))
        _ = secondStreamTextBlock.ingest(lineData: Data(#"{"type":"stream_event","event":{"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}}"#.utf8))
        _ = secondStreamTextBlock.ingest(lineData: Data(#"{"type":"stream_event","event":{"type":"content_block_stop","index":0}}"#.utf8))
        _ = secondStreamTextBlock.ingest(lineData: Data(#"{"type":"stream_event","event":{"type":"content_block_start","index":1,"content_block":{"type":"text","text":""}}}"#.utf8))
        _ = secondStreamTextBlock.ingest(lineData: Data(#"{"type":"result","subtype":"success","is_error":false,"result":"","terminal_reason":"completed"}"#.utf8))
        XCTAssertEqual(secondStreamTextBlock.finalize(exitReason: .exit, exitStatus: 0, hadIOError: false), .failure(.cutOff))

        var textDeltaInThinkingBlock = ClaudeShelfReplyAccumulator()
        _ = textDeltaInThinkingBlock.ingest(lineData: Data(#"{"type":"stream_event","event":{"type":"message_start","message":{"content":[]}}}"#.utf8))
        _ = textDeltaInThinkingBlock.ingest(lineData: Data(#"{"type":"stream_event","event":{"type":"content_block_start","index":0,"content_block":{"type":"thinking"}}}"#.utf8))
        _ = textDeltaInThinkingBlock.ingest(lineData: Data(#"{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"sneaky"}}}"#.utf8))
        _ = textDeltaInThinkingBlock.ingest(lineData: Data(#"{"type":"result","subtype":"success","is_error":false,"result":"sneaky","terminal_reason":"completed"}"#.utf8))
        XCTAssertEqual(textDeltaInThinkingBlock.finalize(exitReason: .exit, exitStatus: 0, hadIOError: false), .failure(.failed))

        var deltaAfterBlockStop = ClaudeShelfReplyAccumulator()
        _ = deltaAfterBlockStop.ingest(lineData: Data(#"{"type":"stream_event","event":{"type":"message_start","message":{"content":[]}}}"#.utf8))
        _ = deltaAfterBlockStop.ingest(lineData: Data(#"{"type":"stream_event","event":{"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}}"#.utf8))
        _ = deltaAfterBlockStop.ingest(lineData: Data(#"{"type":"stream_event","event":{"type":"content_block_stop","index":0}}"#.utf8))
        _ = deltaAfterBlockStop.ingest(lineData: Data(#"{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"late"}}}"#.utf8))
        _ = deltaAfterBlockStop.ingest(lineData: Data(#"{"type":"result","subtype":"success","is_error":false,"result":"late","terminal_reason":"completed"}"#.utf8))
        XCTAssertEqual(deltaAfterBlockStop.finalize(exitReason: .exit, exitStatus: 0, hadIOError: false), .failure(.cutOff))

        var deltaWrongIndex = ClaudeShelfReplyAccumulator()
        _ = deltaWrongIndex.ingest(lineData: Data(#"{"type":"stream_event","event":{"type":"message_start","message":{"content":[]}}}"#.utf8))
        _ = deltaWrongIndex.ingest(lineData: Data(#"{"type":"stream_event","event":{"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}}"#.utf8))
        _ = deltaWrongIndex.ingest(lineData: Data(#"{"type":"stream_event","event":{"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"wrong"}}}"#.utf8))
        _ = deltaWrongIndex.ingest(lineData: Data(#"{"type":"result","subtype":"success","is_error":false,"result":"wrong","terminal_reason":"completed"}"#.utf8))
        XCTAssertEqual(deltaWrongIndex.finalize(exitReason: .exit, exitStatus: 0, hadIOError: false), .failure(.cutOff))

        var assistantAfterStop = ClaudeShelfReplyAccumulator()
        _ = assistantAfterStop.ingest(lineData: Data(#"{"type":"stream_event","event":{"type":"message_start","message":{"content":[]}}}"#.utf8))
        _ = assistantAfterStop.ingest(lineData: Data(#"{"type":"stream_event","event":{"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}}"#.utf8))
        _ = assistantAfterStop.ingest(lineData: Data(#"{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"shelf copy k7f2x"}}}"#.utf8))
        _ = assistantAfterStop.ingest(lineData: Data(#"{"type":"stream_event","event":{"type":"content_block_stop","index":0}}"#.utf8))
        _ = assistantAfterStop.ingest(lineData: Data(#"{"type":"stream_event","event":{"type":"message_stop"}}"#.utf8))
        _ = assistantAfterStop.ingest(lineData: Data(#"{"type":"assistant","message":{"model":"sonnet","content":[{"type":"text","text":"shelf copy k7f2x"}]}}"#.utf8))
        _ = assistantAfterStop.ingest(lineData: Data(#"{"type":"result","subtype":"success","is_error":false,"result":"shelf copy k7f2x","terminal_reason":"completed"}"#.utf8))
        XCTAssertEqual(assistantAfterStop.finalize(exitReason: .exit, exitStatus: 0, hadIOError: false), .failure(.cutOff))

        var resultWithoutMessageStop = ClaudeShelfReplyAccumulator()
        _ = resultWithoutMessageStop.ingest(lineData: Data(#"{"type":"stream_event","event":{"type":"message_start","message":{"content":[]}}}"#.utf8))
        _ = resultWithoutMessageStop.ingest(lineData: Data(#"{"type":"stream_event","event":{"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}}"#.utf8))
        _ = resultWithoutMessageStop.ingest(lineData: Data(#"{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"shelf copy k7f2x"}}}"#.utf8))
        _ = resultWithoutMessageStop.ingest(lineData: Data(#"{"type":"stream_event","event":{"type":"content_block_stop","index":0}}"#.utf8))
        _ = resultWithoutMessageStop.ingest(lineData: Data(#"{"type":"result","subtype":"success","is_error":false,"result":"shelf copy k7f2x","terminal_reason":"completed"}"#.utf8))
        XCTAssertEqual(resultWithoutMessageStop.finalize(exitReason: .exit, exitStatus: 0, hadIOError: false), .failure(.cutOff))

        var twoTextBlocks = ClaudeShelfReplyAccumulator()
        _ = twoTextBlocks.ingest(lineData: Data(#"{"type":"assistant","message":{"model":"sonnet","content":[{"type":"text","text":"a"},{"type":"text","text":"b"}]}}"#.utf8))
        _ = twoTextBlocks.ingest(lineData: Data(#"{"type":"result","subtype":"success","is_error":false,"result":"ab","terminal_reason":"completed"}"#.utf8))
        XCTAssertEqual(twoTextBlocks.finalize(exitReason: .exit, exitStatus: 0, hadIOError: false), .failure(.cutOff))

        var unknownBlockStart = ClaudeShelfReplyAccumulator()
        _ = unknownBlockStart.ingest(lineData: Data(#"{"type":"stream_event","event":{"type":"message_start","message":{"content":[]}}}"#.utf8))
        _ = unknownBlockStart.ingest(lineData: Data(#"{"type":"stream_event","event":{"type":"content_block_start","index":0,"content_block":{"type":"mystery"}}}"#.utf8))
        _ = unknownBlockStart.ingest(lineData: Data(#"{"type":"result","subtype":"success","is_error":false,"result":"shelf copy k7f2x","terminal_reason":"completed"}"#.utf8))
        XCTAssertEqual(unknownBlockStart.finalize(exitReason: .exit, exitStatus: 0, hadIOError: false), .failure(.failed))

        var unknownAssistantBlock = ClaudeShelfReplyAccumulator()
        _ = unknownAssistantBlock.ingest(lineData: Data(#"{"type":"assistant","message":{"model":"sonnet","content":[{"type":"mystery","data":"x"}]}}"#.utf8))
        _ = unknownAssistantBlock.ingest(lineData: Data(#"{"type":"result","subtype":"success","is_error":false,"result":"shelf copy k7f2x","terminal_reason":"completed"}"#.utf8))
        XCTAssertEqual(unknownAssistantBlock.finalize(exitReason: .exit, exitStatus: 0, hadIOError: false), .failure(.failed))

        var unknownDelta = ClaudeShelfReplyAccumulator()
        _ = unknownDelta.ingest(lineData: Data(#"{"type":"stream_event","event":{"type":"message_start","message":{"content":[]}}}"#.utf8))
        _ = unknownDelta.ingest(lineData: Data(#"{"type":"stream_event","event":{"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}}"#.utf8))
        _ = unknownDelta.ingest(lineData: Data(#"{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"mystery_delta"}}}"#.utf8))
        _ = unknownDelta.ingest(lineData: Data(#"{"type":"result","subtype":"success","is_error":false,"result":"shelf copy k7f2x","terminal_reason":"completed"}"#.utf8))
        XCTAssertEqual(unknownDelta.finalize(exitReason: .exit, exitStatus: 0, hadIOError: false), .failure(.failed))

        var secondStart = ClaudeShelfReplyAccumulator()
        _ = secondStart.ingest(lineData: Data(#"{"type":"stream_event","event":{"type":"message_start","message":{"content":[]}}}"#.utf8))
        _ = secondStart.ingest(lineData: Data(#"{"type":"stream_event","event":{"type":"message_start","message":{"content":[]}}}"#.utf8))
        _ = secondStart.ingest(lineData: Data(#"{"type":"result","subtype":"success","is_error":false,"result":"shelf copy k7f2x","terminal_reason":"completed"}"#.utf8))
        XCTAssertEqual(secondStart.finalize(exitReason: .exit, exitStatus: 0, hadIOError: false), .failure(.cutOff))

        for badIsError in ["0", "1", "\"false\""] {
            var badResult = ClaudeShelfReplyAccumulator()
            _ = badResult.ingest(lineData: Data(#"{"type":"result","subtype":"success","is_error":\#(badIsError),"result":"shelf copy k7f2x","terminal_reason":"completed"}"#.utf8))
            XCTAssertEqual(badResult.finalize(exitReason: .exit, exitStatus: 0, hadIOError: false), .failure(.failed), badIsError)
        }

        var badSubtype = ClaudeShelfReplyAccumulator()
        _ = badSubtype.ingest(lineData: Data(#"{"type":"result","subtype":123,"is_error":false,"result":"shelf copy k7f2x","terminal_reason":"completed"}"#.utf8))
        XCTAssertEqual(badSubtype.finalize(exitReason: .exit, exitStatus: 0, hadIOError: false), .failure(.failed))

        var badModel = ClaudeShelfReplyAccumulator()
        _ = badModel.ingest(lineData: Data(#"{"type":"assistant","message":{"model":42,"content":[{"type":"text","text":"shelf copy k7f2x"}]}}"#.utf8))
        _ = badModel.ingest(lineData: Data(#"{"type":"result","subtype":"success","is_error":false,"result":"shelf copy k7f2x","terminal_reason":"completed"}"#.utf8))
        XCTAssertEqual(badModel.finalize(exitReason: .exit, exitStatus: 0, hadIOError: false), .failure(.failed))

        var refusal = ClaudeShelfReplyAccumulator()
        _ = refusal.ingest(lineData: Data(#"{"type":"result","subtype":"success","is_error":false,"result":"no","stop_reason":"refusal"}"#.utf8))
        XCTAssertEqual(refusal.finalize(exitReason: .exit, exitStatus: 0, hadIOError: false), .failure(.refused))

        var badUTF8 = ClaudeShelfReplyAccumulator()
        _ = badUTF8.ingest(lineData: Data([0xFF, 0xFE]))
        XCTAssertEqual(badUTF8.finalize(exitReason: .exit, exitStatus: 0, hadIOError: false), .failure(.failed))
    }

    func testLineSplitterPreservesRawBytesAndTrailingLine() {
        var splitter = ClaudeShelfLineSplitter(maxBytes: 16)
        let first = Array("{\"a\":1}\n{\"b\"".utf8).withUnsafeBytes { splitter.append($0) }
        XCTAssertEqual(first, .lines([Data("{\"a\":1}".utf8)]))
        let second = Array(":2}\r\n\n".utf8).withUnsafeBytes { splitter.append($0) }
        XCTAssertEqual(second, .lines([Data("{\"b\":2}".utf8)]))
        let invalid = [UInt8(0xFF), UInt8(0xFE)].withUnsafeBytes { splitter.append($0) }
        XCTAssertEqual(invalid, .lines([]))
        XCTAssertEqual(splitter.finish(), Data([0xFF, 0xFE]))
        XCTAssertNil(splitter.finish())

        var bounded = ClaudeShelfLineSplitter(maxBytes: 8)
        let overflow = Array("123456789".utf8).withUnsafeBytes { bounded.append($0) }
        XCTAssertEqual(overflow, .overflow)
        XCTAssertNil(bounded.finish())
    }
}

/// What a test did and saw while the write queue was paused.
@MainActor
private final class WriteWindow {
    var pid: Int32?
    var activeAfterChange: [Int32] = []
    var isReleased = false
    var shutdownTime: Duration?
    var task: Task<String, Error>?
}

/// Holds the result of a task for a test that waits for it with a limit.
private final class TaskResultBox<Value>: @unchecked Sendable {
    let lock = NSLock()
    var result: Result<Value, Error>?
}
