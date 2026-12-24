import GlideTestSupport
import XCTest
@testable import GlideCore
@testable import Glide

/// The account of a Codex model activated earlier, read by itself after launch (`CodexStartupCheck`). Real settings,
/// start rule, account tracker, quick check and offscreen bar; Codex is a script that answers in this process, and the
/// time between two attempts passes when the test says so. No process, account, network or keyboard.
@MainActor
final class CodexStartupCheckTests: XCTestCase {
    private static let astra = "codex/gpt-6.3-astra"

    private var defaults: InMemoryDefaults!
    private var settings: AppSettings!
    private var keys: APIKeyStore!
    private var tracker: CodexAccountTracker!
    private var codex: ScriptedCodex!
    private var clock: Clock!
    private var gate: ModelStartGate!
    private var panel: CommandPanelController!
    private var delegate: Recorder!
    private var check: CodexStartupCheck!
    private var problems: [String] = []
    private var panelBusy = false

    override func setUp() async throws {
        defaults = InMemoryDefaults()
        XCTAssertTrue(AppSettings(defaults: defaults, preferredLanguages: ["pl-PL"]).activateAI(model: Self.astra))
        codex = ScriptedCodex()
        clock = Clock()
        problems = []
        panelBusy = false
        restart()
    }

    override func tearDown() async throws {
        check.stop()
        settings.cancelModelSelection()
        clock.endAll()
        panel.hide()
        panel = nil
        XCTAssertEqual(codex.open, 0, "no process is left behind")
        XCTAssertLessThanOrEqual(codex.mostAtOnce, 1, "one process at a time")
        L10n.setSelection(.system)
    }

    /// The app as it starts: saved settings, nothing known of any account.
    private func restart() {
        settings = AppSettings(defaults: defaults, preferredLanguages: ["pl-PL"])
        settings.cliInstallCheck = { _ in false }
        keys = APIKeyStore(storage: InMemoryAPIKeyStorage(), allowsEnvironment: false, environment: { [:] })
        let tracker = CodexAccountTracker()
        self.tracker = tracker
        let codex = self.codex!
        settings.modelReadinessServices = ModelReadinessServices(
            claudeStatus: { _ in ClaudeStatus(cliPath: "/fake/claude", loggedIn: true) },
            codexAccount: { try await CodexAccountCheck.forQuickSelection(launcher: codex, tracker: tracker) },
            codexAccountMark: {
                CodexAccountMark(revision: tracker.snapshot.accountRevision, signedIn: tracker.snapshot.status == .chatGPT)
            },
            listOpenCodeModels: { [] }, openCodeSignIn: { .unknown }, listModels: { _, _ in [] })
        gate = ModelStartGate()
        gate.codexAccount = { tracker.snapshot }
        panel = CommandPanelController(settings: settings, offscreen: true, keys: keys, codexAccounts: tracker)
        delegate = Recorder()
        panel.delegate = delegate
        let clock = self.clock!
        check = CodexStartupCheck(settings: settings, keys: keys, gate: gate,
                                  accountPanelIsBusy: { [unowned self] in panelBusy },
                                  sleep: { try await clock.sleep($0) },
                                  onProblem: { [unowned self] in problems.append($0) })
    }

    private var refusal: ModelStartGate.Refusal? {
        gate.refusal(settings.agentSettings(keys: keys), settings: settings, keys: keys)
    }

    private func wait(_ what: String, file: StaticString = #filePath, line: UInt = #line, _ condition: () -> Bool) async {
        try? await eventually(condition)
        XCTAssertTrue(condition(), what, file: file, line: line)
    }

    /// Long enough for something that shouldn't happen to happen.
    private func settle() async {
        for _ in 0..<10 { try? await Task.sleep(for: .milliseconds(3)) }
    }

    // MARK: K1

