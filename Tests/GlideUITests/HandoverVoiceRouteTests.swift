import AppKit
import GlideTestSupport
import XCTest
@testable import GlideCore
@testable import Glide

/// What is said on the plan-limit card, through the real listener, the real bar and the app's own route: only the card may hear
/// it, however late its words come. Only the microphone, Apple's recognizer and the model are stand-ins.
@MainActor
final class HandoverVoiceRouteTests: XCTestCase {
    private var rig: ConversationRig!
    private var panel: CommandPanelController!
    private var route: HandoverVoiceRoute!
    private var suite = ""
    private var defaults: UserDefaults!
    /// Words that went on to local commands and the model, and words the card got.
    private var submitted: [String] = []
    private var answered: [String] = []

    override func setUp() async throws {
        suite = "app.glide.tests.handover-voice.\(UUID().uuidString)"
        defaults = try XCTUnwrap(InMemoryDefaults(suiteName: suite))
        rig = try ConversationRig()
        let keys = APIKeyStore(allowsEnvironment: false, environment: { [:] }, address: { _ in nil })
        keys.usesKeychain = false
        panel = CommandPanelController(settings: rig.settings, offscreen: true, keys: keys,
                                       studioMode: GlideStudioMode(defaults: defaults))
        panel.sleepForHandoverCountdown = { _ in try await Task.sleep(for: .seconds(3600)) }
        route = HandoverVoiceRoute(panel: panel, speech: rig.speech) { [weak self] words, source in
            XCTAssertEqual(source, .voice)
            self?.answered.append(words)
        }
        let deliver = rig.speech.onUtterance
        rig.speech.onUtterance = { [weak self] text in // As `AppDelegate.submitToAgent` begins.
            deliver?(text)
            guard let self, !self.route.takes(text, source: .voice, card: self.rig.speech.deliveredCard) else { return }
            self.submitted.append(text)
        }
    }

    override func tearDown() async throws {
        await rig.cleanUp()
        panel.debugReset()
        defaults.removePersistentDomain(forName: suite)
        AppLocalization.shared.resetToSystem()
    }

    private func openCard() async -> Task<HandoverChoice, Never> {
        let offer = HandoverOffer(
            limitedProvider: .claude, resetsAt: Date().addingTimeInterval(3600), resetDateIsTrusted: true,
            successor: HandoverSuccessor(providerID: "codex", modelID: "codex/gpt-6.3-astra", providerName: "Codex",
                                         modelDisplayName: "gpt-6.3-astra"),
            payload: HandoverPayloadSummary(includesStepLog: true, mayIncludeScreenshot: true),
            isMidTask: true, readiness: .ready, timeoutSeconds: 60)
        let card = Task { @MainActor in await self.panel.agentAskHandover(offer) }
        while !panel.hasPendingHandover { await Task.yield() }
        return card
    }

    private func close(_ card: Task<HandoverChoice, Never>) async {
        card.cancel()
        _ = await card.value
        XCTAssertFalse(panel.hasPendingHandover)
    }

    /// A conversation that was on before the card: its words go to the card while it is open, nowhere once it has closed, and what
    /// is said after it is ordinary speech again.
    func testAConversationFromBeforeTheCard() async throws {
        try await rig.start()
        rig.modelLatency = 2
        let first = await openCard()
        try await rig.say("tak dokończ")
        try await rig.listen(1) // The model is still working.
        XCTAssertEqual(rig.texts, [])
        await close(first)
        try await rig.listen(4)
        XCTAssertEqual(rig.texts, ["tak dokończ"], "the words did come")
        XCTAssertEqual(submitted, [])
        XCTAssertEqual(answered, [])

        rig.modelLatency = 0.09
        try await rig.say("otwórz notatki")
        try await rig.listen(3)
        XCTAssertEqual(submitted, ["otwórz notatki"], "the conversation goes on after the card")

        let second = await openCard()
        try await rig.listen(2) // Nobody says anything on this one.
        try await rig.say("nie teraz")
        try await rig.listen(3)
        XCTAssertEqual(answered, ["nie teraz"])
        await close(second)
        try await rig.say("sprawdź pocztę")
        try await rig.listen(3)
        XCTAssertEqual(submitted, ["otwórz notatki", "sprawdź pocztę"])
    }

