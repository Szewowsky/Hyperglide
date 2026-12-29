import Foundation
import XCTest
@testable import GlideCore

/// Switches between a primary `MockSession` and a successor `MockSession` based on the active override,
/// mirroring `ModelSessionRouter` so tests can verify with certainty that the successor receives 0 messages.
@MainActor
private final class RoutingMockSession: ClaudeSessioning {
    let primary = MockSession()
    let successor = MockSession()
    private let usesSuccessor: @MainActor () -> Bool
    private var active: MockSession?

    var eventHandler: ((ClaudeEvent) -> Void)? {
        didSet { active?.eventHandler = eventHandler }
    }
    var terminationHandler: ((String?) -> Void)? {
        didSet { active?.terminationHandler = terminationHandler }
    }

    init(usesSuccessor: @escaping @MainActor () -> Bool) {
        self.usesSuccessor = usesSuccessor
    }

    var isRunning: Bool { active?.isRunning ?? false }
    var keepsEarlierScreens: Bool { active?.keepsEarlierScreens ?? true }
    var accountMayHaveChanged: Bool { active?.accountMayHaveChanged ?? false }
    var accountHasChanged: Bool { active?.accountHasChanged ?? false }

    func start() throws {
        let target = select()
        try target.start()
    }

    func send(text: String, imageJPEG: Data?, priority: MessagePriority?) throws {
        guard let active else { throw ClaudeSessionError.notRunning }
        try active.send(text: text, imageJPEG: imageJPEG, priority: priority)
    }

    func interrupt() { active?.interrupt() }

    func restart(config: ClaudeLaunchConfig?) throws {
        let target = select()
        try target.restart(config: config)
    }

    func shutdown() { active?.shutdown() }

    private func select() -> MockSession {
        let target = usesSuccessor() ? successor : primary
        if active !== target {
            active?.eventHandler = nil
            active?.terminationHandler = nil
            active?.shutdown()
            target.eventHandler = eventHandler
            target.terminationHandler = terminationHandler
            active = target
        }
        return target
    }
}

@MainActor
final class AgentControllerHandoverTests: XCTestCase {

    private let baseDate = Date(timeIntervalSince1970: 1_800_000_000)

    private struct Harness {
        var now: Date
        var configuredModel: String
        var activeOverride: String?
        var primaryConnection: ConnectionIdentity
        var successor: HandoverSuccessor
        var successorIdentity: HandoverIdentity
        var policyMode: HandoverMode
        var successorScreenshotPolicy: ScreenshotPolicy
        var busyElsewhere: Bool = false

        let router: RoutingMockSession
        let perception: MockPerception
        let executor: MockExecutor
        let ui: MockUI
        let agent: AgentController

        var primary: MockSession { router.primary }
        var successorSession: MockSession { router.successor }
    }

    private func makeHarness(
        configuredModel: String = "sonnet",
        primaryProvider: String = "claude",
        successor: HandoverSuccessor = HandoverSuccessor(
            providerID: "codex",
            modelID: "codex/gpt-6.3-astra",
            providerName: "Codex",
            modelDisplayName: "GPT-6.3 Astra"
        ),
        successorIdentity: HandoverIdentity? = nil,
        policyMode: HandoverMode = .ask,
        successorScreenshotPolicy: ScreenshotPolicy = .auto
    ) -> (Harness, StateBox) {
        let box = StateBox(
            now: baseDate,
            configuredModel: configuredModel,
            primaryConnection: ConnectionIdentity(provider: primaryProvider,
                                                  accountRevision: primaryProvider == "codex" ? 1 : 0),
            successor: successor,
            successorIdentity: successorIdentity ?? HandoverIdentity(
                modelID: successor.modelID,
                connection: ConnectionIdentity(
                    provider: successor.providerID,
                    destination: successor.destinationAddress.flatMap(URL.init(string:)),
                    credentialRevision: 1,
                    accountRevision: successor.providerID == "codex" ? 1 : 0
                ),
                accountMark: successor.providerID == "codex"
                    ? .codex(revision: 1, signedIn: true)
                    : successor.providerID == "claude"
                        ? .claude(.account(Data([1, 2, 3])))
                        : successor.providerID == "opencode"
                            ? .openCode(.present(device: 1, inode: 10, size: 100, seconds: 50, nanoseconds: 0))
                            : .none
            ),
            policyMode: policyMode,
            successorScreenshotPolicy: successorScreenshotPolicy
        )

        let router = RoutingMockSession(usesSuccessor: { box.activeOverride != nil })
        let perception = MockPerception()
        let executor = MockExecutor()
        let ui = MockUI()

        let agent = AgentController(
            session: router,
            perception: perception,
            executor: executor,
            ui: ui,
            settings: {
                if let override = box.activeOverride {
                    return AgentSettings(
                        model: override,
                        screenshotPolicy: box.successorScreenshotPolicy,
                        settleDelayMs: 0,
                        connection: box.successorIdentity.connection
                    )
                }
                return AgentSettings(
                    model: box.configuredModel,
                    screenshotPolicy: .auto,
                    settleDelayMs: 0,
                    connection: box.primaryConnection
                )
            }
        )
        let cardTimeout = agent.handoverCardTimeout
        let readinessTimeout = agent.handoverReadinessTimeout
        agent.now = { box.readNow() }
        agent.handoverConfiguredModelID = { box.configuredModel }
        agent.onHandoverModelOverrideChanged = { box.activeOverride = $0 }
        agent.handoverPolicy = { _ in
            HandoverPolicy(mode: box.policyMode, successor: box.successor, autoDemotedToAsk: box.autoDemotedToAsk)
        }
        agent.handoverSuccessorIdentity = { _ in box.successorIdentity }
        agent.handoverIsConnectionBusyElsewhere = { _ in box.busyElsewhere }
        agent.handoverSuccessorAllowsScreenshots = { _ in box.successorScreenshotPolicy != .never }
        agent.handoverCheckReadiness = { _ in
            if let gate = box.readinessGate {
                await gate.wait()
            }
            return box.readinessProblem
        }
        agent.sleepForHandover = { duration in
            if duration == cardTimeout {
                if let gate = await MainActor.run(body: { box.cardTimeoutGate }) {
                    await gate.wait()
                    return
                }
            }
            if duration == readinessTimeout {
                if let gate = await MainActor.run(body: { box.readinessTimeoutGate }) {
                    await gate.wait()
                    return
                }
            }
            // Never fire spontaneously unless triggered by a gate in tests.
            try await Task.sleep(for: .seconds(3600))
        }

        let harness = Harness(
            now: box.now,
            configuredModel: configuredModel,
            activeOverride: nil,
            primaryConnection: box.primaryConnection,
            successor: successor,
            successorIdentity: box.successorIdentity,
            policyMode: policyMode,
            successorScreenshotPolicy: successorScreenshotPolicy,
            router: router,
            perception: perception,
            executor: executor,
            ui: ui,
            agent: agent
        )
        return (harness, box)
    }

    @MainActor
    private final class StateBox {
        private let clockLock = NSLock()
        nonisolated(unsafe) private var _now: Date
        var now: Date {
            get { clockLock.withLock { _now } }
            set { clockLock.withLock { _now = newValue } }
        }
        nonisolated func readNow() -> Date { clockLock.withLock { _now } }

        var configuredModel: String
        var activeOverride: String?
        var primaryConnection: ConnectionIdentity
        var successor: HandoverSuccessor
        var successorIdentity: HandoverIdentity
        var policyMode: HandoverMode
        var autoDemotedToAsk: Bool = false
        var successorScreenshotPolicy: ScreenshotPolicy
        var busyElsewhere: Bool = false
        var readinessProblem: String?
        var readinessGate: AsyncGate?
        var cardTimeoutGate: AsyncGate?
        var readinessTimeoutGate: AsyncGate?

        init(now: Date, configuredModel: String, primaryConnection: ConnectionIdentity,
             successor: HandoverSuccessor, successorIdentity: HandoverIdentity,
             policyMode: HandoverMode, successorScreenshotPolicy: ScreenshotPolicy) {
            self._now = now
            self.configuredModel = configuredModel
            self.primaryConnection = primaryConnection
            self.successor = successor
            self.successorIdentity = successorIdentity
            self.policyMode = policyMode
            self.successorScreenshotPolicy = successorScreenshotPolicy
        }
    }

    private func planLimitResult(resetsAt: Date? = nil, text: String = "Usage limit reached") -> TurnResult {
        TurnResult(isError: true, subtype: "error_during_execution", text: text,
                   terminalReason: TurnResult.modelAPIErrorReason,
                   errorKind: .planLimit(resetsAt: resetsAt))
    }

    // MARK: - K2: 0 messages to successor across every phase and abort/change condition

    func testK2ZeroMessagesBeforeConsentOnDeclineAndOn60sTimeout() async {
        // 1. Before consent: card open & readiness ready -> 0 messages.
        do {
            let (h, _) = makeHarness()
            let cardGate = AsyncGate()
            h.ui.onAskHandover = { _ in
                await cardGate.wait()
                return .stop
            }
            h.agent.submit("Do something", source: .typed)
            await waitUntil { h.primary.sent.count == 1 }
            h.primary.push(.result(planLimitResult(resetsAt: baseDate.addingTimeInterval(3600))))
            await waitUntil { h.ui.handoverOffers.count == 1 && h.ui.handoverReadinessUpdates.contains(.ready) }
            await settle()
            XCTAssertEqual(h.successorSession.sent.count, 0, "0 messages before consent")
            XCTAssertEqual(h.agent.phase, .confirming, "handover card uses .confirming phase")

            // 2. Decline -> 0 messages, no consent saved.
            cardGate.open()
            await waitUntil { h.agent.phase == .idle }
            await settle()
            XCTAssertEqual(h.successorSession.sent.count, 0, "0 messages after decline")
            XCTAssertNil(h.agent.activeSubstitution)
        }

        // 3. 60 s timeout -> 0 messages, no consent saved.
        do {
            let (h, box) = makeHarness()
            let timeoutGate = AsyncGate()
            box.cardTimeoutGate = timeoutGate
            let neverAnswered = AsyncGate()
            h.ui.onAskHandover = { _ in
                await neverAnswered.wait()
                return .thisTaskOnly
            }
            h.agent.submit("Do something", source: .typed)
            await waitUntil { h.primary.sent.count == 1 }
            h.primary.push(.result(planLimitResult(resetsAt: baseDate.addingTimeInterval(3600))))
            await waitUntil { h.ui.handoverOffers.count == 1 }
            timeoutGate.open()
            await waitUntil { h.agent.phase == .idle }
            await settle()
            XCTAssertEqual(h.successorSession.sent.count, 0, "0 messages after 60 s timeout")
            XCTAssertNil(h.agent.activeSubstitution)
            neverAnswered.open()
        }
    }

    func testK2StopInEveryPhaseLeavesZeroMessagesAtSuccessorAndIgnoresLateReadiness() async {
        // Phase 1: Stop during freezing.
        do {
            let (h, _) = makeHarness(configuredModel: "codex/gpt-6.3-astra", primaryProvider: "codex",
                                     successor: HandoverSuccessor(providerID: "claude", modelID: "sonnet",
                                                                  providerName: "Claude Code", modelDisplayName: "Sonnet"))
            let freezeGate = AsyncGate()
            h.executor.freezeGate = freezeGate
            h.ui.handoverChoice = .thisTaskOnly

            h.agent.submit("Work", source: .typed)
            await waitUntil { h.primary.sent.count == 1 }
            h.primary.push(.planLimitDetected)
            await waitUntil { h.executor.freezeCount == 1 }
            h.agent.stop()
            freezeGate.open()
            h.primary.push(.result(planLimitResult(resetsAt: baseDate.addingTimeInterval(3600))))
            await settle()
            XCTAssertEqual(h.successorSession.sent.count, 0, "Stop during freeze -> 0 messages")
            XCTAssertEqual(h.ui.handoverOffers.count, 0, "Stop during freeze -> no card")
        }

        // Phase 2: Stop while card is open (and late readiness completes afterward).
        do {
            let (h, box) = makeHarness()
            let readinessGate = AsyncGate()
            let cardGate = AsyncGate()
            box.readinessGate = readinessGate
            h.ui.onAskHandover = { _ in
                await cardGate.wait()
                return .thisTaskOnly
            }
            h.agent.submit("Work", source: .typed)
            await waitUntil { h.primary.sent.count == 1 }
            h.primary.push(.result(planLimitResult(resetsAt: baseDate.addingTimeInterval(3600))))
            await waitUntil { h.ui.handoverOffers.count == 1 }
            h.agent.stop()
            readinessGate.open()
            cardGate.open()
            await settle()
            XCTAssertEqual(h.successorSession.sent.count, 0, "Stop during card -> 0 messages")
        }

        // Phase 3: Stop after approve while readiness check is still running.
        do {
            let (h, box) = makeHarness()
            let readinessGate = AsyncGate()
            box.readinessGate = readinessGate
            h.ui.handoverChoice = .thisTaskOnly
            h.agent.submit("Work", source: .typed)
            await waitUntil { h.primary.sent.count == 1 }
            h.primary.push(.result(planLimitResult(resetsAt: baseDate.addingTimeInterval(3600))))
            await waitUntil { h.ui.handoverOffers.count == 1 }
            await settle()
            h.agent.stop()
            readinessGate.open()
            await settle()
            XCTAssertEqual(h.successorSession.sent.count, 0, "Stop during readiness -> 0 messages")
        }

        // Phase 4: Stop while observing fresh screen after switching.
        do {
            let (h, _) = makeHarness()
            h.ui.handoverChoice = .thisTaskOnly
            h.agent.submit("Work", source: .typed)
            await waitUntil { h.primary.sent.count == 1 }
            h.perception.holdNext = true
            h.primary.push(.result(planLimitResult(resetsAt: baseDate.addingTimeInterval(3600))))
            await waitUntil { h.perception.isHolding }
            h.agent.stop()
            h.perception.release()
            await settle()
            XCTAssertEqual(h.successorSession.sent.count, 0, "Stop during fresh observe -> 0 messages")
            XCTAssertNil(h.agent.activeSubstitution)
        }
    }

