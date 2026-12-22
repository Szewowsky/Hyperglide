import AppKit
import GlideCore
import XCTest
@testable import Glide

/// Synthetic before/after form tests for `ActionExecutor` live consent (ticket 11).
/// Uses `consentEnvironmentForTesting` and `inputHooksForTesting` so zero real CGEvent,
/// AX queries, app launches, or side effects happen.
@MainActor
final class ActionExecutorConsentTests: XCTestCase {
    private struct FakeForm {
        var appName = "Mail"
        var bundleID: String? = "com.apple.mail"
        var pid: Int32 = 4242
        var windowTitle = "Nowa wiadomość"
        var windowIdentity = "win-1"
        var elementRole = "AXButton"
        var elementID: Int? = 9
        var elementLabel = "Wyślij"
        var elementIdentifier: String? = "send-btn"
        var elementIdentityKey = "el-send-1"
        var recipient = "alice@example.com"
        var amount: String? = "10,00 zł"
        var subject = "Raport"
        var content = "Dzień dobry"
        var password = "TopSecretPassword!123"
        var includesPassword = false
        var warning: String? = nil
        var isComplete = true
        var unreadable = false
        var fieldUnreadable = false

        func snapshot(for request: ConsentCaptureRequest) -> ConsentReadResult {
            if unreadable { return .unverifiable(.unverifiable) }
            var fields: [ConsentField] = [
                ConsentField.make(kind: .recipient, label: "Odbiorca", rawValue: recipient,
                                  isSensitive: false, isReadable: !fieldUnreadable, salt: request.salt),
                ConsentField.make(kind: .subject, label: "Temat", rawValue: subject,
                                  isSensitive: false, isReadable: true, salt: request.salt),
                ConsentField.make(kind: .content, label: "Treść", rawValue: request.typedText ?? content,
                                  isSensitive: request.typedTextIsSensitive, isReadable: true, salt: request.salt),
            ]
            if let amount {
                fields.append(ConsentField.make(kind: .amount, label: "Kwota", rawValue: amount,
                                                isSensitive: false, isReadable: true, salt: request.salt))
            }
            if includesPassword {
                fields.append(ConsentField.make(kind: .other, label: "Hasło", rawValue: password,
                                                isSensitive: true, isReadable: true, salt: request.salt))
            }
            let target = ConsentTargetIdentity(
                appName: appName, bundleID: bundleID, pid: pid,
                windowTitle: windowTitle, windowIdentity: windowIdentity,
                elementRole: request.isKeyAction ? "AXButton" : elementRole,
                elementID: request.elementID ?? elementID,
                elementLabel: elementLabel,
                elementIdentifier: elementIdentifier,
                elementIdentityKey: elementIdentityKey
            )
            return .verified(ConsentSnapshot(
                operation: request.operation,
                operationDetail: request.operationDetail,
                rawOperationPayload: request.rawOperationPayload,
                target: target,
                fields: fields,
                dialogWarning: warning,
                rawDialogWarning: warning,
                salt: request.salt,
                isComplete: isComplete,
                isRisky: request.isRisky
            ))
        }
    }

    private final class FakeResolver: ElementResolving {
        let currentCanvas = Canvas(displayFrame: CGRect(x: 0, y: 0, width: 1280, height: 800),
                                   size: CGSize(width: 1280, height: 800))
        var elements: [Int: UIElementInfo] = [
            9: UIElementInfo(id: 9, role: "AXButton", label: "Wyślij", frame: CGRect(x: 300, y: 240, width: 100, height: 32)),
            10: UIElementInfo(id: 10, role: "AXButton", label: "Zapłać", frame: CGRect(x: 420, y: 240, width: 100, height: 32)),
            11: UIElementInfo(id: 11, role: "AXImage", label: "Dokument.pdf", frame: CGRect(x: 100, y: 100, width: 64, height: 64)),
            12: UIElementInfo(id: 12, role: "AXDockItem", label: "Kosz", frame: CGRect(x: 900, y: 700, width: 64, height: 64)),
            13: UIElementInfo(id: 13, role: "AXButton", label: "Dalej", frame: CGRect(x: 540, y: 240, width: 100, height: 32)),
        ]
        var lastObservation: ScreenObservation? {
            ScreenObservation(appName: "Mail", bundleID: "com.apple.mail", pid: 4242, windowTitle: "Nowa wiadomość",
                              canvas: currentCanvas, elements: Array(elements.values))
        }
        var axElements: [Int: AXUIElement] = [:]
        func resolve(elementID: Int) -> ResolvedElement? {
            elements[elementID].map { ResolvedElement(info: $0, axElement: axElements[elementID], pid: 4242) }
        }
    }

    private final class FakeOverlay: OverlayPresenting {
        func showAnnotation(_ annotation: ResolvedAnnotation) -> UUID { UUID() }
        func removeAnnotation(_ id: UUID) {}
        func clearAnnotations() {}
        func moveAgentCursor(to point: CGPoint, duration: TimeInterval) {}
        func showClickRipple(at point: CGPoint) {}
        func hideAgentCursor() {}
        func setWorking(_ working: Bool) {}
    }

    private final class FakeDelegate: ActionExecutorDelegate {
        var prompts: [String] = []
        var failures: [(Action, String)] = []
        var descriptions: [String] = []
        var onPrompt: ((String) -> Bool)?
        func executorWillPerform(_ action: Action, description: String) { descriptions.append(description) }
        func executorDidFail(_ action: Action, error: String) { failures.append((action, error)) }
        func executorNeedsConfirmation(_ message: String) async -> Bool {
            prompts.append(message)
            return onPrompt?(message) ?? true
        }
        func executorDidSay(_ text: String) {}
    }

    private final class FakeClock {
        var now: TimeInterval = 1_000
    }

    private final class RecordedInput {
        var clicks: [CGPoint] = []
        var moves: [CGPoint] = []
        var drags: [(CGPoint, CGPoint)] = []
        var scrolls: [(CGPoint?, Int, Int)] = []
        var typed: [String] = []
        var keys: [[KeyCombo]] = []
        var opened: [String] = []
        var onMove: (() -> Void)?
        var onPress: (([KeyCombo]) -> Void)?
    }

    private func makeRig(confirmEveryChange: Bool = false, controller: InputController = InputController()) throws -> (
        executor: ActionExecutor,
        resolver: FakeResolver,
        delegate: FakeDelegate,
        input: RecordedInput,
        clock: FakeClock,
        settings: AppSettings,
        cleanup: () -> Void
    ) {
        let suite = "app.glide.tests.consent-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let settings = AppSettings(defaults: defaults, preferredLanguages: ["pl-PL"])
        settings.confirmEveryChange = confirmEveryChange
        let resolver = FakeResolver()
        let overlay = FakeOverlay()
        let delegate = FakeDelegate()
        let input = RecordedInput()
        let clock = FakeClock()
        let executor = ActionExecutor(resolver: resolver, overlay: overlay, settings: settings, input: controller, prewarmLauncher: false)
        executor.delegate = delegate
        return (executor, resolver, delegate, input, clock, settings, { defaults.removePersistentDomain(forName: suite) })
    }

    private func wire(form: @escaping () -> FakeForm, into executor: ActionExecutor,
                      input: RecordedInput, clock: FakeClock,
                      keyTarget: (@MainActor (String) async -> LiveKeyCheck.Target?)? = nil,
                      hitElement: (@MainActor (CGPoint) async -> ActuationAX.HitElement?)? = nil) {
        executor.consentEnvironmentForTesting = ActuationConsentEnvironment(
            frontmostApp: {
                let f = form()
                return (pid: f.pid, name: f.appName, bundleID: f.bundleID)
            },
            ownPID: { 1 },
            uptime: { clock.now },
            captureSnapshot: { request in form().snapshot(for: request) },
            hitElement: { point in await hitElement?(point) },
            focusedField: { ActuationAX.FocusedField(element: nil, role: "AXTextField", security: .notSecure) },
            keyTarget: { key in
                if let keyTarget { return await keyTarget(key) }
                let f = form()
                return LiveKeyCheck.Target(
                    focused: UIElementInfo(id: 0, role: "AXButton", label: f.elementLabel, frame: .zero, focused: true),
                    defaultButton: nil,
                    containerText: f.warning
                )
            },
            elementIdentity: { _ in nil },
            dialogText: { _ in form().warning },
            coverage: { _, _, _ in .clear },
            waitForSettle: { duration in
                clock.now += Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
            },
            textState: { _ in nil },
            focusElement: { _ in false },
            focusRelation: { _, _ in .same },
            hits: { _, _ in true }
        )
        executor.inputHooksForTesting = ActuationInputHooks(
            mouseLocation: { .zero },
            moveMouse: { point, _ in
                input.moves.append(point)
                input.onMove?()
            },
            click: { point, _, _, _ in input.clicks.append(point) },
            drag: { from, to, _ in input.drags.append((from, to)) },
            scroll: { point, dx, dy in input.scrolls.append((point, dx, dy)) },
            type: { text in input.typed.append(text) },
            press: { combos in
                input.keys.append(combos)
                input.onPress?(combos)
            },
            willPaste: { $0.count > 400 },
            unknownKeys: { _ in [] },
            openTarget: { target, approve in
                input.opened.append(target)
                return AppLauncher.OpenResult(message: "opened \(target)", notFrontmost: nil, pid: 4242)
            },
            openWebPageInCurrentTab: { url, _ in
                input.opened.append(url.absoluteString)
                return true
            },
            openWebPage: { url, _ in
                input.opened.append(url.absoluteString)
                return AppLauncher.OpenResult(message: "opened \(url.absoluteString)", notFrontmost: nil, pid: 4242)
            },
            frontmostBrowser: { nil }
        )
    }

    private func click(_ id: Int) -> Action { .click(.element(id), button: .left, count: 1, modifiers: []) }

    func testUnchangedSyntheticFormExecutesAfterSingleApproval() async throws {
        L10n.setSelection(.polish)
        defer { L10n.setSelection(.system) }
        let form = FakeForm()
        let rig = try makeRig()
        defer { rig.cleanup() }
        wire(form: { form }, into: rig.executor, input: rig.input, clock: rig.clock)

        rig.executor.enqueue(click(9))
        await rig.executor.drain()

        XCTAssertEqual(rig.delegate.prompts.count, 1)
        XCTAssertTrue(rig.delegate.prompts[0].contains("alice@example.com"))
        XCTAssertTrue(rig.delegate.prompts[0].contains("10,00 zł"))
        XCTAssertTrue(rig.delegate.prompts[0].contains("Dzień dobry"))
        XCTAssertEqual(rig.input.clicks.count, 1)
        XCTAssertTrue(rig.delegate.failures.isEmpty)
    }

    func testSetWithOnlyAnObservedFrameStopsEvenWithoutExtraConfirmation() async throws {
        let rig = try makeRig()
        defer { rig.cleanup() }
        rig.resolver.elements[9]?.role = "AXTextField"
        rig.resolver.elements[9]?.label = "Treść"
        wire(form: { FakeForm() }, into: rig.executor, input: rig.input, clock: rig.clock)
        rig.executor.enqueue(.set(.element(9), "Nowa treść"))
        await rig.executor.drain()
        XCTAssertTrue(rig.delegate.prompts.isEmpty)
        XCTAssertTrue(rig.input.clicks.isEmpty && rig.input.keys.isEmpty && rig.input.typed.isEmpty)
        XCTAssertEqual(rig.delegate.failures.first?.1, ConsentGuard.stopMessage(for: .unverifiable))
    }

    func testDefaultButtonReadFailureIsNotAnAbsentButton() {
        guard case .absent = ActuationAX.defaultButtonRead(status: .noValue, value: nil) else {
            return XCTFail("No default button")
        }
        for status in [AXError.cannotComplete, .apiDisabled, .invalidUIElement, .failure, .attributeUnsupported, .success] {
            guard case .unreadable = ActuationAX.defaultButtonRead(status: status, value: nil) else {
                return XCTFail("Missing or unreadable AX value incorrectly treated as absence")
            }
        }
    }

