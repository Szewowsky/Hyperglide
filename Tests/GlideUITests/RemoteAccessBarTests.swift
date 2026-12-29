import AppKit
import AVFoundation
import Combine
import GlideTestSupport
import SwiftUI
import XCTest
@testable import Glide
@testable import GlideCore

/// Remote access in the open bar. The bar is the app's own, offscreen. Pictures go to `HG_RENDERS`.
@MainActor
final class RemoteAccessBarTests: XCTestCase {
    private var settings: AppSettings!
    private var folder: URL!
    private var bar: CommandPanelController!

    override func setUp() async throws {
        settings = AppSettings(defaults: InMemoryDefaults(), preferredLanguages: ["pl-PL"])
        usePolishInterface()
        let path = ProcessInfo.processInfo.environment["HG_RENDERS"]
        folder = path.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? FileManager.default.temporaryDirectory
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        bar = make(hybrid: false)
    }

    override func tearDown() async throws {
        AccessibleTexts.enable(false)
        bar.hide()
        bar = nil
    }

    private func make(hybrid: Bool) -> CommandPanelController {
        settings.hybridBar = hybrid
        let keys = APIKeyStore(allowsEnvironment: false, environment: { [:] }, address: { _ in nil })
        keys.usesKeychain = false
        return CommandPanelController(settings: settings, offscreen: true, keys: keys, studioMode: GlideStudioMode(defaults: InMemoryDefaults()))
    }

