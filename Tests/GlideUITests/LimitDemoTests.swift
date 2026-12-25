import AppKit
import Foundation
import XCTest
@testable import Glide
@testable import GlideCore

@MainActor
final class LimitDemoTests: XCTestCase {
    private var fakeUptime: TimeInterval = 1_000

    override func tearDown() {
        AppLocalization.shared.resetToSystem()
        super.tearDown()
    }

    private func makeMouseClickEvent(at uptime: TimeInterval) -> NSEvent? {
        NSEvent.mouseEvent(
            with: .leftMouseUp,
            location: NSPoint(x: 10, y: 10),
            modifierFlags: [],
            timestamp: uptime,
            windowNumber: 0,
            context: nil,
            eventNumber: 1,
            clickCount: 1,
            pressure: 0
        )
    }

    private func makeController(language: InterfaceLanguage = .polish) -> LimitDemoController {
        fakeUptime = 1_000
        let controller = LimitDemoController(
            offscreen: true,
            language: language,
            stepDelay: .zero,
            readinessDelay: .zero
        )
        controller.panel.uptime = { [weak self] in self?.fakeUptime ?? 1_000 }
        controller.panel.currentInputEvent = { [weak self] in
            self.flatMap { $0.makeMouseClickEvent(at: $0.fakeUptime) }
        }
        controller.panel.sleepForHandoverCountdown = { (_: TimeInterval) async throws in
            try await Task.sleep(for: .seconds(3600))
        }
        return controller
    }

    private func waitUntil(timeout: TimeInterval = 5,
                           _ condition: @MainActor () -> Bool,
                           describe: @MainActor () -> String = { "" }) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline {
                let extra = describe()
                XCTFail("Timed out waiting for condition\(extra.isEmpty ? "" : ": \(extra)")")
                return
            }
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    private func diagnosticState(_ demo: LimitDemoController) -> String {
        "phase=\(demo.agent.phase) claude=\(demo.session.claudeSentTexts.count) codex=\(demo.session.codexSentTexts.count) " +
        "offers=\(demo.ui.offersShown.count) lastNotice=\(String(describing: demo.ui.lastNotice)) " +
        "lastError=\(String(describing: demo.ui.lastError)) limit=\(String(describing: demo.agent.activePlanLimit(for: .claude))) " +
        "reqID=\(String(describing: demo.panel.model.handoverRequestID)) panelNotice=\(demo.panel.model.handoverNotice) " +
        "surface=\(demo.panel.model.surface) visible=\(demo.panel.isVisible)"
    }

    private func answerOpenCard(_ controller: LimitDemoController, choice: HandoverChoice) async {
        await waitUntil {
            controller.panel.model.handoverRequestID != nil
                && controller.panel.model.handoverOffer?.readiness == .ready
        }
        // Satisfy the real panel's double 0.4 s guard (from show and from ready).
        fakeUptime += 1.0
        guard let id = controller.panel.model.handoverRequestID else {
            XCTFail("Expected an open handover card request ID")
            return
        }
        controller.panel.model.onHandoverAnswer(id, choice)
    }

    // MARK: - K1: Scenarios through the exact methods the demo window calls