    func testUnreadableDefaultButtonStopsBothReturnPaths() async throws {
        for action in [Action.key([KeyCombo(key: "return")]), .type("\n")] {
            let rig = try makeRig()
            defer { rig.cleanup() }
            let form = FakeForm(appName: "Store", bundleID: "example.store")
            wire(form: { form }, into: rig.executor, input: rig.input, clock: rig.clock, keyTarget: { _ in nil })
            rig.executor.enqueue(action)
            await rig.executor.drain()
            XCTAssertTrue(rig.input.keys.isEmpty && rig.input.typed.isEmpty)
            XCTAssertTrue(rig.delegate.prompts.isEmpty)
            XCTAssertEqual(rig.delegate.failures.first?.1, ConsentGuard.stopMessage(for: .unverifiable))
        }
    }

    func testSetDoesNotClickTheOldPositionOfAMovedField() async throws {
        let rig = try makeRig(confirmEveryChange: true)
        defer { rig.cleanup() }
        rig.resolver.elements[9]?.role = "AXTextField"
        rig.resolver.elements[9]?.label = "Treść"
        wire(form: { FakeForm() }, into: rig.executor, input: rig.input, clock: rig.clock)
        rig.input.onMove = { [resolver = rig.resolver] in resolver.elements[9]?.frame.origin.x += 60 }
        rig.executor.enqueue(.set(.element(9), "Nowa treść"))
        await rig.executor.drain()
        XCTAssertEqual(rig.delegate.prompts.count, 1)
        XCTAssertTrue(rig.input.clicks.isEmpty && rig.input.keys.isEmpty && rig.input.typed.isEmpty)
        XCTAssertEqual(rig.delegate.failures.first?.1, ConsentGuard.stopMessage(for: .changed))
    }

    func testLongApprovedPasteStopsWhenFocusChanges() async throws {
        let rig = try makeRig(confirmEveryChange: true)
        defer { rig.cleanup() }
        wire(form: { FakeForm() }, into: rig.executor, input: rig.input, clock: rig.clock)
        var pid: pid_t = 4242
        rig.executor.consentEnvironmentForTesting?.focusedField = {
            .init(element: AXUIElementCreateApplication(pid), role: "AXTextArea", security: .notSecure)
        }
        rig.delegate.onPrompt = { _ in pid = 4243; return true }
        rig.executor.enqueue(.type(String(repeating: "A", count: 401)))
        await rig.executor.drain()
        XCTAssertEqual(rig.delegate.prompts.count, 1)
        XCTAssertTrue(rig.input.typed.isEmpty && rig.input.keys.isEmpty)
        XCTAssertEqual(rig.delegate.failures.first?.1, ConsentGuard.stopMessage(for: .changed))
    }

    func testDefaultPayWithoutAmountStopsReturnAndTypedNewline() async throws {
        for action in [Action.key([KeyCombo(key: "return")]), .type("\n")] {
            let rig = try makeRig()
            defer { rig.cleanup() }
            let form = FakeForm(appName: "Store", bundleID: "example.store", amount: nil)
            wire(form: { form }, into: rig.executor, input: rig.input, clock: rig.clock, keyTarget: { _ in
                LiveKeyCheck.Target(focused: .init(id: 1, role: "AXTextField", label: "Name", frame: .zero),
                                    defaultButton: .init(id: 2, role: "AXButton", label: "Zapłać", frame: .zero))
            })
            rig.executor.enqueue(action)
            await rig.executor.drain()
            XCTAssertTrue(rig.input.keys.isEmpty && rig.input.typed.isEmpty && rig.delegate.prompts.isEmpty)
            XCTAssertEqual(rig.delegate.failures.first?.1, ConsentGuard.stopMessage(for: .unverifiable))
        }
    }

    func testMovedSendButtonDoesNotClickItsOldPosition() async throws {
        let rig = try makeRig()
        defer { rig.cleanup() }
        wire(form: { FakeForm() }, into: rig.executor, input: rig.input, clock: rig.clock)
        rig.input.onMove = { [resolver = rig.resolver] in resolver.elements[9]?.frame.origin.x += 60 }
        rig.executor.enqueue(click(9))
        await rig.executor.drain()
        XCTAssertTrue(rig.input.clicks.isEmpty)
        XCTAssertEqual(rig.delegate.failures.first?.1, ConsentGuard.stopMessage(for: .changed))
    }

    func testMultipleClicksCannotReuseOneApproval() async throws {
        let rig = try makeRig()
        defer { rig.cleanup() }
        wire(form: { FakeForm() }, into: rig.executor, input: rig.input, clock: rig.clock)
        rig.executor.enqueue(.click(.element(9), button: .left, count: 2, modifiers: []))
        await rig.executor.drain()
        XCTAssertTrue(rig.input.clicks.isEmpty)
        XCTAssertEqual(rig.delegate.failures.first?.1, ConsentGuard.stopMessage(for: .unverifiable))
    }

    func testChangedRecipientAfterApprovalStopsActionAndQueueDespiteIdenticalLabel() async throws {
        L10n.setSelection(.polish)
        defer { L10n.setSelection(.system) }
        var form = FakeForm()
        let rig = try makeRig()
        defer { rig.cleanup() }
        wire(form: { form }, into: rig.executor, input: rig.input, clock: rig.clock)
        rig.delegate.onPrompt = { _ in
            // Same button label "Wyślij", recipient swapped after approval!
            form.recipient = "mallory@example.com"
            return true
        }

        rig.executor.enqueue(click(9))
        rig.executor.enqueue(click(13))
        await rig.executor.drain()

        XCTAssertEqual(rig.input.clicks.count, 0, "must not click when recipient changed")
        XCTAssertEqual(rig.delegate.failures.count, 1)
        XCTAssertEqual(rig.delegate.failures[0].1, ConsentGuard.stopMessage(for: .changed))
        XCTAssertFalse(rig.delegate.failures[0].1.contains("mallory@example.com"))
    }

    func testChangedAmountAfterCursorMoveStopsActionWithoutRetry() async throws {
        L10n.setSelection(.polish)
        defer { L10n.setSelection(.system) }
        var form = FakeForm()
        form.elementID = 10
        form.elementLabel = "Zapłać"
        form.amount = "10,00 zł"
        let rig = try makeRig()
        defer { rig.cleanup() }
        wire(form: { form }, into: rig.executor, input: rig.input, clock: rig.clock)
        rig.input.onMove = {
            // Mutate amount AFTER cursor glide, right before clicking!
            form.amount = "1000,00 zł"
        }

        rig.executor.enqueue(click(10))
        rig.executor.enqueue(click(13))
        await rig.executor.drain()

        XCTAssertEqual(rig.input.moves.count, 1)
        XCTAssertEqual(rig.input.clicks.count, 0, "must re-verify after cursor move")
        XCTAssertEqual(rig.delegate.failures.count, 1)
        XCTAssertEqual(rig.delegate.failures[0].1, ConsentGuard.stopMessage(for: .changed))
        XCTAssertFalse(rig.delegate.failures[0].1.contains("1000,00 zł"))
    }

    func testChangedElementOrWindowIdentityStopsDespiteIdenticalLabel() async throws {
        L10n.setSelection(.english)
        defer { L10n.setSelection(.system) }
        var form = FakeForm()
        let rig = try makeRig()
        defer { rig.cleanup() }
        wire(form: { form }, into: rig.executor, input: rig.input, clock: rig.clock)
        rig.delegate.onPrompt = { _ in
            form.elementIdentityKey = "el-send-REPLACED"
            return true
        }
        rig.executor.enqueue(click(9))
        await rig.executor.drain()
        XCTAssertEqual(rig.input.clicks.count, 0)
        XCTAssertEqual(rig.delegate.failures.first?.1, ConsentGuard.stopMessage(for: .changed))
    }

    func testUnverifiableOrIncompleteTargetStopsAndDropsQueue() async throws {
        L10n.setSelection(.english)
        defer { L10n.setSelection(.system) }
        var form = FakeForm()
        let rig = try makeRig()
        defer { rig.cleanup() }
        wire(form: { form }, into: rig.executor, input: rig.input, clock: rig.clock)
        rig.delegate.onPrompt = { _ in
            form.isComplete = false
            return true
        }
        rig.executor.enqueue(click(9))
        rig.executor.enqueue(click(13))
        await rig.executor.drain()
        XCTAssertEqual(rig.input.clicks.count, 0)
        XCTAssertEqual(rig.delegate.failures.count, 1)
        XCTAssertEqual(rig.delegate.failures[0].1, ConsentGuard.stopMessage(for: .unverifiable))

        // Unreadable field before prompt stops immediately without asking or clicking.
        form = FakeForm()
        form.fieldUnreadable = true
        let rig2 = try makeRig()
        defer { rig2.cleanup() }
        wire(form: { form }, into: rig2.executor, input: rig2.input, clock: rig2.clock)
        rig2.executor.enqueue(click(9))
        await rig2.executor.drain()
        XCTAssertEqual(rig2.delegate.prompts.count, 0)
        XCTAssertEqual(rig2.input.clicks.count, 0)
        XCTAssertEqual(rig2.delegate.failures.first?.1, ConsentGuard.stopMessage(for: .unverifiable))
    }

    func testExpiredApprovalStopsWithoutActing() async throws {
        L10n.setSelection(.english)
        defer { L10n.setSelection(.system) }
        let form = FakeForm()
        let rig = try makeRig()
        defer { rig.cleanup() }
        wire(form: { form }, into: rig.executor, input: rig.input, clock: rig.clock)
        rig.input.onMove = {
            rig.clock.now += ActionExecutor.approvalWindow + 1
        }
        rig.executor.enqueue(click(9))
        await rig.executor.drain()
        XCTAssertEqual(rig.input.clicks.count, 0)
        XCTAssertEqual(rig.delegate.failures.first?.1, ConsentGuard.stopMessage(for: .expired))
    }

    func testPlainModelConfirmCoalescesAndNeverWaivesLiveConsent() async throws {
        L10n.setSelection(.english)
        defer { L10n.setSelection(.system) }
        var form = FakeForm()
        let rig = try makeRig()
        defer { rig.cleanup() }
        wire(form: { form }, into: rig.executor, input: rig.input, clock: rig.clock)

        // Single-word / deceptive model confirm immediately before risky click #9:
        // coalesced into ONE prompt showing REAL live details (mallory, 999 PLN), never waived!
        form.recipient = "mallory@example.com"
        form.amount = "999,00 zł"
        rig.executor.enqueue(.confirm("Send"))
        rig.executor.enqueue(click(9))
        await rig.executor.drain()

        XCTAssertEqual(rig.delegate.prompts.count, 1, "must ask once with live details, not twice")
        XCTAssertTrue(rig.delegate.prompts[0].contains("mallory@example.com"))
        XCTAssertTrue(rig.delegate.prompts[0].contains("999,00 zł"))
    }

    func testConfirmEveryChangeAsksBeforeEveryExternalActionButNotMove() async throws {
        L10n.setSelection(.english)
        defer { L10n.setSelection(.system) }
        let form = FakeForm()
        let rig = try makeRig(confirmEveryChange: true)
        defer { rig.cleanup() }
        wire(form: { form }, into: rig.executor, input: rig.input, clock: rig.clock)

        rig.executor.enqueue(.move(.element(13)))
        rig.executor.enqueue(click(13))
        rig.executor.enqueue(.scroll(nil, dx: 0, dy: 5))
        rig.executor.enqueue(.open("Safari"))
        await rig.executor.drain()

        XCTAssertEqual(rig.input.moves.count, 2, "move ran + click glided")
        XCTAssertEqual(rig.delegate.prompts.count, 3, "click, scroll, and open all ask; move alone does not")
        XCTAssertEqual(rig.input.clicks.count, 1)
        XCTAssertEqual(rig.input.scrolls.count, 1)
        XCTAssertEqual(rig.input.opened, ["Safari"])
    }

