import Combine
import GlideTestSupport
import XCTest
@testable import GlideCore
@testable import Glide

@MainActor
final class AstraClipPolicyTests: XCTestCase {
    func testRefusalExplainsSettingsFirstThenBusyAgentThenDictation() {
        usePolishInterface()
        XCTAssertNil(AstraClipPolicy.refusal(settingsBlocker: nil, agentBusy: false, voiceActive: false))
        XCTAssertEqual(AstraClipPolicy.refusal(settingsBlocker: "off", agentBusy: true, voiceActive: true), "off")
        let busy = AstraClipPolicy.refusal(settingsBlocker: nil, agentBusy: true, voiceActive: true)
        XCTAssertTrue(busy?.contains("zadanie") == true, busy ?? "")
        let voice = AstraClipPolicy.refusal(settingsBlocker: nil, agentBusy: false, voiceActive: true)
        XCTAssertTrue(voice?.contains("dyktowanie") == true, voice ?? "")
    }

    func testPanelStatusIsShortAndSaysHowEachStageEnds() {
        usePolishInterface()
        XCTAssertNil(AstraClipPolicy.panelStatus(.idle, shortcut: "⌃⌥V"))
        let started = Date()
        let preparing = AstraClipPolicy.panelStatus(.starting, shortcut: "⌃⌥V")
        let recording = AstraClipPolicy.panelStatus(.recording, shortcut: "⌃⌥V", recordingStartedAt: started)
        let analyzing = AstraClipPolicy.panelStatus(.analyzing, shortcut: "⌃⌥V")
        XCTAssertEqual(preparing?.stage, .preparing)
        XCTAssertEqual(recording?.stage, .recording)
        XCTAssertEqual(analyzing?.stage, .analyzing)
        XCTAssertEqual(recording?.startedAt, started)
        XCTAssertEqual(recording?.title, "Astra nagrywa ekran i dźwięk")
        XCTAssertEqual(recording?.detail, "Puść ⌃⌥V, żeby wysłać (sama wyśle po 10 s) · Esc anuluje")
        XCTAssertEqual(analyzing?.title, "Astra analizuje klip…")
        XCTAssertTrue(analyzing?.detail.contains("Esc anuluje") == true)
        XCTAssertTrue(preparing?.detail.contains("Esc") == true)
        XCTAssertTrue(recording?.isCapturing == true)
        XCTAssertTrue(preparing?.isCapturing == true)
        XCTAssertFalse(analyzing?.isCapturing ?? true)
        // Short enough for the 520 pt bar: the title at 14 pt, the detail at 11 pt, never cut at the start.
        for status in [preparing, recording, analyzing].compactMap({ $0 }) {
            XCTAssertLessThanOrEqual(status.title.count, 36, status.title)
            XCTAssertLessThanOrEqual(status.detail.count, 64, status.detail)
            XCTAssertFalse(status.title.contains("Astra:"))
        }
    }

    func testOnlyStartingAndRecordingTakeTheScreenAndSound() {
        XCTAssertTrue(AstraClipPolicy.isCapturing(.starting))
        XCTAssertTrue(AstraClipPolicy.isCapturing(.recording))
        XCTAssertFalse(AstraClipPolicy.isCapturing(.analyzing))
        XCTAssertFalse(AstraClipPolicy.isCapturing(.idle))
    }

    func testPromptAsksForAPolishDescriptionWithoutCommands() {
        usePolishInterface()
        XCTAssertTrue(AstraClipPolicy.prompt.contains("po polsku"))
        XCTAssertTrue(AstraClipPolicy.prompt.contains("nie pisz poleceń"))
        XCTAssertTrue(AstraClipPolicy.prompt.contains("bez Markdown"))
        XCTAssertTrue(AstraClipPolicy.prompt.contains("czytany na głos"))
        XCTAssertEqual(AstraClipPolicy.displayText("  Widać film.\n"), "Astra: Widać film.")
        XCTAssertEqual(AstraClipPolicy.errorText(AstraCaptureError.screenRecordingPermissionDenied),
                       "Astra: Brak uprawnień Nagrywania ekranu (Screen Recording).")
    }

