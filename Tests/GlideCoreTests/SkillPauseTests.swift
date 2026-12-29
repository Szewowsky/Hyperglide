import XCTest
@testable import GlideCore

/// A run that the user interrupts and, if they say so, goes on with. Made-up form, scripted model, nothing real.
@MainActor
final class SkillPauseTests: XCTestCase {
    private var stage = SkillStage()
    private var recipient = SkillRecipient(provider: "Dostawca", model: "Model A")
    private var sessions: [ScriptedSession] = []
    private var replies: [[String]] = []

    private func reset() {
        stage = SkillStage()
        recipient = SkillRecipient(provider: "Dostawca", model: "Model A")
        sessions = []
    }

    /// `replies`: of each conversation, in order. Without one left the model stays silent.
    private func run(_ replies: [[String]]) throws -> SkillRun {
        self.replies = replies
        let skill = SkillRevisionRecord(skillName: "film-test", revision: 1, manifest: try .compute(files: [("SKILL.md", Data("x".utf8))]),
                                        assignments: SkillLocalAssignments(requiredData: ["tytuł"]), approvedAt: Date(timeIntervalSince1970: 0))
        let plan = SkillReviewPlan(skill: skill, request: SkillReviewRequest(goal: "Mój cel"), recipient: recipient, reading: stage.reading(), bound: nil,
                                   data: [.title: "SEKRET-NOWY-TYTUL"], tagsChoice: nil, catalogue: stage.catalogue, fillsFields: false)
        return SkillRun(plan: plan, document: try .parse(markdown: "---\nname: \"film-test\"\ndescription: \"Opis.\"\n---\nPokaż opcje."),
                        catalogue: stage.catalogue, window: stage.window, recipient: { [unowned self] in recipient },
                        makeSession: { [unowned self] _, _ in
            let session = ScriptedSession(self.replies.isEmpty ? [] : self.replies.removeFirst())
            sessions.append(session)
            return session
        }, sleep: { _ in })
    }

    private func until(_ condition: @escaping () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(condition(), file: file, line: line)
    }

    /// Runs until the model has been asked twice, with one confirmed move behind it, and pauses there.
    private func paused(then next: [String] = ["done"]) async throws -> SkillRun {
        let run = try run([["click #1"], next])
        let task = Task { await run.start() }
        try await until { self.sessions.first?.sent.count == 2 }
        run.pause()
        await task.value
        return run
    }

    func testAPauseWorksAtOnceAndNothingButTheUserEndsIt() async throws {
        let run = try await paused()
        XCTAssertEqual(run.state, .paused)
        XCTAssertTrue(run.isRunning, "not over yet")
        XCTAssertEqual(sessions[0].interrupts, 1)
        XCTAssertFalse(sessions[0].isRunning)
        XCTAssertNil(sessions[0].eventHandler)
        XCTAssertEqual(stage.releases, 1, "the window is the user's again")
        let reads = stage.reads
        // The model answers late, somebody starts it again, time passes.
        sessions[0].reply("click #2")
        await run.start()
        run.pause()
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(run.state, .paused)
        XCTAssertEqual(stage.reads, reads)
        XCTAssertEqual(stage.presses, ["Więcej opcji"])
        XCTAssertEqual(sessions.count, 1)
        XCTAssertEqual(stage.releases, 1)
    }

    func testGoingOnStartsANewConversationAfterAFreshLook() async throws {
        let run = try await paused(then: ["click #2", "done"])
        let reads = stage.reads
        await run.resume(isInFront: true)
        XCTAssertEqual(run.ending, .lastStep)
        XCTAssertGreaterThan(stage.reads, reads)
        XCTAssertEqual(stage.presses, ["Więcej opcji", "Szczegóły"])
        XCTAssertEqual(sessions.count, 2)
        XCTAssertEqual(sessions[0].sent.count, 2, "the old conversation got nothing more")
        XCTAssertEqual(stage.releases, 2)
        let first = sessions[1].sent[0]
        XCTAssertTrue(first.contains("Pokaż opcje.") && first.contains("Mój cel"))
        XCTAssertTrue(first.contains("already pressed, go on from there: #1\n</form>"), first)
        XCTAssertFalse(sessions[0].sent.joined().contains("already pressed"))
        for secret in ["SEKRET", "FILM_A", "Kanał A", "form.example"] { XCTAssertFalse(sessions[1].sent.joined().contains(secret), secret) }
    }

    func testWaitingCommandsAreDroppedAndAPressUnderWayIsLookedForNotRepeated() async throws {
        let run = try run([["click #1\nclick #2\nclick #1"], ["done"]])
        stage.holdsPress = true
        let task = Task { await run.start() }
        let stage = stage
        try await until { stage.isHeld }
        run.pause()
        XCTAssertTrue(run.queue.isEmpty)
        XCTAssertFalse(run.canResume, "the press is still under way")
        await run.resume(isInFront: true)
        XCTAssertEqual(run.state, .paused)
        XCTAssertEqual(sessions.count, 1)

        stage.holdsPress = false
        stage.letGo()
        await task.value
        XCTAssertEqual(stage.presses.count, 1)
        XCTAssertEqual(run.moves.map(\.isConfirmed), [false], "nobody has looked yet")
        XCTAssertTrue(run.canResume)
        await run.resume(isInFront: true)
        XCTAssertEqual(run.ending, .lastStep)
        XCTAssertEqual(run.moves.map(\.isConfirmed), [true])
        XCTAssertEqual(stage.presses.count, 1)
    }