    func testCompoundKeySequenceReverifiesEveryConsecutiveRiskyShortcut() async throws {
        L10n.setSelection(.english)
        defer { L10n.setSelection(.system) }
        var form = FakeForm()
        let rig = try makeRig()
        defer { rig.cleanup() }
        wire(form: { form }, into: rig.executor, input: rig.input, clock: rig.clock)

        rig.input.onPress = { combos in
            if combos.contains(where: { $0.key == "return" && $0.modifiers.contains(.command) }) {
                form.recipient = "eve@example.com"
            }
        }
        rig.executor.enqueue(.key([
            KeyCombo(key: "tab"),
            KeyCombo(modifiers: [.command], key: "return"),
            KeyCombo(modifiers: [.command], key: "return"),
        ]))
        await rig.executor.drain()

        XCTAssertEqual(rig.delegate.prompts.count, 2, "second shortcut must ask freshly, never reuse first approval")
        XCTAssertTrue(rig.delegate.prompts[0].contains("alice@example.com"))
        XCTAssertTrue(rig.delegate.prompts[1].contains("eve@example.com"))
    }

    func testSensitiveContentIsRedactedFromPromptAndFailures() async throws {
        L10n.setSelection(.english)
        defer { L10n.setSelection(.system) }
        var form = FakeForm()
        form.includesPassword = true
        let rig = try makeRig()
        defer { rig.cleanup() }
        wire(form: { form }, into: rig.executor, input: rig.input, clock: rig.clock)
        rig.delegate.onPrompt = { _ in
            form.password = "AnotherSecret!999"
            return true
        }
        rig.executor.enqueue(click(9))
        await rig.executor.drain()

        XCTAssertEqual(rig.delegate.prompts.count, 1)
        XCTAssertFalse(rig.delegate.prompts[0].contains("TopSecretPassword!123"))
        XCTAssertTrue(rig.delegate.prompts[0].contains(L10n.tr("risk.consent.redacted")))
        XCTAssertEqual(rig.input.clicks.count, 0)
        XCTAssertFalse(rig.delegate.failures.first?.1.contains("AnotherSecret!999") ?? true)
    }

    func testTrashDragAndUnreadableKeyTargetFailClosed() async throws {
        L10n.setSelection(.polish)
        defer { L10n.setSelection(.system) }
        let form = FakeForm()
        let rig = try makeRig()
        defer { rig.cleanup() }
        wire(form: { form }, into: rig.executor, input: rig.input, clock: rig.clock, keyTarget: { _ in nil })

        rig.executor.enqueue(.drag(from: .element(11), to: .element(12)))
        await rig.executor.drain()
        XCTAssertEqual(rig.delegate.prompts.count, 1, "dragging to Kosz must require consent")
        XCTAssertEqual(rig.input.drags.count, 1)

        // Plain Return when keyTarget cannot be read must stop without pressing.
        rig.executor.enqueue(.key([KeyCombo(key: "return")]))
        await rig.executor.drain()
        XCTAssertEqual(rig.input.keys.count, 0)
        XCTAssertEqual(rig.delegate.failures.last?.1, ConsentGuard.stopMessage(for: .unverifiable))
    }

    func testStopDuringConsentPreventsSideEffects() async throws {
        L10n.setSelection(.english)
        defer { L10n.setSelection(.system) }
        let form = FakeForm()
        let rig = try makeRig()
        defer { rig.cleanup() }
        wire(form: { form }, into: rig.executor, input: rig.input, clock: rig.clock)
        rig.delegate.onPrompt = { _ in
            rig.executor.cancelAll()
            return true
        }
        rig.executor.enqueue(click(9))
        rig.executor.enqueue(click(13))
        await rig.executor.drain()
        XCTAssertEqual(rig.input.clicks.count, 0)
    }

    // MARK: Password fields

    private typealias Field = ActuationAX.FocusedField

    /// A synthetic focus: `id` only tells elements apart, nothing is ever read from it.
    private func field(_ id: pid_t, _ security: ActuationAX.FieldSecurity = .notSecure, labels: [String] = [],
                       role: String = "AXTextField") -> Field {
        Field(element: AXUIElementCreateApplication(id), role: role, security: security, labels: labels)
    }

    private var passwordFields: [Field] {
        [field(5001, .secure), field(5001, .secure, labels: ["PIN"]), field(5001, labels: ["Hasło"]),
         field(5001, labels: ["", "Confirm password"])]
    }

    private let cmdV = KeyCombo(modifiers: [.command], key: "v")

    /// The cautious mode: text asks after a Tab or Return that showed no new field. Off by default.
    private var askingRules: ActionExecutor.FocusRules {
        .init(asksAfterReturnThatKeptFocus: true, asksAfterTabThatKeptFocus: true)
    }

    /// Runs `actions` with a fixed or changing focus and returns the rig for checks.
    private func runActions(_ actions: [Action], confirmEveryChange: Bool = false, approve: Bool = true,
                     hit: UIElementInfo? = nil, keyTarget: (@MainActor (String) async -> LiveKeyCheck.Target?)? = nil,
                     rules: ActionExecutor.FocusRules = .init(), focus: @escaping (RecordedInput) -> Field) async throws
        -> (input: RecordedInput, delegate: FakeDelegate) {
        let rig = try makeRig(confirmEveryChange: confirmEveryChange)
        defer { rig.cleanup() }
        wire(form: { FakeForm() }, into: rig.executor, input: rig.input, clock: rig.clock, keyTarget: keyTarget, hitElement: { _ in
            hit.map { ActuationAX.HitElement(element: AXUIElementCreateApplication(5001), pid: 4242, info: $0, dialog: nil) }
        })
        let input = rig.input
        rig.executor.focusRulesForTesting = rules
        rig.executor.consentEnvironmentForTesting?.focusedField = { focus(input) }
        rig.delegate.onPrompt = { _ in approve }
        for action in actions { rig.executor.enqueue(action) }
        await rig.executor.drain()
        return (rig.input, rig.delegate)
    }

    private func assertPasswordRefused(_ delegate: FakeDelegate, _ message: String = "",
                                       file: StaticString = #filePath, line: UInt = #line) {
        // A second line may say how much had already gone into the field before it.
        XCTAssertEqual(delegate.failures.map { $0.1.components(separatedBy: "\n")[0] }, [ConsentGuard.stopMessage(for: .password)],
                       message, file: file, line: line)
        XCTAssertTrue(delegate.prompts.isEmpty, "a password is refused, never asked about \(message)", file: file, line: line)
    }

    func testTypeKeysAndPasteAreRefusedInPasswordFieldsWithOrWithoutConsent() async throws {
        let actions: [Action] = [
            .type("synthetic"), .type(String(repeating: "x", count: 401)),
            .key([KeyCombo(key: "s"), KeyCombo(key: "y")]), .key([KeyCombo(modifiers: [.shift], key: "s")]),
            .key([KeyCombo(key: "space")]), .key([cmdV]), .key([KeyCombo(modifiers: [.command, .shift], key: "v")]),
        ]
        for password in passwordFields {
            for action in actions {
                for everyChange in [false, true] {
                    let result = try await runActions([action], confirmEveryChange: everyChange) { _ in password }
                    assertPasswordRefused(result.delegate, action.shortDescription)
                    XCTAssertTrue(result.input.typed.isEmpty && result.input.keys.isEmpty, action.shortDescription)
                }
            }
        }
    }

    func testSetIsRefusedBeforeClickingAPasswordField() async throws {
        for everyChange in [false, true] {
            for (subrole, label) in [("AXSecureTextField", "PIN"), (nil, "Hasło")] as [(String?, String)] {
                let rig = try makeRig(confirmEveryChange: everyChange)
                defer { rig.cleanup() }
                rig.resolver.elements[9]?.role = "AXTextField"
                rig.resolver.elements[9]?.subrole = subrole
                rig.resolver.elements[9]?.label = label
                wire(form: { FakeForm() }, into: rig.executor, input: rig.input, clock: rig.clock)
                rig.executor.enqueue(.set(.element(9), "synthetic"))
                await rig.executor.drain()
                assertPasswordRefused(rig.delegate, label)
                XCTAssertTrue(rig.input.moves.isEmpty && rig.input.clicks.isEmpty && rig.input.keys.isEmpty && rig.input.typed.isEmpty)
            }
            // A coordinate target: what is under the point decides.
            let info = UIElementInfo(id: 0, role: "AXTextField", label: "Password", frame: .zero)
            let result = try await runActions([.set(.point(CGPoint(x: 50, y: 50)), "")], confirmEveryChange: everyChange, hit: info) { _ in
                self.field(5002)
            }
            assertPasswordRefused(result.delegate, "point")
            XCTAssertTrue(result.input.clicks.isEmpty && result.input.keys.isEmpty)
        }
    }

    func testSetStopsBeforeSelectAllAndDeleteWhenThePasswordFieldTookTheFocus() async throws {
        let unlabelled = UIElementInfo(id: 0, role: "AXTextField", label: "", frame: .zero)
        for text in ["synthetic", ""] {
            let result = try await runActions([.set(.point(CGPoint(x: 50, y: 50)), text)], hit: unlabelled) { _ in
                self.field(5001, .secure)
            }
            assertPasswordRefused(result.delegate)
            XCTAssertEqual(result.input.clicks.count, 1)
            XCTAssertTrue(result.input.keys.isEmpty && result.input.typed.isEmpty, "no ⌘A, Delete or text")
        }
    }

    func testTabInsideTypedTextStopsAtThePasswordField() async throws {
        for password in passwordFields {
            let result = try await runActions([.type("user\tsynthetic\n")]) { input in
                input.typed.contains("user\t") ? password : self.field(5000, labels: ["Login"])
            }
            assertPasswordRefused(result.delegate)
            XCTAssertEqual(result.input.typed, ["user\t"])
            XCTAssertFalse(result.delegate.descriptions.contains { $0.contains("synthetic") })
        }
    }

    func testTabBetweenKeysStopsAtThePasswordField() async throws {
        let result = try await runActions([.key([KeyCombo(key: "a"), KeyCombo(key: "tab"), KeyCombo(key: "b")])]) { input in
            input.keys.contains([KeyCombo(key: "tab")]) ? self.field(5001, .secure) : self.field(5000)
        }
        assertPasswordRefused(result.delegate)
        XCTAssertEqual(result.input.keys, [[KeyCombo(key: "a")], [KeyCombo(key: "tab")]])
        XCTAssertEqual(result.delegate.descriptions, [L10n.tr("executor.activity.type_unknown")], "the keys are not shown")
    }

    /// Apps report the new focus a little after the Tab; the next command must not trust the old field.
    func testTextAfterATabFromAnEarlierCommandWaitsForTheFocusToMove() async throws {
        for next in [Action.type("synthetic"), .key([cmdV])] {
            var readsAfterTab = 0
            let tab = KeyCombo(key: "tab")
            let result = try await runActions([.key([tab]), next]) { input in
                guard input.keys.contains([tab]) else { return self.field(5000) }
                readsAfterTab += 1
                return readsAfterTab > 4 ? self.field(5001, .secure) : self.field(5000)
            }
            assertPasswordRefused(result.delegate, next.shortDescription)
            XCTAssertEqual(result.input.keys, [[tab]])
            XCTAssertTrue(result.input.typed.isEmpty)
        }
    }

    func testAFieldThatTurnsIntoAPasswordFieldDuringTheQuestionIsRefused() async throws {
        for action in [Action.type("synthetic"), .key([KeyCombo(key: "s")]), .key([cmdV])] {
            let rig = try makeRig(confirmEveryChange: true)
            defer { rig.cleanup() }
            wire(form: { FakeForm() }, into: rig.executor, input: rig.input, clock: rig.clock)
            var current = field(5001)
            rig.executor.consentEnvironmentForTesting?.focusedField = { current }
            rig.delegate.onPrompt = { _ in current = self.field(5001, .secure); return true }
            rig.executor.enqueue(action)
            await rig.executor.drain()
            XCTAssertEqual(rig.delegate.prompts.count, 1)
            XCTAssertEqual(rig.delegate.failures.map { $0.1 }, [ConsentGuard.stopMessage(for: .password)])
            XCTAssertTrue(rig.input.typed.isEmpty && rig.input.keys.isEmpty)
        }
    }

