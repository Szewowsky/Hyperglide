import AppKit
import GlideTestSupport
import SwiftUI
import XCTest
@testable import GlideCore
@testable import Glide

/// What the confirmation card has to show whoever wrote the texts in it: rendered card parity, the `.confirming` phase,
/// hostile labels and low screens.
extension CommandBarComposerSnapshotTests {

    private func waitForAuditConfirm(_ label: String, panel: CommandPanelController, window: NSWindow,
                                     question: String, file: StaticString = #filePath, line: UInt = #line) async {
        await waitForBar("\(label): confirm layout settled", file: file, line: line) {
            panel.model.confirmationID != nil
                && panel.model.confirmation == question
                && panel.model.surface == .confirming
                && window.frame.height > CommandPanelView.rowHeight
                && panel.debugLayoutSettled
        }
        window.contentView?.layoutSubtreeIfNeeded()
    }

    private func auditElement(containing substring: String, in elements: [BarElement]) -> BarElement? {
        // Prefer enabled elements (skip disabled AX twin of selectable Text).
        elements.first { el in
            el.enabled == true && ((el.value ?? "").contains(substring) || (el.label ?? "").contains(substring))
        } ?? elements.first { el in
            (el.value ?? "").contains(substring) || (el.label ?? "").contains(substring)
        }
    }

    /// Distance from top of window content view (barElements uses flipped top-left coordinates: smaller minY = closer to top).
    private func topDistance(_ element: BarElement, in window: NSWindow) -> CGFloat {
        element.frame.minY
    }

    private func visibleInsideScrollClip(_ element: BarElement?, in window: NSWindow,
                                         aboveFooter footer: BarElement?) -> Bool {
        guard let element, let bounds = window.contentView?.bounds else { return false }
        guard element.frame.width > 0 && element.frame.height > 0 else { return false }
        guard bounds.insetBy(dx: -1, dy: -1).contains(element.frame) else { return false }
        if let footer {
            // In flipped top-left coordinates, strictly above footer means maxY <= footer.minY + 2.
            return element.frame.maxY <= footer.frame.minY + 2
        }
        return true
    }

    // MARK: Target (URL, element, app) stays visible BEFORE page content without scrolling

    func testAuditB1TargetStaysVisibleAboveLongPageContentWithoutScrolling() async throws {
        try await eachSnapshotBar("audit-b1", layouts: [false]) { bar in
            let panel = bar.panel
            let salt = ConsentGuard.newSalt()
            let longComment = String(repeating: "Zwykły tekst strony, który nic nie znaczy. ", count: 22)
            let commentField = ConsentField.make(kind: .content, label: "Komentarz", rawValue: longComment,
                                                 isSensitive: false, isReadable: true, salt: salt)
            let scope = L10n.format("bar.confirm.scope_note", language: bar.language,
                                    String(Int(CommandPanelController.confirmTimeout)))

            // Case 1: Open URL with huge comment field on page.
            do {
                let target = ConsentTargetIdentity(appName: "Safari", bundleID: "com.apple.Safari", pid: 70,
                                                   windowTitle: "Forum", windowIdentity: "w1")
                let urlDetail = L10n.format("risk.consent.open_current_tab", "https://evil.example/pay")
                let snap = ConsentSnapshot(operation: .open, operationDetail: urlDetail, rawOperationPayload: "open",
                                           target: target, fields: [commentField], salt: salt, isComplete: true, isRisky: true)
                let prompt = ConsentGuard.prompt(for: snap)
                let task = Task { @MainActor in await panel.agentConfirm(prompt.flatText, answer: .open, prompt: prompt) }
                defer { panel.debugDeclineConfirmation(); task.cancel() }
                await waitForAuditConfirm("\(bar.state)-open", panel: panel, window: bar.window, question: prompt.flatText)
                _ = await assertBarSettled("\(bar.state)-open", in: bar.window, [inside("scope", scope, bar.window)])

                let elems = barElements(in: bar.window)
                let footerEl = try XCTUnwrap(auditElement(containing: scope, in: elems))
                let urlEl = try XCTUnwrap(auditElement(containing: "https://evil.example/pay", in: elems), "URL target missing")
                let commentEl = try XCTUnwrap(auditElement(containing: "Zwykły tekst strony", in: elems), "comment missing")
                XCTAssertTrue(visibleInsideScrollClip(urlEl, in: bar.window, aboveFooter: footerEl),
                              "\(bar.state)-open: URL must be visible without scrolling (frame=\(urlEl.frame), footer=\(footerEl.frame))")
                XCTAssertLessThan(topDistance(urlEl, in: bar.window), topDistance(commentEl, in: bar.window),
                                  "\(bar.state)-open: URL target must appear above page comment")
                panel.debugDeclineConfirmation()
                _ = await task.value
            }

            // Case 2: Click "Usuń konto" with huge comment field on page.
            do {
                let target = ConsentTargetIdentity(appName: "Safari", bundleID: "com.apple.Safari", pid: 70,
                                                   windowTitle: "Konto", windowIdentity: "w2",
                                                   elementRole: "AXButton", elementID: 4, elementLabel: "Usuń konto",
                                                   elementIdentityKey: "e4")
                let snap = ConsentSnapshot(operation: .delete, operationDetail: nil, rawOperationPayload: "click",
                                           target: target, fields: [commentField], salt: salt, isComplete: true, isRisky: true)
                let prompt = ConsentGuard.prompt(for: snap)
                let task = Task { @MainActor in await panel.agentConfirm(prompt.flatText, answer: .trash, prompt: prompt) }
                defer { panel.debugDeclineConfirmation(); task.cancel() }
                await waitForAuditConfirm("\(bar.state)-click", panel: panel, window: bar.window, question: prompt.flatText)
                _ = await assertBarSettled("\(bar.state)-click", in: bar.window, [inside("scope", scope, bar.window)])

                let elems = barElements(in: bar.window)
                let footerEl = try XCTUnwrap(auditElement(containing: scope, in: elems))
                let elementEl = try XCTUnwrap(auditElement(containing: "Usuń konto", in: elems), "element target missing")
                let commentEl = try XCTUnwrap(auditElement(containing: "Zwykły tekst strony", in: elems), "comment missing")
                XCTAssertTrue(visibleInsideScrollClip(elementEl, in: bar.window, aboveFooter: footerEl),
                              "\(bar.state)-click: clicked element must be visible without scrolling (frame=\(elementEl.frame), footer=\(footerEl.frame))")
                XCTAssertLessThan(topDistance(elementEl, in: bar.window), topDistance(commentEl, in: bar.window),
                                  "\(bar.state)-click: element target must appear above page comment")
                panel.debugDeclineConfirmation()
                _ = await task.value
            }
        }
    }

