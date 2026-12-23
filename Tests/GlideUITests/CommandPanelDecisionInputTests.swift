import AppKit
import GlideTestSupport
import XCTest
@testable import GlideCore
@testable import Glide

/// Command panel decision-input rules, Stop handling, keyboard control (Escape / Return), Classic and Hybrid
/// bar surfaces, and preference-preserving onboarding after retiring the two-mode switcher.
/// Runs offscreen on isolated settings and keys with fake events, clock, and VoiceOver state.
@MainActor
final class CommandPanelDecisionInputTests: XCTestCase {
    private var suite = ""
    private var defaults: UserDefaults!
    private var settings: AppSettings!
    private var panel: CommandPanelController!
    private var delegate: Delegate!
    private var model: CommandPanelModel { panel.model }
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

    private final class TestPermissions: PermissionsProviding {
        func state(_ kind: PermissionKind) -> PermissionState { .granted }
        func request(_ kind: PermissionKind) async -> PermissionState { .granted }
        func openSystemSettings(_ kind: PermissionKind) {}
    }

    override func setUp() async throws {
        suite = "app.glide.tests.panel-decision-input-\(UUID().uuidString)"
        defaults = try XCTUnwrap(InMemoryDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        settings = AppSettings(defaults: defaults, preferredLanguages: ["en-US"])
        settings.cliInstallCheck = { _ in false }
        let keys = APIKeyStore(allowsEnvironment: false, environment: { [:] },
                               address: { [weak settings] in settings?.keyAddress(for: $0) })
        keys.usesKeychain = false
        panel = CommandPanelController(settings: settings, offscreen: true, keys: keys,
                                       codexAccounts: CodexAccountTracker())
        delegate = Delegate()
        panel.delegate = delegate
        panel.currentInputEvent = { [unowned self] in self.event }
        panel.isVoiceOverRunning = { [unowned self] in self.voiceOver }
        panel.uptime = { [unowned self] in self.now }
    }

    override func tearDown() async throws {
        panel.hide()
        panel = nil
        settings = nil
        delegate = nil
        defaults = nil
        InMemoryDefaults().removePersistentDomain(forName: suite)
    }

    private func key(_ code: UInt16, _ characters: String, at time: TimeInterval, repeat isRepeat: Bool = false,
                     modifiers: NSEvent.ModifierFlags = []) -> NSEvent? {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: time, windowNumber: 0,
                         context: nil, characters: characters, charactersIgnoringModifiers: characters,
                         isARepeat: isRepeat, keyCode: code)
    }

    // MARK: - Stop and pending decision cards

    func testStopDeclinesConfirmationAndCancelsSpeechConsentInBothBars() async throws {
        for hybrid in [false, true] {
            settings.hybridBar = hybrid
            panel.debugReset()

            // Stop declines a pending action confirmation and notifies delegate.
            let confirmTask = Task { @MainActor in await self.panel.agentConfirm("Send email to Anna?") }
            for _ in 0..<200 where model.confirmationID == nil { await Task.yield() }
            XCTAssertNotNil(model.confirmationID, "hybrid=\(hybrid)")
            XCTAssertTrue(panel.hasPendingConfirmation, "hybrid=\(hybrid)")

            let stopsBefore = delegate.stops
            model.onStop()
            let approved = await confirmTask.value
            XCTAssertFalse(approved, "hybrid=\(hybrid): Stop declines confirmation")
            XCTAssertFalse(panel.hasPendingConfirmation, "hybrid=\(hybrid)")
            XCTAssertEqual(delegate.stops, stopsBefore + 1, "hybrid=\(hybrid)")

            // Stop cancels an Apple Speech consent card without saving any answer or losing the draft.
            model.input = "keep my draft"
            let speechID = try XCTUnwrap(panel.requestAppleSpeechConsent(), "hybrid=\(hybrid)")
            XCTAssertEqual(model.appleSpeechRequestID, speechID)
            XCTAssertTrue(panel.hasPendingAppleSpeechConsent)

            model.onStop()
            XCTAssertNil(model.appleSpeechRequestID, "hybrid=\(hybrid)")
            XCTAssertFalse(panel.hasPendingConfirmation, "hybrid=\(hybrid)")
            XCTAssertEqual(settings.appleSpeechConsent, .undecided, "hybrid=\(hybrid)")
            XCTAssertEqual(model.input, "keep my draft", "hybrid=\(hybrid)")
            XCTAssertEqual(delegate.stops, stopsBefore + 2, "hybrid=\(hybrid)")
        }
    }