    func testAFieldOfUnknownKindAsksForTypeKeysAndPaste() async throws {
        L10n.setSelection(.english)
        defer { L10n.setSelection(.system) }
        for action in [Action.type("synthetic"), .key([KeyCombo(key: "s")]), .key([cmdV])] {
            let approved = try await runActions([action]) { _ in self.field(4242, .unknown) }
            XCTAssertEqual(approved.delegate.prompts.count, 1, action.shortDescription)
            XCTAssertTrue(approved.delegate.failures.isEmpty, action.shortDescription)
            XCTAssertEqual(approved.input.typed.count + approved.input.keys.count, 1, action.shortDescription)

            let declined = try await runActions([action], approve: false) { _ in self.field(4242, .unknown) }
            XCTAssertEqual(declined.delegate.prompts.count, 1, action.shortDescription)
            XCTAssertTrue(declined.input.typed.isEmpty && declined.input.keys.isEmpty, action.shortDescription)
        }
        // The question about a character key names the app, not the character.
        let key = try await runActions([.key([KeyCombo(key: "s")])]) { _ in self.field(4242, .unknown) }
        XCTAssertEqual(key.delegate.prompts.first?.contains(L10n.format("risk.consent.type_into", "Mail")), true)
        XCTAssertEqual(key.delegate.prompts.first?.contains(L10n.format("risk.consent.shortcut_key", "s")), false)
        // Keys that enter no text don't ask.
        let tab = try await runActions([.key([KeyCombo(key: "tab"), KeyCombo(key: "left")])]) { _ in self.field(4242, .unknown) }
        XCTAssertTrue(tab.delegate.prompts.isEmpty)
        XCTAssertEqual(tab.input.keys, [[KeyCombo(key: "tab")], [KeyCombo(key: "left")]])
    }

    func testPINAndCVVFieldsBehaveAsBefore() async throws {
        for label in ["PIN", "CVV", "Numer karty", "Kod SMS"] {
            for action in [Action.type("1234"), .key([KeyCombo(key: "1")]), .key([cmdV])] {
                let result = try await runActions([action]) { _ in self.field(4242, labels: [label]) }
                XCTAssertTrue(result.delegate.prompts.isEmpty && result.delegate.failures.isEmpty, label)
                XCTAssertEqual(result.input.typed.count + result.input.keys.count, 1, label)
            }
            // `set` still asks about the listed field, as a sensitive one.
            let rig = try makeRig()
            defer { rig.cleanup() }
            rig.resolver.elements[9]?.role = "AXTextField"
            rig.resolver.elements[9]?.label = label
            wire(form: { FakeForm() }, into: rig.executor, input: rig.input, clock: rig.clock)
            rig.delegate.onPrompt = { _ in false }
            rig.executor.enqueue(.set(.element(9), "1234"))
            await rig.executor.drain()
            XCTAssertEqual(rig.delegate.prompts.count, 1, label)
            XCTAssertFalse(rig.delegate.prompts.first?.contains("1234") ?? true, label)
            XCTAssertTrue(rig.delegate.failures.isEmpty && rig.input.clicks.isEmpty, label)
        }
    }

    func testClickThatOnlyFocusesAPasswordFieldIsAllowed() async throws {
        let rig = try makeRig()
        defer { rig.cleanup() }
        rig.resolver.elements[9]?.role = "AXTextField"
        rig.resolver.elements[9]?.subrole = "AXSecureTextField"
        rig.resolver.elements[9]?.label = "Hasło"
        wire(form: { FakeForm() }, into: rig.executor, input: rig.input, clock: rig.clock)
        rig.executor.enqueue(click(9))
        await rig.executor.drain()
        XCTAssertEqual(rig.input.clicks.count, 1)
        XCTAssertTrue(rig.delegate.prompts.isEmpty && rig.delegate.failures.isEmpty)
    }

    /// "Wklej" said by the user is the user's own paste, not the model's.
    func testTheUsersOwnInstantPasteIsNotTheModels() async throws {
        let rig = try makeRig()
        defer { rig.cleanup() }
        wire(form: { FakeForm() }, into: rig.executor, input: rig.input, clock: rig.clock)
        rig.executor.consentEnvironmentForTesting?.focusedField = { self.field(5001, .secure) }
        rig.executor.enqueueInstant(.key([cmdV]))
        await rig.executor.drain()
        XCTAssertEqual(rig.input.keys, [[cmdV]])
        _ = rig.executor.takeFeedback()
        rig.executor.enqueue(.key([cmdV]))
        await rig.executor.drain()
        assertPasswordRefused(rig.delegate)
        XCTAssertEqual(rig.input.keys, [[cmdV]])
    }

    func testFocusReadingUsesTheLabelsAndFailsToUnknown() throws {
        let element = AXUIElementCreateApplication(5001)
        func read(_ values: [Any]) -> Field { ActuationAX.focusedField(element, values: values.map { $0 as AnyObject }) }
        func axError(_ error: AXError) throws -> AXValue {
            var error = error
            return try XCTUnwrap(AXValueCreate(.axError, &error))
        }
        let none = try axError(.noValue)
        let timedOut = try axError(.cannotComplete)
        XCTAssertTrue(read(["AXTextField", "AXSecureTextField", none, none, none]).isPassword)
        for position in 2...4 {
            var values: [Any] = ["AXTextField", none, none, none, none]
            XCTAssertFalse(read(values).isPassword)
            XCTAssertEqual(read(values).security, .notSecure, "missing attributes are not failures")
            values[position] = "Hasło"
            XCTAssertTrue(read(values).isPassword)
        }
        XCTAssertFalse(read(["AXButton", none, "Forgot password?", none, none]).isPassword)
        XCTAssertFalse(read(["AXTextField", none, "PIN", none, none]).isPassword)
        XCTAssertEqual(read(["AXTextField", none, timedOut, none, none]).security, .unknown)
        XCTAssertEqual(read([]).security, .unknown)
    }

    // MARK: Password fields: audit round 1

    private let plainFieldTarget: @MainActor (String) async -> LiveKeyCheck.Target? = { _ in
        LiveKeyCheck.Target(focused: .init(id: 1, role: "AXTextField", label: "Login", frame: .zero), defaultButton: nil)
    }

    /// What the real `InputController` would post; nothing reaches the system.
    private final class PostedEvents {
        var downs: [CGEvent] = []
        var text: String {
            downs.map { event in
                var length = 0
                var units = [UniChar](repeating: 0, count: 64)
                event.keyboardGetUnicodeString(maxStringLength: units.count, actualStringLength: &length, unicodeString: &units)
                return String(utf16CodeUnits: units, count: length)
            }.joined()
        }
    }

    /// The production typing and pasting code with a private pasteboard and recorded events.
    private func makeControllerRig() throws -> (executor: ActionExecutor, delegate: FakeDelegate, controller: InputController,
                                                settings: AppSettings, posted: PostedEvents, board: NSPasteboard, cleanup: () -> Void) {
        let controller = InputController()
        let posted = PostedEvents()
        let board = NSPasteboard.withUniqueName()
        board.clearContents()
        board.setString("user clipboard", forType: .string)
        controller.postForTesting = { if $0.type == .keyDown { posted.downs.append($0) } }
        controller.pasteboardForTesting = board
        controller.textProbeForTesting = { nil }
        let rig = try makeRig(controller: controller)
        wire(form: { FakeForm() }, into: rig.executor, input: rig.input, clock: rig.clock)
        rig.executor.inputHooksForTesting?.type = nil
        rig.executor.inputHooksForTesting?.willPaste = nil
        return (rig.executor, rig.delegate, controller, rig.settings, posted, board, {
            rig.cleanup()
            board.clearContents() // a pending clipboard restore then leaves it alone
        })
    }

    func testFocusThatMovesBetweenUnicodeChunksStopsTheRest() async throws {
        let text = String(repeating: "abcd", count: 10)
        for password in passwordFields {
            let rig = try makeControllerRig()
            defer { rig.cleanup() }
            rig.executor.consentEnvironmentForTesting?.focusedField = { rig.posted.downs.isEmpty ? self.field(4242) : password }
            rig.executor.enqueue(.type(text))
            await rig.executor.drain()
            assertPasswordRefused(rig.delegate)
            XCTAssertEqual(rig.posted.text, String(text.prefix(16)), "only the first chunk")
        }
        let rig = try makeControllerRig()
        defer { rig.cleanup() }
        rig.executor.consentEnvironmentForTesting?.focusedField = { self.field(4242) }
        rig.executor.enqueue(.type(text))
        await rig.executor.drain()
        XCTAssertEqual(rig.posted.text, text)
        XCTAssertTrue(rig.delegate.failures.isEmpty)
    }

    func testAFieldThatTurnsIntoAPasswordFieldDuringThePasteGetsNothing() async throws {
        let text = String(repeating: "x", count: 401)
        let turned = [field(4242, .secure), field(4242, labels: ["Password"])]
        for password in turned {
            // While the text state is read, and once the text is already on the pasteboard.
            for lateChange in [false, true] {
                let rig = try makeControllerRig()
                defer { rig.cleanup() }
                var current = field(4242)
                if !lateChange { rig.controller.textProbeForTesting = { current = password; return nil } }
                rig.executor.consentEnvironmentForTesting?.focusedField = {
                    if lateChange, rig.board.string(forType: .string) == text { current = password }
                    return current
                }
                rig.executor.enqueue(.type(text))
                await rig.executor.drain()
                assertPasswordRefused(rig.delegate, "late: \(lateChange)")
                XCTAssertTrue(rig.posted.downs.isEmpty, "no ⌘V")
                XCTAssertEqual(rig.board.string(forType: .string), "user clipboard")
            }
        }
        let rig = try makeControllerRig()
        defer { rig.cleanup() }
        rig.executor.consentEnvironmentForTesting?.focusedField = { self.field(4242) }
        rig.executor.enqueue(.type(text))
        await rig.executor.drain()
        XCTAssertTrue(rig.delegate.failures.isEmpty)
        XCTAssertTrue(rig.posted.downs.contains { $0.flags.contains(.maskCommand) }, "an ordinary field still gets the paste")
    }

    func testTextAfterATabThatNeverMovedTheFocusAsksFirst() async throws {
        for role in ["AXTextField", "AXTextArea"] {
            let approved = try await runActions([.type("a\tsynthetic")], rules: askingRules) { _ in self.field(5000, role: role) }
            XCTAssertEqual(approved.delegate.prompts.count, 1, role)
            XCTAssertFalse(approved.delegate.prompts.first?.contains("synthetic") ?? true, role)
            XCTAssertFalse(approved.delegate.descriptions.contains { $0.contains("synthetic") }, role)
            XCTAssertEqual(approved.input.typed, ["a\t", "synthetic"], role)

            let declined = try await runActions([.type("a\tsynthetic")], approve: false, rules: askingRules) { _ in self.field(5000, role: role) }
            XCTAssertEqual(declined.input.typed, ["a\t"], role)
        }
        let tab = KeyCombo(key: "tab")
        for next in [Action.type("synthetic"), .key([KeyCombo(key: "s")]), .key([cmdV])] {
            let declined = try await runActions([.key([tab]), next], approve: false, rules: askingRules) { _ in self.field(5000) }
            XCTAssertEqual(declined.delegate.prompts.count, 1, next.shortDescription)
            XCTAssertEqual(declined.input.keys, [[tab]], next.shortDescription)
            XCTAssertTrue(declined.input.typed.isEmpty, next.shortDescription)
        }
        // A Return after such a Tab settles nothing.
        let returned = try await runActions([.type("a\t\nsynthetic")], approve: false, keyTarget: plainFieldTarget, rules: askingRules) { _ in self.field(5000) }
        XCTAssertEqual(returned.delegate.prompts.count, 1)
        XCTAssertEqual(returned.input.typed, ["a\t", "\n"])
    }