    private func settled() async throws {
        for _ in 0..<400 where !bar.debugLayoutSettled { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(bar.debugLayoutSettled)
    }

    private final class SilentSpeaker: SpeechSynthesizing {
        var isSpeaking = false
        var isPaused = false
        var onDidFinish: ((ObjectIdentifier) -> Void)?
        var onDidCancel: ((ObjectIdentifier) -> Void)?
        func speak(_ utterance: AVSpeechUtterance) { XCTFail("the task spoke") }
        func stopSpeaking(at boundary: AVSpeechBoundary) -> Bool { false }
    }

    func testRemoteReplyIsSilentEvenAfterTheEndAndNeverRetried() async throws {
        settings.speakReplies = true
        let ui = AgentUIFanout(panel: bar, speaker: ReplySpeaker(settings: settings, synthesizer: SilentSpeaker()),
                                isVoiceCaptureActive: { false })
        bar.model.input = "mój szkic"
        var app: String? = "Notatki"
        ui.remoteApp = { app }
        ui.agentTaskStarted("Włącz rozmowę")
        ui.agentPhaseChanged(.acting)
        XCTAssertEqual(bar.model.surface, .working)
        XCTAssertEqual(bar.model.input, "mój szkic")
        ui.agentSaid("Treść")
        bar.model.remoteTask?.state = .yourTurn
        ui.agentPhaseChanged(.idle)
        ui.agentSaid("Pytanie")
        XCTAssertEqual(bar.model.latestReply?.text, "Pytanie")
        ui.agentTaskStarted("Polecenie")
        ui.agentPhaseChanged(.thinking)
        ui.agentError("Błąd")
        bar.model.remoteTask?.state = .error
        ui.agentPhaseChanged(.error("Błąd"))
        XCTAssertNil(bar.model.retryInstruction)
        XCTAssertEqual(bar.model.messages.first?.text, "T3 Code: Polecenie")
        app = nil
        ui.agentTaskStarted("moje")
        XCTAssertEqual(bar.model.messages.map(\.text), ["moje"])
        XCTAssertNil(bar.model.remoteTask)
        XCTAssertEqual(bar.model.input, "mój szkic")
    }

    func testPersonalActivityDropsThePreviousTaskLabelAndAnswer() {
        let ui = AgentUIFanout(panel: bar, speaker: ReplySpeaker(settings: settings, synthesizer: SilentSpeaker()),
                                isVoiceCaptureActive: { false })
        ui.remoteApp = { "Notatki" }
        bar.model.input = "mój szkic"
        func finish(_ state: AgentTaskState) {
            ui.agentTaskStarted("prywatne polecenie")
            ui.agentPhaseChanged(.acting)
            ui.agentSaid("prywatna odpowiedź")
            bar.model.remoteTask?.state = state
            ui.agentPhaseChanged(.idle)
        }
        func check(_ line: UInt = #line) {
            XCTAssertNil(bar.model.remoteTask, line: line)
            XCTAssertFalse(bar.model.messages.contains { $0.text.contains("prywatn") }, line: line)
            XCTAssertFalse(bar.model.headline.text.contains("T3 Code"), line: line)
            let orb = OrbStatus.resolve(.init(ending: .failed, remoteTask: bar.model.remoteTask))
            XCTAssertFalse(orb.text?.contains("T3 Code") == true, line: line)
            XCTAssertEqual(bar.model.input, "mój szkic", line: line)
        }
        finish(.error)
        bar.setClipStatus(.init(stage: .preparing, title: "Astra", detail: "Klip"))
        check()
        bar.showClipResult("Opis klipu", autoShown: false)
        check()
        XCTAssertEqual(bar.model.latestReply?.text, "Opis klipu")
        finish(.done)
        bar.agentError("Błąd mikrofonu")
        check()
        XCTAssertEqual(bar.model.newestError?.text, "Błąd mikrofonu")
        finish(.done)
        bar.setListening(true)
        check()
        bar.setListening(false)
        finish(.error)
        bar.showClipResult("Inny opis", autoShown: false)
        check()
        finish(.done)
        bar.showLocalFeedback("Gotowe", error: false)
        check()
    }

    func testConnectionLossKeepsTaskLabelButDropsConversation() {
        let ui = AgentUIFanout(panel: bar, speaker: ReplySpeaker(settings: settings, synthesizer: SilentSpeaker()),
                                isVoiceCaptureActive: { false })
        ui.remoteApp = { "Notatki" }
        ui.agentTaskStarted("polecenie")
        ui.agentPhaseChanged(.thinking)
        ui.agentSaid("prywatna odpowiedź")
        ui.agentConnectionChanged(unsent: nil)
        XCTAssertTrue(bar.model.messages.isEmpty)
        bar.model.remoteTask?.state = .error
        ui.agentError("Błąd połączenia")
        ui.agentPhaseChanged(.error("Błąd połączenia"))
        XCTAssertEqual(bar.model.remoteTask?.state, .error)
        XCTAssertTrue(bar.model.headline.text.contains("T3 Code"))
        let orb = OrbStatus.resolve(.init(ending: .failed, remoteTask: bar.model.remoteTask))
        XCTAssertTrue(orb.text?.contains("T3 Code") == true)
        XCTAssertNil(bar.model.retryInstruction)
        bar.clearConversation()
        XCTAssertNil(bar.model.remoteTask)
    }

    func testRemoteStatusesAndPictures() async throws {
        for (language, tag) in [(InterfaceLanguage.polish, "pl"), (.english, "en")] {
            for hybrid in [false, true] {
                for state in [AgentTaskState.running, .done, .interrupted, .yourTurn, .error] {
                    let app = tag == "pl" ? "Notatki" : "Notes"
                    let name = "t3-\(state.rawValue)-\(hybrid ? "hybrid" : "classic")-\(tag)"
                    let size = try await measure(hybrid, { bar in
                        AppLocalization.shared.setSelection(language)
                        bar.model.remoteAccess = .init(minutesLeft: 41)
                        bar.show()
                        let ui = AgentUIFanout(panel: bar, speaker: ReplySpeaker(settings: self.settings, synthesizer: SilentSpeaker()),
                                                isVoiceCaptureActive: { false })
                        ui.remoteApp = { app }
                        ui.agentTaskStarted(tag == "pl" ? "Znajdź plan odcinka" : "Find the episode plan")
                        ui.agentPhaseChanged(.acting)
                        bar.model.taskStartedAt = nil
                        if state != .running {
                            bar.model.remoteTask?.state = state
                            ui.agentSaid(tag == "pl" ? "Plan jest w notatce „Nagranie”." : "The plan is in the Recording note.")
                            ui.agentPhaseChanged(.idle)
                            let status = OrbStatus.resolve(.init(ending: .done, remoteTask: bar.model.remoteTask))
                            XCTAssertTrue(status.text?.contains(state == .yourTurn ? app : "T3 Code") == true, name)
                        }
                    }, name)
                    XCTAssertGreaterThan(size.height, 80, name)
                    XCTAssertTrue(bar.model.messages.first?.text.hasPrefix("T3 Code: ") == true)
                }
            }
        }
        usePolishInterface()
    }

    /// Every way the bar can look, apart from the voice, which moves.
    private static let states: [(name: String, enter: @MainActor (CommandPanelController) -> Void)] = [
        ("spoczynek", { $0.show() }),
        ("pisanie", { $0.focusInput() }),
        ("zadanie", { bar in
            bar.show()
            bar.agentTaskStarted("Zadanie")
            bar.agentPhaseChanged(.acting)
            bar.model.taskStartedAt = nil
        }),
        ("odpowiedz", { bar in
            bar.focusInput()
            bar.agentTaskStarted("Pytanie")
            bar.agentPhaseChanged(.thinking)
            bar.agentSaid("Gotowe. Faktura poszła do Anny.")
            bar.agentPhaseChanged(.idle)
        }),
        ("blad", { bar in
            bar.show()
            bar.agentError("Nie udało się połączyć.")
        }),
        ("pytanie", { bar in
            bar.show()
            _ = bar.requestAppleSpeechConsent()
        }),
    ]

    private func measure(_ hybrid: Bool, _ enter: @MainActor (CommandPanelController) -> Void, _ picture: String? = nil) async throws -> CGSize {
        bar.hide()
        bar = make(hybrid: hybrid)
        enter(bar)
        try await settled()
        let info = bar.debugSnapshot(to: folder.appendingPathComponent("\(picture ?? "pasek-roboczy").png"))
        let range = try XCTUnwrap(info.range(of: "contentHeight "), info)
        return CGSize(width: bar.model.width, height: CGFloat(Double(info[range.upperBound...].prefix { $0.isNumber || $0 == "." }) ?? 0))
    }

    /// Written down before the row was there: without remote access the bar is what it was.
    func testWithoutRemoteAccessTheBarIsAsItWas() async throws {
        let sizes: [String: (width: CGFloat, height: CGFloat)] = [
            "spoczynek-klasyczny": (220, 36),
            "pisanie-klasyczny": (520, 84),
            "zadanie-klasyczny": (520, 44),
            "odpowiedz-klasyczny": (520, 77),
            "blad-klasyczny": (520, 116),
            "pytanie-klasyczny": (520, 225),
            "spoczynek-hybrydowy": (220, 36),
            "pisanie-hybrydowy": (474, 100),
            "zadanie-hybrydowy": (288, 44),
            "odpowiedz-hybrydowy": (474, 142),
            "blad-hybrydowy": (520, 116),
            "pytanie-hybrydowy": (520, 225),
        ]
        for hybrid in [false, true] {
            for state in Self.states {
                let name = "\(state.name)-\(hybrid ? "hybrydowy" : "klasyczny")", size = try await measure(hybrid, state.enter, "pasek-bez-\(name)")
                XCTAssertEqual(size.width, sizes[name]?.width, name)
                XCTAssertEqual(size.height, sizes[name]?.height ?? 0, accuracy: 1, name)
                XCTAssertFalse(bar.model.showsAccess, name)
            }
        }
    }

    /// One row more, in every state, at the bottom.
    func testTheRowIsThereInEveryState() async throws {
        for hybrid in [false, true] {
            for state in Self.states + [("sluchanie", { $0.show(); $0.setListening(true) })] {
                let name = "\(state.name)-\(hybrid ? "hybrydowy" : "klasyczny")", without = try await measure(hybrid, state.enter), limit = bar.model.maxCardHeight
                let with = try await measure(hybrid) {
                    $0.model.remoteAccess = .init(minutesLeft: 42)
                    state.enter($0)
                }
                XCTAssertTrue(bar.model.showsAccess, name)
                XCTAssertEqual(with.height, without.height + CommandBarAccessRow.height, accuracy: 1, name)
                XCTAssertEqual(with.width, max(without.width, CommandBarAccessRow.leastWidth), name)
                XCTAssertEqual(bar.model.maxCardHeight, limit - CommandBarAccessRow.height, "the rest leaves room for it: \(name)")
                XCTAssertLessThanOrEqual(with.height, limit, name)
            }
        }
    }

    /// The highest thing the bar shows, on the lowest screen of a Mac: 800 points, of which the menu bar takes 38 and the Dock 64. Whatever
    /// doesn't fit is cut off at the bottom, where the row is.
    func testTheRowStaysUnderALongConversation() async throws {
        let limit = ((800 - 38 - 64) * CommandPanelView.maxHeightFraction).rounded(.down)
        for hybrid in [false, true] {
            _ = try await measure(hybrid, { bar in
                bar.model.remoteAccess = .init(minutesLeft: 42)
                bar.focusInput()
                for turn in 1...8 {
                    bar.agentTaskStarted("Pytanie \(turn)")
                    bar.agentPhaseChanged(.thinking)
                    bar.agentSaid(String(repeating: "Długa odpowiedź, która zajmuje kilka wierszy. ", count: 12))
                    bar.agentPhaseChanged(.idle)
                }
                bar.model.outcome = nil
                bar.model.panelIsKey = true
                bar.model.historyExpanded = true
            }, "pasek-dostep-historia-\(hybrid ? "hybrydowy" : "klasyczny")-pl")
            XCTAssertEqual(bar.model.surface, .conversation)
            // From now on the bar's own window doesn't put the limit of this screen back.
            bar.model.onContentHeightChange = { _ in }
            bar.model.maxCardHeight = limit
            let host = NSHostingView(rootView: CommandPanelView(model: bar.model, meter: bar.meter, pointer: CommandBarPointer()))
            host.frame.size = CGSize(width: bar.model.width, height: limit)
            bar.model.maxCardHeight = 800
            for _ in 0..<4 {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(30))
            }
            XCTAssertLessThan(host.fittingSize.height, 550, "A tall screen must not stretch history beyond its content limit")
            bar.model.maxCardHeight = limit
            for checking in [false, true] {
                bar.model.checkingModelID = checking ? AppSettings.claudeProviderID : nil
                for _ in 0..<4 {
                    host.layoutSubtreeIfNeeded()
                    try await Task.sleep(for: .milliseconds(30))
                }
                let name = "historia-\(hybrid ? "hybrydowy" : "klasyczny")-\(checking ? "model" : "zwykla")"
                XCTAssertEqual(bar.model.maxCardHeight, limit - CommandBarAccessRow.height)
                XCTAssertLessThanOrEqual(host.fittingSize.height, limit, name)
                XCTAssertGreaterThan(host.fittingSize.height, limit - CommandBarAccessRow.height, name)
                if ProcessInfo.processInfo.environment["HG_RENDERS"] != nil {
                    let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                    host.cacheDisplay(in: host.bounds, to: bitmap)
                    try bitmap.representation(using: .png, properties: [:])?.write(to: folder.appendingPathComponent("\(name).png"))
                }
            }
        }
    }