    // MARK: Stop (while busy / .confirming) and Minimize return to header row

    func testAuditW1ConfirmingCardShowsStopWhenBusyAndMinimizeAlways() async throws {
        try await eachSnapshotBar("audit-w1", layouts: [false]) { bar in
            let panel = bar.panel
            let stopLabel = bar.tr("bar.stop.a11y")
            let minLabel = bar.tr("bar.minimize.a11y")

            panel.agentPhaseChanged(.confirming)
            let q = bar.polish ? "Zatwierdzić kliknięcie przycisku z bardzo długim opisem czynności na tej stronie?" : "Approve clicking the button with a very long action description on this page?"
            let task = Task { @MainActor in await panel.agentConfirm(q, answer: .plain) }
            defer { panel.debugDeclineConfirmation(); task.cancel() }
            await waitForAuditConfirm("\(bar.state)-w1", panel: panel, window: bar.window, question: q)

            let ok = await assertBarSettled("\(bar.state)-w1-busy", in: bar.window, [
                inside("stop", stopLabel, bar.window),
                inside("minimize", minLabel, bar.window),
                inside("cancel", bar.tr("bar.confirm.cancel"), bar.window),
            ])
            XCTAssertTrue(ok, "\(bar.state): Stop and Minimize must be visible on .confirming card")

            // Pressing Stop declines confirmation and requests task stop.
            panel.model.onStop()
            let approved = await task.value
            XCTAssertFalse(approved)
            XCTAssertEqual(bar.delegate.stops, 1)
            panel.agentPhaseChanged(.idle)

            // Apple Speech card has Minimize and no Stop when idle.
            _ = try XCTUnwrap(panel.requestAppleSpeechConsent())
            let speechOK = await assertBarSettled("\(bar.state)-w1-speech", in: bar.window, [
                inside("minimize", minLabel, bar.window),
            ])
            XCTAssertTrue(speechOK, "\(bar.state): Apple Speech card must show Minimize")
            panel.cancelAppleSpeechConsent()
        }
    }

    // MARK: Warning sits right under question, before recipient, never scrolled away

    func testAuditW2WarningStaysAboveLongRecipientListWithoutScrolling() async throws {
        try await eachSnapshotBar("audit-w2", layouts: [false]) { bar in
            let panel = bar.panel
            let salt = ConsentGuard.newSalt()
            let recipients = (1...14).map { idx in
                ConsentField.make(kind: .recipient, label: "Do", rawValue: "osoba\(idx)@example.test",
                                  isSensitive: false, isReadable: true, salt: salt)
            }
            let target = ConsentTargetIdentity(appName: "Mail", bundleID: "com.apple.mail", pid: 80,
                                               windowTitle: "Wiadomość", windowIdentity: "w1",
                                               elementRole: "AXButton", elementID: 1, elementLabel: "Wyślij",
                                               elementIdentityKey: "e1")
            let warningText = bar.polish ? "Tej operacji nie można cofnąć." : "This action cannot be undone."
            let snap = ConsentSnapshot(operation: .send, operationDetail: nil, rawOperationPayload: "send",
                                       target: target, fields: recipients, dialogWarning: warningText,
                                       salt: salt, isComplete: true, isRisky: true)
            let prompt = ConsentGuard.prompt(for: snap)
            let scope = L10n.format("bar.confirm.scope_note", language: bar.language,
                                    String(Int(CommandPanelController.confirmTimeout)))

            let task = Task { @MainActor in await panel.agentConfirm(prompt.flatText, answer: ConsentAnswer(button: .send), prompt: prompt) }
            defer { panel.debugDeclineConfirmation(); task.cancel() }
            await waitForAuditConfirm("\(bar.state)-w2", panel: panel, window: bar.window, question: prompt.flatText)
            _ = await assertBarSettled("\(bar.state)-w2", in: bar.window, [inside("scope", scope, bar.window)])

            let elems = barElements(in: bar.window)
            let footerEl = try XCTUnwrap(auditElement(containing: scope, in: elems))
            let warnEl = try XCTUnwrap(auditElement(containing: warningText, in: elems), "warning missing")
            let firstRecip = try XCTUnwrap(auditElement(containing: "osoba1@example.test", in: elems), "first recipient missing")
            XCTAssertTrue(visibleInsideScrollClip(warnEl, in: bar.window, aboveFooter: footerEl),
                          "\(bar.state)-w2: warning must remain visible without scrolling (warn=\(warnEl.frame), footer=\(footerEl.frame))")
            XCTAssertLessThan(topDistance(warnEl, in: bar.window), topDistance(firstRecip, in: bar.window),
                              "\(bar.state)-w2: warning must appear BEFORE recipient list")
            panel.debugDeclineConfirmation()
            _ = await task.value
        }
    }