    /// The user keeps the app out of pictures while the successor's first look is on its way.
    func testTheSuccessorGetsNoPictureFromBeforeTheChange() async {
        let (h, _) = makeHarness(successorScreenshotPolicy: .always)
        var version: UInt64 = 0
        h.agent.screenshotRulesVersion = { version }
        h.ui.handoverChoice = .thisTaskOnly
        h.agent.submit("Work", source: .typed)
        await waitUntil { h.primary.sent.count == 1 }
        h.perception.holdNext = true
        h.primary.push(.result(planLimitResult(resetsAt: baseDate.addingTimeInterval(3600))))
        await waitUntil { h.perception.isHolding }
        let looks = h.perception.calls.count
        version = 1
        h.perception.givesPictures = false
        h.perception.release()
        await waitUntil { h.successorSession.sent.count == 1 }
        XCTAssertNil(h.successorSession.sent.first?.image)
        XCTAssertEqual(h.perception.calls.count, looks + 1)
        h.agent.stop()
    }

    func testTheSuccessorLooksAgainOnlyOnce() async {
        let (h, _) = makeHarness(successorScreenshotPolicy: .always)
        var version: UInt64 = 0
        h.agent.screenshotRulesVersion = { version }
        h.ui.handoverChoice = .thisTaskOnly
        h.agent.submit("Work", source: .typed)
        await waitUntil { h.primary.sent.count == 1 }
        let looks = h.perception.calls.count
        h.perception.windowTitleForCall = { call in
            if call < looks + 40 { version += 1 }
            return "Window"
        }
        h.primary.push(.result(planLimitResult(resetsAt: baseDate.addingTimeInterval(3600))))
        await waitUntil { h.successorSession.sent.count == 1 }
        XCTAssertEqual(h.perception.calls.count, looks + 2)
        XCTAssertNil(h.successorSession.sent.first?.image)
        h.agent.stop()
    }

    func testK2PauseDuringFreezeAndSwitchUnfreezesAndResumesOrStopsOnIdentityChange() async {
        // 1. Pause during freeze: explicitly unfreezes executor, sends 0 messages while paused,
        //    and on resume proceeds with handover once `.result` arrives.
        do {
            let (h, _) = makeHarness(configuredModel: "codex/gpt-6.3-astra", primaryProvider: "codex",
                                     successor: HandoverSuccessor(providerID: "claude", modelID: "sonnet",
                                                                  providerName: "Claude Code", modelDisplayName: "Sonnet"))
            let freezeGate = AsyncGate()
            h.executor.freezeGate = freezeGate
            h.ui.handoverChoice = .thisTaskOnly
            h.agent.submit("Work", source: .typed)
            await waitUntil { h.primary.sent.count == 1 }
            h.primary.push(.planLimitDetected)
            await waitUntil { h.executor.freezeCount == 1 }
            XCTAssertTrue(h.executor.isFrozen)

            h.agent.userTookOver()
            XCTAssertEqual(h.agent.phase, .paused)
            XCTAssertFalse(h.executor.isFrozen, "Audit 02: pause during freeze must explicitly unfreeze")
            freezeGate.open()
            h.primary.push(.result(planLimitResult(resetsAt: baseDate.addingTimeInterval(3600))))
            await settle(50)
            XCTAssertEqual(h.successorSession.sent.count, 0, "0 messages while paused")

            h.agent.userResumed()
            await waitUntil { h.successorSession.sent.count == 1 }
            XCTAssertFalse(h.executor.isFrozen)
            h.agent.stop()
        }

        // 2. Pause during switching + identity change while paused -> error, 0 messages on resume.
        do {
            let (h, box) = makeHarness()
            h.ui.handoverChoice = .thisTaskOnly
            h.agent.submit("Work", source: .typed)
            await waitUntil { h.primary.sent.count == 1 }
            h.perception.holdNext = true
            h.primary.push(.result(planLimitResult(resetsAt: baseDate.addingTimeInterval(3600))))
            await waitUntil { h.perception.isHolding }

            h.agent.userTookOver()
            XCTAssertEqual(h.agent.phase, .paused)
            h.perception.release()
            box.successorIdentity.connection.accountRevision = 2
            box.successorIdentity.accountMark = .codex(revision: 2, signedIn: true)
            h.agent.userResumed()
            await waitUntil { !h.agent.phase.isBusy }
            XCTAssertEqual(h.successorSession.sent.count, 0, "Identity change during pause -> 0 messages on resume")
            XCTAssertFalse(h.ui.errors.isEmpty)
        }
    }

    func testK2AddressKeyAndAccountChangesForCodexClaudeOpenCodeAndAstraClipSendZeroMessages() async {
        // 1. Address change between readiness check and session.send.
        do {
            let apiSuccessor = HandoverSuccessor(providerID: "custom-openai", modelID: "custom-openai/gpt",
                                                 providerName: "Custom", modelDisplayName: "gpt",
                                                 destinationAddress: "https://server-a.example/v1")
            let (h, box) = makeHarness(successor: apiSuccessor)
            h.ui.handoverChoice = .thisTaskOnly
            h.agent.submit("Work", source: .typed)
            await waitUntil { h.primary.sent.count == 1 }
            h.perception.holdNext = true
            h.primary.push(.result(planLimitResult(resetsAt: baseDate.addingTimeInterval(3600))))
            await waitUntil { h.perception.isHolding }
            // Mutate destination right before send!
            box.successorIdentity.connection = ConnectionIdentity(
                provider: "custom-openai",
                destination: URL(string: "https://server-b.example/v1"),
                credentialRevision: 1
            )
            h.perception.release()
            await waitUntil { !h.agent.phase.isBusy }
            XCTAssertEqual(h.successorSession.sent.count, 0, "Address change -> 0 messages")
        }

        // 2. Key change (credentialRevision 1 -> 2) between card and send.
        do {
            let apiSuccessor = HandoverSuccessor(providerID: "openai", modelID: "openai/gpt-5.4",
                                                 providerName: "OpenAI", modelDisplayName: "gpt-5.4",
                                                 destinationAddress: "https://api.openai.com/v1")
            let (h, box) = makeHarness(successor: apiSuccessor)
            h.ui.handoverChoice = .thisTaskOnly
            h.agent.submit("Work", source: .typed)
            await waitUntil { h.primary.sent.count == 1 }
            h.perception.holdNext = true
            h.primary.push(.result(planLimitResult(resetsAt: baseDate.addingTimeInterval(3600))))
            await waitUntil { h.perception.isHolding }
            box.successorIdentity.connection.credentialRevision = 2
            h.perception.release()
            await waitUntil { !h.agent.phase.isBusy }
            XCTAssertEqual(h.successorSession.sent.count, 0, "Key change -> 0 messages")
        }

        // 3. Codex account change (revision 1 -> 2) between readiness and send.
        do {
            let (h, box) = makeHarness()
            h.ui.handoverChoice = .thisTaskOnly
            h.agent.submit("Work", source: .typed)
            await waitUntil { h.primary.sent.count == 1 }
            h.perception.holdNext = true
            h.primary.push(.result(planLimitResult(resetsAt: baseDate.addingTimeInterval(3600))))
            await waitUntil { h.perception.isHolding }
            box.successorIdentity.connection.accountRevision = 2
            box.successorIdentity.accountMark = .codex(revision: 2, signedIn: true)
            h.perception.release()
            await waitUntil { !h.agent.phase.isBusy }
            XCTAssertEqual(h.successorSession.sent.count, 0, "Codex account change -> 0 messages")
        }

        // 4. Claude account change AND Claude `.unknown`.
        for changedMark in [ClaudeAccountMark.account(Data([9, 9, 9])), ClaudeAccountMark.unknown] {
            let claudeSuccessor = HandoverSuccessor(providerID: "claude", modelID: "sonnet",
                                                    providerName: "Claude Code", modelDisplayName: "Sonnet")
            let (h, box) = makeHarness(configuredModel: "codex/gpt-6.3-astra", primaryProvider: "codex",
                                       successor: claudeSuccessor)
            h.ui.handoverChoice = .thisTaskOnly
            h.agent.submit("Work", source: .typed)
            await waitUntil { h.primary.sent.count == 1 }
            h.perception.holdNext = true
            h.primary.push(.result(planLimitResult(resetsAt: baseDate.addingTimeInterval(3600))))
            await waitUntil { h.perception.isHolding }
            box.successorIdentity.accountMark = .claude(changedMark)
            h.perception.release()
            await waitUntil { !h.agent.phase.isBusy }
            XCTAssertEqual(h.successorSession.sent.count, 0, "Claude account change/unknown -> 0 messages")
        }

        // 5. OpenCode sign-in change AND OpenCode `.unknown`.
        let otherFile = OpenCodeSignInMark.present(device: 1, inode: 99, size: 100, seconds: 51, nanoseconds: 0)
        for changedMark in [otherFile, OpenCodeSignInMark.unknown] {
            let ocSuccessor = HandoverSuccessor(providerID: "opencode", modelID: "opencode/free",
                                                providerName: "OpenCode", modelDisplayName: "free")
            let (h, box) = makeHarness(successor: ocSuccessor)
            h.ui.handoverChoice = .thisTaskOnly
            h.agent.submit("Work", source: .typed)
            await waitUntil { h.primary.sent.count == 1 }
            h.perception.holdNext = true
            h.primary.push(.result(planLimitResult(resetsAt: baseDate.addingTimeInterval(3600))))
            await waitUntil { h.perception.isHolding }
            box.successorIdentity.accountMark = .openCode(changedMark)
            h.perception.release()
            await waitUntil { !h.agent.phase.isBusy }
            XCTAssertEqual(h.successorSession.sent.count, 0, "OpenCode account change/unknown -> 0 messages")
        }

        // 6. Astra clip occupies successor connection right before send.
        do {
            let (h, box) = makeHarness()
            h.ui.handoverChoice = .thisTaskOnly
            h.agent.submit("Work", source: .typed)
            await waitUntil { h.primary.sent.count == 1 }
            h.perception.holdNext = true
            h.primary.push(.result(planLimitResult(resetsAt: baseDate.addingTimeInterval(3600))))
            await waitUntil { h.perception.isHolding }
            box.busyElsewhere = true
            h.perception.release()
            await waitUntil { !h.agent.phase.isBusy }
            XCTAssertEqual(h.successorSession.sent.count, 0, "Astra clip in use -> 0 messages")
        }
    }

    func testCodexInitialZeroToOneReadAllowedDuringReadinessOnly() async {
        let unreadCodex = HandoverIdentity(
            modelID: "codex/gpt-6.3-astra",
            connection: ConnectionIdentity(provider: "codex", accountRevision: 0),
            accountMark: .codex(revision: 0, signedIn: false)
        )
        let (h, box) = makeHarness(successorIdentity: unreadCodex)
        h.ui.handoverChoice = .thisTaskOnly
        // Readiness check simulates reading the first Codex account (0 -> 1).
        h.agent.handoverCheckReadiness = { _ in
            box.successorIdentity.connection.accountRevision = 1
            box.successorIdentity.accountMark = .codex(revision: 1, signedIn: true)
            return nil
        }
        h.agent.submit("Work", source: .typed)
        await waitUntil { h.primary.sent.count == 1 }
        h.primary.push(.result(planLimitResult(resetsAt: baseDate.addingTimeInterval(3600))))
        await waitUntil { h.successorSession.sent.count == 1 }
        XCTAssertEqual(h.successorSession.sent.count, 1, "0 -> 1 during readiness is permitted")
    }

    // MARK: - K3: Three-part first message & zero leakage

