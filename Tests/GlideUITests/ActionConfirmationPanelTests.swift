import AppKit
import Combine
import GlideTestSupport
import XCTest
@testable import GlideCore
@testable import Glide

/// One-time action confirmation on the bar and the per-profile `confirmEveryChange` setting (issue 11, stories 16–17):
/// only conscious human input on the current card within its 60 s reading window approves; synthetic agent events,
/// previously pressed or held Return, stale replays, and expired cards never approve; decision cards stay out of capture.
/// Real `CommandPanelController` offscreen on isolated defaults, keys, and studio mode; fake clock, events, VoiceOver,
/// and deterministic timeout gate. Nothing posts real events, opens services, or touches real preferences.
@MainActor
final class ActionConfirmationPanelTests: XCTestCase {
    private var suite = ""
    private var defaults: UserDefaults!
    private var settings: AppSettings!
    private var studioMode: GlideStudioMode!
    private var panel: CommandPanelController!
    private var delegate: Delegate!
    private var timeout: ControlledTimeout!
    private var captureReveal: ControlledCaptureReveal!
    private var model: CommandPanelModel { panel.model }
    /// Controlled uptime clock (seconds since boot, matching `NSEvent.timestamp`).
    private var now: TimeInterval = 1_000
    private var event: NSEvent?
    private var voiceOver = false

    private final class Delegate: PanelDelegate {
        var submitted: [String] = []
        var stops = 0
        func panelSubmitted(_ text: String) { submitted.append(text) }
        func panelRequestedStop() { stops += 1 }
        func panelToggledVoice() {}
        func panelCancelledVoice() {}
        func panelRequestedNewConversation() {}
        func panelRequestedSettings() {}
        func panelSelectedModel(_ modelID: String) {}
    }

    @MainActor
    private final class ControlledTimeout {
        var requestedDurations: [TimeInterval] = []
        private var waiters: [UUID: CheckedContinuation<Void, Error>] = [:]
        private var order: [UUID] = []

        func sleep(_ seconds: TimeInterval) async throws {
            requestedDurations.append(seconds)
            let id = UUID()
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    if Task.isCancelled {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    waiters[id] = continuation
                    order.append(id)
                }
            } onCancel: {
                Task { @MainActor [weak self] in
                    self?.cancel(id: id)
                }
            }
        }

        private func cancel(id: UUID) {
            guard let continuation = waiters.removeValue(forKey: id) else { return }
            order.removeAll { $0 == id }
            continuation.resume(throwing: CancellationError())
        }

        var pendingCount: Int { waiters.count }

        func fireFirst() {
            while !order.isEmpty {
                let id = order.removeFirst()
                if let continuation = waiters.removeValue(forKey: id) {
                    continuation.resume(returning: ())
                    return
                }
            }
        }