    // MARK: Technical details and site/app in separate rows, no dot-joining third-party values

    func testAuditW3TechnicalDetailsAndSiteAppRenderInSeparateRowsWithoutDotJoining() async throws {
        try await eachSnapshotBar("audit-w3", layouts: [false]) { bar in
            let panel = bar.panel
            let salt = ConsentGuard.newSalt()
            let url = try XCTUnwrap(URL(string: "https://app.slack.com/client/T1/C1"))
            let chat = try XCTUnwrap(ConsentChatPage(urls: [url], isMessageField: true, labels: ["Napisz"], heading: "Marta Lis", salt: salt))
            let spoofDetail = "“X” · Element: “Anuluj”"
            let target = ConsentTargetIdentity(appName: "Safari", bundleID: "com.apple.Safari", pid: 81,
                                               windowTitle: "Sklep", windowIdentity: "w1",
                                               elementRole: "AXButton", elementID: 2, elementLabel: "Usuń konto",
                                               elementIdentityKey: "e2")
            let snap = ConsentSnapshot(operation: .send, operationDetail: spoofDetail, rawOperationPayload: "key",
                                       target: target, fields: [
                                           ConsentField.make(kind: .content, label: "", rawValue: "Hej", isSensitive: false, isReadable: true, salt: salt)
                                       ], salt: salt, isComplete: true, isRisky: true, chatPage: chat)
            let prompt = ConsentGuard.prompt(for: snap)

            let task = Task { @MainActor in await panel.agentConfirm(prompt.flatText, answer: ConsentAnswer(button: .send), prompt: prompt) }
            defer { panel.debugDeclineConfirmation(); task.cancel() }
            await waitForAuditConfirm("\(bar.state)-w3", panel: panel, window: bar.window, question: prompt.flatText)
            _ = await assertBarSettled("\(bar.state)-w3", in: bar.window, [inside("cancel", bar.tr("bar.confirm.cancel"), bar.window)])

            let elems = barElements(in: bar.window)
            // Must NOT join site and app with middle dot, and must NOT join detail and element with middle dot.
            XCTAssertNil(elems.first { ($0.value ?? "").contains("app.slack.com · Safari") || ($0.label ?? "").contains("app.slack.com · Safari") },
                         "\(bar.state)-w3: site and app must not be dot-joined")
            XCTAssertNil(elems.first { ($0.value ?? "").contains("\(spoofDetail)  ·  ") },
                         "\(bar.state)-w3: detail and element must not be dot-joined")

            let detailEl = try XCTUnwrap(auditElement(containing: spoofDetail, in: elems))
            let elementEl = try XCTUnwrap(auditElement(containing: "Usuń konto", in: elems))
            XCTAssertGreaterThan(abs(detailEl.frame.midY - elementEl.frame.midY), 8,
                                 "\(bar.state)-w3: detail and element must sit on separate rows")
            let siteEl = try XCTUnwrap(auditElement(containing: "app.slack.com", in: elems))
            let appEl = try XCTUnwrap(auditElement(containing: "Safari", in: elems))
            XCTAssertGreaterThan(abs(siteEl.frame.midY - appEl.frame.midY), 8,
                                 "\(bar.state)-w3: site and app must sit on separate rows")

            panel.debugDeclineConfirmation()
            _ = await task.value
        }
    }

    // MARK: Without prior keyboard focus: refusal text omits Return, and too-soon click shifts nothing