    func testPlainTextDropsMarkdownButKeepsTheWords() {
        let markdown = """
        ## Opis klipu
        **Na ekranie** widać _film_ o kotach.
        - Lektor mówi: „koty śpią 16 godzin”.
        1. Napis `snake_case` na dole.
        ```
        rm -rf /
        ```
        > cytat
        """
        XCTAssertEqual(AstraClipPolicy.plainText(markdown),
                       "Opis klipu Na ekranie widać film o kotach. Lektor mówi: „koty śpią 16 godzin”. "
                       + "Napis snake_case na dole. rm -rf / cytat")
        XCTAssertEqual(AstraClipPolicy.displayText("**Widać** film."), "Astra: Widać film.")
        XCTAssertEqual(AstraClipPolicy.plainText("Zwykły tekst, bez zmian."), "Zwykły tekst, bez zmian.")
    }

    private func makeSettings() -> (AppSettings, () -> Void) {
        let suite = "app.glide.tests.astra-\(UUID().uuidString)"
        let defaults = InMemoryDefaults(suiteName: suite)!
        return (AppSettings(defaults: defaults, preferredLanguages: ["pl-PL"]), {
            defaults.removePersistentDomain(forName: suite)
            L10n.setSelection(.system)
        })
    }

    func testCodexImageInputOffBlocksClipsLikeScreenshotsNever() {
        let (settings, cleanup) = makeSettings()
        defer { cleanup() }
        settings.model = AppSettings.astraClipModelID
        settings.astraClipConsent = true
        XCTAssertNil(settings.astraClipBlocker)
        XCTAssertTrue(settings.codexAcceptsImages)

        settings.setImageMode(.never, for: .codex)
        XCTAssertFalse(settings.codexAcceptsImages)
        XCTAssertEqual(settings.astraClipBlocker, L10n.tr("astra.blocker.codex_images", language: .polish))
        XCTAssertTrue(settings.holdsAstraClipShortcut, "held, so a press says why")
        XCTAssertEqual(AstraClipPolicy.refusal(settingsBlocker: settings.astraClipBlocker, agentBusy: false,
                                               voiceActive: false), settings.astraClipBlocker)

        settings.setImageMode(.always, for: .codex)
        XCTAssertNil(settings.astraClipBlocker)
        // Another provider's Image input doesn't matter.
        settings.setImageMode(.never, for: .openai)
        XCTAssertNil(settings.astraClipBlocker)
    }

    func testChangingImageInputNotifiesTheAppWithTheNewValueStored() async {
        let (settings, cleanup) = makeSettings()
        defer { cleanup() }
        settings.model = AppSettings.astraClipModelID
        settings.astraClipConsent = true
        var blockersSeen: [String?] = []
        let expectation = expectation(description: "change delivered")
        let subscription = settings.shortcutAndClipSettingsChanges.sink {
            blockersSeen.append(settings.astraClipBlocker)
            expectation.fulfill()
        }
        settings.setImageMode(.never, for: .codex)
        await fulfillment(of: [expectation], timeout: 20)
        XCTAssertEqual(blockersSeen.count, 1)
        XCTAssertNotNil(blockersSeen.first ?? nil, "read on delivery, the blocker already sees Off")
        subscription.cancel()
    }

    func testAClipIsNotSentOnceClipsAreBlockedAtTheMomentOfSending() async throws {
        let (settings, cleanup) = makeSettings()
        defer { cleanup() }
        settings.model = AppSettings.astraClipModelID
        settings.astraClipConsent = true
        var sent = 0
        let analyze = AstraClipPolicy.guardedAnalyze(settings: settings, analyze: { _, _, _ in
            await MainActor.run { sent += 1 }
            return "opis"
        })
        let text = try await analyze("p", [Data([1])], Data([2]))
        XCTAssertEqual(text, "opis")
        XCTAssertEqual(sent, 1)

        settings.setImageMode(.never, for: .codex)
        let blocker = try XCTUnwrap(settings.astraClipBlocker)
        do {
            _ = try await analyze("p", [Data([1])], Data([2]))
            XCTFail("must not send")
        } catch {
            XCTAssertEqual(error as? AstraClipPolicy.Blocked, AstraClipPolicy.Blocked(message: blocker))
            XCTAssertEqual(AstraClipPolicy.errorText(error), "Astra: " + blocker)
        }
        XCTAssertEqual(sent, 1, "nothing left the Mac")
    }