    // MARK: - Keyboard control (Escape & Return)

    func testKeyboardEscapeAndReturnControlBusyTaskDraftAndConsentCard() throws {
        // Double Escape within 1 s stops a busy task (first Escape arms it).
        panel.focusInput()
        panel.agentTaskStarted("Open Safari")
        panel.agentPhaseChanged(.acting)
        XCTAssertTrue(model.phase.isBusy)
        XCTAssertFalse(model.escapeArmed)

        event = key(53, "\u{1b}", at: now)
        model.onEscape()
        XCTAssertTrue(model.escapeArmed, "first Escape arms Stop")
        XCTAssertEqual(delegate.stops, 0)

        now += 0.3
        event = key(53, "\u{1b}", at: now)
        model.onEscape()
        XCTAssertFalse(model.escapeArmed)
        XCTAssertEqual(delegate.stops, 1, "second Escape within 1 s requests Stop")

        // Back to idle: Return submits non-empty draft; Escape clears draft first, then hides bar.
        panel.agentPhaseChanged(.idle)
        panel.focusInput()
        model.input = "check calendar"
        event = key(36, "\r", at: now)
        model.onReturn()
        XCTAssertEqual(delegate.submitted, ["check calendar"])
        XCTAssertEqual(model.input, "")

        model.input = "temporary draft"
        event = key(53, "\u{1b}", at: now)
        model.onEscape()
        XCTAssertEqual(model.input, "", "first Escape clears the draft")
        XCTAssertTrue(panel.isVisible)

        event = key(53, "\u{1b}", at: now)
        model.onEscape()
        XCTAssertFalse(panel.isVisible, "second Escape on empty idle bar hides it")

        // Pending Apple Speech consent card: Return neither grants nor sends kept draft; Escape closes card.
        panel.focusInput()
        model.input = "open Notes"
        let speechID = try XCTUnwrap(panel.requestAppleSpeechConsent())
        now += 1
        event = key(36, "\r", at: now)
        model.onReturn()
        XCTAssertEqual(model.appleSpeechRequestID, speechID)
        XCTAssertEqual(settings.appleSpeechConsent, .undecided)
        XCTAssertEqual(model.input, "open Notes")
        XCTAssertEqual(delegate.submitted, ["check calendar"])

        event = key(53, "\u{1b}", at: now)
        model.onEscape()
        XCTAssertNil(model.appleSpeechRequestID)
        XCTAssertEqual(settings.appleSpeechConsent, .undecided)
        XCTAssertEqual(model.input, "open Notes")
    }

    // MARK: - Both bars & legacy profile without retired mode state