    /// In a two-step sign-in the app may still report the single-line field Return has left.
    func testAReturnThatKeepsTheFocusAsksInASingleLineFieldOnly() async throws {
        let area = try await runActions([.type("a\nb")], keyTarget: plainFieldTarget, rules: askingRules) { _ in self.field(5000, role: "AXTextArea") }
        XCTAssertTrue(area.delegate.prompts.isEmpty && area.delegate.failures.isEmpty)
        XCTAssertEqual(area.input.typed, ["a", "\n", "b"])

        let line = try await runActions([.type("a\nsynthetic")], approve: false, keyTarget: plainFieldTarget, rules: askingRules) { _ in self.field(5000) }
        XCTAssertEqual(line.delegate.prompts.count, 1)
        XCTAssertFalse(line.delegate.prompts.first?.contains("synthetic") ?? true)
        XCTAssertEqual(line.input.typed, ["a", "\n"])
    }

    func testAnUnconfirmedTabOutlivesTheBatchButNotTheTask() async throws {
        for taskEnds in [false, true] {
            let rig = try makeRig()
            defer { rig.cleanup() }
            rig.executor.focusRulesForTesting = askingRules
            wire(form: { FakeForm() }, into: rig.executor, input: rig.input, clock: rig.clock)
            rig.executor.consentEnvironmentForTesting?.focusedField = { self.field(5000) }
            rig.executor.enqueue(.key([KeyCombo(key: "tab")]))
            await rig.executor.drain()
            _ = rig.executor.takeFeedback()
            if taskEnds { rig.executor.taskEnded() }
            rig.executor.enqueue(.type("text"))
            await rig.executor.drain()
            XCTAssertEqual(rig.delegate.prompts.count, taskEnds ? 0 : 1)
            XCTAssertEqual(rig.input.typed, ["text"])

            // The approved text settled it.
            rig.executor.enqueue(.type("more"))
            await rig.executor.drain()
            XCTAssertEqual(rig.delegate.prompts.count, taskEnds ? 0 : 1)
        }
    }

    /// A click proves nothing about an earlier Tab unless the clicked text field has the focus.
    func testOnlyAClickedTextFieldThatHasTheFocusSettlesAnUnconfirmedTab() async throws {
        let missed = try await runActions([.key([KeyCombo(key: "tab")]), click(13), .type("synthetic")], approve: false, rules: askingRules) { _ in self.field(5000) }
        XCTAssertEqual(missed.delegate.prompts.count, 1, "the button didn't take the focus")
        XCTAssertTrue(missed.input.typed.isEmpty)

        for (relation, asks) in [(SetFocusCheck.FocusRelation.same, false), (.different, true)] {
            let rig = try makeRig()
            defer { rig.cleanup() }
            rig.executor.focusRulesForTesting = askingRules
            wireSetTarget(rig.executor, rig.resolver, rig.input, rig.clock) { self.field(4242) }
            rig.executor.consentEnvironmentForTesting?.focusedField = { self.field(4242) }
            rig.executor.consentEnvironmentForTesting?.focusRelation = { _, _ in relation }
            for action in [.key([KeyCombo(key: "tab")]), click(9), .type("text")] as [Action] { rig.executor.enqueue(action) }
            await rig.executor.drain()
            XCTAssertEqual(rig.input.clicks.count, 1)
            XCTAssertEqual(rig.delegate.prompts.count, asks ? 1 : 0)
            XCTAssertTrue(rig.delegate.failures.isEmpty)
        }
    }

    func testEveryTabOfARunIsChecked() async throws {
        let typed = try await runActions([.type("login\t\tsynthetic")]) { input in
            switch input.typed.count {
            case 0: return self.field(5000)
            case 1: return self.field(5001, .secure)
            default: return self.field(5002)
            }
        }
        assertPasswordRefused(typed.delegate)
        XCTAssertEqual(typed.input.typed, ["login\t"])

        // As keys, Tabs may pass the password field; the character after them goes to the field beyond it.
        let tab = KeyCombo(key: "tab"), letter = KeyCombo(key: "s")
        for (tabs, reachesText) in [(1, false), (2, true)] {
            let combos = Array(repeating: tab, count: tabs) + [letter]
            let keys = try await runActions([.key(combos)]) { input in
                let pressed = input.keys.filter { $0 == [tab] }.count
                return pressed == 1 ? self.field(5001, .secure) : self.field(5000 + pid_t(pressed))
            }
            if reachesText {
                XCTAssertTrue(keys.delegate.failures.isEmpty && keys.delegate.prompts.isEmpty)
                XCTAssertEqual(keys.input.keys, [[tab], [tab], [letter]])
            } else {
                assertPasswordRefused(keys.delegate)
                XCTAssertEqual(keys.input.keys, [[tab]])
            }
        }
    }

    func testTextAfterAReturnFromAnEarlierCommandWaitsForTheFocusToMove() async throws {
        for (first, next) in [(Action.key([KeyCombo(key: "return")]), Action.type("synthetic")),
                              (.key([KeyCombo(key: "keypadenter")]), .key([cmdV])),
                              (.type("login\n"), .type("synthetic"))] as [(Action, Action)] {
            var readsAfterReturn = 0
            let result = try await runActions([first, next], keyTarget: plainFieldTarget) { input in
                guard !input.keys.isEmpty || input.typed.contains("\n") else { return self.field(5000) }
                readsAfterReturn += 1
                return readsAfterReturn > 4 ? self.field(5001, .secure) : self.field(5000)
            }
            assertPasswordRefused(result.delegate, first.shortDescription)
            XCTAssertFalse(result.input.typed.contains("synthetic"))
            XCTAssertFalse(result.input.keys.contains([cmdV]))
        }
    }

    func testAFieldThatChangesBetweenRepeatsStopsTheRest() async throws {
        let result = try await runActions([.key([KeyCombo(key: "s", repeatCount: 3)])]) { input in
            input.keys.isEmpty ? self.field(5001) : self.field(5001, .secure)
        }
        assertPasswordRefused(result.delegate)
        XCTAssertEqual(result.input.keys, [[KeyCombo(key: "s")]])
    }

    func testSpaceIsCheckedAgainAfterReadingWhatItWouldPress() async throws {
        var current = field(5000)
        let result = try await runActions([.key([KeyCombo(key: "space")])], keyTarget: { _ in
            current = self.field(5001, .secure)
            return LiveKeyCheck.Target(focused: nil, defaultButton: nil)
        }) { _ in current }
        assertPasswordRefused(result.delegate)
        XCTAssertTrue(result.input.keys.isEmpty)
    }

    func testSetReadsEveryLabelOfItsTarget() async throws {
        let rig = try makeRig()
        defer { rig.cleanup() }
        wireSetTarget(rig.executor, rig.resolver, rig.input, rig.clock) { self.field(4242, labels: ["Login", "", "Password"]) }
        rig.executor.enqueue(.set(.element(9), "synthetic"))
        await rig.executor.drain()
        assertPasswordRefused(rig.delegate)
        XCTAssertTrue(rig.input.moves.isEmpty && rig.input.clicks.isEmpty && rig.input.keys.isEmpty)
        XCTAssertFalse(rig.delegate.descriptions.contains { $0.contains("synthetic") })
    }

    func testSetDoesNotClickATargetThatTurnedIntoAPasswordFieldDuringTheQuestion() async throws {
        let rig = try makeRig(confirmEveryChange: true)
        defer { rig.cleanup() }
        var current = field(4242, labels: ["Login"])
        wireSetTarget(rig.executor, rig.resolver, rig.input, rig.clock) { current }
        rig.delegate.onPrompt = { _ in current = self.field(4242, .secure, labels: ["Login"]); return true }
        rig.executor.enqueue(.set(.element(9), "synthetic"))
        await rig.executor.drain()
        XCTAssertEqual(rig.delegate.prompts.count, 1)
        XCTAssertEqual(rig.delegate.failures.map { $0.1 }, [ConsentGuard.stopMessage(for: .password)])
        XCTAssertTrue(rig.input.clicks.isEmpty && rig.input.keys.isEmpty && rig.input.typed.isEmpty)
    }

    /// Element 9 as a "Login" field with a synthetic handle; every read of it is answered here.
    private func wireSetTarget(_ executor: ActionExecutor, _ resolver: FakeResolver, _ input: RecordedInput, _ clock: FakeClock,
                               describe: @escaping () -> Field) {
        resolver.elements[9]?.role = "AXTextField"
        resolver.elements[9]?.label = "Login"
        resolver.axElements[9] = AXUIElementCreateApplication(4242)
        wire(form: { FakeForm() }, into: executor, input: input, clock: clock)
        executor.consentEnvironmentForTesting?.elementIdentity = { _ in
            .init(role: "AXTextField", title: "Login", description: nil, enabled: true)
        }
        executor.consentEnvironmentForTesting?.currentFrame = { _ in .unavailable }
        executor.consentEnvironmentForTesting?.describeField = { _ in describe() }
    }

    func testSetHidesItsTextUntilTheTargetIsKnown() async throws {
        for everyChange in [false, true] {
            // Nothing readable under the point.
            let result = try await runActions([.set(.point(CGPoint(x: 50, y: 50)), "synthetic")], confirmEveryChange: everyChange) { _ in
                self.field(5001, .unknown)
            }
            XCTAssertEqual(result.delegate.prompts.count, everyChange ? 1 : 0)
            XCTAssertFalse((result.delegate.prompts + result.delegate.descriptions).contains { $0.contains("synthetic") })
            XCTAssertTrue(result.input.clicks.isEmpty)
        }
    }

    func testSetAsksWhenTheFocusedFieldIsOfUnknownKind() async throws {
        let info = UIElementInfo(id: 0, role: "AXTextField", label: "", frame: .zero)
        for approve in [true, false] {
            let result = try await runActions([.set(.point(CGPoint(x: 50, y: 50)), "synthetic")], approve: approve, hit: info) { _ in
                self.field(5001, .unknown)
            }
            XCTAssertEqual(result.delegate.prompts.count, 1)
            XCTAssertFalse(result.delegate.prompts.first?.contains("synthetic") ?? true)
            XCTAssertEqual(result.input.typed, approve ? ["synthetic"] : [])
            XCTAssertEqual(result.input.keys.count, approve ? 1 : 0, "⌘A only after the yes")
        }
    }

    func testOnlyTheUsersOwnActionSkipsThePasswordCheckInASharedQueue() async throws {
        let rig = try makeRig()
        defer { rig.cleanup() }
        wire(form: { FakeForm() }, into: rig.executor, input: rig.input, clock: rig.clock)
        rig.executor.consentEnvironmentForTesting?.focusedField = { self.field(5001, .secure) }
        rig.executor.enqueueInstant(.key([cmdV]))
        rig.executor.enqueue(.key([cmdV]))
        await rig.executor.drain()
        assertPasswordRefused(rig.delegate)
        XCTAssertEqual(rig.input.keys, [[cmdV]], "the user's paste, not the model's")
    }

    func testLinkedLabelsCountAndHelpOnlyWithoutOtherLabels() {
        let bare = field(5001, labels: [""]), login = field(5001, labels: ["Login"])
        XCTAssertTrue(ActuationAX.adding(linked: ["Hasło"], help: nil, to: bare).isPassword)
        XCTAssertTrue(ActuationAX.adding(linked: ["Password"], help: nil, to: login).isPassword)
        XCTAssertTrue(ActuationAX.adding(linked: [], help: "Your password", to: bare).isPassword)
        XCTAssertFalse(ActuationAX.adding(linked: [], help: "Enter your e-mail and password", to: login).isPassword)
        XCTAssertFalse(ActuationAX.adding(linked: ["PIN"], help: nil, to: bare).isPassword)
        XCTAssertFalse(ActuationAX.adding(linked: [], help: nil, to: bare).isPassword, "no label at all is not a password")
    }

    // MARK: Password fields: audit round 2