    func testK1AskDeclineThisTaskUntilResetAndClockAdvanceReturn() async {
        let demo = makeController(language: .polish)
        let startTime = demo.clock.now()

        // 1. Task hits limit -> real card opens -> Stop/Decline sends 0 messages to Codex.
        demo.runTaskWithLimit()
        await answerOpenCard(demo, choice: .stop)
        await waitUntil { !demo.agent.phase.isBusy }

        XCTAssertEqual(demo.session.codexSentTexts.count, 0, "Decline must send 0 messages to Codex")
        XCTAssertNotNil(demo.agent.activePlanLimit(for: .claude))
        XCTAssertEqual(demo.settings.model, "sonnet")

        // 2. Next task while limit is active -> asks again immediately (no Claude retry) -> approve thisTaskOnly.
        let claudeBeforeSecond = demo.session.claudeSentTexts.count
        demo.runNextTask()
        await answerOpenCard(demo, choice: .thisTaskOnly)
        await waitUntil({ !demo.agent.phase.isBusy && demo.session.codexSentTexts.count == 1 },
                        describe: { self.diagnosticState(demo) })

        XCTAssertEqual(demo.session.claudeSentTexts.count, claudeBeforeSecond, "Must not retry exhausted Claude")
        guard let handoverPayload = demo.session.codexSentTexts.first else {
            XCTFail("Expected 1 message to Codex, got 0 (\(diagnosticState(demo)))")
            return
        }
        XCTAssertEqual(demo.session.codexSentTexts.count, 1)
        XCTAssertTrue(handoverPayload.contains("<user>"), "Handover payload must carry task instruction")
        XCTAssertTrue(handoverPayload.contains("<screen"), "Handover payload must carry fresh screen")
        XCTAssertTrue(handoverPayload.contains("DemoNotes"), "Handover payload must carry synthetic app name")
        XCTAssertFalse(handoverPayload.contains("secret demo draft text"), "Typed text must be redacted")
        XCTAssertFalse(handoverPayload.contains(L10n.tr("limit_demo.reply.claude_checking")), "Claude prose must not leak")
        XCTAssertNil(demo.settings.activeAgentModelOverride, "thisTaskOnly clears after the task finishes")

        // 3. Another task after thisTaskOnly asks again -> approve untilReset.
        demo.runNextTask()
        await answerOpenCard(demo, choice: .untilReset)
        await waitUntil { !demo.agent.phase.isBusy && demo.session.codexSentTexts.count == 2 }
        XCTAssertNotNil(demo.panel.model.activeSubstitution)

        // 4. Next task under untilReset skips the card and goes straight to Codex.
        let offersBeforeAuto = demo.ui.offersShown.count
        demo.runNextTask()
        await waitUntil { !demo.agent.phase.isBusy && demo.session.codexSentTexts.count == 3 }
        XCTAssertEqual(demo.ui.offersShown.count, offersBeforeAuto, "untilReset must skip the card")

        // 5. Advance clock by 1 h 1 min (past resetsAt + 60 s buffer) -> substitution expires and returns to Claude.
        demo.advanceClockOneHour()
        XCTAssertGreaterThanOrEqual(demo.clock.now().timeIntervalSince(startTime), 3660)
        XCTAssertNil(demo.panel.model.activeSubstitution, "Expired substitution clears from bar")

        let claudeBeforeReturn = demo.session.claudeSentTexts.count
        let codexBeforeReturn = demo.session.codexSentTexts.count
        demo.runNextTask()
        await waitUntil { !demo.agent.phase.isBusy && demo.session.claudeSentTexts.count > claudeBeforeReturn }
        XCTAssertEqual(demo.session.codexSentTexts.count, codexBeforeReturn, "Returned to Claude, not Codex")
        XCTAssertNil(demo.agent.activePlanLimit(for: .claude))
        // 6. Mid-task handover carries all three parts (<completed_steps>, <screen>, <user>) without typed text or Claude prose.
        demo.resetDemo()
        demo.runTaskWithLimit()
        await answerOpenCard(demo, choice: .thisTaskOnly)
        await waitUntil({ !demo.agent.phase.isBusy && demo.session.codexSentTexts.count == 4 },
                        describe: { self.diagnosticState(demo) })
        if let midTaskPayload = demo.session.codexSentTexts.last {
            XCTAssertTrue(midTaskPayload.contains("<user>"), "Mid-task handover must carry user instructions")
            XCTAssertTrue(midTaskPayload.contains("<completed_steps>"), "Mid-task handover must carry step log")
            XCTAssertTrue(midTaskPayload.contains("<screen"), "Mid-task handover must carry fresh screen")
            XCTAssertTrue(midTaskPayload.contains("DemoNotes"), "Mid-task handover must carry synthetic app name")
            XCTAssertFalse(midTaskPayload.contains("secret demo draft text"), "Typed text must be redacted")
            XCTAssertFalse(midTaskPayload.contains(L10n.tr("limit_demo.reply.claude_checking")), "Claude prose must not leak")
        }
        XCTAssertEqual(demo.settings.model, "sonnet", "Configured model never mutates")
    }