    /// What the app does at every launch, also with the Mac, when it opens nothing.
    func testALaunchReadsTheAccountByItselfAndQuietly() async {
        codex.script = [.signedIn]
        XCTAssertEqual(refusal?.repair, .codexAccount, "nothing is known right after a launch")
        let saved = defaults.dictionaryRepresentation() as NSDictionary
        XCTAssertTrue(check.checkIfNeeded())
        await wait("the account is read") { self.refusal == nil }
        XCTAssertEqual(tracker.snapshot.status, .chatGPT)
        XCTAssertFalse(panel.isVisible, "nothing opens")
        XCTAssertFalse(panel.hasKeyboard)
        XCTAssertTrue(problems.isEmpty)
        XCTAssertNil(panel.model.setupHint)
        XCTAssertEqual(codex.methods, ["initialize", "initialized", "config/read", "account/read"], "no model, no turn")
        XCTAssertEqual(codex.renewals, [false], "the token stays as it is")
        XCTAssertEqual(settings.model, Self.astra)
        XCTAssertEqual(defaults.dictionaryRepresentation() as NSDictionary, saved, "nothing of the account is saved")

        // The bar opens, a command comes: nothing is left to check, until the next launch.
        XCTAssertFalse(check.checkIfNeeded())
        XCTAssertTrue(clock.asked.isEmpty)
        codex.script = [.signedIn]
        restart()
        XCTAssertEqual(refusal?.repair, .codexAccount)
        XCTAssertTrue(check.checkIfNeeded())
        await wait("read again after a restart") { self.refusal == nil }
        XCTAssertEqual(codex.launches, 2)
    }

    func testOnlyAnActivatedCodexIsChecked() async {
        XCTAssertTrue(settings.skipAI())
        XCTAssertFalse(check.checkIfNeeded(), "AI skipped")
        settings.resetAIActivation()
        XCTAssertFalse(check.checkIfNeeded(), "AI not chosen yet")
        XCTAssertTrue(settings.activateAI(model: "sonnet"))
        XCTAssertFalse(check.checkIfNeeded(), "another service")
        await settle()
        XCTAssertEqual(codex.launches, 0)
        XCTAssertTrue(clock.asked.isEmpty)
    }

    // MARK: K2

    func testNoNetworkAtFirstThenTheAccountIsReadWithoutAnyHelp() async {
        codex.script = [.timesOut, .doesNotStart, .exits, .signedIn]
        check.checkIfNeeded()
        for attempt in 1...3 {
            await wait("attempt \(attempt) failed") { self.clock.waiting == 1 }
            XCTAssertEqual(codex.launches, attempt)
            XCTAssertEqual(problems.count, attempt, "the bar says why, nothing opens")
            XCTAssertNil(tracker.snapshot.status, "nothing was learned of the account")
            clock.advance()
        }
        await wait("the account is read") { self.refusal == nil }
        XCTAssertEqual(clock.asked, Array(CodexStartupCheck.retryDelays.prefix(3)))
        XCTAssertFalse(panel.isVisible)
        await settle()
        XCTAssertEqual(clock.waiting, 0)
        XCTAssertEqual(codex.launches, 4)
    }

    func testRetriesEndAndTheNextOpeningOrCommandTriesOnceMore() async {
        let tries = CodexStartupCheck.retryDelays.count + 1
        codex.script = Array(repeating: .timesOut, count: tries + 1) + [.signedIn]
        check.checkIfNeeded()
        for _ in CodexStartupCheck.retryDelays {
            await wait("a retry waits") { self.clock.waiting == 1 }
            clock.advance()
        }
        await wait("the last retry failed") { self.problems.count == tries }
        await settle()
        XCTAssertEqual(clock.waiting, 0, "not in circles")
        XCTAssertEqual(codex.launches, tries)

        XCTAssertTrue(check.checkIfNeeded(), "the bar opens")
        await wait("still no network") { self.problems.count == tries + 1 }
        await settle()
        XCTAssertEqual(codex.launches, tries + 1, "one try for one opening")
        XCTAssertTrue(check.checkIfNeeded(), "a command")
        await wait("the account is read") { self.refusal == nil }
    }

