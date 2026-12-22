import AppKit
import os
import SwiftUI
import XCTest
import GlideCore
@testable import Glide

/// The Codex account row with a fake check: no process, no account, no browser.
@MainActor
final class CodexAccountStatusTests: XCTestCase {
    /// Answers each check when the test says so; records whether it asked to renew the session.
    private final class FakeCheck: @unchecked Sendable {
        private let lock = NSLock()
        private var _refreshes: [Bool] = []
        private var waiting: [CheckedContinuation<CodexAccountStatus, Error>] = []

        var refreshes: [Bool] { lock.withLock { _refreshes } }
        var pending: Int { lock.withLock { waiting.count } }

        func run(_ refreshing: Bool) async throws -> CodexAccountStatus {
            try await withCheckedThrowingContinuation { continuation in
                lock.withLock {
                    _refreshes.append(refreshing)
                    waiting.append(continuation)
                }
            }
        }

        /// Answers the oldest waiting check, or the newest one.
        func answer(_ result: Result<CodexAccountStatus, Error>, last: Bool = false) {
            let next = lock.withLock { waiting.isEmpty ? nil : (last ? waiting.removeLast() : waiting.removeFirst()) }
            guard let next else { return XCTFail("no check is waiting") }
            next.resume(with: result)
        }
    }

    override func tearDown() {
        L10n.setSelection(.system)
        super.tearDown()
    }

    private func makeModel(_ check: FakeCheck, known: @escaping () -> CodexAccountStatus? = { nil },
                           automatic: Bool = true) -> CodexAccountStatusModel {
        CodexAccountStatusModel(check: { try await check.run($0) }, knownStatus: known, checksAutomatically: automatic)
    }

    private func wait(_ what: String, file: StaticString = #filePath, line: UInt = #line, until condition: () -> Bool) async {
        for _ in 0..<400 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("timed out: \(what)", file: file, line: line)
    }

    func testShowingThePanelChecksOnceWithoutRenewingTheSession() async {
        let check = FakeCheck()
        let model = makeModel(check)
        XCTAssertEqual(model.display, .notChecked)
        model.setInHierarchy(true)
        XCTAssertEqual(model.display, .notChecked, "the window isn't open yet")
        model.setWindowOpen(true)
        XCTAssertEqual(model.display, .checking)
        XCTAssertFalse(model.startedByUser)
        await wait("check") { check.pending == 1 }
        check.answer(.success(.chatGPT))
        await wait("result") { model.display == .status(.chatGPT) }
        show(model)
        XCTAssertEqual(model.display, .status(.chatGPT), "still the same visit")
        XCTAssertEqual(check.refreshes, [false])
    }

    func testOnlyCheckAgainRenewsTheSessionAndChecksNeverOverlap() async {
        let check = FakeCheck()
        let model = makeModel(check)
        model.perform(.check)
        await wait("check") { check.pending == 1 }
        model.perform(.checkAgain)
        check.answer(.success(.signedOut))
        await wait("result") { model.display == .status(.signedOut) }
        XCTAssertEqual(check.refreshes, [false], "a second check doesn't start while one runs")
        model.perform(.checkAgain)
        XCTAssertTrue(model.startedByUser)
        await wait("retry") { check.pending == 1 }
        check.answer(.success(.unavailable))
        await wait("result") { model.display == .status(.unavailable) }
        XCTAssertEqual(check.refreshes, [false, true])
    }

    func testCancelGoesBackAndIgnoresTheLateAnswer() async {
        let check = FakeCheck()
        let model = makeModel(check, known: { .apiKey })
        XCTAssertEqual(model.display, .status(.apiKey))
        model.perform(.checkAgain)
        await wait("check") { check.pending == 1 }
        model.perform(.cancel)
        XCTAssertEqual(model.display, .status(.apiKey))
        XCTAssertFalse(model.startedByUser, "a cancellation isn't announced as a result")
        check.answer(.success(.chatGPT))
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(model.display, .status(.apiKey))

        model.perform(.checkAgain)
        await wait("second check") { check.pending == 1 }
        check.answer(.failure(CancellationError()))
        await wait("restored") { model.display == .status(.apiKey) }
    }

    func testWhatOtherRequestsLearnShowsUpButNotOverARunningCheck() async {
        let check = FakeCheck()
        var known: CodexAccountStatus?
        let model = makeModel(check, known: { known })
        known = .signedOut
        NotificationCenter.default.post(name: CodexAccountTracker.didChange, object: nil)
        await wait("status") { model.display == .status(.signedOut) }

        model.perform(.checkAgain)
        await wait("check") { check.pending == 1 }
        known = .apiKey
        NotificationCenter.default.post(name: CodexAccountTracker.didChange, object: nil)
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(model.display, .checking)
        model.perform(.cancel)
        XCTAssertEqual(model.display, .status(.apiKey), "back to what is known now")
        check.answer(.failure(CancellationError()))
    }