    func testK3FirstMessageHasThreePartsWithoutOldConversationFeedbackOrErrors() async {
        let (h, _) = makeHarness(successorScreenshotPolicy: .never)
        h.ui.handoverChoice = .thisTaskOnly

        // Earlier finished task that must NEVER leak into the successor.
        h.perception.fixedWindowTitle = "PREVIOUS_TASK_WINDOW"
        h.agent.submit("EARLIER_SECRET_TASK", source: .typed)
        await waitUntil { h.primary.sent.count == 1 }
        h.primary.reply("say \"EARLIER_PREDECESSOR_REPLY\"\ndone\n")
        await waitUntil { h.agent.phase == .idle }

        // Current task with original prompt + steer + recorded steps + raw feedback + old screen.
        var lookIndex = 0
        h.perception.windowTitleForCall = { _ in
            lookIndex += 1
            return lookIndex <= 2 ? "OLD_SCREEN_BEFORE_HANDOVER" : "FRESH_SCREEN_AFTER_HANDOVER"
        }
        h.agent.submit("Draft meeting notes for Tuesday", source: .typed)
        await waitUntil { h.primary.sent.count == 2 }
        h.agent.submit("Write project summary", source: .typed)
        h.primary.push(.result(.interrupted))
        await waitUntil { h.primary.sent.count == 3 }

        // Populate step log (without typed text), raw executor feedback, and an open say preview.
        h.executor.stepLog.record(ActionStepRecord(kind: .open, target: "Notes", outcome: .succeeded))
        h.executor.stepLog.record(ActionStepRecord(kind: .type, target: "Body", targetIsField: true, outcome: .succeeded))
        h.executor.stepLog.record(ActionStepRecord(kind: .confirm, target: "Confirm secret?", outcome: .succeeded))
        h.executor.pendingFeedback = ["RAW_FEEDBACK_MUST_NOT_LEAK"]
        h.primary.push(.messageStart, .textDelta("say \"PREDECESSOR_PARTIAL_SAY"))
        h.primary.push(.result(planLimitResult(resetsAt: baseDate.addingTimeInterval(3600),
                                               text: "PREDECESSOR_LIMIT_ERROR_TEXT")))

        await waitUntil { h.successorSession.sent.count == 1 }
        let sent = h.successorSession.sent[0]
        let text = sent.text

        // Three parts present & accurate.
        XCTAssertTrue(text.contains("<user>\nDraft meeting notes for Tuesday\nWrite project summary\n</user>"))
        XCTAssertTrue(text.contains("<completed_steps>"))
        XCTAssertTrue(text.contains("Opened \"Notes\" (succeeded)"))
        XCTAssertTrue(text.contains("Typed text into field \"Body\" (succeeded)"))
        XCTAssertTrue(text.contains("FRESH_SCREEN_AFTER_HANDOVER"))
        // Zero leakage.
        XCTAssertFalse(text.contains("EARLIER_SECRET_TASK"))
        XCTAssertFalse(text.contains("EARLIER_PREDECESSOR_REPLY"))
        XCTAssertFalse(text.contains("OLD_SCREEN_BEFORE_HANDOVER"))
        XCTAssertFalse(text.contains("RAW_FEEDBACK_MUST_NOT_LEAK"))
        XCTAssertFalse(text.contains("PREDECESSOR_PARTIAL_SAY"))
        XCTAssertFalse(text.contains("PREDECESSOR_LIMIT_ERROR_TEXT"))
        XCTAssertFalse(text.contains("Confirm secret?"))
        // Successor screenshot policy `.never` respected!
        XCTAssertNil(sent.image, "Successor with screenshotPolicy .never must not receive a screenshot")
    }

    // MARK: - K4: Unknown critical outcome stops BEFORE card and BEFORE sending

    func testK4UnknownCriticalOutcomesStopBeforeCardAndSend() async {
        for operation in [ConsentOperation.send, .publish, .pay, .delete, .submit] {
            let (h, box) = makeHarness(policyMode: .auto)
            h.agent.submit("Send message", source: .typed)
            await waitUntil { h.primary.sent.count == 1 }
            h.executor.stepLog.record(ActionStepRecord(
                kind: .click,
                target: "Action",
                outcome: .unknown,
                consentOperation: operation
            ))
            h.primary.push(.result(planLimitResult(resetsAt: baseDate.addingTimeInterval(3600))))
            await waitUntil { !h.agent.phase.isBusy }
            XCTAssertEqual(h.successorSession.sent.count, 0, "\(operation) unknown -> 0 messages to successor")
            XCTAssertEqual(h.ui.handoverOffers.count, 0, "\(operation) unknown -> no card shown")
            XCTAssertTrue(h.ui.handoverNotices.contains(.unknownCriticalOutcome(operations: [operation], successor: box.successor)))
            XCTAssertFalse(h.ui.errors.isEmpty)
        }
    }

    // MARK: - K6: One handover per task, stepCount continues, consents, return after reset + 1 min

    func testK6OneHandoverPerTaskReportsBothReasonsWhenSuccessorFails() async {
        let (h, _) = makeHarness()
        h.ui.handoverChoice = .thisTaskOnly
        h.agent.submit("Finish report", source: .typed)
        await waitUntil { h.primary.sent.count == 1 }
        h.primary.push(.result(planLimitResult(resetsAt: baseDate.addingTimeInterval(3600),
                                               text: "Claude limit reached.")))
        await waitUntil { h.successorSession.sent.count == 1 }

        // Successor also hits a plan limit -> no second handover, error carries BOTH reasons!
        h.successorSession.push(.result(planLimitResult(resetsAt: baseDate.addingTimeInterval(7200),
                                                        text: "Codex limit reached.")))
        await waitUntil { !h.agent.phase.isBusy }
        XCTAssertEqual(h.successorSession.sent.count, 1)
        XCTAssertEqual(h.ui.handoverOffers.count, 1, "At most one handover per task")
        let lastError = h.ui.errors.last ?? ""
        XCTAssertTrue(lastError.contains("Claude limit reached."))
        XCTAssertTrue(lastError.contains("Codex limit reached."))
        XCTAssertTrue(h.ui.handoverNotices.contains(.bothFailed(
            primaryReason: "Claude limit reached.",
            successorReason: "Codex limit reached.",
            limitedProvider: .claude,
            resetsAt: baseDate.addingTimeInterval(3600),
            resetDateIsTrusted: true
        )))
        // Both providers' limits were recorded in memory.
        XCTAssertNotNil(h.agent.activePlanLimit(for: .claude))
        XCTAssertNotNil(h.agent.activePlanLimit(for: .codex))
    }

    func testK6ThisTaskOnlyAsksAgainWhileUntilResetSkipsCardAndReturnsAfterResetPlusOneMinute() async {
        let (h, box) = makeHarness()
        let reset = baseDate.addingTimeInterval(1800)

        // Task 1: Claude hits limit -> user picks "thisTaskOnly".
        h.ui.handoverChoice = .thisTaskOnly
        h.agent.submit("Task 1", source: .typed)
        await waitUntil { h.primary.sent.count == 1 }
        h.primary.push(.result(planLimitResult(resetsAt: reset)))
        await waitUntil { h.successorSession.sent.count == 1 }
        XCTAssertEqual(box.activeOverride, "codex/gpt-6.3-astra")
        XCTAssertEqual(box.configuredModel, "sonnet", "settings.model never changes")
        h.successorSession.reply("done\n")
        await waitUntil { h.agent.phase == .idle }
        XCTAssertNil(box.activeOverride, "thisTaskOnly reverts override after task ends")

        // Task 2 while limit still active: asks on card AGAIN without calling exhausted primary!
        h.ui.handoverChoice = .untilReset
        h.agent.submit("Task 2", source: .typed)
        await waitUntil { h.ui.handoverOffers.count == 2 && h.successorSession.sent.count == 2 }
        XCTAssertEqual(h.primary.sent.count, 1, "Exhausted primary was not called again")
        h.successorSession.reply("done\n")
        await waitUntil { h.agent.phase == .idle }
        XCTAssertEqual(box.activeOverride, "codex/gpt-6.3-astra", "untilReset keeps override while active")

        // Task 3 while limit still active: proceeds automatically to successor WITHOUT card!
        h.agent.submit("Task 3", source: .typed)
        await waitUntil { h.successorSession.sent.count == 3 }
        XCTAssertEqual(h.ui.handoverOffers.count, 2, "untilReset skips card")
        // Advance clock past reset + 1 min MID-TASK: must NOT switch back mid-task!
        box.now = reset.addingTimeInterval(65)
        h.successorSession.reply("click #1\nlook\n")
        await waitUntil { h.successorSession.sent.count == 4 }
        XCTAssertEqual(h.primary.sent.count, 1, "Never returns mid-task")
        h.successorSession.reply("done\n")
        await waitUntil { h.agent.phase == .idle }

        // Task 4 (new task AFTER reset + 1 min): returns to primary model in a fresh conversation!
        h.agent.submit("Task 4", source: .typed)
        await waitUntil { h.primary.sent.count == 2 }
        XCTAssertNil(box.activeOverride)
        XCTAssertGreaterThanOrEqual(h.primary.restarts + h.primary.starts, 2, "Fresh conversation on return")
    }

    // MARK: - Audit 01 & Audit 02 regression tests

    func testCodexPlanLimitDetectedIgnoredWhenIgnoredTurnsNonZeroAndAbortedOnConnectionLost() async {
        // 1. Ignored turn: `.planLimitDetected` must NOT freeze.
        do {
            let (h, _) = makeHarness(configuredModel: "codex/gpt-6.3-astra", primaryProvider: "codex",
                                     successor: HandoverSuccessor(providerID: "claude", modelID: "sonnet",
                                                                  providerName: "Claude Code", modelDisplayName: "Sonnet"))
            h.agent.submit("First", source: .typed)
            await waitUntil { h.primary.sent.count == 1 }
            h.agent.submit("Steer", source: .typed) // bumps ignoredTurns to 1
            h.primary.push(.planLimitDetected)
            await settle()
            XCTAssertEqual(h.executor.freezeCount, 0, "Audit 01: ignore planLimitDetected when ignoredTurns > 0")
            h.agent.stop()
        }

        // 2. `.planLimitDetected` followed by `connection_lost` (errorKind == nil) ends normally without hanging.
        do {
            let (h, _) = makeHarness(configuredModel: "codex/gpt-6.3-astra", primaryProvider: "codex",
                                     successor: HandoverSuccessor(providerID: "claude", modelID: "sonnet",
                                                                  providerName: "Claude Code", modelDisplayName: "Sonnet"))
            h.agent.submit("First", source: .typed)
            await waitUntil { h.primary.sent.count == 1 }
            h.primary.push(.planLimitDetected)
            await waitUntil { h.executor.freezeCount == 1 }
            h.primary.push(.result(TurnResult(isError: true, subtype: "error_during_execution",
                                              text: "Account changed",
                                              terminalReason: TurnResult.connectionLostReason)))
            await waitUntil { !h.agent.phase.isBusy }
            XCTAssertEqual(h.successorSession.sent.count, 0)
            XCTAssertEqual(h.ui.handoverOffers.count, 0)
            XCTAssertFalse(h.executor.isFrozen)
        }
    }

    func testPredecessorAccountChangeOrClaudeUnknownEndsTaskWithoutRecordingLimitOrCard() async {
        let (h, _) = makeHarness(policyMode: .auto)
        h.agent.submit("Task", source: .typed)
        await waitUntil { h.primary.sent.count == 1 }
        h.primary.accountIsUnknown = true // accountMayHaveChanged == true after message sent!
        h.primary.push(.result(planLimitResult(resetsAt: baseDate.addingTimeInterval(3600))))
        await waitUntil { !h.agent.phase.isBusy }
        XCTAssertEqual(h.successorSession.sent.count, 0)
        XCTAssertEqual(h.ui.handoverOffers.count, 0)
        XCTAssertNil(h.agent.activePlanLimit(for: .claude), "Predecessor account uncertainty must not record limit")
    }

    func testFreezeDismissingOpenActionConfirmationDoesNotStopTaskOrClearStepLog() async {
        let (h, _) = makeHarness(configuredModel: "codex/gpt-6.3-astra", primaryProvider: "codex",
                                 successor: HandoverSuccessor(providerID: "claude", modelID: "sonnet",
                                                              providerName: "Claude Code", modelDisplayName: "Sonnet"))
        let confirmGate = AsyncGate()
        var confirmStarted = false
        h.ui.onConfirmAsync = { _ in
            confirmStarted = true
            await confirmGate.wait()
            return false // Simulates `freeze()` returning false when dismissing!
        }
        h.ui.handoverChoice = .thisTaskOnly

        h.executor.onFreezeStarted = {
            h.agent.executorDidDismissConfirmation()
            confirmGate.open()
        }

        h.agent.submit("Draft email", source: .typed)
        await waitUntil { h.primary.sent.count == 1 }
        // Record an earlier step performed during this task before the confirmation.
        h.executor.stepLog.record(ActionStepRecord(kind: .open, target: "Mail", outcome: .succeeded))
        // Start an open confirmation in parallel while turn is running.
        let confirmTask = Task { @MainActor in
            _ = await h.agent.executorNeedsConfirmation("Send?")
        }
        await waitUntil { confirmStarted || h.agent.phase == .confirming }
        // Now planLimitDetected triggers freeze, which calls executorDidDismissConfirmation().
        h.primary.push(.planLimitDetected)
        h.primary.push(.result(planLimitResult(resetsAt: baseDate.addingTimeInterval(3600))))
        await confirmTask.value
        await waitUntil { h.successorSession.sent.count == 1 }
        XCTAssertEqual(h.ui.dismissedConfirmations, 1)
        XCTAssertTrue(h.successorSession.sent[0].text.contains("Opened \"Mail\" (succeeded)"),
                      "Audit 02: dismissing confirmation for freeze must not stop task or clear stepLog")
    }

    func testVoiceDuringHandoverCardOnlyStopsOnRefusalAndNeverSteersOrApproves() async {
        let (h, _) = makeHarness()
        let cardGate = AsyncGate()
        h.ui.onAskHandover = { _ in
            await cardGate.wait()
            return .thisTaskOnly
        }
        h.agent.submit("Task", source: .typed)
        await waitUntil { h.primary.sent.count == 1 }
        h.primary.push(.result(planLimitResult(resetsAt: baseDate.addingTimeInterval(3600))))
        await waitUntil { h.agent.isHandoverCardOpen }

        // "tak" and random speech must NOT approve or steer; emit `.chooseOnCard`.
        h.agent.submit("tak", source: .voice)
        h.agent.submit("open Safari", source: .voice)
        await settle()
        XCTAssertEqual(h.successorSession.sent.count, 0)
        XCTAssertTrue(h.agent.isHandoverCardOpen)
        XCTAssertEqual(h.ui.handoverNotices.filter { $0 == .chooseOnCard }.count, 2)

        // "nie" stops the handover cleanly without sending anything.
        h.agent.submit("nie", source: .voice)
        await waitUntil { h.agent.phase == .idle }
        XCTAssertEqual(h.successorSession.sent.count, 0)
        cardGate.open()
    }

