import AppKit
import XCTest
import GlideCore
import GlideTestSupport
@testable import Glide

@MainActor
private final class SettingsTestHotKeyRegistrar: HotKeyRegistrar {
    final class Registration: HotKeyRegistration {
        var active = true
        func unregister() { active = false }
    }

    func register(_ combo: HotKeyCombo, onPress: @escaping @MainActor () -> Void,
                  onRelease: @escaping @MainActor () -> Void) -> HotKeyRegistration? {
        Registration()
    }
}

@MainActor
final class SettingsNavigationTests: XCTestCase {
    private var suites: [String] = []

    override func setUp() {
        super.setUp()
        L10n.setSelection(.english)
    }

    override func tearDown() {
        for suite in suites { InMemoryDefaults().removePersistentDomain(forName: suite) }
        suites = []
        L10n.setSelection(.system)
        super.tearDown()
    }

    private func makeSettings() -> AppSettings {
        let suite = "app.glide.tests.settings-nav-\(UUID().uuidString)"
        suites.append(suite)
        return AppSettings(defaults: InMemoryDefaults(suiteName: suite)!, preferredLanguages: ["en-US"])
    }

    func testSectionsExposeConsistentMetadataAndKeyboardNavigation() {
        let sections = SettingsSection.allCases
        XCTAssertEqual(sections, [.appearance, .ai, .voice, .shortcuts, .commands, .astraClips, .behavior, .permissions])
        for (idx, section) in sections.enumerated() {
            XCTAssertFalse(section.title.isEmpty)
            XCTAssertFalse(section.subtitle.isEmpty)
            XCTAssertFalse(section.systemImage.isEmpty)
            XCTAssertEqual(section.shortcutNumber, idx + 1)
            XCTAssertEqual(SettingsSection.section(forShortcutNumber: idx + 1), section)
        }
        XCTAssertNil(SettingsSection.section(forShortcutNumber: 0))
        XCTAssertNil(SettingsSection.section(forShortcutNumber: 9))
        XCTAssertEqual(SettingsSection.section(forShortcutNumber: 5), .commands)
        XCTAssertEqual(Set(sections.map(\.title)).count, sections.count, "Titles must not repeat")
        XCTAssertEqual(SettingsBrand.wordmark, "Hyperglide")

        XCTAssertEqual(SettingsNavigationModel().selectedSection, .ai, "Settings still open on AI")
        XCTAssertEqual(SettingsSection.appearance.stepped(by: -1), .appearance)
        XCTAssertEqual(SettingsSection.ai.stepped(by: -1), .appearance)
        XCTAssertEqual(SettingsSection.ai.stepped(by: 1), .voice)
        XCTAssertEqual(SettingsSection.permissions.stepped(by: 1), .permissions)
        XCTAssertEqual(SettingsSection.permissions.stepped(by: -1), .behavior)
    }

    func testSwitchingSectionCancelsActiveShortcutRecordingAndRestoresShortcuts() {
        let settings = makeSettings()
        let registrar = SettingsTestHotKeyRegistrar()
        let center = ShortcutCenter(settings: settings, registrar: registrar)
        center.refresh()
        XCTAssertEqual(center.registered[.glide], settings.hotKey)

        let nav = SettingsNavigationModel(initialSection: .shortcuts)
        center.recorder.start(role: .glide)
        XCTAssertTrue(center.isRecording)
        XCTAssertEqual(center.recordingRole, .glide)
        XCTAssertTrue(center.recorder.isMonitoring)
        XCTAssertNil(center.registered[.glide])

        // Re-selecting the same section does not cancel recording.
        nav.select(.shortcuts, canceling: center)
        XCTAssertTrue(center.isRecording)
        XCTAssertEqual(center.recordingRole, .glide)

        // Switching to another section cancels recording and restores registered shortcuts.
        nav.select(.voice, canceling: center)
        XCTAssertEqual(nav.selectedSection, .voice)
        XCTAssertFalse(center.isRecording)
        XCTAssertNil(center.recordingRole)
        XCTAssertFalse(center.recorder.isMonitoring)
        XCTAssertEqual(center.registered[.glide], settings.hotKey)

        // Arrow navigation and number shortcuts also cancel active recording.
        center.recorder.start(role: .astraClip)
        XCTAssertTrue(center.isRecording)
        nav.moveSelection(by: 1, canceling: center)
        XCTAssertEqual(nav.selectedSection, .shortcuts)
        XCTAssertFalse(center.isRecording)

        center.recorder.start(role: .glide)
        XCTAssertTrue(nav.selectShortcutNumber(2, canceling: center))
        XCTAssertEqual(nav.selectedSection, .ai)
        XCTAssertFalse(center.isRecording)
    }

