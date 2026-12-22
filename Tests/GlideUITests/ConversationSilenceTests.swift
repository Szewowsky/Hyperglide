import GlideCore
import XCTest
@testable import Glide

/// ⌘D with "Automatycznie (cisza)": an utterance goes out after real quiet, once and whole.
@MainActor
final class ConversationSilenceTests: XCTestCase {
    private var rig: ConversationRig!

    override func setUp() async throws { rig = try ConversationRig(mode: .auto) }

    override func tearDown() async throws {
        await rig.cleanUp()
        rig = nil
    }

    /// Seconds from the end of speech to the first utterance sent.
    private func wait() throws -> Double { try XCTUnwrap(rig.sent.first).at - rig.speechEnd }

    // MARK: When

    func testSpeechThenSixTenthsOfASecondOfQuietIsSent() async throws {
        XCTAssertEqual(rig.settings.voiceCommitMode, .auto, "chosen for these tests; the default is the fixed pause")
        try await rig.start()
        try await rig.say("pokaż moje notatki")
        try await rig.listen(3)
        XCTAssertEqual(rig.texts, ["pokaż moje notatki"])
        let wait = try wait()
        XCTAssertGreaterThanOrEqual(wait, 0.6 - 1e-6)
        XCTAssertLessThanOrEqual(wait, 0.7 + 1e-6)
        XCTAssertEqual(rig.decoded, ["pokaż moje notatki"], "decoded once, during the quiet")

        let row = try XCTUnwrap(rig.perfRows().first)
        XCTAssertEqual(row["commitReason"] as? String, "silence")
        XCTAssertEqual(row["transcript"] as? String, "parakeetV3")
        let logged = try XCTUnwrap(row["commitWaitMs"] as? Double)
        XCTAssertEqual(logged, wait * 1000, accuracy: 101, "from the last voiced buffer")
        print("K5 speech + quiet: sent \(Int((wait * 1000).rounded())) ms after the speech, commitWaitMs \(logged)")
    }

    func testAShortGapKeepsOneUtterance() async throws {
        try await rig.start()
        try await rig.say("otwórz pocztę")
        try await rig.listen(0.3)
        try await rig.say("potem napisz")
        try await rig.listen(3)
        XCTAssertEqual(rig.texts, ["otwórz pocztę potem napisz"])
        XCTAssertLessThanOrEqual(try wait(), 0.7 + 1e-6)
    }

    func testADanglingConjunctionWaitsTwiceAsLong() async throws {
        try await rig.start()
        try await rig.say("zapisz to i")
        try await rig.listen(3)
        XCTAssertEqual(rig.texts, ["zapisz to i"])
        let wait = try wait()
        XCTAssertGreaterThanOrEqual(wait, 1.2 - 1e-6)
        XCTAssertLessThanOrEqual(wait, 1.3 + 1e-6)
        XCTAssertEqual(try rig.perfRows().first?["commitReason"] as? String, "conjunction")
        print("K5 ends with „i”: sent \(Int((wait * 1000).rounded())) ms after the speech")
    }

    func testThinkingAfterAConjunctionKeepsTheSentenceWhole() async throws {
        try await rig.start()
        try await rig.say("zapisz to i")
        try await rig.listen(0.95)
        try await rig.say("pokaż notatki")
        try await rig.listen(3)
        XCTAssertEqual(rig.texts, ["zapisz to i pokaż notatki"])
    }

    func testQuietAloneSendsNothing() async throws {
        try await rig.start()
        try await rig.listen(10)
        XCTAssertEqual(rig.texts, [])
        XCTAssertEqual(rig.decoded, [])
        try await rig.say("już")
        try await rig.listen(10)
        XCTAssertEqual(rig.texts, ["już"], "and nothing more after an utterance")
        XCTAssertEqual(rig.decoded.count, 1)
    }

    func testANoiseThatAppleHeardNoWordsInSendsNothing() async throws {
        rig.modelReply = { _ in .text("Mhm.") } // Models make up words for a thud.
        try await rig.start()
        try await rig.hear([Float](repeating: 0.3, count: 4_000))
        try await rig.listen(5)
        XCTAssertEqual(rig.texts, [])
    }