    func testK1SuccessorNotReadyUnknownSendNoSuccessorAndAutoMode() async {
        let demo = makeController(language: .english)

        // Successor not ready -> card transitions to .failed and Codex gets 0 messages.
        demo.runSuccessorNotReady()
        await waitUntil {
            if case .failed = demo.panel.model.handoverOffer?.readiness { return true }
            return false
        }
        XCTAssertEqual(demo.session.codexSentTexts.count, 0)
        demo.stopTask()
        await waitUntil { !demo.agent.phase.isBusy }
        XCTAssertEqual(demo.session.codexSentTexts.count, 0)

        // Unknown critical send -> stops BEFORE the card and sends 0 messages to Codex.
        let offersBeforeUnknown = demo.ui.offersShown.count
        demo.runUnknownCriticalSend()
        await waitUntil { !demo.agent.phase.isBusy && demo.ui.lastNotice != nil }
        XCTAssertEqual(demo.ui.offersShown.count, offersBeforeUnknown, "Unknown send must stop before card")
        XCTAssertEqual(demo.session.codexSentTexts.count, 0)
        if case let .unknownCriticalOutcome(operations, _)? = demo.ui.lastNotice {
            XCTAssertEqual(operations, [.send])
        } else {
            XCTFail("Expected .unknownCriticalOutcome, got \(String(describing: demo.ui.lastNotice))")
        }

        // No successor -> no card, 0 messages to Codex, limitReachedNoSuccessor notice.
        let offersBeforeNoSuccessor = demo.ui.offersShown.count
        demo.runWithoutSuccessor()
        await waitUntil({ !demo.agent.phase.isBusy && demo.ui.lastNotice == .limitReachedNoSuccessor(limitedProvider: .claude) },
                        describe: { self.diagnosticState(demo) })
        XCTAssertEqual(demo.ui.offersShown.count, offersBeforeNoSuccessor)
        XCTAssertEqual(demo.session.codexSentTexts.count, 0)
        XCTAssertEqual(demo.panel.model.errorKind, .limitNoSuccessor)

        // Auto mode -> hands over from Claude to Codex without showing the card.
        demo.resetDemo()
        demo.setAutoMode(true)
        XCTAssertTrue(demo.autoModeEnabled)
        XCTAssertEqual(demo.settings.handoverPolicy(for: .claude).mode, .auto)
        let offersBeforeAuto = demo.ui.offersShown.count
        demo.runTaskWithLimit()
        await waitUntil({ !demo.agent.phase.isBusy && demo.session.codexSentTexts.count == 1 },
                        describe: { self.diagnosticState(demo) })
        XCTAssertEqual(demo.ui.offersShown.count, offersBeforeAuto, "Auto mode must not show the card")
        XCTAssertEqual(demo.settings.model, "sonnet")
    }

    /// Whatever is clicked while a model "thinks", the demo goes on: a stopped turn still ends.
    func testClicksDuringATurnNeverLeaveTheDemoStuck() async {
        let clicks: [(String, @MainActor (LimitDemoController) -> Void)] = [
            ("stop", { $0.stopTask() }), ("the same task again", { $0.runTaskWithLimit() }), ("unknown send", { $0.runUnknownCriticalSend() }),
            ("not ready", { $0.runSuccessorNotReady() }), ("no successor", { $0.runWithoutSuccessor() }), ("reset", { $0.resetDemo() }),
        ]
        for (name, click) in clicks {
            let demo = makeController(language: .english)
            demo.runTaskWithLimit()
            await waitUntil { demo.session.claudeSentTexts.count == 1 }
            click(demo)
            demo.resetDemo()
            let codexBefore = demo.session.codexSentTexts.count
            demo.runTaskWithLimit()
            await answerOpenCard(demo, choice: .thisTaskOnly)
            await waitUntil({ !demo.agent.phase.isBusy && demo.session.codexSentTexts.count == codexBefore + 1 },
                            describe: { "\(name): \(self.diagnosticState(demo))" })
        }
    }

    /// "Task with a limit" shows the whole story every time: two steps by Claude, the limit, the card.
    func testTaskWithLimitStartsOverEveryTime() async {
        let demo = makeController(language: .english)
        for choice in [HandoverChoice.stop, .untilReset, .thisTaskOnly] {
            let claude = demo.session.claudeSentTexts.count, offers = demo.ui.offersShown.count, codex = demo.session.codexSentTexts.count
            demo.runTaskWithLimit()
            await answerOpenCard(demo, choice: choice)
            await waitUntil({ !demo.agent.phase.isBusy }, describe: { self.diagnosticState(demo) })
            XCTAssertEqual(demo.session.claudeSentTexts.count, claude + 2, "\(choice)")
            XCTAssertEqual(demo.ui.offersShown.count, offers + 1, "\(choice)")
            XCTAssertEqual(demo.session.codexSentTexts.count, codex + (choice == .stop ? 0 : 1), "\(choice)")
            if choice != .stop { XCTAssertEqual(demo.session.codexSentTexts.last?.contains("DemoNotes"), true) }
        }
    }

    // MARK: - K2: Zero network, zero Keychain, zero disk settings writes