    /// The microphone goes on during a task: the task is over before the bar listens, so its label and words are gone.
    func testListeningDropsTheLabelOfATaskThatWasRunning() async throws {
        bar.model.remoteTask = .init(app: "Notatki", state: .running)
        bar.agentTaskStarted("T3 Code: Polecenie")
        bar.agentPhaseChanged(.acting)
        var isListeningAtTheEnd: Bool?
        // As `RemoteTasks` hears of it.
        let end = bar.model.$isListening.filter { $0 }.sink { [unowned self] _ in
            isListeningAtTheEnd = bar.model.isListening
            bar.agentPhaseChanged(.idle)
        }
        defer { end.cancel() }
        bar.setListening(true)
        XCTAssertEqual(isListeningAtTheEnd, false, "the end comes first")
        XCTAssertNil(bar.model.remoteTask)
        XCTAssertTrue(bar.model.messages.isEmpty)
        XCTAssertTrue(bar.model.isListening)
    }

    func testPicturesInBothLanguages() async throws {
        for (language, tag) in [(InterfaceLanguage.polish, "pl"), (.english, "en")] {
            for hybrid in [false, true] {
                for state in Self.states {
                    AppLocalization.shared.setSelection(language)
                    let name = "pasek-dostep-\(state.name)-\(hybrid ? "hybrydowy" : "klasyczny")-\(tag)"
                    _ = try await measure(hybrid, {
                        AppLocalization.shared.setSelection(language)
                        $0.model.remoteAccess = .init(minutesLeft: state.name == "spoczynek" ? 480 : 42)
                        state.enter($0)
                    }, name)
                }
            }
        }
    }

