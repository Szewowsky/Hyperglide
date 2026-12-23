import AppKit
import GlideTestSupport
import XCTest
@testable import GlideCore
@testable import Glide

/// Action confirmation card and Settings › Behavior `confirmEveryChange` toggle (issue 11, stories 16–17) on screen
/// offscreen, in Polish and English, across classic and hybrid bars and Settings at its minimum size, on isolated
/// settings, keys, and studio mode. Read from the accessibility tree; texts by key. PNGs (synthetic) only when
/// `GLIDE_AI_CENTER_PREVIEWS` names a folder: `confirm-card-(pl|en)-(classic|hybrid)`, `confirm-private-(pl|en)`,
/// `confirm-settings-(pl|en)-(off|on)`.
extension CommandBarComposerSnapshotTests {

    private func exportBarPreview(_ name: String, to folder: URL?, _ render: (URL) -> String) throws {
        guard let folder else { return }
        let url = folder.appendingPathComponent("\(name).png")
        let report = render(url)
        XCTAssertTrue(report.hasPrefix("window "), "\(name): \(report)")
        let image = try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: url)), name)
        XCTAssertGreaterThan(image.pixelsWide, 0, name)
        XCTAssertGreaterThan(image.pixelsHigh, 0, name)
    }

    /// Waits until SwiftUI and the panel frame finish laying out the confirmation card without touching AX.
    private func waitForConfirmationLayout(_ label: String, panel: CommandPanelController, window: NSWindow,
                                           question: String, file: StaticString = #filePath, line: UInt = #line) async {
        await waitForBar("\(label): confirmation card laid out", file: file, line: line) {
            panel.model.confirmationID != nil
                && panel.model.confirmation == question
                && panel.model.surface == .confirming
                && window.frame.height > CommandPanelView.rowHeight
                && panel.debugLayoutSettled
        }
        window.contentView?.layoutSubtreeIfNeeded()
    }

    /// Exports an early synthetic PNG right after layout (before the first AX read), then verifies all AX checks
    /// and keeps a failure-tagged PNG listing unmet check numbers even when ci_test redacts the assertion.
    func checkBarPreview(_ name: String, in window: NSWindow, to folder: URL?,
                                   _ checks: [BarSnapshotCheck],
                                   file: StaticString = #filePath, line: UInt = #line,
                                   render: (URL) -> String) async throws {
        try exportBarPreview(name, to: folder, render)
        let settled = await assertBarSettled(name, in: window, checks, file: file, line: line)
        if settled {
            try exportBarPreview(name, to: folder, render)
            return
        }
        let elements = barElements(in: window)
        let failed = checks.indices.filter { !checks[$0].holds(elements) }.map { String($0 + 1) }
        let suffix = "-failed-" + (failed.isEmpty ? "unstable" : failed.joined(separator: "-"))
        try exportBarPreview(name + suffix, to: folder, render)
        if let folder {
            // Keep geometry and counts only. Never copy a confirmation's text into diagnostics.
            let rows = elements.map {
                "\($0.role ?? "-") label=\($0.label?.count ?? 0) value=\($0.value?.count ?? 0) enabled=\(String(describing: $0.enabled)) frame=\($0.frame)"
            }
            let report = (["bounds=\(String(describing: window.contentView?.bounds))"] + rows).joined(separator: "\n")
            try report.write(to: folder.appendingPathComponent("\(name)-ax.txt"), atomically: true, encoding: .utf8)
            try? FileManager.default.removeItem(at: folder.appendingPathComponent("\(name).png"))
        }
    }

    private func absentConfirmElement(_ text: String) -> BarSnapshotCheck {
        BarSnapshotCheck(what: "no '\(text)'") { self.readableElement(text, in: $0) == nil }
    }

    // Selectable text can expose a disabled AX twin before the enabled text at the same position.
    private func visibleQuestion(_ text: String, in window: NSWindow, scrollable: Bool = false) -> BarSnapshotCheck {
        BarSnapshotCheck(what: "full question on one enabled, visible text element") { elements in
            elements.contains { element in
                guard element.role == NSAccessibility.Role.staticText.rawValue, element.enabled == true,
                      element.value == text || element.label == text else { return false }
                if scrollable { return window.contentView?.bounds.intersects(element.frame) == true }
                return self.isInsideWindow(element, window)
            }
        }
    }

    func testConfirmationRequiresOneEnabledVisibleMatchRegardlessOfAXOrder() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100),
                              styleMask: .borderless, backing: .buffered, defer: true)
        let check = visibleQuestion("Send 100 PLN?", in: window)
        func node(_ enabled: Bool, text: String = "Send 100 PLN?", x: CGFloat = 10) -> BarElement {
            BarElement(role: NSAccessibility.Role.staticText.rawValue, label: nil, value: text, enabled: enabled,
                       frame: NSRect(x: x, y: 10, width: 140, height: 20))
        }
        XCTAssertTrue(check.holds([node(false), node(true)]))
        XCTAssertTrue(check.holds([node(true), node(false)]))
        XCTAssertFalse(check.holds([node(false), node(true, text: "Send"), node(true, x: 90)]))
    }

    // MARK: 1. Long multi-line confirmation card in both bars (PL/EN)

    /// Detailed question naming target, recipient, amount, and message body stays completely legible without 6-line
    /// truncation in both classic and hybrid bars (PL/EN), with one-time scope note and Cancel before Continue inside
    /// the bar. An even longer overflowing question stays readable in full without clipping the action buttons.
    func testLongConfirmationCardIsLegibleWithoutTruncationInBothBarsInPolishAndEnglish() async throws {
        let previews = try barPreviewFolder()
        try await eachSnapshotBar("confirm-long") { bar in
            let panel = bar.panel
            let model = panel.model

            let detailedQuestion = bar.polish
                ? "Wysłać przelew i potwierdzenie w Mail?\nCel: przycisk „Wyślij” (Mail)\nOdbiorca: anna.nowak@example.test\nKwota: 1 480,00 PLN\nTreść: Potwierdzam opłacenie faktury FV/2026/12/084 za projekt strony oraz załączam harmonogram wdrożenia."
                : "Send payment confirmation in Mail?\nTarget: “Send” button (Mail)\nRecipient: anna.nowak@example.test\nAmount: 1,480.00 PLN\nContent: Confirming payment of invoice FV/2026/12/084 for the website design and attaching the rollout schedule."

            let answer = Task { @MainActor in await panel.agentConfirm(detailedQuestion) }
            defer {
                panel.debugDeclineConfirmation()
                answer.cancel()
            }
            await waitForConfirmationLayout(bar.state, panel: panel, window: bar.window, question: detailedQuestion)
            XCTAssertEqual(panel.panelSharingTypeForTesting, .none, "\(bar.state): never exposed in capture")
            XCTAssertFalse(model.usesHybridCard, bar.state)

            let cancel = bar.tr("bar.confirm.cancel")
            let confirm = bar.tr("bar.confirm.continue")
            let scope = L10n.format("bar.confirm.scope_note", language: bar.language,
                                    String(Int(CommandPanelController.confirmTimeout)))

            try await checkBarPreview("confirm-card-\(bar.state)", in: bar.window, to: previews, [
                inside("headline", bar.tr("bar.headline.confirm"), bar.window),
                inside("one-time badge", bar.tr("bar.confirm.one_time_badge"), bar.window),
                visibleQuestion(detailedQuestion, in: bar.window),
                inside("scope note", scope, bar.window),
                inside("cancel", cancel, bar.window),
                inside("continue", confirm, bar.window),
                before(cancel, confirm),
            ]) { panel.debugSnapshot(to: $0) }

            XCTAssertTrue(panel.hasPendingConfirmation, "\(bar.state): reading never answers the card")
            panel.debugDeclineConfirmation()
            let firstApproved = await answer.value
            XCTAssertFalse(firstApproved, bar.state)

            // Extra-long question (> scroll viewport): full text stays accessible (no lineLimit truncation)
            // and both buttons stay completely inside the bounded bar window.
            let extraLines = (1...14).map { idx in
                bar.polish
                    ? "Pozycja \(idx): faktura FV/2026/12/0\(idx) — odbiorca anna.nowak@example.test, kwota \(idx * 100) PLN."
                    : "Line \(idx): invoice FV/2026/12/0\(idx) — recipient anna.nowak@example.test, amount \(idx * 100) PLN."
            }.joined(separator: "\n")
            let overflowTask = Task { @MainActor in await panel.agentConfirm(extraLines) }
            defer {
                panel.debugDeclineConfirmation()
                overflowTask.cancel()
            }
            await waitForConfirmationLayout("\(bar.state)-overflow", panel: panel, window: bar.window, question: extraLines)
            try await checkBarPreview("confirm-overflow-\(bar.state)", in: bar.window, to: previews, [
                visibleQuestion(extraLines, in: bar.window, scrollable: true),
                inside("cancel", cancel, bar.window),
                inside("continue", confirm, bar.window),
                before(cancel, confirm),
            ]) { panel.debugSnapshot(to: $0) }
            XCTAssertLessThanOrEqual(bar.window.frame.height, model.maxCardHeight + 1, bar.state)
            panel.debugDeclineConfirmation()
            let secondApproved = await overflowTask.value
            XCTAssertFalse(secondApproved, bar.state)
        }
    }

    // MARK: 2. Capture-hidden indicator when bar sharing is active (PL/EN)

    /// When the presenter allowed capturing the command bar, opening a confirmation card immediately switches
    /// `sharingType` to `.none`, displays the private-in-capture badge inside the card, and restores `.readOnly`
    /// once declined.
    func testConfirmationCardShowsPrivateBadgeAndHidesFromCaptureInPolishAndEnglish() async throws {
        let previews = try barPreviewFolder()
        NSApplication.shared.appearance = NSAppearance(named: .darkAqua)
        AccessibleTexts.enable(true)
        defer {
            AccessibleTexts.enable(false)
            AppLocalization.shared.resetToSystem()
        }
        for (lang, code) in [(InterfaceLanguage.polish, "pl"), (InterfaceLanguage.english, "en")] {
            let suiteName = "app.glide.tests.confirm-private-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(InMemoryDefaults(suiteName: suiteName), code)
            defaults.removePersistentDomain(forName: suiteName)
            defer { InMemoryDefaults().removePersistentDomain(forName: suiteName) }

            let settings = AppSettings(defaults: defaults, preferredLanguages: ["en-US"])
            settings.interfaceLanguage = lang
            settings.cliInstallCheck = { _ in false }
            let studio = GlideStudioMode(defaults: defaults)
            studio.showCommandBarInCapture = true
            let keys = APIKeyStore(allowsEnvironment: false, environment: { [:] },
                                   address: { [weak settings] in settings?.keyAddress(for: $0) })
            keys.usesKeychain = false
            let panel = CommandPanelController(settings: settings, offscreen: true, keys: keys,
                                               studioMode: studio, codexAccounts: CodexAccountTracker())
            defer { panel.hide() }

            XCTAssertEqual(panel.panelSharingTypeForTesting, .readOnly, code)
            let language = settings.resolvedInterfaceLanguage
            func tr(_ key: String) -> String { L10n.tr(key, language: language) }
            let question = lang == .polish
                ? "Wysłać wiadomość do anna.nowak@example.test? Kwota: 420 PLN."
                : "Send message to anna.nowak@example.test? Amount: 420 PLN."

            let answer = Task { @MainActor in await panel.agentConfirm(question) }
            defer {
                panel.debugDeclineConfirmation()
                answer.cancel()
            }
            await waitForBar("\(code): private confirmation appeared") {
                panel.model.confirmationID != nil && panel.model.surface == .confirming
            }
            XCTAssertEqual(panel.panelSharingTypeForTesting, .none, "\(code): confirmation hidden from capture")
            let window = try XCTUnwrap(NSApp.windows.first {
                $0.contentView.map { AccessibleTexts.hosts($0, panel: panel) } ?? false
            }, code)
            await waitForConfirmationLayout("\(code)-private", panel: panel, window: window, question: question)

            let cancel = tr("bar.confirm.cancel")
            let confirm = tr("bar.confirm.continue")
            try await checkBarPreview("confirm-private-\(code)", in: window, to: previews, [
                inside("one-time badge", tr("bar.confirm.one_time_badge"), window),
                inside("private badge", tr("bar.confirm.private_badge"), window),
                visibleQuestion(question, in: window),
                inside("cancel", cancel, window),
                inside("continue", confirm, window),
                before(cancel, confirm),
            ]) { panel.debugSnapshot(to: $0) }

            panel.debugDeclineConfirmation()
            let approved = await answer.value
            XCTAssertFalse(approved, code)
            XCTAssertEqual(panel.panelSharingTypeForTesting, .readOnly, "\(code): sharing restored after decline")
        }
    }

    // MARK: 3. Settings › Behavior toggle for confirmEveryChange (PL/EN)

    /// Settings › Behavior at its minimum window size (640×500) displays the "Ask before every external change"
    /// section, toggle, and dynamic footer for both off and on states in Polish and English without clipping.
    func testBehaviorSettingsShowConfirmEveryChangeToggleInPolishAndEnglish() async throws {
        let previews = try barPreviewFolder()
        NSApplication.shared.appearance = NSAppearance(named: .darkAqua)
        AccessibleTexts.enable(true)
        defer {
            AccessibleTexts.enable(false)
            AppLocalization.shared.resetToSystem()
        }
        for (lang, code) in [(InterfaceLanguage.polish, "pl"), (InterfaceLanguage.english, "en")] {
            let suiteName = "app.glide.tests.confirm-settings-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(InMemoryDefaults(suiteName: suiteName), code)
            defaults.removePersistentDomain(forName: suiteName)
            defer { InMemoryDefaults().removePersistentDomain(forName: suiteName) }

            let settings = AppSettings(defaults: defaults, preferredLanguages: ["en-US"])
            settings.interfaceLanguage = lang
            settings.cliInstallCheck = { _ in false }
            XCTAssertFalse(settings.confirmEveryChange, code)
            let language = settings.resolvedInterfaceLanguage
            func tr(_ key: String) -> String { L10n.tr("settings.behavior.confirm_every_change.\(key)", language: language) }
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
            controller.selectSection(.behavior)
            XCTAssertEqual(controller.selectedSection, .behavior, code)
            window.contentView?.layoutSubtreeIfNeeded()
            await waitForBar("\(code): Behavior shows confirm-every-change section") {
                AccessibleTexts.all(in: window).contains(tr("header"))
            }

            try await checkBarPreview("confirm-settings-\(code)-off", in: window, to: previews, [
                inside("header", tr("header"), window),
                inside("toggle", tr("toggle"), window),
                inside("footer off", tr("footer_off"), window),
                absentConfirmElement(tr("footer_on")),
            ]) { window.uiDebugSnapshot(to: $0) }
            XCTAssertFalse(settings.confirmEveryChange, "\(code): reading toggles nothing")

            settings.confirmEveryChange = true
            window.contentView?.layoutSubtreeIfNeeded()
            try await checkBarPreview("confirm-settings-\(code)-on", in: window, to: previews, [
                inside("header", tr("header"), window),
                inside("toggle", tr("toggle"), window),
                inside("footer on", tr("footer_on"), window),
                absentConfirmElement(tr("footer_off")),
            ]) { window.uiDebugSnapshot(to: $0) }
            XCTAssertTrue(settings.confirmEveryChange, code)
        }
    }
}