    /// Another window or the CLI ended or replaced the account (`CodexAccountTracker.endAccount`, a sign-out):
    /// "Signed in" goes, and a check that read ChatGPT before the change brings back neither it nor the model
    /// list, whether the notice arrives before or after the late answer.
    func testAnEndedAccountClearsTheConfirmationAndAnEarlierCheckDoesNotRestoreIt() async {
        let check = FakeCheck()
        var known: CodexAccountStatus? = .chatGPT
        let model = makeModel(check, known: { known })
        XCTAssertEqual(model.display, .status(.chatGPT))
        known = nil
        NotificationCenter.default.post(name: CodexAccountTracker.didChange, object: nil)
        await wait("ended while idle") { model.display == .notChecked }

        known = .chatGPT
        NotificationCenter.default.post(name: CodexAccountTracker.didChange, object: nil)
        await wait("known again") { model.display == .status(.chatGPT) }
        model.perform(.check)
        await wait("check to cancel") { check.pending == 1 }
        known = nil
        NotificationCenter.default.post(name: CodexAccountTracker.didChange, object: nil)
        model.perform(.cancel)
        await wait("a cancellation goes back to no account") { model.display == .notChecked }
        check.answer(.failure(CancellationError()))

        // The tracker changes before the late answer; its notice is posted only after it, in any order.
        let changes: [(CodexAccountStatus?, CodexAccountDisplay)] = [(.signedOut, .status(.signedOut)), (nil, .notChecked)]
        for (late, shown) in changes {
            known = .chatGPT
            NotificationCenter.default.post(name: CodexAccountTracker.didChange, object: nil)
            await wait("ChatGPT known") { model.display == .status(.chatGPT) }
            model.perform(.checkAgain)
            await wait("check read before the change") { check.pending == 1 }
            known = late
            check.answer(.success(.chatGPT))
            NotificationCenter.default.post(name: CodexAccountTracker.didChange, object: nil)
            await wait("late answer handled") { check.pending == 0 && !model.display.isBusy }
            XCTAssertEqual(model.display, shown, "\(String(describing: late))")
            XCTAssertEqual(model.signInsCompleted, 0, "an answer about the account gone loads nothing")
        }

        model.perform(.check)
        await wait("check after the change") { check.pending == 1 }
        // The check's own read confirms the new account in the tracker before it returns.
        known = .chatGPT
        check.answer(.success(.chatGPT))
        NotificationCenter.default.post(name: CodexAccountTracker.didChange, object: nil)
        await wait("fresh result") { model.display == .status(.chatGPT) }
        XCTAssertEqual(model.signInsCompleted, 1, "the check's own confirmation still counts")
        XCTAssertEqual(check.refreshes, [false, true, true, false])
    }

    func testAPanelDrawnInTestsNeverStartsTheRealCheck() {
        let check = FakeCheck()
        let model = CodexAccountStatusModel(check: { try await check.run($0) }, knownStatus: { nil })
        show(model)
        XCTAssertEqual(model.display, .notChecked)
        XCTAssertEqual(check.refreshes, [])
    }

    // MARK: Leaving and coming back

    private func show(_ model: CodexAccountStatusModel) {
        model.setInHierarchy(true)
        model.setWindowOpen(true)
    }

    func testClosingTheWindowOrLeavingTheProviderCancelsAndComingBackChecksOnce() async {
        let leaveAndReturn: [(CodexAccountStatusModel, Bool) -> Void] = [
            { $0.setWindowOpen($1) }, { $0.setInHierarchy($1) },
        ]
        for move in leaveAndReturn {
            let check = FakeCheck()
            let cancelled = expectation(description: "the running check is cancelled")
            let model = CodexAccountStatusModel(check: { refreshing in
                try await withTaskCancellationHandler { try await check.run(refreshing) } onCancel: { cancelled.fulfill() }
            }, knownStatus: { nil }, checksAutomatically: true)
            show(model)
            await wait("first check") { check.pending == 1 }
            move(model, false)
            XCTAssertEqual(model.display, .notChecked)
            await fulfillment(of: [cancelled], timeout: 20)

            move(model, true)
            move(model, true)
            XCTAssertEqual(model.display, .checking)
            await wait("one new check") { check.pending == 2 }
            check.answer(.success(.signedOut))
            try? await Task.sleep(for: .milliseconds(30))
            XCTAssertEqual(model.display, .checking, "the late answer of the first check is ignored")
            check.answer(.success(.chatGPT))
            await wait("result") { model.display == .status(.chatGPT) }
            XCTAssertEqual(check.refreshes, [false, false])
        }
    }

