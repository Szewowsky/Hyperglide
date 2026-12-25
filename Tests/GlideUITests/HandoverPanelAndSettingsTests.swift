import AppKit
import GlideTestSupport
import XCTest
@testable import GlideCore
@testable import Glide

@MainActor
final class HandoverPanelAndSettingsTests: XCTestCase {
    private var suite = ""
    private var defaults: UserDefaults!
    private var settings: AppSettings!
    private var studioMode: GlideStudioMode!
    private var panel: CommandPanelController!
    private var delegate: StubDelegate!
    private var captureReveal: ControlledCaptureReveal!
    private var now: TimeInterval = 1_000
    private var currentDate = Date(timeIntervalSince1970: 1_800_000_000)
    private var event: NSEvent?
    private var voiceOver = false

    private final class StubDelegate: PanelDelegate {
        var submitted: [String] = []
        var stops = 0
        var cancelledVoice = 0
        var aiTargets: [SettingsAITarget] = []
        func panelSubmitted(_ text: String) { submitted.append(text) }
        func panelRequestedStop() { stops += 1 }
        func panelToggledVoice() {}
        func panelCancelledVoice() { cancelledVoice += 1 }
        func panelRequestedNewConversation() {}
        func panelRequestedSettings() {}
        func panelRequestedAISetup(target: SettingsAITarget) { aiTargets.append(target) }
        func panelSelectedModel(_ modelID: String) {}
    }

    @MainActor
    private final class ControlledCaptureReveal {
        private struct Entry {
            var cancelled = false
            let action: @MainActor () -> Void
        }
        private var entries: [Entry] = []
        func schedule(_ delay: TimeInterval, action: @escaping @MainActor () -> Void) -> () -> Void {
            let index = entries.count
            entries.append(Entry(action: action))
            return { [weak self] in
                guard let self, index < self.entries.count else { return }
                self.entries[index].cancelled = true
            }
        }
        func fireLatest() {
            guard let index = entries.indices.reversed().first(where: { !entries[$0].cancelled }) else { return }
            let action = entries[index].action
            entries[index].cancelled = true
            action()
        }
    }

    private final class FakeSettingsDisk: SettingsStore {
        let domain: String
        let folder: URL
        let plistURL: URL
        let defaults: UserDefaults
        let trackedDefaults: TrackedSettingsDefaults
        var rejectsWrites = false
        private var diskValues: [String: Any] = [:]

        init() throws {
            domain = "app.glide.tests.handover.\(UUID().uuidString)"
            folder = FileManager.default.temporaryDirectory.appendingPathComponent(domain, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            plistURL = folder.appendingPathComponent("\(domain).plist")
            defaults = try XCTUnwrap(InMemoryDefaults(suiteName: domain))
            defaults.removePersistentDomain(forName: domain)
            trackedDefaults = TrackedSettingsDefaults(backing: defaults)
        }

        func cleanup() {
            defaults.removePersistentDomain(forName: domain)
            try? FileManager.default.removeItem(at: folder)
        }

        func values(of domain: String) -> [String: Any] {
            defaults.persistentDomain(forName: domain) ?? [:]
        }

        func removeAll(from domain: String) {
            if !rejectsWrites { defaults.removePersistentDomain(forName: domain) }
        }

        func set(_ value: Any, forKey key: String) {
            if !rejectsWrites { defaults.set(value, forKey: key) }
        }

        func synchronize() {}

        func flushToDisk() throws {
            diskValues = values(of: domain)
            let data = try PropertyListSerialization.data(fromPropertyList: diskValues, format: .binary, options: 0)
            try data.write(to: plistURL, options: .atomic)
        }
    }

    override func setUp() async throws {
        suite = "app.glide.tests.handover-panel.\(UUID().uuidString)"
        defaults = try XCTUnwrap(InMemoryDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        settings = AppSettings(defaults: defaults, preferredLanguages: ["pl-PL"])
        settings.interfaceLanguage = .polish
        settings.cliInstallCheck = { _ in false }
        studioMode = GlideStudioMode(defaults: defaults)
        let keys = APIKeyStore(allowsEnvironment: false, environment: { [:] },
                               address: { [weak settings] in settings?.keyAddress(for: $0) })
        keys.usesKeychain = false
        panel = CommandPanelController(settings: settings, offscreen: true, keys: keys, studioMode: studioMode)
        delegate = StubDelegate()
        panel.delegate = delegate
        captureReveal = ControlledCaptureReveal()
        panel.scheduleCaptureReveal = { [weak captureReveal] delay, action in
            captureReveal?.schedule(delay, action: action) ?? {}
        }
        panel.uptime = { [weak self] in self?.now ?? 0 }
        panel.nowDate = { [weak self] in self?.currentDate ?? Date() }
        panel.currentInputEvent = { [weak self] in self?.event }
        panel.isVoiceOverRunning = { [weak self] in self?.voiceOver ?? false }
        panel.sleepForHandoverCountdown = { _ in
            try await Task.sleep(for: .seconds(3600))
        }
    }

    override func tearDown() async throws {
        panel.debugReset()
        defaults.removePersistentDomain(forName: suite)
        AppLocalization.shared.resetToSystem()
    }

    private func makeOffer(readiness: HandoverReadinessState = .checking,
                           trusted: Bool = true,
                           successor: HandoverSuccessor? = nil) -> HandoverOffer {
        let succ = successor ?? HandoverSuccessor(
            providerID: "codex",
            modelID: "codex/gpt-6.3-astra",
            providerName: "Codex",
            modelDisplayName: "gpt-6.3-astra"
        )
        return HandoverOffer(
            limitedProvider: .claude,
            resetsAt: currentDate.addingTimeInterval(3600),
            resetDateIsTrusted: trusted,
            successor: succ,
            payload: HandoverPayloadSummary(includesStepLog: true, mayIncludeScreenshot: true),
            isMidTask: true,
            readiness: readiness,
            timeoutSeconds: 60
        )
    }

    private func makeKeyEvent(keyCode: UInt16, modifiers: NSEvent.ModifierFlags = [],
                              isRepeat: Bool = false, synthetic: Bool = false) -> NSEvent {
        let cg = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: true)!
        cg.timestamp = UInt64(now * 1_000_000_000)
        if synthetic {
            cg.setIntegerValueField(.eventSourceUserData, value: SyntheticInput.eventTag)
        }
        let ns = NSEvent(cgEvent: cg)!
        guard !modifiers.isEmpty || isRepeat else { return ns }
        return NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: modifiers,
            timestamp: now,
            windowNumber: 0,
            context: nil,
            characters: "",
            charactersIgnoringModifiers: "",
            isARepeat: isRepeat,
            keyCode: keyCode
        )!
    }

