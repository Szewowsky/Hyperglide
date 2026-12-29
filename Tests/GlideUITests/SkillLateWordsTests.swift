import AVFoundation
import Combine
import GlideTestSupport
import XCTest
@testable import Glide
@testable import GlideCore

/// Words begun while a skill was at work that come when it is over. Nobody may get them: not the bar, not its model, not the next
/// skill. Real are the listener, Standby, the bar, the gate, the launcher, the review and the run. The form, the models, the
/// microphone and the recognizer are made up. `submit` begins as `AppDelegate.submitToAgent`, which the last test reads.
@MainActor
final class SkillLateWordsTests: XCTestCase {
    private enum End: CaseIterable { case yourTurn, stop }
    /// How the voice comes in. `heldApple`: a hold with Apple's live words, which leave a preview behind.
    private enum Way: CaseIterable { case conversation, conversationPause, held, heldApple }

    private var root: URL!
    private var rig: ConversationRig!
    private var window: DemoWindow!
    private var library: SkillLibrary!
    private var panel: CommandPanelController!
    private var gate: SkillCommandGate!
    private var standby: StandbyCoordinator?
    private var launcher: SkillCommandLauncher!
    private var sessions: [DemoSession] = []
    private var recipient = SkillRecipient(provider: "Dostawca testowy", model: "Model A")
    private var time: TimeInterval = 100
    private var stops = 0
    /// What went on to local commands and the bar's model.
    private var tasks: [String] = []
    /// Everything the bar showed of spoken words, and what was announced.
    private var shown: [String] = []
    private var announced: [String] = []
    private var watching: Set<AnyCancellable> = []