        func cancelAll() {
            let all = waiters.values
            waiters.removeAll()
            order.removeAll()
            for continuation in all {
                continuation.resume(throwing: CancellationError())
            }
        }
    }

    @MainActor
    private final class ControlledCaptureReveal {
        struct Entry {
            let delay: TimeInterval
            let action: @MainActor () -> Void
            var cancelled = false
            var fired = false
        }

        private(set) var entries: [Entry] = []

        func schedule(_ delay: TimeInterval, _ action: @escaping @MainActor () -> Void) -> () -> Void {
            let index = entries.count
            entries.append(Entry(delay: delay, action: action))
            return { [weak self] in
                self?.entries[index].cancelled = true
            }
        }

        var pendingCount: Int {
            entries.filter { !$0.cancelled && !$0.fired }.count
        }

        var lastPendingDelay: TimeInterval? {
            entries.last(where: { !$0.cancelled && !$0.fired })?.delay
        }

        @discardableResult
        func firePending() -> Int {
            var count = 0
            for index in entries.indices where !entries[index].cancelled && !entries[index].fired {
                entries[index].fired = true
                entries[index].action()
                count += 1
            }
            return count
        }

        func fireStale(at index: Int) {
            entries[index].fired = true
            entries[index].action()
        }

        func reset() {
            entries.removeAll()
        }
    }

    override func setUp() async throws {
        suite = "app.glide.tests.action-confirm-panel-\(UUID().uuidString)"
        defaults = try XCTUnwrap(InMemoryDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        settings = AppSettings(defaults: defaults, preferredLanguages: ["en-US"])
        settings.cliInstallCheck = { _ in false }
        studioMode = GlideStudioMode(defaults: defaults)
        timeout = ControlledTimeout()
        captureReveal = ControlledCaptureReveal()
        let keys = APIKeyStore(allowsEnvironment: false, environment: { [:] },
                               address: { [weak settings] in settings?.keyAddress(for: $0) })
        keys.usesKeychain = false
        panel = CommandPanelController(settings: settings, offscreen: true, keys: keys,
                                       studioMode: studioMode, codexAccounts: CodexAccountTracker())
        delegate = Delegate()
        panel.delegate = delegate
        panel.currentInputEvent = { [unowned self] in self.event }
        panel.isVoiceOverRunning = { [unowned self] in self.voiceOver }
        panel.uptime = { [unowned self] in self.now }
        panel.sleepForConfirmationTimeout = { [unowned self] seconds in
            try await self.timeout.sleep(seconds)
        }
        panel.scheduleCaptureReveal = { [unowned self] delay, action in
            self.captureReveal.schedule(delay, action)
        }
    }

    override func tearDown() async throws {
        panel.hide()
        timeout.cancelAll()
        captureReveal = nil
        panel = nil
        studioMode = nil
        settings = nil
        delegate = nil
        timeout = nil
        defaults = nil
        InMemoryDefaults().removePersistentDomain(forName: suite)
    }

    // MARK: Events & helpers

    private func click(at time: TimeInterval) -> NSEvent? {
        NSEvent.mouseEvent(with: .leftMouseUp, location: .zero, modifierFlags: [], timestamp: time, windowNumber: 0,
                           context: nil, eventNumber: 0, clickCount: 1, pressure: 0)
    }

    private func key(_ code: UInt16, _ characters: String, at time: TimeInterval, repeat isRepeat: Bool = false,
                     modifiers: NSEvent.ModifierFlags = [], type: NSEvent.EventType = .keyDown) -> NSEvent? {
        NSEvent.keyEvent(with: type, location: .zero, modifierFlags: modifiers, timestamp: time, windowNumber: 0,
                         context: nil, characters: characters, charactersIgnoringModifiers: characters,
                         isARepeat: isRepeat, keyCode: code)
    }

    /// A click tagged as Hyperglide's own synthetic agent input. Built, never posted.
    private func agentClick() throws -> NSEvent? {
        let cgEvent = try XCTUnwrap(CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp,
                                            mouseCursorPosition: .zero, mouseButton: .left))
        cgEvent.setIntegerValueField(.eventSourceUserData, value: SyntheticInput.eventTag)
        return NSEvent(cgEvent: cgEvent)
    }

    /// A keyDown tagged as Hyperglide's own synthetic agent input. Built, never posted.
    private func agentKey(_ code: CGKeyCode) throws -> NSEvent? {
        let cgEvent = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true))
        cgEvent.setIntegerValueField(.eventSourceUserData, value: SyntheticInput.eventTag)
        return NSEvent(cgEvent: cgEvent)
    }

    private func startConfirmation(_ question: String, answer: ConsentAnswer = .plain) async throws -> (id: UUID, task: Task<Bool, Never>) {
        let prior = timeout.requestedDurations.count
        let task = Task { @MainActor in
            await self.panel.agentConfirm(question, answer: answer)
        }
        for _ in 0..<200 where model.confirmationID == nil || timeout.requestedDurations.count == prior {
            await Task.yield()
        }
        let id = try XCTUnwrap(model.confirmationID, "confirmation card never appeared for \(question)")
        return (id, task)
    }

    // MARK: 1. AppSettings.confirmEveryChange

    func testConfirmEveryChangeDefaultsFalsePersistsPerProfileAndStaysIsolatedInDraft() throws {
        let freshSuite = "app.glide.tests.confirm-every-change-a-\(UUID().uuidString)"
        let otherSuite = "app.glide.tests.confirm-every-change-b-\(UUID().uuidString)"
        defer {
            InMemoryDefaults().removePersistentDomain(forName: freshSuite)
            InMemoryDefaults().removePersistentDomain(forName: otherSuite)
        }
        let freshDefaults = try XCTUnwrap(InMemoryDefaults(suiteName: freshSuite))
        let otherDefaults = try XCTUnwrap(InMemoryDefaults(suiteName: otherSuite))
        freshDefaults.removePersistentDomain(forName: freshSuite)
        otherDefaults.removePersistentDomain(forName: otherSuite)

        let profileA = AppSettings(defaults: freshDefaults, preferredLanguages: ["en-US"])
        XCTAssertFalse(profileA.confirmEveryChange)
        XCTAssertNil(freshDefaults.persistentDomain(forName: freshSuite), "reading defaults never writes to disk")

        profileA.confirmEveryChange = true
        XCTAssertEqual(freshDefaults.object(forKey: "confirmEveryChange") as? Bool, true)

        let reloadedA = AppSettings(defaults: freshDefaults, preferredLanguages: ["en-US"])
        XCTAssertTrue(reloadedA.confirmEveryChange)

        let profileB = AppSettings(defaults: otherDefaults, preferredLanguages: ["en-US"])
        XCTAssertFalse(profileB.confirmEveryChange, "setting stays isolated per profile")

        // Non-boolean corrupted storage falls back safely to false.
        otherDefaults.set("yes", forKey: "confirmEveryChange")
        let corrupted = AppSettings(defaults: otherDefaults, preferredLanguages: ["en-US"])
        XCTAssertFalse(corrupted.confirmEveryChange)

        // In-memory draft copies the value without writing back to the live profile.
        let draft = AppSettings.makeInMemoryDraft(copying: reloadedA)
        XCTAssertTrue(draft.confirmEveryChange)
        draft.confirmEveryChange = false
        XCTAssertTrue(reloadedA.confirmEveryChange)
        XCTAssertEqual(freshDefaults.object(forKey: "confirmEveryChange") as? Bool, true)
    }

    // MARK: 2. Deliberate approvals (click, Space, fresh Return / Enter)

    func testDeliberateClickSpaceAndFreshReturnApproveCurrentCard() async throws {
        // Fresh click after reading delay.
        do {
            let (id, task) = try await startConfirmation("Send email to Anna?")
            defer { task.cancel() }
            XCTAssertEqual(model.surface, .confirming)
            XCTAssertTrue(panel.hasPendingConfirmation)
            XCTAssertTrue(panel.isVisible)
            now += 1
            event = click(at: now)
            model.onConfirmAnswer(id, true)
            let approved = await task.value
            XCTAssertTrue(approved)
            XCTAssertNil(model.confirmation)
            XCTAssertNil(model.confirmationID)
            XCTAssertFalse(panel.hasPendingConfirmation)
        }

        // Fresh unmodified Space on focused Continue button.
        do {
            let (id, task) = try await startConfirmation("Publish post?")
            defer { task.cancel() }
            now += 1
            event = key(49, " ", at: now)
            model.onConfirmAnswer(id, true)
            let approved = await task.value
            XCTAssertTrue(approved)
        }

        // Fresh unmodified Return when panel is key and field is empty.
        do {
            panel.focusInput()
            let (_, task) = try await startConfirmation("Delete draft?")
            defer { task.cancel() }
            now += 1
            event = key(36, "\r", at: now)
            model.onReturn()
            let approved = await task.value
            XCTAssertTrue(approved)
        }

        // Fresh keypad Enter (carrying .numericPad) when panel is key and field is empty.
        do {
            panel.focusInput()
            let (_, task) = try await startConfirmation("Pay 120 PLN?")
            defer { task.cancel() }
            now += 1
            event = key(76, "\u{3}", at: now, modifiers: [.numericPad])
            model.onReturn()
            let approved = await task.value
            XCTAssertTrue(approved)
        }
    }

    // MARK: 2b. What Return never approves, and Tab and Space (Preview 9, part D)

    /// Presses a key in the bar's window, as macOS would send it.
    private func press(_ code: UInt16, _ characters: String, modifiers: NSEvent.ModifierFlags = []) throws {
        now += 1
        event = key(code, characters, at: now, modifiers: modifiers)
        panel.debugSendEvent(try XCTUnwrap(event))
    }

    func testReturnAndEnterNeverApproveAStrictQuestionAndAClickDoes() async throws {
        for button in ConsentAnswer.Button.allCases {
            panel.focusInput()
            let (id, task) = try await startConfirmation("Delete draft?", answer: .init(button: button, allowsReturn: false))
            defer { task.cancel() }
            XCTAssertEqual(model.confirmationAnswer.button, button)
            for (code, characters, modifiers) in [(UInt16(36), "\r", NSEvent.ModifierFlags()), (76, "\u{3}", [.numericPad])] {
                try focusTheField()
                model.confirmationAttemptRefused = false
                try press(code, characters, modifiers: modifiers)
                XCTAssertEqual(model.confirmationID, id, "\(button) \(code)")
                XCTAssertTrue(model.confirmationAttemptRefused, "the card says how to approve it")
            }
            now += 1
            event = click(at: now)
            model.onConfirmAnswer(id, true)
            let approved = await task.value
            XCTAssertTrue(approved, "\(button)")
            XCTAssertEqual(model.confirmationAnswer, .plain, "nothing of it stays for the next card")
        }
    }

    /// Puts the caret in the card's field, which the offscreen bar doesn't do by itself.
    private func focusTheField() throws {
        let window = try XCTUnwrap(model.textField?.window)
        window.contentView?.layoutSubtreeIfNeeded()
        let field = try XCTUnwrap(model.textField)
        XCTAssertTrue(window.makeFirstResponder(field))
        XCTAssertNotNil(field.currentEditor())
    }

    func testReturnFromTheFieldApprovesAPlainQuestion() async throws {
        for code in [UInt16(36), 76] {
            panel.focusInput()
            let (_, task) = try await startConfirmation("Send it?", answer: .init(button: .send))
            defer { task.cancel() }
            try focusTheField()
            try press(code, code == 36 ? "\r" : "\u{3}", modifiers: code == 36 ? [] : [.numericPad])
            XCTAssertNil(model.confirmationID)
            panel.debugDeclineConfirmation()
            let approved = await task.value
            XCTAssertTrue(approved)
        }
    }

    func testTabAndSpaceAloneDeclineAndApprove() async throws {
        // Tab, Space: Cancel. Tab, Tab, Space: the action. ⇧Tab goes the other way round.
        let ways: [(tabs: Int, back: Bool, stop: ConfirmationButton, approved: Bool)] =
            [(1, false, .cancel, false), (2, false, .approve, true), (1, true, .approve, true), (2, true, .cancel, false)]
        for way in ways {
            panel.focusInput()
            let (id, task) = try await startConfirmation("Delete draft?", answer: .trash)
            defer { task.cancel() }
            XCTAssertNil(model.confirmationFocus, "the keyboard starts in the field")
            try press(49, " ")
            XCTAssertEqual(model.confirmationID, id, "a Space in the field is text")
            model.input = ""
            for _ in 0..<way.tabs { try press(48, "\t", modifiers: way.back ? [.shift] : []) }
            XCTAssertEqual(model.confirmationFocus, way.stop)
            try press(49, " ")
            XCTAssertNil(model.confirmationID)
            let approved = await task.value
            XCTAssertEqual(approved, way.approved, "\(way)")
            XCTAssertNil(model.confirmationFocus)
        }
    }

    func testTheKeyboardOnAButtonKeepsEveryOtherRule() async throws {
        panel.focusInput()
        let shownAt = now
        let (id, task) = try await startConfirmation("Delete draft?", answer: .trash)
        defer { task.cancel() }
        func space(at time: TimeInterval, repeats: Bool = false) throws {
            now = time
            event = key(49, " ", at: now, repeat: repeats)
            panel.debugSendEvent(try XCTUnwrap(event))
        }
        now = shownAt
        for _ in 0..<2 { panel.debugSendEvent(try XCTUnwrap(key(48, "\t", at: now))) }
        XCTAssertEqual(model.confirmationFocus, .approve)
        try space(at: shownAt + 0.1)
        XCTAssertEqual(model.confirmationID, id, "too soon after the card came up")
        try space(at: shownAt + 1, repeats: true)
        XCTAssertEqual(model.confirmationID, id, "a held Space")
        event = try agentKey(49)
        panel.debugSendEvent(try XCTUnwrap(event))
        XCTAssertEqual(model.confirmationID, id, "the agent's own Space")
        try press(36, "\r")
        XCTAssertEqual(model.confirmationID, id, "Return on the button")
        // The third stop is the field again; a click on the card or losing the keyboard ends it, too.
        try press(48, "\t")
        XCTAssertNil(model.confirmationFocus)
        try press(48, "\t")
        XCTAssertEqual(model.confirmationFocus, .cancel)
        panel.resignKeyFocus()
        XCTAssertNil(model.confirmationFocus)
        // With words in the field Tab leaves the card alone.
        panel.focusInput()
        model.input = "something else"
        try press(48, "\t")
        XCTAssertNil(model.confirmationFocus)
        model.input = ""
        // Return on Cancel is a no, also where Return may approve.
        panel.debugDeclineConfirmation()
        let (_, plain) = try await startConfirmation("Send it?", answer: .init(button: .send))
        defer { plain.cancel() }
        try press(48, "\t")
        try press(36, "\r")
        let approved = await plain.value
        XCTAssertFalse(approved)
        // Without a question the bar's keys are its own.
        try press(48, "\t")
        XCTAssertNil(model.confirmationFocus)
    }

    func testTheAgentsAnswerReachesTheCard() async throws {
        let ui = AgentUIFanout(panel: panel, speaker: ReplySpeaker(settings: settings), isVoiceCaptureActive: { false })
        let prompt = ConsentPrompt(title: "Usunąć plik?", items: [
            ConsentPrompt.Item(role: .app, label: "Aplikacja", value: "Finder", flatLine: "Aplikacja: Finder")
        ])
        let task = Task { @MainActor in await ui.agentConfirm(prompt.flatText, answer: .trash, prompt: prompt) }
        for _ in 0..<200 where model.confirmationID == nil { await Task.yield() }
        XCTAssertEqual(model.confirmationAnswer, .trash)
        XCTAssertEqual(model.confirmationPrompt, prompt)
        panel.debugDeclineConfirmation()
        let approved = await task.value
        XCTAssertFalse(approved)
        XCTAssertNil(model.confirmationPrompt, "structured prompt clears when confirmation ends")
    }

    // MARK: 3. Stray, synthetic, and pre-pressed inputs never approve

    func testStraySyntheticAndPrePressedInputsNeverApprove() async throws {
        panel.focusInput()
        let shownAt = now
        let (id, task) = try await startConfirmation("Transfer 1 500 PLN to Jan?")
        defer {
            panel.debugDeclineConfirmation()
            task.cancel()
        }

        // Too soon after card appeared (< 0.4 s): click and Return both refused.
        now = shownAt + 0.1
        event = click(at: now)
        model.onConfirmAnswer(id, true)
        XCTAssertEqual(model.confirmationID, id, "too-soon click must not approve")
        XCTAssertTrue(model.confirmationAttemptRefused)

        event = key(36, "\r", at: now)
        model.onReturn()
        XCTAssertEqual(model.confirmationID, id, "too-soon Return must not approve")

        // After reading delay: synthetic, pre-pressed, repeated, stale, modified, and programmatic attempts fail.
        now = shownAt + 1.0
        let syntheticClick = try agentClick()
        let syntheticReturn = try agentKey(36)
        let syntheticEscape = try agentKey(53)

        let buttonStrays: [(String, NSEvent?)] = [
            ("synthetic agent click", syntheticClick),
            ("no event without VoiceOver", nil),
            ("Return on button action", key(36, "\r", at: now)),
            ("keypad Enter on button action", key(76, "\u{3}", at: now)),
            ("repeated Space", key(49, " ", at: now, repeat: true)),
            ("push-to-talk chord without VoiceOver", key(49, " ", at: now, modifiers: [.control, .option])),
            ("other letter key", key(0, "a", at: now)),
            ("click already on its way before card settled", click(at: shownAt + 0.1)),
            ("stale click from earlier", click(at: now - 0.9)),
        ]
        for (label, stray) in buttonStrays {
            model.confirmationAttemptRefused = false
            event = stray
            model.onConfirmAnswer(id, true)
            XCTAssertEqual(model.confirmationID, id, "button stray '\(label)' must not approve")
            XCTAssertTrue(model.confirmationAttemptRefused, "button stray '\(label)' shows refusal note")
        }

        let returnStrays: [(String, NSEvent?)] = [
            ("synthetic agent Return", syntheticReturn),
            ("no event on onReturn", nil),
            ("Return pressed before card appeared", key(36, "\r", at: shownAt - 0.05)),
            ("Return pressed right as card appeared", key(36, "\r", at: shownAt + 0.1)),
            ("held repeating Return", key(36, "\r", at: now, repeat: true)),
            ("stale Return from submitting prompt", key(36, "\r", at: now - 5.0)),
            ("Command-Return", key(36, "\r", at: now, modifiers: [.command])),
            ("Shift-Return", key(36, "\r", at: now, modifiers: [.shift])),
            ("Return keyUp", key(36, "\r", at: now, type: .keyUp)),
        ]
        for (label, stray) in returnStrays {
            model.confirmationAttemptRefused = false
            event = stray
            model.onReturn()
            XCTAssertEqual(model.confirmationID, id, "Return stray '\(label)' must not approve")
            XCTAssertTrue(model.confirmationAttemptRefused, "Return stray '\(label)' shows refusal note")
        }

        // Synthetic Escape and synthetic Cancel click never dismiss the card either.
        event = syntheticEscape
        model.onEscape()
        XCTAssertEqual(model.confirmationID, id, "synthetic Escape must not dismiss card")
        event = syntheticClick
        model.onConfirmAnswer(id, false)
        XCTAssertEqual(model.confirmationID, id, "synthetic Cancel click must not dismiss card")

        // Fresh Return while panel is NOT key must not approve.
        panel.resignKeyFocus()
        XCTAssertFalse(model.panelIsKey)
        model.confirmationAttemptRefused = false
        event = key(36, "\r", at: now)
        model.onReturn()
        XCTAssertEqual(model.confirmationID, id, "Return without panel focus must not approve")
        XCTAssertTrue(model.confirmationAttemptRefused)

        // Real human Cancel declines cleanly.
        event = click(at: now)
        model.onConfirmAnswer(id, false)
        let approved = await task.value
        XCTAssertFalse(approved)
    }

    // MARK: 4. VoiceOver accessibility approval

    func testVoiceOverCanApproveButtonAfterDelayButNeverSyntheticOrExpired() async throws {
        voiceOver = true

        // VoiceOver press with no NSEvent: blocked before 0.4 s, blocked for synthetic/Return, admitted after 0.4 s.
        do {
            let shownAt = now
            let (id, task) = try await startConfirmation("Send message to Ola?")
            defer { task.cancel() }

            now = shownAt + 0.1
            event = nil
            model.onConfirmAnswer(id, true)
            XCTAssertEqual(model.confirmationID, id, "VoiceOver still waits for card settle delay")

            now = shownAt + 1.0
            event = try agentClick()
            model.onConfirmAnswer(id, true)
            XCTAssertEqual(model.confirmationID, id, "synthetic click stays blocked even with VoiceOver")

            event = key(36, "\r", at: now)
            model.onConfirmAnswer(id, true)
            XCTAssertEqual(model.confirmationID, id, "Return on button stays blocked even with VoiceOver")

            event = nil
            model.onConfirmAnswer(id, true)
            let approved = await task.value
            XCTAssertTrue(approved)
        }

        // VoiceOver ⌃⌥Space press after delay approves.
        do {
            let (id, task) = try await startConfirmation("Delete item?")
            defer { task.cancel() }
            now += 1.0
            event = key(49, " ", at: now, modifiers: [.control, .option])
            model.onConfirmAnswer(id, true)
            let approved = await task.value
            XCTAssertTrue(approved)
        }

        // VoiceOver press at 60 s expiry declines instead of approving.
        do {
            let (id, task) = try await startConfirmation("Confirm transfer?")
            defer { task.cancel() }
            now += CommandPanelController.confirmTimeout
            event = nil
            model.onConfirmAnswer(id, true)
            let approved = await task.value
            XCTAssertFalse(approved, "expiry is always a decline, including for VoiceOver")
        }
    }

    // MARK: 5. No replay of prior approval & superseding declines earlier card

    func testPreviousApprovalNeverReplaysOnNewCardAndSupersedingDeclinesOldCard() async throws {
        let (firstID, firstTask) = try await startConfirmation("First action?")
        now += 1
        event = click(at: now)
        model.onConfirmAnswer(firstID, true)
        let firstApproved = await firstTask.value
        XCTAssertTrue(firstApproved)

        // Second card appears: replaying firstID with a fresh click must do nothing.
        let (secondID, secondTask) = try await startConfirmation("Second action?")
        defer { secondTask.cancel() }
        XCTAssertNotEqual(firstID, secondID)
        now += 1
        event = click(at: now)
        model.onConfirmAnswer(firstID, true)
        XCTAssertEqual(model.confirmationID, secondID, "previous card's approval never replays on the new card")
        XCTAssertFalse(model.confirmationAttemptRefused, "stale card callback is silently ignored")

        // Third card supersedes second card: second card immediately resolves to false.
        let (thirdID, thirdTask) = try await startConfirmation("Third action?")
        defer { thirdTask.cancel() }
        let secondApproved = await secondTask.value
        XCTAssertFalse(secondApproved, "a superseding confirmation declines the previous one")
        XCTAssertEqual(model.confirmationID, thirdID)

        // Late click referencing secondID never touches thirdID.
        now += 1
        event = click(at: now)
        model.onConfirmAnswer(secondID, true)
        XCTAssertEqual(model.confirmationID, thirdID)

        event = click(at: now)
        model.onConfirmAnswer(thirdID, false)
        let thirdApproved = await thirdTask.value
        XCTAssertFalse(thirdApproved)
    }

    // MARK: 6. 60-second expiry (controlled timer and clock)

    func testConfirmationExpiresAsDeclinedAfterSixtySecondsByClockAndTimer() async throws {
        XCTAssertEqual(CommandPanelController.confirmTimeout, 60)
        XCTAssertEqual(panel.confirmationTimeout, 60)

        // A. Automatic timeout firing at 60 s declines the card and ignores any later click.
        do {
            let (id, task) = try await startConfirmation("Publish article?")
            XCTAssertEqual(timeout.requestedDurations.last, 60)
            XCTAssertEqual(timeout.pendingCount, 1)

            timeout.fireFirst()
            let approved = await task.value
            XCTAssertFalse(approved, "timeout must resolve as declined")
            XCTAssertNil(model.confirmation)
            XCTAssertNil(model.confirmationID)
            XCTAssertFalse(panel.hasPendingConfirmation)

            now += 1
            event = click(at: now)
            model.onConfirmAnswer(id, true)
            XCTAssertNil(model.confirmationID)
        }

        // B. Just before 60 s (59.9 s): a fresh click still approves.
        do {
            let shownAt = now
            let (id, task) = try await startConfirmation("Send invoice?")
            defer { task.cancel() }
            now = shownAt + 59.9
            event = click(at: now)
            model.onConfirmAnswer(id, true)
            let approved = await task.value
            XCTAssertTrue(approved)
        }

        // C. At exactly 60 s by clock: a fresh click does NOT approve and expires the card as declined.
        do {
            let shownAt = now
            let (id, task) = try await startConfirmation("Delete account?")
            defer { task.cancel() }
            now = shownAt + 60.0
            event = click(at: now)
            model.onConfirmAnswer(id, true)
            let approved = await task.value
            XCTAssertFalse(approved, "approving at/after 60 s must decline")
            XCTAssertNil(model.confirmationID)
        }

        // D. After 60 s by clock: a fresh Return does NOT approve and expires the card as declined.
        do {
            panel.focusInput()
            let shownAt = now
            let (_, task) = try await startConfirmation("Confirm wire transfer?")
            defer { task.cancel() }
            now = shownAt + 61.0
            event = key(36, "\r", at: now)
            model.onReturn()
            let approved = await task.value
            XCTAssertFalse(approved, "Return after 60 s must decline")
            XCTAssertNil(model.confirmationID)
        }

        // E. Superseding cancels the previous card's timer so only the active card's timer can expire it.
        do {
            let (_, firstTask) = try await startConfirmation("Older action?")
            let (secondID, secondTask) = try await startConfirmation("Newer action?")
            defer { secondTask.cancel() }
            let firstApproved = await firstTask.value
            XCTAssertFalse(firstApproved)
            for _ in 0..<20 where timeout.pendingCount > 1 { await Task.yield() }
            XCTAssertEqual(timeout.pendingCount, 1, "superseded card's timer was cancelled")
            XCTAssertEqual(model.confirmationID, secondID)

            timeout.fireFirst()
            let secondApproved = await secondTask.value
            XCTAssertFalse(secondApproved)
        }
    }

    // MARK: 7. Hidden from capture / broadcast during decision cards

    func testConfirmationHidesPanelFromCaptureEvenWhenBarCaptureConsentIsOn() async throws {
        XCTAssertFalse(studioMode.showConfirmationInCapture)
        XCTAssertEqual(panel.panelSharingTypeForTesting, .none)
        studioMode.showCommandBarInCapture = true
        XCTAssertEqual(panel.panelSharingTypeForTesting, .readOnly)

        // Risky action confirmation immediately hides panel from capture when confirmation consent is off and restores on close.
        let (id, task) = try await startConfirmation("Wyślij przelew 1 250 zł do Anna Nowak?")
        XCTAssertEqual(panel.panelSharingTypeForTesting, .none, "confirmation card must stay hidden while showConfirmationInCapture is off")
        XCTAssertTrue(model.confirmationPrivateInCapture)

        // Toggling bar capture consent, presentation mode, or bar appearance while card is up never exposes it.
        studioMode.showCommandBarInCapture = false
        studioMode.showCommandBarInCapture = true
        studioMode.isManual = true
        panel.setPresentationMode(true)
        settings.hybridBar.toggle()
        XCTAssertEqual(panel.panelSharingTypeForTesting, .none)
        XCTAssertTrue(model.confirmationPrivateInCapture)

        // Declining restores bar capture consent through the deferred reveal gate.
        event = click(at: now)
        model.onConfirmAnswer(id, false)
        let approved = await task.value
        XCTAssertFalse(approved)
        XCTAssertFalse(model.confirmationPrivateInCapture)
        XCTAssertEqual(panel.panelSharingTypeForTesting, .none, "visible bar reveal waits for captureRevealDelay")
        XCTAssertEqual(captureReveal.lastPendingDelay, CommandPanelController.captureRevealDelay)
        XCTAssertEqual(captureReveal.firePending(), 1)
        XCTAssertEqual(panel.panelSharingTypeForTesting, .readOnly)

        // Expiry also restores bar capture consent cleanly after the reveal delay.
        let (_, expiringTask) = try await startConfirmation("Send message?")
        XCTAssertEqual(panel.panelSharingTypeForTesting, .none)
        timeout.fireFirst()
        let expiredApproved = await expiringTask.value
        XCTAssertFalse(expiredApproved)
        XCTAssertEqual(panel.panelSharingTypeForTesting, .none)
        XCTAssertEqual(captureReveal.firePending(), 1)
        XCTAssertEqual(panel.panelSharingTypeForTesting, .readOnly)

        // Apple Speech consent card also stays out of capture while confirmation consent is off.
        XCTAssertNotNil(panel.requestAppleSpeechConsent())
        XCTAssertEqual(panel.panelSharingTypeForTesting, .none)
        panel.cancelAppleSpeechConsent()
        XCTAssertEqual(panel.panelSharingTypeForTesting, .none)
        XCTAssertEqual(captureReveal.firePending(), 1)
        XCTAssertEqual(panel.panelSharingTypeForTesting, .readOnly)

        studioMode.showCommandBarInCapture = false
        studioMode.isManual = false
        XCTAssertEqual(panel.panelSharingTypeForTesting, .none)

        // Enabling presentation mode or bar capture consent while a card is already open updates the private badge live
        // without exposing the panel while showConfirmationInCapture is off.
        let (liveID, liveTask) = try await startConfirmation("Publish draft?")
        XCTAssertFalse(model.confirmationPrivateInCapture)
        XCTAssertEqual(panel.panelSharingTypeForTesting, .none)
        studioMode.isManual = true
        XCTAssertTrue(model.confirmationPrivateInCapture)
        XCTAssertEqual(panel.panelSharingTypeForTesting, .none)
        studioMode.isManual = false
        XCTAssertFalse(model.confirmationPrivateInCapture)
        studioMode.showCommandBarInCapture = true
        XCTAssertTrue(model.confirmationPrivateInCapture)
        XCTAssertEqual(panel.panelSharingTypeForTesting, .none)
        event = click(at: now)
        model.onConfirmAnswer(liveID, false)
        let liveApproved = await liveTask.value
        XCTAssertFalse(liveApproved)
        XCTAssertEqual(panel.panelSharingTypeForTesting, .none)
        XCTAssertEqual(captureReveal.firePending(), 1)
        XCTAssertEqual(panel.panelSharingTypeForTesting, .readOnly)
        studioMode.showCommandBarInCapture = false
        XCTAssertEqual(panel.panelSharingTypeForTesting, .none)
    }

    func testAllFourCaptureConsentCombinationsForBarConversationConfirmationAndAppleSpeech() async throws {
        for hybrid in [false, true] {
            settings.hybridBar = hybrid
            for barAllowed in [false, true] {
                for confirmAllowed in [false, true] {
                    let expectedBar: NSWindow.SharingType = barAllowed ? .readOnly : .none
                    let expectedDecision: NSWindow.SharingType = confirmAllowed ? .readOnly : .none
                    let ctx = "hybrid=\(hybrid) bar=\(barAllowed) confirm=\(confirmAllowed)"

                    studioMode.showCommandBarInCapture = barAllowed
                    studioMode.showConfirmationInCapture = confirmAllowed
                    captureReveal.firePending()

                    // 1. Resting bar
                    XCTAssertEqual(panel.panelSharingTypeForTesting, expectedBar, "resting \(ctx)")

                    // 2. Bar with conversation
                    model.append(.user, "Open Mail")
                    model.append(.agent, "Opened Mail.")
                    captureReveal.firePending()
                    XCTAssertEqual(panel.panelSharingTypeForTesting, expectedBar, "conversation \(ctx)")

                    // 3. Action confirmation card depends ONLY on showConfirmationInCapture (deferred when .none -> .readOnly)
                    let (confirmID, confirmTask) = try await startConfirmation("Send email to jan@example.test?")
                    if confirmAllowed && !barAllowed {
                        XCTAssertEqual(panel.panelSharingTypeForTesting, .none, "confirm deferred before delay \(ctx)")
                        XCTAssertEqual(captureReveal.lastPendingDelay, CommandPanelController.captureRevealDelay, ctx)
                        XCTAssertEqual(captureReveal.firePending(), 1, ctx)
                    }
                    XCTAssertEqual(panel.panelSharingTypeForTesting, expectedDecision, "confirm \(ctx)")
                    XCTAssertEqual(model.confirmationPrivateInCapture, !confirmAllowed && barAllowed, "badge \(ctx)")

                    // 4. Closing confirmation restores bar visibility (deferred when .none -> .readOnly on visible window)
                    event = click(at: now)
                    model.onConfirmAnswer(confirmID, false)
                    _ = await confirmTask.value
                    if barAllowed && !confirmAllowed {
                        XCTAssertEqual(panel.panelSharingTypeForTesting, .none, "after confirm deferred \(ctx)")
                        XCTAssertEqual(captureReveal.firePending(), 1, ctx)
                    }
                    XCTAssertEqual(panel.panelSharingTypeForTesting, expectedBar, "after confirm \(ctx)")
                    XCTAssertFalse(model.confirmationPrivateInCapture, "badge cleared \(ctx)")

                    // 5. Apple Speech consent card uses the same showConfirmationInCapture switch
                    XCTAssertNotNil(panel.requestAppleSpeechConsent(), ctx)
                    if confirmAllowed && !barAllowed {
                        XCTAssertEqual(panel.panelSharingTypeForTesting, .none, "appleSpeech deferred \(ctx)")
                        XCTAssertEqual(captureReveal.firePending(), 1, ctx)
                    }
                    XCTAssertEqual(panel.panelSharingTypeForTesting, expectedDecision, "appleSpeech \(ctx)")
                    panel.cancelAppleSpeechConsent()
                    if barAllowed && !confirmAllowed {
                        XCTAssertEqual(panel.panelSharingTypeForTesting, .none, "after appleSpeech deferred \(ctx)")
                        XCTAssertEqual(captureReveal.firePending(), 1, ctx)
                    }
                    XCTAssertEqual(panel.panelSharingTypeForTesting, expectedBar, "after appleSpeech \(ctx)")

                    model.resetConversation(instruction: nil)
                }
            }
        }
    }

    func testSharingTypeOrderingPreventsLeaksInBothDirections() async throws {
        var events: [(String, NSWindow.SharingType, CommandBarSurface)] = []
        var subs: Set<AnyCancellable> = []
        panel.onPanelSharingTypeChangeForTesting = { [unowned self] sharing in
            events.append(("sharing:\(sharing == .readOnly ? "show" : "hide")", sharing, self.model.surface))
        }
        model.$surface.dropFirst().sink { [unowned self] surface in
            events.append(("surface:\(surface)", self.panel.panelSharingTypeForTesting, surface))
        }.store(in: &subs)
        model.$confirmation.dropFirst().sink { [unowned self] value in
            events.append(("confirm:\(value == nil ? "nil" : "set")", self.panel.panelSharingTypeForTesting, self.model.surface))
        }.store(in: &subs)
        model.$appleSpeechRequestID.dropFirst().sink { [unowned self] value in
            events.append(("speech:\(value == nil ? "nil" : "set")", self.panel.panelSharingTypeForTesting, self.model.surface))
        }.store(in: &subs)

        // Direction 1: bar=true, confirm=false (hides BEFORE showing question; clears BEFORE deferred bar reveal)
        studioMode.showCommandBarInCapture = true
        studioMode.showConfirmationInCapture = false
        model.append(.user, "Send draft")
        panel.show()
        events.removeAll()

        let (_, firstTask) = try await startConfirmation("Send message #1?")
        let hideBeforeFirst = try XCTUnwrap(events.firstIndex { $0.0 == "sharing:hide" }, "\(events)")
        let setFirst = try XCTUnwrap(events.firstIndex { $0.0 == "confirm:set" }, "\(events)")
        XCTAssertLessThan(hideBeforeFirst, setFirst, "must hide before setting confirmation: \(events)")
        XCTAssertFalse(events.contains { $0.0 == "sharing:show" }, "must not expose during open: \(events)")

        // Question after question must never expose the panel in between.
        events.removeAll()
        let (secondID, secondTask) = try await startConfirmation("Send message #2?")
        let firstApproved = await firstTask.value
        XCTAssertFalse(firstApproved)
        XCTAssertEqual(panel.panelSharingTypeForTesting, .none)
        XCTAssertFalse(events.contains { $0.0 == "sharing:show" }, "must not flicker to .readOnly between questions: \(events)")

        // Closing via decline clears confirmation BEFORE restoring .readOnly through the deferred reveal gate.
        events.removeAll()
        event = click(at: now)
        model.onConfirmAnswer(secondID, false)
        _ = await secondTask.value
        XCTAssertEqual(panel.panelSharingTypeForTesting, .none, "stays hidden until reveal delay elapses")
        XCTAssertEqual(captureReveal.firePending(), 1)
        let nilSecond = try XCTUnwrap(events.firstIndex { $0.0 == "confirm:nil" }, "\(events)")
        let showAfterSecond = try XCTUnwrap(events.firstIndex { $0.0 == "sharing:show" }, "\(events)")
        XCTAssertLessThan(nilSecond, showAfterSecond, "must clear confirmation before restoring bar visibility: \(events)")

        // Closing via Stop, Esc, and 60s expiry also clear before deferred reveal.
        for closer in ["stop", "esc", "timeout"] {
            let (_, task) = try await startConfirmation("Confirm \(closer)?")
            events.removeAll()
            switch closer {
            case "stop":
                event = nil
                model.onStop()
            case "esc":
                event = key(53, "\u{1b}", at: now)
                model.onEscape()
            default:
                timeout.fireFirst()
            }
            _ = await task.value
            XCTAssertEqual(panel.panelSharingTypeForTesting, .none, "\(closer) must defer reveal")
            XCTAssertEqual(captureReveal.firePending(), 1, closer)
            let nilIdx = try XCTUnwrap(events.firstIndex { $0.0 == "confirm:nil" }, "\(closer): \(events)")
            let showIdx = try XCTUnwrap(events.firstIndex { $0.0 == "sharing:show" }, "\(closer): \(events)")
            XCTAssertLessThan(nilIdx, showIdx, "\(closer) must clear before reveal: \(events)")
        }

        // Apple Speech consent (bar=true, confirm=false)
        events.removeAll()
        XCTAssertNotNil(panel.requestAppleSpeechConsent())
        let hideBeforeSpeech = try XCTUnwrap(events.firstIndex { $0.0 == "sharing:hide" }, "\(events)")
        let setSpeech = try XCTUnwrap(events.firstIndex { $0.0 == "speech:set" }, "\(events)")
        XCTAssertLessThan(hideBeforeSpeech, setSpeech, "must hide before setting Apple Speech card: \(events)")

        events.removeAll()
        panel.cancelAppleSpeechConsent()
        XCTAssertEqual(panel.panelSharingTypeForTesting, .none)
        XCTAssertEqual(captureReveal.firePending(), 1)
        let nilSpeech = try XCTUnwrap(events.firstIndex { $0.0 == "speech:nil" }, "\(events)")
        let showAfterSpeech = try XCTUnwrap(events.firstIndex { $0.0 == "sharing:show" }, "\(events)")
        XCTAssertLessThan(nilSpeech, showAfterSpeech, "must clear Apple Speech card before restoring bar: \(events)")

        // Direction 2: bar=false, confirm=true (sets question BEFORE deferred reveal; hides BEFORE clearing question)
        studioMode.showCommandBarInCapture = false
        studioMode.showConfirmationInCapture = true
        XCTAssertEqual(panel.panelSharingTypeForTesting, .none)
        events.removeAll()

        let (_, rev1Task) = try await startConfirmation("Visible question #1?")
        XCTAssertEqual(panel.panelSharingTypeForTesting, .none, "must defer reveal of confirmation card")
        XCTAssertEqual(captureReveal.firePending(), 1)
        let setRev1 = try XCTUnwrap(events.firstIndex { $0.0 == "confirm:set" }, "\(events)")
        let showRev1 = try XCTUnwrap(events.firstIndex { $0.0 == "sharing:show" }, "\(events)")
        XCTAssertLessThan(setRev1, showRev1, "must set question before revealing panel: \(events)")
        XCTAssertEqual(panel.panelSharingTypeForTesting, .readOnly)

        // Question after question hides BEFORE clearing old question and reveals AFTER setting new question.
        events.removeAll()
        let (rev2ID, rev2Task) = try await startConfirmation("Visible question #2?")
        _ = await rev1Task.value
        XCTAssertEqual(panel.panelSharingTypeForTesting, .none)
        XCTAssertEqual(captureReveal.firePending(), 1)
        let hideBetween = try XCTUnwrap(events.firstIndex { $0.0 == "sharing:hide" }, "\(events)")
        let nilRev1 = try XCTUnwrap(events.firstIndex { $0.0 == "confirm:nil" }, "\(events)")
        let setRev2 = try XCTUnwrap(events.firstIndex { $0.0 == "confirm:set" }, "\(events)")
        let showRev2 = try XCTUnwrap(events.lastIndex { $0.0 == "sharing:show" }, "\(events)")
        XCTAssertLessThan(hideBetween, nilRev1, "must hide before clearing old question: \(events)")
        XCTAssertLessThan(setRev2, showRev2, "must set new question before revealing: \(events)")
        XCTAssertEqual(panel.panelSharingTypeForTesting, .readOnly)

        // Closing via decline hides BEFORE clearing question (zero frame with ordinary content exposed).
        events.removeAll()
        event = click(at: now)
        model.onConfirmAnswer(rev2ID, false)
        _ = await rev2Task.value
        let hideBeforeNil = try XCTUnwrap(events.firstIndex { $0.0 == "sharing:hide" }, "\(events)")
        let nilRev2 = try XCTUnwrap(events.firstIndex { $0.0 == "confirm:nil" }, "\(events)")
        XCTAssertLessThan(hideBeforeNil, nilRev2, "must hide BEFORE clearing question so ordinary content never leaks: \(events)")
        XCTAssertEqual(panel.panelSharingTypeForTesting, .none)

        // Closing via Stop, Esc, Hide, and 60s expiry all hide BEFORE clearing question.
        for closer in ["stop", "esc", "hide", "timeout"] {
            panel.show()
            let (_, task) = try await startConfirmation("Visible \(closer)?")
            XCTAssertEqual(captureReveal.firePending(), 1, closer)
            XCTAssertEqual(panel.panelSharingTypeForTesting, .readOnly, closer)
            events.removeAll()
            switch closer {
            case "stop":
                event = nil
                model.onStop()
            case "esc":
                event = key(53, "\u{1b}", at: now)
                model.onEscape()
            case "hide":
                panel.hide()
            default:
                timeout.fireFirst()
            }
            _ = await task.value
            let hideIdx = try XCTUnwrap(events.firstIndex { $0.0 == "sharing:hide" }, "\(closer): \(events)")
            let nilIdx = try XCTUnwrap(events.firstIndex { $0.0 == "confirm:nil" }, "\(closer): \(events)")
            XCTAssertLessThan(hideIdx, nilIdx, "\(closer) must hide BEFORE clearing question: \(events)")
            XCTAssertEqual(panel.panelSharingTypeForTesting, .none, closer)
        }

        // Apple Speech consent (bar=false, confirm=true)
        events.removeAll()
        XCTAssertNotNil(panel.requestAppleSpeechConsent())
        XCTAssertEqual(panel.panelSharingTypeForTesting, .none)
        XCTAssertEqual(captureReveal.firePending(), 1)
        let speechSetIdx = try XCTUnwrap(events.firstIndex { $0.0 == "speech:set" }, "\(events)")
        let speechShowIdx = try XCTUnwrap(events.firstIndex { $0.0 == "sharing:show" }, "\(events)")
        XCTAssertLessThan(speechSetIdx, speechShowIdx, "must set Apple Speech before revealing: \(events)")

        events.removeAll()
        panel.cancelAppleSpeechConsent()
        let hideBeforeSpeechNil = try XCTUnwrap(events.firstIndex { $0.0 == "sharing:hide" }, "\(events)")
        let speechNilIdx = try XCTUnwrap(events.firstIndex { $0.0 == "speech:nil" }, "\(events)")
        XCTAssertLessThan(hideBeforeSpeechNil, speechNilIdx, "must hide BEFORE clearing Apple Speech card: \(events)")
        XCTAssertEqual(panel.panelSharingTypeForTesting, .none)
    }

    func testTogglingConfirmationCaptureDuringOpenQuestionUpdatesVisibilityAndBadge() async throws {
        studioMode.showCommandBarInCapture = true
        studioMode.showConfirmationInCapture = false
        let (id, task) = try await startConfirmation("Post update?")
        XCTAssertEqual(panel.panelSharingTypeForTesting, .none)
        XCTAssertTrue(model.confirmationPrivateInCapture)

        // Allowing confirmation clears the badge right away (target state, no flicker) and reveals after the delay.
        studioMode.showConfirmationInCapture = true
        XCTAssertFalse(model.confirmationPrivateInCapture, "badge shows target state during deferred wait")
        XCTAssertEqual(panel.panelSharingTypeForTesting, .none, "toggling consent on an open card still waits for reveal delay")
        XCTAssertEqual(captureReveal.firePending(), 1)
        XCTAssertEqual(panel.panelSharingTypeForTesting, .readOnly)

        // Disabling bar consent does NOT hide the allowed confirmation card (field is empty).
        studioMode.showCommandBarInCapture = false
        XCTAssertEqual(panel.panelSharingTypeForTesting, .readOnly)
        XCTAssertFalse(model.confirmationPrivateInCapture)

        // Revoking confirmation consent hides the card immediately (badge stays off while neither bar nor presentation is active).
        studioMode.showConfirmationInCapture = false
        XCTAssertEqual(panel.panelSharingTypeForTesting, .none)
        XCTAssertFalse(model.confirmationPrivateInCapture)

        // Turning on presentation mode while hidden turns the badge on; allowing confirmation turns it off and schedules reveal.
        studioMode.isManual = true
        XCTAssertTrue(model.confirmationPrivateInCapture)
        studioMode.showConfirmationInCapture = true
        XCTAssertFalse(model.confirmationPrivateInCapture)
        XCTAssertEqual(panel.panelSharingTypeForTesting, .none)
        XCTAssertEqual(captureReveal.firePending(), 1)
        XCTAssertEqual(panel.panelSharingTypeForTesting, .readOnly)

        // Declining while bar is hidden and confirmation is allowed hides the panel again.
        event = click(at: now)
        model.onConfirmAnswer(id, false)
        _ = await task.value
        XCTAssertEqual(panel.panelSharingTypeForTesting, .none)
        XCTAssertFalse(model.confirmationPrivateInCapture)
    }

    func testCaptureRevealGateDefersDecisionAndVisibleRevealsAndGuardsGeneration() async throws {
        // Off-screen regular bar reveals immediately without scheduling a deferred reveal.
        XCTAssertFalse(panel.isVisible)
        studioMode.showCommandBarInCapture = true
        XCTAssertEqual(panel.panelSharingTypeForTesting, .readOnly)
        XCTAssertEqual(captureReveal.entries.count, 0)
        studioMode.showCommandBarInCapture = false
        XCTAssertEqual(panel.panelSharingTypeForTesting, .none)

        // Decision cards ALWAYS defer even when the panel starts off-screen.
        studioMode.showConfirmationInCapture = true
        let (confirmID, confirmTask) = try await startConfirmation("Send report?")
        XCTAssertEqual(panel.panelSharingTypeForTesting, .none, "off-screen confirmation must still defer reveal")
        XCTAssertEqual(captureReveal.pendingCount, 1)
        XCTAssertEqual(captureReveal.lastPendingDelay, CommandPanelController.captureRevealDelay)
        XCTAssertFalse(model.confirmationPrivateInCapture, "badge must not flicker during deferred wait")

        // Subsequent applyCaptureVisibility calls during wait must neither reveal early nor lose the reveal.
        panel.setPresentationMode(true)
        panel.show()
        XCTAssertEqual(panel.panelSharingTypeForTesting, .none)
        XCTAssertEqual(captureReveal.pendingCount, 1)

        // Revoking consent supersedes and cancels the pending reveal; even a stale callback must never expose the panel.
        let staleIndex = captureReveal.entries.count - 1
        studioMode.showConfirmationInCapture = false
        XCTAssertEqual(panel.panelSharingTypeForTesting, .none)
        XCTAssertTrue(captureReveal.entries[staleIndex].cancelled)
        captureReveal.fireStale(at: staleIndex)
        XCTAssertEqual(panel.panelSharingTypeForTesting, .none, "stale callback must be ignored by generation guard")

        // Re-enabling consent schedules a fresh reveal that actually lands when fired.
        studioMode.showConfirmationInCapture = true
        XCTAssertEqual(panel.panelSharingTypeForTesting, .none)
        XCTAssertEqual(captureReveal.pendingCount, 1)
        XCTAssertEqual(captureReveal.firePending(), 1)
        XCTAssertEqual(panel.panelSharingTypeForTesting, .readOnly)

        event = click(at: now)
        model.onConfirmAnswer(confirmID, false)
        _ = await confirmTask.value
        XCTAssertEqual(panel.panelSharingTypeForTesting, .none)

        // Apple Speech consent card starting off-screen also defers by captureRevealDelay.
        panel.hide()
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertFalse(panel.isVisible)
        captureReveal.reset()
        XCTAssertNotNil(panel.requestAppleSpeechConsent())
        XCTAssertEqual(panel.panelSharingTypeForTesting, .none, "off-screen Apple Speech card must still defer reveal")
        XCTAssertEqual(captureReveal.pendingCount, 1)
        XCTAssertEqual(captureReveal.lastPendingDelay, CommandPanelController.captureRevealDelay)
        XCTAssertEqual(captureReveal.firePending(), 1)
        XCTAssertEqual(panel.panelSharingTypeForTesting, .readOnly)
        panel.cancelAppleSpeechConsent()
        XCTAssertEqual(panel.panelSharingTypeForTesting, .none)
    }

    func testCaptureRevealGateKeepsHiddenDuringFadeOutAndDefersShowMidFade() async throws {
        studioMode.showCommandBarInCapture = true
        studioMode.showConfirmationInCapture = false
        panel.show()
        XCTAssertEqual(panel.panelSharingTypeForTesting, .readOnly)

        // 1. Hiding while a hidden confirmation is open keeps `.none` through fade-out and schedules no reveal mid-fade.
        let (_, fadeTask) = try await startConfirmation("Send private email?")
        XCTAssertEqual(panel.panelSharingTypeForTesting, .none)
        captureReveal.reset()

        panel.hide()
        _ = await fadeTask.value
        XCTAssertEqual(panel.panelSharingTypeForTesting, .none, "must stay hidden during fade-out")
        XCTAssertEqual(captureReveal.pendingCount, 0, "must not schedule a reveal while fading out")
        captureReveal.firePending()
        XCTAssertEqual(panel.panelSharingTypeForTesting, .none)

        // Once the bar is off screen the reveal still waits: shown again right away, it could carry the card's last rows.
        for _ in 0..<40 where captureReveal.pendingCount == 0 {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertFalse(panel.isVisible)
        XCTAssertEqual(panel.panelSharingTypeForTesting, .none, "must not reveal while the card may still be fading")
        panel.show()
        XCTAssertEqual(panel.panelSharingTypeForTesting, .none, "show() right after the fade must not reveal at once")
        XCTAssertEqual(captureReveal.firePending(), 1)
        XCTAssertEqual(panel.panelSharingTypeForTesting, .readOnly)
        now += 5

        // 2. Calling show() mid-fade must NOT reveal immediately; it must defer through the reveal gate.
        panel.show()
        let (_, midFadeTask) = try await startConfirmation("Send second email?")
        XCTAssertEqual(panel.panelSharingTypeForTesting, .none)
        captureReveal.reset()

        panel.hide()
        _ = await midFadeTask.value
        XCTAssertEqual(panel.panelSharingTypeForTesting, .none)
        panel.show()
        XCTAssertEqual(panel.panelSharingTypeForTesting, .none, "show() mid-fade must not bypass deferred reveal")
        XCTAssertEqual(captureReveal.pendingCount, 1)
        XCTAssertEqual(captureReveal.lastPendingDelay, CommandPanelController.captureRevealDelay)
        XCTAssertEqual(captureReveal.firePending(), 1)
        XCTAssertEqual(panel.panelSharingTypeForTesting, .readOnly)
    }

    func testTheRevealDelayDoesNotCountTimeTheMainThreadStandsStill() async throws {
        let keys = APIKeyStore(allowsEnvironment: false, environment: { [:] }, address: { _ in nil })
        keys.usesKeychain = false
        let schedule = CommandPanelController(settings: settings, offscreen: true, keys: keys, studioMode: studioMode,
                                              codexAccounts: CodexAccountTracker()).scheduleCaptureReveal
        var fired = 0
        _ = schedule(0.5) { fired += 1 }
        let cancel = schedule(0.5) { fired += 100 }
        cancel()
        try await Task.sleep(for: .milliseconds(20))
        Self.blockMainThread(for: 0.7)
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(fired, 0, "a stalled main thread must not use up the delay")
        for _ in 0..<100 where fired == 0 { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertEqual(fired, 1)
    }

    private static func blockMainThread(for seconds: TimeInterval) { Thread.sleep(forTimeInterval: seconds) }

    func testCaptureRevealGateDefersStopAppleSpeechAnswerAndResetsOnSurfaceChange() async throws {
        studioMode.showCommandBarInCapture = true
        studioMode.showConfirmationInCapture = false
        panel.show()

        // 1. Stop must not bypass the deferred reveal gate.
        let (_, stopTask) = try await startConfirmation("Run command?")
        XCTAssertEqual(panel.panelSharingTypeForTesting, .none)
        captureReveal.reset()
        event = nil
        model.onStop()
        _ = await stopTask.value
        XCTAssertEqual(panel.panelSharingTypeForTesting, .none, "Stop must not reveal immediately")
        XCTAssertEqual(captureReveal.pendingCount, 1)
        XCTAssertEqual(captureReveal.firePending(), 1)
        XCTAssertEqual(panel.panelSharingTypeForTesting, .readOnly)

        // 2. Answering Apple Speech consent (which updates settings.$appleSpeechConsent) must not bypass deferral.
        XCTAssertNotNil(panel.requestAppleSpeechConsent())
        XCTAssertEqual(panel.panelSharingTypeForTesting, .none)
        captureReveal.reset()
        panel.cancelAppleSpeechConsent()
        settings.setAppleSpeechConsent(.granted)
        XCTAssertEqual(panel.panelSharingTypeForTesting, .none, "Apple Speech setting update must not reveal immediately")
        XCTAssertEqual(captureReveal.pendingCount, 1)
        XCTAssertEqual(captureReveal.firePending(), 1)
        XCTAssertEqual(panel.panelSharingTypeForTesting, .readOnly)
        settings.setAppleSpeechConsent(.undecided)

        // 3. Changing `model.surface` while waiting restarts the reveal delay from zero and invalidates the old timer.
        let (surfaceID, surfaceTask) = try await startConfirmation("Approve action?")
        XCTAssertEqual(panel.panelSharingTypeForTesting, .none)
        captureReveal.reset()
        event = click(at: now)
        model.onConfirmAnswer(surfaceID, false)
        _ = await surfaceTask.value
        XCTAssertEqual(panel.panelSharingTypeForTesting, .none)
        XCTAssertEqual(captureReveal.entries.count, 1)
        XCTAssertEqual(captureReveal.pendingCount, 1)

        // Surface changes from .resting -> .working mid-wait: old reveal cancelled, fresh reveal scheduled.
        model.phase = .thinking
        XCTAssertEqual(model.surface, .working)
        XCTAssertEqual(panel.panelSharingTypeForTesting, .none, "surface change mid-wait must not reveal early")
        XCTAssertTrue(captureReveal.entries[0].cancelled, "surface change must cancel previous reveal")
        XCTAssertEqual(captureReveal.entries.count, 2, "surface change must schedule a fresh reveal")
        XCTAssertEqual(captureReveal.pendingCount, 1)
        XCTAssertEqual(captureReveal.lastPendingDelay, CommandPanelController.captureRevealDelay)

        // Firing the stale first timer must NOT reveal; firing the new timer reveals.
        captureReveal.fireStale(at: 0)
        XCTAssertEqual(panel.panelSharingTypeForTesting, .none, "superseded reveal before surface change must not land")
        XCTAssertEqual(captureReveal.firePending(), 1)
        XCTAssertEqual(panel.panelSharingTypeForTesting, .readOnly)
        model.phase = .idle
    }

    func testConfirmationDraftDictationAndIMEHidePanelAndUpdateBadge() async throws {
        // Confirmation allowed, bar hidden, presentation mode off: tests B2 and the new badge case.
        studioMode.showCommandBarInCapture = false
        studioMode.showConfirmationInCapture = true
        studioMode.isManual = false
        studioMode.isRecording = false

        // 1. Existing draft keeps confirmation hidden from the start and shows the private badge.
        model.input = "SZKIC prywatny"
        let (draftID, draftTask) = try await startConfirmation("Send email?")
        XCTAssertEqual(panel.panelSharingTypeForTesting, .none, "draft must hide confirmation when bar is hidden")
        XCTAssertEqual(captureReveal.pendingCount, 0)
        XCTAssertTrue(model.confirmationPrivateInCapture, "badge must tell truth when draft hides an allowed question")

        // Clearing the draft clears the badge immediately (no flicker) and reveals through the deferred gate.
        model.input = ""
        XCTAssertFalse(model.confirmationPrivateInCapture, "badge shows target state during deferred wait")
        XCTAssertEqual(panel.panelSharingTypeForTesting, .none, "clearing draft must go through deferred reveal gate")
        XCTAssertEqual(captureReveal.pendingCount, 1)
        XCTAssertEqual(captureReveal.lastPendingDelay, CommandPanelController.captureRevealDelay)
        XCTAssertEqual(captureReveal.firePending(), 1)
        XCTAssertEqual(panel.panelSharingTypeForTesting, .readOnly)

        // 2. First typed character hides the panel BEFORE text is inserted/drawn into the field editor.
        panel.focusInput()
        try focusTheField()
        let field = try XCTUnwrap(model.textField)
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        XCTAssertTrue(editor.shouldChangeText(in: NSRange(location: 0, length: 0), replacementString: "a"))
        XCTAssertEqual(panel.panelSharingTypeForTesting, .none, "first typed character must hide window before drawing")
        XCTAssertTrue(model.confirmationPrivateInCapture)
        model.input = "a"
        model.input = ""
        XCTAssertEqual(panel.panelSharingTypeForTesting, .none)
        XCTAssertEqual(captureReveal.firePending(), 1)
        XCTAssertEqual(panel.panelSharingTypeForTesting, .readOnly)

        // 3. Uncommitted IME marked text hides the panel even while model.input stays empty.
        XCTAssertTrue(model.input.isEmpty)
        editor.setMarkedText("あ", selectedRange: NSRange(location: 1, length: 0),
                             replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(editor.hasMarkedText())
        XCTAssertTrue(model.input.isEmpty, "IME marked text has not committed to model.input yet")
        XCTAssertEqual(panel.panelSharingTypeForTesting, .none, "IME marked text must hide confirmation immediately")
        XCTAssertTrue(model.confirmationPrivateInCapture)
        // The badge redraws the card: that must not end the composition.
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(editor.hasMarkedText(), "redrawing the card must leave the composition alone")
        // Cancelling IME composition (clearing marked text with empty field) returns via the deferred reveal gate.
        editor.setMarkedText("", selectedRange: NSRange(location: 0, length: 0),
                             replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertFalse(editor.hasMarkedText())
        XCTAssertTrue(model.input.isEmpty)
        XCTAssertFalse(model.confirmationPrivateInCapture)
        XCTAssertEqual(panel.panelSharingTypeForTesting, .none, "ending IME composition returns via deferred reveal gate")
        XCTAssertEqual(captureReveal.firePending(), 1)
        XCTAssertEqual(panel.panelSharingTypeForTesting, .readOnly)

        // Committing IME composition via unmarkText() keeps the panel hidden because text is now in the field.
        editor.setMarkedText("あ", selectedRange: NSRange(location: 1, length: 0),
                             replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertEqual(panel.panelSharingTypeForTesting, .none)
        editor.unmarkText()
        XCTAssertFalse(editor.hasMarkedText())
        XCTAssertEqual(panel.panelSharingTypeForTesting, .none, "committed IME text must keep confirmation hidden")
        XCTAssertTrue(model.confirmationPrivateInCapture)
        model.input = ""
        XCTAssertFalse(model.confirmationPrivateInCapture)
        XCTAssertEqual(panel.panelSharingTypeForTesting, .none)
        XCTAssertEqual(captureReveal.firePending(), 1)
        XCTAssertEqual(panel.panelSharingTypeForTesting, .readOnly)

        // 4. Listening and live transcript hide the panel immediately and reveal via the gate once ended.
        panel.setListening(true)
        XCTAssertEqual(panel.panelSharingTypeForTesting, .none, "listening must hide confirmation when bar is hidden")
        XCTAssertTrue(model.confirmationPrivateInCapture)
        panel.setListening(false)
        XCTAssertFalse(model.confirmationPrivateInCapture)
        XCTAssertEqual(panel.panelSharingTypeForTesting, .none)
        XCTAssertEqual(captureReveal.firePending(), 1)
        XCTAssertEqual(panel.panelSharingTypeForTesting, .readOnly)

        panel.setLiveTranscript("MOWIE prywatnie")
        XCTAssertEqual(panel.panelSharingTypeForTesting, .none, "live transcript must hide confirmation when bar is hidden")
        XCTAssertTrue(model.confirmationPrivateInCapture)
        panel.setLiveTranscript(nil)
        XCTAssertFalse(model.confirmationPrivateInCapture)
        XCTAssertEqual(panel.panelSharingTypeForTesting, .none)
        XCTAssertEqual(captureReveal.firePending(), 1)
        XCTAssertEqual(panel.panelSharingTypeForTesting, .readOnly)

        // 5. When bar capture IS allowed too, draft and listening do not hide the confirmation.
        studioMode.showCommandBarInCapture = true
        model.input = "public draft"
        panel.setListening(true)
        XCTAssertEqual(panel.panelSharingTypeForTesting, .readOnly)
        XCTAssertFalse(model.confirmationPrivateInCapture)
        panel.setListening(false)
        studioMode.showCommandBarInCapture = false
        XCTAssertEqual(panel.panelSharingTypeForTesting, .none, "turning off bar consent while draft exists hides immediately")
        XCTAssertTrue(model.confirmationPrivateInCapture)

        event = click(at: now)
        model.onConfirmAnswer(draftID, false)
        _ = await draftTask.value
        XCTAssertEqual(panel.panelSharingTypeForTesting, .none)

        // 6. Apple Speech card has no text field, so a draft in model.input does not block revealing it.
        XCTAssertEqual(model.input, "public draft")
        captureReveal.reset()
        XCTAssertNotNil(panel.requestAppleSpeechConsent())
        XCTAssertEqual(panel.panelSharingTypeForTesting, .none)
        XCTAssertEqual(captureReveal.firePending(), 1)
        XCTAssertEqual(panel.panelSharingTypeForTesting, .readOnly)
        panel.cancelAppleSpeechConsent()
        model.input = ""
    }

    // MARK: 8. Escape, Stop, Hide, Connection change, and Steer

    func testEscapeStopHideConnectionAndSteerDeclineConfirmation() async throws {
        // Escape declines immediately, even before the 0.4 s approval delay.
        do {
            let shownAt = now
            let (_, task) = try await startConfirmation("Send now?")
            now = shownAt + 0.05
            event = key(53, "\u{1b}", at: now)
            model.onEscape()
            let approved = await task.value
            XCTAssertFalse(approved)
        }

        // Stop declines and notifies delegate.
        do {
            let (_, task) = try await startConfirmation("Delete files?")
            event = nil
            model.onStop()
            let approved = await task.value
            XCTAssertFalse(approved)
            XCTAssertEqual(delegate.stops, 1)
        }

        // Hiding declines.
        do {
            let (_, task) = try await startConfirmation("Submit form?")
            panel.hide()
            let approved = await task.value
            XCTAssertFalse(approved)
        }

        // Connection change declines.
        do {
            let (_, task) = try await startConfirmation("Post reply?")
            panel.connectionChanged(unsent: nil)
            let approved = await task.value
            XCTAssertFalse(approved)
        }

        // Whitespace-only input clears input without approving; real steer declines and submits steer; synthetic steer ignored.
        do {
            panel.focusInput()
            let (id, task) = try await startConfirmation("Send email to Anna?")
            now += 1
            model.input = "   "
            event = key(36, "\r", at: now)
            model.onReturn()
            XCTAssertEqual(model.confirmationID, id, "whitespace never approves")
            XCTAssertEqual(model.input, "")

            model.input = "Wyślij do Jana zamiast do Anny"
            event = try agentKey(36)
            model.onReturn()
            XCTAssertEqual(model.confirmationID, id, "synthetic Return never steers")
            XCTAssertEqual(delegate.submitted, [])

            event = key(36, "\r", at: now)
            model.onReturn()
            let approved = await task.value
            XCTAssertFalse(approved, "typed steer declines the confirmation")
            XCTAssertEqual(delegate.submitted, ["Wyślij do Jana zamiast do Anny"])
        }
    }

    // MARK: 9. Isolation with SpeechConsent and Classic/Hybrid bars

    func testConfirmationDoesNotInterfereWithSpeechConsentCardAndWorksInHybridBar() async throws {
        for hybrid in [false, true] {
            settings.hybridBar = hybrid
            let speechID = try XCTUnwrap(panel.requestAppleSpeechConsent())
            let (confirmID, task) = try await startConfirmation("Delete item?")
            defer { task.cancel() }

            XCTAssertNil(model.appleSpeechRequestID, "confirmation replaces speech card without granting")
            XCTAssertEqual(settings.appleSpeechConsent, .undecided)
            XCTAssertNil(panel.requestAppleSpeechConsent(), "speech card never pushes aside active confirmation")
            XCTAssertEqual(model.surface, .confirming)
            XCTAssertFalse(model.usesHybridCard, "hybrid=\(hybrid): confirmation uses dedicated confirming sheet")

            now += 1
            event = click(at: now)
            model.onAppleSpeechAnswer(speechID, .allow)
            XCTAssertEqual(settings.appleSpeechConsent, .undecided)
            XCTAssertEqual(model.confirmationID, confirmID)

            event = click(at: now)
            model.onConfirmAnswer(confirmID, true)
            let approved = await task.value
            XCTAssertTrue(approved)
            XCTAssertEqual(settings.appleSpeechConsent, .undecided)
        }
    }

    // MARK: 10. Pure ActionConfirmationInput rules

    func testActionConfirmationInputPureRules() {
        typealias Input = ActionConfirmationInput
        let shownAt: TimeInterval = 100
        let minAge: TimeInterval = 0.4
        let limit: TimeInterval = 60

        XCTAssertFalse(Input.isExpired(shownAt: shownAt, now: 159.99, timeout: limit))
        XCTAssertTrue(Input.isExpired(shownAt: shownAt, now: 160.0, timeout: limit))
        XCTAssertTrue(Input.isExpired(shownAt: shownAt, now: 200.0, timeout: limit))

        // Button rules.
        XCTAssertTrue(Input.admitsButton(Input(kind: .click, timestamp: 100.4), shownAt: shownAt, now: 100.4,
                                         voiceOver: false, minimumAge: minAge, timeout: limit))
        XCTAssertFalse(Input.admitsButton(Input(kind: .click, timestamp: 100.39), shownAt: shownAt, now: 100.39,
                                          voiceOver: false, minimumAge: minAge, timeout: limit))
        XCTAssertTrue(Input.admitsButton(Input(kind: .click, timestamp: 159.99), shownAt: shownAt, now: 159.99,
                                         voiceOver: false, minimumAge: minAge, timeout: limit))
        XCTAssertFalse(Input.admitsButton(Input(kind: .click, timestamp: 160.0), shownAt: shownAt, now: 160.0,
                                          voiceOver: false, minimumAge: minAge, timeout: limit))
        XCTAssertFalse(Input.admitsButton(Input(kind: .click, timestamp: 101, isSynthetic: true), shownAt: shownAt,
                                          now: 101, voiceOver: true, minimumAge: minAge, timeout: limit))
        XCTAssertFalse(Input.admitsButton(Input(kind: .returnKey, timestamp: 101), shownAt: shownAt, now: 101,
                                          voiceOver: false, minimumAge: minAge, timeout: limit))
        XCTAssertTrue(Input.admitsButton(Input(kind: .space, timestamp: 101), shownAt: shownAt, now: 101,
                                         voiceOver: false, minimumAge: minAge, timeout: limit))
        XCTAssertFalse(Input.admitsButton(Input(kind: .space, timestamp: 101, isRepeat: true), shownAt: shownAt,
                                          now: 101, voiceOver: false, minimumAge: minAge, timeout: limit))
        XCTAssertTrue(Input.admitsButton(nil, shownAt: shownAt, now: 101, voiceOver: true,
                                         minimumAge: minAge, timeout: limit))
        XCTAssertFalse(Input.admitsButton(nil, shownAt: shownAt, now: 160, voiceOver: true,
                                          minimumAge: minAge, timeout: limit))
        XCTAssertFalse(Input.admitsButton(Input(kind: .click, timestamp: 99), shownAt: shownAt, now: 99,
                                          voiceOver: true, minimumAge: minAge, timeout: limit))

        // Return rules.
        XCTAssertTrue(Input.admitsReturn(Input(kind: .returnKey, timestamp: 100.4), shownAt: shownAt, now: 100.4,
                                         minimumAge: minAge, timeout: limit))
        XCTAssertTrue(Input.admitsReturn(Input(kind: .returnKey, timestamp: 159.99), shownAt: shownAt, now: 159.99,
                                         minimumAge: minAge, timeout: limit))
        XCTAssertFalse(Input.admitsReturn(Input(kind: .returnKey, timestamp: 160.0), shownAt: shownAt, now: 160.0,
                                          minimumAge: minAge, timeout: limit))
        XCTAssertFalse(Input.admitsReturn(Input(kind: .returnKey, timestamp: 100.39), shownAt: shownAt, now: 100.5,
                                          minimumAge: minAge, timeout: limit))
        XCTAssertFalse(Input.admitsReturn(Input(kind: .returnKey, timestamp: 99.9), shownAt: shownAt, now: 100.5,
                                          minimumAge: minAge, timeout: limit))
        XCTAssertFalse(Input.admitsReturn(Input(kind: .returnKey, timestamp: 101, isRepeat: true), shownAt: shownAt,
                                          now: 101, minimumAge: minAge, timeout: limit))
        XCTAssertFalse(Input.admitsReturn(Input(kind: .returnKey, timestamp: 101, isSynthetic: true), shownAt: shownAt,
                                          now: 101, minimumAge: minAge, timeout: limit))
        XCTAssertFalse(Input.admitsReturn(Input(kind: .returnKey, timestamp: 100.5), shownAt: shownAt, now: 102.0,
                                          minimumAge: minAge, timeout: limit))
        XCTAssertFalse(Input.admitsReturn(Input(kind: .returnKey, timestamp: 102.0), shownAt: shownAt, now: 101.0,
                                          minimumAge: minAge, timeout: limit))
        XCTAssertFalse(Input.admitsReturn(Input(kind: .otherKey, timestamp: 101), shownAt: shownAt, now: 101,
                                          minimumAge: minAge, timeout: limit))
        XCTAssertFalse(Input.admitsReturn(nil, shownAt: shownAt, now: 101, minimumAge: minAge, timeout: limit))
    }
}