    /// The bar opens between two attempts: checked at once, and the waiting attempt doesn't come on top.
    func testOpeningTheBarDoesNotWaitForTheNextRetry() async {
        codex.script = [.timesOut, .signedIn]
        check.checkIfNeeded()
        await wait("a retry waits") { self.clock.waiting == 1 }
        XCTAssertTrue(check.checkIfNeeded())
        await wait("the account is read") { self.refusal == nil }
        XCTAssertEqual(clock.waiting, 0)
        await settle()
        XCTAssertEqual(codex.launches, 2)
    }

    func testAnAnswerAboutTheAccountIsNotAskedAgain() async {
        let answers: [(ScriptedCodex.Step, CodexAccountStatus)] = [
            (.signedOut, .signedOut), (.apiKey, .apiKey), (.missing, .notInstalled),
        ]
        for (step, status) in answers {
            codex.script = [step]
            problems = []
            restart()
            let before = codex.launches
            check.checkIfNeeded()
            await wait("\(status)") { self.problems.count == 1 }
            XCTAssertEqual(tracker.snapshot.status, status)
            XCTAssertEqual(problems, [CodexAccountDisplay.status(status).title], "what the bar said before")
            XCTAssertEqual(refusal?.repair, .codexAccount)
            XCTAssertFalse(check.checkIfNeeded(), "\(status): only the user's own step")
            await settle()
            XCTAssertEqual(codex.launches, before + 1)
            XCTAssertEqual(clock.waiting, 0)
        }
        XCTAssertTrue(clock.asked.isEmpty)
    }

    /// Esc closes the bar right after launch: nothing more by itself, but the next command must not need a repair by hand.
    func testCancelInTheBarEndsOnlyTheAttemptsMadeByThemselves() async {
        codex.script = [.silent, .signedIn]
        check.checkIfNeeded()
        await wait("under way") { self.codex.open == 1 && self.panel.isCheckingModel }
        panel.model.onCancelModelSelection()
        XCTAssertEqual(codex.open, 0, "its process ends at once")
        await settle()
        XCTAssertEqual(codex.launches, 1, "nothing by itself")
        XCTAssertTrue(clock.asked.isEmpty)
        XCTAssertTrue(problems.isEmpty)
        XCTAssertEqual(refusal?.repair, .codexAccount)
        XCTAssertEqual(settings.model, Self.astra)

        XCTAssertTrue(check.checkIfNeeded(), "the next opening or command")
        await wait("the account is read") { self.refusal == nil }
        XCTAssertEqual(codex.launches, 2)
    }

    // MARK: K3

    /// Words spoken right after the launch, as `AppDelegate.handleAISetupRequired` keeps them.
    func testWordsSpokenDuringTheCheckWaitInTheFieldAndDoNotLeaveByThemselves() async {
        codex.script = [.silent]
        check.checkIfNeeded()
        await wait("under way") { self.codex.waitsForAccount }
        XCTAssertEqual(refusal?.repair, .waitForCheck)
        XCTAssertTrue(panel.holdDraftWhileCheckingModel("otwórz Notatki"))
        XCTAssertEqual(panel.model.input, "otwórz Notatki")
        codex.answerAll()
        await wait("the account is read") { self.refusal == nil }
        await settle()
        XCTAssertEqual(panel.model.input, "otwórz Notatki")
        XCTAssertTrue(delegate.submitted.isEmpty)
        panel.model.onReturn()
        XCTAssertEqual(delegate.submitted, ["otwórz Notatki"], "now it goes out")
    }

    /// A command between two attempts starts the check itself and waits too.
    func testWordsSpokenWhileARetryWaitsAreKeptAndCheckedAtOnce() async {
        codex.script = [.timesOut, .silent]
        check.checkIfNeeded()
        await wait("a retry waits") { self.clock.waiting == 1 }
        XCTAssertEqual(refusal?.repair, .codexAccount)
        XCTAssertTrue(check.checkIfNeeded())
        XCTAssertTrue(panel.holdDraftWhileCheckingModel("otwórz Notatki"))
        await wait("under way") { self.codex.waitsForAccount }
        codex.answerAll()
        await wait("the account is read") { self.refusal == nil }
        XCTAssertEqual(panel.model.input, "otwórz Notatki")
        XCTAssertTrue(delegate.submitted.isEmpty)
    }

