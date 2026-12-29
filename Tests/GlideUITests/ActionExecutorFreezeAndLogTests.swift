import AppKit
import GlideCore
import GlideTestSupport
import XCTest
@testable import Glide

/// Synthetic tests for `ActionExecutor` freeze, 15 s timeout, pause/Stop during freeze,
/// step registry, ConsentOperation attribution, and privacy redaction across all side channels.
/// Zero real CGEvent, AX, NSWorkspace, or wall-clock sleep calls.
@MainActor
final class ActionExecutorFreezeAndLogTests: XCTestCase {

    // MARK: - Deterministic test doubles

    private final class FakeFreezeClock {
        private struct Waiter {
            let id: UUID
            let deadline: Double
            let continuation: CheckedContinuation<Void, Error>
        }

        private(set) var nowSeconds: Double = 0
        private(set) var requestedDurations: [Duration] = []
        private var waiters: [Waiter] = []
        private var registrationWaiters: [CheckedContinuation<Void, Never>] = []

        var activeWaiterCount: Int { waiters.count }

        func sleep(_ duration: Duration) async throws {
            requestedDurations.append(duration)
            let seconds = Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
            let deadline = nowSeconds + seconds
            let id = UUID()
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    if Task.isCancelled {
                        continuation.resume(throwing: CancellationError())
                    } else if nowSeconds >= deadline {
                        continuation.resume()
                    } else {
                        waiters.append(Waiter(id: id, deadline: deadline, continuation: continuation))
                        let notify = registrationWaiters
                        registrationWaiters.removeAll()
                        for w in notify { w.resume() }
                    }
                }
            } onCancel: { [weak self] in
                Task { @MainActor [weak self] in
                    self?.cancelWaiter(id)
                }
            }
        }

        /// Waits with a bounded timeout until at least one freeze timer is registered (no race on `Task.yield`).
        func waitUntilWaiterRegistered(timeout: TimeInterval = 5,
                                       file: StaticString = #filePath, line: UInt = #line) async {
            if !waiters.isEmpty { return }
            let deadline = ContinuousClock.now + .milliseconds(Int(timeout * 1_000))
            while waiters.isEmpty {
                if ContinuousClock.now >= deadline {
                    XCTFail("Timed out waiting for freeze timer to register", file: file, line: line)
                    return
                }
                try? await Task.sleep(for: .milliseconds(2))
            }
        }

        func advance(by seconds: Double) {
            nowSeconds += seconds
            let due = waiters.filter { $0.deadline <= nowSeconds }
            waiters.removeAll { $0.deadline <= nowSeconds }
            for waiter in due {
                waiter.continuation.resume()
            }
        }

        private func cancelWaiter(_ id: UUID) {
            guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
            let waiter = waiters.remove(at: index)
            waiter.continuation.resume(throwing: CancellationError())
        }
    }

    private final class Gate {
        private var isOpen = false
        private(set) var entered = false
        private var enterWaiters: [CheckedContinuation<Void, Never>] = []
        private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

        func enterAndWait() async {
            entered = true
            let waiting = enterWaiters
            enterWaiters.removeAll()
            for w in waiting { w.resume() }
            guard !isOpen else { return }
            await withCheckedContinuation { releaseWaiters.append($0) }
        }

        /// Bounded wait so a stuck test fails cleanly instead of blocking the build queue.
        func waitUntilEntered(timeout: TimeInterval = 5,
                              file: StaticString = #filePath, line: UInt = #line) async {
            if entered { return }
            let deadline = ContinuousClock.now + .milliseconds(Int(timeout * 1_000))
            while !entered {
                if ContinuousClock.now >= deadline {
                    XCTFail("Timed out waiting for gate entry", file: file, line: line)
                    return
                }
                try? await Task.sleep(for: .milliseconds(2))
            }
        }

        func open() {
            isOpen = true
            let waiting = releaseWaiters
            releaseWaiters.removeAll()
            for w in waiting { w.resume() }
        }
    }

    /// Bounded poll helper so no test wait can ever hang the queue.
    private func waitUntil(timeout: TimeInterval = 5, _ message: String = "condition",
                           file: StaticString = #filePath, line: UInt = #line,
                           _ condition: @MainActor () -> Bool) async {
        let deadline = ContinuousClock.now + .milliseconds(Int(timeout * 1_000))
        while !condition() {
            if ContinuousClock.now >= deadline {
                XCTFail("Timed out waiting for \(message)", file: file, line: line)
                return
            }
            try? await Task.sleep(for: .milliseconds(2))
        }
    }

    private final class FakeResolver: ElementResolving {
        let currentCanvas = Canvas(displayFrame: CGRect(x: 0, y: 0, width: 1280, height: 800),
                                   size: CGSize(width: 1280, height: 800))
        var appName = "Mail"
        var bundleID = "com.apple.mail"
        var pid: Int32 = 4242
        var elements: [Int: UIElementInfo] = [
            9: UIElementInfo(id: 9, role: "AXButton", label: "Wyślij", frame: CGRect(x: 300, y: 240, width: 100, height: 32)),
            10: UIElementInfo(id: 10, role: "AXButton", label: "Zapłać", frame: CGRect(x: 420, y: 240, width: 100, height: 32)),
            11: UIElementInfo(id: 11, role: "AXImage", label: "Dokument.pdf", frame: CGRect(x: 100, y: 100, width: 64, height: 64)),
            12: UIElementInfo(id: 12, role: "AXDockItem", label: "Kosz", frame: CGRect(x: 900, y: 700, width: 64, height: 64)),
            13: UIElementInfo(id: 13, role: "AXButton", label: "Dalej", frame: CGRect(x: 540, y: 240, width: 100, height: 32)),
            14: UIElementInfo(id: 14, role: "AXButton", label: "Opublikuj", frame: CGRect(x: 660, y: 240, width: 100, height: 32)),
            15: UIElementInfo(id: 15, role: "AXTextField", label: "Title", frame: CGRect(x: 200, y: 160, width: 240, height: 28), focused: true),
        ]
        var axElements: [Int: AXUIElement] = [:]

        var lastObservation: ScreenObservation? {
            ScreenObservation(appName: appName, bundleID: bundleID, pid: pid, windowTitle: "Window",
                              canvas: currentCanvas, elements: Array(elements.values))
        }

        func resolve(elementID: Int) -> ResolvedElement? {
            elements[elementID].map { ResolvedElement(info: $0, axElement: axElements[elementID], pid: pid) }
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
        var events: [String] = []
        var prompts: [String] = []
        var failures: [(Action, String)] = []
        var recordedSteps: [ActionStepRecord] = []
        var dismissedConfirmations = 0
        var onConfirm: (@MainActor (String) async -> Bool)?

        func executorWillPerform(_ action: Action, description: String) {
            events.append("will:\(action.shortDescription)")
        }
        func executorDidFail(_ action: Action, error: String) {
            events.append("fail:\(action.shortDescription)")
            failures.append((action, error))
        }
        func executorNeedsConfirmation(_ message: String) async -> Bool {
            prompts.append(message)
            events.append("confirm")
            if let onConfirm { return await onConfirm(message) }
            return true
        }
        func executorDidSay(_ text: String) {
            events.append("say")
        }
        func executorDidDismissConfirmation() {
            dismissedConfirmations += 1
            events.append("dismissed")
        }
        func executorDidRecordStep(_ record: ActionStepRecord) {
            recordedSteps.append(record)
            events.append("step:\(record.kind.rawValue):\(record.outcome.rawValue)")
        }
    }

    private struct Rig {
        let executor: ActionExecutor
        let resolver: FakeResolver
        let delegate: FakeDelegate
        let freezeClock: FakeFreezeClock
        let settings: AppSettings
        let cleanup: () -> Void
    }

    private func makeRig(
        appName: String = "Mail",
        bundleID: String = "com.apple.mail",
        pid: Int32 = 4242,
        focusedField: (@MainActor () async -> ActuationAX.FocusedField)? = nil,
        clipboard: (@MainActor () -> ActuationClipboard)? = nil
    ) throws -> Rig {
        let suite = "app.glide.tests.freeze-\(UUID())"
        let defaults = try XCTUnwrap(InMemoryDefaults(suiteName: suite))
        let previousLanguage = L10n.currentSelection
        let settings = AppSettings(defaults: defaults, preferredLanguages: ["pl-PL"])
        if previousLanguage != .system { L10n.setSelection(previousLanguage) }

        let resolver = FakeResolver()
        resolver.appName = appName
        resolver.bundleID = bundleID
        resolver.pid = pid

        let delegate = FakeDelegate()
        let freezeClock = FakeFreezeClock()
        let executor = ActionExecutor(resolver: resolver, overlay: FakeOverlay(), settings: settings, prewarmLauncher: false)
        executor.delegate = delegate

        var uptime: TimeInterval = 1_000
        let defaultFieldElement = AXUIElementCreateApplication(pid)

        executor.consentEnvironmentForTesting = ActuationConsentEnvironment(
            frontmostApp: { (pid: resolver.pid, name: resolver.appName, bundleID: resolver.bundleID) },
            ownPID: { 1 },
            uptime: { uptime },
            captureSnapshot: { request in
                let target = ConsentTargetIdentity(
                    appName: resolver.appName, bundleID: resolver.bundleID, pid: resolver.pid,
                    windowTitle: "Compose", windowIdentity: "win-1",
                    elementRole: "AXButton", elementID: request.elementID,
                    elementLabel: request.elementID.flatMap { resolver.elements[$0]?.label } ?? "Wyślij",
                    elementIdentifier: "el-id", elementIdentityKey: "el-key-1"
                )
                let fields: [ConsentField] = [
                    .make(kind: .recipient, label: "To", rawValue: "bob@example.invalid", isSensitive: false, isReadable: true, salt: request.salt),
                    .make(kind: .amount, label: "Amount", rawValue: "10 USD", isSensitive: false, isReadable: true, salt: request.salt),
                    .make(kind: .content, label: "Body", rawValue: request.typedText ?? "Hello", isSensitive: request.typedTextIsSensitive, isReadable: true, salt: request.salt),
                ]
                return .verified(ConsentSnapshot(
                    operation: request.operation,
                    operationDetail: request.operationDetail,
                    rawOperationPayload: request.rawOperationPayload,
                    target: target,
                    fields: fields,
                    salt: request.salt,
                    isComplete: true,
                    isRisky: request.isRisky,
                    leavesWindowUnread: request.leavesWindowUnread,
                    notes: request.notes
                ))
            },
            hitElement: { _ in nil },
            focusedField: {
                if let focusedField { return await focusedField() }
                return ActuationAX.FocusedField(element: defaultFieldElement, role: "AXTextField", security: .notSecure, labels: ["Title"])
            },
            keyTarget: { _ in
                LiveKeyCheck.Target(
                    focused: UIElementInfo(id: 0, role: "AXTextField", label: "Title", frame: .zero, focused: true),
                    defaultButton: nil,
                    containerText: nil
                ).toldByName
            },
            elementIdentity: { _ in nil },
            dialogText: { _ in nil },
            coverage: { _, _, _ in .clear },
            waitForSettle: { duration in
                uptime += Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
            },
            sleepForFreezeTimeout: { duration in
                try await freezeClock.sleep(duration)
            },
            describeField: { _ in
                ActuationAX.FocusedField(element: defaultFieldElement, role: "AXTextField", security: .notSecure, labels: ["Title"])
            },
            currentFrame: { _ in .unavailable },
            textState: { _ in nil },
            focusElement: { _ in true },
            focusRelation: { _, _ in .same },
            hits: { _, _ in true },
            isInsideWebArea: { _ in nil },
            keyFocus: { readsPage in
                ActuationAX.KeyFocus(
                    window: AXUIElementCreateApplication(pid + 100),
                    element: defaultFieldElement,
                    page: readsPage ? FocusedPage(urls: [URL(string: "https://example.invalid/doc")!], isComplete: true, isInDialog: false) : nil,
                    isRead: true
                )
            },
            clipboard: {
                clipboard?() ?? ActuationClipboard(changeCount: 1) { nil }
            },
            menuItemPastes: { _ in false },
            pressMenuItem: { _ in .unsupported },
            windowOwners: { _ in [resolver.pid] },
            menuOwners: { [] },
            bundleID: { $0 == resolver.pid ? resolver.bundleID : nil },
            clipboardChangeCount: {
                (clipboard?() ?? ActuationClipboard(changeCount: 1) { nil }).changeCount
            }
        )

        var hooks = ActuationInputHooks()
        hooks.mouseLocation = { .zero }
        hooks.moveMouse = { _, _ in }
        hooks.click = { _, _, _, _ in }
        hooks.drag = { _, _, _, release in _ = await release() }
        hooks.scroll = { _, _, _ in }
        hooks.type = { _ in }
        hooks.press = { _ in }
        hooks.willPaste = { _ in false }
        hooks.unknownKeys = { _ in [] }
        hooks.openTarget = { target, approve in
            if target.hasPrefix("/") || target.hasPrefix("~/") || target.hasPrefix("file:") {
                try await approve("Open \(target)?")
            }
            return AppLauncher.OpenResult(message: "opened \(target)", notFrontmost: nil, pid: resolver.pid)
        }
        hooks.openWebPage = { url, _ in
            AppLauncher.OpenResult(message: "opened \(url.absoluteString)", notFrontmost: nil, pid: resolver.pid)
        }
        hooks.openWebPageInCurrentTab = { _, _ in true }
        hooks.frontmostBrowser = { nil }
        executor.inputHooksForTesting = hooks

        return Rig(executor: executor, resolver: resolver, delegate: delegate, freezeClock: freezeClock, settings: settings) {
            defaults.removePersistentDomain(forName: suite)
        }
    }

    // MARK: - K1: In-flight finishes, open confirmation dismissed as notExecuted, queued steps dropped

    func testK1FreezeFinishesStartedActionAndDropsWaitingQueue() async throws {
        let rig = try makeRig()
        defer { rig.cleanup() }

        let clickGate = Gate()
        var clickedPoints: [CGPoint] = []
        rig.executor.inputHooksForTesting?.click = { point, _, _, _ in
            clickedPoints.append(point)
            if clickedPoints.count == 1 {
                await clickGate.enterAndWait()
            }
        }

        // Enqueue 3 actions: step 1 starts and suspends inside click; steps 2 and 3 wait in queue.
        rig.executor.enqueue(.click(.element(13), button: .left, count: 1, modifiers: []))
        rig.executor.enqueue(.click(.element(13), button: .left, count: 1, modifiers: []))
        rig.executor.enqueue(.click(.element(13), button: .left, count: 1, modifiers: []))

        await clickGate.waitUntilEntered()
        XCTAssertEqual(clickedPoints.count, 1)

        let freezeTask = Task { await rig.executor.freeze() }
        await Task.yield()

        // Executor is already frozen while waiting for step 1; any new enqueue must be ignored.
        XCTAssertTrue(rig.executor.isFrozen)
        rig.executor.enqueue(.say("should not run"))

        // Let step 1 finish normally.
        clickGate.open()
        await freezeTask.value

        XCTAssertEqual(clickedPoints.count, 1, "waiting steps 2 and 3 must never run")
        XCTAssertTrue(rig.executor.isFrozen)
        XCTAssertTrue(rig.executor.isIdle)
        XCTAssertEqual(rig.executor.stepLog.entries.count, 1)
        XCTAssertEqual(rig.executor.stepLog.entries[0].kind, .click)
        XCTAssertEqual(rig.executor.stepLog.entries[0].target, "Dalej")
        XCTAssertEqual(rig.executor.stepLog.entries[0].outcome, .succeeded)
        XCTAssertNil(rig.executor.stepLog.entries[0].consentOperation)
        // Freeze timeout task must have been cancelled cleanly.
        XCTAssertEqual(rig.freezeClock.activeWaiterCount, 0)
    }

    func testK1FreezeDismissesOpenConfirmationFirstAndMarksStepNotExecutedNotUnknown() async throws {
        let rig = try makeRig()
        defer { rig.cleanup() }

        let confirmGate = Gate()
        var clicks = 0
        rig.executor.inputHooksForTesting?.click = { _, _, _, _ in clicks += 1 }
        rig.delegate.onConfirm = { _ in
            await confirmGate.enterAndWait()
            return true // Late "yes" after freeze dismissed it must have zero effect!
        }

        // Step 1: risky click #9 ("Wyślij" -> .send) opens confirmation.
        // Steps 2 & 3: waiting in queue.
        rig.executor.enqueue(.click(.element(9), button: .left, count: 1, modifiers: []))
        rig.executor.enqueue(.click(.element(13), button: .left, count: 1, modifiers: []))
        rig.executor.enqueue(.click(.element(10), button: .left, count: 1, modifiers: []))

        await confirmGate.waitUntilEntered()

        await rig.executor.freeze()

        // Late user approval arrives after freeze dismissed the confirmation.
        confirmGate.open()
        await Task.yield()

        XCTAssertEqual(rig.delegate.dismissedConfirmations, 1, "confirmation must be dismissed on freeze")
        XCTAssertEqual(clicks, 0, "dismissed confirmation and dropped queue must perform zero clicks")
        XCTAssertEqual(rig.executor.stepLog.entries.count, 1)
        let entry = rig.executor.stepLog.entries[0]
        XCTAssertEqual(entry.kind, .click)
        XCTAssertEqual(entry.target, "Wyślij")
        XCTAssertEqual(entry.outcome, .notExecuted, "open confirmation step must be notExecuted, never unknown")
        XCTAssertEqual(entry.consentOperation, .send)
        XCTAssertFalse(rig.executor.stepLog.hasUnknownCriticalOutcome)

        // Verify order: dismissal happened BEFORE the step was finalized.
        let dismissIdx = try XCTUnwrap(rig.delegate.events.firstIndex(of: "dismissed"))
        let stepIdx = try XCTUnwrap(rig.delegate.events.firstIndex(of: "step:click:not_executed"))
        XCTAssertLessThan(dismissIdx, stepIdx)
    }

    func testFrozenExecutorBlocksNewActionsUntilExplicitUnfreeze() async throws {
        let rig = try makeRig()
        defer { rig.cleanup() }

        var clicks = 0
        rig.executor.inputHooksForTesting?.click = { _, _, _, _ in clicks += 1 }

        await rig.executor.freeze()
        XCTAssertTrue(rig.executor.isFrozen)

        rig.executor.enqueue(.click(.element(13), button: .left, count: 1, modifiers: []))
        rig.executor.enqueueInstant(.key([KeyCombo(modifiers: [.command], key: "s")]))
        await rig.executor.drain()
        XCTAssertEqual(clicks, 0)
        XCTAssertTrue(rig.executor.stepLog.entries.isEmpty)

        rig.executor.unfreeze()
        XCTAssertFalse(rig.executor.isFrozen)

        rig.executor.enqueue(.click(.element(13), button: .left, count: 1, modifiers: []))
        await rig.executor.drain()
        XCTAssertEqual(clicks, 1)
        XCTAssertEqual(rig.executor.stepLog.entries.count, 1)
        XCTAssertEqual(rig.executor.stepLog.entries[0].outcome, .succeeded)
    }

    // MARK: - K2: Shared 15 s timeout marks in-flight step unknown; late completion cannot mutate or start work

    func testK2FreezeTimeoutAt15SecondsMarksStepUnknownAndIgnoresLateCompletion() async throws {
        let rig = try makeRig()
        defer { rig.cleanup() }

        let sendClickGate = Gate()
        var clicks = 0
        rig.executor.inputHooksForTesting?.click = { _, _, _, _ in
            clicks += 1
            if clicks == 1 {
                await sendClickGate.enterAndWait()
            }
        }
        rig.delegate.onConfirm = { _ in true }

        // Step 1: risky Send click approved and already dispatched to system, then hangs.
        // Step 2: waiting in queue.
        rig.executor.enqueue(.click(.element(9), button: .left, count: 1, modifiers: []))
        rig.executor.enqueue(.click(.element(13), button: .left, count: 1, modifiers: []))

        await sendClickGate.waitUntilEntered()
        XCTAssertEqual(clicks, 1)

        var freezeFinished = false
        let freezeTask = Task {
            await rig.executor.freeze()
            freezeFinished = true
        }
        // B3: wait on an explicit bounded signal that the 15 s freeze timer is registered before advancing.
        await rig.freezeClock.waitUntilWaiterRegistered()

        XCTAssertEqual(rig.freezeClock.requestedDurations, [.seconds(15)])

        // 10 s elapsed: freeze is still waiting for the started action.
        rig.freezeClock.advance(by: 10)
        await Task.yield()
        XCTAssertFalse(freezeFinished)

        // Remaining 5 s elapsed (total 15 s): timeout fires, step becomes unknown, freeze finishes.
        rig.freezeClock.advance(by: 5)
        await waitUntil("freeze finishes after 15 s timeout") { freezeFinished }
        await freezeTask.value
        XCTAssertTrue(freezeFinished)
        XCTAssertTrue(rig.executor.isFrozen)
        XCTAssertTrue(rig.executor.isIdle)

        XCTAssertEqual(rig.executor.stepLog.entries.count, 1)
        let timedOutEntry = rig.executor.stepLog.entries[0]
        XCTAssertEqual(timedOutEntry.kind, .click)
        XCTAssertEqual(timedOutEntry.target, "Wyślij")
        XCTAssertEqual(timedOutEntry.outcome, .unknown)
        XCTAssertEqual(timedOutEntry.consentOperation, .send)
        XCTAssertTrue(rig.executor.stepLog.hasUnknownCriticalOutcome)

        // Now the hung click finishes late: it must NOT change `.unknown` to `.succeeded` or run step 2.
        sendClickGate.open()
        await Task.yield()
        await Task.yield()

        XCTAssertEqual(clicks, 1, "late completion must never run dropped actions")
        XCTAssertEqual(rig.executor.stepLog.entries.count, 1, "late completion must not duplicate step")
        XCTAssertEqual(rig.executor.stepLog.entries[0].outcome, .unknown, "outcome must stay unknown")
        XCTAssertTrue(rig.executor.stepLog.hasUnknownCriticalOutcome)
        XCTAssertTrue(rig.delegate.failures.isEmpty)
    }

    // MARK: - K3: Registry contents, ConsentOperation from live checks, and privacy across all side channels

    func testK3ConsentOperationComesFromLiveRiskNotModelProse() async throws {
        let rig = try makeRig()
        defer { rig.cleanup() }
        rig.delegate.onConfirm = { _ in true }

        // Model confirm prose mentions "delete" and "pay", followed by harmless click #13 ("Dalej"):
        // consentOperation must stay nil because live risk is NOT critical.
        rig.executor.enqueue(.confirm("Confirm delete and pay?"))
        rig.executor.enqueue(.click(.element(13), button: .left, count: 1, modifiers: []))
        // Real risky actions classified by live consent/risk logic:
        rig.executor.enqueue(.click(.element(9), button: .left, count: 1, modifiers: []))   // Wyślij -> .send
        rig.executor.enqueue(.click(.element(14), button: .left, count: 1, modifiers: []))  // Opublikuj -> .publish
        rig.executor.enqueue(.click(.element(10), button: .left, count: 1, modifiers: []))  // Zapłać -> .pay
        rig.executor.enqueue(.drag(from: .element(11), to: .element(12)))                   // Kosz -> .delete
        await rig.executor.drain()

        let entries = rig.executor.stepLog.entries
        XCTAssertEqual(entries.count, 6)
        XCTAssertEqual(entries[0].kind, .confirm)
        XCTAssertNil(entries[0].consentOperation)
        XCTAssertEqual(entries[1].target, "Dalej")
        XCTAssertNil(entries[1].consentOperation)
        XCTAssertEqual(entries[2].consentOperation, .send)
        XCTAssertEqual(entries[3].consentOperation, .publish)
        XCTAssertEqual(entries[4].consentOperation, .pay)
        XCTAssertEqual(entries[5].consentOperation, .delete)

        // Summary is always neutral English (even though settings language is Polish) and has no #id numbers.
        let summary = rig.executor.stepLog.formattedForSuccessor()
        XCTAssertTrue(summary.contains("- Clicked \"Dalej\" (succeeded)"))
        XCTAssertTrue(summary.contains("- Clicked \"Wyślij\" [send] (succeeded)"))
        XCTAssertTrue(summary.contains("- Clicked \"Opublikuj\" [publish] (succeeded)"))
        XCTAssertTrue(summary.contains("- Clicked \"Zapłać\" [pay] (succeeded)"))
        XCTAssertTrue(summary.contains("- Dragged item to \"Kosz\" [delete] (succeeded)"))
        XCTAssertNil(summary.range(of: #"#\d+"#, options: .regularExpression))
    }

    func testK3PrivacyRedactsUniqueSecretAcrossEverySideChannel() async throws {
        let secret = "QUARTZ4918VELVET"
        let fieldHandle = AXUIElementCreateApplication(4242)

        var currentFocused = ActuationAX.FocusedField(
            element: fieldHandle, role: "AXTextField", security: .notSecure, labels: ["Title"]
        )
        var currentClipboard = ActuationClipboard(changeCount: 1) { "Clipboard \(secret)" }
        let rig = try makeRig(
            focusedField: { currentFocused },
            clipboard: { currentClipboard }
        )
        defer { rig.cleanup() }
        rig.delegate.onConfirm = { _ in true }

        // Populate elements covering every label side channel.
        rig.resolver.elements[20] = UIElementInfo(
            id: 20, role: "AXTextField", label: "Title", value: secret,
            frame: CGRect(x: 200, y: 120, width: 220, height: 28), focused: true
        )
        rig.resolver.elements[21] = UIElementInfo(
            id: 21, role: "AXSecureTextField", label: "Password \(secret)",
            frame: CGRect(x: 200, y: 160, width: 220, height: 28)
        )
        rig.resolver.elements[22] = UIElementInfo(
            id: 22, role: "AXTextField", label: "Hasło \(secret)",
            frame: CGRect(x: 200, y: 200, width: 220, height: 28)
        )
        // Field whose label IS its own value, and field whose label CONTAINS its value.
        rig.resolver.elements[23] = UIElementInfo(
            id: 23, role: "AXTextField", label: secret, value: secret,
            frame: CGRect(x: 200, y: 240, width: 220, height: 28)
        )
        rig.resolver.elements[24] = UIElementInfo(
            id: 24, role: "AXTextField", label: "Subject: \(secret)", value: secret,
            frame: CGRect(x: 200, y: 280, width: 220, height: 28)
        )
        // Drag source carrying secret filename.
        rig.resolver.elements[25] = UIElementInfo(
            id: 25, role: "AXImage", label: "\(secret).pdf",
            frame: CGRect(x: 100, y: 100, width: 64, height: 64)
        )

        rig.resolver.axElements[20] = fieldHandle
        rig.resolver.axElements[23] = fieldHandle
        rig.resolver.axElements[24] = fieldHandle
        rig.executor.consentEnvironmentForTesting?.hits = { _, _ in true }
        rig.executor.consentEnvironmentForTesting?.describeField = { _ in currentFocused }

        // 1. Plain `type` into named field "Title".
        rig.executor.enqueue(.type(secret))
        await rig.executor.drain()
        XCTAssertTrue(rig.delegate.failures.isEmpty)

        // 2. `type` via paste (`willPaste == true`).
        rig.executor.inputHooksForTesting?.willPaste = { _ in true }
        rig.executor.enqueue(.type(secret))
        await rig.executor.drain()
        rig.executor.inputHooksForTesting?.willPaste = { _ in false }
        XCTAssertTrue(rig.delegate.failures.isEmpty)

        // 3. `set` into safe field "Title" and into field whose label equals/contains value.
        rig.executor.enqueue(.set(.element(20), secret))
        rig.executor.enqueue(.set(.element(23), secret))
        rig.executor.enqueue(.set(.element(24), secret))
        await rig.executor.drain()
        XCTAssertTrue(rig.delegate.failures.isEmpty)

        // 4. `key` pressing plain characters (spelled secret) vs shortcut ⌘S vs paste ⌘V with secret clipboard.
        let charCombos = secret.lowercased().map { KeyCombo(key: String($0)) }
        rig.executor.enqueue(.key(charCombos))
        rig.executor.enqueue(.key([KeyCombo(modifiers: [.command], key: "s")]))
        rig.executor.enqueue(.key([KeyCombo(modifiers: [.command], key: "v")]))
        await rig.executor.drain()
        XCTAssertTrue(rig.delegate.failures.isEmpty)

        // 4b. `key` pressing ⌘V in Terminal where clipboard is read for consent card!
        rig.resolver.appName = "Terminal"
        rig.resolver.bundleID = "com.apple.Terminal"
        currentClipboard = ActuationClipboard(changeCount: 2) { "echo \(secret)" }
        rig.executor.enqueue(.key([KeyCombo(modifiers: [.command], key: "v")]))
        await rig.executor.drain()
        XCTAssertTrue(rig.delegate.failures.isEmpty)
        rig.resolver.appName = "Mail"
        rig.resolver.bundleID = "com.apple.mail"

        // 5. `open` with URL query, fragment, user:pass, spaces, uppercase schemes, `%20`, and local file paths.
        rig.executor.enqueue(.open("https://admin:\(secret)@example.invalid/inbox?token=\(secret)#\(secret)"))
        rig.executor.enqueue(.open("HTTPS://user:\(secret)@example.invalid/page?q=\(secret)%20word#frag%20\(secret)"))
        rig.executor.enqueue(.open("example.invalid/docs?q=\(secret)#\(secret)"))
        rig.executor.enqueue(.open("example.invalid/szukaj?q=tajne \(secret)"))
        rig.executor.enqueue(.open("/tmp/\(secret)/report.pdf"))
        rig.executor.enqueue(.open("~/Documents/\(secret).txt"))
        rig.executor.enqueue(.open("file:///tmp/\(secret)/archive.zip"))
        rig.executor.enqueue(.open("mailto:\(secret)@example.invalid?body=\(secret)"))
        rig.executor.enqueue(.open("mailto:?subject=Hej&body=tajne \(secret)"))
        rig.executor.enqueue(.open("sms:600100200&body=tajne \(secret)"))
        rig.executor.enqueue(.open("tel: 600 100 \(secret)"))
        rig.executor.enqueue(.open("TEL:600%20100%20\(secret)"))
        rig.executor.enqueue(.open("MyCustom://open?q=tajne \(secret)"))
        rig.executor.enqueue(.open("not a url? \(secret)"))
        await rig.executor.drain()
        XCTAssertTrue(rig.delegate.failures.isEmpty)

        // 6. `drag` from element with secret filename to Kosz.
        rig.executor.enqueue(.drag(from: .element(25), to: .element(12)))
        await rig.executor.drain()
        XCTAssertTrue(rig.delegate.failures.isEmpty)

        // 7. Password fields via click, set, and type (with secret embedded in field label).
        rig.executor.enqueue(.click(.element(21), button: .left, count: 1, modifiers: []))
        rig.executor.enqueue(.click(.element(22), button: .left, count: 1, modifiers: []))
        rig.executor.enqueue(.click(.element(23), button: .left, count: 1, modifiers: []))
        rig.executor.enqueue(.click(.element(24), button: .left, count: 1, modifiers: []))
        await rig.executor.drain()
        XCTAssertTrue(rig.delegate.failures.isEmpty)

        rig.executor.enqueue(.set(.element(21), secret))
        await rig.executor.drain()
        _ = rig.executor.takeFeedback() // clear batchDrop after password refusal

        currentFocused = ActuationAX.FocusedField(
            element: fieldHandle, role: "AXSecureTextField", security: .secure, labels: ["Password \(secret)"]
        )
        rig.executor.enqueue(.type(secret))
        await rig.executor.drain()
        _ = rig.executor.takeFeedback()

        // Field whose live label equals typed text.
        currentFocused = ActuationAX.FocusedField(
            element: fieldHandle, role: "AXTextField", security: .notSecure, labels: [secret]
        )
        rig.executor.enqueue(.type(secret))
        await rig.executor.drain()

        // 8. `say`, `confirm`, and `annotate` carrying the secret.
        rig.executor.enqueue(.say(secret))
        rig.executor.enqueue(.confirm("Send \(secret)?"))
        rig.executor.enqueue(.annotate(Annotation(kind: .note, target: .element(20), label: secret)))
        await rig.executor.drain()

        let entries = rig.executor.stepLog.entries
        let summary = rig.executor.stepLog.formattedForSuccessor()
        XCTAssertGreaterThanOrEqual(entries.count, 20)

        // Verify ZERO leakage of the secret word (or even any substring of it) in any record or formatted output.
        for entry in entries {
            let target = entry.target ?? ""
            XCTAssertFalse(target.localizedCaseInsensitiveContains(secret), "secret leaked in target: \(entry)")
            XCTAssertFalse(entry.englishSummaryLine.localizedCaseInsensitiveContains(secret), "secret leaked in line: \(entry.englishSummaryLine)")
            XCTAssertNil(entry.englishSummaryLine.range(of: #"#\d+"#, options: .regularExpression), "element id leaked: \(entry.englishSummaryLine)")
        }
        XCTAssertFalse(summary.localizedCaseInsensitiveContains(secret), "secret leaked in summary:\n\(summary)")
        XCTAssertFalse(summary.localizedCaseInsensitiveContains("quartz"), "secret prefix leaked in summary:\n\(summary)")
        XCTAssertFalse(summary.localizedCaseInsensitiveContains("velvet"), "secret suffix leaked in summary:\n\(summary)")

        // Verify expected positive sanitized descriptions ARE present.
        XCTAssertTrue(summary.contains("Typed text into field \"Title\""))
        XCTAssertTrue(summary.contains("Pressed keys"))
        XCTAssertTrue(summary.contains("Pressed ⌘S"))
        XCTAssertTrue(summary.contains("Pressed ⌘V"))
        XCTAssertTrue(summary.contains("Opened https://example.invalid/inbox"))
        XCTAssertTrue(summary.contains("Opened example.invalid/docs"))
        XCTAssertTrue(summary.contains("Opened local file"))
        XCTAssertTrue(summary.contains("Dragged item to \"Kosz\" [delete]"))
        XCTAssertTrue(summary.contains("password field"))
    }

    func testStepLogPersistsAcrossFreezeAndResetsOnNewTask() async throws {
        let rig = try makeRig()
        defer { rig.cleanup() }

        rig.executor.enqueue(.click(.element(13), button: .left, count: 1, modifiers: []))
        await rig.executor.drain()
        XCTAssertEqual(rig.executor.stepLog.entries.count, 1)

        await rig.executor.freeze()
        XCTAssertEqual(rig.executor.stepLog.entries.count, 1, "freeze must NOT clear step log")

        rig.executor.unfreeze()
        XCTAssertEqual(rig.executor.stepLog.entries.count, 1, "unfreeze must NOT clear step log")

        rig.executor.taskEnded()
        XCTAssertTrue(rig.executor.stepLog.isEmpty, "new task boundary clears step log")
    }

    func testUnknownCriticalEntrySurvivesFortyFiveSubsequentActionsInExecutor() async throws {
        let rig = try makeRig()
        defer { rig.cleanup() }

        let sendGate = Gate()
        var clicks = 0
        rig.executor.inputHooksForTesting?.click = { _, _, _, _ in
            clicks += 1
            if clicks == 1 {
                await sendGate.enterAndWait()
            }
        }
        rig.delegate.onConfirm = { _ in true }

        // Dispatch a risky Send click and interrupt it after dispatch via cancelAll() -> `.unknown` `.send`.
        rig.executor.enqueue(.click(.element(9), button: .left, count: 1, modifiers: []))
        await sendGate.waitUntilEntered()
        rig.executor.cancelAll()
        sendGate.open()

        XCTAssertTrue(rig.executor.stepLog.hasUnknownCriticalOutcome)

        // Now perform 45 normal actions in the same task.
        for _ in 0..<45 {
            rig.executor.enqueue(.click(.element(13), button: .left, count: 1, modifiers: []))
        }
        await rig.executor.drain()

        XCTAssertEqual(rig.executor.stepLog.entries.count, ActionStepLog.maxEntries)
        XCTAssertTrue(rig.executor.stepLog.hasUnknownCriticalOutcome, "unknown send must never be silently evicted")
        XCTAssertEqual(rig.executor.stepLog.unknownCriticalSteps.first?.consentOperation, .send)
    }

    // MARK: - K4: Pause and Stop (cancelAll) during freeze

    func testK4StopDuringFreezeAbortsInFlightAndReturnsImmediately() async throws {
        let rig = try makeRig()
        defer { rig.cleanup() }

        let clickGate = Gate()
        rig.executor.inputHooksForTesting?.click = { _, _, _, _ in
            await clickGate.enterAndWait()
        }

        rig.executor.enqueue(.click(.element(13), button: .left, count: 1, modifiers: []))
        await clickGate.waitUntilEntered()

        let freezeTask = Task { await rig.executor.freeze() }
        await Task.yield()

        // User presses Stop/Esc while freeze is waiting (without advancing the 15 s clock!).
        await rig.freezeClock.waitUntilWaiterRegistered()
        rig.executor.cancelAll()
        await waitUntil("freeze finishes after Stop") { rig.executor.isIdle }
        await freezeTask.value

        XCTAssertEqual(rig.freezeClock.nowSeconds, 0, "Stop must end freeze immediately without waiting 15 s")
        XCTAssertTrue(rig.executor.isFrozen, "cancelAll during freeze keeps executor frozen until unfreeze/taskEnded")
        XCTAssertEqual(rig.executor.stepLog.entries.count, 1)
        XCTAssertEqual(rig.executor.stepLog.entries[0].outcome, .unknown, "dispatched action cancelled mid-flight is unknown")

        // Late release of hung click must do nothing.
        clickGate.open()
        await Task.yield()
        XCTAssertEqual(rig.executor.stepLog.entries.count, 1)
        XCTAssertEqual(rig.executor.stepLog.entries[0].outcome, .unknown)
    }

    func testK4PauseBeforeAndDuringFreezeWorksCleanly() async throws {
        let rig = try makeRig()
        defer { rig.cleanup() }

        var clicks = 0
        rig.executor.inputHooksForTesting?.click = { _, _, _, _ in clicks += 1 }

        // Pause before freeze with actions waiting in the queue: freeze must drop them and return at once.
        rig.executor.isPaused = true
        rig.executor.enqueue(.click(.element(13), button: .left, count: 1, modifiers: []))
        rig.executor.enqueue(.click(.element(13), button: .left, count: 1, modifiers: []))
        await Task.yield()

        await rig.executor.freeze()
        XCTAssertEqual(clicks, 0)
        XCTAssertTrue(rig.executor.isPaused)
        XCTAssertTrue(rig.executor.isFrozen)
        XCTAssertTrue(rig.executor.stepLog.entries.isEmpty)

        // Unfreezing while still paused keeps new actions paused until isPaused = false.
        rig.executor.unfreeze()
        rig.executor.enqueue(.click(.element(13), button: .left, count: 1, modifiers: []))
        await Task.yield()
        XCTAssertEqual(clicks, 0, "executor is still paused")

        rig.executor.isPaused = false
        await rig.executor.drain()
        XCTAssertEqual(clicks, 1)
    }

    // MARK: - K5: drain() and cancelAll() unchanged

    func testK5DrainAndCancelAllBehaveAsBefore() async throws {
        let rig = try makeRig()
        defer { rig.cleanup() }

        var clicks = 0
        rig.executor.inputHooksForTesting?.click = { _, _, _, _ in clicks += 1 }

        // drain() executes all queued actions in order.
        rig.executor.enqueue(.click(.element(13), button: .left, count: 1, modifiers: []))
        rig.executor.enqueue(.click(.element(13), button: .left, count: 1, modifiers: []))
        await rig.executor.drain()
        XCTAssertEqual(clicks, 2)
        XCTAssertFalse(rig.executor.isFrozen)

        // cancelAll() interrupts in-flight and drops queue without freezing the executor.
        let gate = Gate()
        rig.executor.inputHooksForTesting?.click = { _, _, _, _ in
            clicks += 1
            if clicks == 3 { await gate.enterAndWait() }
        }
        rig.executor.enqueue(.click(.element(13), button: .left, count: 1, modifiers: []))
        rig.executor.enqueue(.click(.element(13), button: .left, count: 1, modifiers: []))
        await gate.waitUntilEntered()

        rig.executor.cancelAll()
        gate.open()
        await rig.executor.drain()
        XCTAssertEqual(clicks, 3)
        XCTAssertFalse(rig.executor.isFrozen, "cancelAll outside freeze must not freeze")

        // New actions still run immediately after cancelAll().
        rig.executor.enqueue(.click(.element(13), button: .left, count: 1, modifiers: []))
        await rig.executor.drain()
        XCTAssertEqual(clicks, 4)
    }

    // MARK: - B1: Dispatched critical parts record `.unknown` across all error/decline paths

    func testB1CompoundShortcutsAndRepeatsAndMessagingNewlinesRecordUnknownAfterDispatch() async throws {
        // 1. Mail: `key ⌘Return, ⌘Q` -> approve ⌘Return (dispatched!), decline ⌘Q -> `.unknown` `.send`.
        do {
            let rig = try makeRig(appName: "Mail", bundleID: "com.apple.mail")
            defer { rig.cleanup() }
            var promptCount = 0
            rig.delegate.onConfirm = { _ in
                promptCount += 1
                return promptCount == 1
            }
            rig.executor.enqueue(.key([
                KeyCombo(modifiers: [.command], key: "return"),
                KeyCombo(modifiers: [.command], key: "q"),
            ]))
            await rig.executor.drain()
            XCTAssertEqual(rig.executor.stepLog.entries.count, 1)
            let entry = rig.executor.stepLog.entries[0]
            XCTAssertEqual(entry.outcome, .unknown)
            XCTAssertEqual(entry.consentOperation, .send)
            XCTAssertTrue(rig.executor.stepLog.hasUnknownCriticalOutcome)
        }

        // 2. Mail: `key ⌘Return, ⌘W` -> unseen system dialog appears after ⌘Return -> `.unknown` `.send`.
        do {
            let rig = try makeRig(appName: "Mail", bundleID: "com.apple.mail")
            defer { rig.cleanup() }
            rig.delegate.onConfirm = { _ in true }
            var systemDialogActive = false
            rig.executor.consentEnvironmentForTesting?.frontmostApp = {
                if systemDialogActive {
                    return (pid: 7777, name: "UserNotificationCenter", bundleID: "com.apple.UserNotificationCenter")
                }
                return (pid: rig.resolver.pid, name: rig.resolver.appName, bundleID: rig.resolver.bundleID)
            }
            var pressed = 0
            rig.executor.inputHooksForTesting?.press = { _ in
                pressed += 1
                if pressed == 1 {
                    // Simulate an unseen macOS SecurityAgent system prompt popping up right after ⌘Return.
                    systemDialogActive = true
                }
            }
            rig.executor.enqueue(.key([
                KeyCombo(modifiers: [.command], key: "return"),
                KeyCombo(modifiers: [.command], key: "w"),
            ]))
            await rig.executor.drain()
            XCTAssertEqual(pressed, 1)
            XCTAssertEqual(rig.executor.stepLog.entries.count, 1)
            let entry = rig.executor.stepLog.entries[0]
            XCTAssertEqual(entry.outcome, .unknown)
            XCTAssertEqual(entry.consentOperation, .send)
            XCTAssertTrue(rig.executor.stepLog.hasUnknownCriticalOutcome)
        }

        // 3. Finder: `⌘Delete ×2` -> approve 1st (dispatched!), decline 2nd -> `.unknown` `.delete`.
        do {
            let rig = try makeRig(appName: "Finder", bundleID: "com.apple.finder")
            defer { rig.cleanup() }
            var promptCount = 0
            rig.delegate.onConfirm = { _ in
                promptCount += 1
                return promptCount == 1
            }
            rig.executor.enqueue(.key([KeyCombo(modifiers: [.command], key: "delete", repeatCount: 2)]))
            await rig.executor.drain()
            XCTAssertEqual(rig.executor.stepLog.entries.count, 1)
            let entry = rig.executor.stepLog.entries[0]
            XCTAssertEqual(entry.outcome, .unknown)
            XCTAssertEqual(entry.consentOperation, .delete)
            XCTAssertTrue(rig.executor.stepLog.hasUnknownCriticalOutcome)
        }

        // 4. Messages: `type "\n\n"` -> approve 1st Return (dispatched!), decline 2nd Return -> `.unknown` `.send`.
        do {
            let rig = try makeRig(appName: "Messages", bundleID: "com.apple.MobileSMS")
            defer { rig.cleanup() }
            var promptCount = 0
            rig.delegate.onConfirm = { _ in
                promptCount += 1
                return promptCount == 1
            }
            rig.executor.enqueue(.type("\n\n"))
            await rig.executor.drain()
            XCTAssertEqual(rig.executor.stepLog.entries.count, 1)
            let entry = rig.executor.stepLog.entries[0]
            XCTAssertEqual(entry.outcome, .unknown)
            XCTAssertEqual(entry.consentOperation, .send)
            XCTAssertTrue(rig.executor.stepLog.hasUnknownCriticalOutcome)
        }
    }

    func testB1PreDispatchStopsRecordFailedNotUnknown() async throws {
        // 1. Messages `type "\n"`: Return approved, then frontmost app changes before `type` posts -> `.failed`, NOT `.unknown`.
        do {
            let rig = try makeRig(appName: "Messages", bundleID: "com.apple.MobileSMS")
            defer { rig.cleanup() }
            var typedCount = 0
            rig.executor.inputHooksForTesting?.type = { _ in typedCount += 1 }
            var captureCount = 0
            let originalCapture = rig.executor.consentEnvironmentForTesting!.captureSnapshot
            rig.executor.consentEnvironmentForTesting?.captureSnapshot = { request in
                captureCount += 1
                // Second capture is verifyLiveConsent inside confirmApproval right before posting Return.
                if captureCount == 2 { return .unverifiable(.changed) }
                return await originalCapture(request)
            }
            rig.delegate.onConfirm = { _ in true }
            rig.executor.enqueue(.type("\n"))
            await rig.executor.drain()
            XCTAssertEqual(typedCount, 0)
            XCTAssertEqual(rig.executor.stepLog.entries.count, 1)
            XCTAssertEqual(rig.executor.stepLog.entries[0].outcome, .failed)
            XCTAssertFalse(rig.executor.stepLog.hasUnknownCriticalOutcome)
        }

        // 2. Drag stopped before mouse-down (verification fails before press) -> `.failed`, NOT `.unknown`.
        do {
            let rig = try makeRig()
            defer { rig.cleanup() }
            var dragged = 0
            rig.executor.inputHooksForTesting?.drag = { _, _, _, _ in dragged += 1 }
            var captureCount = 0
            let originalCapture = rig.executor.consentEnvironmentForTesting!.captureSnapshot
            rig.executor.consentEnvironmentForTesting?.captureSnapshot = { request in
                captureCount += 1
                if captureCount == 2 { return .unverifiable(.changed) }
                return await originalCapture(request)
            }
            rig.delegate.onConfirm = { _ in true }
            rig.executor.enqueue(.drag(from: .element(11), to: .element(12)))
            await rig.executor.drain()
            XCTAssertEqual(dragged, 0)
            XCTAssertEqual(rig.executor.stepLog.entries.count, 1)
            XCTAssertEqual(rig.executor.stepLog.entries[0].outcome, .failed)
            XCTAssertFalse(rig.executor.stepLog.hasUnknownCriticalOutcome)
        }

        // 3. `open` failing before launch (`notFound`) -> `.failed`, NOT `.unknown`.
        do {
            let rig = try makeRig()
            defer { rig.cleanup() }
            rig.executor.inputHooksForTesting?.openTarget = { target, _ in
                throw AppLauncherError.notFound(target, suggestions: [])
            }
            rig.executor.enqueue(.open("NoSuchApp"))
            await rig.executor.drain()
            XCTAssertEqual(rig.executor.stepLog.entries.count, 1)
            XCTAssertEqual(rig.executor.stepLog.entries[0].outcome, .failed)
        }
    }

    // MARK: - W1, W3, W4, and AXPress timeout

    func testW1CancelOrFreezeBeforeConfirmationTaskStartsNeverCallsDelegate() async throws {
        let rig = try makeRig()
        defer { rig.cleanup() }
        // Synchronously cancel as soon as `captureSnapshot` completes, racing the confirmation Task start.
        let originalCapture = rig.executor.consentEnvironmentForTesting!.captureSnapshot
        rig.executor.consentEnvironmentForTesting?.captureSnapshot = { request in
            let result = await originalCapture(request)
            Task { @MainActor in await rig.executor.freeze() }
            return result
        }
        rig.executor.enqueue(.click(.element(9), button: .left, count: 1, modifiers: []))
        await waitUntil("freeze completes") { rig.executor.isFrozen && rig.executor.isIdle }
        // Confirm must never arrive AFTER `dismissed`.
        if let dismissIndex = rig.delegate.events.firstIndex(of: "dismissed"),
           let confirmIndex = rig.delegate.events.firstIndex(of: "confirm") {
            XCTAssertLessThan(confirmIndex, dismissIndex, "confirmation must never be called after dismissal")
        }
    }

    func testW3WarningDialogOKSubmitIsHandoffCritical() async throws {
        let rig = try makeRig()
        defer { rig.cleanup() }
        rig.resolver.elements[30] = UIElementInfo(
            id: 30, role: "AXButton", label: "OK",
            frame: CGRect(x: 400, y: 300, width: 80, height: 32),
            dialog: "Permanently delete 5 files? This cannot be undone."
        )
        let clickGate = Gate()
        rig.executor.inputHooksForTesting?.click = { _, _, _, _ in
            await clickGate.enterAndWait()
        }
        rig.delegate.onConfirm = { _ in true }

        rig.executor.enqueue(.click(.element(30), button: .left, count: 1, modifiers: []))
        await clickGate.waitUntilEntered()

        let freezeTask = Task { await rig.executor.freeze() }
        await rig.freezeClock.waitUntilWaiterRegistered()
        rig.freezeClock.advance(by: 15)
        await freezeTask.value
        clickGate.open()

        XCTAssertEqual(rig.executor.stepLog.entries.count, 1)
        let entry = rig.executor.stepLog.entries[0]
        XCTAssertEqual(entry.target, "OK")
        XCTAssertEqual(entry.outcome, .unknown)
        XCTAssertEqual(entry.consentOperation, .submit)
        XCTAssertTrue(rig.executor.stepLog.hasUnknownCriticalOutcome)
    }

    func testW4After15sTimeoutLateActionDispatchesNoFurtherEventsEvenAfterUnfreeze() async throws {
        let rig = try makeRig()
        defer { rig.cleanup() }

        let firstKeyGate = Gate()
        var pressedCombos: [[KeyCombo]] = []
        rig.executor.inputHooksForTesting?.press = { combos in
            pressedCombos.append(combos)
            if pressedCombos.count == 1 {
                await firstKeyGate.enterAndWait()
            }
        }

        // Compound key: ⌘S hangs past 15 s freeze timeout, then ⌘W must NEVER run even after unfreeze!
        rig.executor.enqueue(.key([
            KeyCombo(modifiers: [.command], key: "s"),
            KeyCombo(modifiers: [.command], key: "w"),
        ]))
        await firstKeyGate.waitUntilEntered()

        let freezeTask = Task { await rig.executor.freeze() }
        await rig.freezeClock.waitUntilWaiterRegistered()
        rig.freezeClock.advance(by: 15)
        await freezeTask.value

        XCTAssertEqual(rig.executor.stepLog.entries.count, 1)
        XCTAssertEqual(rig.executor.stepLog.entries[0].outcome, .unknown)

        // Unfreeze for the successor, then release the stale hung ⌘S from the old generation.
        rig.executor.unfreeze()
        firstKeyGate.open()
        await Task.yield()
        await Task.yield()

        XCTAssertEqual(pressedCombos.count, 1, "stale timed-out action must never post its second key")
        XCTAssertEqual(rig.executor.stepLog.entries.count, 1)
        XCTAssertEqual(rig.executor.stepLog.entries[0].outcome, .unknown)
    }

    func testW4ConfirmationArisingDuringFreezeNeverReachesDelegate() async throws {
        let rig = try makeRig()
        defer { rig.cleanup() }

        let captureGate = Gate()
        var clicks = 0
        rig.executor.inputHooksForTesting?.click = { _, _, _, _ in clicks += 1 }
        let originalCapture = rig.executor.consentEnvironmentForTesting!.captureSnapshot
        rig.executor.consentEnvironmentForTesting?.captureSnapshot = { request in
            await captureGate.enterAndWait()
            return await originalCapture(request)
        }

        // Risky Send click enters captureSnapshot (before confirmation prompt is shown).
        rig.executor.enqueue(.click(.element(9), button: .left, count: 1, modifiers: []))
        await captureGate.waitUntilEntered()

        let freezeTask = Task { await rig.executor.freeze() }
        await rig.freezeClock.waitUntilWaiterRegistered()

        // Capture finishes while freeze is active: confirmation must NOT be sent to delegate.
        captureGate.open()
        await freezeTask.value

        XCTAssertEqual(rig.delegate.prompts.count, 0, "no confirmation may reach delegate during freeze")
        XCTAssertEqual(clicks, 0)
        XCTAssertEqual(rig.executor.stepLog.entries.count, 1)
        XCTAssertEqual(rig.executor.stepLog.entries[0].outcome, .notExecuted)
        XCTAssertEqual(rig.executor.stepLog.entries[0].consentOperation, .send)
        XCTAssertFalse(rig.executor.stepLog.hasUnknownCriticalOutcome)
    }

    func testW4PartialTextBeforeStopRecordsUnknown() async throws {
        let field1 = AXUIElementCreateApplication(4242)
        let field2 = AXUIElementCreateApplication(4243)
        var focusReads = 0
        let rig = try makeRig(focusedField: {
            focusReads += 1
            // First focus reads are ordinary field "Username"; after Tab, focus lands on a password field!
            if focusReads <= 2 {
                return ActuationAX.FocusedField(element: field1, role: "AXTextField", security: .notSecure, labels: ["Username"])
            }
            return ActuationAX.FocusedField(element: field2, role: "AXSecureTextField", security: .secure, labels: ["Password"])
        })
        defer { rig.cleanup() }

        var typedChunks: [String] = []
        rig.executor.inputHooksForTesting?.type = { chunk in typedChunks.append(chunk) }

        rig.executor.enqueue(.type("alice\tQUARTZ4918VELVET"))
        await rig.executor.drain()

        XCTAssertEqual(typedChunks, ["alice\t"])
        XCTAssertEqual(rig.executor.stepLog.entries.count, 1)
        let entry = rig.executor.stepLog.entries[0]
        XCTAssertEqual(entry.kind, .type)
        XCTAssertEqual(entry.outcome, .unknown, "partially sent text followed by stop must record unknown")
        XCTAssertFalse(entry.englishSummaryLine.contains("QUARTZ4918VELVET"))
    }

    func testAXPressMenuTimeoutRecordsUnknownNotSucceeded() async throws {
        let rig = try makeRig()
        defer { rig.cleanup() }
        let menuHandle = AXUIElementCreateApplication(4242)
        rig.resolver.elements[40] = UIElementInfo(
            id: 40, role: "AXMenuItem", label: "Delete",
            frame: CGRect(x: 200, y: 80, width: 140, height: 24)
        )
        rig.resolver.axElements[40] = menuHandle
        rig.executor.consentEnvironmentForTesting?.hits = { _, _ in true }
        rig.executor.consentEnvironmentForTesting?.elementIdentity = { _ in
            ActuationAX.Identity(role: "AXMenuItem", title: "Delete", description: nil, enabled: true)
        }
        rig.executor.consentEnvironmentForTesting?.pressMenuItem = { _ in .timedOut }
        rig.delegate.onConfirm = { _ in true }

        rig.executor.enqueue(.click(.element(40), button: .left, count: 1, modifiers: []))
        await rig.executor.drain()

        XCTAssertEqual(rig.executor.stepLog.entries.count, 1)
        let entry = rig.executor.stepLog.entries[0]
        XCTAssertEqual(entry.target, "Delete")
        XCTAssertEqual(entry.outcome, .unknown, "AXPress timeout (.cannotComplete) must record unknown")
        XCTAssertEqual(entry.consentOperation, .delete)
        XCTAssertTrue(rig.executor.stepLog.hasUnknownCriticalOutcome)
    }

    // MARK: What the second audit found

    /// The real `InputController`, with the events caught.
    private func realInput(_ rig: Rig, pasteboard: NSPasteboard) -> (executor: ActionExecutor, posted: () -> Int) {
        let input = InputController()
        var posted = 0
        input.postForTesting = { _ in posted += 1 }
        input.pasteboardForTesting = pasteboard
        input.textProbeForTesting = { nil }
        input.pasteLandingForTesting = {}
        let executor = ActionExecutor(resolver: rig.resolver, overlay: FakeOverlay(), settings: rig.settings, input: input,
                                      prewarmLauncher: false)
        executor.delegate = rig.delegate
        executor.consentEnvironmentForTesting = rig.executor.consentEnvironmentForTesting
        var hooks = rig.executor.inputHooksForTesting
        hooks?.type = nil
        hooks?.press = nil
        hooks?.willPaste = nil
        executor.inputHooksForTesting = hooks
        return (executor, { posted })
    }

    func testAPasteRefusedBeforeItsKeyIsNoUnknownSend() async throws {
        let rig = try makeRig(appName: "Messages", bundleID: "com.apple.MobileSMS")
        defer { rig.cleanup() }
        let board = NSPasteboard(name: .init("freeze-tests-\(UUID())"))
        defer { board.releaseGlobally() }
        board.clearContents()
        let item = NSPasteboardItem()
        item.setString("x", forType: .string)
        item.setData(Data(), forType: .init("org.nspasteboard.ConcealedType"))
        board.writeObjects([item])
        let (executor, posted) = realInput(rig, pasteboard: board)
        executor.enqueue(.type(String(repeating: "a long text ", count: 40) + "\n"))
        await executor.drain()
        XCTAssertEqual(posted(), 0, "a secret on the clipboard is never replaced, so nothing is pasted")
        XCTAssertEqual(executor.stepLog.entries.count, 1)
        XCTAssertFalse(executor.stepLog.hasUnknownCriticalOutcome, executor.stepLog.formattedForSuccessor())
    }

    func testAReturnOnAnUnreadablePageIsLoggedLikeItsQuestion() async throws {
        let rig = try makeRig(appName: "Safari", bundleID: "com.apple.Safari")
        defer { rig.cleanup() }
        let focus = try XCTUnwrap(rig.executor.consentEnvironmentForTesting?.keyFocus)
        rig.executor.consentEnvironmentForTesting?.keyFocus = { readsPage in
            var result = await focus(readsPage)
            if readsPage { result.page = FocusedPage() }
            return result
        }
        rig.delegate.onConfirm = { _ in true }
        let gate = Gate()
        rig.executor.inputHooksForTesting?.press = { _ in await gate.enterAndWait() }
        rig.executor.enqueue(.key([KeyCombo(key: "return")]))
        await gate.waitUntilEntered()
        rig.executor.cancelAll()
        gate.open()
        XCTAssertEqual(rig.executor.stepLog.entries.first?.consentOperation, .submit)
        XCTAssertTrue(rig.executor.stepLog.hasUnknownCriticalOutcome, "the page may have been a chat")
    }

    /// A suggestion or a button that repeats typed text doesn't bring it into the list another AI gets.
    func testTypedTextNeverComesBackAsTheNameOfAClickedElement() async throws {
        let rig = try makeRig()
        defer { rig.cleanup() }
        rig.delegate.onConfirm = { _ in true }
        rig.resolver.elements[30] = UIElementInfo(id: 30, role: "AXMenuItem", label: "Szukaj: zwolnienie Anny",
                                                  frame: CGRect(x: 200, y: 120, width: 220, height: 28))
        rig.resolver.elements[31] = UIElementInfo(id: 31, role: "AXButton", label: "Filtry", frame: CGRect(x: 200, y: 160, width: 80, height: 28))
        rig.executor.enqueue(.type("zwolnienie Anny"))
        rig.executor.enqueue(.click(.element(30), button: .left, count: 1, modifiers: []))
        rig.executor.enqueue(.click(.element(31), button: .left, count: 1, modifiers: []))
        await rig.executor.drain()
        var log = rig.executor.stepLog.formattedForSuccessor()
        XCTAssertFalse(log.contains("Anny"), log)
        XCTAssertTrue(log.contains("Filtry"), log)
        // The next task doesn't remember it.
        rig.executor.resetStepLog()
        rig.executor.enqueue(.click(.element(30), button: .left, count: 1, modifiers: []))
        await rig.executor.drain()
        log = rig.executor.stepLog.formattedForSuccessor()
        XCTAssertTrue(log.contains("Szukaj"), log)
    }
}