    func testWordsThatArriveAfterTheQuietAreSentOnArrival() async throws {
        rig.appleLag = 0.95
        try await rig.start()
        try await rig.say("stop")
        try await rig.listen(3)
        XCTAssertEqual(rig.texts, ["stop"])
        XCTAssertEqual(try wait(), 0.95, accuracy: 0.011)
    }

    // MARK: Decoding ahead

    func testAnEarlyTranscriptIsDroppedWhenTheVoiceComesBack() async throws {
        try await rig.start()
        try await rig.say("ustaw effort")
        try await rig.listen(0.45) // Decoding began at 0.3 and is done.
        XCTAssertEqual(rig.decoded, ["ustaw effort"])
        XCTAssertEqual(rig.texts, [])
        try await rig.say("na wysoki")
        try await rig.listen(5)
        XCTAssertEqual(rig.texts, ["ustaw effort na wysoki"], "exactly one, whole")
        XCTAssertEqual(rig.decoded, ["ustaw effort", "ustaw effort na wysoki"])
        print("K5 early transcript dropped: decoded \(rig.decoded), sent \(rig.texts)")
    }

    func testAVoiceThatReturnsWhileTheModelWorksDropsThatTranscriptToo() async throws {
        rig.modelLatency = 0.35
        try await rig.start()
        try await rig.say("ustaw effort")
        try await rig.listen(0.4)
        try await rig.say("na wysoki")
        try await rig.listen(5)
        XCTAssertEqual(rig.texts, ["ustaw effort na wysoki"])
    }

    func testASlowModelDelaysTheUtteranceButNotTwice() async throws {
        rig.modelLatency = 0.6
        try await rig.start()
        try await rig.say("pokaż notatki")
        try await rig.listen(5)
        XCTAssertEqual(rig.texts, ["pokaż notatki"])
        XCTAssertLessThanOrEqual(try wait(), 1.1)
        XCTAssertEqual(rig.decoded.count, 1)
    }

    func testTheNextUtteranceRightAfterOneKeepsItsFirstWord() async throws {
        for gap in [0.65, 0.7, 0.75, 0.8] {
            let rig = try ConversationRig(mode: .auto)
            try await rig.start()
            try await rig.say("otwórz pocztę")
            try await rig.listen(gap)
            try await rig.say("napisz do sama")
            try await rig.listen(3)
            XCTAssertEqual(rig.texts, ["otwórz pocztę", "napisz do sama"], "gap \(gap)")
            await rig.cleanUp()
        }
    }

    func testEveryGapGivesEachWordExactlyOnce() async throws {
        for gap in [0.05, 0.3, 0.35, 0.45, 0.5, 0.55, 0.6, 0.65, 0.7, 0.8, 1.2, 1.5] {
            for lag in [0.2, 0.8] {
                let rig = try ConversationRig(mode: .auto)
                rig.appleLag = lag
                try await rig.start()
                try await rig.say("otwórz pocztę")
                try await rig.listen(gap)
                try await rig.say("napisz list")
                try await rig.listen(4)
                let name = "gap \(gap), lag \(lag)"
                XCTAssertEqual(rig.texts.joined(separator: " "), "otwórz pocztę napisz list", name)
                if gap <= 0.45 { XCTAssertEqual(rig.sent.count, 1, name) }
                await rig.cleanUp()
            }
        }
    }

    // MARK: Without the model, or without quiet

    func testWithoutAReadyModelTheFixedPauseSendsApplesWords() async throws {
        await rig.cleanUp()
        rig = try ConversationRig(mode: .auto, modelReady: false)
        try await rig.start()
        try await rig.say("pokaż notatki")
        try await rig.listen(5)
        XCTAssertEqual(rig.texts, ["pokaż notatki"])
        XCTAssertEqual(try wait(), 2.0, accuracy: 0.011, "Apple's lag and the whole pause")
        XCTAssertEqual(try rig.perfRows().first?["commitReason"] as? String, "fixedPause")
    }