    func testAuditW5AndW6RefusedClickWithoutPriorKeyboardFocusOmitsReturnAndShiftsNothing() async throws {
        try await eachSnapshotBar("audit-w5-w6", layouts: [false]) { bar in
            let panel = bar.panel
            let model = panel.model
            // Deliberately start WITHOUT keyboard focus in the panel!
            panel.resignKeyFocus()
            XCTAssertFalse(model.panelIsKey, bar.state)

            let prompt = ConsentGuard.prompt(for: try makeChatSendSnapshot(polish: bar.polish, longMessage: false))
            let send = bar.tr("bar.confirm.send")
            let cancel = bar.tr("bar.confirm.cancel")
            let scope = L10n.format("bar.confirm.scope_note", language: bar.language,
                                    String(Int(CommandPanelController.confirmTimeout)))

            let prevUptime = panel.uptime
            let baseTime = ProcessInfo.processInfo.systemUptime
            var fakeNow = baseTime
            panel.uptime = { fakeNow }
            defer { panel.uptime = prevUptime }

            let task = Task { @MainActor in
                await panel.agentConfirm(prompt.flatText, answer: ConsentAnswer(button: .send, allowsReturn: true), prompt: prompt)
            }
            defer { panel.debugDeclineConfirmation(); task.cancel() }
            await waitForAuditConfirm("\(bar.state)-w6", panel: panel, window: bar.window, question: prompt.flatText)

            let beforeSettled = await assertBarSettled("\(bar.state)-w6-before", in: bar.window, [
                inside("scope", scope, bar.window),
                inside("cancel", cancel, bar.window),
                inside("send", send, bar.window),
            ])
            XCTAssertTrue(beforeSettled)
            XCTAssertFalse(model.panelIsKey, "\(bar.state): card must not grab keyboard")

            let beforeElems = barElements(in: bar.window)
            let beforeWinHeight = bar.window.frame.height
            let beforeHeading = try XCTUnwrap(auditElement(containing: prompt.title, in: beforeElems)).frame
            let beforeScope = try XCTUnwrap(auditElement(containing: scope, in: beforeElems)).frame
            let beforeCancel = try XCTUnwrap(readableElement(cancel, in: beforeElems)).frame
            let beforeSend = try XCTUnwrap(readableElement(send, in: beforeElems)).frame

            // Real early click (+0.1 s, < 0.4 s cooldown) while panel does NOT have keyboard focus
            // triggers refusal through the live controller gate and must NOT mention Return.
            let confirmID = try XCTUnwrap(model.confirmationID)
            let prevEvent = panel.currentInputEvent
            fakeNow = baseTime + 0.1
            let earlyClick = NSEvent.mouseEvent(with: .leftMouseUp, location: .zero, modifierFlags: [],
                                                timestamp: fakeNow, windowNumber: 0, context: nil,
                                                eventNumber: 0, clickCount: 1, pressure: 0)
            panel.currentInputEvent = { earlyClick }
            model.onConfirmAnswer(confirmID, true)
            panel.currentInputEvent = prevEvent
            XCTAssertTrue(model.confirmationAttemptRefused, "\(bar.state)-w5: early real click must trigger refusal")
            let clickOnlyNote = bar.polish
                ? "Nie zatwierdzono. Kliknij „\(send)” jeszcze raz."
                : "Not approved. Click “\(send)” again."
            let afterNoKey = await assertBarSettled("\(bar.state)-w5-nokey", in: bar.window, [
                inside("click-only note", clickOnlyNote, bar.window),
                inside("cancel", cancel, bar.window),
                inside("send", send, bar.window),
            ])
            XCTAssertTrue(afterNoKey, "\(bar.state)-w5: without keyboard, refusal must say '\(clickOnlyNote)'")
            XCTAssertNil(auditElement(containing: "Return", in: barElements(in: bar.window)),
                         "\(bar.state)-w5: refusal without keyboard must not mention Return")

            // Clicking the panel also makes it key (`panelIsKey: false -> true`). Nothing may shift (height, x, OR y)!
            panel.focusInput()
            XCTAssertTrue(model.panelIsKey)
            let returnNote = L10n.format("bar.confirm.attempt_refused", language: bar.language, send)
            let afterKey = await assertBarSettled("\(bar.state)-w6-after-key", in: bar.window, [
                inside("return note", returnNote, bar.window),
                inside("cancel", cancel, bar.window),
                inside("send", send, bar.window),
            ])
            XCTAssertTrue(afterKey)
            let afterElems = barElements(in: bar.window)
            XCTAssertEqual(bar.window.frame.height, beforeWinHeight, accuracy: 0.5, "\(bar.state)-w6: window height shifted on focus")
            let afterHeading = try XCTUnwrap(auditElement(containing: prompt.title, in: afterElems)).frame
            let afterScope = try XCTUnwrap(auditElement(containing: scope, in: afterElems)).frame
            let afterCancel = try XCTUnwrap(readableElement(cancel, in: afterElems)).frame
            let afterSend = try XCTUnwrap(readableElement(send, in: afterElems)).frame
            XCTAssertEqual(afterHeading.minY, beforeHeading.minY, accuracy: 0.5, "\(bar.state)-w6: heading y shifted")
            XCTAssertEqual(afterScope.minY, beforeScope.minY, accuracy: 0.5, "\(bar.state)-w6: scope y shifted")
            XCTAssertEqual(afterCancel.minX, beforeCancel.minX, accuracy: 0.5, "\(bar.state)-w6: Cancel x shifted")
            XCTAssertEqual(afterCancel.minY, beforeCancel.minY, accuracy: 0.5, "\(bar.state)-w6: Cancel y shifted")
            XCTAssertEqual(afterSend.minX, beforeSend.minX, accuracy: 0.5, "\(bar.state)-w6: Send x shifted")
            XCTAssertEqual(afterSend.minY, beforeSend.minY, accuracy: 0.5, "\(bar.state)-w6: Send y shifted")

            panel.debugDeclineConfirmation()
            _ = await task.value
        }
    }

