import XCTest
@testable import GlideCore

final class KeyboardTargetTests: XCTestCase {
    private let own: Int32 = 100

    // MARK: - verdict

    func testVerdictBeforeAndAtDeadline() {
        let cases: [(Int32?, Int32?, KeyboardTarget.Verdict, KeyboardTarget.Verdict)] = [
            (nil, 7, .proceed, .proceed),
            (nil, nil, .proceed, .proceed),
            (42, 42, .proceed, .proceed),
            (-1, -1, .wait, .refuse), // Two apps may both be -1.
            (42, own, .wait, .refuse),
            (own, own, .wait, .refuse),
            (42, 7, .wait, .refuse),
            (42, nil, .wait, .refuse),
        ]
        for (pending, front, before, atDeadline) in cases {
            for (expired, expected) in [(false, before), (true, atDeadline)] {
                XCTAssertEqual(KeyboardTarget.verdict(pending: pending, front: front, ownPID: own, deadlinePassed: expired),
                               expected, "pending \(String(describing: pending)), front \(String(describing: front)), expired \(expired)")
            }
        }
    }

    func testRefusalMessageNamesBothAppsAndAsksToLook() {
        let message = KeyboardTarget.refusalMessage(front: "Terminal", expected: "Notes")
        XCTAssertEqual(message, "keys not sent: Terminal is in front, not Notes; look again")
        XCTAssertTrue(KeyboardTarget.refusalMessage(front: nil, expected: "Notes").contains("another app is in front"))
    }

    // MARK: - Hold

    func testHoldEndsAtTheNextObservation() {
        let seen = Date(timeIntervalSince1970: 1_000)
        let hold = KeyboardTarget.Hold(pid: 42, name: "Notes", observationStamp: seen, generation: 3, setAt: 500)
        XCTAssertFalse(hold.isStale(observationStamp: seen, generation: 3, now: 501))
        XCTAssertTrue(hold.isStale(observationStamp: seen.addingTimeInterval(2), generation: 3, now: 501))
        XCTAssertTrue(hold.isStale(observationStamp: nil, generation: 3, now: 501))
    }

    func testHoldEndsWhenTheQueueIsCancelled() {
        let seen = Date(timeIntervalSince1970: 1_000)
        let hold = KeyboardTarget.Hold(pid: 42, name: "Notes", observationStamp: seen, generation: 3, setAt: 500)
        XCTAssertTrue(hold.isStale(observationStamp: seen, generation: 4, now: 501))
    }

    func testHoldWithoutAnyObservationLastsUntilOneArrives() {
        let hold = KeyboardTarget.Hold(pid: 42, name: "Notes", observationStamp: nil, generation: 0, setAt: 500)
        XCTAssertFalse(hold.isStale(observationStamp: nil, generation: 0, now: 501))
        XCTAssertFalse(hold.refused)
    }

    func testHoldExpiresForRunsThatNeverLookAgain() {
        // An instant command or a task that ended with `done` right after the `open`: no new
        // observation follows, but the hold must not refuse keys in a later task.
        let seen = Date(timeIntervalSince1970: 1_000)
        let hold = KeyboardTarget.Hold(pid: 42, name: "Notes", observationStamp: seen, generation: 3, setAt: 500)
        XCTAssertFalse(hold.isStale(observationStamp: seen, generation: 3, now: 500 + 5))
        XCTAssertTrue(hold.isStale(observationStamp: seen, generation: 3, now: 500 + KeyboardTarget.Hold.lifetime))
    }

    // MARK: - System dialogs

    func testUnseenGatekeeperDialogIsRefused() {
        XCTAssertTrue(KeyboardTarget.isUnseenSystemPrompt(frontBundle: "com.apple.coreservices.uiagent",
                                                         observedBundle: "com.apple.Safari"))
        XCTAssertTrue(KeyboardTarget.isUnseenSystemPrompt(frontBundle: "com.apple.UserNotificationCenter",
                                                         observedBundle: "com.apple.mail"))
        XCTAssertTrue(KeyboardTarget.isUnseenSystemPrompt(frontBundle: "com.apple.coreservices.uiagent",
                                                         observedBundle: nil))
    }

    func testSystemDialogTheModelSawIsAllowed() {
        XCTAssertFalse(KeyboardTarget.isUnseenSystemPrompt(frontBundle: "com.apple.coreservices.uiagent",
                                                          observedBundle: "com.apple.coreservices.uiagent"))
        XCTAssertFalse(KeyboardTarget.isUnseenSystemPrompt(frontBundle: "com.apple.UserNotificationCenter",
                                                          observedBundle: "com.apple.usernotificationcenter"))
    }

    func testOrdinaryAppsAndSecurityAgentAreNotSystemPrompts() {
        XCTAssertFalse(KeyboardTarget.isUnseenSystemPrompt(frontBundle: "com.apple.Terminal", observedBundle: "com.apple.Safari"))
        XCTAssertFalse(KeyboardTarget.isUnseenSystemPrompt(frontBundle: "com.apple.SecurityAgent", observedBundle: "com.apple.Safari"))
        XCTAssertFalse(KeyboardTarget.isUnseenSystemPrompt(frontBundle: nil, observedBundle: "com.apple.Safari"))
    }

    func testSystemPromptMessageAsksToLook() {
        XCTAssertTrue(KeyboardTarget.systemPromptMessage(front: "CoreServicesUIAgent").hasSuffix("look again"))
        XCTAssertTrue(KeyboardTarget.systemPromptMessage(front: nil).hasPrefix("keys not sent"))
    }

    // MARK: - Live app match after confirmation wait

    func testLiveAppMatchChecksPIDBundleAndOwnProcess() {
        XCTAssertEqual(KeyboardTarget.liveAppMatch(expectedPID: 42, expectedBundle: "com.apple.Mail",
                                                   frontPID: 42, frontBundle: "com.apple.mail", ownPID: own),
                       .match)
        XCTAssertEqual(KeyboardTarget.liveAppMatch(expectedPID: 42, expectedBundle: "com.apple.mail",
                                                   frontPID: 77, frontBundle: "com.apple.mail", ownPID: own),
                       .changed)
        XCTAssertEqual(KeyboardTarget.liveAppMatch(expectedPID: 42, expectedBundle: "com.apple.mail",
                                                   frontPID: 42, frontBundle: "com.apple.Terminal", ownPID: own),
                       .changed)
        XCTAssertEqual(KeyboardTarget.liveAppMatch(expectedPID: 42, expectedBundle: "com.apple.mail",
                                                   frontPID: own, frontBundle: "app.hyperglide", ownPID: own),
                       .unverifiable)
        XCTAssertEqual(KeyboardTarget.liveAppMatch(expectedPID: 42, expectedBundle: "com.apple.mail",
                                                   frontPID: nil, frontBundle: nil, ownPID: own),
                       .unverifiable)
        XCTAssertEqual(KeyboardTarget.liveAppMatch(expectedPID: 42, expectedBundle: "com.apple.mail",
                                                   frontPID: 42, frontBundle: nil, ownPID: own),
                       .unverifiable)
        XCTAssertEqual(KeyboardTarget.liveAppMatch(expectedPID: 42, expectedBundle: nil,
                                                   frontPID: 42, frontBundle: nil, ownPID: own),
                       .match)
    }
}