    // MARK: K4

    /// The account read elsewhere during the check wins: the late answer changes nothing and isn't shown as a problem.
    func testAnAccountReadElsewhereMeanwhileStandsAndIsNoProblem() async throws {
        codex.script = [.silent]
        check.checkIfNeeded()
        await wait("under way") { self.codex.waitsForAccount }
        let other: [String: Any] = ["account": ["type": "chatgpt", "email": "b@example.com", "planType": "plus"]]
        tracker.confirmed(CodexAccountIdentity(accountRead: other), refreshed: false)
        let known = tracker.snapshot
        codex.answerAll() // Another account than the one read meanwhile.
        await wait("ended") { self.settings.checkingModelID == nil }
        XCTAssertEqual(tracker.snapshot, known)
        XCTAssertTrue(problems.isEmpty)
        XCTAssertTrue(clock.asked.isEmpty)
        XCTAssertNil(refusal)
    }

    // MARK: K5

    func testAnotherModelPickedDuringTheCheckWins() async {
        codex.script = [.silent]
        check.checkIfNeeded()
        await wait("under way") { self.codex.open == 1 }
        var answers: [String?] = []
        settings.requestModelSelection("sonnet", keys: keys) { answers.append($0) }
        XCTAssertEqual(codex.open, 0)
        await wait("activated") { answers.count == 1 }
        XCTAssertEqual(answers, [nil])
        XCTAssertEqual(settings.model, "sonnet")
        while clock.waiting > 0 { clock.advance(); await settle() }
        XCTAssertFalse(check.checkIfNeeded())
        XCTAssertEqual(codex.launches, 1)
        XCTAssertTrue(problems.isEmpty)
    }

    /// The model changed between two attempts: the waiting one ends without a process.
    func testAModelChangedBetweenAttemptsEndsTheRetries() async {
        codex.script = [.timesOut]
        check.checkIfNeeded()
        await wait("a retry waits") { self.clock.waiting == 1 }
        XCTAssertTrue(settings.activateAI(model: "sonnet"))
        clock.advance()
        await settle()
        XCTAssertEqual(codex.launches, 1)
        XCTAssertEqual(clock.waiting, 0)
    }

    /// "Check" or a sign-in in Settings: the background check ends before it, none starts beside it, and it goes on
    /// only if the account is still unread afterwards.
    func testAnAccountPanelInSettingsGoesFirst() async {
        codex.script = [.silent, .signedIn]
        check.checkIfNeeded()
        await wait("under way") { self.codex.open == 1 }
        let answer = PanelAnswer()
        let codex = self.codex!
        let model = CodexAccountStatusModel(check: { _ in
            XCTAssertEqual(codex.open, 0, "ended before the panel's own process")
            return await answer.wait()
        }, knownStatus: { nil }, checksAutomatically: false)
        let runs = CodexAccountStatusModel.runsUnderWay
        model.perform(.check)
        panelBusy = true
        XCTAssertEqual(codex.open, 0)
        XCTAssertNil(settings.checkingModelID)
        XCTAssertEqual(CodexAccountStatusModel.runsUnderWay, runs + 1)
        await wait("a retry waits") { self.clock.waiting == 1 }
        XCTAssertFalse(check.checkIfNeeded(), "the bar opens meanwhile")
        clock.advance()
        await wait("the next delay") { self.clock.asked.count == 2 && self.clock.waiting == 1 }
        XCTAssertEqual(codex.launches, 1)

        await wait("asked") { answer.isWaiting }
        answer.give(.unavailable)
        await wait("the panel is done") { CodexAccountStatusModel.runsUnderWay == runs }
        panelBusy = false
        clock.advance()
        await wait("the account is read") { self.refusal == nil }
        XCTAssertEqual(codex.launches, 2)
        XCTAssertTrue(problems.isEmpty)
    }

