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

    override func setUp() async throws {
        suite = "app.glide.tests.action-confirm-panel-\(UUID().uuidString)"
        defaults = try XCTUnwrap(InMemoryDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        settings = AppSettings(defaults: defaults, preferredLanguages: ["en-US"])
        settings.cliInstallCheck = { _ in false }
        studioMode = GlideStudioMode(defaults: defaults)
        timeout = ControlledTimeout()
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
    }

    override func tearDown() async throws {
        panel.hide()
        timeout.cancelAll()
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

    private func startConfirmation(_ question: String) async throws -> (id: UUID, task: Task<Bool, Never>) {
        let prior = timeout.requestedDurations.count
        let task = Task { @MainActor in
            await self.panel.agentConfirm(question)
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
        XCTAssertEqual(panel.panelSharingTypeForTesting, .none)
        studioMode.showCommandBarInCapture = true
        XCTAssertEqual(panel.panelSharingTypeForTesting, .readOnly)

        // Risky action confirmation immediately hides panel from capture and restores on close.
        let (id, task) = try await startConfirmation("Wyślij przelew 1 250 zł do Anna Nowak?")
        XCTAssertEqual(panel.panelSharingTypeForTesting, .none, "confirmation card must never be exposed in capture")
        XCTAssertTrue(model.confirmationPrivateInCapture)

        // Toggling capture consent, presentation mode, or bar appearance while card is up never exposes it.
        studioMode.showCommandBarInCapture = false
        studioMode.showCommandBarInCapture = true
        studioMode.isManual = true
        panel.setPresentationMode(true)
        settings.hybridBar.toggle()
        XCTAssertEqual(panel.panelSharingTypeForTesting, .none)
        XCTAssertTrue(model.confirmationPrivateInCapture)

        // Declining restores capture consent cleanly.
        event = click(at: now)
        model.onConfirmAnswer(id, false)
        let approved = await task.value
        XCTAssertFalse(approved)
        XCTAssertFalse(model.confirmationPrivateInCapture)
        XCTAssertEqual(panel.panelSharingTypeForTesting, .readOnly)

        // Expiry also restores capture consent cleanly.
        let (_, expiringTask) = try await startConfirmation("Send message?")
        XCTAssertEqual(panel.panelSharingTypeForTesting, .none)
        timeout.fireFirst()
        let expiredApproved = await expiringTask.value
        XCTAssertFalse(expiredApproved)
        XCTAssertEqual(panel.panelSharingTypeForTesting, .readOnly)

        // Apple Speech consent card also stays out of capture while open.
        XCTAssertNotNil(panel.requestAppleSpeechConsent())
        XCTAssertEqual(panel.panelSharingTypeForTesting, .none)
        panel.cancelAppleSpeechConsent()
        XCTAssertEqual(panel.panelSharingTypeForTesting, .readOnly)

        studioMode.showCommandBarInCapture = false
        studioMode.isManual = false
        XCTAssertEqual(panel.panelSharingTypeForTesting, .none)

        // Enabling presentation mode or capture consent while a card is already open updates the private badge live
        // without ever exposing the panel.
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
        XCTAssertEqual(panel.panelSharingTypeForTesting, .readOnly)
        studioMode.showCommandBarInCapture = false
        XCTAssertEqual(panel.panelSharingTypeForTesting, .none)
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
