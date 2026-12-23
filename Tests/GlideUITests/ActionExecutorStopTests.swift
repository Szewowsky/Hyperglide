import AppKit
import GlideCore
import GlideTestSupport
import XCTest
@testable import Glide

/// The app's executor when its delegate cancels the queue from `executorWillPerform`: the announced action must not
/// happen. Only actions without mouse, keyboard or other apps.
@MainActor
final class ActionExecutorStopTests: XCTestCase {
    private final class Screen: ElementResolving {
        let currentCanvas = Canvas(displayFrame: CGRect(x: 0, y: 0, width: 1200, height: 900), size: CGSize(width: 1200, height: 900))
        var lastObservation: ScreenObservation? { nil }
        func resolve(elementID: Int) -> ResolvedElement? {
            let info = UIElementInfo(id: elementID, role: "AXButton", label: "Send", frame: CGRect(x: 300, y: 240, width: 120, height: 44))
            return ResolvedElement(info: info, axElement: nil, pid: 0)
        }
    }

    private final class Overlay: OverlayPresenting {
        private(set) var drawn = 0
        private(set) var cleared = 0
        func showAnnotation(_ annotation: ResolvedAnnotation) -> UUID { drawn += 1; return UUID() }
        func removeAnnotation(_ id: UUID) {}
        func clearAnnotations() { cleared += 1 }
        func moveAgentCursor(to point: CGPoint, duration: TimeInterval) {}
        func showClickRipple(at point: CGPoint) {}
        func hideAgentCursor() {}
        func setWorking(_ working: Bool) {}
    }

    private final class Delegate: ActionExecutorDelegate {
        var onAnnounce: () -> Void = {}
        private(set) var announced = 0
        private(set) var said: [String] = []
        private(set) var questions = 0
        func executorWillPerform(_ action: Action, description: String) {
            announced += 1
            onAnnounce()
        }
        func executorDidFail(_ action: Action, error: String) {}
        func executorNeedsConfirmation(_ message: String) async -> Bool { questions += 1; return true }
        func executorDidSay(_ text: String) { said.append(text) }
    }

    func testInstantKeysRefuseAChangedRecipientBeforePosting() async throws {
        let suite = "app.glide.tests.instant-target-\(UUID())"
        let defaults = try XCTUnwrap(InMemoryDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        let executor = ActionExecutor(resolver: Screen(), overlay: Overlay(), settings: settings, prewarmLauncher: false)
        let delegate = Delegate()
        executor.delegate = delegate
        var hooks = ActuationInputHooks()
        hooks.press = { _ in XCTFail("No shortcut should be posted") }
        hooks.unknownKeys = { _ in [] }
        executor.inputHooksForTesting = hooks
        var env = ActuationConsentEnvironment.live
        env.ownPID = { 900 }
        env.captureSnapshot = { _ in XCTFail("Wrong app"); return .unverifiable(.changed) }
        for key in ["v", "c", "s", "a"] {
            env.frontmostApp = { (101, "First", "example.first") }
            executor.consentEnvironmentForTesting = env
            executor.enqueueInstant(.key([KeyCombo(modifiers: [.command], key: key)]))
            env.frontmostApp = { (102, "Second", "example.second") }
            executor.consentEnvironmentForTesting = env
            await executor.drain()
            XCTAssertTrue(executor.takeFeedback().contains(ConsentGuard.stopMessage(for: .changed)), key)
        }
        XCTAssertEqual(delegate.questions, 0)
    }

    func testAnActionCancelledAsItIsAnnouncedNeverHappens() async throws {
        let suite = "app.glide.tests.stop-\(UUID())"
        let defaults = try XCTUnwrap(InMemoryDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let overlay = Overlay()
        let screen = Screen()
        let delegate = Delegate()
        let executor = ActionExecutor(resolver: screen, overlay: overlay, settings: AppSettings(defaults: defaults), prewarmLauncher: false)
        executor.delegate = delegate
        guard case let .action(circle)? = ActionParser.parse(line: "circle #8") else { return XCTFail("circle #8") }
        let actions: [Action] = [circle, .clearAnnotations, .say("SECRET-A"), .confirm("Send it?")]

        delegate.onAnnounce = { executor.cancelAll() }
        for (index, action) in actions.enumerated() {
            executor.enqueue(action)
            await executor.drain() // `cancelAll` ends it.
            XCTAssertEqual(delegate.announced, index + 1)
        }
        XCTAssertEqual(overlay.drawn, 0)
        XCTAssertEqual(overlay.cleared, 0)
        XCTAssertEqual(delegate.said, [])
        XCTAssertEqual(delegate.questions, 0)

        delegate.onAnnounce = {}
        for action in actions { executor.enqueue(action) }
        await executor.drain()
        XCTAssertEqual(overlay.drawn, 1, "and without a stop they all do")
        XCTAssertEqual(overlay.cleared, 1)
        XCTAssertEqual(delegate.said, ["SECRET-A"])
        XCTAssertEqual(delegate.questions, 1)
    }

    /// `open` reaches the system only after waits: the approval question, or the address bar that never took focus
    /// (then the page opens in a new tab). A Stop (`cancelAll` cancels the worker) during that wait must
    /// open nothing, even when the answer still comes back. The system call is a fake that only counts.
    func testALauncherCallAfterAStopOpensNothing() async {
        @MainActor final class Calls {
            var opened = 0
            var asked = 0
        }
        let calls = Calls()
        let launcher = AppLauncher()
        launcher.openURLForTesting = { _, _, completion in
            calls.opened += 1
            completion(nil, nil)
        }
        let afterApproval = await Task { @MainActor in
            // An unknown scheme always asks first (`approvalPrompt`).
            try await launcher.open("x-hyperglide-test:stop") { _ in
                calls.asked += 1
                withUnsafeCurrentTask { $0?.cancel() } // the Stop lands while the question is up; the "yes" still returns
            }
        }.result
        let newTab = await Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() } // the Stop lands while the address bar is polled
            return try await launcher.openWebPage(URL(string: "https://example.invalid/")!,
                                                  in: .init(name: "Browser", pid: 0, bundleURL: nil))
        }.result

        XCTAssertEqual(calls.asked, 1)
        for result in [afterApproval, newTab] {
            guard case .failure(let error) = result, error is CancellationError else {
                return XCTFail("expected a cancellation, got \(result)")
            }
        }
        XCTAssertEqual(calls.opened, 0, "nothing reaches the system after a Stop")
    }
}