    func testALateAnswerNeverReplacesANewerResult() async {
        let check = FakeCheck()
        let model = makeModel(check)
        show(model)
        await wait("first check") { check.pending == 1 }
        model.setWindowOpen(false)
        model.setWindowOpen(true)
        await wait("second check") { check.pending == 2 }
        check.answer(.success(.chatGPT), last: true)
        await wait("result") { model.display == .status(.chatGPT) }
        check.answer(.success(.signedOut))
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(model.display, .status(.chatGPT))
    }

    func testAnInterruptedRetryComesBackAsAnOrdinaryCheck() async {
        let check = FakeCheck()
        let model = makeModel(check)
        show(model)
        await wait("check") { check.pending == 1 }
        check.answer(.success(.signedOut))
        await wait("result") { model.display == .status(.signedOut) }
        model.perform(.checkAgain)
        await wait("retry") { check.pending == 1 }
        model.setWindowOpen(false)
        XCTAssertEqual(model.display, .status(.signedOut))
        XCTAssertFalse(model.startedByUser, "nothing to announce")
        model.setWindowOpen(true)
        await wait("ordinary check") { check.pending == 2 }
        XCTAssertEqual(check.refreshes, [false, true, false])
        check.answer(.failure(CancellationError()))
        check.answer(.failure(CancellationError()))
    }

    func testAManualCancelSurvivesClosingTheWindowUntilTheNextManualCheck() async {
        let check = FakeCheck()
        let model = makeModel(check)
        show(model)
        await wait("check") { check.pending == 1 }
        model.perform(.cancel)
        model.setWindowOpen(false)
        model.setWindowOpen(true)
        XCTAssertEqual(model.display, .notChecked)
        XCTAssertEqual(check.refreshes, [false])
        check.answer(.failure(CancellationError()))

        model.perform(.check)
        await wait("manual check") { check.pending == 1 }
        check.answer(.success(.chatGPT))
        await wait("result") { model.display == .status(.chatGPT) }
        model.setWindowOpen(false)
        model.setWindowOpen(true)
        await wait("automatic again") { check.pending == 1 }
        XCTAssertEqual(check.refreshes, [false, false, false])
        check.answer(.failure(CancellationError()))
    }

    // MARK: Loading the model list

    /// `signInsCompleted` is what the view's `models.load()` follows: one more for every check of its own
    /// that confirms ChatGPT, even when ChatGPT was already shown.
    func testEveryOwnCheckThatConfirmsChatGPTLoadsTheModelsOnce() async {
        let check = FakeCheck()
        let model = makeModel(check, known: { .chatGPT })
        XCTAssertEqual(model.signInsCompleted, 0, "a status learned elsewhere isn't this panel's check")
        show(model)
        await wait("check") { check.pending == 1 }
        XCTAssertEqual(model.signInsCompleted, 0, "nothing is confirmed yet")
        check.answer(.success(.chatGPT))
        await wait("result") { model.display == .status(.chatGPT) }
        XCTAssertEqual(model.signInsCompleted, 1)

        var expected = 1
        for action in [CodexAccountAction.checkAgain, .check] {
            model.perform(action)
            XCTAssertEqual(model.display, .checking)
            await wait("\(action)") { check.pending == 1 }
            check.answer(.success(.chatGPT))
            await wait("result") { model.display == .status(.chatGPT) }
            expected += 1
            XCTAssertEqual(model.signInsCompleted, expected, "\(action)")
        }
        model.setWindowOpen(false)
        model.setWindowOpen(true)
        await wait("next visit") { check.pending == 1 }
        check.answer(.success(.chatGPT))
        await wait("result") { model.display == .status(.chatGPT) }
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(model.signInsCompleted, 4, "exactly once per check")
        XCTAssertEqual(check.refreshes, [false, true, false, false])
    }

    func testOtherAccountsForeignStatusesAndCancelledOrLateChecksLoadNothing() async {
        let check = FakeCheck()
        var known: CodexAccountStatus?
        let model = makeModel(check, known: { known })
        show(model)
        await wait("check") { check.pending == 1 }
        check.answer(.success(.signedOut))
        await wait("result") { model.display == .status(.signedOut) }
        for status in [CodexAccountStatus.apiKey, .otherAccount(.amazonBedrock), .unavailable] {
            model.perform(.checkAgain)
            await wait("check") { check.pending == 1 }
            check.answer(.success(status))
            await wait("result") { model.display == .status(status) }
        }
        XCTAssertEqual(model.signInsCompleted, 0, "not a ChatGPT account")

        known = .chatGPT
        NotificationCenter.default.post(name: CodexAccountTracker.didChange, object: nil)
        await wait("learned elsewhere") { model.display == .status(.chatGPT) }
        XCTAssertEqual(model.signInsCompleted, 0, "not this panel's check")

        model.perform(.checkAgain)
        await wait("check") { check.pending == 1 }
        model.perform(.cancel)
        check.answer(.success(.chatGPT))
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(model.display, .status(.chatGPT))
        XCTAssertEqual(model.signInsCompleted, 0, "a cancelled check's late answer")

        model.perform(.check)
        await wait("check") { check.pending == 1 }
        model.setWindowOpen(false)
        model.setWindowOpen(true)
        await wait("newer check") { check.pending == 2 }
        check.answer(.success(.chatGPT))
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(model.display, .checking)
        XCTAssertEqual(model.signInsCompleted, 0, "an interrupted check's late answer")
        check.answer(.success(.signedOut))
        await wait("newer result") { model.display == .status(.signedOut) }

        model.perform(.check)
        await wait("check") { check.pending == 1 }
        check.answer(.failure(CancellationError()))
        await wait("restored") { model.display == .status(.signedOut) }
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(model.signInsCompleted, 0, "a check that ended without a status")
    }