    /// The card opens and closes while one sentence is being said: nobody can tell which part of it was meant for the card.
    func testASentenceTheCardInterrupted() async throws {
        try await rig.start()
        try await rig.say("a potem")
        let card = await openCard()
        try await rig.say("tak")
        await close(card)
        try await rig.say("dokończ")
        try await rig.listen(4)
        XCTAssertEqual(rig.texts, ["a potem tak dokończ"])
        XCTAssertEqual(submitted, [])
        XCTAssertEqual(answered, [])
    }

    /// A conversation switched on while the card is open and left on after the click.
    func testAConversationStartedOnTheCardGoesOnAfterIt() async throws {
        let card = await openCard()
        try await rig.start()
        try await rig.listen(1)
        await close(card)
        try await rig.say("napisz do Ani")
        try await rig.listen(3)
        XCTAssertEqual(submitted, ["napisz do Ani"])
        XCTAssertEqual(answered, [])
    }

    /// Words of a hold on the card are still being recognized when the next hold begins.
    func testAHoldOnTheCardAndTheNextOne() async throws {
        rig.modelLatency = 2
        let card = await openCard()
        try await rig.start(.pushToTalk)
        try await rig.say("tak dokończ")
        rig.speech.stopAndCommit()
        await close(card)
        try await rig.start(.pushToTalk)
        try await rig.say("otwórz notatki")
        rig.speech.stopAndCommit()
        try await rig.clockRuns(6)
        XCTAssertEqual(rig.texts, ["tak dokończ", "otwórz notatki"])
        XCTAssertEqual(submitted, ["otwórz notatki"])
        XCTAssertEqual(answered, [])
    }

    /// A hold begun after a long conversation has a microphone, and so a count of heard voice, of its own.
    func testAHoldOnTheCardAfterAConversation() async throws {
        try await rig.start()
        try await rig.say("otwórz notatki i napisz w nich coś")
        try await rig.listen(3)
        rig.speech.stop()
        submitted = []
        let card = await openCard()
        try await rig.start(.pushToTalk)
        try await rig.say("tak dokończ")
        await close(card)
        rig.speech.stopAndCommit()
        try await rig.clockRuns(3)
        XCTAssertEqual(rig.texts.last, "tak dokończ")
        XCTAssertEqual(submitted, [])
        XCTAssertEqual(answered, [])
    }

    /// The microphone of a hold opens at the key press, a moment before the app listens: the card of that moment counts.
    func testACardThatClosesBetweenTheKeyPressAndListening() async throws {
        let card = await openCard()
        rig.speech.preRoll(for: .scheduleHoldTimer(sessionID: 1), allowed: true)
        await close(card)
        try await rig.start(.pushToTalk)
        try await rig.say("tak dokończ")
        rig.speech.stopAndCommit()
        try await rig.clockRuns(3)
        XCTAssertEqual(rig.texts, ["tak dokończ"])
        XCTAssertEqual(submitted, [])
        XCTAssertEqual(answered, [])
    }

    /// Typed words have no moment they were said at: the open card takes them, otherwise they go on.
    func testTypedWords() async {
        XCTAssertFalse(route.takes("otwórz notatki", source: .typed, card: nil))
        let card = await openCard()
        route = HandoverVoiceRoute(panel: panel, speech: rig.speech) { [weak self] words, source in
            XCTAssertEqual(source, .typed)
            self?.answered.append(words)
        }
        XCTAssertTrue(route.takes(" anuluj ", source: .typed, card: nil))
        XCTAssertEqual(answered, ["anuluj"])
        await close(card)
    }
}