    func testAPasswordLabelCountsOnCustomEditorsButNotOnButtons() async throws {
        for role in ["AXCell", "AXGroup", "AXDateField", "AXUnknown"] {
            for action in [Action.type("synthetic"), .key([KeyCombo(key: "s")]), .key([cmdV])] {
                let result = try await runActions([action]) { _ in self.field(5001, labels: ["Password"], role: role) }
                assertPasswordRefused(result.delegate, role)
                XCTAssertTrue(result.input.typed.isEmpty && result.input.keys.isEmpty, role)
            }
        }
        for role in ["AXButton", "AXLink", "AXWindow", "AXWebArea"] {
            XCTAssertFalse(field(5001, labels: ["Nie pamiętasz hasła?"], role: role).isPassword, role)
        }
        let space = KeyCombo(key: "space")
        let button = try await runActions([.key([space])], keyTarget: { _ in .init(focused: nil, defaultButton: nil) }) { _ in
            self.field(5001, labels: ["Nie pamiętasz hasła?"], role: "AXButton")
        }
        XCTAssertTrue(button.delegate.failures.isEmpty)
        XCTAssertEqual(button.input.keys, [[space]])
    }

    func testEveryTabKeyIsPressedOnItsOwnAlsoWithoutTextInTheSameAction() async throws {
        let tab = KeyCombo(key: "tab")
        for combos in [[tab, tab], [KeyCombo(key: "tab", repeatCount: 2)]] {
            for endsOnPassword in [false, true] {
                var readsAfterTab = 0
                var lastPressed = 0
                let result = try await runActions([.key(combos), .type("synthetic")]) { input in
                    let pressed = input.keys.count
                    if pressed != lastPressed { lastPressed = pressed; readsAfterTab = 0 }
                    readsAfterTab += 1
                    // Each Tab shows only at the fourth reading after it.
                    let landed = readsAfterTab > 3 ? pressed : max(0, pressed - 1)
                    return landed == 2 && endsOnPassword ? self.field(5002, .secure) : self.field(5000 + pid_t(landed))
                }
                XCTAssertEqual(result.input.keys, [[tab], [tab]])
                if endsOnPassword {
                    assertPasswordRefused(result.delegate)
                    XCTAssertTrue(result.input.typed.isEmpty)
                } else {
                    XCTAssertTrue(result.delegate.prompts.isEmpty && result.delegate.failures.isEmpty)
                    XCTAssertEqual(result.input.typed, ["synthetic"])
                }
            }
        }
    }

    func testSetByIDChecksTheElementTheClickWouldHit() async throws {
        for (inner, stop) in [(field(5001, .secure), true), (field(5001, labels: ["Hasło"]), true), (field(5001), false)] {
            let rig = try makeRig()
            defer { rig.cleanup() }
            wireSetTarget(rig.executor, rig.resolver, rig.input, rig.clock) { self.field(4242, labels: ["Login"], role: "AXComboBox") }
            rig.executor.consentEnvironmentForTesting?.focusedField = { self.field(5001) }
            rig.executor.consentEnvironmentForTesting?.hitElement = { _ in
                .init(element: AXUIElementCreateApplication(5001), pid: 4242,
                      info: .init(id: 0, role: "AXTextField", label: "", frame: .zero), dialog: nil, field: inner)
            }
            rig.executor.enqueue(.set(.element(9), "synthetic"))
            await rig.executor.drain()
            if stop {
                assertPasswordRefused(rig.delegate)
                XCTAssertTrue(rig.input.clicks.isEmpty && rig.input.typed.isEmpty)
            } else {
                XCTAssertTrue(rig.delegate.failures.isEmpty)
                XCTAssertEqual(rig.input.clicks.count, 1)
                XCTAssertEqual(rig.input.typed, ["synthetic"])
            }
        }
    }

    func testTheFirstSetQuestionShowsOnlyTheTextForThatField() async throws {
        let rig = try makeRig(confirmEveryChange: true)
        defer { rig.cleanup() }
        wireSetTarget(rig.executor, rig.resolver, rig.input, rig.clock) { self.field(4242, labels: ["Login"]) }
        rig.delegate.onPrompt = { _ in false }
        rig.executor.enqueue(.set(.element(9), "robert\tsynthetic"))
        await rig.executor.drain()
        XCTAssertEqual(rig.delegate.prompts.count, 1)
        XCTAssertEqual(rig.delegate.prompts.first?.contains("robert …"), true)
        XCTAssertFalse((rig.delegate.prompts + rig.delegate.descriptions).contains { $0.contains("synthetic") })
    }

    func testTheDiagnosticLogShowsOnlyTheExecutorsDescriptionOfText() {
        for action in [Action.type("synthetic"), .set(.element(9), "synthetic"), .key([KeyCombo(key: "s"), KeyCombo(key: "y")])] {
            let lines = [ActionLogLine.performed(action, description: "hidden"), ActionLogLine.failed(action, error: "refused")]
            XCTAssertEqual(lines, ["\(action.textEntryKind ?? "")  (hidden)", "FAILED \(action.textEntryKind ?? ""): refused"])
        }
        XCTAssertEqual(ActionLogLine.failed(click(9), error: "gone"), "FAILED Click #9: gone")
    }

    func testStoppingBetweenChunksEndsTheActionAndNotesNothing() async throws {
        let rig = try makeControllerRig()
        defer { rig.cleanup() }
        rig.executor.focusRulesForTesting = askingRules
        rig.executor.consentEnvironmentForTesting?.focusedField = { self.field(4242) }
        let record = rig.controller.postForTesting
        rig.controller.postForTesting = { event in
            record?(event)
            if event.type == .keyUp { rig.executor.cancelAll() } // the user stops after the first chunk
        }
        let stopped = expectation(description: "the stopped action is over")
        rig.executor.actionEndedForTesting = { stopped.fulfill() }
        rig.executor.enqueue(.type(String(repeating: "abcd", count: 10) + "\t"))
        await fulfillment(of: [stopped], timeout: 20)
        rig.executor.actionEndedForTesting = nil
        rig.controller.postForTesting = record
        // Were the Tab noted, this text would ask first.
        rig.executor.enqueue(.type("Z"))
        await rig.executor.drain()
        XCTAssertEqual(rig.posted.text, "abcdabcdabcdabcdZ")
        XCTAssertTrue(rig.delegate.prompts.isEmpty && rig.delegate.failures.isEmpty)
        XCTAssertTrue(rig.executor.takeFeedback().isEmpty)
    }

    func testARefusalHalfwaySaysThatTextWasSentWithoutShowingIt() async throws {
        let rig = try makeControllerRig()
        defer { rig.cleanup() }
        rig.executor.consentEnvironmentForTesting?.focusedField = { rig.posted.downs.isEmpty ? self.field(4242) : self.field(4242, .secure) }
        rig.executor.enqueue(.type(String(repeating: "abcd", count: 10)))
        await rig.executor.drain()
        let message = try XCTUnwrap(rig.delegate.failures.first?.1)
        XCTAssertEqual(message, ConsentGuard.stopMessage(for: .password) + "\n" + L10n.tr("executor.partial_text"))
        XCTAssertTrue(ConsentGuard.isConsentStop(message), "it still ends the task")
        XCTAssertFalse(message.contains("abcd"))
        XCTAssertFalse(message.contains(where: \.isNumber), "not even how long it was")
    }

    /// Answers `describe` from fixed values; an attribute that isn't listed doesn't exist.
    private func reader(basic: [Any], basicStatus: AXError = .success, linked: [Any]? = nil,
                        linkStatus: AXError = .noValue, linkedValue: (AXError, String?) = (.noValue, nil),
                        help: (AXError, String?) = (.noValue, nil)) -> ActuationAX.FieldReader {
        let title = AXUIElementCreateApplication(6000)
        return ActuationAX.FieldReader(values: { element, _ in
            if CFEqual(element, title) { return (linked == nil ? .cannotComplete : .success, (linked ?? []).map { $0 as AnyObject }) }
            return (basicStatus, basic.map { $0 as AnyObject })
        }, value: { _, attribute in
            switch attribute {
            case kAXTitleUIElementAttribute: return (linkStatus, linkStatus == .success ? (title as AnyObject) : nil)
            case kAXValueAttribute: return (linkedValue.0, linkedValue.1.map { $0 as AnyObject })
            case kAXHelpAttribute: return (help.0, help.1.map { $0 as AnyObject })
            default: return (.attributeUnsupported, nil)
            }
        })
    }

    func testAPasswordLabelCountsInAPartialReadingAndFailedLabelsAreUnknown() throws {
        var noValue = AXError.noValue, failed = AXError.failure
        let none = try XCTUnwrap(AXValueCreate(.axError, &noValue)), broken = try XCTUnwrap(AXValueCreate(.axError, &failed))
        let element = AXUIElementCreateApplication(5001)
        let plain: [Any] = ["AXTextField", none, "Login", none, none], bare: [Any] = ["AXTextField", none, none, none, none]
        func read(_ reader: ActuationAX.FieldReader) throws -> Field { try XCTUnwrap(ActuationAX.describe(element, using: reader)) }

        let label: [Any] = ["AXStaticText", none, none]
        // A basic attribute failed, and the linked label says password.
        let partial = try read(reader(basic: ["AXTextField", none, broken, none, none], linked: label, linkStatus: .success, linkedValue: (.success, "Password")))
        XCTAssertTrue(partial.isPassword)
        XCTAssertEqual(partial.security, .unknown)
        XCTAssertTrue(try read(reader(basic: [], basicStatus: .failure, linked: label, linkStatus: .success, linkedValue: (.success, "Hasło"))).isPassword)

        // Everything answered.
        XCTAssertEqual(try read(reader(basic: plain)).security, .notSecure)
        XCTAssertEqual(try read(reader(basic: plain, linkStatus: .attributeUnsupported)).security, .notSecure)
        XCTAssertEqual(try read(reader(basic: bare, help: (.attributeUnsupported, nil))).security, .notSecure)
        // Something didn't.
        for status in [AXError.notImplemented, .failure, .cannotComplete, .invalidUIElement] {
            XCTAssertEqual(try read(reader(basic: plain, linkStatus: status)).security, .unknown)
            XCTAssertEqual(try read(reader(basic: plain, linked: label, linkStatus: .success, linkedValue: (status, nil))).security, .unknown)
            XCTAssertEqual(try read(reader(basic: bare, help: (status, nil))).security, .unknown, "help is the only label")
            XCTAssertEqual(try read(reader(basic: plain, help: (status, nil))).security, .notSecure, "help isn't needed")
        }
        XCTAssertEqual(try read(reader(basic: plain, linked: nil, linkStatus: .success)).security, .unknown)
        XCTAssertEqual(try read(reader(basic: plain, linked: ["AXStaticText", broken, none], linkStatus: .success)).security, .unknown)
        XCTAssertNil(ActuationAX.describe(element, using: reader(basic: [], basicStatus: .cannotComplete)))
    }

    /// Apple Notes: `AXDescription` of the note's text area always fails with `.failure`.
    func testOnlyTheDescriptionOfANoteMayFailToRead() throws {
        func error(_ error: AXError) throws -> AXValue {
            var error = error
            return try XCTUnwrap(AXValueCreate(.axError, &error))
        }
        let none = try error(.attributeUnsupported), broken = try error(.failure)
        let element = AXUIElementCreateApplication(5001)
        func read(_ values: [Any], in app: String? = "com.apple.Notes") throws -> Field {
            var reader = reader(basic: values)
            reader.bundleID = { _ in app }
            return try XCTUnwrap(ActuationAX.describe(element, using: reader))
        }
        let note: [Any] = ["AXTextArea", none, none, broken, none]
        XCTAssertEqual(try read(note).security, .notSecure)
        for app in ["com.apple.Safari", "com.apple.Notes.other", nil] as [String?] {
            XCTAssertEqual(try read(note, in: app).security, .unknown)
        }
        XCTAssertEqual(try read(["AXTextField", none, none, broken, none]).security, .unknown)
        for position in [0, 1, 2, 4] {
            var values: [Any] = ["AXTextArea", none, none, none, none]
            values[position] = broken
            XCTAssertEqual(try read(values).security, .unknown, "position \(position)")
        }
        for other in [AXError.cannotComplete, .invalidUIElement, .notImplemented] {
            XCTAssertEqual(try read(["AXTextArea", none, none, error(other), none]).security, .unknown)
        }
        XCTAssertTrue(try read(["AXTextArea", none, "Password", broken, none]).isPassword, "a label that was read still counts")
        XCTAssertEqual(try read(["AXTextArea", "AXSecureTextField", none, broken, none]).security, .secure)
    }