    /// Never put on screen: only says whether it is.
    private final class FakeWindow: NSWindow {
        var isOpen = false
        override var isVisible: Bool { isOpen }
    }

    private func makeWindow() -> FakeWindow {
        let window = FakeWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        return window
    }

    func testOnlyItsOwnWindowCounts() async {
        let own = makeWindow()
        let other = makeWindow()
        other.isOpen = true
        let view = CodexHostWindowObserver.ObserverView()
        var reports: [Bool] = []
        view.onChange = { reports.append($0) }
        own.contentView?.addSubview(view)
        await wait("first report") { reports == [false] }

        let center = NotificationCenter.default
        own.isOpen = true
        center.post(name: NSWindow.didBecomeKeyNotification, object: own)
        XCTAssertEqual(reports, [false, true])
        center.post(name: NSWindow.willCloseNotification, object: other)
        center.post(name: NSWindow.didBecomeKeyNotification, object: other)
        XCTAssertEqual(reports, [false, true], "another window's events are ignored")
        center.post(name: NSWindow.willCloseNotification, object: own)
        own.isOpen = false
        center.post(name: NSWindow.didChangeOcclusionStateNotification, object: own)
        XCTAssertEqual(reports, [false, true, false], "a closed window's last events don't reopen it")
        own.isOpen = true
        center.post(name: NSWindow.didChangeOcclusionStateNotification, object: own)
        XCTAssertEqual(reports, [false, true, false, true], "opened again without becoming key")

        view.removeFromSuperview()
        await wait("removed") { reports.last == false }
        center.post(name: NSWindow.didBecomeKeyNotification, object: own)
        XCTAssertEqual(reports, [false, true, false, true, false])
    }

    func testAppearanceFollowsTheStatus() {
        XCTAssertEqual(CodexAccountDisplay.notChecked.tone, .neutral)
        XCTAssertEqual(CodexAccountDisplay.status(.chatGPT).tone, .positive)
        XCTAssertFalse(CodexAccountDisplay.status(.chatGPT).leadsToFix)
        XCTAssertFalse(CodexAccountDisplay.checking.leadsToFix)
        for display in Self.displays {
            XCTAssertNotNil(NSImage(systemSymbolName: display.symbol, accessibilityDescription: nil), display.symbol)
            guard case let .status(status) = display, status != .chatGPT else { continue }
            XCTAssertEqual(display.tone, .warning)
            XCTAssertTrue(display.leadsToFix)
        }
    }

    func testEveryStatusFitsBothPanelsInBothLanguages() {
        for language in [InterfaceLanguage.english, .polish] {
            L10n.setSelection(language)
            for (compact, width) in [(false, 480.0), (false, 320.0), (true, 400.0), (true, 300.0)] {
                for display in Self.displays {
                    var known: CodexAccountStatus?
                    if case let .status(status) = display { known = status }
                    let shown = known
                    let model = makeModel(FakeCheck(), known: { shown }, automatic: false)
                    let view = CodexAccountStatusView(compact: compact, helpURL: URL(string: "https://example.com"),
                                                      onUseOpenAIAPI: {}, model: model)
                    let size = NSHostingController(rootView: view).sizeThatFits(in: CGSize(width: width, height: 10_000))
                    XCTAssertLessThanOrEqual(size.width, width + 0.5, "\(language) \(width) \(display)")
                    XCTAssertGreaterThan(size.height, 40, "\(language) \(width) \(display)")
                }
            }
        }
    }

    private static let statuses: [CodexAccountStatus] = [
        .notInstalled, .programFailed, .updateRequired,
        .configurationRejected(setting: "model_providers.openai.experimental_bearer_token"),
        .configurationRejected(setting: nil), .signedOut, .chatGPT, .apiKey, .otherAccount(.amazonBedrock),
        .otherAccount(.unknown), .unavailable,
    ]
    private static let displays: [CodexAccountDisplay] = [.notChecked] + statuses.map { CodexAccountDisplay.status($0) }
}
