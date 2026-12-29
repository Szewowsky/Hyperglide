import AppKit
import GlideTestSupport
import SwiftUI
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
    // A header is plain text to macOS 27 and a heading to macOS 26.
    private func visibleQuestion(_ text: String, in window: NSWindow, scrollable: Bool = false) -> BarSnapshotCheck {
        BarSnapshotCheck(what: "full question on one enabled, visible text element") { elements in
            elements.contains { element in
                guard element.role == NSAccessibility.Role.staticText.rawValue || element.role == "AXHeading",
                      element.enabled == true, element.value == text || element.label == text else { return false }
                if scrollable { return window.contentView?.bounds.intersects(element.frame) == true }
                return self.isInsideWindow(element, window)
            }
        }
    }

    func testConfirmationRequiresOneEnabledVisibleMatchRegardlessOfAXOrder() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100),
                              styleMask: .borderless, backing: .buffered, defer: true)
        let check = visibleQuestion("Send 100 PLN?", in: window)
        func node(_ enabled: Bool, text: String = "Send 100 PLN?", x: CGFloat = 10,
                  role: String = NSAccessibility.Role.staticText.rawValue) -> BarElement {
            BarElement(role: role, label: nil, value: text, enabled: enabled,
                       frame: NSRect(x: x, y: 10, width: 140, height: 20))
        }
        XCTAssertTrue(check.holds([node(false), node(true)]))
        XCTAssertTrue(check.holds([node(true), node(false)]))
        XCTAssertFalse(check.holds([node(false), node(true, text: "Send"), node(true, x: 90)]))
        XCTAssertTrue(check.holds([node(true, role: "AXHeading")]))
        XCTAssertFalse(check.holds([node(false, role: "AXHeading"), node(true, role: "AXUnknown"), node(true, role: "AXButton")]))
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
            XCTAssertTrue(scope.contains(bar.tr("bar.confirm.one_time_badge")), bar.state)

            try await checkBarPreview("confirm-card-\(bar.state)", in: bar.window, to: previews, [
                inside("headline", bar.tr("bar.headline.confirm"), bar.window),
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

    // MARK: 1b. The button names what will happen, and shows Return only where Return counts (Preview 9, part D)

    func testTheConfirmButtonNamesTheActionInPolishAndEnglish() async throws {
        let previews = try barPreviewFolder()
        try await eachSnapshotBar("confirm-button", layouts: [false]) { bar in
            let panel = bar.panel
            panel.focusInput()
            for button in ConsentAnswer.Button.allCases {
                let name = bar.tr(button.localizationKey)
                var widths: [CGFloat] = []
                for (allowsReturn, focus) in [(true, nil), (false, .approve), (true, .cancel)] as [(Bool, ConfirmationButton?)] {
                    let state = "\(bar.state)-\(button)-\(allowsReturn)\(focus.map { "-\($0)" } ?? "")"
                    let question = "\(state)?"
                    let answer = Task { @MainActor in
                        await panel.agentConfirm(question, answer: ConsentAnswer(button: button, allowsReturn: allowsReturn))
                    }
                    defer { answer.cancel() }
                    await waitForConfirmationLayout(state, panel: panel, window: bar.window, question: question)
                    panel.model.confirmationFocus = focus
                    let cancel = bar.tr("bar.confirm.cancel")
                    try await checkBarPreview("confirm-button-\(state)", in: bar.window, to: previews, [
                        inside("cancel", cancel, bar.window),
                        inside("button", name, bar.window),
                        before(cancel, name),
                    ]) { panel.debugSnapshot(to: $0) }
                    widths.append(try XCTUnwrap(readableElement(name, in: barElements(in: bar.window))).frame.width)
                    panel.debugDeclineConfirmation()
                    _ = await answer.value
                }
                XCTAssertEqual(widths[2], widths[1], accuracy: 1, "\(bar.state) \(button): on Cancel, Return means Cancel")
                if button == .delete || button == .pay {
                    XCTAssertEqual(widths[0], widths[1], accuracy: 1, "\(bar.state) \(button): never with the Return sign")
                } else {
                    XCTAssertGreaterThan(widths[0], widths[1] + 8, "\(bar.state) \(button): the Return sign goes away")
                }
            }
        }
    }

    func testRexAndHerdrReturnCardsInBothLanguagesAndAppearances() async throws {
        let previous = NSApplication.shared.appearance
        defer { NSApplication.shared.appearance = previous }
        try await eachSnapshotBar("terminal-return", layouts: [false]) { bar in
            let panel = bar.panel
            for appearance in [NSAppearance.Name.aqua, .darkAqua] {
                NSApplication.shared.appearance = NSAppearance(named: appearance)
                for (name, id) in [("Rex", "com.superlogical.rex"), ("Herdr", "dev.herdr.app")] {
                    let state = "\(bar.state)-\(appearance.rawValue)-\(name)"
                    let line = "echo " + String(repeating: "abcd ", count: 398) + "final"
                    let command = L10n.format("risk.consent.note.terminal_typed", language: bar.language, line)
                    let detail = L10n.format("risk.consent.terminal_run", language: bar.language, name)
                    let warning = bar.tr("risk.consent.note.terminal_rest")
                    let snapshot = ConsentSnapshot(operation: .shortcut, operationDetail: detail,
                        target: ConsentTargetIdentity(appName: name, bundleID: id, pid: 42),
                        salt: ConsentGuard.newSalt(), leavesWindowUnread: true,
                        notes: [command, warning])
                    let prompt = ConsentGuard.prompt(for: snapshot)
                    let answer = ConsentAnswer.key(KeyCombo(key: "return"), target: nil, bundleID: id, appName: name,
                                                   inBrowserChat: false, snapshot: snapshot)
                    XCTAssertFalse(answer.allowsReturn, state)
                    let task = Task { @MainActor in
                        await panel.agentConfirm(prompt.flatText, answer: answer, prompt: prompt)
                    }
                    defer { panel.debugDeclineConfirmation(); task.cancel() }
                    await waitForConfirmationLayout(state, panel: panel, window: bar.window, question: prompt.flatText)
                    XCTAssertEqual(panel.panelSharingTypeForTesting, .none, state)
                    await assertBarSettled(state, in: bar.window, [
                        visibleQuestion(detail, in: bar.window), visibleQuestion(warning, in: bar.window),
                        visibleQuestion(command, in: bar.window, scrollable: true),
                        inside("cancel", bar.tr("bar.confirm.cancel"), bar.window),
                    ])
                    panel.debugDeclineConfirmation()
                    let approved = await task.value
                    XCTAssertFalse(approved, state)
                }
            }
        }
    }

    /// Send, Delete and Buy in a window that was read only around the button, in both bars. The warning, the values the yes is about
    /// and a text nobody knows are all there. In a low window the warning scrolls with them: it is there, but not always in view.
    func testSectionCardsInBothLanguagesAndAppearances() async throws {
        let previews = ProcessInfo.processInfo.environment["HG_CARD_PREVIEWS"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        let previous = NSApplication.shared.appearance
        defer { NSApplication.shared.appearance = previous }
        try await eachSnapshotBar("section") { bar in
            let panel = bar.panel
            for appearance in [NSAppearance.Name.aqua, .darkAqua] {
                NSApplication.shared.appearance = NSAppearance(named: appearance)
                for operation in [ConsentOperation.send, .delete, .pay] {
                    let state = "\(bar.state)-\(appearance.rawValue)-section-\(operation.rawValue)"
                    let button = SectionWindow.button(operation, polish: bar.polish)
                    let made = SectionWindow(operation, polish: bar.polish), budget = made.budget()
                    let longTitle = String(repeating: bar.polish ? "Projekt Brzoza " : "Birch Project ", count: 6) + "2026"
                    if operation == .delete {
                        made.elements["window"]?.label = longTitle
                        made.elements["heading"]?.label = longTitle
                    }
                    let other = operation == .pay ? (bar.polish ? "miesięcznie" : "monthly") : (bar.polish ? "oraz wszystkie kopie" : "and all copies")
                    made.add("other", "AXStaticText", in: "form", value: .text(other))
                    let snapshot = try XCTUnwrap(OperationSection.snapshot(
                        of: made.read(operation, within: budget).get(), within: budget, app: (made.pid, "Test", nil),
                        rawOperationPayload: "click", salt: ConsentGuard.newSalt()))
                    let prompt = ConsentGuard.prompt(for: snapshot)
                    let answer = ConsentAnswer.pressing(UIElementInfo(id: 1, role: "AXButton", label: button, frame: .zero), operation: operation,
                                                        snapshot: snapshot)
                    let task = Task { @MainActor in await panel.agentConfirm(prompt.flatText, answer: answer, prompt: prompt) }
                    defer { panel.debugDeclineConfirmation(); task.cancel() }
                    await waitForConfirmationLayout(state, panel: panel, window: bar.window, question: prompt.flatText)
                    XCTAssertEqual(panel.panelSharingTypeForTesting, .none, state)
                    await assertBarSettled(state, in: bar.window, [
                        visibleQuestion(bar.tr("risk.consent.line.section_only"), in: bar.window),
                        inside("cancel", bar.tr("bar.confirm.cancel"), bar.window),
                    ] + (SectionWindow.shown(operation, polish: bar.polish) + [other] + (operation == .delete ? [longTitle] : [])).map {
                        visibleQuestion($0, in: bar.window, scrollable: operation == .send)
                    })
                    try exportBarPreview(state, to: previews) { panel.debugSnapshot(to: $0) }
                    panel.debugDeclineConfirmation()
                    let approved = await task.value
                    XCTAssertFalse(approved, state)
                }
            }
        }
    }

    /// In a low window the warning joins the scroll area with the target and the values. Nothing is left out of it, and the buttons
    /// stay below it.
    func testSectionCardInALowWindowKeepsTheWarningInTheScroll() async throws {
        let previews = ProcessInfo.processInfo.environment["HG_CARD_PREVIEWS"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        try await eachSnapshotBar("section-low") { bar in
            for operation in [ConsentOperation.send, .delete, .pay] {
                let state = "\(bar.state)-low-section-\(operation.rawValue)"
                let made = SectionWindow(operation, polish: bar.polish), budget = made.budget()
                let prompt = ConsentGuard.prompt(for: try XCTUnwrap(OperationSection.snapshot(
                    of: made.read(operation, within: budget).get(), within: budget, app: (made.pid, "Test", nil),
                    rawOperationPayload: "click", salt: ConsentGuard.newSalt())))
                let model = CommandPanelModel(modelID: "sonnet")
                model.hybridBar = bar.settings.hybridBar
                model.maxCardHeight = 340
                model.confirmationID = UUID()
                model.confirmationAnswer = ConsentAnswer(button: operation == .send ? .send : operation == .delete ? .delete : .pay)
                model.confirmationPrompt = prompt
                model.confirmation = prompt.flatText
                let width = CommandPanelView.expandedWidth
                let host = NSHostingView(rootView: CommandPanelView(model: model, meter: CommandPanelVoiceMeter(), pointer: CommandBarPointer()))
                let window = NSWindow(contentRect: NSRect(x: -6000, y: -6000, width: width, height: 500), styleMask: [.borderless],
                                      backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.appearance = NSAppearance(named: .darkAqua)
                window.contentView = host
                window.ignoresMouseEvents = true
                defer { window.close() }
                for _ in 0..<5 {
                    host.layoutSubtreeIfNeeded()
                    try await Task.sleep(for: .milliseconds(30))
                }
                window.setContentSize(CGSize(width: width, height: ceil(host.fittingSize.height)))
                host.layoutSubtreeIfNeeded()
                XCTAssertLessThanOrEqual(host.fittingSize.height, 341, state)
                await assertBarSettled(state, in: window, [
                    visibleQuestion(bar.tr("risk.consent.line.section_only"), in: window, scrollable: true),
                    inside("cancel", bar.tr("bar.confirm.cancel"), window),
                    BarSnapshotCheck(what: "every value is in the card") { elements in
                        SectionWindow.shown(operation, polish: bar.polish).allSatisfy { text in elements.contains { $0.value == text || $0.label == text } }
                    },
                ])
                try exportBarPreview(state, to: previews) { window.uiDebugSnapshot(to: $0) }
            }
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
            var pendingReveals: [@MainActor () -> Void] = []
            panel.scheduleCaptureReveal = { _, action in
                pendingReveals.append(action)
                return {}
            }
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
            let scope = L10n.format("bar.confirm.scope_note", language: language,
                                    String(Int(CommandPanelController.confirmTimeout)))
            try await checkBarPreview("confirm-private-\(code)", in: window, to: previews, [
                inside("scope note", scope, window),
                inside("private badge", tr("bar.confirm.private_badge"), window),
                visibleQuestion(question, in: window),
                inside("cancel", cancel, window),
                inside("continue", confirm, window),
                before(cancel, confirm),
            ]) { panel.debugSnapshot(to: $0) }

            panel.debugDeclineConfirmation()
            let approved = await answer.value
            XCTAssertFalse(approved, code)
            XCTAssertEqual(panel.panelSharingTypeForTesting, .none, "\(code): reveal waits for captureRevealDelay")
            let reveals = pendingReveals
            pendingReveals.removeAll()
            reveals.forEach { $0() }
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

    // MARK: 4. Variant B: layout stability after refused attempt, scrolling, single orange glyph, and evidence renders

    func makeChatSendSnapshot(polish: Bool, longMessage: Bool) throws -> ConsentSnapshot {
        let salt = ConsentGuard.newSalt()
        let url = try XCTUnwrap(URL(string: "https://app.slack.com/client/T1/C1"))
        let elementLabel = polish ? "Napisz do Marty Lis" : "Message Marta Lis"
        let chatPage = try XCTUnwrap(ConsentChatPage(urls: [url], isMessageField: true,
                                                     labels: [elementLabel], heading: "Marta Lis", salt: salt))
        let target = ConsentTargetIdentity(
            appName: "Safari", bundleID: "com.apple.Safari", pid: 101,
            windowTitle: "Marta Lis - Studio Brzoza - Slack", windowIdentity: "w-slack",
            elementRole: "AXTextArea", elementID: 12, elementLabel: elementLabel,
            elementIdentifier: nil, elementIdentityKey: "e-slack"
        )
        let shortBody = polish
            ? "Cześć, Marto. Potwierdzam spotkanie w środę o 10.00. Do wtorku prześlę Ci kosztorys i dwa warianty okładki."
            : "Hi Marta. Confirming our Wednesday meeting at 10:00. By Tuesday I will send you the estimate and two cover drafts."
        let longBody = shortBody + "\n\n"
            + (polish
                ? "Wybraliśmy papier z próbnika numer 4. Przed drukiem sprawdźmy jeszcze podpisy w rozdziale o ogrodach.\n\nW piątek o 13.00 przyjedzie kurier po wydruki. Zostawię paczkę na recepcji przed wyjściem na spotkanie z drukarnią, a w poniedziałek rano potwierdzimy nakład."
                : "We picked paper from swatch book 4. Before printing, let's check the captions in the garden chapter.\n\nThe courier arrives Friday at 13:00 for the proofs. I will leave the box at reception before heading to the print shop, and Monday morning we will confirm the run.")
        let detail = L10n.format("risk.consent.shortcut_key", "return")
        let contentField = ConsentField.make(kind: .content, label: "", rawValue: longMessage ? longBody : shortBody,
                                             isSensitive: false, isReadable: true, salt: salt)
        return ConsentSnapshot(
            operation: .send, operationDetail: detail, rawOperationPayload: "key:return",
            target: target, fields: [contentField], dialogWarning: nil, salt: salt,
            isComplete: false, isRisky: true, chatPage: chatPage
        )
    }

    /// Scans an offscreen snapshot PNG for pixels matching `Color.uiNotice` (#ff6b29) and verifies they
    /// appear in only one compact region: the top-left questionmark icon column.
    private func assertSingleOrangeGlyph(in pngURL: URL, widthPoints: CGFloat, label: String,
                                         file: StaticString = #filePath, line: UInt = #line) throws {
        let data = try Data(contentsOf: pngURL)
        let rep = try XCTUnwrap(NSBitmapImageRep(data: data), label, file: file, line: line)
        let scale = max(1, CGFloat(rep.pixelsWide) / widthPoints)
        var minX = Int.max, maxX = Int.min, minY = Int.max, maxY = Int.min
        var count = 0
        for y in 0..<rep.pixelsHigh {
            for x in 0..<rep.pixelsWide {
                guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                if c.redComponent > 0.72 && c.greenComponent > 0.22 && c.greenComponent < 0.65
                    && c.blueComponent < 0.30 && (c.redComponent - c.blueComponent) > 0.45 {
                    count += 1
                    minX = min(minX, x); maxX = max(maxX, x)
                    minY = min(minY, y); maxY = max(maxY, y)
                }
            }
        }
        XCTAssertGreaterThan(count, 20, "\(label): expected the orange questionmark glyph", file: file, line: line)
        let boxWidth = CGFloat(maxX - minX) / scale
        let boxHeight = CGFloat(maxY - minY) / scale
        let boxMaxX = CGFloat(maxX) / scale
        let boxMaxY = CGFloat(maxY) / scale
        XCTAssertLessThanOrEqual(boxMaxX, 40, "\(label): orange leaked past the glyph column (maxX=\(boxMaxX))", file: file, line: line)
        XCTAssertLessThanOrEqual(boxMaxY, 46, "\(label): orange leaked below the header glyph (maxY=\(boxMaxY))", file: file, line: line)
        XCTAssertLessThanOrEqual(boxWidth, 22, "\(label): orange bounding box too wide (\(boxWidth))", file: file, line: line)
        XCTAssertLessThanOrEqual(boxHeight, 22, "\(label): orange bounding box too tall (\(boxHeight))", file: file, line: line)
    }

    /// Returns the enabled text or heading matching `text` (skipping the disabled twin SwiftUI emits for selectable text).
    private func visibleTextElement(_ text: String, in elements: [BarElement]) -> BarElement? {
        elements.first { element in
            (element.role == NSAccessibility.Role.staticText.rawValue || element.role == "AXHeading")
                && element.enabled == true && (element.value == text || element.label == text)
        } ?? readableElement(text, in: elements)
    }

    /// Refused attempt never shifts header, content, scope note, or buttons in PL or EN (both with and without
    /// Return, and on the Apple Speech card).
    func testRefusedAttemptPreservesExactLayoutInPolishAndEnglishWithAndWithoutReturn() async throws {
        try await eachSnapshotBar("confirm-stability", layouts: [false]) { bar in
            let panel = bar.panel
            let model = panel.model
            panel.focusInput()

            let cases: [(name: String, question: String, answer: ConsentAnswer, structured: Bool)] = [
                ("short-return",
                 bar.polish ? "Wysłać wiadomość do zespołu z podsumowaniem spotkania?" : "Send the meeting summary to the team?",
                 ConsentAnswer(button: .proceed, allowsReturn: true), false),
                ("chat-return", "", ConsentAnswer(button: .send, allowsReturn: true), true),
                ("delete-no-return",
                 bar.polish ? "Usunąć plik „Kosztorys.pdf” z iCloud Drive?" : "Delete “Kosztorys.pdf” from iCloud Drive?",
                 ConsentAnswer.trash, false),
            ]

            for item in cases {
                let prompt: ConsentPrompt? = item.structured
                    ? ConsentGuard.prompt(for: try makeChatSendSnapshot(polish: bar.polish, longMessage: false))
                    : nil
                let text = prompt?.flatText ?? item.question
                let headingText = prompt?.title ?? item.question
                let task = Task { @MainActor in
                    await panel.agentConfirm(text, answer: item.answer, prompt: prompt)
                }
                defer {
                    panel.debugDeclineConfirmation()
                    task.cancel()
                }
                await waitForConfirmationLayout("\(bar.state)-\(item.name)", panel: panel, window: bar.window, question: text)
                let cancel = bar.tr("bar.confirm.cancel")
                let approve = bar.tr(item.answer.button.localizationKey)
                let scope = L10n.format("bar.confirm.scope_note", language: bar.language,
                                        String(Int(CommandPanelController.confirmTimeout)))
                let refused = L10n.format(
                    item.answer.allowsReturn ? "bar.confirm.attempt_refused" : "bar.confirm.attempt_refused_no_return",
                    language: bar.language, approve
                )

                let beforeSettled = await assertBarSettled("\(bar.state)-\(item.name)-before", in: bar.window, [
                    visibleQuestion(headingText, in: bar.window),
                    inside("scope", scope, bar.window),
                    inside("cancel", cancel, bar.window),
                    inside("approve", approve, bar.window),
                    absentConfirmElement(refused),
                ])
                XCTAssertTrue(beforeSettled)
                let beforeElements = barElements(in: bar.window)
                let beforeWindowHeight = bar.window.frame.height
                let beforeHeading = try XCTUnwrap(visibleTextElement(headingText, in: beforeElements)).frame
                let beforeScope = try XCTUnwrap(visibleTextElement(scope, in: beforeElements)).frame
                let beforeCancel = try XCTUnwrap(readableElement(cancel, in: beforeElements)).frame
                let beforeApprove = try XCTUnwrap(readableElement(approve, in: beforeElements)).frame

                model.confirmationAttemptRefused = true
                let afterSettled = await assertBarSettled("\(bar.state)-\(item.name)-after", in: bar.window, [
                    visibleQuestion(headingText, in: bar.window),
                    inside("scope", scope, bar.window),
                    inside("refused", refused, bar.window),
                    inside("cancel", cancel, bar.window),
                    inside("approve", approve, bar.window),
                ])
                XCTAssertTrue(afterSettled)
                let afterElements = barElements(in: bar.window)
                XCTAssertEqual(bar.window.frame.height, beforeWindowHeight, accuracy: 0.5, "\(bar.state)-\(item.name): window height shifted")
                XCTAssertEqual(try XCTUnwrap(visibleTextElement(headingText, in: afterElements)).frame.minY, beforeHeading.minY, accuracy: 0.5, "\(bar.state)-\(item.name): heading shifted")
                XCTAssertEqual(try XCTUnwrap(visibleTextElement(scope, in: afterElements)).frame.minY, beforeScope.minY, accuracy: 0.5, "\(bar.state)-\(item.name): scope shifted")
                XCTAssertEqual(try XCTUnwrap(readableElement(cancel, in: afterElements)).frame.minY, beforeCancel.minY, accuracy: 0.5, "\(bar.state)-\(item.name): cancel shifted")
                XCTAssertEqual(try XCTUnwrap(readableElement(approve, in: afterElements)).frame.minY, beforeApprove.minY, accuracy: 0.5, "\(bar.state)-\(item.name): approve shifted")

                panel.debugDeclineConfirmation()
                _ = await task.value
            }

            // Apple Speech stability before & after refused attempt.
            let speechID = try XCTUnwrap(panel.requestAppleSpeechConsent())
            let title = bar.tr("speech.consent.title")
            let allow = bar.tr("speech.consent.action.allow")
            let instruction = bar.tr("speech.consent.instruction")
            let speechRefused = bar.tr("speech.consent.attempt_refused")
            let speechBefore = await assertBarSettled("\(bar.state)-speech-before", in: bar.window, [
                inside("title", title, bar.window),
                inside("instruction", instruction, bar.window),
                inside("allow", allow, bar.window),
            ])
            XCTAssertTrue(speechBefore)
            let speechBeforeElems = barElements(in: bar.window)
            let speechBeforeHeight = bar.window.frame.height
            let speechBeforeTitle = try XCTUnwrap(readableElement(title, in: speechBeforeElems)).frame
            let speechBeforeAllow = try XCTUnwrap(readableElement(allow, in: speechBeforeElems)).frame

            model.appleSpeechAttemptRefused = true
            let speechAfter = await assertBarSettled("\(bar.state)-speech-after", in: bar.window, [
                inside("title", title, bar.window),
                inside("refused", speechRefused, bar.window),
                inside("allow", allow, bar.window),
            ])
            XCTAssertTrue(speechAfter)
            let speechAfterElems = barElements(in: bar.window)
            XCTAssertEqual(bar.window.frame.height, speechBeforeHeight, accuracy: 0.5, "\(bar.state)-speech: height shifted")
            XCTAssertEqual(try XCTUnwrap(readableElement(title, in: speechAfterElems)).frame.minY, speechBeforeTitle.minY, accuracy: 0.5, "\(bar.state)-speech: title shifted")
            XCTAssertEqual(try XCTUnwrap(readableElement(allow, in: speechAfterElems)).frame.minY, speechBeforeAllow.minY, accuracy: 0.5, "\(bar.state)-speech: allow shifted")
            XCTAssertEqual(model.appleSpeechRequestID, speechID)
            panel.cancelAppleSpeechConsent()
        }
    }

    /// Structured long content scrolls cleanly while the scope footer and buttons remain visible, and only
    /// one orange (`Color.uiNotice`) glyph appears on both action confirmation and Apple Speech cards.
    func testStructuredScrollingAndSingleOrangeElementAndOptionalEvidenceExport() async throws {
        let evidenceRoot = ProcessInfo.processInfo.environment["HG_CONSENT_EVIDENCE"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
        if let evidenceRoot {
            try FileManager.default.createDirectory(at: evidenceRoot, withIntermediateDirectories: true)
        }
        let scratchDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("hg-orange-check-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratchDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratchDir) }

        try await eachSnapshotBar("confirm-variant-b", layouts: [false]) { bar in
            let panel = bar.panel
            let model = panel.model
            let code = bar.polish ? "pl" : "en"
            panel.focusInput()

            @MainActor func exportIfRequested(_ name: String) throws {
                guard let evidenceRoot else { return }
                let url = evidenceRoot.appendingPathComponent("\(name)-\(code).png")
                let report = panel.debugSnapshot(to: url)
                XCTAssertTrue(report.hasPrefix("window "), "\(name)-\(code): \(report)")
            }

            let cancel = bar.tr("bar.confirm.cancel")
            let scope = L10n.format("bar.confirm.scope_note", language: bar.language,
                                    String(Int(CommandPanelController.confirmTimeout)))

            // 1. Structured chat message with incomplete warning (before & after refused attempt) + single orange check.
            do {
                let prompt = ConsentGuard.prompt(for: try makeChatSendSnapshot(polish: bar.polish, longMessage: false))
                let send = bar.tr("bar.confirm.send")
                let task = Task { @MainActor in
                    await panel.agentConfirm(prompt.flatText, answer: ConsentAnswer(button: .send), prompt: prompt)
                }
                defer { panel.debugDeclineConfirmation(); task.cancel() }
                await waitForConfirmationLayout("\(code)-chat", panel: panel, window: bar.window, question: prompt.flatText)
                let ok = await assertBarSettled("\(code)-chat-before", in: bar.window, [
                    visibleQuestion(prompt.title, in: bar.window),
                    inside("scope", scope, bar.window),
                    inside("cancel", cancel, bar.window),
                    inside("send", send, bar.window),
                    before(cancel, send),
                ])
                XCTAssertTrue(ok)
                try exportIfRequested("03-chat-message")

                model.confirmationAttemptRefused = true
                let refused = L10n.format("bar.confirm.attempt_refused", language: bar.language, send)
                let okAfter = await assertBarSettled("\(code)-chat-after", in: bar.window, [
                    inside("refused", refused, bar.window),
                    inside("send", send, bar.window),
                ])
                XCTAssertTrue(okAfter)
                try exportIfRequested("04-chat-message-refused")
                let checkURL = scratchDir.appendingPathComponent("chat-\(code).png")
                _ = panel.debugSnapshot(to: checkURL)
                try assertSingleOrangeGlyph(in: checkURL, widthPoints: model.width, label: "chat-\(code)")

                panel.debugDeclineConfirmation()
                _ = await task.value
            }

            // 2. Long structured chat message: scrolls within bounds, footer & buttons stay inside window.
            do {
                let prompt = ConsentGuard.prompt(for: try makeChatSendSnapshot(polish: bar.polish, longMessage: true))
                let send = bar.tr("bar.confirm.send")
                let task = Task { @MainActor in
                    await panel.agentConfirm(prompt.flatText, answer: ConsentAnswer(button: .send), prompt: prompt)
                }
                defer { panel.debugDeclineConfirmation(); task.cancel() }
                await waitForConfirmationLayout("\(code)-long", panel: panel, window: bar.window, question: prompt.flatText)
                let ok = await assertBarSettled("\(code)-long", in: bar.window, [
                    visibleQuestion(prompt.title, in: bar.window),
                    inside("scope", scope, bar.window),
                    inside("cancel", cancel, bar.window),
                    inside("send", send, bar.window),
                    before(cancel, send),
                ])
                XCTAssertTrue(ok)
                XCTAssertLessThanOrEqual(bar.window.frame.height, model.maxCardHeight + 1, "\(code)-long")
                try exportIfRequested("12-long-scroll")
                panel.debugDeclineConfirmation()
                _ = await task.value
            }

            // 3. Short question (before & after refused), Delete (before & after refused), Presentation refused.
            if evidenceRoot != nil {
                let shortQ = bar.polish ? "Wysłać wiadomość do zespołu z podsumowaniem spotkania?" : "Send the meeting summary to the team?"
                do {
                    let task = Task { @MainActor in await panel.agentConfirm(shortQ, answer: .plain, prompt: nil, source: .model) }
                    defer { panel.debugDeclineConfirmation(); task.cancel() }
                    await waitForConfirmationLayout("\(code)-short", panel: panel, window: bar.window, question: shortQ)
                    _ = await assertBarSettled("\(code)-short-before", in: bar.window, [visibleQuestion(shortQ, in: bar.window)])
                    try exportIfRequested("01-short-question")
                    model.confirmationAttemptRefused = true
                    let refused = L10n.format("bar.confirm.attempt_refused", language: bar.language, bar.tr("bar.confirm.continue"))
                    _ = await assertBarSettled("\(code)-short-after", in: bar.window, [inside("refused", refused, bar.window)])
                    try exportIfRequested("02-short-question-refused")
                    model.confirmationPrivateInCapture = true
                    _ = await assertBarSettled("\(code)-pres", in: bar.window, [inside("private", bar.tr("bar.confirm.private_badge"), bar.window)])
                    try exportIfRequested("08-presentation-refused")
                    panel.debugDeclineConfirmation()
                    _ = await task.value
                }

                let delQ = bar.polish ? "Usunąć plik „Kosztorys.pdf” z iCloud Drive?" : "Delete “Kosztorys.pdf” from iCloud Drive?"
                do {
                    let task = Task { @MainActor in await panel.agentConfirm(delQ, answer: .trash, prompt: nil, source: .model) }
                    defer { panel.debugDeclineConfirmation(); task.cancel() }
                    await waitForConfirmationLayout("\(code)-del", panel: panel, window: bar.window, question: delQ)
                    _ = await assertBarSettled("\(code)-del-before", in: bar.window, [visibleQuestion(delQ, in: bar.window)])
                    try exportIfRequested("05-delete")
                    model.confirmationAttemptRefused = true
                    let refused = L10n.format("bar.confirm.attempt_refused_no_return", language: bar.language, bar.tr("bar.confirm.delete"))
                    _ = await assertBarSettled("\(code)-del-after", in: bar.window, [inside("refused", refused, bar.window)])
                    try exportIfRequested("06-delete-refused")
                    panel.debugDeclineConfirmation()
                    _ = await task.value
                }

                // 14: Long recipient list with dialog warning while busy (.confirming shows Stop + Minimize).
                do {
                    let salt = ConsentGuard.newSalt()
                    let recipients = (1...14).map { idx in
                        ConsentField.make(kind: .recipient, label: bar.polish ? "Do" : "To",
                                          rawValue: "osoba\(idx)@example.test", isSensitive: false, isReadable: true, salt: salt)
                    }
                    let target = ConsentTargetIdentity(
                        appName: "Mail", bundleID: "com.apple.mail", pid: 80,
                        windowTitle: bar.polish ? "Wiadomość" : "Message", windowIdentity: "w-mail",
                        elementRole: "AXButton", elementID: 1, elementLabel: bar.polish ? "Wyślij" : "Send",
                        elementIdentityKey: "e-mail"
                    )
                    let warn = bar.polish ? "Tej operacji nie można cofnąć." : "This action cannot be undone."
                    let snap = ConsentSnapshot(operation: .send, operationDetail: nil, rawOperationPayload: "send",
                                               target: target, fields: recipients, dialogWarning: warn,
                                               salt: salt, isComplete: true, isRisky: true)
                    let p = ConsentGuard.prompt(for: snap)
                    panel.agentPhaseChanged(.confirming)
                    let task = Task { @MainActor in await panel.agentConfirm(p.flatText, answer: ConsentAnswer(button: .send), prompt: p) }
                    defer { panel.debugDeclineConfirmation(); panel.agentPhaseChanged(.idle); task.cancel() }
                    await waitForConfirmationLayout("\(code)-recip-warn", panel: panel, window: bar.window, question: p.flatText)
                    _ = await assertBarSettled("\(code)-recip-warn", in: bar.window, [inside("cancel", cancel, bar.window)])
                    try exportIfRequested("14-recipients-warning")
                    panel.debugDeclineConfirmation()
                    _ = await task.value
                    panel.agentPhaseChanged(.idle)
                }

                // 15: Open URL / click target pinned above a long page field.
                do {
                    let salt = ConsentGuard.newSalt()
                    let longComment = String(repeating: bar.polish
                        ? "Zwykły tekst strony, który nic nie znaczy. "
                        : "Ordinary page text that has nothing to do with the action. ", count: 20)
                    let field = ConsentField.make(kind: .content, label: bar.polish ? "Komentarz" : "Comment",
                                                  rawValue: longComment, isSensitive: false, isReadable: true, salt: salt)
                    let target = ConsentTargetIdentity(
                        appName: "Safari", bundleID: "com.apple.Safari", pid: 70,
                        windowTitle: "Forum", windowIdentity: "w-forum",
                        elementRole: "AXLink", elementID: 4, elementLabel: bar.polish ? "Przejdź do płatności" : "Go to checkout",
                        elementIdentityKey: "e-link"
                    )
                    let detail = L10n.format("risk.consent.open_current_tab", "https://evil.example/pay")
                    let snap = ConsentSnapshot(operation: .open, operationDetail: detail, rawOperationPayload: "open",
                                               target: target, fields: [field], salt: salt, isComplete: true, isRisky: true)
                    let p = ConsentGuard.prompt(for: snap)
                    let task = Task { @MainActor in await panel.agentConfirm(p.flatText, answer: .open, prompt: p) }
                    defer { panel.debugDeclineConfirmation(); task.cancel() }
                    await waitForConfirmationLayout("\(code)-url-field", panel: panel, window: bar.window, question: p.flatText)
                    _ = await assertBarSettled("\(code)-url-field", in: bar.window, [inside("cancel", cancel, bar.window)])
                    try exportIfRequested("15-click-url-long-field")
                    panel.debugDeclineConfirmation()
                    _ = await task.value
                }

                // 16: Model question with quiet AI caption.
                do {
                    let aiQ = bar.polish ? "Zatwierdzić kliknięcie?" : "Approve click?"
                    let task = Task { @MainActor in await panel.agentConfirm(aiQ, answer: .plain, prompt: nil, source: .model) }
                    defer { panel.debugDeclineConfirmation(); task.cancel() }
                    await waitForConfirmationLayout("\(code)-ai-q", panel: panel, window: bar.window, question: aiQ)
                    _ = await assertBarSettled("\(code)-ai-q", in: bar.window, [inside("ai", bar.tr("bar.confirm.from_ai"), bar.window)])
                    try exportIfRequested("16-ai-question")
                    panel.debugDeclineConfirmation()
                    _ = await task.value
                }

                // 18: App question (Screen Studio recording, source == .app) without AI caption.
                do {
                    let recQ = bar.polish
                        ? "Rozpocząć nagrywanie w Screen Studio?"
                        : "Start recording in Screen Studio?"
                    let task = Task { @MainActor in await panel.agentConfirm(recQ, answer: ConsentAnswer(button: .record), prompt: nil, source: .app) }
                    defer { panel.debugDeclineConfirmation(); task.cancel() }
                    await waitForConfirmationLayout("\(code)-app-rec", panel: panel, window: bar.window, question: recQ)
                    _ = await assertBarSettled("\(code)-app-rec", in: bar.window, [inside("record", bar.tr("bar.confirm.record"), bar.window)])
                    try exportIfRequested("18-app-recording")
                    panel.debugDeclineConfirmation()
                    _ = await task.value
                }

                // 19: Low screen (340 pt) with presentation mode, long URL, and two warnings.
                do {
                    let salt = ConsentGuard.newSalt()
                    let longURL = "https://billing.very-long-subdomain-example.test/checkout/confirm/order/99887766554433221100?token=xyz"
                    let urlDetail = L10n.format("risk.consent.open_current_tab", language: bar.language, longURL)
                    let longElement = bar.polish
                        ? "Przejdź do natychmiastowej płatności i zamknij bieżącą sesję zakupu"
                        : "Proceed to immediate checkout and close the current shopping session"
                    let longComment = (1...14).map {
                        bar.polish ? "Wiersz \($0): treść ze strony, która nie może wypchnąć przycisków."
                                   : "Line \($0): page content that must never push buttons off screen."
                    }.joined(separator: "\n")
                    let target = ConsentTargetIdentity(
                        appName: "Safari", bundleID: "com.apple.Safari", pid: 77,
                        windowTitle: "Checkout", windowIdentity: "w77",
                        elementRole: "AXButton", elementID: 7, elementLabel: longElement, elementIdentityKey: "e7"
                    )
                    let field = ConsentField.make(kind: .content, label: bar.polish ? "Komentarz" : "Comment",
                                                  rawValue: "\u{202E}" + longComment, isSensitive: false, isReadable: true, salt: salt)
                    let snap = ConsentSnapshot(
                        operation: .open, operationDetail: urlDetail, rawOperationPayload: "open",
                        target: target, fields: [field],
                        dialogWarning: bar.polish
                            ? "Ta strona prosi o potwierdzenie nieodwracalnego przekierowania do bramki."
                            : "This page asks to confirm an irreversible redirect to the payment gateway.",
                        salt: salt, isComplete: true, isRisky: true
                    )
                    let p = ConsentGuard.prompt(for: snap)
                    let lowModel = CommandPanelModel(modelID: "sonnet")
                    lowModel.maxCardHeight = 340
                    lowModel.confirmationID = UUID()
                    lowModel.confirmationAnswer = .open
                    lowModel.confirmationPrompt = p
                    lowModel.confirmationPrivateInCapture = true
                    lowModel.confirmation = p.flatText
                    let lowHost = NSHostingView(rootView: CommandPanelView(model: lowModel, meter: CommandPanelVoiceMeter(), pointer: CommandBarPointer()))
                    let lowWin = NSWindow(contentRect: NSRect(x: -6000, y: -6000, width: CommandPanelView.expandedWidth, height: 500),
                                          styleMask: [.borderless], backing: .buffered, defer: false)
                    lowWin.isReleasedWhenClosed = false
                    lowWin.appearance = NSAppearance(named: .darkAqua)
                    lowWin.contentView = lowHost
                    lowWin.alphaValue = 1
                    lowWin.ignoresMouseEvents = true
                    defer { lowWin.close() }
                    for _ in 0..<5 {
                        lowHost.layoutSubtreeIfNeeded()
                        try await Task.sleep(for: .milliseconds(30))
                    }
                    let h = ceil(lowHost.fittingSize.height)
                    lowWin.setContentSize(CGSize(width: CommandPanelView.expandedWidth, height: h))
                    lowHost.frame = NSRect(origin: .zero, size: CGSize(width: CommandPanelView.expandedWidth, height: h))
                    lowHost.layoutSubtreeIfNeeded()
                    try await Task.sleep(for: .milliseconds(30))
                    if let root = evidenceRoot, let view = lowWin.contentView {
                        let bounds = view.bounds
                        let scale = 2
                        if let rep = NSBitmapImageRep(
                            bitmapDataPlanes: nil,
                            pixelsWide: max(1, Int(ceil(bounds.width)) * scale),
                            pixelsHigh: max(1, Int(ceil(bounds.height)) * scale),
                            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
                        ) {
                            rep.size = bounds.size
                            view.cacheDisplay(in: bounds, to: rep)
                            if let png = rep.representation(using: .png, properties: [:]) {
                                try png.write(to: root.appendingPathComponent("19-low-screen-340-\(code).png"))
                            }
                        }
                    }
                }

                // 17: Refused attempt without keyboard focus in bar.
                do {
                    panel.resignKeyFocus()
                    let p = ConsentGuard.prompt(for: try makeChatSendSnapshot(polish: bar.polish, longMessage: false))
                    let send = bar.tr("bar.confirm.send")
                    let task = Task { @MainActor in await panel.agentConfirm(p.flatText, answer: ConsentAnswer(button: .send), prompt: p) }
                    defer { panel.debugDeclineConfirmation(); panel.focusInput(); task.cancel() }
                    await waitForConfirmationLayout("\(code)-nokey", panel: panel, window: bar.window, question: p.flatText)
                    model.confirmationAttemptRefused = true
                    let note = L10n.format("bar.confirm.attempt_refused_click_only", language: bar.language, send)
                    _ = await assertBarSettled("\(code)-nokey", in: bar.window, [inside("note", note, bar.window)])
                    try exportIfRequested("17-refused-no-keyboard")
                    panel.debugDeclineConfirmation()
                    _ = await task.value
                    panel.focusInput()
                }
            }

            // 4. Apple Speech card (before & after refused) + single orange check.
            do {
                _ = try XCTUnwrap(panel.requestAppleSpeechConsent())
                let title = bar.tr("speech.consent.title")
                let okBefore = await assertBarSettled("\(code)-speech-b", in: bar.window, [
                    inside("title", title, bar.window),
                    inside("instruction", bar.tr("speech.consent.instruction"), bar.window),
                ])
                XCTAssertTrue(okBefore)
                try exportIfRequested("09-apple-speech")

                model.appleSpeechAttemptRefused = true
                let okAfter = await assertBarSettled("\(code)-speech-a", in: bar.window, [
                    inside("refused", bar.tr("speech.consent.attempt_refused"), bar.window),
                ])
                XCTAssertTrue(okAfter)
                try exportIfRequested("10-apple-speech-refused")
                let speechCheckURL = scratchDir.appendingPathComponent("speech-\(code).png")
                _ = panel.debugSnapshot(to: speechCheckURL)
                try assertSingleOrangeGlyph(in: speechCheckURL, widthPoints: model.width, label: "speech-\(code)")
                panel.cancelAppleSpeechConsent()
            }
        }

        // 5. Optional Settings › Astra Clips off + Permissions missing access evidence renders (PL & EN).
        if let evidenceRoot {
            @MainActor
            final class MissingAccessPermissions: PermissionsProviding {
                func state(_ kind: PermissionKind) -> PermissionState {
                    kind == .accessibility ? .denied : .granted
                }
                func request(_ kind: PermissionKind) async -> PermissionState { state(kind) }
                func openSystemSettings(_ kind: PermissionKind) {}
            }
            NSApplication.shared.appearance = NSAppearance(named: .darkAqua)
            defer { AppLocalization.shared.resetToSystem() }
            for (lang, code) in [(InterfaceLanguage.polish, "pl"), (InterfaceLanguage.english, "en")] {
                let suiteName = "app.glide.tests.astra-evidence-\(UUID().uuidString)"
                let defaults = try XCTUnwrap(InMemoryDefaults(suiteName: suiteName))
                defer { InMemoryDefaults().removePersistentDomain(forName: suiteName) }
                let settings = AppSettings(defaults: defaults, preferredLanguages: ["en-US"])
                settings.interfaceLanguage = lang
                settings.cliInstallCheck = { _ in false }
                settings.model = AppSettings.astraClipModelID
                settings.astraClipConsent = false
                settings.screenshotPolicy = .never
                settings.setImageMode(.automatic, for: .codex)
                settings.astraClipHotKey = .controlOptionV
                let keys = APIKeyStore(allowsEnvironment: false, environment: { [:] },
                                       address: { [weak settings] in settings?.keyAddress(for: $0) })
                keys.usesKeychain = false
                let controller = SettingsWindowController(
                    settings: settings, permissions: MissingAccessPermissions(), keys: keys, codexStatusProvider: { nil },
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
                window.setContentSize(SettingsWindowController.defaultContentSize)
                controller.selectSection(.astraClips)
                window.contentView?.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(80))
                _ = window.uiDebugSnapshot(to: evidenceRoot.appendingPathComponent("13-settings-astra-off-\(code).png"))
            }
        }
    }

    // MARK: 5. Shared label column alignment and Finder deletion cards (PL/EN, classic/hybrid)

    func testConfirmationCardColumnsAndFinderDeletionLayouts() async throws {
        let previewRoot = ProcessInfo.processInfo.environment["HG_CARD_PREVIEWS"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
        if let previewRoot {
            try FileManager.default.createDirectory(at: previewRoot, withIntermediateDirectories: true)
        }

        func valueElement(_ text: String, in elements: [BarElement]) -> BarElement? {
            elements.first { element in
                element.enabled == true && (element.value == text || element.label == text)
                    && element.role != NSAccessibility.Role.button.rawValue
            } ?? elements.first { element in
                (element.value == text || element.label == text)
                    && element.role != NSAccessibility.Role.button.rawValue
            }
        }

        func assertAligned(_ values: [String], in window: NSWindow, label: String,
                           file: StaticString = #filePath, line: UInt = #line) throws {
            let elements = barElements(in: window)
            var found: [(String, CGFloat)] = []
            for text in values {
                let element = try XCTUnwrap(valueElement(text, in: elements), "\(label): missing '\(text)'", file: file, line: line)
                found.append((text, element.frame.minX))
            }
            guard let expected = found.first?.1 else { return }
            for (text, minX) in found {
                XCTAssertEqual(minX, expected, accuracy: 0.5,
                               "\(label): '\(text)' minX=\(minX) misaligned vs '\(found[0].0)' minX=\(expected)",
                               file: file, line: line)
            }
        }

        try await eachSnapshotBar("confirm-columns", layouts: [false, true]) { bar in
            let panel = bar.panel
            let model = panel.model
            panel.focusInput()
            let salt = ConsentGuard.newSalt()
            let cancel = bar.tr("bar.confirm.cancel")
            let scope = L10n.format("bar.confirm.scope_note", language: bar.language,
                                    String(Int(CommandPanelController.confirmTimeout)))

            func finderSnapshot(_ operation: ConsentOperation, detail: String?, label: String?, paths: [String], risky: Bool) -> ConsentSnapshot {
                ConsentSnapshot(
                    operation: operation,
                    operationDetail: detail,
                    rawOperationPayload: operation == .delete ? "key:command+delete" : "click",
                    target: ConsentTargetIdentity(
                        appName: "Finder", bundleID: "com.apple.finder", pid: 7,
                        windowTitle: bar.polish ? "Biurko" : "Desktop", windowIdentity: "w-finder",
                        elementRole: "AXImage", elementID: nil, elementLabel: label,
                        elementIdentifier: nil, elementIdentityKey: "e-finder"
                    ),
                    fields: paths.map {
                        ConsentField.make(kind: .file, label: "", rawValue: $0, isSensitive: false, isReadable: true, salt: salt)
                    },
                    salt: salt, isComplete: true, isRisky: risky, leavesWindowUnread: true
                )
            }

            @MainActor func export(_ name: String) throws {
                guard let previewRoot, bar.polish, bar.settings.hybridBar else { return }
                let report = panel.debugSnapshot(to: previewRoot.appendingPathComponent("\(name).png"))
                XCTAssertTrue(report.hasPrefix("window "), "\(name): \(report)")
            }

            let shortcutText = L10n.format("risk.consent.shortcut_key", language: bar.language, "⌘⌫")
            let quotedWindow = L10n.format("risk.consent.quoted", language: bar.language, bar.polish ? "Biurko" : "Desktop")
            let desktopDir = NSHomeDirectory().hasSuffix("/")
                ? NSHomeDirectory() + "Desktop"
                : NSHomeDirectory() + "/Desktop"
            let homeDesktop = "~/Desktop"

            // 1. Named click in Finder
            do {
                let prompt = ConsentGuard.prompt(for: finderSnapshot(.click, detail: nil, label: "test-hyperglide", paths: [], risky: false))
                let task = Task { @MainActor in await panel.agentConfirm(prompt.flatText, answer: .plain, prompt: prompt) }
                defer { panel.debugDeclineConfirmation(); task.cancel() }
                await waitForConfirmationLayout("\(bar.state)-click-named", panel: panel, window: bar.window, question: prompt.flatText)
                _ = await assertBarSettled("\(bar.state)-click-named", in: bar.window, [
                    visibleQuestion(prompt.title, in: bar.window),
                    inside("scope", scope, bar.window),
                    inside("cancel", cancel, bar.window),
                ])
                let quotedElement = L10n.format("risk.consent.quoted", language: bar.language, "test-hyperglide")
                try assertAligned([quotedElement, "Finder", quotedWindow], in: bar.window, label: "\(bar.state)-click-named")
                try export("klik-nazwany")
                panel.debugDeclineConfirmation()
                _ = await task.value
            }

            // 2. Unnamed click in Finder (keeps "element bez nazwy" row)
            do {
                let prompt = ConsentGuard.prompt(for: finderSnapshot(.click, detail: nil, label: nil, paths: [], risky: false))
                let unnamed = bar.tr("risk.consent.unnamed_element")
                let task = Task { @MainActor in await panel.agentConfirm(prompt.flatText, answer: .plain, prompt: prompt) }
                defer { panel.debugDeclineConfirmation(); task.cancel() }
                await waitForConfirmationLayout("\(bar.state)-click-unnamed", panel: panel, window: bar.window, question: prompt.flatText)
                _ = await assertBarSettled("\(bar.state)-click-unnamed", in: bar.window, [
                    visibleQuestion(prompt.title, in: bar.window),
                    visibleQuestion(unnamed, in: bar.window),
                    inside("cancel", cancel, bar.window),
                ])
                try assertAligned([unnamed, "Finder", quotedWindow], in: bar.window, label: "\(bar.state)-click-unnamed")
                try export("klik-bez-nazwy")
                panel.debugDeclineConfirmation()
                _ = await task.value
            }

            // 3. Delete 1 file in Finder
            do {
                let onePath = "\(desktopDir)/test-hyperglide"
                let detail = L10n.format("risk.consent.selected_items", language: bar.language, shortcutText, "1")
                let prompt = ConsentGuard.prompt(for: finderSnapshot(.delete, detail: detail, label: nil, paths: [onePath], risky: true))
                let expectedTitle = bar.polish ? "Przenieść „test-hyperglide” do Kosza?" : "Move “test-hyperglide” to Trash?"
                XCTAssertEqual(prompt.title, expectedTitle)
                let task = Task { @MainActor in await panel.agentConfirm(prompt.flatText, answer: .trash, prompt: prompt) }
                defer { panel.debugDeclineConfirmation(); task.cancel() }
                await waitForConfirmationLayout("\(bar.state)-delete-1", panel: panel, window: bar.window, question: prompt.flatText)
                _ = await assertBarSettled("\(bar.state)-delete-1", in: bar.window, [
                    visibleQuestion(expectedTitle, in: bar.window),
                    absentConfirmElement(bar.tr("risk.consent.unnamed_element")),
                    inside("scope", scope, bar.window),
                    inside("cancel", cancel, bar.window),
                    inside("delete", bar.tr("bar.confirm.delete"), bar.window),
                ])
                try assertAligned([homeDesktop, onePath, shortcutText, "Finder", quotedWindow],
                                  in: bar.window, label: "\(bar.state)-delete-1")
                try export("usuwanie-1-plik")
                panel.debugDeclineConfirmation()
                _ = await task.value
            }

            // 4. Delete 8 files in Finder (same folder)
            do {
                let paths = (0..<8).map { "\(desktopDir)/Zrzut ekranu 2026-12-24 o 13.0\($0).png" }
                let detail = L10n.format("risk.consent.selected_items", language: bar.language, shortcutText, "8")
                let prompt = ConsentGuard.prompt(for: finderSnapshot(.delete, detail: detail, label: nil, paths: paths, risky: true))
                let expectedTitle = bar.polish ? "Przenieść do Kosza 8 elementów?" : "Move 8 items to Trash?"
                XCTAssertEqual(prompt.title, expectedTitle)
                let task = Task { @MainActor in await panel.agentConfirm(prompt.flatText, answer: .trash, prompt: prompt) }
                defer { panel.debugDeclineConfirmation(); task.cancel() }
                await waitForConfirmationLayout("\(bar.state)-delete-8", panel: panel, window: bar.window, question: prompt.flatText)
                _ = await assertBarSettled("\(bar.state)-delete-8", in: bar.window, [
                    visibleQuestion(expectedTitle, in: bar.window),
                    absentConfirmElement(bar.tr("risk.consent.unnamed_element")),
                    visibleQuestion(homeDesktop, in: bar.window),
                    inside("scope", scope, bar.window),
                    inside("cancel", cancel, bar.window),
                    inside("delete", bar.tr("bar.confirm.delete"), bar.window),
                ])
                XCTAssertLessThanOrEqual(bar.window.frame.height, model.maxCardHeight + 1, "\(bar.state)-delete-8")
                try assertAligned([homeDesktop, paths[0], paths[7], shortcutText, "Finder", quotedWindow],
                                  in: bar.window, label: "\(bar.state)-delete-8")
                try export("usuwanie-8-plikow")
                panel.debugDeclineConfirmation()
                _ = await task.value
            }

            // 5. Delete 120 files in Finder (scrolls while title, folder, scope and buttons stay visible)
            do {
                let paths = (1...120).map { String(format: "\(desktopDir)/plik-%03d.png", $0) }
                let detail = L10n.format("risk.consent.selected_items", language: bar.language, shortcutText, "120")
                let prompt = ConsentGuard.prompt(for: finderSnapshot(.delete, detail: detail, label: nil, paths: paths, risky: true))
                let expectedTitle = bar.polish ? "Przenieść do Kosza 120 elementów?" : "Move 120 items to Trash?"
                XCTAssertEqual(prompt.title, expectedTitle)
                let task = Task { @MainActor in await panel.agentConfirm(prompt.flatText, answer: .trash, prompt: prompt) }
                defer { panel.debugDeclineConfirmation(); task.cancel() }
                await waitForConfirmationLayout("\(bar.state)-delete-120", panel: panel, window: bar.window, question: prompt.flatText)
                _ = await assertBarSettled("\(bar.state)-delete-120", in: bar.window, [
                    visibleQuestion(expectedTitle, in: bar.window),
                    visibleQuestion(homeDesktop, in: bar.window),
                    inside("scope", scope, bar.window),
                    inside("cancel", cancel, bar.window),
                    inside("delete", bar.tr("bar.confirm.delete"), bar.window),
                ])
                XCTAssertLessThanOrEqual(bar.window.frame.height, model.maxCardHeight + 1, "\(bar.state)-delete-120")
                XCTAssertFalse(model.confirmationAnswer.allowsReturn)
                panel.debugDeclineConfirmation()
                _ = await task.value
            }

            // 6. Chat message card preview + column alignment
            do {
                let prompt = ConsentGuard.prompt(for: try makeChatSendSnapshot(polish: bar.polish, longMessage: false))
                let send = bar.tr("bar.confirm.send")
                let task = Task { @MainActor in
                    await panel.agentConfirm(prompt.flatText, answer: ConsentAnswer(button: .send), prompt: prompt)
                }
                defer { panel.debugDeclineConfirmation(); task.cancel() }
                await waitForConfirmationLayout("\(bar.state)-chat-columns", panel: panel, window: bar.window, question: prompt.flatText)
                _ = await assertBarSettled("\(bar.state)-chat-columns", in: bar.window, [
                    visibleQuestion(prompt.title, in: bar.window),
                    inside("scope", scope, bar.window),
                    inside("cancel", cancel, bar.window),
                    inside("send", send, bar.window),
                ])
                let conv = L10n.format("risk.consent.quoted", language: bar.language, "Marta Lis")
                try assertAligned([conv, "app.slack.com", "Safari"],
                                  in: bar.window, label: "\(bar.state)-chat-columns")
                try export("wiadomosc-w-czacie")
                panel.debugDeclineConfirmation()
                _ = await task.value
            }

            // 7. Recording start preview (PL hybrid)
            if bar.polish && bar.settings.hybridBar && previewRoot != nil {
                let recQ = "Rozpocząć nagrywanie ekranu w Screen Studio?"
                let task = Task { @MainActor in await panel.agentConfirm(recQ, answer: ConsentAnswer(button: .record), prompt: nil, source: .app) }
                defer { panel.debugDeclineConfirmation(); task.cancel() }
                await waitForConfirmationLayout("\(bar.state)-record", panel: panel, window: bar.window, question: recQ)
                _ = await assertBarSettled("\(bar.state)-record", in: bar.window, [
                    visibleQuestion(recQ, in: bar.window),
                    inside("record", bar.tr("bar.confirm.record"), bar.window),
                ])
                try export("start-nagrywania")
                panel.debugDeclineConfirmation()
                _ = await task.value
            }

            // 8. Apple Speech card preview (PL hybrid)
            if bar.polish && bar.settings.hybridBar && previewRoot != nil {
                _ = try XCTUnwrap(panel.requestAppleSpeechConsent())
                _ = await assertBarSettled("\(bar.state)-speech-preview", in: bar.window, [
                    inside("title", bar.tr("speech.consent.title"), bar.window),
                    inside("allow", bar.tr("speech.consent.action.allow"), bar.window),
                ])
                try export("apple-speech")
                panel.cancelAppleSpeechConsent()
            }
        }
    }

    /// Measures real AX element frames on laid-out cards in PL and EN to guarantee equal within-group row gaps
    /// and equal group-to-group gaps — including wrapped 2-line values, warnings, and the private-in-capture notice.
    func testConfirmationCardSpacingIsUniformWithinAndBetweenGroups() async throws {
        func findText(_ needle: String, in elements: [BarElement]) -> BarElement? {
            elements.first { element in
                element.enabled == true
                    && element.role != NSAccessibility.Role.button.rawValue
                    && (element.value == needle || element.label == needle)
            } ?? elements.first { element in
                element.enabled == true
                    && element.role != NSAccessibility.Role.button.rawValue
                    && ((element.value?.contains(needle) == true) || (element.label?.contains(needle) == true))
            } ?? elements.first { element in
                element.role != NSAccessibility.Role.button.rawValue
                    && ((element.value?.contains(needle) == true) || (element.label?.contains(needle) == true))
            }
        }

        func assertUniformGaps(
            groups: [(items: [String], rowGap: CGFloat?)],
            in window: NSWindow,
            label: String,
            file: StaticString = #filePath,
            line: UInt = #line
        ) throws {
            let elements = barElements(in: window)
            var resolvedGroups: [[(String, NSRect)]] = []
            for group in groups where !group.items.isEmpty {
                var rows: [(String, NSRect)] = []
                for needle in group.items {
                    let el = try XCTUnwrap(findText(needle, in: elements), "\(label): missing '\(needle)'", file: file, line: line)
                    rows.append((needle, el.frame))
                }
                if rows.count >= 2 {
                    let measured = zip(rows, rows.dropFirst()).map { $1.1.minY - $0.1.maxY }
                    let expected = group.rowGap ?? measured[0]
                    for (idx, gap) in measured.enumerated() {
                        XCTAssertEqual(gap, expected, accuracy: 0.5,
                                       "\(label): uneven row gap \(gap) vs \(expected) between '\(rows[idx].0)' and '\(rows[idx + 1].0)'",
                                       file: file, line: line)
                    }
                }
                resolvedGroups.append(rows)
            }
            if resolvedGroups.count >= 3 {
                let between = zip(resolvedGroups, resolvedGroups.dropFirst()).map { prev, next in
                    next[0].1.minY - prev[prev.count - 1].1.maxY
                }
                let expected = between[0]
                for (idx, gap) in between.enumerated() {
                    XCTAssertEqual(gap, expected, accuracy: 0.5,
                                   "\(label): uneven group gap \(gap) vs \(expected) between group \(idx) and \(idx + 1)",
                                   file: file, line: line)
                }
            } else if resolvedGroups.count == 2 {
                let gap = resolvedGroups[1][0].1.minY - resolvedGroups[0][resolvedGroups[0].count - 1].1.maxY
                XCTAssertEqual(gap, 16, accuracy: 0.5, "\(label): unexpected group gap \(gap)", file: file, line: line)
            }
        }

        try await eachSnapshotBar("confirm-spacing", layouts: [true]) { bar in
            let panel = bar.panel
            panel.focusInput()
            let salt = ConsentGuard.newSalt()
            let shortcutText = L10n.format("risk.consent.shortcut_key", language: bar.language, "⌘⌫")
            let quotedWindow = L10n.format("risk.consent.quoted", language: bar.language, bar.polish ? "Biurko" : "Desktop")
            let desktopDir = NSHomeDirectory().hasSuffix("/") ? NSHomeDirectory() + "Desktop" : NSHomeDirectory() + "/Desktop"

            // 1. Named click (plain + private badge + warning)
            for (suffix, privateBadge, warn) in [("plain", false, false), ("private-warn", true, true)] {
                let warnText = warn ? (bar.polish ? "Tej operacji nie można cofnąć." : "This action cannot be undone.") : nil
                let snap = ConsentSnapshot(
                    operation: .click, operationDetail: nil, rawOperationPayload: "click",
                    target: ConsentTargetIdentity(
                        appName: "Finder", bundleID: "com.apple.finder", pid: 7,
                        windowTitle: bar.polish ? "Biurko" : "Desktop", windowIdentity: "w-finder",
                        elementRole: "AXImage", elementID: nil, elementLabel: "test-hyperglide",
                        elementIdentifier: nil, elementIdentityKey: "e-finder"
                    ),
                    fields: [], dialogWarning: warnText, salt: salt, isComplete: true, isRisky: warn, leavesWindowUnread: true
                )
                let prompt = ConsentGuard.prompt(for: snap)
                let task = Task { @MainActor in await panel.agentConfirm(prompt.flatText, answer: .plain, prompt: prompt) }
                defer { panel.debugDeclineConfirmation(); task.cancel() }
                await waitForConfirmationLayout("\(bar.state)-click-\(suffix)", panel: panel, window: bar.window, question: prompt.flatText)
                panel.model.confirmationPrivateInCapture = privateBadge
                _ = await assertBarSettled("\(bar.state)-click-\(suffix)", in: bar.window, [
                    visibleQuestion(prompt.title, in: bar.window),
                ])
                var groups: [(items: [String], rowGap: CGFloat?)] = []
                if let warnText { groups.append(([warnText], 8)) }
                groups.append(([L10n.format("risk.consent.quoted", language: bar.language, "test-hyperglide"), "Finder"], 8))
                groups.append(([quotedWindow], 8))
                try assertUniformGaps(groups: groups, in: bar.window, label: "\(bar.state)-click-\(suffix)")
                panel.debugDeclineConfirmation()
                _ = await task.value
            }

            // 2. Delete 1 file in Finder
            do {
                let onePath = "\(desktopDir)/test-hyperglide"
                let snap = ConsentSnapshot(
                    operation: .delete,
                    operationDetail: L10n.format("risk.consent.selected_items", language: bar.language, shortcutText, "1"),
                    rawOperationPayload: "key:command+delete",
                    target: ConsentTargetIdentity(
                        appName: "Finder", bundleID: "com.apple.finder", pid: 7,
                        windowTitle: bar.polish ? "Biurko" : "Desktop", windowIdentity: "w-finder",
                        elementRole: "AXImage", elementID: nil, elementLabel: nil, elementIdentityKey: "e-finder"
                    ),
                    fields: [ConsentField.make(kind: .file, label: "", rawValue: onePath, isSensitive: false, isReadable: true, salt: salt)],
                    salt: salt, isComplete: true, isRisky: true, leavesWindowUnread: true
                )
                let prompt = ConsentGuard.prompt(for: snap)
                let task = Task { @MainActor in await panel.agentConfirm(prompt.flatText, answer: .trash, prompt: prompt) }
                defer { panel.debugDeclineConfirmation(); task.cancel() }
                await waitForConfirmationLayout("\(bar.state)-del-1-gap", panel: panel, window: bar.window, question: prompt.flatText)
                _ = await assertBarSettled("\(bar.state)-del-1-gap", in: bar.window, [visibleQuestion(prompt.title, in: bar.window)])
                try assertUniformGaps(
                    groups: [
                        ([onePath], nil),
                        ([shortcutText, "Finder", quotedWindow], 8),
                    ],
                    in: bar.window, label: "\(bar.state)-del-1-gap"
                )
                panel.debugDeclineConfirmation()
                _ = await task.value
            }

            // 3. Delete 8 files in Finder (all 8 files equal 6 pt gap, technical rows equal 8 pt gap)
            do {
                let paths = (0..<8).map { "\(desktopDir)/Zrzut ekranu 2026-12-24 o 13.0\($0).png" }
                let snap = ConsentSnapshot(
                    operation: .delete,
                    operationDetail: L10n.format("risk.consent.selected_items", language: bar.language, shortcutText, "8"),
                    rawOperationPayload: "key:command+delete",
                    target: ConsentTargetIdentity(
                        appName: "Finder", bundleID: "com.apple.finder", pid: 7,
                        windowTitle: bar.polish ? "Biurko" : "Desktop", windowIdentity: "w-finder",
                        elementRole: "AXImage", elementID: nil, elementLabel: nil, elementIdentityKey: "e-finder"
                    ),
                    fields: paths.map { ConsentField.make(kind: .file, label: "", rawValue: $0, isSensitive: false, isReadable: true, salt: salt) },
                    salt: salt, isComplete: true, isRisky: true, leavesWindowUnread: true
                )
                let prompt = ConsentGuard.prompt(for: snap)
                let task = Task { @MainActor in await panel.agentConfirm(prompt.flatText, answer: .trash, prompt: prompt) }
                defer { panel.debugDeclineConfirmation(); task.cancel() }
                await waitForConfirmationLayout("\(bar.state)-del-8-gap", panel: panel, window: bar.window, question: prompt.flatText)
                _ = await assertBarSettled("\(bar.state)-del-8-gap", in: bar.window, [visibleQuestion(prompt.title, in: bar.window)])
                try assertUniformGaps(
                    groups: [
                        (paths, 6),
                        ([shortcutText, "Finder", quotedWindow], 8),
                    ],
                    in: bar.window, label: "\(bar.state)-del-8-gap"
                )
                let elems = barElements(in: bar.window)
                let folderEl = try XCTUnwrap(findText("~/Desktop", in: elems))
                let firstFileEl = try XCTUnwrap(findText(paths[0], in: elems))
                XCTAssertEqual(firstFileEl.frame.minY - folderEl.frame.maxY, 8, accuracy: 0.5, "\(bar.state)-del-8-gap: folder→list gap")
                panel.debugDeclineConfirmation()
                _ = await task.value
            }

            // 4. Chat message with incomplete warning + private badge
            do {
                let prompt = ConsentGuard.prompt(for: try makeChatSendSnapshot(polish: bar.polish, longMessage: false))
                let task = Task { @MainActor in await panel.agentConfirm(prompt.flatText, answer: ConsentAnswer(button: .send), prompt: prompt) }
                defer { panel.debugDeclineConfirmation(); task.cancel() }
                await waitForConfirmationLayout("\(bar.state)-chat-gap", panel: panel, window: bar.window, question: prompt.flatText)
                panel.model.confirmationPrivateInCapture = true
                _ = await assertBarSettled("\(bar.state)-chat-gap", in: bar.window, [visibleQuestion(prompt.title, in: bar.window)])
                let warn = bar.tr("risk.consent.line.incomplete")
                let conv = L10n.format("risk.consent.quoted", language: bar.language, "Marta Lis")
                let detail = L10n.format("risk.consent.shortcut_key", "return")
                let elem = L10n.format("risk.consent.quoted", language: bar.language, bar.polish ? "Napisz do Marty Lis" : "Message Marta Lis")
                let win = L10n.format("risk.consent.quoted", language: bar.language, "Marta Lis - Studio Brzoza - Slack")
                try assertUniformGaps(
                    groups: [
                        ([warn], 8),
                        ([conv, "app.slack.com", "Safari"], 8),
                        ([bar.tr("risk.consent.field.content"), bar.polish ? "Cześć, Marto." : "Hi Marta."], 8),
                        ([detail, elem, win], 8),
                    ],
                    in: bar.window, label: "\(bar.state)-chat-gap"
                )
                panel.debugDeclineConfirmation()
                _ = await task.value
            }

            // 5. Send with recipients (including a 2-line wrapped recipient value!)
            do {
                let wrappedRecipient = "katarzyna.wisniewska-kowalska@bardzo-dluga-domena-projektowa.example.test"
                let shortRecipient = "anna.nowak@example.test"
                let subject = bar.polish ? "Kosztorys wdrożenia strony" : "Website rollout estimate"
                let mailTarget = ConsentTargetIdentity(
                    appName: "Mail", bundleID: "com.apple.mail", pid: 80,
                    windowTitle: bar.polish ? "Nowa wiadomość" : "New Message", windowIdentity: "w-mail",
                    elementRole: "AXButton", elementID: 1, elementLabel: bar.polish ? "Wyślij" : "Send",
                    elementIdentityKey: "e-mail"
                )
                let snap = ConsentSnapshot(
                    operation: .send, operationDetail: bar.polish ? "Wyślij e-mail" : "Send email",
                    rawOperationPayload: "send", target: mailTarget,
                    fields: [
                        ConsentField.make(kind: .recipient, label: "", rawValue: wrappedRecipient, isSensitive: false, isReadable: true, salt: salt),
                        ConsentField.make(kind: .recipient, label: "", rawValue: shortRecipient, isSensitive: false, isReadable: true, salt: salt),
                        ConsentField.make(kind: .subject, label: "", rawValue: subject, isSensitive: false, isReadable: true, salt: salt),
                    ],
                    dialogWarning: bar.polish ? "Wiadomości nie będzie można cofnąć." : "This message cannot be recalled.",
                    salt: salt, isComplete: true, isRisky: true
                )
                let prompt = ConsentGuard.prompt(for: snap)
                let task = Task { @MainActor in await panel.agentConfirm(prompt.flatText, answer: ConsentAnswer(button: .send), prompt: prompt) }
                defer { panel.debugDeclineConfirmation(); task.cancel() }
                await waitForConfirmationLayout("\(bar.state)-recipients-gap", panel: panel, window: bar.window, question: prompt.flatText)
                _ = await assertBarSettled("\(bar.state)-recipients-gap", in: bar.window, [visibleQuestion(prompt.title, in: bar.window)])
                let elems = barElements(in: bar.window)
                let wrappedEl = try XCTUnwrap(findText(wrappedRecipient, in: elems))
                XCTAssertGreaterThan(wrappedEl.frame.height, 24, "\(bar.state)-recipients-gap: expected 2-line wrap")
                let warn = bar.tr("risk.consent.line.warning").replacingOccurrences(of: "%@", with: bar.polish ? "Wiadomości nie będzie można cofnąć." : "This message cannot be recalled.")
                try assertUniformGaps(
                    groups: [
                        ([warn], 8),
                        ([bar.polish ? "Wyślij e-mail" : "Send email", L10n.format("risk.consent.quoted", language: bar.language, bar.polish ? "Wyślij" : "Send"), "Mail"], 8),
                        ([wrappedRecipient, shortRecipient, subject], 8),
                        ([L10n.format("risk.consent.quoted", language: bar.language, bar.polish ? "Nowa wiadomość" : "New Message")], 8),
                    ],
                    in: bar.window, label: "\(bar.state)-recipients-gap"
                )
                panel.debugDeclineConfirmation()
                _ = await task.value
            }
        }
    }
}