    func testAstraClipSummaryCoversSonnetOffAndReadyStates() {
        let settings = makeSettings()
        let center = ShortcutCenter(settings: settings, registrar: SettingsTestHotKeyRegistrar())
        center.astraClipWanted = { settings.holdsAstraClipShortcut }

        // Sonnet selected and clips off -> clearly says Sonnet is active and offers switch to Astra.
        settings.model = "sonnet"
        settings.astraClipConsent = false
        let offWithSonnet = SettingsAstraClipSummary.evaluate(settings: settings, shortcuts: center)
        XCTAssertEqual(offWithSonnet.tone, .off)
        XCTAssertTrue(offWithSonnet.detail.contains("Claude Sonnet"))
        XCTAssertTrue(offWithSonnet.detail.contains("gpt-6.3-astra"))
        XCTAssertEqual(offWithSonnet.quickAction, .switchToAstra)

        // Consent on while Sonnet selected -> needs switch to Astra.
        settings.astraClipConsent = true
        let consentWithSonnet = SettingsAstraClipSummary.evaluate(settings: settings, shortcuts: center)
        XCTAssertEqual(consentWithSonnet.tone, .needsSwitchToAstra)
        XCTAssertEqual(consentWithSonnet.badgeText, "Needs Astra")
        XCTAssertEqual(consentWithSonnet.quickAction, .switchToAstra)

        // Switch to Astra with Screenshots Never -> blocked on Screenshots.
        settings.model = AppSettings.astraClipModelID
        settings.screenshotPolicy = .never
        let screenshotsNever = SettingsAstraClipSummary.evaluate(settings: settings, shortcuts: center)
        XCTAssertEqual(screenshotsNever.tone, .blocked)
        XCTAssertEqual(screenshotsNever.quickAction, .enableScreenshots)

        // Restore screenshots, block Codex images -> blocked on Codex Image input.
        settings.screenshotPolicy = .auto
        settings.setImageMode(.never, for: .codex)
        let imagesOff = SettingsAstraClipSummary.evaluate(settings: settings, shortcuts: center)
        XCTAssertEqual(imagesOff.tone, .blocked)
        XCTAssertEqual(imagesOff.quickAction, .enableCodexImages)

        // Restore images, clear shortcut -> blocked on shortcut.
        settings.setImageMode(.automatic, for: .codex)
        settings.astraClipHotKey = nil
        let noShortcut = SettingsAstraClipSummary.evaluate(settings: settings, shortcuts: center)
        XCTAssertEqual(noShortcut.tone, .blocked)
        XCTAssertEqual(noShortcut.quickAction, .openShortcuts)

        // Restore shortcut & refresh -> Ready.
        settings.astraClipHotKey = .controlOptionV
        center.refresh()
        let ready = SettingsAstraClipSummary.evaluate(settings: settings, shortcuts: center)
        XCTAssertEqual(ready.tone, .ready)
        XCTAssertEqual(ready.badgeText, "Ready · ⌃⌥V")
        XCTAssertNil(ready.quickAction)
        XCTAssertTrue(ready.detail.contains("let go"), "Ready copy explains the clip is sent on release")
        XCTAssertTrue(ready.detail.contains("10 s"), "Ready copy names the real 10 s limit")
    }

    func testAstraClipMaxSecondsMatchesCaptureLimit() {
        XCTAssertEqual(SettingsAstraClipSummary.maxClipSeconds, 10)
        XCTAssertEqual(Duration.seconds(SettingsAstraClipSummary.maxClipSeconds), AstraCapture.defaultMaxDuration)
    }