    func testASignInCountsAsAPanelRunUntilItEnded() async {
        let runs = CodexAccountStatusModel.runsUnderWay
        codex.script = [.silent]
        check.checkIfNeeded()
        await wait("under way") { self.codex.open == 1 }
        let answer = PanelAnswer()
        let model = CodexAccountStatusModel(check: { _ in .signedOut },
                                            signIn: { _, _, _ in .account(await answer.wait()) },
                                            knownStatus: { nil }, checksAutomatically: false)
        model.signIn(replacing: nil)
        XCTAssertEqual(codex.open, 0)
        await wait("in the browser") { answer.isWaiting }
        model.perform(.cancel)
        XCTAssertEqual(CodexAccountStatusModel.runsUnderWay, runs + 1, "its process still closes")
        answer.give(.signedOut)
        await wait("ended") { CodexAccountStatusModel.runsUnderWay == runs }
    }

    /// A panel's run never ends a model the user picked meanwhile.
    func testAnAccountPanelLeavesTheUsersOwnPickAlone() async {
        codex.script = [.silent, .silent]
        check.checkIfNeeded()
        await wait("under way") { self.codex.open == 1 }
        settings.requestModelSelection("codex/gpt-6.2-sol", keys: keys) { _ in }
        NotificationCenter.default.post(name: CodexAccountStatusModel.willRun, object: nil)
        XCTAssertEqual(settings.checkingModelID, "codex/gpt-6.2-sol")
    }

    func testNothingStartsDuringWork() async {
        settings.isActivationBusy = { true }
        XCTAssertFalse(check.checkIfNeeded())
        settings.isActivationBusy = { false }
        panelBusy = true
        XCTAssertFalse(check.checkIfNeeded())
        await settle()
        XCTAssertEqual(codex.launches, 0)
    }

    func testQuittingDuringTheCheckEndsItsProcessAndEveryRetry() async {
        codex.script = [.silent]
        check.checkIfNeeded()
        await wait("under way") { self.codex.open == 1 }
        check.stop()
        XCTAssertEqual(codex.open, 0, "at once: the app is gone right after")
        await settle()
        XCTAssertFalse(check.checkIfNeeded())
        XCTAssertTrue(clock.asked.isEmpty)
        XCTAssertTrue(problems.isEmpty)

        codex.script = [.timesOut]
        restart()
        check.checkIfNeeded()
        await wait("a retry waits") { self.clock.waiting == 1 }
        check.stop()
        await wait("the wait ended") { self.clock.waiting == 0 }
        await settle()
        XCTAssertEqual(codex.launches, 2)
    }
}

/// Time between two attempts: passes only when the test says so.
@MainActor
private final class Clock {
    private(set) var asked: [Duration] = []
    private var pending: [UUID: CheckedContinuation<Void, Error>] = [:]
    var waiting: Int { pending.count }

    func sleep(_ duration: Duration) async throws {
        asked.append(duration)
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { pending[id] = $0 }
        } onCancel: {
            Task { @MainActor in self.pending.removeValue(forKey: id)?.resume(throwing: CancellationError()) }
        }
    }

    func advance() {
        let due = pending
        pending = [:]
        for continuation in due.values { continuation.resume() }
    }

    func endAll() {
        let due = pending
        pending = [:]
        for continuation in due.values { continuation.resume(throwing: CancellationError()) }
    }
}

/// The answer of an account panel's own check or sign-in.
@MainActor
private final class PanelAnswer {
    private var continuation: CheckedContinuation<CodexAccountStatus, Never>?
    var isWaiting: Bool { continuation != nil }
    func wait() async -> CodexAccountStatus { await withCheckedContinuation { continuation = $0 } }
    func give(_ status: CodexAccountStatus) {
        continuation?.resume(returning: status)
        continuation = nil
    }
}

/// `codex app-server` played in this process: each launch takes the next step of the script.
private final class ScriptedCodex: CodexLauncher, @unchecked Sendable {
    enum Step {
        case signedIn, signedOut, apiKey
        /// No binary; one that can't be started; one that stops before it answers; one that never answers in time.
        case missing, doesNotStart, exits, timesOut
        /// Answers `account/read` only after `answerAll`.
        case silent
    }