    func testBothBarsKeepCoreSurfacesAndIgnoreLegacyWorkModeDefaults() throws {
        let legacySuite = "app.glide.tests.panel-legacy-profile-\(UUID().uuidString)"
        let legacyDefaults = try XCTUnwrap(InMemoryDefaults(suiteName: legacySuite))
        legacyDefaults.removePersistentDomain(forName: legacySuite)
        defer { InMemoryDefaults().removePersistentDomain(forName: legacySuite) }

        // Simulate a Preview 1-5 profile that may still carry a leftover workMode key in defaults.
        legacyDefaults.set(true, forKey: "hasCompletedOnboarding")
        legacyDefaults.set("showMe", forKey: "workMode")
        let legacySettings = AppSettings(defaults: legacyDefaults, preferredLanguages: ["en-US"])
        legacySettings.cliInstallCheck = { _ in false }
        let keys = APIKeyStore(allowsEnvironment: false, environment: { [:] },
                               address: { [weak legacySettings] in legacySettings?.keyAddress(for: $0) })
        keys.usesKeychain = false
        let legacyPanel = CommandPanelController(settings: legacySettings, offscreen: true, keys: keys,
                                                 codexAccounts: CodexAccountTracker())
        defer { legacyPanel.hide() }

        for hybrid in [false, true] {
            legacySettings.hybridBar = hybrid
            legacyPanel.debugReset()
            legacyPanel.show()
            XCTAssertEqual(legacyPanel.model.surface, .resting, "hybrid=\(hybrid)")
            XCTAssertFalse(legacyPanel.hasPendingConfirmation, "hybrid=\(hybrid)")

            legacyPanel.focusInput()
            XCTAssertEqual(legacyPanel.model.surface, .typing, "hybrid=\(hybrid)")
            XCTAssertTrue(legacyPanel.model.showsComposerToolbar, "hybrid=\(hybrid)")

            legacyPanel.agentTaskStarted("Open Safari")
            legacyPanel.agentPhaseChanged(.acting)
            XCTAssertEqual(legacyPanel.model.surface, .working, "hybrid=\(hybrid)")
            XCTAssertEqual(legacyPanel.model.compactTask, hybrid, "hybrid=\(hybrid)")

            legacyPanel.agentSaid("Safari is open.")
            legacyPanel.agentPhaseChanged(.idle)
            XCTAssertEqual(legacyPanel.model.surface, .finished, "hybrid=\(hybrid)")
            XCTAssertEqual(legacyPanel.model.outcome, .done, "hybrid=\(hybrid)")
            XCTAssertEqual(legacyPanel.model.usesHybridCard, hybrid, "hybrid=\(hybrid)")

            // Stopped tasks always stay on the non-hybrid stopped surface so the outcome stays explicit.
            legacyPanel.agentTaskStarted("Close tab")
            legacyPanel.agentPhaseChanged(.acting)
            legacyPanel.noteStopRequested()
            legacyPanel.agentPhaseChanged(.idle)
            XCTAssertEqual(legacyPanel.model.outcome, .stopped, "hybrid=\(hybrid)")
            XCTAssertFalse(legacyPanel.model.usesHybridCard, "hybrid=\(hybrid)")
        }
    }

    // MARK: - Onboarding preserves preferences

    func testOnboardingLeavesUserPreferencesUntouchedWhenOpenedAndClosed() throws {
        let freshSuite = "app.glide.tests.onboarding-clean-prefs-\(UUID().uuidString)"
        let freshDefaults = try XCTUnwrap(InMemoryDefaults(suiteName: freshSuite))
        freshDefaults.removePersistentDomain(forName: freshSuite)
        defer { InMemoryDefaults().removePersistentDomain(forName: freshSuite) }

        let freshSettings = AppSettings(defaults: freshDefaults, preferredLanguages: ["en-US"])
        freshSettings.cliInstallCheck = { _ in false }
        let keys = APIKeyStore(allowsEnvironment: false, environment: { [:] },
                               address: { [weak freshSettings] in freshSettings?.keyAddress(for: $0) })
        keys.usesKeychain = false
        let onboarding = OnboardingWindowController(
            settings: freshSettings,
            claudeStatus: { ClaudeStatus() },
            permissions: TestPermissions(),
            hotKeyName: "⌥Space",
            keys: keys,
            codexStatusProvider: { nil },
            codexAccount: { CodexAccountMark(revision: 0, signedIn: false) },
            makeProviderState: {
                UIProviderSetupState(
                    testConnection: { _ in ModelConnectionTest(ok: false, firstTokenMs: 0, totalMs: 0, message: "stub") },
                    listProviderModels: { _, _ in [] },
                    openCodeSignIn: { .absent })
            }
        )
        let window = onboarding.windowForTesting
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.contentView?.layoutSubtreeIfNeeded()
        XCTAssertTrue(onboarding.requestClose())
        XCTAssertNil(freshDefaults.persistentDomain(forName: freshSuite), "opening and closing onboarding writes no preferences")
        XCTAssertFalse(freshSettings.confirmEveryChange)
        XCTAssertEqual(freshSettings.appleSpeechConsent, .undecided)
        XCTAssertFalse(freshSettings.hasCompletedOnboarding)
    }