    func testK2IsolationGuardsAndNoDiskWrites() async throws {
        let demo = makeController(language: .polish)

        XCTAssertFalse(demo.keys.usesKeychain)
        XCTAssertNil(demo.keys.environmentKey(for: "openai"))
        XCTAssertNil(demo.settings.privacyMarkerHandler)
        XCTAssertEqual(demo.keychain.callCount, 0)

        let baselineWrites = demo.defaults.writeCount
        XCTAssertGreaterThan(baselineWrites, 0, "Settings writes go to LimitDemoMemoryDefaults")

        demo.runTaskWithLimit()
        await answerOpenCard(demo, choice: .thisTaskOnly)
        await waitUntil { !demo.agent.phase.isBusy && demo.session.codexSentTexts.count == 1 }
        demo.advanceClockOneHour()
        demo.setAutoMode(true)
        demo.resetDemo()

        XCTAssertGreaterThan(demo.defaults.writeCount, baselineWrites, "Demo mutations stay in LimitDemoMemoryDefaults")
        XCTAssertEqual(demo.keychain.callCount, 0, "Demo must never access Keychain storage")

        // Static source guard: LimitDemo.swift must never reference live network, Keychain, disk I/O, shared stores or actuation.
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let demoSource = try String(contentsOf: repoRoot.appendingPathComponent("Sources/Glide/App/LimitDemo.swift"),
                                    encoding: .utf8)
        let stripped = Self.stripComments(from: demoSource)
        let forbidden = [
            "URLSession",
            "SecItem",
            "UserDefaults" + ".standard",
            ": .standard",
            ": .shared",
            "currentClaude(",
            "GlobalHotKey",
            "UserActivityMonitor",
            "AVAudioEngine",
            "SpeechListener",
            "ScreenCapture",
            "CGEvent",
            "AXUIElement",
            "FileManager",
            "AppDelegate("
        ]
        for token in forbidden {
            XCTAssertFalse(stripped.contains(token), "LimitDemo.swift must not reference \(token)")
        }
        XCTAssertFalse(stripped.contains(".write(to:"), "LimitDemo.swift must not write files to disk")
        // A shared store hides best in a default argument: every part that takes one gets the demo's own.
        XCTAssertEqual(Set(stripped.matches(of: #/(\w+)\.shared/#).map { String($0.output.1) }), ["AppLocalization"])
        let panel = try XCTUnwrap(stripped.firstMatch(of: #/CommandPanelController\(([^)]*)\)/#)).output.1
        let orb = try XCTUnwrap(stripped.firstMatch(of: #/OrbController\(([^)]*)\)/#)).output.1
        for part in ["settings: settings", "keys: keys", "studioMode: studioMode", "codexAccounts: ", "defaults: defaults"] {
            XCTAssertTrue(panel.contains(part), "bar: \(part)")
        }
        XCTAssertTrue(orb.contains("defaults: defaults"))
    }

    // MARK: - K3: Release build rejects --limit-demo

    func testK3ReleaseBuildRejectsLimitDemoAndMainGuardsBeforeLaunch() throws {
        XCTAssertTrue(DebugOptions.modeFlags.contains("--limit-demo"))

        let rejected = DebugOptions.releaseRejection(for: ["Hyperglide", "--limit-demo"], isDebugBuild: false)
        XCTAssertNotNil(rejected)
        XCTAssertTrue(rejected?.contains("--limit-demo") == true)
        XCTAssertNil(DebugOptions.releaseRejection(for: ["Hyperglide", "--limit-demo"], isDebugBuild: true))
        XCTAssertNil(DebugOptions.releaseRejection(for: ["Hyperglide"], isDebugBuild: false))

        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let mainSource = try String(contentsOf: repoRoot.appendingPathComponent("Sources/Glide/App/main.swift"),
                                    encoding: .utf8)
        let demoBranch = try XCTUnwrap(mainSource.range(of: "\"--limit-demo\""))
        let guardStart = try XCTUnwrap(mainSource.range(of: "SettingsGuard.start"))
        XCTAssertLessThan(demoBranch.lowerBound, guardStart.lowerBound,
                          "--limit-demo must branch before anything reads the user's settings")
        XCTAssertTrue(mainSource.contains("DebugOptions.releaseRejection"))

        let plURL = repoRoot.appendingPathComponent("Sources/GlideCore/Resources/pl.lproj/Localizable.strings")
        let enURL = repoRoot.appendingPathComponent("Sources/GlideCore/Resources/en.lproj/Localizable.strings")
        let plDict = try XCTUnwrap(NSDictionary(contentsOf: plURL) as? [String: String])
        let enDict = try XCTUnwrap(NSDictionary(contentsOf: enURL) as? [String: String])
        let plKeys = Set(plDict.keys.filter { $0.hasPrefix("limit_demo.") })
        let enKeys = Set(enDict.keys.filter { $0.hasPrefix("limit_demo.") })
        XCTAssertEqual(plKeys, enKeys)
        XCTAssertGreaterThan(plKeys.count, 20)
        for key in plKeys {
            let pl = try XCTUnwrap(plDict[key])
            let en = try XCTUnwrap(enDict[key])
            XCTAssertEqual(pl.components(separatedBy: "%@").count - 1,
                           en.components(separatedBy: "%@").count - 1,
                           "Placeholder mismatch for \(key)")
            XCTAssertFalse(pl.contains("—"), "PL \(key) uses em-dash")
            XCTAssertFalse(en.contains("—"), "EN \(key) uses em-dash")
        }
    }

    private static func stripComments(from source: String) -> String {
        var result = ""
        for line in source.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("//") { continue }
            result.append(String(line))
            result.append("\n")
        }
        return result
    }
}
