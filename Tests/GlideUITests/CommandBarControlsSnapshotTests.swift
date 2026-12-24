import AppKit
import GlideTestSupport
import XCTest
@testable import GlideCore
@testable import Glide

/// Shared offscreen snapshot helpers for bar, Settings, onboarding, and Shelf tests, plus PL/EN regressions verifying
/// that the retired two-mode switches ("Pokaż mi" / "Zrób za mnie") are absent while Stop, composer controls,
/// onboarding, and Behavior settings stay intact across Classic and Hybrid bars.
/// Synthetic PNGs are exported only when `GLIDE_AI_CENTER_PREVIEWS` names a folder.
extension CommandBarComposerSnapshotTests {

    // MARK: Shared helpers

    /// Polls (within `pollBar`'s limit) until `holds` and nothing that `watch` picks (every element, by default) nor the
    /// window's frame has changed for one whole `transition`; any change or a failed `holds` starts the run again.
    /// `watch` leaves out what moves by design (a running clock, progress). Returns the last reading, so a timeout can
    /// assert each condition on its own.
    func settledBar(in window: NSWindow, for transition: Duration = .milliseconds(400),
                    watch: @MainActor ([BarElement]) -> [BarElement] = { $0 },
                    _ holds: @MainActor ([BarElement]) -> Bool) async -> (ok: Bool, elements: [BarElement], stable: Bool) {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(10))
        var last: (frame: NSRect, elements: [BarElement])?
        var since: ContinuousClock.Instant?
        while true {
            let frame = window.frame
            let elements = barElements(in: window)
            let watched = watch(elements)
            let unchanged = last.map { $0.frame == frame && $0.elements == watched } ?? false
            last = (frame, watched)
            var stable = false
            if holds(elements) {
                if !unchanged || since == nil { since = clock.now }
                stable = unchanged && since.map { clock.now - $0 >= transition } == true
            } else {
                since = nil
            }
            if stable { return (true, elements, true) }
            if clock.now >= deadline { return (false, elements, stable) }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    /// One condition of an accessibility snapshot check, named for its failure message.
    struct BarSnapshotCheck {
        let what: String
        let holds: @MainActor ([BarElement]) -> Bool
    }

    /// Waits for every check on a settled window. On a timeout, fails once per check that does not hold (or once for a
    /// window that kept moving), with what was read. True when the reading may be exported.
    @discardableResult
    func assertBarSettled(_ state: String, in window: NSWindow, watch: @MainActor ([BarElement]) -> [BarElement] = { $0 },
                          _ checks: [BarSnapshotCheck],
                          file: StaticString = #filePath, line: UInt = #line) async -> Bool {
        let result = await settledBar(in: window, watch: watch) { elements in checks.allSatisfy { $0.holds(elements) } }
        guard !result.ok else { return true }
        let read = result.elements.map {
            "\($0.role ?? "?"):\($0.label ?? "-")=\($0.value ?? "-")\(isInsideWindow($0, window) ? "" : " (outside)")\($0.enabled == false ? " (disabled)" : "")"
        }.joined(separator: " | ")
        let failed = checks.filter { !$0.holds(result.elements) }
        if let folder = try? barPreviewFolder() {
            let failedIDs = checks.indices.filter { !checks[$0].holds(result.elements) }.map { String($0 + 1) }
            let suffix = failedIDs.isEmpty ? "unstable" : failedIDs.joined(separator: "-")
            let url = folder.appendingPathComponent("ui-\(state)-failed-\(suffix).png")
            _ = window.uiDebugSnapshot(to: url)
        }
        for check in failed { XCTFail("\(state): \(check.what): \(read)", file: file, line: line) }
        if failed.isEmpty { XCTFail("\(state): not settled for a whole transition: \(read)", file: file, line: line) }
        return false
    }

    /// The element VoiceOver reads as exactly `text`: a control by its label, a static text by its value. Exact, so the
    /// same words quoted inside a longer label or a body never count.
    func readableElement(_ text: String, in elements: [BarElement]) -> BarElement? {
        elements.first {
            $0.label == text || ($0.value == text && ($0.label == nil || $0.role == NSAccessibility.Role.staticText.rawValue))
        }
    }

    /// Wholly inside the window's content, so the window (and its preview) shows it.
    func isInsideWindow(_ element: BarElement?, _ window: NSWindow) -> Bool {
        guard let element, let content = window.contentView else { return false }
        return element.frame.width > 0 && element.frame.height > 0
            && content.bounds.insetBy(dx: -1, dy: -1).contains(element.frame)
    }

    /// `text` is readable inside the window and, when it says so, usable.
    func inside(_ what: String, _ text: String, _ window: NSWindow) -> BarSnapshotCheck {
        BarSnapshotCheck(what: "\(what) '\(text)' inside the window and usable") { elements in
            let element = self.readableElement(text, in: elements)
            return self.isInsideWindow(element, window) && element?.enabled != false
        }
    }

    /// `first` ends before `second` starts (same row, no overlap).
    func before(_ first: String, _ second: String) -> BarSnapshotCheck {
        BarSnapshotCheck(what: "'\(first)' before '\(second)'") { elements in
            guard let a = self.readableElement(first, in: elements), let b = self.readableElement(second, in: elements)
            else { return false }
            return a.frame.maxX <= b.frame.minX + 1
        }
    }

    /// Neither label nor value of any accessible element contains `text`.
    func absentText(_ text: String) -> BarSnapshotCheck {
        BarSnapshotCheck(what: "no element mentioning '\(text)'") { elements in
            !elements.contains { ($0.label ?? "").contains(text) || ($0.value ?? "").contains(text) }
        }
    }

    func barPreviewFolder() throws -> URL? {
        guard let path = ProcessInfo.processInfo.environment["GLIDE_AI_CENTER_PREVIEWS"], !path.isEmpty else { return nil }
        let folder = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    /// Writes `<name>.png` with the app's own snapshot code (`render`) and checks the file.
    func exportSnapshotPreview(_ name: String, to folder: URL?, _ render: (URL) -> String) throws {
        guard let folder else { return }
        let url = folder.appendingPathComponent("\(name).png")
        let report = render(url)
        XCTAssertTrue(report.hasPrefix("window "), "\(name): \(report)")
        let image = try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: url)), name)
        XCTAssertGreaterThan(image.pixelsWide, 0, name)
        XCTAssertGreaterThan(image.pixelsHigh, 0, name)
    }

    @MainActor
    final class SnapshotBarDelegate: PanelDelegate {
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
    final class SnapshotTestPermissions: PermissionsProviding {
        func state(_ kind: PermissionKind) -> PermissionState { .granted }
        func request(_ kind: PermissionKind) async -> PermissionState { .granted }
        func openSystemSettings(_ kind: PermissionKind) {}
    }

    struct SnapshotBar {
        let settings: AppSettings
        let panel: CommandPanelController
        let delegate: SnapshotBarDelegate
        let window: NSWindow
        let language: ResolvedInterfaceLanguage
        let polish: Bool
        /// "pl-classic", "en-hybrid"…
        let state: String

        func tr(_ key: String) -> String { L10n.tr(key, language: language) }
    }

    /// Runs `body` on the real bar, offscreen and shown, in Polish and English and in each layout, each time on a fresh
    /// suite (`prepare` fills it first, as an older version left it), with isolated keys and Codex accounts.
    func eachSnapshotBar(_ label: String, layouts: [Bool] = [false, true],
                         prepare: (UserDefaults) -> Void = { _ in },
                         _ body: (SnapshotBar) async throws -> Void) async throws {
        NSApplication.shared.appearance = NSAppearance(named: .darkAqua)
        AccessibleTexts.enable(true)
        defer {
            AccessibleTexts.enable(false)
            AppLocalization.shared.resetToSystem()
        }
        for (lang, code) in [(InterfaceLanguage.polish, "pl"), (InterfaceLanguage.english, "en")] {
            for hybrid in layouts {
                let state = "\(code)-\(hybrid ? "hybrid" : "classic")"
                let suiteName = "app.glide.tests.bar-snapshot-\(label)-\(UUID().uuidString)"
                let defaults = try XCTUnwrap(InMemoryDefaults(suiteName: suiteName), state)
                defaults.removePersistentDomain(forName: suiteName)
                prepare(defaults)
                let settings = AppSettings(defaults: defaults, preferredLanguages: ["en-US"])
                settings.interfaceLanguage = lang
                settings.cliInstallCheck = { _ in false }
                settings.hybridBar = hybrid
                let keys = APIKeyStore(allowsEnvironment: false, environment: { [:] },
                                       address: { [weak settings] in settings?.keyAddress(for: $0) })
                keys.usesKeychain = false
                let panel = CommandPanelController(settings: settings, offscreen: true, keys: keys,
                                                   codexAccounts: CodexAccountTracker())
                let delegate = SnapshotBarDelegate()
                panel.delegate = delegate
                defer {
                    panel.hide()
                    withExtendedLifetime(delegate) {}
                    InMemoryDefaults().removePersistentDomain(forName: suiteName)
                }
                panel.show()
                let window = try XCTUnwrap(NSApp.windows.first {
                    $0.contentView.map { AccessibleTexts.hosts($0, panel: panel) } ?? false
                }, state)
                try await body(SnapshotBar(settings: settings, panel: panel, delegate: delegate, window: window,
                                           language: settings.resolvedInterfaceLanguage, polish: lang == .polish,
                                           state: state))
            }
        }
    }

    private static let retiredModeCopy = [
        "Pokaż mi", "Zrób za mnie", "Show Me", "Do It For Me",
        "Tryb pracy", "Work mode", "Tryb na start",
    ]

    // MARK: 1. Both bars: typing, Stop while working, and Hybrid finished row without mode switches

    /// Both bars (Classic and Hybrid) in Polish and English keep their composer controls, Stop during a running task,
    /// and the Hybrid finished row (model, level, Settings, voice) without any retired mode switches or banners.
    func testBothBarsKeepStopAndCoreControlsWithoutModeSwitchesInPolishAndEnglish() async throws {
        let previews = try barPreviewFolder()
        let astra = "codex/gpt-6.3-astra"
        let noRetiredMode = Self.retiredModeCopy.map { absentText($0) }

        try await eachSnapshotBar("core-controls", prepare: { defaults in
            // Even an upgraded profile with leftover keys shows no mode banner or switcher.
            defaults.set(true, forKey: "hasCompletedOnboarding")
            defaults.set("showMe", forKey: "workMode")
        }) { bar in
            let settings = bar.settings
            let panel = bar.panel
            let model = panel.model
            XCTAssertTrue(settings.activateAI(model: astra), bar.state)
            settings.setReasoningEffort("xhigh", for: astra)
            panel.setModel(astra)

            // Typing surface: model pill, Settings, and voice control present; no mode switch or notice.
            panel.focusInput()
            XCTAssertEqual(model.surface, .typing, bar.state)
            let modelLabel = bar.tr("voice.model.a11y")
            let levelLabel = bar.tr("effort.dial.a11y_label")
            let settingsButton = bar.tr("menu.settings")
            let voiceButton = bar.tr("bar.hybrid.disc.start_a11y")
            let typingReady = await assertBarSettled("\(bar.state)-typing", in: bar.window, [
                inside("model pill", modelLabel, bar.window),
                inside("level pill", levelLabel, bar.window),
                inside("settings", settingsButton, bar.window),
                inside("voice", voiceButton, bar.window),
            ] + noRetiredMode)
            XCTAssertTrue(typingReady, bar.state)

            // Working surface: Stop stays inside the bar and usable; no quick mode button.
            panel.agentTaskStarted(bar.polish ? "Otwórz Safari i nową kartę" : "Open Safari and a new tab")
            panel.agentPhaseChanged(.acting)
            panel.agentActivity(bar.polish ? "Otwieram Safari" : "Opening Safari")
            XCTAssertEqual(model.surface, .working, bar.state)
            XCTAssertEqual(model.compactTask, settings.hybridBar, bar.state)

            let stop = bar.tr(model.compactTask ? "bar.status.stop_task" : "bar.stop.a11y")
            let workingReady = await assertBarSettled("\(bar.state)-working", in: bar.window, watch: { elements in
                elements.filter { $0.label == stop }
            }, [
                inside("stop", stop, bar.window),
            ] + noRetiredMode)
            if workingReady {
                try exportSnapshotPreview("bar-controls-\(bar.state)-working", to: previews) { panel.debugSnapshot(to: $0) }
            }
            XCTAssertEqual(bar.delegate.stops, 0, "\(bar.state): reading stops nothing")

            // Finished answer: Classic keeps copy/settings/mic; Hybrid fits model, level, settings, voice cleanly.
            panel.agentSaid(bar.polish ? "1. Otwórz Głos w ustawieniach Hyperglide.\n2. Wybierz mikrofon z listy."
                                       : "1. Open Voice in Hyperglide's settings.\n2. Pick the microphone from the list.")
            panel.agentPhaseChanged(.idle)
            XCTAssertEqual(model.surface, .finished, bar.state)
            XCTAssertEqual(model.usesHybridCard, settings.hybridBar, bar.state)

            if settings.hybridBar {
                let modelName = ModelChoice.displayName(for: astra)
                let levelName = ReasoningEffortLevel.label("xhigh")
                @MainActor func pill(_ label: String, showing value: String) -> BarSnapshotCheck {
                    BarSnapshotCheck(what: "'\(label)' showing '\(value)' inside the window") { elements in
                        self.isInsideWindow(elements.first { $0.label == label && $0.value == value }, bar.window)
                    }
                }
                let finishedReady = await assertBarSettled("\(bar.state)-finished", in: bar.window, [
                    pill(modelLabel, showing: modelName),
                    pill(levelLabel, showing: levelName),
                    inside("settings", settingsButton, bar.window),
                    inside("voice", voiceButton, bar.window),
                    before(modelLabel, levelLabel),
                    before(levelLabel, settingsButton),
                    before(settingsButton, voiceButton),
                ] + noRetiredMode)
                if finishedReady {
                    try exportSnapshotPreview("bar-controls-\(bar.state)-finished", to: previews) { panel.debugSnapshot(to: $0) }
                }
            } else {
                let finishedReady = await assertBarSettled("\(bar.state)-finished", in: bar.window, [
                    inside("settings", settingsButton, bar.window),
                    inside("mic", bar.tr("bar.mic.a11y"), bar.window),
                ] + noRetiredMode)
                XCTAssertTrue(finishedReady, bar.state)
            }
            XCTAssertTrue(bar.delegate.submitted.isEmpty, bar.state)
        }
    }

    // MARK: 2. Onboarding and Settings › Behavior without mode switch

    /// Onboarding (560 pt) and Settings › Behavior (minimum 640×500) omit all retired mode controls while keeping
    /// onboarding steps, action confirmation (`confirmEveryChange`), Classic/Hybrid bar picker, recording privacy,
    /// and presentation mode controls in Polish and English without mutating preferences.
    func testOnboardingAndBehaviorSettingsOmitModeSwitchAndKeepCoreControlsInPolishAndEnglish() async throws {
        let previews = try barPreviewFolder()
        let noRetiredMode = Self.retiredModeCopy.map { absentText($0) }
        NSApplication.shared.appearance = NSAppearance(named: .darkAqua)
        AccessibleTexts.enable(true)
        defer {
            AccessibleTexts.enable(false)
            AppLocalization.shared.resetToSystem()
        }
        for (lang, code) in [(InterfaceLanguage.polish, "pl"), (InterfaceLanguage.english, "en")] {
            let suiteName = "app.glide.tests.bar-controls-windows-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(InMemoryDefaults(suiteName: suiteName), code)
            defaults.removePersistentDomain(forName: suiteName)
            defer { InMemoryDefaults().removePersistentDomain(forName: suiteName) }
            let settings = AppSettings(defaults: defaults, preferredLanguages: ["en-US"])
            settings.interfaceLanguage = lang
            settings.cliInstallCheck = { _ in false }
            let language = settings.resolvedInterfaceLanguage
            func tr(_ key: String) -> String { L10n.tr(key, language: language) }
            let keys = APIKeyStore(allowsEnvironment: false, environment: { [:] },
                                   address: { [weak settings] in settings?.keyAddress(for: $0) })
            keys.usesKeychain = false
            let providerState: @MainActor () -> UIProviderSetupState = {
                UIProviderSetupState(
                    testConnection: { _ in ModelConnectionTest(ok: false, firstTokenMs: 0, totalMs: 0, message: "stub") },
                    listProviderModels: { _, _ in [] },
                    openCodeSignIn: { .absent })
            }

            do {
                let onboarding = OnboardingWindowController(
                    settings: settings, claudeStatus: { ClaudeStatus() }, permissions: SnapshotTestPermissions(),
                    hotKeyName: "⌥Space", keys: keys, codexStatusProvider: { nil },
                    codexAccount: { CodexAccountMark(revision: 0, signedIn: false) },
                    makeProviderState: providerState)
                let window = onboarding.windowForTesting
                window.alphaValue = 0
                window.ignoresMouseEvents = true
                defer {
                    window.close()
                    withExtendedLifetime(onboarding) {}
                }
                let stepExpectations: [(OnboardingPage, String, String)] = [
                    (.climate, tr("onboarding.look.climate.title"), tr("onboarding.skip_setup")),
                    (.presence, tr("onboarding.look.presence.title"), tr("onboarding.presence.orb.detail")),
                    (.ai, tr("onboarding.ai.step.title"), tr("onboarding.ai.skip")),
                    (.screen, tr("onboarding.screen.title"), tr("onboarding.permission.with")),
                    (.clicking, tr("onboarding.clicking.title"), tr("onboarding.permission.with")),
                    (.microphone, tr("onboarding.microphone.title"), tr("onboarding.voice.choice.local.title")),
                    (.trial, tr("onboarding.trial.title.type"), tr("onboarding.trial.send")),
                ]
                XCTAssertEqual(stepExpectations.count, OnboardingPage.allCases.count, code)
                for (step, heading, marker) in stepExpectations {
                    onboarding.pagerForTesting.go(to: step)
                    XCTAssertEqual(window.frame.width, 560, accuracy: 1, "\(code)-\(step)")
                    window.contentView?.layoutSubtreeIfNeeded()
                    let counter = L10n.format("onboarding.look.step", language: language, String(step.stepNumber), String(OnboardingPage.allCases.count))
                    await waitForBar("\(code)-\(step): onboarding renders heading and core control") {
                        let texts = AccessibleTexts.all(in: window)
                        return texts.contains(counter)
                            && texts.contains(heading)
                            && texts.contains { $0.contains(marker) }
                    }
                    let onboardingTexts = AccessibleTexts.all(in: window)
                    for retired in Self.retiredModeCopy {
                        XCTAssertFalse(onboardingTexts.contains { $0.contains(retired) },
                                       "\(code)-\(step)-onboarding: unexpected retired mode text '\(retired)'")
                    }
                    let ready = await assertBarSettled("\(code)-\(step)-onboarding", in: window, [
                        inside("counter", counter, window),
                        inside("heading", heading, window),
                    ] + noRetiredMode)
                    XCTAssertTrue(ready, "\(code)-\(step)-onboarding")
                    if step == .trial && ready {
                        try exportSnapshotPreview("bar-controls-\(code)-onboarding", to: previews) { window.uiDebugSnapshot(to: $0) }
                    }
                }
                XCTAssertFalse(settings.hasCompletedOnboarding, "\(code): reading onboarding changes nothing")
            }

            let controller = SettingsWindowController(
                settings: settings, permissions: SnapshotTestPermissions(), keys: keys, codexStatusProvider: { nil },
                makeProviderState: providerState, autosavesFrame: false)
            defer { controller.forceCloseForTesting() }
            let window = controller.windowForTesting
            window.alphaValue = 0
            window.ignoresMouseEvents = true
            // Tall enough for the whole section with its preview, down to the footer.
            window.setContentSize(NSSize(width: SettingsWindowController.minimumContentSize.width, height: 960))
            controller.selectSection(.behavior)
            XCTAssertEqual(controller.selectedSection, .behavior, code)
            window.contentView?.layoutSubtreeIfNeeded()
            let confirmHeader = tr("settings.behavior.confirm_every_change.header")
            await waitForBar("\(code): Behavior renders language, confirmation, and bar appearance") {
                let texts = AccessibleTexts.all(in: window)
                return texts.contains(confirmHeader)
                    && texts.contains(tr("settings.behavior.bar.classic"))
                    && texts.contains(tr("settings.behavior.bar.hybrid"))
            }
            let behaviorTexts = AccessibleTexts.all(in: window)
            for retired in Self.retiredModeCopy {
                XCTAssertFalse(behaviorTexts.contains { $0.contains(retired) },
                               "\(code)-behavior: unexpected retired mode text '\(retired)'")
            }
            let ready = await assertBarSettled("\(code)-behavior-settings", in: window, [
                inside("language header", tr("settings.language.section_title"), window),
                inside("confirm header", confirmHeader, window),
                inside("confirm toggle", tr("settings.behavior.confirm_every_change.toggle"), window),
                inside("bar and orb", tr("presence.title"), window),
                inside("bar footer", tr("settings.behavior.bar_footer"), window),
            ] + noRetiredMode)
            if ready {
                try exportSnapshotPreview("bar-controls-\(code)-behavior-settings", to: previews) { window.uiDebugSnapshot(to: $0) }
            }
            XCTAssertFalse(settings.confirmEveryChange, "\(code): reading Behavior settings toggles nothing")
        }
    }
}
