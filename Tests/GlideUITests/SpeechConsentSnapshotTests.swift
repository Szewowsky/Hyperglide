import AppKit
import GlideTestSupport
import XCTest
@testable import GlideCore
@testable import Glide

/// The Apple Speech recipient (R6, issue 16) on screen, in Polish and English: the real bars offscreen (classic and
/// hybrid) and Settings › Voice at its minimum size, on isolated settings and keys, through the shared bar snapshot helpers. Read
/// from the accessibility tree; texts by key, so shorter wording on the same keys keeps passing. Nothing is pressed, no
/// permission is asked, nothing listens or downloads. PNGs (8, synthetic) only when `GLIDE_AI_CENTER_PREVIEWS` names a
/// folder, each once its checks hold: `work-speech-(pl|en)-(classic|hybrid|granted|denied)`.
extension CommandBarComposerSnapshotTests {

    private func exportSpeechPreview(_ name: String, to folder: URL?, _ render: (URL) -> String) throws {
        guard let folder else { return }
        let url = folder.appendingPathComponent("work-speech-\(name).png")
        let report = render(url)
        XCTAssertTrue(report.hasPrefix("window "), "\(name): \(report)")
        let image = try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: url)), name)
        XCTAssertGreaterThan(image.pixelsWide, 0, name)
        XCTAssertGreaterThan(image.pixelsHigh, 0, name)
    }

    private func absent(_ text: String) -> BarSnapshotCheck {
        BarSnapshotCheck(what: "no '\(text)'") { self.readableElement(text, in: $0) == nil }
    }

    // MARK: 1. The card before the first attempt that could send audio

    /// A fresh profile with a draft: the first attempt shows the card in both bars with its full title, the named
    /// recipient, "microphone off" and all three answers, inside the bar and usable. Asking saves no answer, keeps the
    /// draft, activates no AI, opens no microphone and sends nothing.
    func testAppleSpeechConsentCardNamesTheRecipientAndKeepsTheDraftInBothBarsInPolishAndEnglish() async throws {
        let previews = try barPreviewFolder()
        try await eachSnapshotBar("speech-card") { bar in
            let settings = bar.settings
            let panel = bar.panel
            let model = panel.model
            XCTAssertEqual(settings.appleSpeechConsent, .undecided, bar.state)
            XCTAssertFalse(settings.isAIActivated, bar.state)
            let draft = bar.polish ? "Otwórz ustawienia dźwięku" : "Open the sound settings"
            panel.focusInput()
            panel.debugSetInput(draft)

            let id = try XCTUnwrap(panel.requestAppleSpeechConsent(), bar.state)
            XCTAssertEqual(model.appleSpeechRequestID, id, bar.state)
            XCTAssertEqual(model.surface, .confirming, bar.state)
            XCTAssertNil(model.confirmation, "\(bar.state): the card is not an ordinary confirmation")
            let local = bar.tr("speech.consent.action.local_only")
            let type = bar.tr("speech.consent.action.type")
            let allow = bar.tr("speech.consent.action.allow")
            let ready = await assertBarSettled(bar.state, in: bar.window, [
                inside("title", bar.tr("speech.consent.title"), bar.window),
                inside("body naming recipient", bar.tr("speech.consent.body"), bar.window),
                inside("microphone", bar.tr("speech.consent.mic_off"), bar.window),
                inside("instruction", bar.tr("speech.consent.instruction"), bar.window),
                inside("answer", local, bar.window),
                inside("answer", type, bar.window),
                inside("answer", allow, bar.window),
                absent(bar.tr("bar.confirm.continue")),
            ])
            XCTAssertTrue(bar.tr("speech.consent.body").contains(bar.tr("speech.consent.recipient_name")),
                          "\(bar.state): recipient name must appear in the first sentence")
            if ready { try exportSpeechPreview(bar.state, to: previews) { panel.debugSnapshot(to: $0) } }

            XCTAssertEqual(model.appleSpeechRequestID, id, "\(bar.state): reading answers nothing")
            XCTAssertEqual(settings.appleSpeechConsent, .undecided, "\(bar.state): asking saves no answer")
            XCTAssertEqual(model.input, draft, "\(bar.state): the draft stays under the card")
            XCTAssertFalse(model.isListening, "\(bar.state): the card opens no microphone")
            XCTAssertFalse(settings.isAIActivated, "\(bar.state): the card activates no AI")
            XCTAssertTrue(bar.delegate.submitted.isEmpty, "\(bar.state): nothing is sent")
        }
    }

    // MARK: 2. Settings › Voice after consent and after revoking it

    /// Settings › Voice at the window's minimum size: after consent the recipient, "allowed" and "Revoke" with the
    /// footer are inside the window, and neither "Allow" nor "Decline"; after revoking (what "Revoke" saves) the status
    /// reads "declined" and only "Allow" is offered. Reading presses nothing and asks for no permission.
    func testVoiceSettingsOfferRevokeAfterConsentAndAllowAfterRevokingInPolishAndEnglish() async throws {
        let previews = try barPreviewFolder()
        NSApplication.shared.appearance = NSAppearance(named: .darkAqua)
        AccessibleTexts.enable(true)
        defer {
            AccessibleTexts.enable(false)
            AppLocalization.shared.resetToSystem()
        }
        for (lang, code) in [(InterfaceLanguage.polish, "pl"), (InterfaceLanguage.english, "en")] {
            let suiteName = "app.glide.tests.work-speech-settings-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(InMemoryDefaults(suiteName: suiteName), code)
            defaults.removePersistentDomain(forName: suiteName)
            defer { InMemoryDefaults().removePersistentDomain(forName: suiteName) }
            let settings = AppSettings(defaults: defaults, preferredLanguages: ["en-US"])
            settings.interfaceLanguage = lang
            settings.cliInstallCheck = { _ in false }
            settings.setAppleSpeechConsent(.granted)
            let language = settings.resolvedInterfaceLanguage
            func tr(_ key: String) -> String { L10n.tr("settings.voice.apple_consent.\(key)", language: language) }
            let keys = APIKeyStore(allowsEnvironment: false, environment: { [:] },
                                   address: { [weak settings] in settings?.keyAddress(for: $0) })
            keys.usesKeychain = false
            let controller = SettingsWindowController(
                settings: settings, permissions: SnapshotTestPermissions(), keys: keys, codexStatusProvider: { nil },
                makeProviderState: {
                    UIProviderSetupState(
                        testConnection: { _ in ModelConnectionTest(ok: false, firstTokenMs: 0, totalMs: 0, message: "stub") },
                        listProviderModels: { _, _ in [] },
                        openCodeSignIn: { .absent })
                }, autosavesFrame: false)
            defer { controller.forceCloseForTesting() }
            let window = controller.windowForTesting
            window.alphaValue = 0
            window.ignoresMouseEvents = true
            window.setContentSize(SettingsWindowController.minimumContentSize)
            controller.selectSection(.voice)
            XCTAssertEqual(controller.selectedSection, .voice, code)
            window.contentView?.layoutSubtreeIfNeeded()
            await waitForBar("\(code): Voice names the recipient section") {
                AccessibleTexts.all(in: window).contains(tr("header"))
            }

            let shared = [inside("recipient", tr("recipient"), window), inside("footer", tr("footer"), window)]
            let granted = await assertBarSettled("\(code)-granted", in: window, shared + [
                inside("status", tr("status.granted"), window),
                inside("revoke", tr("revoke"), window),
                absent(tr("allow")),
                absent(tr("decline")),
            ])
            if granted { try exportSpeechPreview("\(code)-granted", to: previews) { window.uiDebugSnapshot(to: $0) } }
            XCTAssertEqual(settings.appleSpeechConsent, .granted, "\(code): reading revokes nothing")

            settings.setAppleSpeechConsent(.denied)
            let denied = await assertBarSettled("\(code)-denied", in: window, shared + [
                inside("status", tr("status.denied"), window),
                inside("allow", tr("allow"), window),
                absent(tr("revoke")),
                absent(tr("decline")),
            ])
            if denied { try exportSpeechPreview("\(code)-denied", to: previews) { window.uiDebugSnapshot(to: $0) } }
            XCTAssertEqual(settings.appleSpeechConsent, .denied, "\(code): reading allows nothing")
        }
    }
}