    private func makeClickEvent(timestamp: TimeInterval, synthetic: Bool = false) -> NSEvent {
        let cg = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown,
                         mouseCursorPosition: .zero, mouseButton: .left)!
        cg.timestamp = UInt64(timestamp * 1_000_000_000)
        if synthetic {
            cg.setIntegerValueField(.eventSourceUserData, value: SyntheticInput.eventTag)
        }
        return NSEvent(cgEvent: cg)!
    }

    // MARK: - K1: Settings, defaults, eligible successors, address binding

    func testK1DefaultsEligibleSuccessorsRemovedAndAddressChanged() {
        XCTAssertEqual(settings.handoverMode, .ask)
        XCTAssertEqual(settings.handoverClaudeSuccessor, "")
        XCTAssertEqual(settings.handoverCodexSuccessor, "")
        XCTAssertEqual(settings.handoverPolicy(for: .claude), .none)
        XCTAssertEqual(settings.handoverPolicy(for: .codex), .none)

        // Saved providers only; limited provider itself is excluded; Ollama never uses catalog title.
        settings.markProviderSaved("codex")
        settings.markProviderSaved("ollama")
        settings.setRememberedModel("qwen3.6:27b-q4_K_M", for: "ollama")
        XCTAssertTrue(settings.setBaseURL("http://127.0.0.1:11434", for: .ollama))

        let claudeChoices = settings.handoverSuccessorChoices(for: .claude)
        XCTAssertEqual(claudeChoices.map(\.providerID), ["codex", "ollama"])
        let ollama = claudeChoices[1]
        XCTAssertEqual(ollama.providerName, "Ollama")
        XCTAssertFalse(ollama.providerName.contains("lokalna"))
        XCTAssertTrue(ollama.isLoopback)
        XCTAssertNil(ollama.destinationAddress)

        // Hidden ("removed") connection behaves as none chosen and surfaces its display name.
        settings.setHandoverSuccessor("ollama", for: .claude)
        XCTAssertEqual(settings.handoverPolicy(for: .claude).successor?.providerID, "ollama")
        XCTAssertTrue(settings.hideProvider("ollama"))
        XCTAssertNil(settings.handoverPolicy(for: .claude).successor)
        XCTAssertEqual(settings.handoverRemovedSuccessorName(for: .claude), "Ollama")
        settings.restoreProvider("ollama")
        XCTAssertNil(settings.handoverRemovedSuccessorName(for: .claude))

        // Auto mode binds to the visible address; changing address demotes to `.ask` with warning flag.
        settings.handoverMode = .auto
        XCTAssertEqual(settings.handoverPolicy(for: .claude).mode, .auto)
        XCTAssertFalse(settings.handoverAutoAddressChanged(for: .claude))
        XCTAssertTrue(settings.setBaseURL("http://192.168.1.20:11434/v1", for: .ollama))
        let demoted = settings.handoverPolicy(for: .claude)
        XCTAssertEqual(demoted.mode, .ask)
        XCTAssertTrue(demoted.autoDemotedToAsk)
        XCTAssertTrue(settings.handoverAutoAddressChanged(for: .claude))
        XCTAssertEqual(demoted.successor?.destinationAddress, "http://192.168.1.20:11434")
    }

    func testK1ImportedAutoWithoutBindingAndCorruptedModeFallBackToAsk() throws {
        // Imported/old settings with `handoverMode = "auto"` and no approved address binding.
        let d1 = try XCTUnwrap(InMemoryDefaults(suiteName: "import-\(UUID().uuidString)"))
        d1.set("auto", forKey: "handoverMode")
        d1.set("codex", forKey: "handoverClaudeSuccessor")
        d1.set(["codex"], forKey: "providerList.saved")
        let imported = AppSettings(defaults: d1, preferredLanguages: ["pl-PL"])
        let policy = imported.handoverPolicy(for: .claude)
        XCTAssertEqual(policy.mode, .ask)
        XCTAssertTrue(policy.autoDemotedToAsk)

        // Corrupted mode value always falls back to `.ask`, never `.auto`.
        let d2 = try XCTUnwrap(InMemoryDefaults(suiteName: "corrupt-\(UUID().uuidString)"))
        d2.set("maybe", forKey: "handoverMode")
        let corrupt = AppSettings(defaults: d2, preferredLanguages: ["pl-PL"])
        XCTAssertEqual(corrupt.handoverMode, .ask)
    }

    func testK1NoSuccessorNoticeSetsErrorKindAndShowsChooseSuccessorButton() {
        panel.agentHandoverStatus(.limitReachedNoSuccessor(limitedProvider: .codex))
        panel.agentError("Limit użycia Codex został wyczerpany.")
        XCTAssertEqual(panel.model.errorKind, .limitNoSuccessor)
        XCTAssertEqual(panel.model.newestError?.text, "Limit użycia Codex został wyczerpany.")
    }

    // MARK: - K2: This task, until reset, and stop with restored text

    func testK2SubstitutionExpiryOnShowAndDeclinedRestoresHeadline() {
        let succ = HandoverSuccessor(providerID: "codex", modelID: "codex/gpt-6.3-astra",
                                     providerName: "Codex", modelDisplayName: "gpt-6.3-astra")
        let resetsAt = currentDate.addingTimeInterval(600)
        let sub = HandoverSubstitution(limitedProvider: .claude, resetsAt: resetsAt,
                                       resetDateIsTrusted: true, successor: succ, scope: .untilReset)
        panel.agentHandoverSubstitutionChanged(sub)
        XCTAssertNotNil(panel.model.activeSubstitution)

        // Before reset + 1 min buffer: still shown.
        currentDate = resetsAt.addingTimeInterval(59)
        panel.show()
        XCTAssertNotNil(panel.model.activeSubstitution)
        XCTAssertEqual(panel.model.substitutionText(now: currentDate), "Codex zastępuje Claude do \(HandoverLimitFormatting.timeString(for: resetsAt, timeLocale: .autoupdatingCurrent))")

        // Past reset + 1 min buffer: cleared on show without polling.
        currentDate = resetsAt.addingTimeInterval(61)
        panel.hide()
        panel.show()
        XCTAssertNil(panel.model.activeSubstitution)

        // Declined handover shows "Zatrzymano. Do Codex nic nie trafiło." and preserves returned input.
        panel.agentPhaseChanged(.confirming)
        panel.agentHandoverStatus(.declined(successor: succ, reason: .user))
        panel.agentPhaseChanged(.idle)
        panel.instructionNotSent("Wyślij Marcie kosztorys")
        XCTAssertEqual(panel.model.outcome, .stopped)
        XCTAssertEqual(panel.model.stoppedHeadlineOverride, "Zatrzymano. Do Codex nic nie trafiło.")
        XCTAssertEqual(panel.model.input, "Wyślij Marcie kosztorys")

        // A fresh HandoverStore simulates app restart: no consent or limit survives.
        let fixedDate = currentDate
        var freshStore = AgentHandoverStore(now: { fixedDate })
        XCTAssertNil(freshStore.activeLimit(for: .claude))
        XCTAssertNil(freshStore.activeUntilResetSubstitution(for: .claude, policy: .none))
    }

    // MARK: - K3: Deliberate input, double 0.4 s guard, keyboard, voice, Orb, Stop

    func testK3ReturnModifiersSyntheticAndDoubleDelayNeverApprove() async {
        let offer = makeOffer(readiness: .checking)
        var resolved: HandoverChoice?
        let task = Task { @MainActor in
            resolved = await self.panel.agentAskHandover(offer)
        }
        await Task.yield()
        XCTAssertTrue(panel.hasPendingHandover)
        XCTAssertTrue(panel.hasPendingConfirmation)
        XCTAssertEqual(panel.model.surface, .confirming)
        XCTAssertNil(panel.model.textField, "handover card must not have a text field")
        XCTAssertNil(panel.model.handoverFocus)

        // Focus the panel so Return / Tab / Space reach it.
        panel.focusInput()
        let id = try! XCTUnwrap(panel.model.handoverRequestID)

        // Return, keypad Enter, and modified Return never approve.
        let returnCases: [(UInt16, NSEvent.ModifierFlags)] = [
            (36, []),
            (76, []),
            (36, [.command]),
            (36, [.shift]),
            (36, [.option]),
            (36, [.control]),
        ]
        for (code, mods) in returnCases {
            event = makeKeyEvent(keyCode: code, modifiers: mods)
            panel.debugSendEvent(event!)
            XCTAssertNil(resolved)
            XCTAssertEqual(panel.model.handoverNotice, .attemptRefused)
        }

        // Wait well past 0.4 s from card appearance while STILL checking.
        now += 1.0
        panel.agentHandoverReadinessChanged(.ready)

        // First 0.4 s AFTER buttons became active: click MUST be rejected (second 0.4 s guard!).
        now += 0.2
        event = makeClickEvent(timestamp: now)
        panel.model.onHandoverAnswer(id, .thisTaskOnly)
        XCTAssertNil(resolved, "click in first 0.4 s after readiness must not approve")
        XCTAssertEqual(panel.model.handoverNotice, .attemptRefused)

        // Synthetic click after 0.4 s MUST also be rejected.
        now += 0.5
        event = makeClickEvent(timestamp: now, synthetic: true)
        panel.model.onHandoverAnswer(id, .thisTaskOnly)
        XCTAssertNil(resolved, "synthetic click must never approve")

        // Real click after 0.4 s from BOTH show and ready approves.
        event = makeClickEvent(timestamp: now)
        panel.model.onHandoverAnswer(id, .thisTaskOnly)
        await task.value
        XCTAssertEqual(resolved, .thisTaskOnly)
        XCTAssertFalse(panel.hasPendingHandover)
    }

    func testK3FirstShowDelayAndReadyReturnAndSpaceGuards() async {
        // Card opens ALREADY `.ready`: click in first 0.4 s from appearance MUST be rejected (audit mutation #1).
        var resolved: HandoverChoice?
        let task = Task { @MainActor in
            resolved = await self.panel.agentAskHandover(self.makeOffer(readiness: .ready))
        }
        await Task.yield()
        panel.focusInput()
        let id = try! XCTUnwrap(panel.model.handoverRequestID)

        now += 0.2
        event = makeClickEvent(timestamp: now)
        panel.model.onHandoverAnswer(id, .untilReset)
        XCTAssertNil(resolved, "first 0.4 s guard must reject click even when card started .ready")
        XCTAssertEqual(panel.model.handoverNotice, .attemptRefused)

        // Past 0.4 s: Return/Enter (all modifiers) NEVER approves even when a button has focus (audit mutation #2).
        now += 0.5
        for focus: HandoverButton? in [nil, .untilReset, .thisTask] {
            panel.model.handoverFocus = focus
            for (code, mods) in [(UInt16(36), NSEvent.ModifierFlags()), (76, []), (36, [.command]), (36, [.shift])] {
                event = makeKeyEvent(keyCode: code, modifiers: mods)
                panel.debugSendEvent(event!)
                XCTAssertNil(resolved, "Return/Enter must never approve ready handover card (focus=\(String(describing: focus)))")
            }
        }

        // Space with no focus, held Space (repeat), and modified Space NEVER approve (audit mutation #3).
        panel.model.handoverFocus = nil
        event = makeKeyEvent(keyCode: 49, modifiers: [])
        panel.debugSendEvent(event!)
        XCTAssertNil(resolved, "Space without focus must never approve")

        panel.model.handoverFocus = .untilReset
        event = makeKeyEvent(keyCode: 49, modifiers: [], isRepeat: true)
        panel.debugSendEvent(event!)
        XCTAssertNil(resolved, "Held Space (repeat) must never approve")

        event = makeKeyEvent(keyCode: 49, modifiers: [.command])
        panel.debugSendEvent(event!)
        XCTAssertNil(resolved, "Space with modifier must never approve")

        // Click at or after 60 s timeout is rejected by controller and resolves as `.stop`.
        now += 60
        event = makeClickEvent(timestamp: now)
        panel.model.onHandoverAnswer(id, .untilReset)
        await task.value
        XCTAssertEqual(resolved, .stop, "late click at >= 60 s must resolve as .stop")
    }

    func testK3VoiceClassificationAndTaskCancellation() async {
        // Stop phrases classified cleanly.
        for word in ["nie", "anuluj", "stop", "zatrzymaj", "no", "cancel"] {
            XCTAssertEqual(HandoverVoiceCommand.classify(word), .stop, word)
        }
        // Three ordinary sentences never approve and show "choose on card".
        for phrase in ["otwórz notatki", "tak przełącz na codex", "sprawdź pocztę"] {
            XCTAssertEqual(HandoverVoiceCommand.classify(phrase), .chooseOnCard, phrase)
        }

        // Cancelling the agentAskHandover task immediately dismisses the card and returns .stop.
        let task = Task { @MainActor in
            await self.panel.agentAskHandover(self.makeOffer(readiness: .ready))
        }
        await Task.yield()
        XCTAssertTrue(panel.hasPendingHandover)

        // Voice non-stop notice leaves card open and doesn't touch input/messages.
        panel.agentHandoverStatus(.chooseOnCard)
        XCTAssertEqual(panel.model.handoverNotice, .chooseOnCard)
        XCTAssertEqual(panel.model.input, "")
        XCTAssertTrue(panel.model.messages.isEmpty)

        task.cancel()
        let result = await task.value
        XCTAssertEqual(result, .stop)
        XCTAssertFalse(panel.hasPendingHandover)
        XCTAssertNil(panel.model.handoverOffer)

        // Escape on an open handover card cancels active voice recording too (Blocking 3).
        let escTask = Task { @MainActor in
            await self.panel.agentAskHandover(self.makeOffer(readiness: .ready))
        }
        await Task.yield()
        panel.setListening(true, pushToTalk: true)
        panel.focusInput()
        delegate.cancelledVoice = 0
        event = makeKeyEvent(keyCode: 53)
        panel.debugSendEvent(event!)
        let escChoice = await escTask.value
        XCTAssertEqual(escChoice, .stop)
        XCTAssertEqual(delegate.cancelledVoice, 1, "Escape on handover card must stop active recording")

        // Stop button on an open handover card cancels active voice recording too (Blocking 3).
        let stopTask = Task { @MainActor in
            await self.panel.agentAskHandover(self.makeOffer(readiness: .ready))
        }
        await Task.yield()
        panel.setListening(true, pushToTalk: true)
        delegate.cancelledVoice = 0
        panel.model.onStop()
        let stopChoice = await stopTask.value
        XCTAssertEqual(stopChoice, .stop)
        XCTAssertEqual(delegate.cancelledVoice, 1, "Stop on handover card must stop active recording")

        // What `HandoverVoiceRouteTests` can't see: that the app asks the route first, with the card of the words it was given.
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let appDelegate = try! String(contentsOf: repoRoot.appendingPathComponent("Sources/Glide/App/AppDelegate.swift"),
                                      encoding: .utf8)
        XCTAssertTrue(appDelegate.contains("if handoverVoice.takes(input, source: source, card: speech.deliveredCard) { return }"))
        XCTAssertTrue(appDelegate.contains("if self.panel.hasPendingHandover {\n                self.cancelVoice()"))
    }

    func testK3OrbShowsWaitingForDecisionAndStopCoordinatorStopsHandover() async {
        let status = OrbStatus.resolve(.init(phase: .confirming, asksHandover: true))
        XCTAssertEqual(status.state, .asking)
        XCTAssertEqual(status.text, L10n.tr("orb.state.question"))
        XCTAssertTrue(status.canStop)

        var stopped = false
        let actions = LocalCommandActions(
            openT3: { _, _ in "ok" },
            screenStudio: { _, _ in "ok" },
            note: { _, _ in "ok" }
        )
        let router = LocalCommandRouter(
            settings: settings,
            confirm: { _ in false },
            hideBar: {},
            openSettings: {},
            clearDrawings: {},
            setRecording: { _ in },
            setConversation: { _ in },
            feedback: { _, _ in },
            actions: actions
        )
        let coordinator = SpeechAndStopCoordinator(
            settings: settings,
            panel: panel,
            localCommands: router,
            agentIsBusy: { false },
            stopAgent: { stopped = true },
            dropVoice: {}
        )
        let task = Task { @MainActor in
            await self.panel.agentAskHandover(self.makeOffer(readiness: .ready))
        }
        await Task.yield()
        XCTAssertTrue(coordinator.hasOtherStoppableWork)
        coordinator.stop()
        let choice = await task.value
        XCTAssertEqual(choice, .stop)
        XCTAssertFalse(stopped)
    }

    // MARK: - K4: Capture visibility matches approval question (ADR 0002)

    func testK4CaptureVisibilityMatchesConfirmationSetting() async {
        var sharingHistory: [NSWindow.SharingType] = []
        panel.onPanelSharingTypeChangeForTesting = { sharingHistory.append($0) }
        XCTAssertFalse(studioMode.showConfirmationInCapture)

        // Start with bar capture ON so panel is `.readOnly`, proving handover card forces `.none` immediately before appearing.
        studioMode.showCommandBarInCapture = true
        panel.show()
        captureReveal.fireLatest()
        XCTAssertEqual(panel.panelSharingTypeForTesting, .readOnly)
        sharingHistory.removeAll()

        let task = Task { @MainActor in
            await self.panel.agentAskHandover(self.makeOffer(readiness: .ready))
        }
        await Task.yield()
        XCTAssertEqual(panel.panelSharingTypeForTesting, .none, "hidden on capture by default")
        XCTAssertEqual(sharingHistory.first, NSWindow.SharingType.none, "must hide immediately before showing handover card")

        // Enabling showConfirmationInCapture reveals the card only after the deferred gate.
        studioMode.showConfirmationInCapture = true
        XCTAssertEqual(panel.panelSharingTypeForTesting, .none, "must wait for deferred reveal gate")
        captureReveal.fireLatest()
        XCTAssertEqual(panel.panelSharingTypeForTesting, .readOnly)

        // While the handover card is still open with confirmation capture ON, hiding bar capture keeps it visible.
        studioMode.showCommandBarInCapture = false
        XCTAssertEqual(panel.panelSharingTypeForTesting, .readOnly)
        sharingHistory.removeAll()
        task.cancel()
        _ = await task.value
        XCTAssertEqual(sharingHistory.first, NSWindow.SharingType.none, "must transition to .none immediately when handover card hides")
        XCTAssertEqual(panel.panelSharingTypeForTesting, .none)

        // With confirmation capture ON and bar capture OFF, closing the card transitions to `.none` immediately (audit mutation #7).
        studioMode.showCommandBarInCapture = false
        studioMode.showConfirmationInCapture = true
        let task2 = Task { @MainActor in
            await self.panel.agentAskHandover(self.makeOffer(readiness: .ready))
        }
        await Task.yield()
        captureReveal.fireLatest()
        XCTAssertEqual(panel.panelSharingTypeForTesting, .readOnly)
        sharingHistory.removeAll()
        panel.setListening(true, pushToTalk: true)
        XCTAssertEqual(panel.panelSharingTypeForTesting, .none)
        panel.setListening(false)
        captureReveal.fireLatest()
        XCTAssertEqual(panel.panelSharingTypeForTesting, .readOnly)

        sharingHistory.removeAll()
        task2.cancel()
        _ = await task2.value
        XCTAssertEqual(sharingHistory.first, NSWindow.SharingType.none, "must transition to .none immediately when handover card hides")
        XCTAssertEqual(panel.panelSharingTypeForTesting, .none)
    }

    // MARK: - K5: Privacy markers, failed writes, damaged file, old Preview 9 markers

    func testK5TighteningSurvivesFailedSaveAndDamagedFileNeverEnablesAuto() throws {
        // 1. Tightening auto -> ask -> stop writes marker BEFORE defaults and survives rejected writes.
        let disk = try FakeSettingsDisk()
        defer { disk.cleanup() }
        disk.defaults.set("auto", forKey: "handoverMode")
        try disk.flushToDisk()

        let markerStore = PrivacyMarkerStore(folder: disk.folder)
        let status = SettingsSaveStatus()
        let monitor = SettingsSaveMonitor(
            domain: disk.domain,
            plistURL: disk.plistURL,
            store: disk,
            markerStore: markerStore,
            status: status,
            trackedDefaults: disk.trackedDefaults
        )
        let app = AppSettings(defaults: disk.trackedDefaults, preferredLanguages: ["pl-PL"])
        app.privacyMarkerHandler = monitor
        XCTAssertEqual(app.handoverMode, .auto)

        disk.rejectsWrites = true
        app.handoverMode = .ask
        // Audit mutation #4: marker must be written to disk IMMEDIATELY on tightening, even before monitor.stop().
        if case let .readable(entries) = markerStore.load() {
            XCTAssertTrue(entries.contains { $0.setting == "handoverMode" && $0.handoverMode == HandoverMode.ask.rawValue },
                          "tightening marker must be written immediately when mode tightens")
        } else {
            XCTFail("marker file must be readable immediately after tightening")
        }
        monitor.stop()

        let launch1 = PrivacyMarkers.applyAtLaunch(store: disk, domain: disk.domain,
                                                   fileURL: disk.plistURL, markerStore: markerStore)
        let after1 = TrackedSettingsDefaults(backing: disk.defaults, privacyMarkers: launch1.activeMarkers)
        let reloaded1 = AppSettings(defaults: after1, preferredLanguages: ["pl-PL"])
        XCTAssertEqual(reloaded1.handoverMode, .ask)

        // Audit mutation #5: conscious `.stop` is NEVER downgraded to `.ask` by a readable `.ask` marker.
        let stopDisk = try FakeSettingsDisk()
        defer { stopDisk.cleanup() }
        stopDisk.defaults.set("stop", forKey: "handoverMode")
        try stopDisk.flushToDisk()
        let stopMarkers = PrivacyMarkerStore(folder: stopDisk.folder)
        _ = stopMarkers.record(.handoverMode(.ask))
        let stopLaunch = PrivacyMarkers.applyAtLaunch(store: stopDisk, domain: stopDisk.domain,
                                                      fileURL: stopDisk.plistURL, markerStore: stopMarkers)
        let stopReloaded = AppSettings(defaults: TrackedSettingsDefaults(backing: stopDisk.defaults,
                                                                         privacyMarkers: stopLaunch.activeMarkers),
                                       preferredLanguages: ["pl-PL"])
        XCTAssertEqual(stopReloaded.handoverMode, .stop, "readable .ask marker must never weaken conscious .stop")

        // 2. Retries NEVER write `.auto` or downgrade `.stop` to `.ask`.
        XCTAssertTrue(PrivacyMarkers.isMilderPrivacyValue(
            key: "handoverMode", value: "auto",
            diskValues: ["handoverMode": "auto"], memoryValues: ["handoverMode": "auto"]
        ))
        XCTAssertTrue(PrivacyMarkers.isMilderPrivacyValue(
            key: "handoverMode", value: "ask",
            diskValues: ["handoverMode": "stop"], memoryValues: ["handoverMode": "ask"]
        ))
        XCTAssertFalse(PrivacyMarkers.isMilderPrivacyValue(
            key: "handoverMode", value: "ask",
            diskValues: ["handoverMode": "auto"], memoryValues: ["handoverMode": "ask"]
        ))
        XCTAssertFalse(PrivacyMarkers.isMilderPrivacyValue(
            key: "handoverMode", value: "stop",
            diskValues: ["handoverMode": "ask"], memoryValues: ["handoverMode": "stop"]
        ))

        // 3. Damaged marker file forces `.ask` over `.auto`, and preserves conscious `.stop`.
        for mode in ["auto", "stop"] {
            let d2 = try FakeSettingsDisk()
            defer { d2.cleanup() }
            d2.defaults.set(mode, forKey: "handoverMode")
            try d2.flushToDisk()
            let ms = PrivacyMarkerStore(folder: d2.folder)
            try Data("{\"entries\":[{\"setting\":\"handoverMode\",\"handoverMode\":\"auto\",\"date\":\"2026-12-25T10:00:00Z\"}]}".utf8)
                .write(to: ms.url)
            let launch = PrivacyMarkers.applyAtLaunch(store: d2, domain: d2.domain,
                                                      fileURL: d2.plistURL, markerStore: ms)
            XCTAssertTrue(launch.damagedMarkersFile, "handoverMode: auto marker must count as damaged")
            let s = AppSettings(defaults: d2.defaults, preferredLanguages: ["pl-PL"])
            XCTAssertEqual(s.handoverMode, mode == "stop" ? .stop : .ask)
        }

        // 4. Old Preview 9 marker file without `handoverMode` decodes cleanly as readable.
        let d3 = try FakeSettingsDisk()
        defer { d3.cleanup() }
        let ms3 = PrivacyMarkerStore(folder: d3.folder)
        let oldJSON = "{\"entries\":[{\"setting\":\"confirmEveryChange\",\"date\":\"2026-12-23T10:00:00Z\"}]}"
        try Data(oldJSON.utf8).write(to: ms3.url)
        guard case let .readable(entries) = ms3.load() else {
            return XCTFail("old Preview 9 marker file must decode as readable")
        }
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries[0].setting, "confirmEveryChange")
        XCTAssertNil(entries[0].handoverMode)
    }

    func testAuditFixesBothFailedStoppedLayoutAutoDemotionHideAndVoiceOver() async throws {
        var announced: [String] = []
        panel.postAnnouncement = { announced.append($0) }

        // Important 5 & 8: structured `.bothFailed` formats line 1 using `limit.reason.*` and announces once.
        let resetsAt = currentDate.addingTimeInterval(3600)
        panel.agentTaskStarted("Export")
        panel.agentHandoverStatus(.bothFailed(
            primaryReason: "RAW ENGLISH PROVIDER MESSAGE",
            successorReason: "Codex nie jest zalogowany.",
            limitedProvider: .claude,
            resetsAt: resetsAt,
            resetDateIsTrusted: true
        ))
        panel.agentError("fallback")
        let bothText = panel.model.newestError?.text ?? ""
        XCTAssertFalse(bothText.contains("RAW ENGLISH PROVIDER MESSAGE"))
        XCTAssertTrue(bothText.contains("Claude") && bothText.contains("Codex nie jest zalogowany."))
        XCTAssertEqual(announced.count, 1)

        // Important 6: ordinary "Stopped" with a draft keeps the pre-ticket layout (`stoppedHeadlineOverride == nil`).
        XCTAssertFalse(CommandPanelView.usesStoppedRestoredField(
            surface: .finished, outcome: .stopped, stoppedHeadlineOverride: nil, input: "draft"
        ))
        XCTAssertTrue(CommandPanelView.usesStoppedRestoredField(
            surface: .finished, outcome: .stopped, stoppedHeadlineOverride: "Zatrzymano. Do Codex nic nie trafiło.", input: "draft"
        ))

        // Important 7: hiding and restoring a successor while `.auto` persists `.ask` + marker (never revives `.auto`).
        let disk = try FakeSettingsDisk()
        defer { disk.cleanup() }
        let ms = PrivacyMarkerStore(folder: disk.folder)
        let monitor = SettingsSaveMonitor(domain: disk.domain, plistURL: disk.plistURL, store: disk,
                                          markerStore: ms, status: SettingsSaveStatus(),
                                          trackedDefaults: disk.trackedDefaults)
        defer { monitor.stop() }
        let app = AppSettings(defaults: disk.trackedDefaults, preferredLanguages: ["pl-PL"])
        app.privacyMarkerHandler = monitor
        app.markProviderSaved("codex")
        app.setHandoverSuccessor("codex", for: .claude)
        app.handoverMode = .auto
        XCTAssertTrue(app.hideProvider("codex"))
        XCTAssertEqual(app.handoverMode, .ask)
        XCTAssertFalse(app.handoverAutoAddressChanged(for: .claude))
        app.restoreProvider("codex")
        XCTAssertEqual(app.handoverMode, .ask, "restoring a hidden successor must never revive .auto")
        let reloaded = AppSettings(defaults: disk.defaults, preferredLanguages: ["pl-PL"])
        XCTAssertEqual(reloaded.handoverMode, .ask)

        // Important 7: key/account demotion flips `handoverMode` to `.ask` without claiming address changed.
        app.handoverMode = .auto
        XCTAssertTrue(app.demoteHandoverAutoToAskIfMatches(providerID: "codex", addressChanged: false))
        XCTAssertEqual(app.handoverMode, .ask)
        XCTAssertFalse(app.handoverAutoAddressChanged(for: .claude))

        // Important 8: VoiceOver announcements fire exactly once for each end-of-task outcome.
        announced.removeAll()
        let codex = HandoverSuccessor(providerID: "codex", modelID: "codex/gpt-6.3-astra",
                                      providerName: "Codex", modelDisplayName: "gpt-6.3-astra")
        panel.agentPhaseChanged(.confirming)
        panel.agentHandoverStatus(.declined(successor: codex, reason: .user))
        panel.agentPhaseChanged(.idle)
        XCTAssertEqual(announced.count, 1)

        announced.removeAll()
        panel.agentPhaseChanged(.confirming)
        panel.agentHandoverStatus(.declined(successor: codex, reason: .noAnswer))
        panel.agentPhaseChanged(.idle)
        XCTAssertEqual(announced.count, 1)

        announced.removeAll()
        panel.agentHandoverStatus(.unknownCriticalOutcome(operations: [.send], successor: codex))
        panel.agentError("u")
        XCTAssertEqual(announced.count, 1)

        announced.removeAll()
        panel.agentHandoverStatus(.limitReachedNoSuccessor(limitedProvider: .claude))
        panel.agentError("no succ")
        XCTAssertEqual(announced.count, 1)

        // Minor: hiding an open handover card stops it without popping the bar back onto screen.
        let hideTask = Task { @MainActor in
            await self.panel.agentAskHandover(self.makeOffer(readiness: .ready))
        }
        await Task.yield()
        panel.hide()
        let hideChoice = await hideTask.value
        XCTAssertEqual(hideChoice, .stop)
        panel.agentHandoverStatus(.declined(successor: codex, reason: .user))
        panel.agentPhaseChanged(.idle)
        XCTAssertFalse(panel.isVisible, "dismissing handover card via hide() must not pop the bar back up")
    }

    // MARK: - Ticket 16: Successor model selection (K1-K5)

    private final class StubPermissionsForTicket16: PermissionsProviding {
        func state(_ kind: PermissionKind) -> PermissionState { .granted }
        func request(_ kind: PermissionKind) async -> PermissionState { .granted }
        func openSystemSettings(_ kind: PermissionKind) {}
    }

    func testTicket16K1SectionsOrderNamesAndClosedMenuTitle() {
        settings.markProviderSaved(AppSettings.claudeProviderID)
        settings.markProviderSaved("codex")
        settings.markProviderSaved("ollama")
        settings.markProviderSaved("lmstudio")
        settings.markProviderSaved("openai")
        settings.markProviderSaved("minimax")
        settings.setRememberedModel("qwen3.6:27b-q4_K_M", for: "ollama")

        // Claude row: excludes Claude itself, lists Codex models regardless of Codex sign-in/network.
        let claudeSections = settings.handoverSuccessorSections(for: .claude)
        XCTAssertEqual(claudeSections.map(\.id), ["codex", "ollama", "lmstudio", "openai", "minimax"])
        XCTAssertEqual(claudeSections.map(\.title), ["Codex", "Ollama", "LM Studio", "OpenAI", "MiniMax"])

        let codexSection = claudeSections[0]
        let expectedCodexChoices = ModelChoice.choices(for: .codex)
        XCTAssertEqual(codexSection.choices.map(\.modelID), expectedCodexChoices.map(\.id))
        XCTAssertEqual(
            codexSection.choices.map(HandoverSuccessorPickerCopy.menuItemTitle(for:)),
            expectedCodexChoices.map(CommandBarComposer.menuTitle(for:))
        )
        XCTAssertEqual(codexSection.choices.map(HandoverSuccessorPickerCopy.menuItemTitle(for:)), [
            "GPT-6.3 Astra", "GPT-6.2 Sol", "GPT-6.2 Astra", "GPT-6.1 Sol", "GPT-6.1 Terra",
        ])

        // Provider without suggested models keeps one item with its saved model (or empty fallback).
        XCTAssertEqual(claudeSections[1].choices.map(\.modelID), ["ollama/qwen3.6:27b-q4_K_M"])
        XCTAssertEqual(claudeSections[2].choices.map(\.modelID), ["lmstudio/"])
        XCTAssertEqual(HandoverSuccessorPickerCopy.menuItemTitle(for: claudeSections[2].choices[0]),
                       L10n.tr("model.none_chosen"))

        let miniMaxSection = claudeSections[4]
        let expectedMiniMax = ModelChoice.choices(for: .minimax)
        XCTAssertEqual(miniMaxSection.choices.map(\.modelID), expectedMiniMax.map(\.id))
        XCTAssertEqual(
            miniMaxSection.choices.map(HandoverSuccessorPickerCopy.menuItemTitle(for:)),
            expectedMiniMax.map(CommandBarComposer.menuTitle(for:))
        )

        // Codex row: excludes Codex, includes Claude with exact ModelChoice.claude order and PL/EN menu titles.
        let codexSections = settings.handoverSuccessorSections(for: .codex)
        XCTAssertEqual(codexSections.first?.id, AppSettings.claudeProviderID)
        XCTAssertEqual(codexSections.first?.title, "Claude")
        XCTAssertEqual(codexSections.first?.choices.map(\.modelID), ModelChoice.claude.map(\.id))
        XCTAssertEqual(
            codexSections.first?.choices.map(HandoverSuccessorPickerCopy.menuItemTitle(for:)),
            ModelChoice.claude.map(CommandBarComposer.menuTitle(for:))
        )

        // Closed menu titles show connection + model (and "No one chosen" when unset).
        XCTAssertEqual(HandoverSuccessorPickerCopy.closedValueTitle(for: nil), L10n.tr("settings.limit.none"))
        settings.setHandoverSuccessorModelSelection("codex/gpt-6.2-sol", for: .claude)
        let selectedCodex = settings.handoverSuccessor(for: settings.handoverSuccessorID(for: .claude), excluding: .claude)
        XCTAssertEqual(HandoverSuccessorPickerCopy.closedValueTitle(for: selectedCodex), "Codex (GPT-6.2 Sol)")

        settings.setHandoverSuccessorModelSelection("opus", for: .codex)
        let selectedClaude = settings.handoverSuccessor(for: settings.handoverSuccessorID(for: .codex), excluding: .codex)
        XCTAssertEqual(HandoverSuccessorPickerCopy.closedValueTitle(for: selectedClaude), "Claude (Opus 5.6)")

        // Non-suggested saved model for non-Claude provider stays in menu and stays selected (never silently replaced).
        settings.setHandoverSuccessor("codex", model: "codex/gpt-5.0-retired", for: .claude)
        let retiredSections = settings.handoverSuccessorSections(for: .claude)
        XCTAssertTrue(retiredSections[0].choices.contains(where: { $0.modelID == "codex/gpt-5.0-retired" }))
        let retiredSelected = settings.handoverSuccessor(for: "codex", excluding: .claude)
        XCTAssertEqual(retiredSelected?.modelID, "codex/gpt-5.0-retired")
        XCTAssertEqual(HandoverSuccessorPickerCopy.closedValueTitle(for: retiredSelected), "Codex (GPT-5.0 Retired)")

        // Unknown Claude model outside ModelChoice.claude falls back to today's rule ("sonnet").
        defaults.set("claude", forKey: "handoverCodexSuccessor")
        defaults.set("claude-3-retired", forKey: "handoverCodexSuccessorModel")
        let reloaded = AppSettings(defaults: defaults, preferredLanguages: ["pl-PL"])
        XCTAssertEqual(reloaded.handoverSuccessor(for: "claude", excluding: .codex)?.modelID, "sonnet")
    }

    func testTicket16K2SelectionDoesNotTouchBarAndPersistsIndependently() {
        settings.activateAI(model: "sonnet")
        settings.markProviderSaved("codex")
        settings.setRememberedModel("gpt-6.3-astra", for: "codex")

        // Choosing a successor model leaves settings.model and providerModels untouched.
        settings.setHandoverSuccessorModelSelection("codex/gpt-6.2-sol", for: .claude)
        XCTAssertEqual(settings.model, "sonnet")
        XCTAssertEqual(settings.providerModels["codex"], "gpt-6.3-astra")
        XCTAssertEqual(settings.handoverClaudeSuccessor, "codex")
        XCTAssertEqual(settings.handoverClaudeSuccessorModel, "codex/gpt-6.2-sol")
        XCTAssertEqual(settings.handoverPolicy(for: .claude).successor?.modelID, "codex/gpt-6.2-sol")
        XCTAssertEqual(settings.handoverPolicy(for: .claude).successor?.modelDisplayName, "gpt-6.2-sol")

        // Using another Codex model on the bar later must NOT overwrite the saved successor model.
        settings.activateAI(model: "codex/gpt-6.1-terra")
        settings.activateAI(model: "sonnet")
        XCTAssertEqual(settings.providerModels["codex"], "gpt-6.1-terra")
        XCTAssertEqual(settings.handoverPolicy(for: .claude).successor?.modelID, "codex/gpt-6.2-sol")

        // Persists across restart cleanly in separate keys while keeping legacy provider key format.
        XCTAssertEqual(defaults.string(forKey: "handoverClaudeSuccessor"), "codex")
        XCTAssertEqual(defaults.string(forKey: "handoverClaudeSuccessorModel"), "codex/gpt-6.2-sol")
        let reloaded = AppSettings(defaults: defaults, preferredLanguages: ["pl-PL"])
        XCTAssertEqual(reloaded.handoverPolicy(for: .claude).successor?.modelID, "codex/gpt-6.2-sol")
        XCTAssertEqual(reloaded.model, "sonnet")
        XCTAssertEqual(reloaded.providerModels["codex"], "gpt-6.1-terra")

        // Calling setHandoverSuccessor without model (LimitDemo / legacy callers) clears saved model and uses lastModel.
        settings.setHandoverSuccessor("codex", for: .claude)
        XCTAssertEqual(settings.handoverClaudeSuccessorModel, "")
        XCTAssertEqual(defaults.string(forKey: "handoverClaudeSuccessorModel"), "")
        XCTAssertEqual(settings.handoverPolicy(for: .claude).successor?.modelID, "codex/gpt-6.1-terra")
    }

    func testTicket16K3LegacySaveAutoBaselineRefreshAndUntilResetConsentInvalidation() throws {
        // 1. Legacy save (provider id only, no model key) keeps using lastModel(for:).
        let legacyDefaults = try XCTUnwrap(InMemoryDefaults(suiteName: "legacy-16-\(UUID().uuidString)"))
        defer { legacyDefaults.removePersistentDomain(forName: "legacy-16") }
        legacyDefaults.set(["codex", "claude"], forKey: "providerList.saved")
        legacyDefaults.set("codex", forKey: "handoverClaudeSuccessor")
        legacyDefaults.set("claude", forKey: "handoverCodexSuccessor")
        legacyDefaults.set(["codex": "gpt-6.1-sol", "claude": "opus"], forKey: "providerModels")
        let legacy = AppSettings(defaults: legacyDefaults, preferredLanguages: ["pl-PL"])
        XCTAssertEqual(legacy.handoverPolicy(for: .claude).successor?.modelID, "codex/gpt-6.1-sol")
        XCTAssertEqual(legacy.handoverPolicy(for: .codex).successor?.modelID, "opus")

        // 2. Changing only the model under `.auto` keeps mode and address binding, fires callback once, and refreshes baseline.
        settings.markProviderSaved("codex")
        settings.setHandoverSuccessorModelSelection("codex/gpt-6.3-astra", for: .claude)
        settings.handoverMode = .auto
        let originalBindings = settings.handoverAutoApprovedAddresses
        XCTAssertNotNil(originalBindings[LimitedProvider.claude.rawValue])

        var callbackCount = 0
        let fixedDate = currentDate
        var store = AgentHandoverStore(now: { fixedDate })
        func makeCodexIdentity(modelID: String, revision: UInt64 = 1) -> HandoverIdentity {
            HandoverIdentity(
                modelID: modelID,
                connection: ConnectionIdentity(provider: "codex", accountRevision: revision),
                accountMark: .codex(revision: revision, signedIn: true, uncertain: false)
            )
        }
        let initialPolicy = settings.handoverPolicy(for: .claude)
        store.observeAutomaticIdentity(
            for: .claude,
            policy: initialPolicy,
            currentIdentity: makeCodexIdentity(modelID: "codex/gpt-6.3-astra")
        )

        settings.onHandoverSettingsChanged = {
            callbackCount += 1
            let updatedPolicy = self.settings.handoverPolicy(for: .claude)
            let id = updatedPolicy.successor.map { makeCodexIdentity(modelID: $0.modelID) }
            store.observeAutomaticIdentity(for: .claude, policy: updatedPolicy, currentIdentity: id)
        }

        settings.setHandoverSuccessorModelSelection("codex/gpt-6.2-sol", for: .claude)
        XCTAssertEqual(settings.handoverMode, .auto)
        XCTAssertEqual(settings.handoverAutoApprovedAddresses, originalBindings)
        XCTAssertEqual(callbackCount, 1)

        // With refreshed baseline, `.auto` proceeds automatically for the newly selected model.
        store.recordLimit(for: .claude, rawResetsAt: currentDate.addingTimeInterval(3600))
        let updatedPolicy = settings.handoverPolicy(for: .claude)
        let autoDecision = store.resolveDecision(
            for: .claude,
            policy: updatedPolicy,
            currentSuccessorIdentity: makeCodexIdentity(modelID: "codex/gpt-6.2-sol")
        )
        if case let .proceedAutomatic(successor, viaConsent) = autoDecision {
            XCTAssertEqual(successor.modelID, "codex/gpt-6.2-sol")
            XCTAssertFalse(viaConsent)
        } else {
            XCTFail("Expected .proceedAutomatic for refreshed model baseline, got \(autoDecision)")
        }

        // 3. Under active "until reset" consent (`.ask`), changing the successor model revokes automatic reuse so next task asks.
        settings.handoverMode = .ask
        settings.setHandoverSuccessorModelSelection("codex/gpt-6.3-astra", for: .claude)
        var askStore = AgentHandoverStore(now: { fixedDate })
        askStore.recordLimit(for: .claude, rawResetsAt: currentDate.addingTimeInterval(3600))
        let oldSuccessor = try XCTUnwrap(settings.handoverPolicy(for: .claude).successor)
        askStore.grantUntilReset(
            for: .claude,
            successor: oldSuccessor,
            identity: makeCodexIdentity(modelID: oldSuccessor.modelID)
        )
        XCTAssertNotNil(askStore.activeUntilResetSubstitution(for: .claude, policy: settings.handoverPolicy(for: .claude)))

        settings.setHandoverSuccessorModelSelection("codex/gpt-6.2-sol", for: .claude)
        let newPolicy = settings.handoverPolicy(for: .claude)
        XCTAssertNil(askStore.activeUntilResetSubstitution(for: .claude, policy: newPolicy))
        let askDecision = askStore.resolveDecision(
            for: .claude,
            policy: newPolicy,
            currentSuccessorIdentity: makeCodexIdentity(modelID: "codex/gpt-6.2-sol")
        )
        if case let .askUser(successor) = askDecision {
            XCTAssertEqual(successor.modelID, "codex/gpt-6.2-sol")
        } else {
            XCTFail("Expected .askUser after switching model during until-reset consent, got \(askDecision)")
        }
    }

    func testTicket16K4CorruptedSavedModelsNeverEnableAutoAndRespectControlledSettings() throws {
        // Controlled settings registration.
        XCTAssertTrue(AppSettings.savedKeys.contains("handoverClaudeSuccessorModel"))
        XCTAssertTrue(AppSettings.savedKeys.contains("handoverCodexSuccessorModel"))
        XCTAssertTrue(ControlledSettings.keys.contains("handoverClaudeSuccessorModel"))
        XCTAssertTrue(ControlledSettings.keys.contains("handoverCodexSuccessorModel"))

        // Corrupted values of wrong types, control characters, newlines, >200 chars, or other-provider prefix
        // must count as "no model chosen" (fallback to lastModel) and NEVER enable `.auto`.
        let corruptedValues: [Any] = [
            42,
            true,
            ["codex/gpt-6.2-sol"],
            ["model": "codex/gpt-6.2-sol"],
            Data([0x01, 0x02]),
            "codex/gpt-6.2-sol\nsecond-line",
            "codex/gpt-6.2-sol\rcarriage",
            "codex/gpt-6.2-sol\ttab",
            "codex/gpt-6.2-sol\u{0000}nul",
            "codex/gpt-6.2-sol\u{001B}[31m",
            "codex/" + String(repeating: "a", count: 200),
            "ollama/qwen3.6:27b-q4_K_M",
        ]

        for (index, badValue) in corruptedValues.enumerated() {
            let sName = "corrupt-model-\(index)-\(UUID().uuidString)"
            let d = try XCTUnwrap(InMemoryDefaults(suiteName: sName))
            defer { d.removePersistentDomain(forName: sName) }
            d.set(["codex", "claude"], forKey: "providerList.saved")
            d.set("codex", forKey: "handoverClaudeSuccessor")
            d.set(["codex": "gpt-6.1-sol"], forKey: "providerModels")
            d.set(badValue, forKey: "handoverClaudeSuccessorModel")

            let loaded = AppSettings(defaults: d, preferredLanguages: ["pl-PL"])
            XCTAssertEqual(loaded.handoverMode, .ask, "case \(index) must never enable .auto")
            XCTAssertEqual(loaded.handoverPolicy(for: .claude).mode, .ask, "case \(index)")
            XCTAssertEqual(loaded.handoverPolicy(for: .claude).successor?.modelID, "codex/gpt-6.1-sol",
                           "case \(index) must fall back to lastModel(for:)")

            // Audit 16, D1: with "Take over automatically" saved, it would take over without a question.
            loaded.handoverMode = .auto
            XCTAssertEqual(loaded.handoverPolicy(for: .claude).mode, .auto)
            d.set(badValue, forKey: "handoverClaudeSuccessorModel")
            XCTAssertEqual(AppSettings(defaults: d, preferredLanguages: ["pl-PL"]).handoverPolicy(for: .claude).mode, .ask,
                           "case \(index): an unreadable model must bring the question back")
            for readable in ["", "codex/gpt-6.2-sol"] {
                d.set(readable, forKey: "handoverClaudeSuccessorModel")
                d.set("auto", forKey: "handoverMode")
                XCTAssertEqual(AppSettings(defaults: d, preferredLanguages: ["pl-PL"]).handoverPolicy(for: .claude).mode, .auto, readable)
            }
        }
        // Audit 16, D3: a model whose name can't be saved is not offered.
        settings.markProviderSaved("codex")
        settings.setRememberedModel(String(repeating: "a", count: 250), for: "codex")
        let offered = settings.handoverSuccessorSections(for: .claude).flatMap(\.choices).map(\.modelID)
        XCTAssertTrue(offered.contains("codex/gpt-6.2-sol"))
        XCTAssertTrue(offered.allSatisfy { $0.count <= AppSettings.maxHandoverModelLength }, "\(offered.map(\.count))")

        // Clearing selection writes "" and never removes the controlled keys.
        settings.markProviderSaved("codex")
        settings.setHandoverSuccessorModelSelection("codex/gpt-6.2-sol", for: .claude)
        XCTAssertEqual(defaults.object(forKey: "handoverClaudeSuccessorModel") as? String, "codex/gpt-6.2-sol")
        settings.setHandoverSuccessorModelSelection("", for: .claude)
        XCTAssertEqual(defaults.object(forKey: "handoverClaudeSuccessorModel") as? String, "")
        XCTAssertEqual(defaults.object(forKey: "handoverClaudeSuccessor") as? String, "")
    }

    /// VoiceOver gets one list per row: its name once, the connection with the model as its value, and what the row is for.
    func testTicket16K5VoiceOverExposesConnectionAndModelInSettingsWindow() async throws {
        struct List: Equatable {
            let name: String
            let value: String
            let hint: String
        }
        func lists(in root: NSObject) -> [List] {
            var found: [List] = [], queue = [root], visited = Set<ObjectIdentifier>()
            while !queue.isEmpty {
                let object = queue.removeFirst()
                guard visited.insert(ObjectIdentifier(object)).inserted else { continue }
                // SwiftUI's nodes answer these selectors without adopting the protocol.
                func read(_ key: String) -> Any? {
                    object.responds(to: NSSelectorFromString(key)) ? object.value(forKey: key) : nil
                }
                func string(_ key: String) -> String {
                    let raw = read(key)
                    return (raw as? String) ?? (raw as? NSAttributedString)?.string ?? ""
                }
                if string("accessibilityRole") == NSAccessibility.Role.popUpButton.rawValue {
                    found.append(List(name: string("accessibilityLabel"), value: string("accessibilityValue"), hint: string("accessibilityHelp")))
                }
                queue += ((read("accessibilityChildren") as? [Any]) ?? []).compactMap { $0 as? NSObject }
                if let view = object as? NSView { queue += view.subviews }
            }
            return found
        }
        AccessibleTexts.enable(true)
        defer { AccessibleTexts.enable(false) }

        for lang in [InterfaceLanguage.polish, InterfaceLanguage.english] {
            let sName = "a11y-16-\(lang.rawValue)-\(UUID().uuidString)"
            let d = try XCTUnwrap(InMemoryDefaults(suiteName: sName))
            defer { d.removePersistentDomain(forName: sName) }
            let app = AppSettings(defaults: d, preferredLanguages: [lang == .polish ? "pl-PL" : "en-US"])
            app.interfaceLanguage = lang
            app.cliInstallCheck = { _ in false }
            app.activateAI(model: "sonnet")
            app.markProviderSaved(AppSettings.claudeProviderID)
            app.markProviderSaved("codex")
            app.setHandoverSuccessorModelSelection("codex/gpt-6.2-sol", for: .claude)
            app.setHandoverSuccessorModelSelection("opus", for: .codex)

            let keys = APIKeyStore(allowsEnvironment: false, environment: { [:] },
                                   address: { [weak app] in app?.keyAddress(for: $0) })
            keys.usesKeychain = false
            let controller = SettingsWindowController(
                settings: app,
                permissions: StubPermissionsForTicket16(),
                keys: keys,
                codexStatusProvider: { nil },
                makeProviderState: {
                    UIProviderSetupState(
                        testConnection: { _ in ModelConnectionTest(ok: false, firstTokenMs: 0, totalMs: 0, message: "stub") },
                        listProviderModels: { _, _ in [] },
                        openCodeSignIn: { .absent }
                    )
                },
                autosavesFrame: false
            )
            defer { controller.forceCloseForTesting() }
            let window = controller.windowForTesting
            window.alphaValue = 0
            window.ignoresMouseEvents = true
            controller.navigateToAI(.limit)
            window.contentView?.layoutSubtreeIfNeeded()
            for _ in 0..<12 { await Task.yield() }
            try await Task.sleep(for: .milliseconds(150))
            window.contentView?.layoutSubtreeIfNeeded()

            let expected = [
                List(name: L10n.tr("settings.limit.claude"), value: "Codex (GPT-6.2 Sol)",
                     hint: L10n.format("settings.limit.successor_hint", "Claude")),
                List(name: L10n.tr("settings.limit.codex"), value: "Claude (Opus 5.6)",
                     hint: L10n.format("settings.limit.successor_hint", "Codex")),
            ]
            let content = try XCTUnwrap(window.contentView)
            var found: [List] = []
            for _ in 0..<60 where found != expected { // the tree is built after somebody has asked for it
                found = lists(in: content)
                if found != expected { try await Task.sleep(for: .milliseconds(50)) }
            }
            XCTAssertEqual(found, expected, lang.rawValue)
        }
    }
}