    private let lock = NSLock()
    private var _script: [Step] = []
    private var _launches = 0, _open = 0, _mostAtOnce = 0
    private var _methods: [String] = [], _renewals: [Bool] = []
    private var held: [@Sendable () -> Void] = []

    var script: [Step] {
        get { lock.withLock { _script } }
        set { lock.withLock { _script = newValue } }
    }
    var launches: Int { lock.withLock { _launches } }
    var open: Int { lock.withLock { _open } }
    var mostAtOnce: Int { lock.withLock { _mostAtOnce } }
    var methods: [String] { lock.withLock { _methods } }
    var renewals: [Bool] { lock.withLock { _renewals } }
    var waitsForAccount: Bool { lock.withLock { !held.isEmpty } }

    func launch() throws -> CodexChannel {
        let step = lock.withLock { () -> Step? in
            _launches += 1
            return _script.isEmpty ? nil : _script.removeFirst()
        }
        switch step {
        case nil:
            XCTFail("a check nobody expected")
            throw CodexFailure.launchFailed("unexpected")
        case .missing?: throw CodexFailure.notInstalled
        case .doesNotStart?: throw CodexFailure.launchFailed("test")
        case let step?:
            lock.withLock {
                _open += 1
                _mostAtOnce = max(_mostAtOnce, _open)
            }
            return Channel(self, step)
        }
    }

    func answerAll() {
        let answers = lock.withLock { () -> [@Sendable () -> Void] in
            defer { held = [] }
            return held
        }
        for answer in answers { answer() }
    }

    private final class Channel: CodexChannel, @unchecked Sendable {
        private let owner: ScriptedCodex
        private let step: Step
        private let queue = CodexLineQueue()
        private let lock = NSLock()
        private var closed = false

        init(_ owner: ScriptedCodex, _ step: Step) {
            self.owner = owner
            self.step = step
        }

        func send(_ line: Data) throws {
            guard let object = try JSONSerialization.jsonObject(with: line) as? [String: Any],
                  let method = object["method"] as? String else { return XCTFail("not a request") }
            owner.lock.withLock { owner._methods.append(method) }
            guard let id = object["id"] as? Int else { return }
            switch method {
            case "config/read": reply(id, ["config": [String: Any]()])
            case "account/read":
                let renews = (object["params"] as? [String: Any])?["refreshToken"] as? Bool ?? true
                owner.lock.withLock { owner._renewals.append(renews) }
                let chatGPT: [String: Any] = ["account": ["type": "chatgpt", "email": "a@example.com", "planType": "plus"]]
                switch step {
                case .signedOut: reply(id, ["account": NSNull(), "requiresOpenaiAuth": true])
                case .apiKey: reply(id, ["account": ["type": "apiKey"]])
                case .exits: queue.finish()
                case .timesOut: queue.finish(error: CodexFailure.timedOut(seconds: 20))
                case .silent: owner.lock.withLock { owner.held.append { [weak self] in self?.reply(id, chatGPT) } }
                default: reply(id, chatGPT)
                }
            default: reply(id, [:])
            }
        }

        private func reply(_ id: Int, _ result: [String: Any]) {
            queue.push(try! JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": id, "result": result] as [String: Any]))
        }

        func nextLine(timeout: Duration) async throws -> Data? { try await queue.next(timeout: timeout) }

        func close() {
            let first = lock.withLock { () -> Bool in
                defer { closed = true }
                return !closed
            }
            guard first else { return }
            owner.lock.withLock { owner._open -= 1 }
            queue.finish(error: CancellationError())
        }
    }
}

@MainActor
private final class Recorder: PanelDelegate {
    var submitted: [String] = []
    func panelSubmitted(_ text: String) { submitted.append(text) }
    func panelRequestedStop() {}
    func panelToggledVoice() {}
    func panelCancelledVoice() {}
    func panelRequestedNewConversation() {}
    func panelRequestedSettings() {}
    func panelSelectedModel(_ modelID: String) {}
}