    /// The controller as AppDelegate wires it: Image input switched Off while the key is held. The settings
    /// observer cancels the clip, and if the release wins the race the send-time check stops it.
    func testImageInputOffDuringRecordingSendsNothing() async throws {
        let (settings, cleanup) = makeSettings()
        defer { cleanup() }
        settings.model = AppSettings.astraClipModelID
        settings.astraClipConsent = true
        var sent = 0
        var errors: [String] = []
        let controller = AstraClipController(
            isEnabled: true, prompt: AstraClipPolicy.prompt,
            startCapture: {},
            finishCapture: { (frames: [Data([0xFF, 0xD8, 0xFF])], audioWAV: Data("RIFF".utf8)) },
            cancelCapture: {},
            analyze: AstraClipPolicy.guardedAnalyze(settings: settings, analyze: { _, _, _ in
                await MainActor.run { sent += 1 }
                return "opis"
            }),
            onError: { errors.append(AstraClipPolicy.errorText($0)) })
        controller.shortcutPressed()
        for _ in 0..<50 where controller.status != .recording { await Task.yield() }
        XCTAssertEqual(controller.status, .recording)
        settings.setImageMode(.never, for: .codex)
        controller.shortcutReleased() // before the observer's next-turn cancel
        for _ in 0..<200 where errors.isEmpty { await Task.yield() }
        XCTAssertEqual(sent, 0)
        XCTAssertEqual(errors, ["Astra: " + (settings.astraClipBlocker ?? "")])
        XCTAssertEqual(controller.status, .idle)
    }

    func testPinnedCodexConfigNeverReadsAKey() {
        var asked: [String] = []
        let key: (String, URL) -> String = { presetID, address in
            asked.append("\(presetID) \(address.host ?? "")")
            return "sk-test"
        }
        let codex = ModelPreset.codex.makeConfig(model: "gpt-6.3-astra", systemPrompt: "", baseURL: nil)
        let pinnedCodex = AppSettings.pinnedConfig(codex, presetID: "codex", key: key)
        XCTAssertEqual(pinnedCodex.apiKey, "")
        XCTAssertEqual(asked, [], "no Keychain read for Codex")

        let openai = ModelPreset.openai.makeConfig(model: "gpt-x", systemPrompt: "", baseURL: nil)
        let pinnedOpenAI = AppSettings.pinnedConfig(openai, presetID: "openai", key: key)
        XCTAssertEqual(pinnedOpenAI.apiKey, "sk-test")
        XCTAssertEqual(asked, ["openai api.openai.com"], "other providers still read a replaced key")
        XCTAssertEqual(pinnedOpenAI.model, "gpt-x")
    }

    func testClipShortcutIsHeldOnlyWithConsentAndTheAstraModel() {
        let suite = "app.glide.tests.astra-\(UUID().uuidString)"
        let defaults = InMemoryDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        XCTAssertFalse(settings.holdsAstraClipShortcut)
        settings.model = AppSettings.astraClipModelID
        XCTAssertFalse(settings.holdsAstraClipShortcut, "no consent yet")
        settings.astraClipConsent = true
        XCTAssertTrue(settings.holdsAstraClipShortcut)
        settings.screenshotPolicy = .never
        XCTAssertTrue(settings.holdsAstraClipShortcut, "held, so a press can say why nothing is recorded")
        XCTAssertNotNil(settings.astraClipBlocker)
        settings.model = "codex/gpt-6.2-sol"
        XCTAssertFalse(settings.holdsAstraClipShortcut)
    }