    func testAModelThatFailsLeavesApplesWordsToTheFixedPause() async throws {
        rig.modelReply = { _ in .failed("decoder crashed") }
        try await rig.start()
        try await rig.say("pokaż notatki")
        try await rig.listen(5)
        XCTAssertEqual(rig.texts, ["pokaż notatki"])
        XCTAssertEqual(try wait(), 2.0, accuracy: 0.011)
    }

    func testSteadyNoiseEndsAtTheLimit() async throws {
        try await rig.start()
        try await rig.say("pokaż notatki")
        rig.noise = 0.1 // A vacuum cleaner.
        try await rig.listen(5)
        XCTAssertEqual(rig.sent.count, 1)
        XCTAssertLessThanOrEqual(try wait(), 0.5 + 1.5 + 1.2 + 0.1)
    }

    func testAShortPauseSettingDoesNotCutAnOpenSentence() async throws {
        await rig.cleanUp()
        rig = try ConversationRig(mode: .auto, pause: 0.4)
        rig.appleLag = 0.2
        try await rig.start()
        try await rig.say("zapisz to i")
        try await rig.listen(0.95)
        try await rig.say("pokaż notatki")
        try await rig.listen(3)
        XCTAssertEqual(rig.texts, ["zapisz to i pokaż notatki"])
    }

    // MARK: The other modes

    func testFixedPauseIgnoresTheQuiet() async throws {
        await rig.cleanUp()
        rig = try ConversationRig(mode: .fixed)
        try await rig.start()
        try await rig.say("pokaż notatki")
        try await rig.listen(5)
        XCTAssertEqual(rig.texts, ["pokaż notatki"])
        XCTAssertEqual(try wait(), 0.5 + 1.5 + rig.modelLatency, accuracy: 0.011)
        XCTAssertEqual(rig.decoded, ["pokaż notatki"], "nothing decoded ahead")
        XCTAssertEqual(try rig.perfRows().first?["commitReason"] as? String, "fixedPause")
    }

    /// `ConversationFixedPauseTests` checks the same in real time, with room for a late timer; this is the exact limit.
    func testFixedPauseIsHeldByNoiseForExactlyItsLimit() async throws {
        await rig.cleanUp()
        rig = try ConversationRig(mode: .fixed)
        try await rig.start()
        try await rig.say("pokaż notatki")
        rig.noise = 0.1
        try await rig.listen(5)
        XCTAssertEqual(rig.texts, ["pokaż notatki"])
        // The hold is looked at every 0.08 s.
        XCTAssertEqual(try wait(), 0.5 + 1.5 + 1.2 + rig.modelLatency, accuracy: 0.085)
    }

    func testAHeldShortcutIsNotEndedByQuiet() async throws {
        for local in [true, false] {
            let rig = try ConversationRig(mode: .auto)
            rig.settings.localPushToTalk = local
            try await rig.start(.pushToTalk)
            try await rig.say("otwórz pocztę")
            try await rig.listen(3)
            try await rig.say("napisz list")
            try await rig.listen(0.5)
            XCTAssertEqual(rig.texts, [], "still held")
            XCTAssertEqual(rig.decoded, [], "nothing decoded ahead")
            rig.speech.stopAndCommit()
            try await rig.clockRuns(1)
            XCTAssertEqual(rig.texts, ["otwórz pocztę napisz list"])
            XCTAssertNil(try rig.perfRows().first?["commitReason"])
            await rig.cleanUp()
        }
    }

    func testEndingTheConversationSendsTheOpenUtteranceOnce() async throws {
        for quiet in [0.1, 0.35, 0.5, 0.9] {
            let rig = try ConversationRig(mode: .auto)
            try await rig.start()
            try await rig.say("pokaż notatki")
            try await rig.listen(quiet)
            rig.speech.stopAndCommit()
            try await rig.clockRuns(2)
            XCTAssertEqual(rig.texts, ["pokaż notatki"], "stopped \(quiet) s after the speech")
            await rig.cleanUp()
        }
    }

    func testEscapeDropsTheEarlyTranscript() async throws {
        try await rig.start()
        try await rig.say("pokaż notatki")
        try await rig.listen(0.4)
        rig.speech.cancelPendingDeliveries()
        rig.speech.stop()
        try await rig.clockRuns(3)
        XCTAssertEqual(rig.texts, [])
    }
}