    // MARK: - Pure DeliberateDecisionInput rule

    func testDeliberateDecisionInputRule() {
        typealias Input = DeliberateDecisionInput
        func admits(_ input: Input?, shownAt: TimeInterval? = 100, now: TimeInterval = 101, voiceOver: Bool = false) -> Bool {
            Input.admits(input, shownAt: shownAt, now: now, voiceOver: voiceOver, minimumAge: 0.4)
        }
        XCTAssertTrue(admits(Input(kind: .click, timestamp: 101)))
        XCTAssertTrue(admits(Input(kind: .space, timestamp: 101)))
        XCTAssertFalse(admits(Input(kind: .space, timestamp: 101, isRepeat: true)))
        XCTAssertFalse(admits(Input(kind: .key, timestamp: 101)))
        XCTAssertFalse(admits(Input(kind: .click, timestamp: 101, isSynthetic: true)))
        XCTAssertFalse(admits(Input(kind: .click, timestamp: 100.2)), "on its way when the card came up")
        XCTAssertFalse(admits(Input(kind: .click, timestamp: 101), now: 100.2), "the card has only just come up")
        XCTAssertFalse(admits(nil))
        XCTAssertTrue(admits(nil, voiceOver: true))
        XCTAssertTrue(admits(Input(kind: .other, timestamp: 101), voiceOver: true))
        XCTAssertTrue(admits(Input(kind: .click, timestamp: 50), voiceOver: true), "an older click: the last event seen")
        XCTAssertFalse(admits(Input(kind: .click, timestamp: 99.8), voiceOver: true), "a click around the card")
        XCTAssertFalse(admits(Input(kind: .key, timestamp: 100.1), voiceOver: true))
        XCTAssertFalse(admits(Input(kind: .key, timestamp: 50), voiceOver: true), "an older Return")
        XCTAssertFalse(admits(Input(kind: .key, timestamp: 50, isRepeat: true), voiceOver: true))
        XCTAssertFalse(admits(Input(kind: .space, timestamp: 50, isRepeat: true), voiceOver: true))
        XCTAssertTrue(admits(Input(kind: .voiceOverSpace, timestamp: 101), voiceOver: true))
        XCTAssertFalse(admits(Input(kind: .voiceOverSpace, timestamp: 101)), "without VoiceOver: push to talk")
        XCTAssertFalse(admits(Input(kind: .voiceOverSpace, timestamp: 50), voiceOver: true), "not fresh")
        XCTAssertFalse(admits(Input(kind: .click, timestamp: 101, isSynthetic: true), voiceOver: true))
        XCTAssertFalse(admits(Input(kind: .click, timestamp: 50), shownAt: nil, now: 101), "an older click is not a press")
        XCTAssertTrue(admits(Input(kind: .click, timestamp: 50), shownAt: nil, now: 101, voiceOver: true),
                      "with VoiceOver: only the last event seen")
        XCTAssertTrue(admits(Input(kind: .click, timestamp: 101), shownAt: nil))
        XCTAssertFalse(admits(nil, shownAt: nil))
        XCTAssertTrue(admits(Input(kind: .click, timestamp: 100.9)), "a fresh click still counts")
        XCTAssertFalse(admits(Input(kind: .click, timestamp: 100.5), now: 120), "an older click from after the card")
        XCTAssertFalse(admits(Input(kind: .space, timestamp: 100.5), now: 120), "an older Space from after the card")
        XCTAssertFalse(admits(Input(kind: .click, timestamp: 100.5), now: 120, voiceOver: true))
        XCTAssertFalse(admits(Input(kind: .click, timestamp: 100.3), now: 100.6), "recent, but as the card came up")
        XCTAssertFalse(admits(Input(kind: .click, timestamp: 102)), "from the future")
        XCTAssertFalse(admits(Input(kind: .click, timestamp: 102), voiceOver: true))
        XCTAssertFalse(admits(Input(kind: .key, timestamp: 50, isRepeat: true), shownAt: nil, voiceOver: true))
    }
}