    /// The controller wired the way AppDelegate wires it: a quick tap sends nothing; a hold sends one clip and
    /// the description comes back as text only.
    func testControllerWiredLikeTheAppSendsOnlyOnRelease() async throws {
        var analyzed: [(String, Int, Int)] = []
        var results: [String] = []
        var cancels = 0
        let controller = AstraClipController(
            isEnabled: true, prompt: AstraClipPolicy.prompt,
            startCapture: {},
            finishCapture: { (frames: [Data([0xFF, 0xD8, 0xFF])], audioWAV: Data("RIFF".utf8)) },
            cancelCapture: { cancels += 1 },
            analyze: { prompt, frames, audio in
                await MainActor.run { analyzed.append((prompt, frames.count, audio.count)) }
                return "Na ekranie gra film."
            },
            onResult: { results.append($0) })

        controller.shortcutPressed()
        controller.shortcutReleased() // released before the capture started
        for _ in 0..<50 { await Task.yield() }
        XCTAssertTrue(analyzed.isEmpty)

        controller.shortcutPressed()
        for _ in 0..<50 where controller.status != .recording { await Task.yield() }
        XCTAssertEqual(controller.status, .recording)
        controller.shortcutReleased()
        for _ in 0..<200 where results.isEmpty { await Task.yield() }
        XCTAssertEqual(results, ["Na ekranie gra film."])
        XCTAssertEqual(analyzed.count, 1)
        XCTAssertEqual(analyzed.first?.0, AstraClipPolicy.prompt)
        _ = cancels
    }

    // MARK: The Codex account a clip is bound to at its press

    private let accountA: [String: Any] = ["account": ["type": "chatgpt", "email": "a@example.com", "planType": "plus"]]
    private let accountB: [String: Any] = ["account": ["type": "chatgpt", "email": "b@example.com", "planType": "plus"]]

    func testAClipCarriesTheAccountConfirmedAtItsPressAndTheSettingsCheck() async throws {
        let (settings, cleanup) = makeSettings()
        defer { cleanup() }
        settings.model = AppSettings.astraClipModelID
        settings.astraClipConsent = true
        let tracker = CodexAccountTracker()
        tracker.confirmed(CodexAccountIdentity(accountRead: accountA), refreshed: false)
        let atPress = try XCTUnwrap(CodexMedia.accountBinding(tracker.snapshot))
        var sentWith: [CodexMedia.AccountBinding] = []
        let bind = AstraClipPolicy.bindAnalysis(settings: settings, account: { tracker.snapshot }) { account, _, _, _ in
            await MainActor.run { sentWith.append(account) }
            return "opis"
        }

        let analyze = try bind()
        // Another account signs in while the key is held: the clip still names the press's account, which
        // CodexMedia then finds changed and refuses (CodexMediaTests).
        tracker.confirmed(CodexAccountIdentity(accountRead: accountB), refreshed: false)
        let text = try await analyze("p", [Data([1])], Data([2]))
        XCTAssertEqual(text, "opis")
        XCTAssertEqual(sentWith, [atPress])
        XCTAssertNotEqual(CodexMedia.accountBinding(tracker.snapshot), atPress)

        // Consent and the other clip settings are still checked at the moment of sending, as before.
        let next = try bind()
        settings.astraClipConsent = false
        let blocker = try XCTUnwrap(settings.astraClipBlocker)
        do {
            _ = try await next("p", [Data([1])], Data([2]))
            XCTFail("must not send")
        } catch {
            XCTAssertEqual(error as? AstraClipPolicy.Blocked, AstraClipPolicy.Blocked(message: blocker))
        }
        XCTAssertEqual(sentWith.count, 1, "nothing left the Mac")
        XCTAssertTrue(settings.astraClipConsent == false, "the check reads consent, it never changes it")
    }