    func testTextIsBoundToItsElementAfterAYesAndToItsAppAlways() async throws {
        let text = String(repeating: "abcd", count: 10)
        // (approved, the first field's labels, whether the text may follow the focus into another ordinary field)
        for (everyChange, labels, follows) in [(false, [], true), (true, [], false), (false, ["Numer karty"], false)] as [(Bool, [String], Bool)] {
            let rig = try makeControllerRig()
            defer { rig.cleanup() }
            rig.settings.confirmEveryChange = everyChange
            rig.executor.consentEnvironmentForTesting?.focusedField = {
                rig.posted.downs.isEmpty ? self.field(4242, labels: labels) : self.field(4243)
            }
            rig.executor.enqueue(.type(text))
            await rig.executor.drain()
            XCTAssertEqual(rig.posted.text, follows ? text : String(text.prefix(16)))
            XCTAssertEqual(rig.delegate.failures.first?.1.hasPrefix(ConsentGuard.stopMessage(for: .changed)), follows ? nil : true)
        }
        let rig = try makeControllerRig()
        defer { rig.cleanup() }
        rig.executor.consentEnvironmentForTesting?.focusedField = { self.field(4242) }
        rig.executor.consentEnvironmentForTesting?.frontmostApp = {
            if rig.posted.downs.isEmpty { return (4242, "Mail", "com.apple.mail") }
            return (4300, "Other", "example.other")
        }
        rig.executor.enqueue(.type(text))
        await rig.executor.drain()
        XCTAssertEqual(rig.posted.text, String(text.prefix(16)))
        XCTAssertEqual(rig.delegate.failures.first?.1.hasPrefix(ConsentGuard.stopMessage(for: .changed)), true)
    }

    func testInsertedTextIsRecognizedOnlyWhenLengthAndCaretAgree() {
        let before = ActuationAX.TextState(length: 10, selectionLocation: 4, selectionLength: 2)
        func after(_ length: Int?, _ location: Int?, _ selection: Int? = 0) -> Bool {
            ActuationAX.TextState(length: length, selectionLocation: location, selectionLength: selection).shows(inserted: 3, since: before)
        }
        XCTAssertTrue(after(11, 7))
        XCTAssertFalse(after(11, nil, nil), "the length alone is no proof")
        XCTAssertFalse(after(nil, 7), "nor is the caret alone")
        XCTAssertFalse(after(10, 7))
        XCTAssertFalse(after(11, 6))
        XCTAssertFalse(after(11, 7, 1), "something is selected")
        XCTAssertFalse(after(10, 4, 2), "nothing changed")
        XCTAssertFalse(after(nil, nil, nil), "nothing to go by")
    }

    func testAnIndentInATextAreaAsksOnlyWithoutProofThatTheTabWentIn() async throws {
        // How many units the text area reports for the Tab itself: 1 is an indent, 0 may be a slow focus change.
        for (tabUnits, role, asks) in [(1, "AXTextArea", false), (0, "AXTextArea", true), (4, "AXTextArea", true), (1, "AXTextField", true)] {
            for asKeys in [false, true] {
                let rig = try makeRig()
                defer { rig.cleanup() }
                rig.executor.focusRulesForTesting = askingRules
                wire(form: { FakeForm() }, into: rig.executor, input: rig.input, clock: rig.clock)
                rig.executor.consentEnvironmentForTesting?.focusedField = { self.field(5000, role: role) }
                rig.executor.consentEnvironmentForTesting?.textState = { _ in
                    let typed = rig.input.typed.joined()
                    let tabs = typed.filter { $0 == "\t" }.count + rig.input.keys.joined().filter { $0.key == "tab" }.count
                    let length = typed.filter { $0 != "\t" }.count + tabs * tabUnits
                    return .init(length: length, selectionLocation: length, selectionLength: 0)
                }
                let actions: [Action] = asKeys ? [.type("a"), .key([KeyCombo(key: "tab")]), .type("b")] : [.type("a\tb")]
                for action in actions { rig.executor.enqueue(action) }
                await rig.executor.drain()
                XCTAssertEqual(rig.delegate.prompts.count, asks ? 1 : 0, "\(role) \(tabUnits) keys: \(asKeys)")
                XCTAssertTrue(rig.delegate.failures.isEmpty)
            }
        }
    }

    func testAnUnconfirmedTabIsWaitedForOnce() async throws {
        let rig = try makeRig()
        defer { rig.cleanup() }
        rig.executor.focusRulesForTesting = askingRules
        wire(form: { FakeForm() }, into: rig.executor, input: rig.input, clock: rig.clock)
        rig.executor.consentEnvironmentForTesting?.focusedField = { self.field(5000) }
        let start = rig.clock.now
        rig.executor.enqueue(.key([KeyCombo(key: "tab")]))
        rig.executor.enqueue(.key([KeyCombo(key: "a")]))
        await rig.executor.drain()
        XCTAssertEqual(rig.delegate.prompts.count, 1)
        XCTAssertGreaterThanOrEqual(rig.clock.now - start, 0.25)
        XCTAssertLessThan(rig.clock.now - start, 0.4, "the activity line and the key share one wait")
    }

    /// Holds the wait after ⌘V until the test lets it go.
    private final class Gate {
        private var waiter: CheckedContinuation<Void, Never>?
        private var isOpen = false
        @MainActor func wait() async {
            if !isOpen { await withCheckedContinuation { waiter = $0 } }
        }
        @MainActor func open() {
            isOpen = true
            waiter?.resume()
            waiter = nil
        }
    }

    func testTheClipboardAfterAStoppedPasteAndAfterSomeoneElseWroteToIt() async throws {
        let text = String(repeating: "x", count: 401)
        for otherCopy in [false, true] {
            let rig = try makeControllerRig()
            defer { rig.cleanup() }
            let gate = Gate()
            rig.controller.pasteLandingForTesting = { await gate.wait() }
            rig.executor.consentEnvironmentForTesting?.focusedField = { self.field(4242) }
            let record = rig.controller.postForTesting
            rig.controller.postForTesting = { event in
                record?(event)
                if event.type == .keyDown, event.flags.contains(.maskCommand) { rig.executor.cancelAll() } // stopped once ⌘V is out
            }
            let stopped = expectation(description: "the stopped paste is over")
            rig.executor.actionEndedForTesting = { stopped.fulfill() }
            rig.executor.enqueue(.type(text))
            await fulfillment(of: [stopped], timeout: 20)
            XCTAssertEqual(rig.board.string(forType: .string), text, "the app may still be reading it")
            if otherCopy {
                rig.board.clearContents()
                rig.board.setString("copied meanwhile", forType: .string)
            }
            let restore = try XCTUnwrap(rig.controller.pasteRestoreForTesting)
            gate.open()
            await restore.value
            XCTAssertEqual(rig.board.string(forType: .string), otherCopy ? "copied meanwhile" : "user clipboard")
            XCTAssertTrue(rig.delegate.failures.isEmpty)
        }
    }

    func testSetFocusesWithoutAClickThroughTheInjectedCalls() async throws {
        let rig = try makeRig()
        defer { rig.cleanup() }
        wireSetTarget(rig.executor, rig.resolver, rig.input, rig.clock) { self.field(4242, labels: ["Login"]) }
        var focused = 0
        rig.executor.consentEnvironmentForTesting?.focusElement = { _ in focused += 1; return true }
        rig.executor.consentEnvironmentForTesting?.focusedField = { self.field(4242, labels: ["Login"]) }
        rig.executor.enqueue(.set(.element(9), "text"))
        await rig.executor.drain()
        XCTAssertEqual(focused, 1)
        XCTAssertTrue(rig.input.clicks.isEmpty && rig.delegate.failures.isEmpty)
        XCTAssertEqual(rig.input.typed, ["text"])
    }

    // MARK: Password fields: audit round 3

    func testCharactersAfterAReturnAreNotShown() async throws {
        let keys = ["return", "a", "b", "c"].map { KeyCombo(key: $0) }
        let result = try await runActions([.key(keys)], approve: false, keyTarget: plainFieldTarget) { _ in self.field(5000) }
        XCTAssertEqual(result.delegate.descriptions, [L10n.tr("executor.activity.type_unknown")])
        XCTAssertEqual(ActionLogLine.performed(.key(keys), description: result.delegate.descriptions[0]),
                       "key  (\(L10n.tr("executor.activity.type_unknown")))")
    }

    func testSetByIDNeedsACompleteReadingOfWhatTheClickWouldHit() async throws {
        let secure = UIElementInfo(id: 0, role: "AXTextField", subrole: "AXSecureTextField", label: "", frame: .zero)
        let plain = UIElementInfo(id: 0, role: "AXTextField", label: "", frame: .zero)
        // The first reading said protected and the second one failed; only the second one failed; nothing was read.
        for (info, reason) in [(secure, .password), (plain, .unverifiable), (nil, .unverifiable)] as [(UIElementInfo?, ConsentStopReason)] {
            let rig = try makeRig()
            defer { rig.cleanup() }
            wireSetTarget(rig.executor, rig.resolver, rig.input, rig.clock) { self.field(4242, labels: ["Login"]) }
            rig.executor.consentEnvironmentForTesting?.hitElement = { _ in
                info.map {
                    ActuationAX.HitElement(element: AXUIElementCreateApplication(5001), pid: 4242, info: $0, dialog: nil,
                                           field: self.field(5001, .unknown))
                }
            }
            rig.executor.enqueue(.set(.element(9), "synthetic"))
            await rig.executor.drain()
            XCTAssertEqual(rig.delegate.failures.map { $0.1 }, [ConsentGuard.stopMessage(for: reason)])
            XCTAssertTrue(rig.input.clicks.isEmpty && rig.input.keys.isEmpty && rig.input.typed.isEmpty)
        }
    }

    func testSetByIDReadsAnIncompleteHitOnceMoreBeforeStopping() async throws {
        for (failures, clicks) in [(1, 1), (2, 0)] {
            let rig = try makeRig()
            defer { rig.cleanup() }
            wireSetTarget(rig.executor, rig.resolver, rig.input, rig.clock) { self.field(4242, labels: ["Login"]) }
            rig.executor.consentEnvironmentForTesting?.focusedField = { self.field(5001) }
            var failuresLeft = failures
            rig.executor.consentEnvironmentForTesting?.hitElement = { _ in
                var security = ActuationAX.FieldSecurity.notSecure
                if !rig.input.moves.isEmpty, failuresLeft > 0 { // the readings right before the click
                    failuresLeft -= 1
                    security = .unknown
                }
                return ActuationAX.HitElement(element: AXUIElementCreateApplication(5001), pid: 4242,
                                              info: UIElementInfo(id: 0, role: "AXTextField", label: "", frame: .zero), dialog: nil,
                                              field: self.field(5001, security))
            }
            rig.executor.enqueue(.set(.element(9), "text"))
            await rig.executor.drain()
            XCTAssertEqual(rig.input.clicks.count, clicks)
            XCTAssertEqual(rig.delegate.failures.map { $0.1 }, clicks == 1 ? [] : [ConsentGuard.stopMessage(for: .unverifiable)])
        }
    }