    func testConnectionsInUseCoversPredecessorAndSuccessorDuringCardAndOnlySuccessorAfter() async {
        let (h, _) = makeHarness()
        let cardGate = AsyncGate()
        h.ui.onAskHandover = { _ in
            await cardGate.wait()
            return .thisTaskOnly
        }
        h.agent.submit("Task", source: .typed)
        await waitUntil { h.primary.sent.count == 1 }
        h.primary.push(.result(planLimitResult(resetsAt: baseDate.addingTimeInterval(3600))))
        await waitUntil { h.agent.isHandoverCardOpen }
        XCTAssertEqual(h.agent.handoverConnectionsInUse, Set(["claude", "codex"]))

        h.perception.holdNext = true
        cardGate.open()
        await waitUntil { h.perception.isHolding }
        XCTAssertEqual(h.agent.handoverConnectionsInUse, Set(["codex"]))

        h.perception.release()
        await waitUntil { h.successorSession.sent.count == 1 }
        XCTAssertEqual(h.agent.handoverConnectionsInUse, Set(["codex"]))

        h.successorSession.reply("done\n")
        await waitUntil { h.agent.phase == .idle }
        XCTAssertTrue(h.agent.handoverConnectionsInUse.isEmpty)
    }

    func testInstantCommandRunsWithoutAskingDuringActiveLimit() async {
        let (h, _) = makeHarness()
        h.ui.handoverChoice = .stop
        h.agent.submit("Task 1", source: .typed)
        await waitUntil { h.primary.sent.count == 1 }
        h.primary.push(.result(planLimitResult(resetsAt: baseDate.addingTimeInterval(3600))))
        await waitUntil { h.agent.phase == .idle }
        XCTAssertEqual(h.ui.handoverOffers.count, 1)

        // Instant command runs straight through executor without showing handover card.
        h.agent.submit("open Safari", source: .typed)
        await waitUntil { !h.executor.instantActions.isEmpty }
        await waitUntil { h.agent.phase == .idle }
        XCTAssertEqual(h.ui.handoverOffers.count, 1, "Instant command must not ask on handover card")
        XCTAssertEqual(h.successorSession.sent.count, 0)
    }

    func testDecliningNewTaskCardReturnsUnsentInstruction() async {
        let (h, _) = makeHarness()
        h.ui.handoverChoice = .stop
        h.agent.submit("Task 1", source: .typed)
        await waitUntil { h.primary.sent.count == 1 }
        h.primary.push(.result(planLimitResult(resetsAt: baseDate.addingTimeInterval(3600))))
        await waitUntil { h.agent.phase == .idle }

        // New task while limited -> user declines -> unsent instruction returned via agentInstructionNotSent.
        h.agent.submit("Unsent second task", source: .typed)
        await waitUntil { h.ui.handoverOffers.count == 2 && h.agent.phase == .idle }
        XCTAssertEqual(h.ui.notSent.last, "Unsent second task")
        XCTAssertEqual(h.successorSession.sent.count, 0)
    }

    func testK6StepCountContinuesAcrossHandoverAndConfirmationsAskAgain() async {
        let (h, box) = makeHarness()
        let maxSteps = 2
        // Override settings closure so maxStepsPerTask is 2.
        let agent = AgentController(
            session: h.router,
            perception: h.perception,
            executor: h.executor,
            ui: h.ui,
            settings: {
                AgentSettings(
                    model: box.activeOverride ?? box.configuredModel,
                    maxStepsPerTask: maxSteps,
                    screenshotPolicy: .auto,
                    settleDelayMs: 0,
                    connection: box.activeOverride != nil ? box.successorIdentity.connection : box.primaryConnection
                )
            }
        )
        agent.now = { box.readNow() }
        agent.handoverConfiguredModelID = { box.configuredModel }
        agent.onHandoverModelOverrideChanged = { box.activeOverride = $0 }
        agent.handoverPolicy = { _ in HandoverPolicy(mode: .ask, successor: box.successor) }
        agent.handoverSuccessorIdentity = { _ in box.successorIdentity }
        agent.handoverCheckReadiness = { _ in nil }
        h.ui.handoverChoice = .thisTaskOnly
        h.perception.labels = [1: "Send"]

        // Step 1 on primary (with a confirm that must NOT carry over).
        agent.submit("Send email", source: .typed)
        await waitUntil { h.primary.sent.count == 1 }
        h.primary.reply("confirm \"Send email?\"\nclick #2\nlook\n")
        await waitUntil { h.primary.sent.count == 2 }
        XCTAssertEqual(h.ui.questions.count, 1)

        // Primary hits limit on step 1 -> handover to successor.
        h.primary.push(.result(planLimitResult(resetsAt: baseDate.addingTimeInterval(3600))))
        await waitUntil { h.successorSession.sent.count == 1 }

        // Successor tries to click risky "Send" (#1) without confirm -> RiskGate asks AGAIN!
        h.successorSession.reply("click #1\nlook\n")
        await waitUntil { h.successorSession.sent.count == 2 }
        XCTAssertEqual(h.ui.questions.count, 2, "Previous approvals do not carry over to successor")

        // Next turn hits maxStepsPerTask = 2 (1 step on primary + 1 step on successor = 2)!
        h.successorSession.reply("click #2\nlook\n")
        await waitUntil { agent.phase == .idle }
        XCTAssertEqual(h.successorSession.sent.count, 2, "Step counter continued across handover and stopped at 2")
        XCTAssertTrue(h.ui.said.contains { $0.contains("2") })
    }

    func testMayRepeatWhatIsShownBelongsToSuccessorAfterHandover() async {
        let (h, box) = makeHarness()
        let reset = baseDate.addingTimeInterval(3600)
        h.ui.handoverChoice = .untilReset

        h.agent.submit("Initial task", source: .typed)
        await waitUntil { h.primary.sent.count == 1 }
        h.primary.push(.result(planLimitResult(resetsAt: reset)))
        await waitUntil { h.successorSession.sent.count == 1 }
        h.successorSession.reply("done\n")
        await waitUntil { h.agent.phase == .idle }

        // While under untilReset on successor, `shown` belongs to successor -> mayRepeatWhatIsShown is true.
        XCTAssertTrue(h.agent.mayRepeatWhatIsShown())

        // If successor's account changes, `mayRepeatWhatIsShown` refuses and drops the conversation!
        box.successorIdentity.connection.accountRevision = 2
        box.successorIdentity.accountMark = .codex(revision: 2, signedIn: true)
        XCTAssertFalse(h.agent.mayRepeatWhatIsShown())
        XCTAssertFalse(h.ui.connectionChanges.isEmpty)
    }

    // MARK: - Audit 03 regression tests (findings 1-16)

    private func codexHarness() -> (Harness, StateBox) {
        makeHarness(configuredModel: "codex/gpt-6.3-astra", primaryProvider: "codex",
                    successor: HandoverSuccessor(providerID: "claude", modelID: "sonnet",
                                                 providerName: "Claude Code", modelDisplayName: "Sonnet"))
    }

    private var inAnHour: Date { baseDate.addingTimeInterval(3600) }

    /// Task 1 ends on the successor with "until reset" approved.
    private func grantUntilReset(_ h: Harness) async {
        h.ui.handoverChoice = .untilReset
        h.agent.submit("Task 1", source: .typed)
        await waitUntil { h.primary.sent.count == 1 }
        h.primary.push(.result(planLimitResult(resetsAt: inAnHour)))
        await waitUntil { h.successorSession.sent.count == 1 }
        h.successorSession.reply("done\n")
        await waitUntil { h.agent.phase == .idle }
    }

    func testAudit01VoiceStopAfterApprovalWhileReadinessRuns() async {
        for word in ["stop", "nie", "anuluj"] {
            let (h, box) = makeHarness()
            let gate = AsyncGate()
            box.readinessGate = gate
            h.ui.handoverChoice = .thisTaskOnly
            h.agent.submit("Work", source: .typed)
            await waitUntil { h.primary.sent.count == 1 }
            h.primary.push(.result(planLimitResult(resetsAt: inAnHour)))
            await waitUntil { h.ui.handoverOffers.count == 1 }
            await settle(60)
            h.agent.submit(word, source: .voice)
            await settle(60)
            gate.open()
            await settle(150)
            XCTAssertEqual(h.successorSession.sent.count, 0, "'\(word)' after approval must stop with 0 messages")
            XCTAssertTrue(h.ui.handoverNotices.contains(.declined(successor: box.successor, reason: .user)))
            h.agent.stop()
        }
    }

    func testAudit02PauseWhileFreezingWithoutSuccessorKeepsLimitError() async {
        // Codex: signal, pause, result while paused, resume. No successor configured (default after 03).
        let (h, _) = codexHarness()
        h.agent.handoverPolicy = { _ in .none }
        h.agent.submit("Work", source: .typed)
        await waitUntil { h.primary.sent.count == 1 }
        h.primary.push(.planLimitDetected)
        await waitUntil { h.executor.freezeCount == 1 }
        h.agent.userTookOver()
        h.primary.push(.result(planLimitResult(resetsAt: inAnHour, text: "CODEX LIMIT")))
        h.agent.userResumed()
        await waitUntil { !h.agent.phase.isBusy }
        XCTAssertTrue(h.ui.errors.contains("CODEX LIMIT"), "Limit error must not vanish after pause")
        XCTAssertNotNil(h.agent.activePlanLimit(for: .codex))
        h.agent.stop()

        // Claude without successor: result fails immediately without flashing or waiting for freeze.
        let (c, _) = makeHarness()
        c.agent.handoverPolicy = { _ in .none }
        let gate = AsyncGate()
        c.executor.freezeGate = gate
        c.agent.submit("Work", source: .typed)
        await waitUntil { c.primary.sent.count == 1 }
        c.primary.push(.result(planLimitResult(resetsAt: inAnHour, text: "LIMIT TEXT")))
        XCTAssertEqual(c.ui.errors, ["LIMIT TEXT"], "Without successor, limit error appears immediately")
        XCTAssertEqual(c.executor.freezeCount, 0, "Without successor, Claude limit does not freeze")
        XCTAssertFalse(c.ui.handoverNotices.contains(.finishingCurrentStep))
        gate.open()
    }

    func testAudit03PauseOfNewTaskUnderUntilResetConsentKeepsTheTask() async {
        let (h, _) = makeHarness()
        await grantUntilReset(h)
        h.perception.holdNext = true
        h.agent.submit("Second task words", source: .typed)
        await waitUntil { h.perception.isHolding }
        h.agent.userTookOver()
        XCTAssertEqual(h.agent.phase, .paused)
        h.perception.release()
        h.agent.userResumed()
        await waitUntil { h.successorSession.sent.count == 2 }
        XCTAssertTrue(h.successorSession.sent[1].text.contains("Second task words"))
    }

    func testAudit04StopOnNewTaskCardReturnsWordsAndEmitsDeclined() async {
        let (h, box) = makeHarness()
        h.ui.handoverChoice = .stop
        h.agent.submit("Task 1", source: .typed)
        await waitUntil { h.primary.sent.count == 1 }
        h.primary.push(.result(planLimitResult(resetsAt: inAnHour)))
        await waitUntil { h.agent.phase == .idle }
        let gate = AsyncGate()
        h.ui.onAskHandover = { _ in await gate.wait(); return .thisTaskOnly }
        h.agent.submit("Second task words", source: .typed)
        await waitUntil { h.agent.isHandoverCardOpen }
        h.agent.stop()
        gate.open()
        await settle(60)
        XCTAssertTrue(h.ui.notSent.contains("Second task words"))
        XCTAssertTrue(h.ui.handoverNotices.contains(.declined(successor: box.successor, reason: .user)))
    }

    func testAudit05FreezeStartedAfterTaskEndedNeverLeavesExecutorFrozen() async {
        // a) Stop right after Codex signal.
        let (h, _) = codexHarness()
        h.agent.handoverPolicy = { _ in .none }
        h.agent.submit("Work", source: .typed)
        await waitUntil { h.primary.sent.count == 1 }
        h.primary.push(.planLimitDetected)
        h.agent.stop()
        await settle(60)
        XCTAssertFalse(h.executor.isFrozen)

        // b) Signal and non-limit result in one turn.
        let (g, _) = codexHarness()
        g.agent.submit("Work", source: .typed)
        await waitUntil { g.primary.sent.count == 1 }
        g.primary.push(.planLimitDetected, .result(TurnResult(isError: true, subtype: "error_during_execution",
                                                             text: "x", terminalReason: TurnResult.modelAPIErrorReason)))
        await settle(60)
        XCTAssertFalse(g.executor.isFrozen)

        // c) Claude with successor: result then Stop; next task's clicks still execute.
        let (c, _) = makeHarness()
        c.agent.submit("Work", source: .typed)
        await waitUntil { c.primary.sent.count == 1 }
        c.primary.push(.result(planLimitResult(resetsAt: inAnHour)))
        c.agent.stop()
        await settle(60)
        XCTAssertFalse(c.executor.isFrozen)
        c.agent.handoverPolicy = { _ in .none }
        c.agent.submit("Press the button for me please", source: .typed)
        await waitUntil { c.primary.sent.count == 2 }
        c.primary.reply("click #1\ndone\n")
        await waitUntil { !c.agent.phase.isBusy }
        XCTAssertEqual(c.executor.performed.count, 1)
    }

    func testAudit06UntilResetKeepsTheSuccessorsConversation() async {
        let (h, _) = makeHarness()
        await grantUntilReset(h)
        let restarts = h.successorSession.restarts
        h.agent.submit("do the same with the second one", source: .typed)
        await waitUntil { h.successorSession.sent.count == 2 }
        XCTAssertEqual(h.successorSession.restarts, restarts, "Under untilReset consent, conversation continues without restart")
    }