    /// The button works by itself: the draft, the selection and the field stay with the user.
    func testTurningItOffTouchesNothingTheUserTyped() async throws {
        var offs = 0
        bar.model.onTurnOffAccess = { [unowned self] in
            offs += 1
            bar.model.remoteAccess = nil
        }
        bar.model.remoteAccess = .init(minutesLeft: nil)
        bar.focusInput()
        bar.debugSetInput("niewysłany tekst")
        try await settled()
        let field = try XCTUnwrap(bar.model.textField), window = try XCTUnwrap(field.window)
        window.makeFirstResponder(field)
        let editor = try XCTUnwrap(field.currentEditor())
        editor.selectedRange = NSRange(location: 3, length: 5)
        AccessibleTexts.enable(true)
        _ = AccessibleTexts.all(in: window)
        try await settled()
        let button = try XCTUnwrap(RemoteAccessViewTests.element("Wyłącz zdalny dostęp", in: window))
        XCTAssertTrue(AccessibleTexts.all(in: window).contains("Zdalny dostęp"), "without a time until it is turned off")
        _ = button.perform(NSSelectorFromString("accessibilityPerformPress"))
        XCTAssertEqual(offs, 1)
        try await settled()
        XCTAssertFalse(bar.model.showsAccess)
        XCTAssertTrue(bar.model.textField === field)
        XCTAssertEqual(field.stringValue, "niewysłany tekst")
        XCTAssertEqual(bar.model.input, "niewysłany tekst")
        XCTAssertTrue(field.currentEditor() === editor)
        XCTAssertEqual(editor.selectedRange, NSRange(location: 3, length: 5))
    }

