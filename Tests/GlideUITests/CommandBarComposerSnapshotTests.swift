import AppKit
import XCTest
@testable import GlideCore
@testable import Glide

/// Renders the composer offscreen (the panel is never visible: alpha 0, no keyboard) to PNGs, in light and
/// dark, and checks its footprint. PNGs are written only when GLIDE_COMPOSER_SNAPSHOTS names a folder.
@MainActor
final class CommandBarComposerSnapshotTests: XCTestCase {
    private var suite = ""

    private final class Delegate: PanelDelegate {
        let settings: AppSettings
        init(settings: AppSettings) { self.settings = settings }
        func panelSubmitted(_ text: String) {}
        func panelRequestedStop() {}
        func panelToggledVoice() {}
        func panelCancelledVoice() {}
        func panelRequestedNewConversation() {}
        func panelRequestedSettings() {}
        func panelSelectedModel(_ modelID: String) { settings.activateAI(model: modelID) }
    }

    override func tearDown() {
        UserDefaults().removePersistentDomain(forName: suite)
        NSApplication.shared.appearance = nil
        super.tearDown()
    }

    private func pause(_ seconds: Double = 0.6) async {
        try? await Task.sleep(for: .seconds(seconds))
    }

    /// The content height, from the controller's snapshot description.
    private func height(_ description: String) -> CGFloat {
        guard let range = description.range(of: "contentHeight ") else { return 0 }
        let number = description[range.upperBound...].prefix { $0.isNumber || $0 == "." }
        return CGFloat(Double(number) ?? 0)
    }

