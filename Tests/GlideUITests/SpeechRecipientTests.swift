import XCTest
@testable import Glide

/// Apple Speech as a recipient of the voice in a ⌘D conversation (R6): nothing is asked or opened before the user's
/// answer, and a revocation ends the session before it returns, with nothing it heard sent or decoded afterwards.
/// A real `SpeechListener` with the conversation stand-ins and a clock that moves only when the test says so.
@MainActor
final class SpeechRecipientTests: XCTestCase {
    private var rig: ConversationRig!

    override func setUp() async throws { rig = try ConversationRig(mode: .fixed) }

    override func tearDown() async throws {
        await rig.cleanUp()
        rig = nil
    }

    /// The answer a refusal stands for, nil for any other outcome.
    private func refusal(_ error: Error?) -> AppleSpeechConsent? {
        switch error as? SpeechListenerError {
        case .appleSpeechConsentRequired?: return .undecided
        case .appleSpeechDenied?: return .denied
        default: return nil
        }
    }

    func testWithoutAYesAConversationAsksNothingAndOpensNothing() async throws {
        for consent in [AppleSpeechConsent.undecided, .denied] {
            await rig.cleanUp()
            rig = try ConversationRig(mode: .fixed, appleSpeech: consent)
            var error: Error?
            do { try await rig.speech.start(mode: .continuous) } catch let thrown { error = thrown }
            XCTAssertEqual(refusal(error), consent, "\(consent): \(String(describing: error))")
            XCTAssertFalse(rig.speech.isListening, "\(consent)")
            XCTAssertFalse(rig.store.capturing, "\(consent)")
            XCTAssertEqual(rig.speechPermissionRequests, 0, "\(consent): no system prompt")
            XCTAssertEqual(rig.microphonePermissionRequests, 0, "\(consent)")
            XCTAssertEqual(rig.recognizersMade, 0, "\(consent): Apple is not set up")
            XCTAssertEqual(rig.microphonesOpened, 0, "\(consent)")
            XCTAssertEqual(rig.settings.appleSpeechConsent, consent, "\(consent): unchanged by the attempt")
        }
    }

    /// Revoked while Apple's engine is being set up: that start opens no microphone and ends the engine it got.
    func testRevokingWhileTheRecognizerIsSetUpOpensNoMicrophone() async throws {
        rig.holdsRecognizerSetup = true
        let start = Task { try await self.rig.speech.start(mode: .continuous) }
        try await rig.waitForSetups(1)
        rig.settings.setAppleSpeechConsent(.denied)
        try rig.resumeSetup(at: 0)
        if case .failure(let error) = await start.result { XCTAssertNotNil(refusal(error), "\(error)") }
        XCTAssertFalse(rig.speech.isListening)
        XCTAssertFalse(rig.store.capturing)
        XCTAssertEqual(rig.microphonesOpened, 0)
        XCTAssertEqual(rig.appleEngineEnds, 1, "the engine made for nothing is ended")
    }

    /// The current engine fails mid-conversation: one error, listening ends, no other engine is made, and the open
    /// utterance is not sent.
    func testAFailingRecognizerEndsTheConversationWithOneErrorAndNoOtherEngine() async throws {
        try await rig.start()
        try await rig.say("otwórz pocztę")
        try await rig.listen(0.6)
        let current = rig.appleCallbacks
        XCTAssertNotNil(current.onFailure)
        current.onFailure?("recognizer stopped")
        XCTAssertFalse(rig.speech.isListening, "ended before the failure returns")
        XCTAssertEqual(rig.errors, ["recognizer stopped"])
        XCTAssertEqual(rig.recognizersMade, 1, "no other engine takes over")
        XCTAssertEqual(rig.microphonesOpened, 1)
        current.onFailure?("recognizer stopped")
        current.onText?("otwórz pocztę i usuń wszystko")
        try await rig.clockRuns(3)
        XCTAssertEqual(rig.errors, ["recognizer stopped"], "reported once")
        XCTAssertEqual(rig.texts, [])
        XCTAssertFalse(rig.partials.contains("otwórz pocztę i usuń wszystko"))
    }