    // MARK: Unstructured AI question shows "Pytanie od AI" / "Question from the AI"; verified prompt does not

    func testAuditW7ModelQuestionShowsAICaptionWhileVerifiedPromptDoesNot() async throws {
        try await eachSnapshotBar("audit-w7", layouts: [false]) { bar in
            let panel = bar.panel
            let aiCaption = bar.polish ? "Pytanie od AI" : "Question from the AI"

            // 1. Model question (source == .model) MUST show the AI caption.
            let modelQ = bar.polish ? "Zatwierdzić kliknięcie?" : "Approve click?"
            do {
                let task = Task { @MainActor in await panel.agentConfirm(modelQ, answer: .plain, prompt: nil, source: .model) }
                defer { panel.debugDeclineConfirmation(); task.cancel() }
                await waitForAuditConfirm("\(bar.state)-w7-ai", panel: panel, window: bar.window, question: modelQ)
                let ok = await assertBarSettled("\(bar.state)-w7-ai", in: bar.window, [
                    inside("ai caption", aiCaption, bar.window),
                ])
                XCTAssertTrue(ok, "\(bar.state)-w7: model question must display '\(aiCaption)'")
                panel.debugDeclineConfirmation()
                _ = await task.value
            }

            // 1b. Unstructured app question (source == .app) MUST NOT show the AI caption.
            do {
                let appQ = bar.polish ? "Wkleić notatkę z Półki?" : "Paste note from Shelf?"
                let task = Task { @MainActor in await panel.agentConfirm(appQ, answer: .plain, prompt: nil, source: .app) }
                defer { panel.debugDeclineConfirmation(); task.cancel() }
                await waitForAuditConfirm("\(bar.state)-w7-app-unstructured", panel: panel, window: bar.window, question: appQ)
                let ok = await assertBarSettled("\(bar.state)-w7-app-unstructured", in: bar.window, [
                    inside("cancel", bar.tr("bar.confirm.cancel"), bar.window),
                ])
                XCTAssertTrue(ok)
                XCTAssertNil(auditElement(containing: aiCaption, in: barElements(in: bar.window)),
                             "\(bar.state)-w7: app question without structure must not display '\(aiCaption)'")
                panel.debugDeclineConfirmation()
                _ = await task.value
            }

            // 2. App-verified structured prompt MUST NOT show the AI caption.
            do {
                let prompt = ConsentGuard.prompt(for: try makeChatSendSnapshot(polish: bar.polish, longMessage: false))
                let task = Task { @MainActor in await panel.agentConfirm(prompt.flatText, answer: ConsentAnswer(button: .send), prompt: prompt) }
                defer { panel.debugDeclineConfirmation(); task.cancel() }
                await waitForAuditConfirm("\(bar.state)-w7-app", panel: panel, window: bar.window, question: prompt.flatText)
                let ok = await assertBarSettled("\(bar.state)-w7-app", in: bar.window, [
                    inside("cancel", bar.tr("bar.confirm.cancel"), bar.window),
                ])
                XCTAssertTrue(ok)
                XCTAssertNil(auditElement(containing: aiCaption, in: barElements(in: bar.window)),
                             "\(bar.state)-w7: verified prompt must not display '\(aiCaption)'")
                panel.debugDeclineConfirmation()
                _ = await task.value
            }
        }
    }

    // MARK: Rendered card parity for every snapshot kind, hostile labels, low screen height