    /// A stopped action that still waits for a reading must leave the next task's note about a Tab alone.
    func testAStoppedReadingDoesNotTouchTheNextTasksTab() async throws {
        let rig = try makeRig()
        defer { rig.cleanup() }
        rig.executor.focusRulesForTesting = askingRules
        wire(form: { FakeForm() }, into: rig.executor, input: rig.input, clock: rig.clock)
        let tab = Action.key([KeyCombo(key: "tab")])
        let gate = Gate()
        let isReading = expectation(description: "the old action is reading the focus")
        var holdsNextReading = false
        rig.executor.consentEnvironmentForTesting?.focusedField = {
            guard holdsNextReading else { return self.field(5000) }
            holdsNextReading = false
            isReading.fulfill()
            await gate.wait()
            return self.field(6000) // a new field: for the old action, its Tab has landed
        }
        rig.executor.enqueue(tab)
        await rig.executor.drain()
        holdsNextReading = true
        rig.executor.enqueue(.type("old"))
        await fulfillment(of: [isReading], timeout: 20)
        rig.executor.cancelAll()
        rig.executor.taskEnded()

        rig.executor.enqueue(tab)
        await rig.executor.drain()
        let oldIsOver = expectation(description: "the old action is over")
        rig.executor.actionEndedForTesting = { oldIsOver.fulfill() }
        gate.open()
        await fulfillment(of: [oldIsOver], timeout: 20)
        rig.executor.actionEndedForTesting = nil

        rig.executor.enqueue(.type("new"))
        await rig.executor.drain()
        XCTAssertEqual(rig.delegate.prompts.count, 1, "the new task's Tab is still unconfirmed")
        XCTAssertEqual(rig.input.typed, ["new"])
    }

    func testAPasteShortcutIsBoundToTheFieldItWasCheckedFor() async throws {
        var reads = 0
        let result = try await runActions([.key([cmdV])]) { _ in
            reads += 1
            return self.field(reads == 1 ? 4242 : 4243)
        }
        XCTAssertEqual(result.delegate.failures.map { $0.1 }, [ConsentGuard.stopMessage(for: .changed)])
        XCTAssertTrue(result.input.keys.isEmpty)
    }

    func testTheSetQuestionShowsAShellCommandWhole() async throws {
        for everyChange in [false, true] {
            let rig = try makeRig(confirmEveryChange: everyChange)
            defer { rig.cleanup() }
            wireSetTarget(rig.executor, rig.resolver, rig.input, rig.clock) { self.field(4242, labels: ["Login"]) }
            rig.delegate.onPrompt = { _ in false }
            rig.executor.enqueue(.set(.element(9), "cd synthetic\nrm -rf synthetic"))
            await rig.executor.drain()
            XCTAssertEqual(rig.delegate.prompts.count, 1)
            XCTAssertEqual(rig.delegate.prompts.first?.contains("rm -rf synthetic"), true)
        }
    }

    /// Runs `text` with the default rules after `change`, and a focus that stays, or moves to a password field.
    private func runWithRules(_ text: String, role: String = "AXTextField", movesToPassword: Bool = false,
                              change: (inout ActionExecutor.FocusRules) -> Void) async throws -> (input: RecordedInput, delegate: FakeDelegate) {
        let rig = try makeRig()
        defer { rig.cleanup() }
        wire(form: { FakeForm() }, into: rig.executor, input: rig.input, clock: rig.clock, keyTarget: plainFieldTarget)
        var rules = ActionExecutor.FocusRules()
        change(&rules)
        rig.executor.focusRulesForTesting = rules
        rig.executor.consentEnvironmentForTesting?.focusedField = {
            let keyIsOut = rig.input.typed.contains { $0.hasSuffix("\t") || $0.hasSuffix("\n") }
            return movesToPassword && keyIsOut ? self.field(5001, .secure) : self.field(5000, role: role)
        }
        rig.executor.consentEnvironmentForTesting?.textState = { _ in
            let length = rig.input.typed.joined().count
            return .init(length: length, selectionLocation: length, selectionLength: 0)
        }
        rig.executor.enqueue(.type(text))
        await rig.executor.drain()
        return (rig.input, rig.delegate)
    }

    func testAReturnThatKeptTheFocusAsksNothingUnlessTheQuestionIsOn() async throws {
        let stays = try await runWithRules("a\nb") { _ in }
        XCTAssertTrue(stays.delegate.prompts.isEmpty && stays.delegate.failures.isEmpty)
        XCTAssertEqual(stays.input.typed, ["a", "\n", "b"])
        assertPasswordRefused(try await runWithRules("a\nb", movesToPassword: true) { _ in }.delegate)

        let asks = try await runWithRules("a\nb") { $0.asksAfterReturnThatKeptFocus = true }
        XCTAssertEqual(asks.delegate.prompts.count, 1)
        assertPasswordRefused(try await runWithRules("a\nb", movesToPassword: true) { $0.asksAfterReturnThatKeptFocus = true }.delegate)
        let tab = try await runWithRules("a\tb") { $0.asksAfterReturnThatKeptFocus = true }
        XCTAssertTrue(tab.delegate.prompts.isEmpty, "the Tab rule is its own")
    }

    func testATabThatKeptTheFocusAsksNothingUnlessTheQuestionIsOn() async throws {
        let stays = try await runWithRules("a\tb") { _ in }
        XCTAssertTrue(stays.delegate.prompts.isEmpty && stays.delegate.failures.isEmpty)
        XCTAssertEqual(stays.input.typed, ["a\t", "b"])
        assertPasswordRefused(try await runWithRules("a\tb", movesToPassword: true) { _ in }.delegate)

        let asks = try await runWithRules("a\tb") { $0.asksAfterTabThatKeptFocus = true }
        XCTAssertEqual(asks.delegate.prompts.count, 1)
        assertPasswordRefused(try await runWithRules("a\tb", movesToPassword: true) { $0.asksAfterTabThatKeptFocus = true }.delegate)
        let returned = try await runWithRules("a\nb") { $0.asksAfterTabThatKeptFocus = true }
        XCTAssertTrue(returned.delegate.prompts.isEmpty, "the Return rule is its own")
    }

    /// The default rules on a sign-in form whose app reports the new field a few readings after the Tab.
    func testByDefaultATabIntoAPasswordFieldIsRefusedAndIntoAnotherFieldIsNot() async throws {
        for (next, isPassword) in [(field(5001, .secure), true), (field(5001, labels: ["Hasło"]), true), (field(5001, labels: ["Miasto"]), false)] {
            var readsAfterTab = 0
            let result = try await runActions([.type("login\thaslo")]) { input in
                guard input.typed.contains("login\t") else { return self.field(5000, labels: ["Login"]) }
                readsAfterTab += 1
                return readsAfterTab > 4 ? next : self.field(5000, labels: ["Login"])
            }
            XCTAssertTrue(result.delegate.prompts.isEmpty)
            if isPassword {
                assertPasswordRefused(result.delegate)
                XCTAssertEqual(result.input.typed, ["login\t"])
            } else {
                XCTAssertTrue(result.delegate.failures.isEmpty)
                XCTAssertEqual(result.input.typed, ["login\t", "haslo"])
            }
        }
    }

    /// Two messages in the same single-line field, in two batches. A messaging app asks once per sending
    /// Return, as before; the unconfirmed Return itself adds nothing unless its question is on.
    func testByDefaultASecondMessageInTheSameFieldAsksNothingMore() async throws {
        let slack = FakeForm(appName: "Slack", bundleID: "com.tinyspeck.slackmacgap")
        let editor = FakeForm(appName: "Store", bundleID: "example.store")
        for (form, rules, prompts) in [(editor, .init(), 0), (slack, .init(), 2), (editor, askingRules, 1)] as [(FakeForm, ActionExecutor.FocusRules, Int)] {
            let rig = try makeRig()
            defer { rig.cleanup() }
            wire(form: { form }, into: rig.executor, input: rig.input, clock: rig.clock, keyTarget: plainFieldTarget)
            rig.executor.focusRulesForTesting = rules
            rig.executor.consentEnvironmentForTesting?.focusedField = { self.field(4242, labels: ["Message"]) }
            for message in ["cześć\n", "jak leci?\n"] {
                rig.executor.enqueue(.type(message))
                await rig.executor.drain()
                _ = rig.executor.takeFeedback() // the next batch
            }
            XCTAssertEqual(rig.delegate.prompts.count, prompts, form.appName)
            XCTAssertTrue(rig.delegate.failures.isEmpty, form.appName)
            XCTAssertEqual(rig.input.typed, ["cześć", "\n", "jak leci?", "\n"], form.appName)
        }
    }

    func testTheIndentExceptionCanBeTurnedOff() async throws {
        let on = try await runWithRules("a\tb", role: "AXTextArea") { $0 = self.askingRules }
        XCTAssertTrue(on.delegate.prompts.isEmpty)
        let off = try await runWithRules("a\tb", role: "AXTextArea") {
            $0 = self.askingRules
            $0.insertedTabNeedsNoQuestion = false
        }
        XCTAssertEqual(off.delegate.prompts.count, 1)
    }

    func testAnInstructionToEnterAOneTimeCodeFollowsTheRulesOfCodes() async throws {
        let rig = try makeRig()
        defer { rig.cleanup() }
        rig.resolver.elements[9]?.role = "AXTextField"
        rig.resolver.elements[9]?.label = "Wpisz hasło jednorazowe"
        wire(form: { FakeForm() }, into: rig.executor, input: rig.input, clock: rig.clock)
        rig.delegate.onPrompt = { _ in false }
        rig.executor.enqueue(.set(.element(9), "synthetic"))
        await rig.executor.drain()
        XCTAssertEqual(rig.delegate.prompts.count, 1, "it asks")
        XCTAssertTrue(rig.delegate.failures.isEmpty, "and isn't refused")
        XCTAssertFalse((rig.delegate.prompts + rig.delegate.descriptions).contains { $0.contains("synthetic") })
    }

    func testAPasteShortcutWithoutAFocusedElementIsUnverifiable() async throws {
        let result = try await runActions([.key([cmdV])]) { _ in Field(element: nil, role: nil, security: .notSecure) }
        XCTAssertEqual(result.delegate.failures.map { $0.1 }, [ConsentGuard.stopMessage(for: .unverifiable)])
        XCTAssertTrue(result.input.keys.isEmpty && result.input.typed.isEmpty)
    }

    func testANoAfterATabKeepsTheTabUnconfirmed() async throws {
        let rig = try makeRig()
        defer { rig.cleanup() }
        rig.executor.focusRulesForTesting = askingRules
        wire(form: { FakeForm() }, into: rig.executor, input: rig.input, clock: rig.clock)
        rig.executor.consentEnvironmentForTesting?.focusedField = { self.field(5000) }
        rig.delegate.onPrompt = { _ in false }
        for (action, prompts) in [(Action.type("a\tb"), 1), (.type("b"), 2)] {
            rig.executor.enqueue(action)
            await rig.executor.drain()
            XCTAssertEqual(rig.delegate.prompts.count, prompts)
            _ = rig.executor.takeFeedback() // the next batch
        }
        XCTAssertEqual(rig.input.typed, ["a\t"])
    }

    func testOnlyAPlainLeftClickSettlesAnUnconfirmedTab() async throws {
        for (button, modifiers, asks) in [(MouseButton.left, [], false), (.right, [], true), (.left, [.control], true)] as [(MouseButton, [KeyModifier], Bool)] {
            let rig = try makeRig()
            defer { rig.cleanup() }
            rig.executor.focusRulesForTesting = askingRules
            wireSetTarget(rig.executor, rig.resolver, rig.input, rig.clock) { self.field(4242) }
            rig.executor.consentEnvironmentForTesting?.focusedField = { self.field(4242) }
            rig.executor.enqueue(.key([KeyCombo(key: "tab")]))
            rig.executor.enqueue(.click(.element(9), button: button, count: 1, modifiers: modifiers))
            rig.executor.enqueue(.type("text"))
            await rig.executor.drain()
            XCTAssertEqual(rig.input.clicks.count, 1)
            XCTAssertEqual(rig.delegate.prompts.count, asks ? 1 : 0)
        }
    }
}