    func testAnUnknownResultIsNeverRepeated() async throws {
        let results: [(String, SkillRun.Ending, (SkillStage) -> Bool)] = [
            ("nothing happened", .notConfirmed, { _ in true }), ("refused", .notConfirmed, { _ in false }),
            ("it saved", .windowChanged, { $0.view = "more"; $0.saveStatus = "Zapisano"; return true }),
            ("another view", .windowChanged, { $0.view = "history"; return true }),
        ]
        for (name, ending, press) in results {
            reset()
            let run = try run([["click #1"], ["click #1"]])
            stage.holdsPress = true
            stage.onPress = { [stage] _ in press(stage) }
            let task = Task { await run.start() }
            let stage = stage
            try await until { stage.isHeld }
            run.pause()
            stage.letGo()
            await task.value
            await run.resume(isInFront: true)
            XCTAssertEqual(run.ending, ending, name)
            XCTAssertEqual(stage.presses.count, 1, name)
            XCTAssertEqual(run.moves.map(\.isConfirmed), [false], name)
            XCTAssertEqual(sessions.count, 1, "\(name): no model hears of it")
            XCTAssertEqual(stage.releases, 2, name)
        }
    }

    func testAnyChangeDuringThePauseEndsTheRunBeforeAModelOrAPress() async throws {
        let changes: [(String, SkillRun.Ending, (SkillStage) -> Void)] = [
            ("the focus, the tab or the permission", .windowLost, { $0.allowed = false }),
            ("another window", .windowLost, { $0.identity = "window-2" }),
            ("another host", .windowChanged, { $0.source = SkillPageSource(scheme: "https", host: "evil.example") }),
            ("another film", .windowChanged, { $0.film = "FILM_B" }),
            ("another channel", .windowChanged, { $0.channel = "Kanał B" }),
            ("the user moved on", .windowChanged, { $0.view = "history" }),
            ("the user went back and typed", .windowChanged, { $0.view = "details"; $0.title = "Inny" }),
            ("a sign of saving", .windowChanged, { $0.saveStatus = "Zapisano" }),
            ("not read to the end", .windowChanged, { $0.isComplete = false }),
            ("another AI", .recipientChanged, { [unowned self] _ in recipient = SkillRecipient(provider: "Inny", model: "B") }),
            ("another account of the same AI", .recipientChanged, { [unowned self] _ in
                recipient = SkillRecipient(provider: "Dostawca", model: "Model A", account: "konto-2")
            }),
        ]
        for (name, ending, change) in changes {
            reset()
            let run = try await paused(then: ["click #2"])
            change(stage)
            await run.resume(isInFront: true)
            XCTAssertEqual(run.ending, ending, name)
            XCTAssertEqual(stage.presses.count, 1, name)
            XCTAssertTrue(sessions.dropFirst().allSatisfy { $0.sent.isEmpty && !$0.isRunning }, name)
            XCTAssertEqual(stage.releases, 2, name)
            XCTAssertEqual(stage.saves, 0, name)
        }
        reset()
        let run = try await paused()
        let reads = stage.reads
        await run.resume(isInFront: false)
        XCTAssertEqual(run.ending, .windowLost)
        XCTAssertEqual(stage.reads, reads)
        XCTAssertEqual(sessions.count, 1)
    }

    /// A value the run saw in an earlier view is compared when that view comes back.
    func testAValueTypedDuringThePauseIsFoundWhenItsViewComesBack() async throws {
        let run = try await paused(then: ["click #2", "done"])
        stage.title = "Wpisane przez użytkownika"
        await run.resume(isInFront: true)
        XCTAssertEqual(run.ending, .windowChanged)
        XCTAssertEqual(sessions[1].sent.count, 1)
    }

    func testStopEndsAPausedRunForGood() async throws {
        let run = try await paused()
        run.stop()
        XCTAssertEqual(run.ending, .stopped)
        XCTAssertEqual(stage.releases, 1, "it went back with the pause")
        await run.resume(isInFront: true)
        run.pause()
        XCTAssertEqual(run.ending, .stopped)
        XCTAssertEqual(sessions.count, 1)
    }

    func testPausesDoNotStretchTheLimits() async throws {
        let run = try run(Array(repeating: Array(repeating: "look", count: 9), count: 5))
        var rounds = 0
        while run.ending == nil, rounds < 10 {
            rounds += 1
            let task = Task { rounds == 1 ? await run.start() : await run.resume(isInFront: true) }
            try await until { run.ending != nil || self.sessions.count == rounds && self.sessions[rounds - 1].sent.count == 10 }
            run.pause()
            await task.value
        }
        XCTAssertEqual(run.ending, .tooLong)
        XCTAssertEqual(sessions.reduce(0) { $0 + $1.sent.count }, SkillRun.maxReplies)
    }
}