    /// While the shortcut for talking is held the bar is only the wave.
    func testTheWaveStaysAWave() async throws {
        bar.model.remoteAccess = .init(minutesLeft: 42)
        bar.show()
        bar.setListening(true, pushToTalk: true)
        XCTAssertFalse(bar.model.showsAccess)
        bar.setListening(false)
        XCTAssertTrue(bar.model.showsAccess)
    }

    /// After a remote task ends, its answer stays visible in the bar until the next conversation (ticket 14).
    func testFinishedRemoteReplyStaysUntilTheNextConversation() async throws {
        for hybrid in [false, true] {
            for state in [AgentTaskState.done, .yourTurn, .interrupted] {
                bar.hide()
                bar = make(hybrid: hybrid)
                let ui = AgentUIFanout(panel: bar, speaker: ReplySpeaker(settings: settings, synthesizer: SilentSpeaker()),
                                        isVoiceCaptureActive: { false })
                ui.remoteApp = { "Notatki" }
                bar.model.remoteAccess = .init(minutesLeft: 12)
                ui.agentTaskStarted("Znajdź plan")
                ui.agentPhaseChanged(.acting)
                ui.agentSaid("Plan odcinka jest gotowy.")
                bar.model.remoteTask?.state = state
                ui.agentPhaseChanged(.idle)
                // Remote access ends and the finished banner collapses.
                bar.model.remoteAccess = nil
                bar.model.outcome = nil
                bar.hide()
                bar.focusInput()
                try await settled()
                XCTAssertEqual(bar.model.remoteTask?.state, state, "\(hybrid) \(state)")
                XCTAssertEqual(bar.model.surface, .conversation, "\(hybrid) \(state)")
                XCTAssertTrue(bar.model.sheetIsVisible, "\(hybrid) \(state)")
                XCTAssertEqual(bar.model.latestReply?.text, "Plan odcinka jest gotowy.", "\(hybrid) \(state)")
                // Starting the next conversation removes the previous remote reply.
                bar.clearConversation()
                XCTAssertNil(bar.model.remoteTask, "\(hybrid) \(state)")
                XCTAssertNil(bar.model.latestReply, "\(hybrid) \(state)")
            }
            // A personal task also dismisses a finished remote reply.
            bar.hide()
            bar = make(hybrid: hybrid)
            let ui = AgentUIFanout(panel: bar, speaker: ReplySpeaker(settings: settings, synthesizer: SilentSpeaker()),
                                    isVoiceCaptureActive: { false })
            ui.remoteApp = { "Notatki" }
            ui.agentTaskStarted("Zdalne")
            ui.agentPhaseChanged(.acting)
            ui.agentSaid("Odpowiedź zdalna")
            bar.model.remoteTask?.state = .done
            ui.agentPhaseChanged(.idle)
            bar.model.outcome = nil
            ui.remoteApp = { nil }
            ui.agentTaskStarted("Moje zadanie")
            XCTAssertNil(bar.model.remoteTask)
            XCTAssertEqual(bar.model.messages.map(\.text), ["Moje zadanie"])
            XCTAssertNil(bar.model.latestReply)
        }
    }