    private func make(_ way: Way = .conversation) async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("hg-late-\(UUID().uuidString)")
        rig = try ConversationRig(mode: way == .conversationPause ? .fixed : .auto)
        if way == .heldApple { rig.settings.localPushToTalk = false }
        (sessions, tasks, shown, announced, stops) = ([], [], [], [], 0)
        let defaults = InMemoryDefaults(), keys = APIKeyStore(allowsEnvironment: false, environment: { [:] }, address: { _ in nil })
        keys.usesKeychain = false
        panel = CommandPanelController(settings: rig.settings, offscreen: true, keys: keys, studioMode: GlideStudioMode(defaults: defaults))
        panel.model.$liveTranscript.merge(with: panel.model.$settlingTranscript).sink { [unowned self] in
            if let text = $0, !text.isEmpty { shown.append(text) }
        }.store(in: &watching)
        let demo = DemoWindow()
        window = demo
        let run = SkillRunSetup(hands: demo, makeSession: { [unowned self] _, _ in
            sessions.append(DemoSession(["click #1"]))
            return sessions.last
        }, isBusyElsewhere: { false })
        let store = SkillLibraryStore(root: root, keychain: FakeSkillIntegrityKeychain(), now: { Date(timeIntervalSince1970: 1_700_000_000) })
        library = SkillLibrary(store: store, studioMode: GlideStudioMode(defaults: InMemoryDefaults()), offscreen: true,
                               reviewSetup: SkillReviewSetup(windows: demo, catalogue: demo.catalogue, recipient: { [unowned self] in recipient }, run: run),
                               announce: { [unowned self] in announced.append($0) }, yieldToPreviousApp: {})
        gate = SkillCommandGate(skill: { [unowned self] in library.review?.model }, expand: { [unowned self] in rig.settings.commandRequest(for: $0) })
        launcher = SkillCommandLauncher(library: library, panel: panel, gate: gate, stopAll: { [unowned self] in
            stops += 1
            library.review?.model?.stopRun()
        })
        _ = try await store.approve(markdown: "---\nname: \"film-test\"\ndescription: \"Opis.\"\n---\nPokaż więcej opcji.",
                                    assignments: SkillLocalAssignments(requiredData: ["tytuł"]))
        // As `AppDelegate.wireSpeech`.
        rig.speech.skillForUtterance = { [unowned self] in gate.utterance }
        rig.speech.onPartial = { [unowned self] in panel.setLiveTranscript(gate.transcript($0, begun: rig.speech.utteranceSkill)) }
        let deliver = rig.speech.onUtterance
        rig.speech.onUtterance = { [unowned self] in
            deliver?($0)
            panel.setLiveTranscript(nil)
            submit($0, begun: rig.speech.deliveredSkill)
        }
    }

    private func submit(_ words: String, begun: SkillUtterance?) {
        if launcher.dropsLateWords(words, begun: begun) { return }
        guard launcher.interceptPriority(words, source: .voice) == .pass else { return }
        if launcher.interceptExplicitCommand(words, source: .voice) { return }
        panel.voiceCommitted(words)
        tasks.append(words)
    }

    override func setUp() async throws {
        try await super.setUp()
        AppLocalization.shared.setSelection(.polish)
    }

    override func tearDown() async throws {
        await cleanUp()
        AppLocalization.shared.resetToSystem()
        try await super.tearDown()
    }

    private func cleanUp() async {
        guard let rig else { return }
        library.review?.closeNow()
        library.closeWindowForTesting()
        watching = []
        standby = nil
        await rig.cleanUp()
        panel.debugReset()
        try? FileManager.default.removeItem(at: root)
        self.rig = nil
    }

    // MARK: The skill

    /// A skill that has made one move and waits for its model.
    @discardableResult
    private func working() async throws -> SkillReviewModel {
        let before = sessions.count
        window.isMore = false
        await library.reload()
        library.show()
        await library.reload(select: "film-test")
        await library.openReview()
        let model = try XCTUnwrap(library.review?.model)
        model.uptime = { [unowned self] in time }
        model.currentInput = { [unowned self] in DeliberateDecisionInput(kind: .click, timestamp: time) }
        model.isVoiceOverRunning = { false }
        model.sleep = { _ in try? await Task.sleep(for: .seconds(3600)) }
        model.setData("SEKRET-PO", for: .title)
        await model.pointToWindow()
        model.askToStart()
        time += 1
        XCTAssertNotNil(model.approveStart())
        try await eventually { self.sessions.count == before + 1 && self.sessions.last?.sent.count == 2 }
        XCTAssertTrue(model.canInterrupt)
        return model
    }

    private func finish(_ model: SkillReviewModel, _ end: End) async throws {
        switch end {
        case .stop: model.stopRun()
        case .yourTurn:
            let session = try XCTUnwrap(sessions.last)
            session.eventHandler?(.textDelta("done"))
            session.eventHandler?(.result(TurnResult(isError: false, subtype: "success")))
            try await eventually { model.run?.ending != nil }
        }
        XCTAssertEqual(model.run?.ending, end == .stop ? .stopped : .lastStep)
        XCTAssertFalse(model.canInterrupt)
    }

    // MARK: The voice

    private func begin(_ way: Way) async throws {
        switch way {
        case .conversation, .conversationPause: try await rig.start()
        case .held, .heldApple:
            rig.speech.preRoll(for: .scheduleHoldTimer(sessionID: 1), allowed: true)
            try await rig.start(.pushToTalk)
        }
    }

    /// Ends a hold as `AppDelegate.commitPTTListening`. A conversation ends its utterance by itself.
    private func release(_ way: Way) {
        guard way == .held || way == .heldApple else { return }
        let result = rig.speech.stopAndCommit()
        panel.setLiveTranscript(nil)
        if case .transcribing(let preview) = result {
            panel.beginVoiceTranscribing(preview: gate.transcript(preview, begun: rig.speech.utteranceSkill) ?? "")
        }
    }

    /// Until every word has come.
    private func wait() async throws {
        if rig.speech.isListening { try await rig.listen(6) } else { try await rig.clockRuns(8) }
    }

    private func assertNobodyGotTheSecret(_ name: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(rig.texts.contains { $0.contains("SEKRET") }, "\(name): the words did come", file: file, line: line)
        XCTAssertEqual(tasks, [], name, file: file, line: line)
        let traces = shown + announced + panel.model.messages.map(\.text) + sessions.flatMap(\.sent)
            + [panel.model.input, panel.model.liveTranscript ?? "", panel.model.settlingTranscript ?? ""]
        XCTAssertFalse(traces.contains { $0.contains("SEKRET") || $0.contains("tytuł na") }, "\(name): \(traces)", file: file, line: line)
        XCTAssertNil(panel.model.settlingTranscript, name, file: file, line: line)
        XCTAssertEqual(panel.model.messages.last?.text, L10n.tr("skills.run.late_words"), name, file: file, line: line)
    }

    // MARK: Tests

    func testWordsBegunDuringASkillReachNobodyOnceItIsOver() async throws {
        for way in Way.allCases {
            for end in End.allCases {
                for whileSpeaking in [true, false] {
                    let name = "\(way), \(end), \(whileSpeaking ? "while speaking" : "while being transcribed")"
                    try await make(way)
                    rig.modelLatency = 1.5
                    let model = try await working()
                    try await begin(way)
                    try await rig.say("zmień tytuł na")
                    if whileSpeaking { try await finish(model, end) }
                    try await rig.say("SEKRET")
                    if way == .conversation || way == .conversationPause { try await rig.listen(0.8) }
                    release(way)
                    if !whileSpeaking {
                        XCTAssertEqual(rig.texts, [], "\(name): not there yet")
                        try await finish(model, end)
                    }
                    try await wait()
                    assertNobodyGotTheSecret(name)
                    XCTAssertEqual(model.run?.ending, end == .stop ? .stopped : .lastStep, name)

                    // What is said after the end is ordinary speech again.
                    if !rig.speech.isListening { try await begin(way) }
                    try await rig.say("otwórz notatki")
                    release(way)
                    try await wait()
                    XCTAssertEqual(tasks, ["otwórz notatki"], name)
                    await cleanUp()
                }
            }
        }
    }

    func testTheNoteTellsToRepeatInBothLanguagesAlsoWhenTheBarIsHidden() async throws {
        for (language, text) in [(InterfaceLanguage.polish, "Skill się zakończył, więc pominąłem te słowa. Powtórz polecenie."),
                                 (.english, "The skill has ended, so I skipped those words. Say your command again.")] {
            try await make()
            AppLocalization.shared.setSelection(language) // New settings bring their own.
            let model = try await working()
            try await rig.start()
            try await rig.say("zmień tytuł na SEKRET")
            try await finish(model, .stop)
            XCTAssertFalse(panel.isVisible)
            try await wait()
            assertNobodyGotTheSecret(text)
            XCTAssertTrue(panel.isVisible)
            XCTAssertEqual(panel.model.messages.map(\.text), [text])
            await cleanUp()
        }
    }

    /// The next skill is at work by the time the words come. It isn't even interrupted.
    func testTheNextSkillNeverHearsThem() async throws {
        for way in [Way.conversation, .held] {
            try await make(way)
            rig.modelLatency = 3
            let first = try await working()
            try await begin(way)
            try await rig.say("zmień tytuł na SEKRET")
            if way == .conversation { try await rig.listen(0.8) }
            release(way)
            try await finish(first, .stop)
            library.review?.closeNow()
            let second = try await working()
            XCTAssertEqual(rig.texts, [], "not there yet")
            try await wait()
            assertNobodyGotTheSecret("\(way)")
            XCTAssertNil(second.interruption)
            XCTAssertTrue(second.canInterrupt)
            // Its own words still wait for the user's decision in its window.
            rig.modelLatency = 0.09
            if !rig.speech.isListening { try await begin(way) }
            try await rig.say("skróć tytuł")
            release(way)
            try await wait()
            XCTAssertEqual(rig.texts, ["zmień tytuł na SEKRET", "skróć tytuł"], "\(way)")
            XCTAssertEqual(second.interruption?.cause, .command("skróć tytuł", .voice), "\(way)")
            XCTAssertEqual(tasks, [])
            await cleanUp()
        }
    }

    /// The words began before the skill. While it is at work it asks about them, and once it is over nobody can tell whom they were for.
    func testASkillThatStartsInTheMiddleOfASentence() async throws {
        for isOver in [false, true] {
            try await make(.held)
            try await begin(.held)
            try await rig.say("zmień tytuł na")
            let model = try await working()
            try await rig.say("SEKRET")
            if isOver { try await finish(model, .yourTurn) }
            release(.held)
            try await wait()
            if isOver {
                assertNobodyGotTheSecret("over")
            } else {
                XCTAssertEqual(model.interruption?.cause, .command("zmień tytuł na SEKRET", .voice))
                XCTAssertEqual(tasks, [])
            }
            await cleanUp()
        }
    }

    /// A conversation left on, or a key pressed too early: only a voice begins an utterance. The click on Stop is no voice either.
    func testSilenceAndAClickBelongToNoSkill() async throws {
        for way in Way.allCases {
            try await make(way)
            let model = try await working()
            try await begin(way)
            try await rig.listen(1)
            try await rig.hear((0..<800).map { $0 % 2 == 0 ? 0.3 : -0.3 })
            try await finish(model, .stop)
            try await rig.listen(0.3)
            try await rig.say("otwórz notatki")
            release(way)
            try await wait()
            XCTAssertEqual(tasks, ["otwórz notatki"], "\(way)")
            XCTAssertFalse(panel.model.messages.contains { $0.text == L10n.tr("skills.run.late_words") }, "\(way)")
            await cleanUp()
        }
    }

    func testLateStopStillStopsAndTheTwoHarmlessCommandsStillRun() async throws {
        for (words, isTask, stopped) in [("zatrzymaj", false, 1), ("ukryj pasek", true, 0), ("wyczyść rysunki", true, 0)] {
            try await make()
            rig.modelLatency = 1.5
            let model = try await working()
            try await rig.start()
            try await rig.say(words)
            try await rig.listen(0.8)
            try await finish(model, .yourTurn)
            try await wait()
            XCTAssertEqual(rig.texts, [words])
            XCTAssertEqual(tasks, isTask ? [words] : [], words)
            XCTAssertEqual(stops, stopped, words)
            XCTAssertFalse(panel.model.messages.contains { $0.text == L10n.tr("skills.run.late_words") }, words)
            XCTAssertEqual(model.run?.ending, .lastStep)
            await cleanUp()
        }
    }

    // MARK: Too soft to count as voice

    private static let sentence = "zmień tytuł na SEKRET"
    /// 7.5 dB above the room is a voice for the listener. This stays below it, and both recognizers may still hear it.
    private func soft(_ seconds: Double) -> [Float] { (0..<Int(seconds * 16_000)).map { 0.008 * sin(Float($0) * 0.17) } }

    /// Words of the skill that has just ended came: nobody got them, the next skill isn't interrupted, and what is said after a
    /// real pause is ordinary speech, or the next skill asks about it.
    private func assertDropped(_ name: String, next: SkillReviewModel?, _ way: Way) async throws {
        assertNobodyGotTheSecret(name)
        if let next {
            XCTAssertNil(next.interruption, name)
            XCTAssertTrue(next.canInterrupt, name)
        }
        rig.modelReply = nil
        if !rig.speech.isListening { try await begin(way) }
        try await rig.listen(1)
        try await rig.say("otwórz notatki")
        release(way)
        try await wait()
        XCTAssertEqual(tasks, next == nil ? ["otwórz notatki"] : [], name)
        if let next { XCTAssertEqual(next.interruption?.cause, .command("otwórz notatki", .voice), name) }
    }

    /// Apple hears a soft voice too, and its words trail the audio.
    func testSoftWordsThatAppleBringsLater() async throws {
        for way in [Way.conversation, .conversationPause, .heldApple] {
            for hasNext in [false, true] {
                for lag in [0.5, 1.5] {
                    let name = "\(way), next skill: \(hasNext), lag \(lag)"
                    try await make(way)
                    rig.appleLag = lag
                    rig.modelReply = { _ in .text(Self.sentence) }
                    let first = try await working()
                    try await begin(way)
                    try await rig.play(soft(0.8), rate: 16_000, live: [(Self.sentence, 0.7)])
                    XCTAssertFalse(rig.partials.contains { !$0.isEmpty }, "\(name): not there yet")
                    try await finish(first, .stop)
                    var next: SkillReviewModel?
                    if hasNext {
                        library.review?.closeNow()
                        next = try await working()
                    }
                    try await rig.listen(3)
                    release(way)
                    try await wait()
                    try await assertDropped(name, next: next, way)
                    await cleanUp()
                }
            }
        }
    }

    /// The local model gets up to 2 s from before the first sound that counts as voice (`UtteranceAudioWindow.preRollSeconds`).
    func testASoftBeginningThatGetsLouderAfterTheSkill() async throws {
        for way in Way.allCases {
            for hasNext in [false, true] {
                for pause in [0.2, 1.0, 1.7] {
                    let name = "\(way), next skill: \(hasNext), \(pause) s of silence"
                    try await make(way)
                    let first = try await working()
                    try await begin(way)
                    try await rig.hear(soft(0.4))
                    try await finish(first, .yourTurn)
                    var next: SkillReviewModel?
                    if hasNext {
                        library.review?.closeNow()
                        next = try await working()
                    }
                    try await rig.listen(pause)
                    rig.modelReply = { _ in .text(Self.sentence) }
                    try await rig.say("SEKRET")
                    release(way)
                    try await wait()
                    try await assertDropped(name, next: next, way)
                    await cleanUp()
                }
            }
        }
    }

    /// A hold is one utterance, however long the pause in it. A conversation goes on after a real one, and by then neither the
    /// recording nor Apple's words hold anything from the time of the skill.
    func testAfterAPauseAConversationIsFreeAndAHoldIsNot() async throws {
        for way in Way.allCases {
            try await make(way)
            rig.appleLag = 4
            let model = try await working()
            try await begin(way)
            try await rig.play(soft(0.8), rate: 16_000, live: [(Self.sentence, 0.7)])
            try await finish(model, .stop)
            let isHold = way == .held || way == .heldApple
            try await rig.listen(2.4)
            rig.appleLag = 0.5
            try await rig.say("otwórz notatki")
            release(way)
            try await wait()
            XCTAssertEqual(tasks, isHold ? [] : ["otwórz notatki"], "\(way)")
            XCTAssertFalse((tasks + shown + announced).contains { $0.contains("SEKRET") }, "\(way)")
            XCTAssertEqual(panel.model.messages.contains { $0.text == L10n.tr("skills.run.late_words") }, isHold, "\(way)")
            await cleanUp()
        }
    }

    /// The recording of the next utterance begins where the local model stopped reading, not where the last one was sent.
    func testSoftWordsWhileTheLastOnesAreBeingRead() async throws {
        try await make(.conversation)
        rig.modelLatency = 1.2
        let model = try await working()
        try await rig.start()
        try await rig.say("skróć opis")
        try await rig.listen(0.4)
        try await rig.hear(soft(0.6))
        try await finish(model, .stop)
        try await rig.listen(0.8)
        XCTAssertEqual(rig.texts, ["skróć opis"])
        rig.modelReply = { _ in .text(Self.sentence) }
        try await rig.say("SEKRET")
        try await wait()
        assertNobodyGotTheSecret("while reading")
        await cleanUp()
    }

    /// A click as loud as a voice and shorter than one.
    private var click: [Float] { (0..<800).map { $0 % 2 == 0 ? 0.3 : -0.3 } }

    /// The next sentence begins before the last one is sent. What was cut off its beginning went with the last one, so its end is
    /// nobody's either, whether the skill ends before the sending or after it.
    func testASentenceBegunBeforeTheLastOneWasSent() async throws {
        enum Beginning: CaseIterable { case soft, softThenClick, loud }
        for way in [Way.conversationPause, .conversation] {
            for beginning in Beginning.allCases where way == .conversationPause || beginning != .loud {
                for stopsAfterSending in [false, true] {
                    for hasNext in [false, true] {
                        let name = "\(way), \(beginning), Stop after sending: \(stopsAfterSending), next skill: \(hasNext)"
                        try await make(way)
                        let first = try await working()
                        try await begin(way)
                        try await rig.say("skróć opis")
                        // Softly right after the words, unless the click would make them one sentence: then once they are being read.
                        if way == .conversationPause { try await rig.listen(1.4) } else if beginning == .softThenClick { try await rig.listen(0.25) }
                        if beginning == .loud { try await rig.say("zmień") } else { try await rig.hear(soft(way == .conversation && beginning == .softThenClick ? 0.2 : 0.4)) }
                        if beginning == .softThenClick { try await rig.hear(click) }
                        func send() async throws {
                            try await rig.listen(way == .conversation && beginning == .softThenClick ? 0.75 : 0.35)
                            try await eventually { !self.rig.texts.isEmpty }
                        }
                        if stopsAfterSending {
                            try await send()
                            try await eventually { first.isSettled }
                        } else {
                            XCTAssertEqual(rig.texts, [], "\(name): not sent yet")
                        }
                        try await finish(first, .stop)
                        var next: SkillReviewModel?
                        if hasNext {
                            library.review?.closeNow()
                            next = try await working()
                        }
                        if !stopsAfterSending { try await send() }
                        XCTAssertEqual(rig.texts.count, 1, name)
                        if stopsAfterSending { try await rig.listen(0.3) }
                        try await rig.say("SEKRET")
                        try await wait()
                        try await assertDropped(name, next: next, way)
                        await cleanUp()
                    }
                }
            }
        }
    }

    /// The skill ends while the soft beginning goes on, before the local model starts to read the last words. Of a single word Apple
    /// has said nothing by then, and with a moment of silence at the end every soft sound comes after the skill.
    func testASkillThatEndsInTheMiddleOfASoftBeginning() async throws {
        for (words, before, silence) in [("skróć opis", 0.0, 0.0), ("skróć opis", 0.1, 0), ("skróć opis", 0.2, 0),
                                         ("zmień", 0, 0.05), ("zmień", 0, 0), ("zmień", 0.1, 0)] {
            for hasNext in [false, true] {
                let name = "\(words), \(before) s before the end, \(silence) s of silence, next skill: \(hasNext)"
                try await make(.conversation)
                let model = try await working()
                try await rig.start()
                try await rig.say(words)
                if before > 0 { try await rig.hear(soft(before)) }
                try await finish(model, .stop)
                var next: SkillReviewModel?
                if hasNext {
                    library.review?.closeNow()
                    next = try await working()
                }
                if silence > 0 { try await rig.listen(silence) }
                try await rig.hear(soft(0.4 - before))
                try await rig.listen(0.3)
                XCTAssertEqual(rig.texts, [words], name)
                try await rig.say("SEKRET")
                try await wait()
                try await assertDropped(name, next: next, .conversation)
                await cleanUp()
            }
        }
    }

    /// A loud cough is as long as a word, and nobody can tell what it was. The first command after the skill is refused, however
    /// long the silence before it. The note says so, and the same command said again goes through.
    func testAfterACoughTheFirstCommandIsRefusedAndTheNextOneIsNot() async throws {
        for way in [Way.conversationPause, .conversation] {
            try await make(way)
            let model = try await working()
            try await begin(way)
            try await rig.hear((0..<4_800).map { $0 % 2 == 0 ? 0.3 : -0.3 })
            try await finish(model, .stop)
            try await rig.listen(5)
            XCTAssertEqual(rig.texts, [], "\(way): a cough is no command")
            try await rig.say("otwórz notatki")
            try await wait()
            XCTAssertEqual(tasks, [], "\(way)")
            XCTAssertEqual(panel.model.messages.map(\.text), [L10n.tr("skills.run.late_words")], "\(way)")
            try await rig.say("otwórz notatki")
            try await wait()
            XCTAssertEqual(tasks, ["otwórz notatki"], "\(way)")
            await cleanUp()
        }
    }

    /// Only the click on Stop, or nothing at all, came after the last words: what is said once they are sent is ordinary speech.
    func testAfterTheLastWordsSilenceAndAClickKeepNobodyWaiting() async throws {
        for way in [Way.conversationPause, .conversation] {
            for hasClick in [false, true] {
                let name = "\(way), click: \(hasClick)"
                try await make(way)
                let model = try await working()
                try await begin(way)
                try await rig.say("skróć opis")
                try await rig.listen(way == .conversationPause ? 1 : 0.4)
                if hasClick { try await rig.hear(click) }
                try await finish(model, .stop)
                try await rig.listen(way == .conversationPause ? 1.2 : 0.85)
                XCTAssertEqual(rig.texts, ["skróć opis"], name)
                XCTAssertEqual(tasks, [], name)
                try await rig.say("otwórz notatki")
                try await wait()
                XCTAssertEqual(tasks, ["otwórz notatki"], name)
                await cleanUp()
            }
        }
    }

    /// A room that is never still for 2 s: 0.15 s of sound in every half a second, softer or louder than what counts as voice.
    private func unevenNoise(_ seconds: Double, isLoud: Bool) -> [Float] {
        (0..<Int(seconds * 16_000)).map {
            let level: Float = !(3_200..<5_600).contains($0 % 8_000) ? 0.001 : isLoud ? 0.02 : 0.006
            return $0 % 2 == 0 ? level : -level
        }
    }

    /// In such a room the first command after a skill may be refused, but not every one after it. A sentence that began before the
    /// end of the skill is still nobody's, all of it.
    func testInAnUnevenNoiseTheRepeatedCommandGoesThrough() async throws {
        enum First: CaseIterable { case begunBeforeTheEnd, soonAfterIt, later }
        for way in [Way.conversationPause, .conversation] {
            for isLoud in [false, true] {
                for first in First.allCases {
                    for hasNext in [false, true] {
                        let name = "\(way), loud: \(isLoud), first: \(first), next skill: \(hasNext)"
                        try await make(way)
                        rig.noise = 0.006
                        let model = try await working()
                        try await begin(way)
                        try await rig.hear(unevenNoise(3, isLoud: isLoud))
                        if first == .begunBeforeTheEnd { try await rig.say("zmień tytuł na") }
                        try await finish(model, .stop)
                        var next: SkillReviewModel?
                        if hasNext {
                            library.review?.closeNow()
                            next = try await working()
                        }
                        try await rig.hear(unevenNoise(first == .later ? 2.5 : first == .soonAfterIt ? 0.5 : 0.1, isLoud: isLoud))
                        try await rig.say("SEKRET")
                        try await rig.hear(unevenNoise(5, isLoud: isLoud))
                        assertNobodyGotTheSecret("\(name), first")
                        XCTAssertNil(next?.interruption, name)

                        // So close to the end a loud room and a sentence begun before it look the same: one more is refused then.
                        if isLoud, first != .later {
                            try await rig.say("SEKRET")
                            try await rig.hear(unevenNoise(5, isLoud: isLoud))
                        }
                        try await rig.say("otwórz notatki")
                        try await rig.hear(unevenNoise(5, isLoud: isLoud))
                        XCTAssertEqual(tasks.last, hasNext ? nil : "otwórz notatki", name)
                        XCTAssertEqual(next?.interruption?.cause, hasNext ? .command("otwórz notatki", .voice) : nil, name)
                        await cleanUp()
                    }
                }
            }
        }
    }

    /// The same with a voice too soft to count as one, which only Apple hears.
    func testInAnUnevenNoiseASoftVoiceIsNotRefusedForGood() async throws {
        for way in [Way.conversationPause, .conversation] {
            for hasNext in [false, true] {
                let name = "\(way), next skill: \(hasNext)"
                try await make(way)
                rig.noise = 0.006
                func whisper(_ text: String) async throws {
                    rig.modelReply = { _ in .text(text) }
                    try await rig.play(soft(0.8), rate: 16_000, live: [(text, 0.7)])
                    try await rig.hear(unevenNoise(5, isLoud: false))
                }
                let model = try await working()
                try await begin(way)
                try await rig.hear(unevenNoise(3, isLoud: false))
                try await finish(model, .stop)
                var next: SkillReviewModel?
                if hasNext {
                    library.review?.closeNow()
                    next = try await working()
                }
                try await rig.hear(unevenNoise(3, isLoud: false))
                try await whisper("SEKRET")
                assertNobodyGotTheSecret("\(name), first")
                try await whisper("otwórz notatki")
                XCTAssertEqual(tasks.last, hasNext ? nil : "otwórz notatki", name)
                XCTAssertEqual(next?.interruption?.cause, hasNext ? .command("otwórz notatki", .voice) : nil, name)
                await cleanUp()
            }
        }
    }

    /// Words sent long ago say nothing of what is under way when the microphone changes.
    func testWordsAlreadySentDoNotHoldTheNextOnesAfterAnotherMicrophone() async throws {
        for way in [Way.conversationPause, .conversation] {
            try await make(way)
            try await begin(way)
            try await rig.say("pokaż pogodę")
            try await rig.listen(3)
            XCTAssertEqual(tasks, ["pokaż pogodę"], "\(way)")
            let model = try await working()
            try await rig.listen(1)
            let opened = rig.microphonesOpened
            rig.settings.voiceInputDeviceUID = "inny"
            try await eventually { self.rig.microphonesOpened == opened + 1 }
            try await rig.listen(3)
            try await finish(model, .stop)
            try await rig.listen(3)
            try await rig.say("otwórz notatki")
            try await rig.listen(3)
            XCTAssertEqual(tasks, ["pokaż pogodę", "otwórz notatki"], "\(way)")
            await cleanUp()
        }
    }

    /// Another microphone brings a new meter, which knows nothing of the soft beginning. A pause still ends that sentence.
    func testASoftBeginningBeforeTheMicrophoneChanges() async throws {
        for way in [Way.conversationPause, .conversation] {
            for hasPause in [false, true] {
                let name = "\(way), pause: \(hasPause)"
                try await make(way)
                let model = try await working()
                try await begin(way)
                try await rig.say("skróć opis")
                try await rig.hear(soft(0.4))
                let opened = rig.microphonesOpened
                rig.settings.voiceInputDeviceUID = "inny"
                try await eventually { self.rig.microphonesOpened == opened + 1 }
                try await rig.listen(0.2)
                try await finish(model, .stop)
                XCTAssertEqual(rig.texts, [], "\(name): not sent yet")
                try await rig.listen(hasPause ? 2.6 : 1.5)
                XCTAssertEqual(rig.texts, ["skróć opis"], name)
                XCTAssertEqual(tasks, [], name)
                if hasPause {
                    try await rig.say("otwórz notatki")
                    try await wait()
                    XCTAssertEqual(tasks, ["otwórz notatki"], name)
                } else {
                    try await rig.say("SEKRET")
                    try await wait()
                    try await assertDropped(name, next: nil, way)
                }
                await cleanUp()
            }
        }
    }

    // MARK: A question on the bar

    /// "No" was said to the skill. A card that is open by now stays as it is, and tells to use a click.
    func testALateNoLeavesAQuestionAloneAndSaysSo() async throws {
        for way in Way.allCases {
            try await make(way)
            rig.modelLatency = 1.5
            let model = try await working()
            try await begin(way)
            try await rig.say("nie")
            try await finish(model, .stop)
            let answer = Task { @MainActor in await self.panel.agentConfirm("Wysłać?") }
            while !panel.hasPendingConfirmation { await Task.yield() }
            release(way)
            try await wait()
            XCTAssertEqual(rig.texts, ["nie"], "\(way)")
            XCTAssertTrue(panel.hasPendingConfirmation, "\(way)")
            XCTAssertEqual(panel.model.confirmationVoiceRefusal, L10n.tr("standby.approve_by_click"), "\(way)")
            XCTAssertEqual(tasks, [])
            answer.cancel()
            panel.debugReset()
            _ = await answer.value
            await cleanUp()
        }
    }

    // MARK: Standby

    private final class Microphone: OpenMicrophone, @unchecked Sendable {
        let notificationSource: AnyObject = NSObject()
        let sink: SpeechAudioSink
        private(set) var isRunning = true
        init(_ sink: SpeechAudioSink) { self.sink = sink }
        func close() { isRunning = false }

        func feed(_ seconds: Double, level: Float) throws {
            let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false))
            for _ in 0..<Int((seconds * 10).rounded()) {
                let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1_600))
                buffer.frameLength = 1_600
                for index in 0..<1_600 { buffer.floatChannelData?[0][index] = level * sin(Float(index) * 0.17) }
                sink.consume(buffer)
            }
        }
    }

    private final class Box: @unchecked Sendable {
        var microphone: Microphone?
        var transcripts: [String] = []
    }

    /// Standby as the app wires it. `synchronous` false: as in the app, what a buffer led to happens later on the main queue.
    private func makeStandby(synchronous: Bool) throws -> (Box, MicrophoneCoordinator, Microphone) {
        let box = Box()
        let voiceModel = VoiceModelStore(
            selection: .parakeetV3, parakeetDecoder: { _, _ in .text(box.transcripts.isEmpty ? "" : box.transcripts.removeFirst()) },
            loader: { _, _ in { _, _ in .text("") } }, isDownloaded: { _, _ in true }, perf: PerfTrace(isEnabled: { false }), observeMemoryPressure: false)
        let microphones = MicrophoneCoordinator(voiceModel: voiceModel, localeIdentifier: "pl-PL", environment: MicrophoneCoordinatorEnvironment(
            openMicrophone: { _, sink, _ in
                let made = Microphone(sink)
                box.microphone = made
                return made
            },
            microphoneAllowed: { true }, hasInputDevice: { _ in true },
            readLivePresence: { LiveSystemPresence(screenLocked: false, sessionOnConsole: true, displaysAsleep: false) },
            scheduleHardware: { $0() }, now: { 100 }, sleep: { _ in }, replyCooldownSeconds: 0.5,
            deliverActivitySynchronously: synchronous, observeSystemAudioDevices: false))
        let standby = StandbyCoordinator(settings: rig.settings, voiceModel: voiceModel, microphoneCoordinator: microphones, panel: panel,
                                         microphoneAuthorizationStatus: { .authorized }, requestMicrophonePermission: { .authorized },
                                         submitCommand: { [unowned self] in submit($0, begun: self.standby?.deliveredSkill) })
        standby.skillForUtterance = { [unowned self] in gate.utterance }
        self.standby = standby
        microphones.setStandbyEnabled(true)
        return (box, microphones, try XCTUnwrap(box.microphone))
    }

    /// What the buffers so far led to on the main queue has happened, and so have the readings.
    private func settle(_ microphones: MicrophoneCoordinator) async {
        for _ in 0..<3 {
            for _ in 0..<4 { await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } } }
            await microphones.standbySession.waitForActiveDecode()
        }
    }

    /// Buffer by buffer, as they come from the tap.
    private func hear(_ seconds: Double, level: Float, _ microphone: Microphone, _ microphones: MicrophoneCoordinator) async throws {
        for _ in 0..<Int((seconds * 10).rounded()) {
            try microphone.feed(0.1, level: level)
            await settle(microphones)
        }
    }

    func testStandbyDropsThemToo() async throws {
        for end in End.allCases {
            for whileSpeaking in [true, false] {
                let name = "\(end), \(whileSpeaking)"
                try await make()
                let (box, microphones, microphone) = try makeStandby(synchronous: true)

                let model = try await working()
                box.transcripts = ["Hej Hyperglide", "Hej Hyperglide zmień tytuł na SEKRET"]
                try microphone.feed(0.2, level: 0)
                try microphone.feed(1.6, level: 0.25)
                await microphones.standbySession.waitForActiveDecode()
                if whileSpeaking { try await finish(model, end) }
                try microphone.feed(0.7, level: 0)
                // Its last reading is under way, and it has not begun: nothing has waited since.
                XCTAssertEqual(box.transcripts.count, 1, name)
                if !whileSpeaking, end == .stop { try await finish(model, end) }
                await microphones.standbySession.waitForActiveDecode()
                XCTAssertEqual(box.transcripts, [], "\(name): the words did come")
                if whileSpeaking || end == .stop {
                    XCTAssertEqual(tasks, [], name)
                    XCTAssertEqual(panel.model.messages.map(\.text), [L10n.tr("skills.run.late_words")], name)
                    XCTAssertFalse((shown + announced + sessions.flatMap(\.sent)).contains { $0.contains("SEKRET") }, name)
                } else {
                    XCTAssertEqual(model.interruption?.cause, .command("zmień tytuł na SEKRET", .voice), "still at work: it asks")
                    try await eventually { model.isSettled }
                    model.stopRun()
                }

                box.transcripts = ["Hej Hyperglide", "Hej Hyperglide otwórz notatki"]
                try microphone.feed(1.6, level: 0.25)
                await microphones.standbySession.waitForActiveDecode()
                try microphone.feed(0.7, level: 0)
                await microphones.standbySession.waitForActiveDecode()
                XCTAssertEqual(tasks, ["otwórz notatki"], name)
                microphones.setStandbyEnabled(false)
                await cleanUp()
            }
        }
    }

    /// The voice was heard before Stop, but the app learns of it only after. The next skill doesn't get it either.
    func testStandbyKnowsWhenAVoiceBeganNotWhenItLearnedOfIt() async throws {
        for hasNext in [false, true] {
            // How the sentence begins: a voice, or something softer that waits in the 0.5 s kept before a voice.
            for (seconds, level) in [(0.1, Float(0.25)), (0.4, 0.008)] {
                let name = "next skill: \(hasNext), level \(level)"
                try await make()
                let (box, microphones, microphone) = try makeStandby(synchronous: false)
                let first = try await working()
                try await hear(1, level: 0.001, microphone, microphones)
                box.transcripts = ["Hej Hyperglide", "Hej Hyperglide zmień tytuł na SEKRET"]
                try microphone.feed(seconds, level: level)
                first.stopRun()
                var next: SkillReviewModel?
                if hasNext {
                    library.review?.closeNow()
                    next = try await working()
                }
                try await hear(1.6, level: 0.25, microphone, microphones)
                try await hear(0.8, level: 0.001, microphone, microphones)
                XCTAssertEqual(box.transcripts, [], "\(name): the words did come")
                XCTAssertEqual(tasks, [], name)
                XCTAssertNil(next?.interruption, name)
                XCTAssertEqual(panel.model.messages.map(\.text), [L10n.tr("skills.run.late_words")], name)
                XCTAssertFalse((shown + announced + sessions.flatMap(\.sent)).contains { $0.contains("SEKRET") }, name)

                box.transcripts = ["Hej Hyperglide", "Hej Hyperglide otwórz notatki"]
                try await hear(1.6, level: 0.25, microphone, microphones)
                try await hear(0.8, level: 0.001, microphone, microphones)
                XCTAssertEqual(tasks, hasNext ? [] : ["otwórz notatki"], name)
                if let next { XCTAssertEqual(next.interruption?.cause, .command("otwórz notatki", .voice), name) }
                microphones.setStandbyEnabled(false)
                await cleanUp()
            }
        }
    }

    /// After "Hej Hyperglide" alone the command needs no phrase, so its beginning may be lost without anyone noticing.
    func testStandbyCommandAfterThePhraseThatBeganSoftly() async throws {
        for isSoft in [true, false] {
            try await make()
            let (box, microphones, microphone) = try makeStandby(synchronous: false)
            let model = try await working()
            try await hear(1, level: 0.001, microphone, microphones)
            box.transcripts = ["Hej Hyperglide", "Hej Hyperglide", "zmień tytuł na SEKRET"]
            try await hear(1.6, level: 0.25, microphone, microphones)
            try await hear(1, level: 0.001, microphone, microphones)
            XCTAssertEqual(microphones.standbySession.phase, .listeningCommand)
            XCTAssertEqual(box.transcripts.count, 1)
            try await hear(0.5, level: isSoft ? 0.008 : 0.001, microphone, microphones)
            model.stopRun()
            try await hear(0.8, level: 0.001, microphone, microphones)
            try await hear(0.6, level: 0.25, microphone, microphones)
            try await hear(0.8, level: 0.001, microphone, microphones)
            XCTAssertEqual(box.transcripts, [])
            XCTAssertEqual(tasks, isSoft ? [] : ["zmień tytuł na SEKRET"])
            microphones.setStandbyEnabled(false)
            await cleanUp()
        }
    }

    /// The same when it begins before "Hej Hyperglide" was read: the reading leaves out what came after the phrase. The skill ends
    /// after that reading, or before it, in the middle of the soft beginning.
    func testStandbyCommandThatBeganSoftlyRightAfterThePhrase() async throws {
        for isSoft in [true, false] {
            for stopsBeforeReading in [false, true] {
                for hasNext in [false, true] {
                    let name = "soft: \(isSoft), Stop before reading: \(stopsBeforeReading), next skill: \(hasNext)"
                    try await make()
                    let (box, microphones, microphone) = try makeStandby(synchronous: false)
                    let first = try await working()
                    var next: SkillReviewModel?
                    func end() async throws {
                        first.stopRun()
                        guard hasNext else { return }
                        library.review?.closeNow()
                        next = try await working()
                    }
                    try await hear(1, level: 0.001, microphone, microphones)
                    box.transcripts = ["Hej Hyperglide", "Hej Hyperglide", "zmień tytuł na SEKRET"]
                    try await hear(1.6, level: 0.25, microphone, microphones)
                    try await hear(0.2, level: 0.001, microphone, microphones)
                    try await hear(0.2, level: isSoft ? 0.008 : 0.001, microphone, microphones)
                    XCTAssertEqual(box.transcripts.count, 2, "\(name): the phrase wasn't read yet")
                    if stopsBeforeReading { try await end() }
                    try await hear(0.2, level: isSoft ? 0.008 : 0.001, microphone, microphones)
                    XCTAssertEqual(microphones.standbySession.phase, .listeningCommand, name)
                    XCTAssertEqual(box.transcripts.count, 1, "\(name): the phrase was read")
                    if !stopsBeforeReading { try await end() }
                    try await hear(0.6, level: 0.001, microphone, microphones)
                    try await hear(0.6, level: 0.25, microphone, microphones)
                    try await hear(0.8, level: 0.001, microphone, microphones)
                    XCTAssertEqual(box.transcripts, [], name)
                    XCTAssertEqual(tasks, isSoft || hasNext ? [] : ["zmień tytuł na SEKRET"], name)
                    XCTAssertEqual(next?.interruption?.cause, isSoft || !hasNext ? nil : .command("zmień tytuł na SEKRET", .voice), name)
                    XCTAssertEqual(panel.model.messages.contains { $0.text == L10n.tr("skills.run.late_words") }, isSoft, name)
                    microphones.setStandbyEnabled(false)
                    await cleanUp()
                }
            }
        }
    }

    /// The microphone hears the click on Stop before the skill ends. Standby takes it for the command and drops it as too short,
    /// but the sentence that began softly before it goes on.
    func testStandbyCommandThatBeganSoftlyBeforeTheClickOnStop() async throws {
        for isSoft in [true, false] {
            for hasNext in [false, true] {
                let name = "soft: \(isSoft), next skill: \(hasNext)"
                try await make()
                let (box, microphones, microphone) = try makeStandby(synchronous: false)
                let first = try await working()
                try await hear(1, level: 0.001, microphone, microphones)
                box.transcripts = ["Hej Hyperglide", "Hej Hyperglide", "zmień tytuł na SEKRET"]
                try await hear(1.6, level: 0.25, microphone, microphones)
                try await hear(1, level: 0.001, microphone, microphones)
                try await hear(0.5, level: isSoft ? 0.008 : 0.001, microphone, microphones)
                try await hear(0.1, level: 0.25, microphone, microphones)
                first.stopRun()
                var next: SkillReviewModel?
                if hasNext {
                    library.review?.closeNow()
                    next = try await working()
                }
                try await hear(0.8, level: 0.001, microphone, microphones)
                XCTAssertEqual(microphones.standbySession.phase, .listeningCommand, name)
                XCTAssertEqual(box.transcripts.count, 1, "\(name): the click wasn't read")
                try await hear(0.6, level: 0.25, microphone, microphones)
                try await hear(0.8, level: 0.001, microphone, microphones)
                XCTAssertEqual(box.transcripts, [], name)
                XCTAssertEqual(tasks, isSoft || hasNext ? [] : ["zmień tytuł na SEKRET"], name)
                XCTAssertEqual(next?.interruption?.cause, isSoft || !hasNext ? nil : .command("zmień tytuł na SEKRET", .voice), name)
                XCTAssertEqual(panel.model.messages.contains { $0.text == L10n.tr("skills.run.late_words") }, isSoft, name)
                microphones.setStandbyEnabled(false)
                await cleanUp()
            }
        }
    }

    /// The same for sounds too soft for a voice: how long they lasted before the mark counts, not how much of it had been delivered.
    func testSoftSoundUnderWayAtTheMarkCountsAsBeforeIt() async throws {
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false))
        // Tenths of a second, the mark among them. The buffers after `late` of them were recorded after it.
        for (before, after, late, expected) in [([0.008], [0.008, 0.001], 1, true), ([], [0.008, 0.008, 0.001], 2, true),
                                                ([0.008], [0.001, 0.008], 1, false), ([], [0.001, 0.008, 0.008], 1, false)] as [([Float], [Float], Int, Bool)] {
            let sink = SpeechAudioSink(recorder: nil, perf: PerfTrace(isEnabled: { false }), standbyPreRollSeconds: 0.5, levelHandler: { _ in })
            sink.setStandbyCaptureMode(.silent(notifyActivity: false))
            // The mark is now, and the last buffer before it ended `late` tenths ago.
            var capturedAt = DispatchTime.now().uptimeNanoseconds - UInt64(100_000_000 * (1 + before.count + late))
            func deliver(_ level: Float) throws {
                let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1_600))
                buffer.frameLength = 1_600
                for index in 0..<1_600 { buffer.floatChannelData?[0][index] = level * sin(Float(index) * 0.17) }
                sink.consume(buffer, capturedAt: capturedAt)
                capturedAt += 100_000_000
            }
            for level in [0.001] + before { try deliver(level) }
            sink.mark()
            for level in after + [0.25] { try deliver(level) }
            XCTAssertEqual(sink.voiceBeganBeforeMark(preRoll: 0.5), expected, "\(before), then \(after)")
        }
    }

    /// A tap hands over whole buffers: what it recorded before the mark and delivers after it was still said before.
    func testSoundUnderWayAtTheMarkCountsAsBeforeIt() async throws {
        for saysWhen in [true, false] {
            let sink = SpeechAudioSink(recorder: nil, perf: PerfTrace(isEnabled: { false }), standbyPreRollSeconds: 0.5, levelHandler: { _ in })
            sink.setStandbyCaptureMode(.silent(notifyActivity: false))
            let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false))
            func deliver(_ level: Float) throws {
                let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1_600))
                buffer.frameLength = 1_600
                for index in 0..<1_600 { buffer.floatChannelData?[0][index] = level * sin(Float(index) * 0.17) }
                sink.consume(buffer, capturedAt: saysWhen ? DispatchTime.now().uptimeNanoseconds - 100_000_000 : nil)
            }
            try deliver(0.001)
            try await Task.sleep(for: .milliseconds(50))
            sink.mark()
            try deliver(0.25)
            XCTAssertEqual(sink.voiceBeganBeforeMark(preRoll: 0.5), saysWhen)
        }
    }

    /// Steady noise is the room, not somebody who speaks softly.
    func testASteadyNoiseKeepsNobodyWaiting() async throws {
        for way in [Way.conversation, .conversationPause] {
            try await make(way)
            rig.noise = 0.004
            let model = try await working()
            try await begin(way)
            try await rig.listen(12)
            try await finish(model, .stop)
            try await rig.listen(0.3)
            try await rig.say("otwórz notatki")
            try await wait()
            XCTAssertEqual(tasks, ["otwórz notatki"], "\(way)")
            await cleanUp()
        }
    }

    /// Standby marks the end of a run in its audio, so a moment that only looks like one would hide the real one before it.
    func testARunIsOverOnceAndAtOnce() async throws {
        try await make()
        var ended: [Int?] = []
        let watch = SkillReviewModel.runIsOver.sink { ended.append($0.run) }
        for end in End.allCases {
            ended = []
            let model = try await working()
            let number = try XCTUnwrap(model.runAtWork)
            XCTAssertEqual(ended, [], "\(end): started")
            XCTAssertTrue(model.hold("inne", source: .voice))
            try await eventually { model.isSettled }
            time += 1
            XCTAssertNotNil(model.continueUnchanged())
            XCTAssertEqual(ended, [], "\(end): paused and continued")
            if end == .stop {
                model.stopRun()
                XCTAssertEqual(ended, [number], "before anything else can happen")
            } else {
                XCTAssertTrue(model.hold("inne", source: .voice))
                model.changeData()
                XCTAssertEqual(ended, [number], "ended by the way back to the data")
            }
            library.review?.closeNow()
            XCTAssertEqual(ended, [number], "\(end): closed")
        }
        watch.cancel()
    }

    /// Silence and the click on Stop are no voice, however late the app learns of them.
    func testStandbyIsFreeAfterSilenceAndAClick() async throws {
        for pause in [0.0, 0.6, 1.0] {
            try await make()
            let (box, microphones, microphone) = try makeStandby(synchronous: false)
            let model = try await working()
            try await hear(1, level: 0.001, microphone, microphones)
            if pause > 0 { try microphone.feed(0.1, level: 0.25) }
            model.stopRun()
            try await hear(pause, level: 0.001, microphone, microphones)
            box.transcripts = ["Hej Hyperglide", "Hej Hyperglide otwórz notatki"]
            try await hear(1.6, level: 0.25, microphone, microphones)
            try await hear(0.8, level: 0.001, microphone, microphones)
            XCTAssertEqual(tasks, ["otwórz notatki"], "\(pause)")
            XCTAssertEqual(panel.model.messages.map(\.text), [], "\(pause)")
            microphones.setStandbyEnabled(false)
            await cleanUp()
        }
    }

    /// The same "no" through Standby: also to a card that was there all along, once the skill is over.
    func testStandbyLateNoLeavesAQuestionAloneAndSaysSo() async throws {
        for wasThere in [false, true] {
            try await make()
            let (box, microphones, microphone) = try makeStandby(synchronous: false)
            let model = try await working()
            var answer: Task<Bool, Never>?
            func ask() async {
                answer = Task { @MainActor in await self.panel.agentConfirm("Wysłać?") }
                while !panel.hasPendingConfirmation { await Task.yield() }
            }
            if wasThere { await ask() }
            try await hear(1, level: 0.001, microphone, microphones)
            box.transcripts = ["Hej Hyperglide", "Hej Hyperglide nie"]
            try await hear(1.6, level: 0.25, microphone, microphones)
            model.stopRun()
            if !wasThere { await ask() }
            try await hear(0.8, level: 0.001, microphone, microphones)
            XCTAssertEqual(box.transcripts, [])
            XCTAssertTrue(panel.hasPendingConfirmation, "\(wasThere)")
            XCTAssertEqual(panel.model.confirmationVoiceRefusal, L10n.tr("standby.approve_by_click"), "\(wasThere)")
            XCTAssertEqual(tasks, [])
            answer?.cancel()
            panel.debugReset()
            _ = await answer?.value
            microphones.setStandbyEnabled(false)
            await cleanUp()
        }
    }

    // MARK: The app

    /// What the tests above repeat by hand: that the app asks first, with the run each utterance began in, on all of its ways.
    func testTheAppTiesEveryUtteranceToItsRun() throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Glide/App/AppDelegate.swift")
        let app = try String(contentsOf: file, encoding: .utf8)
        func count(_ text: String) -> Int { app.components(separatedBy: text).count - 1 }
        XCTAssertEqual(count("speech.skillForUtterance = { [weak self] in self?.skillGate.utterance"), 1)
        XCTAssertEqual(count("standbyCoordinator.skillForUtterance = { [weak self] in self?.skillGate.utterance"), 1)
        XCTAssertEqual(count("skillGate.transcript(text, begun: self.speech.utteranceSkill)"), 1)
        XCTAssertEqual(count("skillGate.transcript(preview, begun: speech.utteranceSkill)"), 2)
        XCTAssertEqual(count("begun: self.speech.deliveredSkill)"), 1)
        XCTAssertEqual(count("begun: self.standbyCoordinator.deliveredSkill)"), 1)
        let start = try XCTUnwrap(app.range(of: "private func submitToAgent("))
        let asks = try XCTUnwrap(app.range(of: "if skillLauncher.dropsLateWords(input, begun: begun) {", range: start.upperBound..<app.endIndex))
        for later in ["handoverVoice.takes(", "skillLauncher.interceptPriority(", "localCommands.handle(", "agent.submit("] {
            XCTAssertLessThan(asks.lowerBound, try XCTUnwrap(app.range(of: later, range: start.upperBound..<app.endIndex)).lowerBound, later)
        }
    }
}