    /// Two utterances wait for the model when the answer is withdrawn and given again at once. Neither is sent, no
    /// model is asked after the revocation, and a conversation opened meanwhile goes on with only its own words.
    func testRevokingMidConversationDropsBothWaitingUtterancesAndKeepsTheNewConversation() async throws {
        // The model answers by the simulated clock. Its 800 ms limit runs on real time, which a slow machine or a long
        // suite uses up while the test feeds audio, so here the limit never comes.
        rig.store.waitForTimeout = { _ in try await Task.sleep(for: .seconds(300)) }
        try await rig.start()
        rig.modelLatency = 30
        try await rig.say("otwórz pocztę")
        try await rig.listen(2.5)
        try await rig.say("napisz odpowiedź")
        try await rig.listen(2.5)
        // The second decoder reaches the clock off the main actor, and `settle` stops waiting once the first works.
        // Simulated time stands still here.
        let deadline = ContinuousClock.now + .seconds(10)
        while rig.clock.workingModels < 2, rig.texts.isEmpty, ContinuousClock.now < deadline { await Task.yield() }
        guard rig.clock.workingModels == 2 else {
            return XCTFail("expected both utterances with the model, got \(rig.clock.workingModels) working, "
                           + "\(rig.decoded.count) decodes, sent \(rig.texts)")
        }
        XCTAssertEqual(rig.decoded.count, 2, "exactly the two utterances were handed to the model")
        XCTAssertEqual(rig.texts, [], "both wait in line for the model")
        XCTAssertTrue(rig.speech.isWaitingForModel)

        rig.settings.setAppleSpeechConsent(.denied)
        XCTAssertFalse(rig.speech.isListening, "ended before the revocation returns")
        XCTAssertEqual(rig.texts, [])
        rig.settings.setAppleSpeechConsent(.granted)
        rig.modelLatency = 0.09
        try await rig.start()
        try await rig.listen(35) // The model answers the old utterances meanwhile.
        XCTAssertEqual(rig.texts, [], "nothing of the revoked conversation is sent")
        XCTAssertEqual(rig.decoded.count, 2, "no model is asked after the revocation")
        XCTAssertTrue(rig.speech.isListening, "the new conversation is not ended by the old one")

        try await rig.say("pokaż notatki")
        try await rig.listen(3)
        XCTAssertEqual(rig.texts, ["pokaż notatki"])
    }

    /// The first engine calls the callbacks it was given late: after the revocation, and again once a quick yes
    /// opened a new conversation. Neither the revoked nor the new conversation shows, sends or reports anything.
    func testTheOldEnginesLateWordsAndFailureReachNoConversation() async throws {
        try await rig.start()
        try await rig.say("otwórz pocztę")
        try await rig.listen(0.6) // Apple's words are in; the pause hasn't run out.
        XCTAssertEqual(rig.partials.last, "otwórz pocztę")
        let old = rig.appleCallbacks

        rig.settings.setAppleSpeechConsent(.denied)
        XCTAssertFalse(rig.speech.isListening, "ended before the revocation returns")
        let errors = rig.errors
        old.onText?("otwórz pocztę i usuń wszystko")
        old.onFailure?("late failure")
        try await rig.clockRuns(3)
        XCTAssertEqual(rig.texts, [], "the open utterance is not sent")
        XCTAssertFalse(rig.partials.contains("otwórz pocztę i usuń wszystko"))
        XCTAssertEqual(rig.errors, errors, "a late failure says nothing")

        rig.settings.setAppleSpeechConsent(.granted)
        try await rig.start()
        XCTAssertEqual(rig.recognizersMade, 2)
        old.onText?("usuń wszystko")
        old.onFailure?("late failure")
        XCTAssertTrue(rig.speech.isListening, "the new conversation goes on")
        XCTAssertFalse(rig.currentEngineEnded, "and keeps its engine")
        XCTAssertFalse(rig.partials.contains("usuń wszystko"))
        XCTAssertEqual(rig.errors, errors)

        try await rig.say("pokaż notatki")
        try await rig.listen(3)
        XCTAssertEqual(rig.texts, ["pokaż notatki"], "only the new conversation's words")
    }
}