    func testAudit07AITurnedOffOrModelSelectionInProgressSendsNothingUnderUntilResetConsent() async {
        // 1. mayStartAI == false.
        let (h, _) = makeHarness()
        await grantUntilReset(h)
        h.agent.mayStartAI = { _ in false }
        h.agent.submit("After AI was turned off", source: .typed)
        await settle(150)
        XCTAssertEqual(h.successorSession.sent.count, 1, "Must not send when mayStartAI is false")

        // 2. Quick model selection in progress (`checkingModelID != nil`).
        let (h2, _) = makeHarness()
        await grantUntilReset(h2)
        h2.agent.handoverIsModelSelectionInProgress = { true }
        h2.agent.submit("While picking another model", source: .typed)
        await settle(150)
        XCTAssertEqual(h2.successorSession.sent.count, 1, "Must not send while checking another model")
    }

    func testAudit08ReadinessThatIgnoresCancellationEndsAtTimeout() async {
        let (h, box) = makeHarness()
        let never = AsyncGate(), timeout = AsyncGate()
        box.readinessGate = never
        box.readinessTimeoutGate = timeout
        h.ui.handoverChoice = .thisTaskOnly
        h.agent.submit("Work", source: .typed)
        await waitUntil { h.primary.sent.count == 1 }
        h.primary.push(.result(planLimitResult(resetsAt: inAnHour)))
        await waitUntil { h.ui.handoverOffers.count == 1 }
        timeout.open()
        await waitUntil { !h.agent.phase.isBusy }
        XCTAssertEqual(h.successorSession.sent.count, 0)
        never.open()
        await settle(60)
        XCTAssertEqual(h.successorSession.sent.count, 0)
    }

    func testAudit09UnknownStepWithoutSuccessorStillNamesTheLimit() async {
        let (h, _) = makeHarness()
        h.agent.handoverPolicy = { _ in .none }
        h.agent.submit("Work", source: .typed)
        await waitUntil { h.primary.sent.count == 1 }
        h.executor.stepLog.record(ActionStepRecord(kind: .click, target: "Send", outcome: .unknown, consentOperation: .send))
        h.primary.push(.result(planLimitResult(resetsAt: inAnHour, text: "LIMIT TEXT")))
        await waitUntil { !h.agent.phase.isBusy }
        XCTAssertTrue(h.ui.errors.last?.contains("LIMIT TEXT") == true)
    }

    func testAudit10WordsWhileFreezingAreAppendedOrReturnedIfNotSent() async {
        // Without successor: words typed during Codex freeze are returned via agentInstructionNotSent.
        do {
            let (h, _) = codexHarness()
            h.agent.handoverPolicy = { _ in .none }
            h.agent.submit("Work", source: .typed)
            await waitUntil { h.primary.sent.count == 1 }
            h.primary.push(.planLimitDetected)
            await waitUntil { h.executor.freezeCount == 1 }
            h.agent.submit("and add the date", source: .typed)
            h.primary.push(.result(planLimitResult(resetsAt: inAnHour)))
            await waitUntil { !h.agent.phase.isBusy }
            XCTAssertTrue(h.ui.notSent.contains { $0.contains("add the date") })
            XCTAssertFalse(h.ui.handoverNotices.contains(.chooseOnCard))
        }

        // With successor: words typed during freeze reach successor after approval!
        do {
            let (h, _) = codexHarness()
            h.ui.handoverChoice = .thisTaskOnly
            h.agent.submit("Draft invite", source: .typed)
            await waitUntil { h.primary.sent.count == 1 }
            h.primary.push(.planLimitDetected)
            await waitUntil { h.executor.freezeCount == 1 }
            h.agent.submit("and add the date", source: .typed)
            h.primary.push(.result(planLimitResult(resetsAt: inAnHour)))
            await waitUntil { h.successorSession.sent.count == 1 }
            XCTAssertTrue(h.successorSession.sent[0].text.contains("Draft invite\nand add the date"))
            XCTAssertFalse(h.ui.handoverNotices.contains(.chooseOnCard))
        }
    }

    func testAudit11AutoAsksAgainAfterAccountChangeEvenWhenTheLimitWasCleared() {
        var store = AgentHandoverStore(now: { Date(timeIntervalSince1970: 1_800_000_000) })
        let next = HandoverSuccessor(providerID: "claude", modelID: "sonnet", providerName: "Claude Code", modelDisplayName: "Sonnet")
        let policy = HandoverPolicy(mode: .auto, successor: next)
        func identity(_ byte: UInt8) -> HandoverIdentity {
            HandoverIdentity(modelID: "sonnet", connection: ConnectionIdentity(provider: "claude"),
                             accountMark: .claude(.account(Data([byte]))))
        }
        store.observeAutomaticIdentity(for: .codex, policy: policy, currentIdentity: identity(1))
        store.recordLimit(for: .codex, rawResetsAt: nil)
        XCTAssertEqual(store.resolveDecision(for: .codex, policy: policy, currentSuccessorIdentity: identity(1)),
                       .proceedAutomatic(successor: next, viaUntilResetConsent: false))
        store.clearLimit(for: .codex) // User picks a Codex model by hand.
        store.recordLimit(for: .codex, rawResetsAt: nil)
        XCTAssertEqual(store.resolveDecision(for: .codex, policy: policy, currentSuccessorIdentity: identity(2)),
                       .askUser(successor: next), "Another account of the successor must ask even after clearLimit")
    }

    func testAudit12PickingAThirdModelEndsTheSubstitutionAtOnce() async {
        let (h, box) = makeHarness()
        await grantUntilReset(h)
        XCTAssertEqual(box.activeOverride, "codex/gpt-6.3-astra")
        box.configuredModel = "openai/gpt-5.4"
        box.primaryConnection = ConnectionIdentity(provider: "openai", credentialRevision: 1)
        h.agent.clearPlanLimit(forProviderID: "openai")
        h.agent.settingsChanged()
        XCTAssertNil(box.activeOverride, "Picking OpenAI ends the Codex substitution at once")
        XCTAssertNotNil(h.agent.activePlanLimit(for: .claude))
    }

    func testAudit13NewTaskAtSuccessorIsToldNotToGuessEarlierConversation() async {
        let (h, _) = makeHarness()
        await grantUntilReset(h)
        h.agent.submit("do the same with the second one", source: .typed)
        await waitUntil { h.successorSession.sent.count == 2 }
        XCTAssertTrue(h.successorSession.sent[1].text.contains("earlier conversation"))
    }

    func testAudit14InstantCommandThenHandoverKeepsUnknownCriticalStep() async {
        let (h, box) = makeHarness()
        await grantUntilReset(h)
        h.executor.failNext = "failed half way"
        h.executor.didPerform = { _ in }
        h.agent.submit("open Safari", source: .typed)
        h.executor.stepLog.record(ActionStepRecord(kind: .key, target: "Return", outcome: .unknown, consentOperation: .send))
        await waitUntil { !h.agent.phase.isBusy }
        XCTAssertEqual(h.successorSession.sent.count, 1, "K4 stops handover after failed instant command with unknown critical step")
        XCTAssertTrue(h.ui.handoverNotices.contains(.unknownCriticalOutcome(operations: [.send], successor: box.successor)))
    }

    func testAudit15UnknownClaudeAccountWithoutSuccessorEndsLikeToday() async {
        let (h, _) = makeHarness()
        h.agent.handoverPolicy = { _ in .none }
        h.agent.submit("Work", source: .typed)
        await waitUntil { h.primary.sent.count == 1 }
        h.primary.accountIsUnknown = true
        h.primary.push(.result(planLimitResult(resetsAt: inAnHour, text: "LIMIT TEXT")))
        await waitUntil { !h.agent.phase.isBusy }
        XCTAssertTrue(h.ui.connectionChanges.isEmpty)
        XCTAssertEqual(h.ui.errors, ["LIMIT TEXT"])
    }

    func testAudit16NoSuccessorMatchesTodayInTheOrdinaryCase() async {
        let (h, _) = makeHarness()
        h.agent.handoverPolicy = { _ in .none }
        h.agent.submit("Work", source: .typed)
        await waitUntil { h.primary.sent.count == 1 }
        let starts = h.primary.starts, restarts = h.primary.restarts
        h.primary.push(.result(planLimitResult(resetsAt: inAnHour, text: "LIMIT TEXT")))
        await waitUntil { !h.agent.phase.isBusy }
        XCTAssertEqual(h.ui.errors, ["LIMIT TEXT"])
        XCTAssertTrue(h.ui.connectionChanges.isEmpty)
        XCTAssertTrue(h.ui.notSent.isEmpty)
        XCTAssertTrue(h.agent.mayRepeatWhatIsShown())
        XCTAssertFalse(h.executor.isFrozen)
        h.agent.submit("Work again", source: .typed)
        await waitUntil { h.primary.sent.count == 2 }
        XCTAssertEqual(h.primary.starts + h.primary.restarts, starts + restarts, "No extra restart when no successor is configured")
        XCTAssertEqual(h.successorSession.sent.count, 0)
        h.agent.stop()
    }

    func testK3ChangeListIsResetAndForceFullAfterHandover() async {
        let (h, _) = makeHarness()
        h.ui.handoverChoice = .thisTaskOnly
        // Same window & unchanged elements across turns so `screenLists` switches to change-list mode on turn 2.
        h.perception.fixedWindowTitle = "Identical Window"
        h.agent.submit("Work on identical window", source: .typed)
        await waitUntil { h.primary.sent.count == 1 }
        XCTAssertTrue(h.primary.sent[0].text.contains("#1 button \"Button 1\""))

        // Turn 2 on primary sends a compact change list ("same as the full list") without repeating elements.
        h.primary.reply("click #1\nlook\n")
        await waitUntil { h.primary.sent.count == 2 }
        XCTAssertTrue(h.primary.sent[1].text.contains("same as the full list")
                      || h.primary.sent[1].text.contains("same window as the full list"),
                      "Precondition: screenLists is actively emitting change lists before handover")
        XCTAssertFalse(h.primary.sent[1].text.contains("#1 button \"Button 1\""))

        // Turn 2 hits plan limit -> hands over to successor on the exact same window.
        h.primary.push(.result(planLimitResult(resetsAt: inAnHour)))
        await waitUntil { h.successorSession.sent.count == 1 }
        let firstToSuccessor = h.successorSession.sent[0].text
        XCTAssertTrue(firstToSuccessor.contains("#1 button \"Button 1\""), "Successor must receive the FULL element list")
        XCTAssertTrue(firstToSuccessor.contains("#20 button \"Button 20\""))
        XCTAssertFalse(firstToSuccessor.contains("same as the full list"),
                       "Successor must never receive a change list referencing the predecessor's screen")
        XCTAssertFalse(firstToSuccessor.contains("same window as the full list"),
                       "Successor must never receive a change list referencing the predecessor's screen")
    }

    func testPrimaryAccountChangeClearsRecordedLimitOnNextNewTask() async {
        let (h, _) = makeHarness()
        var currentPrimaryAccount = HandoverAccountMark.claude(.account(Data([1])))
        h.agent.handoverPrimaryAccountMark = { provider in
            provider == .claude ? currentPrimaryAccount : nil
        }
        h.ui.handoverChoice = .untilReset
        h.agent.submit("Task 1", source: .typed)
        await waitUntil { h.primary.sent.count == 1 }
        h.primary.push(.result(planLimitResult(resetsAt: inAnHour)))
        await waitUntil { h.successorSession.sent.count == 1 }
        h.successorSession.reply("done\n")
        await waitUntil { h.agent.phase == .idle }
        XCTAssertNotNil(h.agent.activePlanLimit(for: .claude))

        // Switch Claude account before the next task -> limit clears, task runs on primary!
        currentPrimaryAccount = .claude(.account(Data([2])))
        h.agent.submit("Task 2 on new Claude account", source: .typed)
        await waitUntil { h.primary.sent.count == 2 }
        XCTAssertNil(h.agent.activePlanLimit(for: .claude))
        XCTAssertEqual(h.successorSession.sent.count, 1)
    }

    func testCodexSuccessorPlanLimitDetectedFreezesQueueImmediately() async {
        let (h, _) = makeHarness()
        h.ui.handoverChoice = .thisTaskOnly
        h.agent.submit("Work", source: .typed)
        await waitUntil { h.primary.sent.count == 1 }
        h.primary.push(.result(planLimitResult(resetsAt: inAnHour, text: "Claude limit")))
        await waitUntil { h.successorSession.sent.count == 1 }
        let freezesBefore = h.executor.freezeCount

        // Codex successor signals `.planLimitDetected` -> freezes executor immediately before `.result` arrives.
        h.successorSession.push(.planLimitDetected)
        await waitUntil { h.executor.freezeCount == freezesBefore + 1 }
        XCTAssertTrue(h.executor.isFrozen)

        h.successorSession.push(.result(planLimitResult(resetsAt: inAnHour, text: "Codex limit")))
        await waitUntil { !h.agent.phase.isBusy }
        XCTAssertFalse(h.executor.isFrozen)
        XCTAssertTrue(h.ui.errors.last?.contains("Claude limit") == true)
        XCTAssertTrue(h.ui.errors.last?.contains("Codex limit") == true)
    }