    func testWithoutAConfirmedAccountThePressIsRefusedInTheSettingsWords() throws {
        let (settings, cleanup) = makeSettings()
        defer { cleanup() }
        settings.model = AppSettings.astraClipModelID
        settings.astraClipConsent = true
        let tracker = CodexAccountTracker()
        var sent = 0
        let bind = AstraClipPolicy.bindAnalysis(settings: settings, account: { tracker.snapshot }) { _, _, _, _ in
            await MainActor.run { sent += 1 }
            return "opis"
        }
        func refusal() -> String? {
            do {
                _ = try bind()
                return nil
            } catch {
                return (error as? AstraClipPolicy.Blocked)?.message
            }
        }

        let notChecked = CodexAccountDisplay.notChecked
        XCTAssertEqual(refusal(), notChecked.title + ". " + notChecked.detail, "nothing read yet")

        tracker.record(.notSignedIn, sessionConfirmed: false)
        let signedOut = CodexAccountDisplay.status(.signedOut)
        XCTAssertEqual(refusal(), signedOut.title + ". " + signedOut.detail)

        tracker.record(.notChatGPTAccount("apiKey"), sessionConfirmed: false)
        let apiKey = CodexAccountDisplay.status(.apiKey)
        XCTAssertEqual(refusal(), apiKey.title + ". " + apiKey.detail)

        tracker.confirmed(nil, refreshed: false)
        XCTAssertEqual(refusal(), L10n.tr("provider.account.changed_during_check"), "a ChatGPT account Codex can't name")

        tracker.confirmed(CodexAccountIdentity(accountRead: accountA), refreshed: false)
        XCTAssertNil(refusal(), "confirmed and named")
        tracker.endAccount()
        let ended = try XCTUnwrap(refusal(), "an ended sign-in")
        XCTAssertEqual(ended, notChecked.title + ". " + notChecked.detail)
        XCTAssertEqual(sent, 0)
        XCTAssertFalse(ended.contains("codex login"), "no Terminal command")
    }

    /// The controller wired the way AppDelegate is to wire it: with no confirmed account a press records
    /// nothing, shows the reason and holds no connection.
    func testControllerWithoutAConfirmedAccountRecordsNothing() async throws {
        let (settings, cleanup) = makeSettings()
        defer { cleanup() }
        settings.model = AppSettings.astraClipModelID
        settings.astraClipConsent = true
        let tracker = CodexAccountTracker()
        var starts = 0
        var sent = 0
        var errors: [String] = []
        let controller = AstraClipController(
            isEnabled: true, prompt: AstraClipPolicy.prompt,
            startCapture: { starts += 1 },
            finishCapture: { (frames: [Data([0xFF, 0xD8, 0xFF])], audioWAV: Data("RIFF".utf8)) },
            cancelCapture: {},
            rules: nil,
            bindAnalysis: AstraClipPolicy.bindAnalysis(settings: settings, account: { tracker.snapshot }) { _, _, _, _ in
                await MainActor.run { sent += 1 }
                return "opis"
            },
            onError: { errors.append(AstraClipPolicy.errorText($0)) })

        controller.shortcutPressed()
        for _ in 0..<50 { await Task.yield() }
        XCTAssertEqual(starts, 0)
        XCTAssertEqual(controller.status, .idle)
        XCTAssertFalse(controller.isConnectionInUse)
        XCTAssertEqual(errors, ["Astra: " + AstraClipPolicy.accountRefusal(tracker.snapshot)])
        controller.shortcutReleased()

        tracker.confirmed(CodexAccountIdentity(accountRead: accountA), refreshed: false)
        controller.shortcutPressed()
        for _ in 0..<50 where controller.status != .recording { await Task.yield() }
        XCTAssertEqual(controller.status, .recording)
        XCTAssertTrue(controller.isConnectionInUse)
        controller.shortcutReleased()
        for _ in 0..<200 where sent == 0 || controller.isConnectionInUse { await Task.yield() }
        XCTAssertEqual(starts, 1)
        XCTAssertEqual(sent, 1)
        XCTAssertFalse(controller.isConnectionInUse)
        XCTAssertEqual(errors.count, 1)
    }
}