    func testHybridAnswersStayAboveControlsAndRevertInPlace() async throws {
        APIKeyStore.shared.usesKeychain = false
        suite = "app.glide.tests.hybrid-\(UUID().uuidString)"
        let settings = AppSettings(defaults: UserDefaults(suiteName: suite)!)
        settings.hybridBar = true
        settings.activateAI(model: "sonnet")
        settings.effort = "medium"
        settings.voiceCommitPause = 1.5
        NSApplication.shared.appearance = NSAppearance(named: .darkAqua)
        let panel = CommandPanelController(settings: settings, offscreen: true)
        let path = ProcessInfo.processInfo.environment["GLIDE_COMPOSER_SNAPSHOTS"]
        let folder = path.map { URL(fileURLWithPath: $0) } ?? FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer {
            panel.hide()
            if path == nil { try? FileManager.default.removeItem(at: folder) }
        }
        @discardableResult
        func shot(_ name: String, wait: Double = 0.6) async throws -> CGFloat {
            await pause(wait)
            // Then the window's own geometry: the delayed shrink done and nothing laid out again (within pollBar's limit).
            let settled = await pollBar { panel.debugLayoutSettled }
            XCTAssertTrue(settled, "hybrid-\(name): the bar's frame did not settle before the shot")
            let url = folder.appendingPathComponent("hybrid-\(name).png")
            let info = panel.debugSnapshot(to: url)
            let image = try XCTUnwrap(NSImage(contentsOf: url), info)
            let measured = height(info)
            XCTAssertGreaterThan(measured, 35, info)
            XCTAssertLessThanOrEqual(measured, panel.model.maxCardHeight + 1, info)
            XCTAssertEqual(image.size.width / image.size.height, panel.model.width / measured, accuracy: 0.06,
                           "hybrid-\(name): \(info)")
            return measured
        }

        panel.show()
        try await shot("rest")
        panel.focusInput()
        try await shot("input")
        let window = try XCTUnwrap(panel.model.textField?.window, "The remaining field must still belong to the panel after the spring settles")
        let original = window.frame
        panel.agentTaskStarted("Jak nagrać strzałki w Screen Studio?")
        panel.agentPhaseChanged(.acting)
        panel.agentActivity("Sprawdzam Screen Studio")
        try await shot("work")
        XCTAssertGreaterThan(window.frame.midX, original.midX)
        XCTAssertEqual(window.frame.maxY, original.maxY, accuracy: 1)
        panel.agentSaid("1. W Screen Studio wybierz ekran lub obszar.\n2. W Hyperglide włącz tryb prezentacji.")
        panel.agentPhaseChanged(.idle)
        let answer = try await shot("reply")
        XCTAssertEqual(window.frame.midX, original.midX, accuracy: 1)
        XCTAssertEqual(window.frame.maxY, original.maxY, accuracy: 1)
        panel.setListening(true)
        panel.setLiveTranscript("A jak zostawić je na dłużej?")
        for level: Float in [0.2, 0.7, 0.4, 0.8] { panel.setVoiceLevel(level) }
        let live = try await shot("voice", wait: 1.2)
        XCTAssertEqual(window.frame.midX, original.midX, accuracy: 1)
        XCTAssertEqual(window.frame.maxY, original.maxY, accuracy: 1)
        XCTAssertGreaterThan(live, answer + 30)
        XCTAssertLessThan(live, answer + 75)
        settings.hybridBar = false
        let classic = try await shot("voice-classic", wait: 1.1)
        XCTAssertGreaterThan(classic, live)
        settings.hybridBar = true
        let restored = try await shot("voice-restored")
        XCTAssertEqual(live, restored, accuracy: 1)
        panel.setListening(true, pushToTalk: true)
        let hold = try await shot("hold")
        XCTAssertEqual(hold, VoicePill.size.height, accuracy: 1)
        panel.setListening(false)
        panel.setLiveTranscript(nil)
        panel.agentTaskStarted("A jak zostawić je na dłużej?")
        panel.agentPhaseChanged(.acting)
        panel.agentSaid("1. W Behavior wyłącz usuwanie po ruchu myszy.\n2. Wyłącz też wygaszanie po 8 sekundach.")
        panel.agentPhaseChanged(.idle)
        panel.model.historyExpanded = true
        let history = try await shot("history")
        XCTAssertGreaterThan(history, answer + 40)
        panel.focusInput()
        panel.debugSetInput("Jak to ustawić?")
        try await shot("draft")
        let field = try XCTUnwrap(panel.model.textField)
        XCTAssertTrue(field.window === window)
        settings.hybridBar = false
        try await shot("classic")
        XCTAssertTrue(panel.model.textField === field)
        settings.hybridBar = true
        XCTAssertEqual(panel.model.input, "Jak to ustawić?")
        panel.model.showsEffortDial = true
        let withDial = try await shot("effort")
        XCTAssertTrue(panel.model.textField === field)
        XCTAssertEqual(field.stringValue, "Jak to ustawić?")
        XCTAssertTrue(field.window === window)
        XCTAssertTrue(panel.model.showsEffortDial)
        XCTAssertGreaterThan(withDial, answer + 120)
        panel.agentTaskStarted("Pokaż szczegóły")
        panel.agentPhaseChanged(.acting)
        panel.agentSaid(String(repeating: "W ustawieniach głosu możesz zmienić mikrofon oraz długość pauzy. ", count: 40))
        panel.agentPhaseChanged(.idle)
        panel.setListening(true)
        panel.setLiveTranscript(String(repeating: "Dłuższa wypowiedź z kilkoma pytaniami. ", count: 8))
        try await shot("long")
        panel.setListening(false)
        panel.setLiveTranscript(nil)
        panel.agentTaskStarted("Który model wybrać?")
        panel.agentPhaseChanged(.acting)
        panel.agentSaid("1. Otwórz Voice w ustawieniach Hyperglide.\n2. Wybierz Parakeet TDT v3.")
        panel.agentPhaseChanged(.idle)
        panel.model.historyExpanded = true
        try await shot("history-long")
        // Only the latest reply has step numbers in the accent, blue in the default look, in this column, outside the toolbar.
        let png = try Data(contentsOf: folder.appendingPathComponent("hybrid-history-long.png"))
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: png))
        let scale = CGFloat(bitmap.pixelsWide) / panel.model.width
        let skip = Int(65 * scale)
        guard bitmap.pixelsHigh > 2 * skip else { return XCTFail("History viewport is missing") }
        let rows = (skip..<(bitmap.pixelsHigh - skip)).filter { y in
            (Int(21 * scale)..<Int(39 * scale)).contains { x in
                guard let c = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { return false }
                return c.blueComponent - c.redComponent > 0.3
            }
        }
        XCTAssertGreaterThan((rows.last ?? 0) - (rows.first ?? 0), Int(19 * scale), "Both steps should be visible below the question")
        panel.clearConversation()
        panel.focusInput()
        panel.debugSetInput("")
        panel.setModel("codex/gpt-6.3-astra")
        try await shot("codex")
    }

    func testComposerStatesRenderInLightAndDark() async throws {
        APIKeyStore.shared.usesKeychain = false
        suite = "app.glide.tests.composer-snap-\(UUID().uuidString)"
        let settings = AppSettings(defaults: UserDefaults(suiteName: suite)!)
        settings.hybridBar = false
        settings.activateAI(model: "sonnet")
        settings.effort = "medium"
        settings.voiceCommitPause = 1.5
        let panel = CommandPanelController(settings: settings, offscreen: true)
        let delegate = Delegate(settings: settings)
        panel.delegate = delegate
        let folder = ProcessInfo.processInfo.environment["GLIDE_COMPOSER_SNAPSHOTS"].map { URL(fileURLWithPath: $0) }
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("glide-composer-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder ?? scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }

        var heights: [String: CGFloat] = [:]
        for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", NSAppearance.Name.darkAqua)] {
            NSApplication.shared.appearance = NSAppearance(named: appearance)
            func shot(_ state: String) {
                let url = (folder ?? scratch).appendingPathComponent("composer-\(state)-\(name).png")
                let description = panel.debugSnapshot(to: url)
                heights["\(state)-\(name)"] = height(description)
                XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), "\(state)-\(name): \(description)")
            }

            panel.debugReset()
            panel.model.onSelectModel("sonnet")
            panel.show()
            panel.resignKeyFocus()
            await pause()
            shot("resting")
            panel.focusInput()
            await pause()
            shot("claude-empty")

            panel.model.onSelectModel("codex/gpt-6.3-astra")
            panel.model.onSelectEffort("xhigh")
            panel.debugSetInput("Zaznacz strzałką miejsce, w którym zmieniam model.")
            await pause()
            shot("codex-draft")
            panel.model.showsEffortDial = true
            await pause()
            shot("effort")
            panel.model.onEscape()
            XCTAssertFalse(panel.model.showsEffortDial)
            XCTAssertTrue(panel.model.canSend)

            panel.model.onSelectModel("openai/gpt-5.4-mini")
            await pause()
            shot("openai-no-level")

            panel.debugReset()
            panel.model.onSelectModel("sonnet")
            panel.agentTaskStarted("Gdzie zmienię model?")
            panel.agentPhaseChanged(.acting)
            panel.agentSaid("Kliknij Sonnet pod polem tekstowym. Z listy możesz wybrać Astrę.")
            panel.agentPhaseChanged(.idle)
            await pause()
            shot("reply")
            panel.setListening(true)
            panel.setLiveTranscript("A jak zmienię poziom rozumowania?")
            for level: Float in [0.2, 0.7, 0.4, 0.8] { panel.setVoiceLevel(level) }
            await pause(1)
            shot("followup")
            panel.setListening(true, pushToTalk: true)
            await pause()
            shot("ptt-reply")
            panel.setLiveTranscript(nil)
            panel.setListening(false)
            panel.agentTaskStarted("A jak zmienię poziom rozumowania?")
            panel.agentPhaseChanged(.acting)
            panel.agentSaid("Kliknij Medium obok nazwy modelu i przesuń suwak.")
            panel.agentPhaseChanged(.idle)
            panel.focusInput()
            await pause()
            shot("conversation")

            panel.debugReset()
            panel.focusInput()
            panel.setListening(true)
            panel.setLiveTranscript("Otwórz T3 Code i wpisz pomysł na następny odcinek.")
            for level: Float in [0.12, 0.62, 0.67, 0.40, 0.85, 0.45, 0.95] {
                panel.setVoiceLevel(level)
            }
            await pause()
            shot("listening")
            panel.setListening(true, pushToTalk: true)
            await pause()
            shot("ptt")
            panel.setListening(false)
            panel.debugReset()
            panel.resignKeyFocus()
            panel.showClipResult("Astra: Na ekranie pojawiły się kody 7314 i 2059. W nagraniu słychać „fioletowa żyrafa” i kod 4826.", autoShown: false)
            await pause()
            shot("astra")
            panel.debugReset()
            panel.agentTaskStarted("Przedstaw szczegóły")
            panel.agentPhaseChanged(.acting)
            panel.agentSaid(String(repeating: "W ustawieniach głosu możesz zmienić mikrofon oraz długość pauzy. ", count: 40))
            panel.agentPhaseChanged(.idle)
            panel.setListening(true)
            await pause()
            shot("long-reply")
            panel.debugReset()
        }
        panel.hide()

        for name in ["light", "dark"] {
            let typing = heights["claude-empty-\(name)"] ?? 0
            let listening = heights["listening-\(name)"] ?? 0
            XCTAssertGreaterThan(typing, CommandPanelView.rowHeight, "the toolbar adds a row while typing")
            XCTAssertGreaterThan(listening, GlyphDictationView.size.height)
            XCTAssertGreaterThan(heights["followup-\(name)"] ?? 0, listening + 45)
            XCTAssertGreaterThan(heights["ptt-reply-\(name)"] ?? 0, VoicePill.size.height + 45)
            let long = heights["long-reply-\(name)"] ?? 0
            XCTAssertGreaterThan(long, listening + 150)
            XCTAssertLessThanOrEqual(long, listening + CommandPanelView.replyMaxHeight + 50)
            XCTAssertEqual(heights["resting-\(name)"] ?? 0, CommandPanelView.restingSize.height, accuracy: 1)
            XCTAssertEqual(heights["ptt-\(name)"] ?? 0, VoicePill.size.height, accuracy: 1)
            XCTAssertGreaterThan(heights["effort-\(name)"] ?? 0, typing)
            XCTAssertEqual(heights["codex-draft-\(name)"] ?? 0, typing, accuracy: 1, "switching models never resizes the bar")
        }
        print("composer heights: \(heights.sorted { $0.key < $1.key })")
    }

    // MARK: A model checked from a conversation (09)

    /// Like the app's bar delegate for a pick: the real `requestModelSelection`; a refusal is shown with a repair of
    /// the refused model's own service, which the bar asks for through `panelRequestedAISetup(target:)`.
    private final class ModelCheckDelegate: PanelDelegate {
        let settings: AppSettings
        let keys: APIKeyStore
        var submitted: [String] = []
        var answers: [String?] = []
        var setupTargets: [SettingsAITarget] = []
        var onRefusal: @MainActor (_ problem: String, _ providerID: String) -> Void = { _, _ in }
        init(settings: AppSettings, keys: APIKeyStore) {
            self.settings = settings
            self.keys = keys
        }
        func panelSubmitted(_ text: String) { submitted.append(text) }
        func panelRequestedStop() {}
        func panelToggledVoice() {}
        func panelCancelledVoice() {}
        func panelRequestedNewConversation() {}
        func panelRequestedSettings() {}
        func panelRequestedAISetup(target: SettingsAITarget) { setupTargets.append(target) }
        func panelSelectedModel(_ modelID: String) {
            let providerID = ModelChoice.apiPreset(for: modelID)?.id ?? AppSettings.claudeProviderID
            settings.requestModelSelection(modelID, keys: keys) { [weak self] problem in
                self?.answers.append(problem)
                if let problem { self?.onRefusal(problem, providerID) }
            }
        }
    }

    /// A readiness check that answers only when the test does: no CLI, no account, no request.
    @MainActor
    private final class DelayedReadiness {
        private var pending: [CheckedContinuation<String?, Never>] = []
        var waiting: Int { pending.count }
        func check() async -> String? { await withCheckedContinuation { pending.append($0) } }
        func answer(_ problem: String?) {
            guard !pending.isEmpty else { return }
            pending.removeFirst().resume(returning: problem)
        }
        /// Leaves no continuation behind (a late answer is ignored by the settings).
        func answerAll() { while !pending.isEmpty { answer(nil) } }
    }

    /// What VoiceOver reads in the bar's window: label, value, whether it can be used (nil when not said) and frame in
    /// the content view's coordinates. Shared with other bar snapshot tests.
    struct BarElement: Equatable {
        let role: String?
        let label: String?
        let value: String?
        let enabled: Bool?
        let frame: NSRect
    }

    func barElements(in window: NSWindow) -> [BarElement] {
        guard let content = window.contentView else { return [] }
        var found: [BarElement] = []
        var seen = Set<ObjectIdentifier>()
        func text(_ any: Any?) -> String? { any as? String ?? (any as? NSAttributedString)?.string }
        func visit(_ object: NSObject) {
            guard seen.insert(ObjectIdentifier(object)).inserted else { return }
            func read(_ name: String) -> Any? { object.responds(to: NSSelectorFromString(name)) ? object.value(forKey: name) : nil }
            let role = text(read("accessibilityRole"))
            // A native menu control (a model or level pill's AXMenuButton) may give its name as its title, not a label.
            let namedByTitle = role == NSAccessibility.Role.menuButton.rawValue || role == NSAccessibility.Role.popUpButton.rawValue
            let label = text(read("accessibilityLabel")).flatMap { $0.isEmpty ? nil : $0 }
                ?? (namedByTitle ? text(read("accessibilityTitle")).flatMap { $0.isEmpty ? nil : $0 } : nil)
            let value = text(read("accessibilityValue")).flatMap { $0.isEmpty ? nil : $0 }
            if label != nil || value != nil, let screen = (read("accessibilityFrame") as? NSValue)?.rectValue {
                let enabled = object.responds(to: NSSelectorFromString("isAccessibilityEnabled"))
                    ? (object.value(forKey: "accessibilityEnabled") as? Bool) : nil
                found.append(BarElement(role: role, label: label, value: value, enabled: enabled,
                                        frame: content.convert(window.convertFromScreen(screen), from: nil)))
            }
            (read("accessibilityChildren") as? [Any])?.compactMap { $0 as? NSObject }.forEach(visit)
            if let view = object as? NSView { view.subviews.forEach(visit) }
        }
        visit(content)
        return found
    }

    /// Polls every 10 ms until `ready` holds, returning at once when it does; false after 10 s of wall time (a slow
    /// accessibility read never stretches it). Asserts nothing: the caller asserts what failed.
    private func pollBar(_ ready: @escaping @MainActor () -> Bool) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(10))
        while true {
            if ready() { return true }
            if clock.now >= deadline { return false }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    /// `pollBar`, failing with `what` if `ready` never holds.
    @discardableResult
    func waitForBar(_ what: String, file: StaticString = #filePath, line: UInt = #line,
                    _ ready: @escaping @MainActor () -> Bool) async -> Bool {
        let ok = await pollBar(ready)
        XCTAssertTrue(ok, what, file: file, line: line)
        return ok
    }

    /// Both bars in a conversation with a short current entry, in Polish and English: a pick from the bar goes through
    /// the real `requestModelSelection` with isolated keys and a delayed readiness check. While it is checked
    /// "Checking…" and Cancel are readable inside the bar, the model keeps its old label, the old repair hint is gone
    /// and Return sends nothing. A refusal shows the repair of the refused service and loses no text. PNGs (8, synthetic)
    /// only when `GLIDE_AI_CENTER_PREVIEWS` names a folder, each once the layout is ready and has stopped moving.
    func testModelCheckInAConversationKeepsTheEntryInBothBarsInPolishAndEnglish() async throws {
        let astra = "codex/gpt-6.3-astra"
        let codexID = try XCTUnwrap(ModelChoice.apiPreset(for: astra)?.id)
        XCTAssertNotEqual(codexID, AppSettings.claudeProviderID)
        let previewFolder: URL? = try {
            guard let path = ProcessInfo.processInfo.environment["GLIDE_AI_CENTER_PREVIEWS"], !path.isEmpty else { return nil }
            let folder = URL(fileURLWithPath: path, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            return folder
        }()
        NSApplication.shared.appearance = NSAppearance(named: .darkAqua)
        AccessibleTexts.enable(true)
        defer {
            AccessibleTexts.enable(false)
            AppLocalization.shared.resetToSystem()
        }

        for (lang, code, question, reply, entry) in [
            (InterfaceLanguage.polish, "pl", "Gdzie zmienię model?", "Kliknij Sonnet pod polem tekstowym.", "A Astra?"),
            (InterfaceLanguage.english, "en", "Where do I change the model?", "Click Sonnet below the text field.", "And Astra?"),
        ] {
            for hybrid in [false, true] {
                let layout = hybrid ? "hybrid" : "classic"
                let state = "\(code)-\(layout)"
                let suiteName = "app.glide.tests.bar-model-check-\(UUID().uuidString)"
                let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
                defaults.removePersistentDomain(forName: suiteName)
                let settings = AppSettings(defaults: defaults, preferredLanguages: ["en-US"])
                settings.interfaceLanguage = lang
                // Codex's files "found" and a confirmed ChatGPT account in a tracker of this test only: Astra is on the
                // menu from local state, without a process, a request or the app's shared account.
                settings.cliInstallCheck = { $0 == codexID }
                let accounts = CodexAccountTracker()
                accounts.confirmed(CodexAccountIdentity(accountRead: ["account": ["email": "tester@example.invalid", "planType": "plus"]]),
                                   refreshed: false)
                XCTAssertEqual(accounts.snapshot.status, .chatGPT, state)
                settings.modelReadinessServices = ModelReadinessServices(
                    claudeStatus: { _ in ClaudeStatus() },
                    codexAccount: { .chatGPT },
                    codexAccountMark: {
                        CodexAccountMark(revision: accounts.snapshot.accountRevision,
                                         signedIn: accounts.snapshot.status == .chatGPT)
                    },
                    listOpenCodeModels: { [] },
                    openCodeSignIn: { .absent },
                    listModels: { _, _ in [] })
                settings.hybridBar = hybrid
                XCTAssertTrue(settings.activateAI(model: "sonnet"), state)
                settings.effort = "medium"
                let readiness = DelayedReadiness()
                settings.modelReadinessCheck = { _, _ in await readiness.check() }
                let keys = APIKeyStore(allowsEnvironment: false, environment: { [:] },
                                       address: { [weak settings] in settings?.keyAddress(for: $0) })
                keys.usesKeychain = false
                let panel = CommandPanelController(settings: settings, offscreen: true, keys: keys, codexAccounts: accounts)
                let delegate = ModelCheckDelegate(settings: settings, keys: keys)
                panel.delegate = delegate
                // Astra is a choice of the bar's own menu (read without opening it), under Codex's section.
                XCTAssertTrue(panel.model.modelSections.first { $0.id == codexID }?.choices.contains { $0.id == astra } ?? false,
                              "\(state): Astra on the menu: \(panel.model.modelSections.map { ($0.id, $0.choices.map(\.id)) })")
                let language = settings.resolvedInterfaceLanguage
                let checking = L10n.tr("settings.claude.checking", language: language)
                let cancel = L10n.tr("provider.key.cancel", language: language)
                let modelLabel = L10n.tr("voice.model.a11y", language: language)
                let oldHint = L10n.tr("app.hint.claude_signed_out", language: language)
                let oldAction = L10n.tr("bar.hint.choose_ai", language: language)
                let repairTitle = L10n.tr("codex.status.check", language: language)
                let refusal = CodexAccountDisplay.status(.signedOut).title
                let oldName = ModelChoice.displayName(for: "sonnet")
                let newName = ModelChoice.displayName(for: astra)
                XCTAssertEqual(refusal, L10n.tr("codex.status.signed_out", language: language), state)
                delegate.onRefusal = { [weak panel] problem, providerID in
                    guard let panel else { return }
                    let model = panel.model
                    panel.setSetupHint(problem, actionTitle: repairTitle,
                                       actionHintKey: CommandPanelController.opensAISettingsHintKey,
                                       action: { [weak model] in model?.onOpenAISetupTarget(.provider(providerID)) })
                }
                defer {
                    panel.hide()
                    // Cancelled first, so a check still waiting answers late and changes nothing.
                    settings.cancelModelSelection()
                    readiness.answerAll()
                    withExtendedLifetime(delegate) {}
                    UserDefaults().removePersistentDomain(forName: suiteName)
                }

                // A conversation with a short current entry and an older repair hint about the active model.
                panel.show()
                panel.agentTaskStarted(question)
                panel.agentPhaseChanged(.acting)
                panel.agentSaid(reply)
                panel.agentPhaseChanged(.idle)
                panel.focusInput()
                panel.debugSetInput(entry)
                panel.setSetupHint(oldHint, actionTitle: oldAction, action: {})
                let model = panel.model
                XCTAssertEqual(model.surface, .conversation, state)
                let window = try XCTUnwrap(NSApp.windows.first { $0.contentView.map { AccessibleTexts.hosts($0, panel: panel) } ?? false },
                                           state)
                /// The element VoiceOver reads as exactly `text`: a control (a button) by its label, a static text
                /// (macOS gives SwiftUI's `Text` its string as the value, often with no label) by its value.
                func readable(_ text: String, in elements: [BarElement]) -> BarElement? {
                    elements.first {
                        $0.label == text
                            || ($0.value == text && ($0.label == nil || $0.role == NSAccessibility.Role.staticText.rawValue))
                    }
                }
                /// Wholly inside the bar's content, so the bar (and its preview) shows it.
                func inFrame(_ element: BarElement?) -> Bool {
                    guard let element, let content = window.contentView else { return false }
                    return element.frame.width > 0 && element.frame.height > 0
                        && content.bounds.insetBy(dx: -1, dy: -1).contains(element.frame)
                }
                func shows(_ text: String, in elements: [BarElement]) -> Bool {
                    elements.contains { ($0.label ?? "").contains(text) || ($0.value ?? "").contains(text) }
                }
                func modelValue(in elements: [BarElement]) -> String? {
                    elements.first { $0.label == modelLabel && $0.value != nil }?.value
                }
                /// One full transition of the bar, the longest of its own: the surface spring (response 0.34 s), the
                /// window's frame (0.28 s), a row fading in or out (0.16 s), Send's colour (0.12 s).
                let transition: Duration = .milliseconds(400)
                /// Polls until `holds` and nothing read (window frame, every element's label, value, state and frame) has
                /// changed for one whole `transition`; any change or a failed `holds` starts the run again. Within
                /// `pollBar`'s limit. Returns the last reading, so a timeout asserts each condition on its own line.
                func pollSettled(_ holds: ([BarElement]) -> Bool) async -> (ok: Bool, elements: [BarElement], stable: Bool) {
                    await self.settledBar(in: window, for: transition, holds)
                }
                /// Labels and values read, for a failure message.
                func summary(_ elements: [BarElement]) -> String {
                    elements.map { "\($0.role ?? "?"):\($0.label ?? "-")=\($0.value ?? "-")" }.joined(separator: " | ")
                }
                func exportBar(_ name: String) throws {
                    guard let previewFolder else { return }
                    let url = previewFolder.appendingPathComponent("bar-\(code)-\(layout)-\(name).png")
                    let report = panel.debugSnapshot(to: url)
                    XCTAssertTrue(report.hasPrefix("window "), "\(state)-\(name): \(report)")
                    let image = try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: url)), "\(state)-\(name)")
                    XCTAssertGreaterThan(image.pixelsWide, 0, "\(state)-\(name)")
                    XCTAssertGreaterThan(image.pixelsHigh, 0, "\(state)-\(name)")
                }

                let sendLabel = L10n.tr("bar.composer.send_a11y", language: language)
                /// The bar's Send button (the real control), and whether the toolbar enables it (`CommandBarSendButton`'s
                /// `enabled`: a draft and no model being checked).
                func send(in elements: [BarElement]) -> BarElement? { elements.first { $0.label == sendLabel } }
                var sendEnabled: Bool { model.canSend && model.checkingModelID == nil }

                // Before the pick the old hint is readable: its absence below means something.
                var before: [BarElement] = []
                let beforeReady = await pollBar {
                    before = self.barElements(in: window)
                    return shows(oldHint, in: before) && modelValue(in: before) == oldName
                        && readable(checking, in: before) == nil && readable(cancel, in: before) == nil
                        && inFrame(send(in: before)) && send(in: before)?.enabled != false
                }
                XCTAssertTrue(sendEnabled, "\(state): Send available before the pick")
                if !beforeReady {
                    XCTAssertTrue(inFrame(send(in: before)), "\(state): Send in the bar before the pick: \(summary(before))")
                    XCTAssertNotEqual(send(in: before)?.enabled, false, "\(state): Send usable before the pick")
                    XCTAssertTrue(shows(oldHint, in: before), "\(state): old hint before the pick: \(summary(before))")
                    XCTAssertEqual(modelValue(in: before), oldName, "\(state): model before the pick: \(summary(before))")
                    XCTAssertNil(readable(checking, in: before), "\(state): Checking… before the pick: \(summary(before))")
                    XCTAssertNil(readable(cancel, in: before), "\(state): Cancel before the pick: \(summary(before))")
                }
                let messages = model.messages

                // The pick, and a Return in the same turn: nothing is sent while the model is checked.
                model.onSelectModel(astra)
                model.onReturn()
                XCTAssertEqual(settings.checkingModelID, astra, state)
                XCTAssertEqual(model.checkingModelID, astra, state)
                XCTAssertTrue(panel.isCheckingModel, state)
                XCTAssertEqual(model.surface, .conversation, state)
                XCTAssertTrue(model.showsComposerToolbar, state)
                XCTAssertEqual(model.modelID, "sonnet", "\(state): no new label before the check confirms it")
                await waitForBar("\(state): the delayed check is asked") { readiness.waiting == 1 }

                // The candidate may be named by Cancel itself ("Cancels checking …"); only the active label must not change.
                func namesCandidateOutsideCancel(_ elements: [BarElement]) -> Bool {
                    elements.contains {
                        $0.label != cancel && (($0.label ?? "").contains(newName) || ($0.value ?? "").contains(newName))
                    }
                }
                let checked = await pollSettled { elements in
                    let row = readable(checking, in: elements)
                    let button = readable(cancel, in: elements)
                    return inFrame(row) && inFrame(button)
                        && (button?.frame.minX ?? 0) >= (row?.frame.maxX ?? .infinity) - 1
                        && modelValue(in: elements) == oldName
                        && !namesCandidateOutsideCancel(elements)
                        && !shows(oldHint, in: elements)
                        && !elements.contains { $0.label == oldAction }
                        && inFrame(send(in: elements)) && send(in: elements)?.enabled != true
                }
                XCTAssertFalse(sendEnabled, "\(state): Send unavailable while the model is checked")
                let checkedReady = checked.ok
                if !checkedReady {
                    let found = checked.elements
                    let row = readable(checking, in: found)
                    let button = readable(cancel, in: found)
                    XCTAssertTrue(inFrame(row), "\(state): Checking… inside the bar: \(String(describing: row)) in \(summary(found))")
                    XCTAssertTrue(inFrame(button), "\(state): Cancel inside the bar: \(String(describing: button)) in \(summary(found))")
                    XCTAssertGreaterThanOrEqual(button?.frame.minX ?? 0, (row?.frame.maxX ?? .infinity) - 1,
                                                "\(state): Cancel after Checking…")
                    XCTAssertEqual(modelValue(in: found), oldName, "\(state): the active model's label: \(summary(found))")
                    XCTAssertFalse(namesCandidateOutsideCancel(found), "\(state): the candidate named early: \(summary(found))")
                    XCTAssertFalse(shows(oldHint, in: found), "\(state): the old hint while checking")
                    XCTAssertFalse(found.contains { $0.label == oldAction }, "\(state): the old repair while checking")
                    XCTAssertTrue(inFrame(send(in: found)), "\(state): Send in the bar while checking: \(summary(found))")
                    XCTAssertNotEqual(send(in: found)?.enabled, true, "\(state): Send usable while checking")
                    XCTAssertTrue(checked.stable, "\(state): the bar not settled for a whole transition while checking")
                }
                XCTAssertTrue(delegate.submitted.isEmpty, "\(state): nothing goes out while the model is checked")
                XCTAssertEqual(model.input, entry, state)
                XCTAssertEqual(model.textField.map(\.stringValue) ?? entry, entry, state)
                XCTAssertEqual(model.messages, messages, state)
                XCTAssertEqual(settings.model, "sonnet", state)
                if checkedReady { try exportBar("checking") }

                // The check refuses: the repair of Codex's own service, the entry and the conversation stay.
                readiness.answer(refusal)
                await waitForBar("\(state): one answer") { delegate.answers.count == 1 }
                XCTAssertEqual(delegate.answers, [refusal], state)
                XCTAssertNil(settings.checkingModelID, state)
                XCTAssertNil(model.checkingModelID, state)
                XCTAssertEqual(model.setupHint, refusal, state)
                XCTAssertEqual(model.setupHintActionTitle, repairTitle, state)
                let repaired = await pollSettled { elements in
                    inFrame(readable(repairTitle, in: elements))
                        && shows(refusal, in: elements)
                        && readable(checking, in: elements) == nil
                        && readable(cancel, in: elements) == nil
                        && !shows(oldHint, in: elements)
                        && modelValue(in: elements) == oldName
                        && !shows(newName, in: elements)
                }
                let repairReady = repaired.ok
                if !repairReady {
                    let found = repaired.elements
                    XCTAssertTrue(inFrame(readable(repairTitle, in: found)), "\(state): the repair inside the bar: \(summary(found))")
                    XCTAssertTrue(shows(refusal, in: found), "\(state): the refusal shown: \(summary(found))")
                    XCTAssertNil(readable(checking, in: found), "\(state): Checking… after the answer")
                    XCTAssertNil(readable(cancel, in: found), "\(state): Cancel after the answer")
                    XCTAssertFalse(shows(oldHint, in: found), "\(state): the old hint after the refusal")
                    XCTAssertEqual(modelValue(in: found), oldName, "\(state): the active model's label after the refusal")
                    XCTAssertFalse(shows(newName, in: found), "\(state): the candidate named after the refusal")
                    XCTAssertTrue(repaired.stable, "\(state): the bar not settled for a whole transition after the refusal")
                }
                XCTAssertEqual(model.surface, .conversation, state)
                XCTAssertEqual(model.messages, messages, state)
                XCTAssertEqual(model.input, entry, "\(state): the refusal loses no text")
                XCTAssertEqual(model.textField.map(\.stringValue) ?? entry, entry, state)
                XCTAssertTrue(delegate.submitted.isEmpty, state)
                XCTAssertEqual(settings.model, "sonnet", state)
                XCTAssertEqual(model.modelID, "sonnet", state)
                if repairReady { try exportBar("repair") }

                // The repair opens the refused model's service, never the active one's.
                let repair = try XCTUnwrap(model.onSetupHintAction, state)
                repair()
                XCTAssertEqual(delegate.setupTargets, [.provider(codexID)], state)
                XCTAssertEqual(model.input, entry, state)
                XCTAssertTrue(delegate.submitted.isEmpty, state)
            }
        }
    }

    /// The error card's second button: Codex's repair ("Check account") when the error is the repair hint itself or
    /// Astra's prefix of it (`AstraClipPolicy.errorText`), the general Settings for an unrelated error. Read from the
    /// accessibility tree of the offscreen bar (no menu opened, no keyboard); no PNG.
    func testErrorCardOffersTheServiceRepairOnlyForItsOwnError() async throws {
        let suiteName = "app.glide.tests.bar-error-repair-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        let settings = AppSettings(defaults: defaults, preferredLanguages: ["en-US"])
        settings.interfaceLanguage = .english
        settings.cliInstallCheck = { _ in false }
        settings.hybridBar = false
        XCTAssertTrue(settings.activateAI(model: "sonnet"))
        let keys = APIKeyStore(allowsEnvironment: false, environment: { [:] },
                               address: { [weak settings] in settings?.keyAddress(for: $0) })
        keys.usesKeychain = false
        let panel = CommandPanelController(settings: settings, offscreen: true, keys: keys, codexAccounts: CodexAccountTracker())
        AccessibleTexts.enable(true)
        defer {
            panel.hide()
            AccessibleTexts.enable(false)
            AppLocalization.shared.resetToSystem()
            UserDefaults().removePersistentDomain(forName: suiteName)
        }
        let language = settings.resolvedInterfaceLanguage
        let problem = CodexAccountDisplay.status(.signedOut).title
        let repairTitle = L10n.tr("codex.status.check", language: language)
        let general = L10n.tr("bar.error.settings", language: language)
        let tryAgain = L10n.tr("bar.error.try_again", language: language)
        var repairs = 0
        panel.show()
        let window = try XCTUnwrap(NSApp.windows.first { $0.contentView.map { AccessibleTexts.hosts($0, panel: panel) } ?? false })

        for (error, expected, other) in [
            (problem, repairTitle, general),
            (AstraClipPolicy.errorText(AstraClipPolicy.Blocked(message: problem)), repairTitle, general),
            ("The server didn't answer.", general, repairTitle),
        ] {
            panel.debugReset()
            panel.agentTaskStarted("open Safari")
            panel.agentPhaseChanged(.thinking)
            panel.agentError(error)
            panel.agentPhaseChanged(.error(error))
            panel.setSetupHint(problem, actionTitle: repairTitle,
                               actionHintKey: CommandPanelController.opensAISettingsHintKey, action: { repairs += 1 })
            XCTAssertEqual(panel.model.surface, .error, error)
            XCTAssertEqual(panel.model.newestError?.text, error)
            await waitForBar("\(error): '\(expected)' and Try Again, without '\(other)'") {
                let labels = self.barElements(in: window).compactMap(\.label)
                return labels.contains(expected) && labels.contains(tryAgain) && !labels.contains(other)
            }
        }
        XCTAssertEqual(repairs, 0, "reading the card presses nothing")
    }
}