    func testCardTimeoutEmitsDeclinedWithNoAnswerReason() async {
        let (h, box) = makeHarness()
        let timeoutGate = AsyncGate()
        let neverAnswered = AsyncGate()
        box.cardTimeoutGate = timeoutGate
        h.ui.onAskHandover = { _ in await neverAnswered.wait(); return .thisTaskOnly }
        h.agent.submit("Work", source: .typed)
        await waitUntil { h.primary.sent.count == 1 }
        h.primary.push(.result(planLimitResult(resetsAt: inAnHour)))
        await waitUntil { h.agent.isHandoverCardOpen }
        timeoutGate.open()
        await waitUntil { h.agent.phase == .idle }
        XCTAssertTrue(h.ui.handoverNotices.contains(.declined(successor: box.successor, reason: .noAnswer)))
        neverAnswered.open()
    }

    // MARK: - Pause, refusal, demotion, and state-by-method regression tests

    /// Helper: advances an approved mid-task handover into `.switching` and pauses while the fresh screen is read.
    private func pauseHandoverInSwitching(_ h: Harness, task: String = "Work", primarySent: Int = 1) async {
        h.ui.handoverChoice = .thisTaskOnly
        h.agent.submit(task, source: .typed)
        await waitUntil(timeout: 5) { h.primary.sent.count == primarySent }
        h.perception.holdNext = true
        h.primary.push(.result(planLimitResult(resetsAt: inAnHour)))
        await waitUntil(timeout: 5) { h.perception.isHolding }
        h.agent.userTookOver()
        h.perception.release()
    }

    func testStopWordDuringHandoverPauseEndsHandoverWithoutSteeringPrimary() async {
        // Both voice and typed bar stop phrases during pause must call `stop()` and never steer the exhausted primary.
        for (word, source) in [("stop", InputSource.voice), ("nie", .typed), ("anuluj", .voice)] {
            let (h, _) = makeHarness()
            await pauseHandoverInSwitching(h)
            h.agent.submit(word, source: source)
            await settle(100)
            XCTAssertFalse(h.agent.phase.isBusy, "'\(word)' during pause must end the task")
            XCTAssertEqual(h.primary.sent.count, 1, "Exhausted primary must not receive '\(word)'")
            XCTAssertEqual(h.successorSession.sent.count, 0)
            XCTAssertNil(h.agent.pausedHandover)
            h.agent.stop()
        }
    }

    func testWordsSubmittedDuringHandoverPauseJoinTaskOnResume() async {
        // Both typed bar input and voice words during pause append to the task and wait for resume instead of steering.
        for source in [InputSource.typed, .voice] {
            let (h, _) = makeHarness()
            await pauseHandoverInSwitching(h)
            h.agent.submit("and add the date", source: source)
            XCTAssertEqual(h.agent.phase, .paused, "Appending words during pause must keep the task paused")
            XCTAssertEqual(h.primary.sent.count, 1, "Appended words must never go to the exhausted primary")
            h.agent.userResumed()
            await waitUntil(timeout: 5) { h.successorSession.sent.count == 1 }
            XCTAssertEqual(h.primary.sent.count, 1)
            XCTAssertTrue(h.successorSession.sent.first?.text.contains("add the date") == true)
            h.agent.stop()
        }
    }

    func testStopWordDuringPauseOfSecondTaskSendsNothingToSuccessor() async {
        let (h, _) = makeHarness()
        h.ui.handoverChoice = .thisTaskOnly
        h.agent.submit("Task 1", source: .typed)
        await waitUntil(timeout: 5) { h.primary.sent.count == 1 }
        h.primary.push(.result(planLimitResult(resetsAt: inAnHour)))
        await waitUntil(timeout: 5) { h.successorSession.sent.count == 1 }
        h.successorSession.reply("done\n")
        await waitUntil(timeout: 5) { h.agent.phase == .idle }
        h.perception.holdNext = true
        h.agent.submit("Task 2", source: .typed)
        await waitUntil(timeout: 5) { h.perception.isHolding }
        h.agent.userTookOver()
        h.perception.release()
        let before = h.successorSession.sent.count
        h.agent.submit("stop", source: .voice)
        await settle(150)
        XCTAssertEqual(h.successorSession.sent.count, before, "Task 2 and 'stop' must not reach the successor")
        XCTAssertFalse(h.agent.phase.isBusy)
        XCTAssertTrue(h.ui.notSent.contains("Task 2"))
        h.agent.stop()
    }

    func testNoSuccessorWordsDuringFreezePauseDoNotHangOnInterruptedOrPlanLimit() async {
        // Case 1: non-limit `.interrupted` result arrives while paused after words were added.
        let (h, _) = codexHarness()
        h.agent.handoverPolicy = { _ in .none }
        h.agent.submit("Work", source: .typed)
        await waitUntil(timeout: 5) { h.primary.sent.count == 1 }
        h.primary.push(.planLimitDetected)
        await waitUntil(timeout: 5) { h.executor.freezeCount == 1 }
        h.agent.userTookOver()
        h.agent.submit("and add the date", source: .typed)
        XCTAssertEqual(h.primary.sent.count, 1, "Pause must not steer the exhausted primary")
        h.primary.push(.result(.interrupted))
        await settle(150)
        h.primary.push(.planLimitDetected)
        await settle(50)
        h.primary.push(.result(planLimitResult(resetsAt: inAnHour, text: "LIMIT TEXT")))
        await settle(150)
        XCTAssertFalse(h.agent.phase.isBusy, "Task must not hang when non-limit result ends a paused freeze")
        XCTAssertTrue(h.ui.notSent.contains { $0.contains("add the date") })
        h.agent.stop()

        // Case 2: plan-limit result arrives while paused without a successor, then user resumes.
        let (g, _) = codexHarness()
        g.agent.handoverPolicy = { _ in .none }
        g.agent.submit("Work", source: .typed)
        await waitUntil(timeout: 5) { g.primary.sent.count == 1 }
        g.primary.push(.planLimitDetected)
        await waitUntil(timeout: 5) { g.executor.freezeCount == 1 }
        g.agent.userTookOver()
        g.agent.submit("and add the date", source: .typed)
        g.primary.push(.result(planLimitResult(resetsAt: inAnHour, text: "LIMIT TEXT")))
        g.agent.userResumed()
        await waitUntil(timeout: 5) { !g.agent.phase.isBusy }
        XCTAssertEqual(g.primary.sent.count, 1)
        XCTAssertTrue(g.ui.errors.contains("LIMIT TEXT"))
        XCTAssertTrue(g.ui.notSent.contains { $0.contains("add the date") })
        g.agent.stop()
    }

    func testRefusedStartDuringConsentedTaskClearsSubstituteState() async {
        let (h, box) = makeHarness()
        await grantUntilReset(h)
        h.perception.holdNext = true
        h.agent.submit("Task 2", source: .typed)
        await waitUntil(timeout: 5) { h.perception.isHolding }
        h.agent.mayStartAI = { _ in false }
        h.perception.release()
        await waitUntil(timeout: 5) { !h.agent.phase.isBusy }
        XCTAssertTrue(h.agent.handoverConnectionsInUse.isEmpty, "Refused start must release successor connection")
        h.agent.mayStartAI = { _ in true }
        box.configuredModel = "openai/gpt-5.4"
        box.primaryConnection = ConnectionIdentity(provider: "openai", credentialRevision: 1)
        h.agent.handleManualModelSelection(providerID: "openai")
        h.agent.submit("Task 3", source: .typed)
        await waitUntil(timeout: 5) { h.primary.sent.count == 2 }
        XCTAssertEqual(h.primary.sent.count, 2, "Next task on manually selected model must start cleanly")
        XCTAssertTrue(h.ui.errors.isEmpty)
        h.agent.stop()
    }

    func testWordsTypedWhileFreezingReturnWhenTurnEndsWithoutLimit() async {
        let (h, _) = codexHarness()
        h.agent.submit("Work", source: .typed)
        await waitUntil(timeout: 5) { h.primary.sent.count == 1 }
        h.primary.push(.planLimitDetected)
        await waitUntil(timeout: 5) { h.executor.freezeCount == 1 }
        h.agent.submit("and add the date", source: .typed)
        h.primary.push(.result(TurnResult(isError: true, subtype: "error_during_execution", text: "Lost",
                                          terminalReason: TurnResult.connectionLostReason)))
        await waitUntil(timeout: 5) { !h.agent.phase.isBusy }
        XCTAssertTrue(h.ui.notSent.contains { $0.contains("add the date") }, "Words appended during freeze must return")
    }

    func testWordsAddedBeforeOrDuringPauseReturnAfterIdentityChangeOnResume() async {
        let (h, box) = makeHarness()
        h.ui.handoverChoice = .stop
        h.agent.submit("Task 1", source: .typed)
        await waitUntil(timeout: 5) { h.primary.sent.count == 1 }
        h.primary.push(.result(planLimitResult(resetsAt: inAnHour)))
        await waitUntil(timeout: 5) { h.agent.phase == .idle }
        h.ui.handoverChoice = .thisTaskOnly
        h.perception.holdNext = true
        h.agent.submit("Task 2", source: .typed)
        await waitUntil(timeout: 5) { h.perception.isHolding }
        h.agent.submit("and add the date", source: .typed)
        h.agent.userTookOver()
        h.perception.release()
        h.agent.submit("also include totals", source: .typed)
        box.successorIdentity.connection.accountRevision = 2
        box.successorIdentity.accountMark = .codex(revision: 2, signedIn: true)
        h.agent.userResumed()
        await waitUntil(timeout: 5) { !h.agent.phase.isBusy }
        XCTAssertEqual(h.successorSession.sent.count, 0)
        XCTAssertTrue(h.ui.notSent.contains { $0.contains("Task 2") && $0.contains("add the date") && $0.contains("include totals") })
    }

    func testAutoStaysDemotedWhenOnlyModelOfSameProviderChangesAndClearsOnProviderChange() {
        var store = AgentHandoverStore(now: { Date(timeIntervalSince1970: 1_800_000_000) })
        func claudePolicy(_ model: String) -> HandoverPolicy {
            HandoverPolicy(mode: .auto, successor: HandoverSuccessor(providerID: "claude", modelID: model,
                                                                     providerName: "Claude Code", modelDisplayName: model))
        }
        func claudeIdentity(_ model: String, _ byte: UInt8) -> HandoverIdentity {
            HandoverIdentity(modelID: model, connection: ConnectionIdentity(provider: "claude"),
                             accountMark: .claude(.account(Data([byte]))))
        }
        store.observeAutomaticIdentity(for: .codex, policy: claudePolicy("sonnet"), currentIdentity: claudeIdentity("sonnet", 1))
        store.observeAutomaticIdentity(for: .codex, policy: claudePolicy("sonnet"), currentIdentity: claudeIdentity("sonnet", 2))
        store.observeAutomaticIdentity(for: .codex, policy: claudePolicy("opus"), currentIdentity: claudeIdentity("opus", 2))
        store.recordLimit(for: .codex, rawResetsAt: nil)
        XCTAssertEqual(store.resolveDecision(for: .codex, policy: claudePolicy("opus"),
                                             currentSuccessorIdentity: claudeIdentity("opus", 2)),
                       .askUser(successor: claudePolicy("opus").successor!),
                       "Changing only the model of the same provider must keep `.auto` demoted to `.ask`")

        // Switching to a different successor provider clears the prior provider's demotion.
        let openaiPolicy = HandoverPolicy(mode: .auto,
                                          successor: HandoverSuccessor(providerID: "openai", modelID: "openai/gpt-5.4",
                                                                       providerName: "OpenAI", modelDisplayName: "GPT-5.4"))
        let openaiIdentity = HandoverIdentity(modelID: "openai/gpt-5.4",
                                              connection: ConnectionIdentity(provider: "openai", credentialRevision: 1),
                                              accountMark: .none)
        store.observeAutomaticIdentity(for: .codex, policy: openaiPolicy, currentIdentity: openaiIdentity)
        XCTAssertEqual(store.resolveDecision(for: .codex, policy: openaiPolicy, currentSuccessorIdentity: openaiIdentity),
                       .proceedAutomatic(successor: openaiPolicy.successor!, viaUntilResetConsent: false))
    }

    func testStopExpiredConsentAndDoublePauseKeepConsentBound() async {
        // Stop during pause, then a late resume must send nothing.
        let (h, _) = makeHarness()
        await pauseHandoverInSwitching(h)
        h.agent.stop()
        h.agent.userResumed()
        await settle(100)
        XCTAssertEqual(h.successorSession.sent.count, 0)
        XCTAssertNil(h.agent.pausedHandover)
        XCTAssertNil(h.agent.activeSubstitution)

        // "Until reset" expires during a pause of a consented task.
        let (g, box) = makeHarness()
        await grantUntilReset(g)
        g.perception.holdNext = true
        g.agent.submit("Task 2", source: .typed)
        await waitUntil(timeout: 5) { g.perception.isHolding }
        g.agent.userTookOver()
        g.perception.release()
        box.now = inAnHour.addingTimeInterval(65)
        g.agent.userResumed()
        await waitUntil(timeout: 5) { !g.agent.phase.isBusy }
        XCTAssertEqual(g.successorSession.sent.count, 1)
        XCTAssertTrue(g.ui.notSent.contains("Task 2"))

        // Two pauses in a row send one message and show one card.
        let (k, _) = makeHarness()
        await pauseHandoverInSwitching(k)
        k.agent.userResumed()
        k.agent.userTookOver()
        k.agent.userResumed()
        await waitUntil(timeout: 5) { k.successorSession.sent.count >= 1 }
        await settle(80)
        XCTAssertEqual(k.successorSession.sent.count, 1)
        XCTAssertEqual(k.ui.handoverOffers.count, 1)
        k.agent.stop()
    }