    func testAstraClipChecklistReportsEveryBlockerWithItsValue() {
        let settings = makeSettings()
        let center = ShortcutCenter(settings: settings, registrar: SettingsTestHotKeyRegistrar())
        center.astraClipWanted = { settings.holdsAstraClipShortcut }

        settings.model = "sonnet"
        settings.astraClipConsent = false
        settings.screenshotPolicy = .never
        settings.setImageMode(.never, for: .codex)
        settings.astraClipHotKey = nil
        center.refresh()
        let blocked = SettingsAstraClipCheck.evaluate(settings: settings, shortcuts: center)
        XCTAssertEqual(blocked.map(\.kind), SettingsAstraClipCheck.Kind.allCases)
        XCTAssertTrue(blocked.allSatisfy { !$0.isMet }, "Every condition is unmet: \(blocked)")
        XCTAssertEqual(blocked.first { $0.kind == .screenshots }?.value, "Never")
        XCTAssertEqual(blocked.first { $0.kind == .shortcut }?.value, "Off")
        XCTAssertTrue(blocked.first { $0.kind == .model }?.value.contains("Sonnet") ?? false)

        settings.astraClipConsent = true
        settings.model = AppSettings.astraClipModelID
        settings.screenshotPolicy = .auto
        settings.setImageMode(.automatic, for: .codex)
        settings.astraClipHotKey = .controlOptionV
        center.refresh()
        let ready = SettingsAstraClipCheck.evaluate(settings: settings, shortcuts: center)
        XCTAssertTrue(ready.allSatisfy(\.isMet), "Every condition is met: \(ready)")
        XCTAssertEqual(ready.first { $0.kind == .shortcut }?.value, "⌃⌥V")
        XCTAssertEqual(SettingsAstraClipSummary.evaluate(settings: settings, shortcuts: center).tone, .ready)
    }

    func testVoiceMenuBarNoteNamesTheSwitchesThatLiveInTheMenu() {
        XCTAssertTrue(SettingsVoiceCopy.menuBarNote.contains("Push-to-talk sounds"))
        XCTAssertTrue(SettingsVoiceCopy.menuBarNote.contains("Presentation Mode"))
        XCTAssertTrue(SettingsVoiceCopy.menuBarNote.contains("menu bar"))
    }

    func testVoicePrivacyCopyNeverClaimsAudioNeverLeavesMacAndMentionsAppleCloudAndAstraClips() {
        for accuracy in VoiceAccuracy.allCases {
            let text = SettingsVoiceCopy.privacyDescription(for: accuracy)
            XCTAssertFalse(text.contains("Audio never leaves your Mac"),
                           "Must not claim audio never leaves Mac for \(accuracy)")
            XCTAssertTrue(text.contains("Apple"), "Should explain Apple Speech Recognition behavior")
            XCTAssertTrue(text.contains("Astra clips"), "Should mention separate Astra clips")
            XCTAssertTrue(text.contains("OpenAI"), "Should mention OpenAI for Astra clips")
        }
        let best = SettingsVoiceCopy.privacyDescription(for: .best)
        XCTAssertTrue(best.contains("Cohere Transcribe"))
    }

    func testMicrophoneSummaryDisplaysDefaultConnectedAndDisconnectedDevices() {
        let devices = [
            AudioInputDevice(deviceID: 1, uid: "built-in", name: "MacBook Pro Microphone", isDefault: true),
            AudioInputDevice(deviceID: 2, uid: "shure-mv7", name: "Shure MV7+", isDefault: false),
        ]

        XCTAssertEqual(
            SettingsVoiceCopy.systemMicrophoneLabel(defaultDeviceName: "MacBook Pro Microphone"),
            "System default (MacBook Pro Microphone)"
        )
        XCTAssertEqual(
            SettingsVoiceCopy.activeMicrophoneSummary(selectedUID: "", savedName: "",
                                                      devices: devices, defaultDeviceName: "MacBook Pro Microphone"),
            "MacBook Pro Microphone (macOS default)"
        )
        XCTAssertEqual(
            SettingsVoiceCopy.activeMicrophoneSummary(selectedUID: "shure-mv7", savedName: "Shure MV7+",
                                                      devices: devices, defaultDeviceName: "MacBook Pro Microphone"),
            "Shure MV7+"
        )
        XCTAssertEqual(
            SettingsVoiceCopy.activeMicrophoneSummary(selectedUID: "missing-mic", savedName: "Blue Yeti",
                                                      devices: devices, defaultDeviceName: "MacBook Pro Microphone"),
            "Blue Yeti (not connected — using MacBook Pro Microphone)"
        )
    }
}