    /// The user's own task keeps its finished answer across collapse and reopen.
    func testPersonalReplyStaysAcrossCollapseAndReopen() async throws {
        for hybrid in [false, true] {
            bar.hide()
            bar = make(hybrid: hybrid)
            bar.focusInput()
            bar.agentTaskStarted("Moje pytanie")
            bar.agentPhaseChanged(.thinking)
            bar.agentSaid("Moja odpowiedź.")
            bar.agentPhaseChanged(.idle)
            bar.model.outcome = nil
            bar.hide()
            bar.focusInput()
            try await settled()
            XCTAssertNil(bar.model.remoteTask)
            XCTAssertEqual(bar.model.surface, .conversation)
            XCTAssertEqual(bar.model.latestReply?.text, "Moja odpowiedź.")
        }
    }

    private final class StubSession: ClaudeSessioning {
        var eventHandler: ((ClaudeEvent) -> Void)?
        var terminationHandler: ((String?) -> Void)?
        var isRunning = false
        var sent: [String] = []
        func start() throws { isRunning = true }
        func send(text: String, imageJPEG: Data?, priority: MessagePriority?) throws { sent.append(text) }
        func interrupt() {}
        func restart(config: ClaudeLaunchConfig?) throws { isRunning = true }
        func shutdown() { isRunning = false }
        func reply(_ text: String) {
            for event in [ClaudeEvent.messageStart, .textDelta(text), .messageStop,
                          .result(TurnResult(isError: false, subtype: "success"))] { eventHandler?(event) }
        }
    }

    private final class StubMac: Perceiving, ActionExecuting {
        weak var delegate: ActionExecutorDelegate?
        var isPaused = false
        var isIdle: Bool { true }
        var taskChange: TaskChange = .no
        var isFocusInPasswordField = false
        func observe(includeScreenshot: Bool) async -> ScreenObservation {
            ScreenObservation(appName: "Notatki", bundleID: "com.apple.Notes", pid: 12, windowTitle: "Notatka",
                              canvas: Canvas(displayFrame: CGRect(x: 0, y: 0, width: 800, height: 600),
                                             size: CGSize(width: 800, height: 600)),
                              elements: [])
        }
        func begin(_ kind: TaskKind) -> Bool { true }
        func enqueue(_ action: Action) {
            if case .say(let text) = action { delegate?.executorDidSay(text) }
        }
        func drain() async {}
        func cancelAll() {}
        func takeFeedback() -> [String] { [] }
        func modelHandedOver() {}
        func focusIsInPasswordField() async -> Bool { isFocusInPasswordField }
    }