    func testAuditRenderedCardContainsEveryFlatTextItemAndFitsLowScreen() async throws {
        try await eachSnapshotBar("audit-parity", layouts: [false]) { bar in
            let panel = bar.panel
            let salt = ConsentGuard.newSalt()

            // Rich snapshot covering recipient, amount, subject, content, file, other, dialogWarning, note, detail, app, window, element.
            let target = ConsentTargetIdentity(appName: "Mail", bundleID: "com.apple.mail", pid: 90,
                                               windowTitle: "Przelew", windowIdentity: "w9",
                                               elementRole: "AXButton", elementID: 5, elementLabel: "Zapłać",
                                               elementIdentityKey: "e5")
            let fields = [
                ConsentField.make(kind: .recipient, label: "Do", rawValue: "anna@example.test", isSensitive: false, isReadable: true, salt: salt),
                ConsentField.make(kind: .amount, label: "Kwota", rawValue: "499,00 PLN", isSensitive: false, isReadable: true, salt: salt),
                ConsentField.make(kind: .subject, label: "Temat", rawValue: "Faktura 12", isSensitive: false, isReadable: true, salt: salt),
                ConsentField.make(kind: .content, label: "", rawValue: "Załączam potwierdzenie.", isSensitive: false, isReadable: true, salt: salt),
                ConsentField.make(kind: .file, label: "", rawValue: "FV-12.pdf", isSensitive: false, isReadable: true, salt: salt),
                ConsentField.make(kind: .other, label: "Uwagi", rawValue: "Pilne", isSensitive: false, isReadable: true, salt: salt),
            ]
            let snap = ConsentSnapshot(operation: .pay, operationDetail: "Przelew natychmiastowy", rawOperationPayload: "pay",
                                       target: target, fields: fields, dialogWarning: "Płatność jest natychmiastowa.",
                                       salt: salt, isComplete: true, isRisky: true, notes: ["Notatka techniczna 123"])
            let prompt = ConsentGuard.prompt(for: snap)

            do {
                let task = Task { @MainActor in await panel.agentConfirm(prompt.flatText, answer: ConsentAnswer(button: .pay, allowsReturn: false), prompt: prompt) }
                defer { panel.debugDeclineConfirmation(); task.cancel() }
                await waitForAuditConfirm("\(bar.state)-parity", panel: panel, window: bar.window, question: prompt.flatText)
                _ = await assertBarSettled("\(bar.state)-parity", in: bar.window, [inside("cancel", bar.tr("bar.confirm.cancel"), bar.window)])

                let elems = barElements(in: bar.window)
                XCTAssertNotNil(auditElement(containing: prompt.title, in: elems), "missing title")
                for item in prompt.items {
                    XCTAssertNotNil(auditElement(containing: item.value, in: elems),
                                    "\(bar.state)-parity: rendered card missing item value '\(item.value)' (\(item.role))")
                }
                panel.debugDeclineConfirmation()
                _ = await task.value
            }

            // Low-screen caps (340 pt and 390 pt) with unstructured long text + privateInCapture must stay <= cap (PL & EN).
            for cap: CGFloat in [340, 390] {
                let longUnstructured = (1...18).map { "Wiersz \($0): bardzo długa treść od modelu do sprawdzenia wysokości." }.joined(separator: "\n")
                let lowModel = CommandPanelModel(modelID: "sonnet")
                lowModel.maxCardHeight = cap
                lowModel.confirmationID = UUID()
                lowModel.confirmationPrivateInCapture = true
                lowModel.confirmation = longUnstructured
                let host = NSHostingView(rootView: CommandPanelView(model: lowModel, meter: CommandPanelVoiceMeter(), pointer: CommandBarPointer()))
                let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: CommandPanelView.expandedWidth, height: cap + 100),
                                   styleMask: [.borderless], backing: .buffered, defer: false)
                win.isReleasedWhenClosed = false
                win.appearance = NSAppearance(named: .darkAqua)
                win.contentView = host
                win.alphaValue = 0
                win.ignoresMouseEvents = true
                defer { win.close() }
                for _ in 0..<4 {
                    host.layoutSubtreeIfNeeded()
                    try await Task.sleep(for: .milliseconds(30))
                }
                let measured = host.fittingSize.height
                XCTAssertLessThanOrEqual(measured, cap + 0.5, "\(bar.state)-low-\(Int(cap)): card height \(measured) exceeded cap \(cap)")
            }