    func testSteerAndIdleLifecycleAfterCredentialOrAccountChangesSendNothing() async {
        // Key change during a running task on the successor: a steer must not follow.
        let (h, box) = makeHarness()
        await grantUntilReset(h)
        h.agent.submit("Task 2", source: .typed)
        await waitUntil(timeout: 5) { h.successorSession.sent.count == 2 }
        box.successorIdentity.connection.credentialRevision = 9
        h.agent.submit("more", source: .typed)
        h.successorSession.push(.result(.interrupted))
        await settle(150)
        XCTAssertEqual(h.successorSession.sent.count, 2)

        // Account change while idle: prewarm and settingsChanged send no message, next task asks.
        let (g, gbox) = makeHarness()
        await grantUntilReset(g)
        gbox.successorIdentity.connection.accountRevision = 2
        gbox.successorIdentity.accountMark = .codex(revision: 2, signedIn: true)
        g.agent.settingsChanged()
        g.agent.prewarm()
        g.ui.handoverChoice = .stop
        g.agent.submit("Task 2", source: .typed)
        await waitUntil(timeout: 5) { !g.agent.phase.isBusy }
        XCTAssertEqual(g.successorSession.sent.count, 1)
        XCTAssertEqual(g.ui.handoverOffers.count, 2)
    }

    func testPausedHandoverKeepsConnectionsInUse() async {
        // Paused in `.switching`: successor remains in use so Settings cannot mutate it.
        let (h, _) = makeHarness()
        await pauseHandoverInSwitching(h)
        XCTAssertTrue(h.agent.handoverConnectionsInUse.contains("codex"),
                      "Successor must stay in use while handover is paused before switching")
        h.agent.stop()
        XCTAssertTrue(h.agent.handoverConnectionsInUse.isEmpty)

        // Paused in `.freezing`: predecessor remains in use.
        let (c, _) = codexHarness()
        c.agent.submit("Work", source: .typed)
        await waitUntil(timeout: 5) { c.primary.sent.count == 1 }
        c.primary.push(.planLimitDetected)
        await waitUntil(timeout: 5) { c.executor.freezeCount == 1 }
        c.agent.userTookOver()
        XCTAssertTrue(c.agent.handoverConnectionsInUse.contains("codex"),
                      "Predecessor must stay in use while freeze is paused")
        c.agent.stop()
        XCTAssertTrue(c.agent.handoverConnectionsInUse.isEmpty)
    }

    func testNewConversationPrewarmAndSessionTerminationAcrossHandoverStates() async {
        // 1. `newConversation` while handover card is open cancels cleanly and returns unsent words.
        let (h, box) = makeHarness()
        h.ui.handoverChoice = .stop
        h.agent.submit("Task 1", source: .typed)
        await waitUntil(timeout: 5) { h.primary.sent.count == 1 }
        h.primary.push(.result(planLimitResult(resetsAt: inAnHour)))
        await waitUntil(timeout: 5) { h.agent.phase == .idle }
        let cardGate = AsyncGate()
        h.ui.onAskHandover = { _ in await cardGate.wait(); return .thisTaskOnly }
        h.agent.submit("Second task", source: .typed)
        await waitUntil(timeout: 5) { h.agent.isHandoverCardOpen }
        h.agent.prewarm() // No-op while card is open.
        h.agent.newConversation()
        cardGate.open()
        await settle(80)
        XCTAssertEqual(h.agent.phase, .idle)
        XCTAssertEqual(h.successorSession.sent.count, 0)
        XCTAssertTrue(h.ui.notSent.contains("Second task"))
        XCTAssertTrue(h.ui.handoverNotices.contains(.declined(successor: box.successor, reason: .user)))

        // 2. `sessionTerminated` during paused handover clears state and returns appended words.
        let (p, _) = makeHarness()
        await pauseHandoverInSwitching(p)
        p.agent.submit("extra note", source: .typed)
        p.agent.prewarm() // No-op while paused.
        p.router.terminationHandler?("process exited")
        await waitUntil(timeout: 5) { !p.agent.phase.isBusy }
        XCTAssertNil(p.agent.pausedHandover)
        XCTAssertTrue(p.agent.handoverConnectionsInUse.isEmpty)
        XCTAssertTrue(p.ui.notSent.contains { $0.contains("extra note") })
        XCTAssertEqual(p.successorSession.sent.count, 0)

        // 3. `stopForMissingPermission` during `.switching` clears handover state without emitting `.declined`.
        let (m, _) = makeHarness()
        m.ui.handoverChoice = .thisTaskOnly
        m.agent.submit("Work", source: .typed)
        await waitUntil(timeout: 5) { m.primary.sent.count == 1 }
        m.perception.holdNext = true
        m.primary.push(.result(planLimitResult(resetsAt: inAnHour)))
        await waitUntil(timeout: 5) { m.perception.isHolding }
        m.agent.submit("extra detail", source: .typed)
        m.agent.stopForMissingPermission(.accessibility(appName: nil))
        m.perception.release()
        await settle(80)
        XCTAssertEqual(m.agent.phase, .idle)
        XCTAssertTrue(m.agent.handoverConnectionsInUse.isEmpty)
        XCTAssertFalse(m.ui.handoverNotices.contains {
            if case .declined = $0 { return true }
            return false
        })
        XCTAssertTrue(m.ui.missingPermissions.last?.instruction?.contains("extra detail") == true)
        XCTAssertEqual(m.successorSession.sent.count, 0)
    }

    func testMayRepeatWhatIsShownDropsForeignConversationWhenUntilResetExpires() async {
        let (h, box) = makeHarness()
        await grantUntilReset(h)
        XCTAssertTrue(h.agent.mayRepeatWhatIsShown(), "Valid until-reset substitution may still repeat")
        box.now = inAnHour.addingTimeInterval(65)
        XCTAssertFalse(h.agent.mayRepeatWhatIsShown(),
                       "Expired until-reset substitution must revert to primary and reject repeating the successor's screen")
        XCTAssertNil(box.activeOverride)
        XCTAssertNil(h.agent.activeSubstitution)
    }

    func testMidTaskMayStartFalseUsesNotReadyMessageInsteadOfAccountChanged() async {
        let (h, box) = makeHarness()
        h.ui.handoverChoice = .thisTaskOnly
        h.agent.submit("Work", source: .typed)
        await waitUntil(timeout: 5) { h.primary.sent.count == 1 }
        h.perception.holdNext = true
        h.primary.push(.result(planLimitResult(resetsAt: inAnHour, text: "Claude limit")))
        await waitUntil(timeout: 5) { h.perception.isHolding }
        h.agent.mayStartAI = { _ in false }
        h.perception.release()
        await waitUntil(timeout: 5) { !h.agent.phase.isBusy }
        XCTAssertEqual(h.successorSession.sent.count, 0)
        let lastError = h.ui.errors.last ?? ""
        XCTAssertTrue(lastError.contains(HandoverMessages.notReadyToStartMessage(successorName: box.successor.providerName)),
                      "Expected not-ready message, got: \(lastError)")
        XCTAssertFalse(lastError.contains(HandoverMessages.connectionChangedMessage(successorName: box.successor.providerName)))
    }

    func testCodexWithoutSuccessorDoesNotRecordLimitWhenAccountIsUncertain() async {
        let (h, _) = codexHarness()
        h.agent.handoverPolicy = { _ in .none }
        h.agent.handoverPrimaryAccountMark = { _ in .codex(revision: 1, signedIn: true, uncertain: true) }
        h.agent.submit("Work", source: .typed)
        await waitUntil(timeout: 5) { h.primary.sent.count == 1 }
        h.primary.push(.planLimitDetected)
        await waitUntil(timeout: 5) { h.executor.freezeCount == 1 }
        h.primary.push(.result(planLimitResult(resetsAt: inAnHour, text: "CODEX LIMIT")))
        await waitUntil(timeout: 5) { !h.agent.phase.isBusy }
        XCTAssertTrue(h.ui.errors.contains("CODEX LIMIT"))
        XCTAssertNil(h.agent.activePlanLimit(for: .codex), "Uncertain Codex account must not pin a plan limit")
    }

    /// The answer on the card keeps its meaning when the user takes the mouse before anything is sent.
    func testPauseDuringReadinessAfterCardApprovalKeepsTheAnswer() async {
        for choice in [HandoverChoice.untilReset, .thisTaskOnly] {
            let (h, box) = makeHarness()
            box.policyMode = .auto
            h.agent.noteAutomaticSuccessorIdentities()
            // Account changes -> demotes `.auto` to `.ask`.
            box.successorIdentity.connection.accountRevision = 2
            box.successorIdentity.accountMark = .codex(revision: 2, signedIn: true)
            h.agent.noteAutomaticSuccessorIdentities()

            let gate = AsyncGate()
            var checkCount = 0
            h.agent.handoverCheckReadiness = { _ in
                checkCount += 1
                if checkCount == 1 { await gate.wait() }
                return nil
            }
            h.ui.handoverChoice = choice
            h.agent.submit("Task 1", source: .typed)
            await waitUntil(timeout: 5) { h.primary.sent.count == 1 }
            h.primary.push(.result(planLimitResult(resetsAt: inAnHour)))
            await waitUntil(timeout: 5) { h.ui.handoverOffers.count == 1 }
            // Card approved while readiness is still waiting on `gate` -> phase becomes `.starting`, so pause works.
            await waitUntil(timeout: 5) { h.agent.phase == .starting }
            h.agent.userTookOver()
            XCTAssertEqual(h.agent.phase, .paused)
            gate.open()
            h.agent.userResumed()
            await waitUntil(timeout: 5) { h.successorSession.sent.count == 1 }
            XCTAssertEqual(h.agent.activeSubstitution?.scope, choice == .untilReset ? .untilReset : .currentTaskOnly)
            h.successorSession.reply("done\n")
            await waitUntil(timeout: 5) { h.agent.phase == .idle }

            h.agent.submit("Task 2", source: .typed)
            await waitUntil(timeout: 5) { h.successorSession.sent.count == 2 }
            XCTAssertEqual(h.ui.handoverOffers.count, choice == .untilReset ? 1 : 2, "\(choice)")
            h.agent.stop()
        }
    }

    // MARK: - Post-audit regression tests (ticket 05)

    /// A yes "until the reset" for an account that changed under "Take over automatically" ends with that limit: the next one asks.
    func testUntilResetForAChangedAccountCoversThatLimitOnly() async {
        let (h, box) = makeHarness()
        box.policyMode = .auto
        h.agent.noteAutomaticSuccessorIdentities()
        box.successorIdentity.connection.accountRevision = 2
        box.successorIdentity.accountMark = .codex(revision: 2, signedIn: true)
        h.agent.noteAutomaticSuccessorIdentities()

        h.ui.handoverChoice = .untilReset
        h.agent.submit("Task 1", source: .typed)
        await waitUntil(timeout: 5) { h.primary.sent.count == 1 }
        h.primary.push(.result(planLimitResult(resetsAt: inAnHour)))
        await waitUntil(timeout: 5) { h.successorSession.sent.count == 1 }
        XCTAssertEqual(h.ui.handoverOffers.count, 1)
        h.successorSession.reply("done\n")
        await waitUntil(timeout: 5) { h.agent.phase == .idle }

        // Until the reset, no more questions, also after a look at the account.
        h.agent.noteAutomaticSuccessorIdentities()
        h.agent.submit("Task 2", source: .typed)
        await waitUntil(timeout: 5) { h.successorSession.sent.count == 2 }
        XCTAssertEqual(h.ui.handoverOffers.count, 1)
        h.successorSession.reply("done\n")
        await waitUntil(timeout: 5) { h.agent.phase == .idle }

        // The next limit, after the reset: "Take over automatically" didn't come back for the new account.
        let reset = inAnHour
        box.now = reset.addingTimeInterval(65)
        h.agent.submit("Task 3", source: .typed)
        await waitUntil(timeout: 5) { h.primary.sent.count == 2 }
        h.primary.push(.result(planLimitResult(resetsAt: box.now.addingTimeInterval(3600))))
        await waitUntil(timeout: 5) { h.ui.handoverOffers.count == 2 }
        XCTAssertEqual(h.ui.handoverOffers.count, 2, "the next limit must ask again")
        h.agent.stop()
    }

    /// Only the user's own choice in Settings restores "Take over automatically" after the account changed.
    func testChoosingTakeOverAgainInSettingsRestoresIt() async {
        let (h, box) = makeHarness()
        box.policyMode = .auto
        h.agent.noteAutomaticSuccessorIdentities()
        box.successorIdentity.connection.accountRevision = 2
        box.successorIdentity.accountMark = .codex(revision: 2, signedIn: true)
        h.agent.notifySuccessorConnectionChanged(providerID: "codex")
        box.policyMode = .ask // What Settings do then.
        h.agent.reconcileSubstitutionAfterSettingsChange()
        box.policyMode = .auto
        h.agent.reconcileSubstitutionAfterSettingsChange()

        h.agent.submit("Task", source: .typed)
        await waitUntil(timeout: 5) { h.primary.sent.count == 1 }
        h.primary.push(.result(planLimitResult(resetsAt: inAnHour)))
        await waitUntil(timeout: 5) { h.successorSession.sent.count == 1 }
        XCTAssertEqual(h.ui.handoverOffers.count, 0)
        h.agent.stop()
    }