    /// Real wiring (AgentController -> AgentUIFanout -> CommandPanelController): endings generated without an earlier
    /// `say` still reach the bar once, silently, and remain until the next conversation (ticket 14, P2.2).
    func testRealEndingPathsDeliverYourStepToTheBarSilentlyAndOnce() async throws {
        settings.speakReplies = true
        let notes = TaskApp(bundleID: "com.apple.Notes", name: "Notatki", otherNames: ["Notes"])

        func makeLoop(hybrid: Bool) -> (AgentController, StubSession, StubMac) {
            bar.hide()
            bar = make(hybrid: hybrid)
            let session = StubSession()
            let mac = StubMac()
            let ui = AgentUIFanout(panel: bar, speaker: ReplySpeaker(settings: settings, synthesizer: SilentSpeaker()),
                                    isVoiceCaptureActive: { false })
            let agent = AgentController(session: session, perception: mac, executor: mac, ui: ui,
                                        settings: { AgentSettings(screenshotPolicy: .never, settleDelayMs: 0) })
            ui.remoteApp = { [weak agent] in agent?.agentTask?.app.name }
            agent.onAgentTaskEnd = { [weak self] result in
                self?.bar.model.remoteTask?.state = result.status.state
            }
            return (agent, session, mac)
        }

        // 1. Model replies only `done`, with focus in a password field -> your_turn/password.
        for hybrid in [false, true] {
            let (agent, session, mac) = makeLoop(hybrid: hybrid)
            mac.isFocusInPasswordField = true
            XCTAssertTrue(agent.startAgentTask("Zaloguj się", app: notes))
            for _ in 0..<200 where session.sent.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertEqual(session.sent.count, 1)
            session.reply("done")
            for _ in 0..<200 where agent.phase.isBusy { try await Task.sleep(for: .milliseconds(5)) }
            let expected = "Wpisz hasło w aplikacji Notatki."
            XCTAssertEqual(bar.model.remoteTask?.state, .yourTurn, "hybrid=\(hybrid)")
            XCTAssertEqual(bar.model.latestReply?.text, expected, "hybrid=\(hybrid)")
            XCTAssertEqual(bar.model.messages.filter { $0.text == expected }.count, 1, "hybrid=\(hybrid)")
            bar.model.outcome = nil
            bar.hide()
            bar.focusInput()
            try await settled()
            XCTAssertEqual(bar.model.surface, .conversation, "hybrid=\(hybrid)")
            XCTAssertEqual(bar.model.latestReply?.text, expected, "hybrid=\(hybrid)")
            bar.clearConversation()
            XCTAssertNil(bar.model.remoteTask, "hybrid=\(hybrid)")
            XCTAssertNil(bar.model.latestReply, "hybrid=\(hybrid)")
        }

        // 2. Confirmation gate stops an agent task without an earlier `say`.
        let (agent2, session2, _) = makeLoop(hybrid: false)
        XCTAssertTrue(agent2.startAgentTask("Wyślij", app: notes))
        for _ in 0..<200 where session2.sent.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        let confirmed = await agent2.executorNeedsConfirmation("Kliknij „Wyślij” w Notatkach.", answer: .plain, prompt: nil, source: .app)
        XCTAssertFalse(confirmed)
        XCTAssertEqual(bar.model.remoteTask?.state, .yourTurn)
        XCTAssertEqual(bar.model.latestReply?.text, "Kliknij „Wyślij” w Notatkach.")
        XCTAssertEqual(bar.model.messages.filter { $0.text == "Kliknij „Wyślij” w Notatkach." }.count, 1)

        // 3. Model `question` with `say` still emits each line exactly once (no duplicate).
        let (agent3, session3, _) = makeLoop(hybrid: false)
        XCTAssertTrue(agent3.startAgentTask("Zapytaj", app: notes))
        for _ in 0..<200 where session3.sent.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        session3.reply("say \"Szkic gotowy.\"\nquestion \"Wysłać?\"\n")
        for _ in 0..<200 where agent3.phase.isBusy { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(bar.model.messages.filter { $0.text == "Szkic gotowy." }.count, 1)
        XCTAssertEqual(bar.model.messages.filter { $0.text == "Wysłać?" }.count, 1)
        XCTAssertEqual(bar.model.latestReply?.text, "Wysłać?")

        // 4. The executor stopped a step. Only the registry still has the task after the callback.
        let warning = L10n.tr("executor.partial_text")
        for reason in [ConsentStopReason.changed, .unverifiable, .password] {
            let (agent, session, mac) = makeLoop(hybrid: reason == .password)
            var result: AgentTask?
            let ended = agent.onAgentTaskEnd
            agent.onAgentTaskEnd = { result = $0; ended?($0) }
            XCTAssertTrue(agent.startAgentTask("Uzupełnij", app: notes))
            for _ in 0..<200 where session.sent.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
            _ = try XCTUnwrap(session.sent.first)
            mac.delegate?.executorDidSay("Szkic gotowy.")
            let partial = reason == .password
            let error = ConsentGuard.stopMessage(for: reason) + (partial ? "\n" + warning : "")
            mac.delegate?.executorDidFail(.type("sekret"), error: error)
            let step = try XCTUnwrap(result?.yourStep)
            XCTAssertEqual(step, reason == .password ? "Wpisz hasło w aplikacji Notatki." : "Dokończ wpisywanie w aplikacji Notatki.")
            XCTAssertEqual(result?.answer, "Szkic gotowy.\n" + step)
            XCTAssertEqual(bar.model.remoteTask?.state, .yourTurn)
            let reply = partial ? warning + "\n" + step : step
            XCTAssertEqual(bar.model.messages.filter { $0.role == .agent }.map(\.text), ["Szkic gotowy.", reply])
            bar.model.outcome = nil
            bar.hide()
            bar.focusInput()
            try await settled()
            XCTAssertEqual(bar.model.latestReply?.text, reply)
            bar.clearConversation()
            mac.delegate?.executorDidFail(.type("sekret"), error: error)
            XCTAssertTrue(bar.model.messages.isEmpty)
        }
    }
}

extension RemoteAccessBarTests {
    /// The same words from the user turn on the conversation (`LocalCommandRouterTests`). From an agent, and back from the model,
    /// they are only text: with the app's bar, nobody reaches for the microphone.
    func testWordsOfAnAgentNeverTurnOnTheMicrophone() async throws {
        let session = StubSession(), mac = StubMac()
        let ui = AgentUIFanout(panel: bar, speaker: ReplySpeaker(settings: settings, synthesizer: SilentSpeaker()), isVoiceCaptureActive: { false })
        let agent = AgentController(session: session, perception: mac, executor: mac, ui: ui,
                                    settings: { AgentSettings(screenshotPolicy: .never, settleDelayMs: 0) })
        ui.remoteApp = { [weak agent] in agent?.agentTask?.app.name }
        var reached = 0, listened = false
        bar.model.onToggleVoice = { reached += 1 }
        let listening = bar.model.$isListening.sink { if $0 { listened = true } }
        defer { listening.cancel() }
        XCTAssertEqual(LocalCommand.recognize("Włącz rozmowę"), .glide(.conversation(true)), "the user's own command")
        XCTAssertTrue(agent.startAgentTask("Włącz rozmowę", app: TaskApp(bundleID: "com.apple.Notes", name: "Notatki")))
        for _ in 0..<200 where session.sent.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(session.sent.first?.hasSuffix("<user>Włącz rozmowę</user>") == true, session.sent.first ?? "-")
        session.reply("say \"Włącz rozmowę\"\nquestion \"Włącz rozmowę\"\n")
        for _ in 0..<200 where agent.phase.isBusy { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(agent.agentTask?.status.reason, .question)
        XCTAssertEqual(reached, 0)
        XCTAssertFalse(listened)
    }
}