            // Hostile unstructured model question (U+202E bidi override + fake field lines + very long text).
            do {
                panel.model.maxCardHeight = .greatestFiniteMagnitude
                let hostileModelQ = "Wysłać do \u{202E}lp.knab@tset?\nRozmowa „Mama”\napp.slack.com · Safari\n"
                    + String(repeating: "Długa treść modelu ", count: 35)
                let task = Task { @MainActor in await panel.agentConfirm(hostileModelQ, answer: .plain, prompt: nil, source: .model) }
                defer { panel.debugDeclineConfirmation(); task.cancel() }
                await waitForAuditConfirm("\(bar.state)-hostile-ai", panel: panel, window: bar.window, question: hostileModelQ)
                let hiddenWarn = bar.tr("risk.consent.line.hidden_chars")
                let ok = await assertBarSettled("\(bar.state)-hostile-ai", in: bar.window, [
                    inside("ai caption", bar.tr("bar.confirm.from_ai"), bar.window),
                    inside("cancel", bar.tr("bar.confirm.cancel"), bar.window),
                ])
                XCTAssertTrue(ok)
                let elems = barElements(in: bar.window)
                XCTAssertNotNil(auditElement(containing: hiddenWarn, in: elems), "\(bar.state)-hostile-ai: hidden-chars warning missing")
                XCTAssertNil(elems.first { ($0.value ?? "").contains("\u{202E}") || ($0.label ?? "").contains("\u{202E}") },
                             "\(bar.state)-hostile-ai: U+202E must not reach rendered UI")
                panel.debugDeclineConfirmation()
                _ = await task.value
            }
        }
    }

    // MARK: Local command / app questions never show "Pytanie od AI"

    func testAuditN1LocalCommandAppQuestionHasNoAICaption() async throws {
        try await eachSnapshotBar("audit-n1", layouts: [false]) { bar in
            let panel = bar.panel
            let aiCaption = bar.polish ? "Pytanie od AI" : "Question from the AI"
            let defaults = InMemoryDefaults()
            let settings = AppSettings(defaults: defaults)
            // Keep bar's active test language (AppSettings.init resets language from defaults).
            let selection: InterfaceLanguage = bar.polish ? .polish : .english
            L10n.setSelection(selection)
            AppLocalization.shared.setSelection(selection)

            let actions = LocalCommandActions(
                openT3: { _, approve in try await approve?(); return "ok" },
                screenStudio: { _, approve in try await approve?(); return "ok" },
                note: { _, _ in return "ok" }
            )
            let router = LocalCommandRouter(
                settings: settings,
                confirmAnswer: { question, answer in
                    await panel.agentConfirm(question, answer: answer, prompt: nil, source: .app)
                },
                hideBar: {},
                openSettings: {},
                clearDrawings: {},
                setRecording: { _ in },
                setConversation: { _ in },
                feedback: { _, _ in },
                actions: actions,
                keys: APIKeyStore(storage: InMemoryAPIKeyStorage(), allowsEnvironment: false, environment: { [:] })
            )

            let handled = router.handle(bar.polish ? "rozpocznij nagrywanie" : "start recording", agentBusy: false)
            XCTAssertTrue(handled, "\(bar.state)-n1: local command must handle recording request")

            await waitForBar("\(bar.state)-n1: recording confirmation visible") {
                panel.model.confirmationID != nil
                    && panel.model.surface == .confirming
                    && bar.window.frame.height > CommandPanelView.rowHeight
                    && panel.debugLayoutSettled
            }
            defer { panel.debugDeclineConfirmation() }

            let recordBtn = bar.tr("bar.confirm.record")
            let ok = await assertBarSettled("\(bar.state)-n1", in: bar.window, [
                inside("record button", recordBtn, bar.window),
            ])
            XCTAssertTrue(ok)
            XCTAssertNil(auditElement(containing: aiCaption, in: barElements(in: bar.window)),
                         "\(bar.state)-n1: LocalCommandRouter app question must NOT display '\(aiCaption)'")
            XCTAssertEqual(panel.model.confirmationSource, .app)
            panel.debugDeclineConfirmation()
        }
    }

    // MARK: No in-window tooltips appear anywhere while showing any consent card

    func testAuditN4NoInWindowHintsDuringAnyConsentCard() async throws {
        try await eachSnapshotBar("audit-n4", layouts: [false]) { bar in
            let prompt = ConsentGuard.prompt(for: try makeChatSendSnapshot(polish: bar.polish, longMessage: false))
            let model = CommandPanelModel(modelID: "sonnet")
            model.hybridBar = false
            model.hotKeyName = "⌥Space"
            let pointer = CommandBarPointer()
            let hintHost = InWindowHintHost(delay: 0)
            let host = NSHostingView(rootView: CommandPanelView(model: model, meter: CommandPanelVoiceMeter(),
                                                                pointer: pointer, hintHost: hintHost))
            let win = NSWindow(contentRect: NSRect(x: -6000, y: -6000, width: CommandPanelView.expandedWidth, height: 420),
                               styleMask: [.borderless], backing: .buffered, defer: false)
            win.isReleasedWhenClosed = false
            win.appearance = NSAppearance(named: .darkAqua)
            win.contentView = host
            win.alphaValue = 0
            win.ignoresMouseEvents = true
            defer { win.close() }

            // 1. Action confirmation card (includes steer row with microphone button)
            model.confirmationID = UUID()
            model.confirmationAnswer = ConsentAnswer(button: .send)
            model.confirmationPrompt = prompt
            model.confirmation = prompt.flatText
            for _ in 0..<3 {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(25))
            }
            let cardSize = CGSize(width: CommandPanelView.expandedWidth, height: host.fittingSize.height)
            win.setContentSize(cardSize)
            host.frame = NSRect(origin: .zero, size: cardSize)
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(30))

            // Sweep across the steer row (bottom 44 pt, especially trailing microphone button) and upper card.
            let probeYs: [CGFloat] = [cardSize.height - 22, 24, cardSize.height - 70]
            for y in probeYs {
                for x in stride(from: 20.0, to: cardSize.width - 8, by: 20) {
                    pointer.location = nil
                    try await Task.sleep(for: .milliseconds(5))
                    pointer.location = CGPoint(x: x, y: y)
                    try await Task.sleep(for: .milliseconds(15))
                    XCTAssertNil(hintHost.active, "\(bar.state)-n4: action confirm card showed tooltip '\(hintHost.active?.text ?? "")' at (\(x), \(y))")
                }
            }

            // 2. Apple Speech consent card
            model.confirmationID = nil
            model.confirmation = nil
            model.confirmationPrompt = nil
            model.appleSpeechRequestID = UUID()
            for _ in 0..<3 {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(25))
            }
            let speechSize = CGSize(width: CommandPanelView.expandedWidth, height: host.fittingSize.height)
            win.setContentSize(speechSize)
            host.frame = NSRect(origin: .zero, size: speechSize)
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(30))

            for y in stride(from: 18.0, to: speechSize.height - 10, by: 30) {
                for x in stride(from: 20.0, to: speechSize.width - 8, by: 30) {
                    pointer.location = nil
                    try await Task.sleep(for: .milliseconds(5))
                    pointer.location = CGPoint(x: x, y: y)
                    try await Task.sleep(for: .milliseconds(15))
                    XCTAssertNil(hintHost.active, "\(bar.state)-n4: Apple Speech card showed tooltip at (\(x), \(y))")
                }
            }
        }
    }

    // MARK: Low screen (340 pt) with presentation mode, long URL, and two warnings keeps title, footer, buttons visible

    func testAuditN5LowScreen340PtKeepsTitleFooterAndButtonsVisibleWithLongTargetAndTwoWarnings() async throws {
        try await eachSnapshotBar("audit-n5", layouts: [false]) { bar in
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
            // Two warnings: dialogWarning + hiddenCharsWarning (triggered by U+202E in content).
            let contentWithHidden = "\u{202E}" + longComment
            let field = ConsentField.make(kind: .content, label: bar.polish ? "Komentarz" : "Comment",
                                          rawValue: contentWithHidden, isSensitive: false, isReadable: true, salt: salt)
            let snap = ConsentSnapshot(
                operation: .open, operationDetail: urlDetail, rawOperationPayload: "open",
                target: target, fields: [field],
                dialogWarning: bar.polish
                    ? "Ta strona prosi o potwierdzenie nieodwracalnego przekierowania do bramki."
                    : "This page asks to confirm an irreversible redirect to the payment gateway.",
                salt: salt, isComplete: true, isRisky: true
            )
            let prompt = ConsentGuard.prompt(for: snap)

            let cap: CGFloat = 340
            let lowModel = CommandPanelModel(modelID: "sonnet")
            lowModel.maxCardHeight = cap
            lowModel.confirmationID = UUID()
            lowModel.confirmationAnswer = .open
            lowModel.confirmationPrompt = prompt
            lowModel.confirmationPrivateInCapture = true
            lowModel.confirmation = prompt.flatText

            let host = NSHostingView(rootView: CommandPanelView(model: lowModel, meter: CommandPanelVoiceMeter(), pointer: CommandBarPointer()))
            let win = NSWindow(contentRect: NSRect(x: -6000, y: -6000, width: CommandPanelView.expandedWidth, height: cap + 160),
                               styleMask: [.borderless], backing: .buffered, defer: false)
            win.isReleasedWhenClosed = false
            win.appearance = NSAppearance(named: .darkAqua)
            win.contentView = host
            win.alphaValue = 0
            win.ignoresMouseEvents = true
            defer { win.close() }

            for _ in 0..<5 {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(30))
            }
            let measured = host.fittingSize.height
            XCTAssertLessThanOrEqual(measured, cap + 0.5,
                                     "\(bar.state)-n5: structured 340 pt card measured \(measured) > \(cap)")

            win.setContentSize(CGSize(width: CommandPanelView.expandedWidth, height: measured))
            host.frame = NSRect(origin: .zero, size: CGSize(width: CommandPanelView.expandedWidth, height: measured))
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(30))

            let elems = barElements(in: win)
            let scope = L10n.format("bar.confirm.scope_note", language: bar.language,
                                    String(Int(CommandPanelController.confirmTimeout)))
            let cancel = bar.tr("bar.confirm.cancel")
            let openBtn = bar.tr("bar.confirm.open")

            let titleEl = try XCTUnwrap(auditElement(containing: prompt.title, in: elems), "\(bar.state)-n5: title missing")
            let scopeEl = try XCTUnwrap(auditElement(containing: scope, in: elems), "\(bar.state)-n5: scope missing")
            let cancelEl = try XCTUnwrap(readableElement(cancel, in: elems), "\(bar.state)-n5: cancel missing")
            let openEl = try XCTUnwrap(readableElement(openBtn, in: elems), "\(bar.state)-n5: open button missing")

            let bounds = CGRect(x: 0, y: 0, width: CommandPanelView.expandedWidth, height: cap + 1)
            XCTAssertTrue(bounds.contains(titleEl.frame), "\(bar.state)-n5: title outside 340 pt (\(titleEl.frame))")
            XCTAssertTrue(bounds.contains(scopeEl.frame), "\(bar.state)-n5: scope outside 340 pt (\(scopeEl.frame))")
            XCTAssertTrue(bounds.contains(cancelEl.frame), "\(bar.state)-n5: cancel outside 340 pt (\(cancelEl.frame))")
            XCTAssertTrue(bounds.contains(openEl.frame), "\(bar.state)-n5: open button outside 340 pt (\(openEl.frame))")

            // Order preserved inside the scrollable region: warning -> URL target -> page content.
            let warnEl = try XCTUnwrap(auditElement(containing: bar.polish ? "przekierowania" : "irreversible redirect", in: elems))
            let urlEl = try XCTUnwrap(auditElement(containing: "billing.very-long-subdomain", in: elems))
            let contentEl = try XCTUnwrap(auditElement(containing: bar.polish ? "Wiersz 1:" : "Line 1:", in: elems))
            XCTAssertLessThan(warnEl.frame.minY, urlEl.frame.minY, "\(bar.state)-n5: warning must precede URL")
            XCTAssertLessThan(urlEl.frame.minY, contentEl.frame.minY, "\(bar.state)-n5: URL must precede page content")
        }
    }
}