    func testLeavingTakeOverBetweenTasksEndsTheSubstitutionAndStopEndsTheApproval() async {
        // "Take over automatically", then "Ask me" between two tasks: the bar no longer names the successor.
        do {
            let (h, box) = makeHarness()
            box.policyMode = .auto
            h.agent.noteAutomaticSuccessorIdentities()
            h.agent.submit("Task 1", source: .typed)
            await waitUntil(timeout: 5) { h.primary.sent.count == 1 }
            h.primary.push(.result(planLimitResult(resetsAt: inAnHour)))
            await waitUntil(timeout: 5) { h.successorSession.sent.count == 1 }
            h.successorSession.reply("done\n")
            await waitUntil(timeout: 5) { h.agent.phase == .idle }
            XCTAssertNotNil(h.agent.activeSubstitution)
            box.policyMode = .ask
            h.agent.reconcileSubstitutionAfterSettingsChange()
            XCTAssertNil(h.agent.activeSubstitution)
            XCTAssertNil(box.activeOverride)
        }
        // "Use until the reset" on the card, then "Stop the task" and "Ask me" again: the old yes doesn't come back.
        do {
            let (h, box) = makeHarness()
            h.ui.handoverChoice = .untilReset
            h.agent.submit("Task 1", source: .typed)
            await waitUntil(timeout: 5) { h.primary.sent.count == 1 }
            h.primary.push(.result(planLimitResult(resetsAt: inAnHour)))
            await waitUntil(timeout: 5) { h.successorSession.sent.count == 1 }
            h.successorSession.reply("done\n")
            await waitUntil(timeout: 5) { h.agent.phase == .idle }
            box.policyMode = .stop
            h.agent.reconcileSubstitutionAfterSettingsChange()
            XCTAssertNil(h.agent.activeSubstitution)
            box.policyMode = .ask
            h.agent.reconcileSubstitutionAfterSettingsChange()
            h.agent.submit("Task 2", source: .typed)
            await waitUntil(timeout: 5) { h.ui.handoverOffers.count == 2 }
            XCTAssertEqual(h.ui.handoverOffers.count, 2)
            h.agent.stop()
        }
    }

    func testThisTaskOnlyAfterAutoDemotionAsksAgainOnNextTask() async {
        let (h, box) = makeHarness()
        box.policyMode = .auto
        h.agent.noteAutomaticSuccessorIdentities()
        // Account changes in flight -> demotes `.auto` to `.ask`.
        box.successorIdentity.connection.accountRevision = 2
        box.successorIdentity.accountMark = .codex(revision: 2, signedIn: true)
        h.agent.noteAutomaticSuccessorIdentities()

        h.ui.handoverChoice = .thisTaskOnly
        h.agent.submit("Task 1", source: .typed)
        await waitUntil(timeout: 5) { h.primary.sent.count == 1 }
        h.primary.push(.result(planLimitResult(resetsAt: inAnHour)))
        await waitUntil(timeout: 5) { h.successorSession.sent.count == 1 }
        XCTAssertEqual(h.ui.handoverOffers.count, 1)
        h.successorSession.reply("done\n")
        await waitUntil(timeout: 5) { h.agent.phase == .idle }

        // Choosing "Finish this task" MUST NOT acknowledge the auto demotion: Task 2 asks again!
        h.agent.submit("Task 2", source: .typed)
        await waitUntil(timeout: 5) { h.ui.handoverOffers.count == 2 }
        await waitUntil(timeout: 5) { h.successorSession.sent.count == 2 }
        h.successorSession.reply("done\n")
        await waitUntil(timeout: 5) { h.agent.phase == .idle }
    }

    func testClaudeAndCodexWithoutSuccessorEmitLimitReachedNoSuccessor() async {
        // Claude default `.ask` with no successor emits `.limitReachedNoSuccessor(limitedProvider: .claude)`.
        do {
            let (h, _) = makeHarness()
            h.agent.handoverPolicy = { _ in HandoverPolicy(mode: .ask, successor: nil) }
            h.agent.submit("Task Claude", source: .typed)
            await waitUntil(timeout: 5) { h.primary.sent.count == 1 }
            h.primary.push(.result(planLimitResult(resetsAt: inAnHour, text: "CLAUDE LIMIT")))
            await waitUntil(timeout: 5) { !h.agent.phase.isBusy }
            XCTAssertTrue(h.ui.handoverNotices.contains(.limitReachedNoSuccessor(limitedProvider: .claude)),
                          "Claude limit without successor in .ask mode must offer Choose successor")
        }
        // Codex default `.ask` with no successor emits `.limitReachedNoSuccessor(limitedProvider: .codex)`.
        do {
            let (h, _) = codexHarness()
            h.agent.handoverPolicy = { _ in HandoverPolicy(mode: .ask, successor: nil) }
            h.agent.submit("Task Codex", source: .typed)
            await waitUntil(timeout: 5) { h.primary.sent.count == 1 }
            h.primary.push(.planLimitDetected)
            await waitUntil(timeout: 5) { h.executor.freezeCount == 1 }
            h.primary.push(.result(planLimitResult(resetsAt: inAnHour, text: "CODEX LIMIT")))
            await waitUntil(timeout: 5) { !h.agent.phase.isBusy }
            XCTAssertTrue(h.ui.handoverNotices.contains(.limitReachedNoSuccessor(limitedProvider: .codex)),
                          "Codex limit without successor in .ask mode must offer Choose successor")
        }
        // `.stop` mode without successor must NOT emit `.limitReachedNoSuccessor`.
        do {
            let (h, _) = makeHarness()
            h.agent.handoverPolicy = { _ in HandoverPolicy(mode: .stop, successor: nil) }
            h.agent.submit("Task Stop", source: .typed)
            await waitUntil(timeout: 5) { h.primary.sent.count == 1 }
            h.primary.push(.result(planLimitResult(resetsAt: inAnHour, text: "CLAUDE STOP")))
            await waitUntil(timeout: 5) { !h.agent.phase.isBusy }
            XCTAssertFalse(h.ui.handoverNotices.contains {
                if case .limitReachedNoSuccessor = $0 { return true }
                return false
            })
        }
        // Codex uncertain account without successor must NOT emit `.limitReachedNoSuccessor`.
        do {
            let (h, _) = codexHarness()
            h.agent.handoverPolicy = { _ in HandoverPolicy(mode: .ask, successor: nil) }
            h.agent.handoverPrimaryAccountMark = { _ in .codex(revision: 1, signedIn: true, uncertain: true) }
            h.agent.submit("Task Uncertain", source: .typed)
            await waitUntil(timeout: 5) { h.primary.sent.count == 1 }
            h.primary.push(.planLimitDetected)
            await waitUntil(timeout: 5) { h.executor.freezeCount == 1 }
            h.primary.push(.result(planLimitResult(resetsAt: inAnHour, text: "CODEX UNCERTAIN")))
            await waitUntil(timeout: 5) { !h.agent.phase.isBusy }
            XCTAssertFalse(h.ui.handoverNotices.contains {
                if case .limitReachedNoSuccessor = $0 { return true }
                return false
            })
        }
    }

    func testAutoHandoverShowsUntilResetSubstitutionDuringAndBetweenTasks() async {
        let (h, box) = makeHarness()
        box.policyMode = .auto
        h.agent.noteAutomaticSuccessorIdentities()

        h.agent.submit("Task 1", source: .typed)
        await waitUntil(timeout: 5) { h.primary.sent.count == 1 }
        h.primary.push(.result(planLimitResult(resetsAt: inAnHour)))
        await waitUntil(timeout: 5) { h.successorSession.sent.count == 1 }
        XCTAssertEqual(h.ui.handoverOffers.count, 0)
        XCTAssertEqual(h.agent.activeSubstitution?.scope, .untilReset,
                       ".auto mode must report until-reset substitution during task")

        h.successorSession.reply("done\n")
        await waitUntil(timeout: 5) { h.agent.phase == .idle }
        XCTAssertEqual(h.agent.activeSubstitution?.scope, .untilReset,
                       ".auto mode must keep showing until-reset substitution between tasks")

        // Task 2 proceeds automatically without a card.
        h.agent.submit("Task 2", source: .typed)
        await waitUntil(timeout: 5) { h.successorSession.sent.count == 2 }
        XCTAssertEqual(h.ui.handoverOffers.count, 0)
        h.successorSession.reply("done\n")
        await waitUntil(timeout: 5) { h.agent.phase == .idle }
        // Switching away from `.auto` to `.ask` must NOT leave a phantom until-reset consent behind!
        box.policyMode = .ask
        h.agent.settingsChanged()
        XCTAssertNil(h.agent.activeSubstitution,
                     ".auto handover must not persist a phantom until-reset consent after mode changes to .ask")
    }

    // MARK: What the audit of the whole release found

    /// "Take over automatically": the next task goes on in the successor's conversation, as with "Use … until".
    func testTakingOverAutomaticallyKeepsTheSuccessorsConversation() async {
        let (h, box) = makeHarness()
        box.policyMode = .auto
        h.agent.noteAutomaticSuccessorIdentities()
        h.agent.submit("Task 1", source: .typed)
        await waitUntil(timeout: 5) { h.primary.sent.count == 1 }
        h.primary.push(.result(planLimitResult(resetsAt: inAnHour)))
        await waitUntil(timeout: 5) { h.successorSession.sent.count == 1 }
        h.successorSession.reply("done\n")
        await waitUntil(timeout: 5) { h.agent.phase == .idle }
        XCTAssertEqual(h.executor.handedOverCount, 1, "no yes given to the first AI counts for the second")
        let restarts = h.successorSession.restarts
        h.agent.submit("do the same with the second one", source: .typed)
        await waitUntil(timeout: 5) { h.successorSession.sent.count == 2 }
        XCTAssertEqual(h.successorSession.restarts, restarts)
        XCTAssertEqual(h.ui.handoverOffers.count, 0)
        h.successorSession.reply("done\n")
        await waitUntil(timeout: 5) { h.agent.phase == .idle }

        // Another account in between: the conversation doesn't go on, and the card asks.
        box.successorIdentity.connection.accountRevision = 2
        box.successorIdentity.accountMark = .codex(revision: 2, signedIn: true)
        h.ui.handoverChoice = .stop
        h.agent.submit("and the third", source: .typed)
        await waitUntil(timeout: 5) { h.ui.handoverOffers.count == 1 }
        await waitUntil(timeout: 5) { !h.agent.phase.isBusy }
        XCTAssertEqual(h.successorSession.sent.count, 2)
    }

    func testAfterTheResetTheBarNamesTheUsersModelAgain() async {
        // The bar opens while the successor's session still runs, or the clock takes the row away while nobody looks.
        for notice in ["bar", "clock"] {
            let (h, box) = makeHarness()
            await grantUntilReset(h)
            XCTAssertNotNil(box.activeOverride)
            box.now = box.now.addingTimeInterval(9 * 24 * 3600)
            XCTAssertTrue(h.router.isRunning)
            if notice == "bar" { h.agent.prewarm() } else { h.agent.reconcileSubstitutionAfterSettingsChange() }
            XCTAssertNil(box.activeOverride, notice)
            XCTAssertNil(h.agent.activeSubstitution, notice)
        }
    }

    func testAnAgentsTaskDoesNotStartWhileASuccessorStandsIn() async {
        let (h, box) = makeHarness()
        box.policyMode = .auto
        h.agent.noteAutomaticSuccessorIdentities()
        h.agent.submit("Task 1", source: .typed)
        await waitUntil(timeout: 5) { h.primary.sent.count == 1 }
        h.primary.push(.result(planLimitResult(resetsAt: inAnHour)))
        await waitUntil(timeout: 5) { h.successorSession.sent.count == 1 }
        h.successorSession.reply("done\n")
        await waitUntil(timeout: 5) { h.agent.phase == .idle }
        XCTAssertEqual(h.agent.activeSubstitution?.scope, .untilReset)
        XCTAssertFalse(h.agent.startAgentTask("agent", app: TaskApp(bundleID: "com.apple.mail", name: "Mail")))
        XCTAssertNil(h.agent.agentTask)
        XCTAssertEqual(h.successorSession.sent.count, 1)
        XCTAssertEqual(h.primary.sent.count, 1)
    }

    /// The successor of the user's own task reads its words as the user's own task does, whatever ran before.
    func testTheUsersSuccessorAfterAnAgentsTaskHasItsOwnWords() async {
        for (mode, choice) in [(HandoverMode.ask, HandoverChoice.thisTaskOnly), (.ask, .untilReset), (.auto, .stop)] {
            for (word, asks) in [("ask \"Q?\"", true), ("confirm \"Q?\"", true), ("stop", false)] {
                let (h, box) = makeHarness(policyMode: mode)
                h.ui.handoverChoice = choice
                XCTAssertTrue(h.agent.startAgentTask("A", app: TaskApp(bundleID: "notes", name: "Notes")))
                await waitUntil(timeout: 3) { h.primary.sent.count == 1 }
                h.primary.reply("click #99\n") // A failed step and a reminder that are not the user's.
                await waitUntil(timeout: 3) { h.primary.sent.count == 2 }
                h.primary.push(.result(planLimitResult(resetsAt: box.now.addingTimeInterval(3600))))
                await waitUntil(timeout: 3) { !h.agent.phase.isBusy }
                XCTAssertEqual(h.agent.agentTask?.status.reason, .planLimit)

                h.agent.submit("sprawdz moje notatki w tym tygodniu", source: .typed)
                await waitUntil(timeout: 3) { h.successorSession.sent.count == 1 }
                XCTAssertFalse(h.successorSession.sentTexts.contains { $0.contains("<task_rules") })
                h.successorSession.reply("\(word)\ntype \"ok\"\ndone")
                await waitUntil(timeout: 3) { !h.agent.phase.isBusy }
                XCTAssertEqual(h.ui.questions, asks ? ["Q?"] : [], "\(mode) \(choice) \(word)")
                XCTAssertEqual(h.executor.performed.contains(.type("ok")), asks, "\(mode) \(choice) \(word)")
                XCTAssertEqual(h.successorSession.sent.count, 1)
            }
        }
    }
}
