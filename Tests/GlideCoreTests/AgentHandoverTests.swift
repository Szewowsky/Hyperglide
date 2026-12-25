import Foundation
import XCTest
@testable import GlideCore

final class AgentHandoverTests: XCTestCase {
    private final class TestClock: @unchecked Sendable {
        private let lock = NSLock()
        private var current: Date
        init(_ date: Date) { self.current = date }
        var now: Date {
            get { lock.withLock { current } }
            set { lock.withLock { current = newValue } }
        }
    }

    private let baseDate = Date(timeIntervalSince1970: 1_800_000_000)

    private func makeCodexSuccessor() -> HandoverSuccessor {
        HandoverSuccessor(providerID: "codex", modelID: "codex/gpt-6.3-astra",
                          providerName: "Codex", modelDisplayName: "GPT-6.3 Astra")
    }

    private func makeOpenAISuccessor(destination: String = "https://api.openai.com/v1") -> HandoverSuccessor {
        HandoverSuccessor(providerID: "openai", modelID: "openai/gpt-5.4",
                          providerName: "OpenAI", modelDisplayName: "gpt-5.4",
                          destinationAddress: destination)
    }

    private func makeClaudeSuccessor() -> HandoverSuccessor {
        HandoverSuccessor(providerID: "claude", modelID: "sonnet",
                          providerName: "Claude Code", modelDisplayName: "Sonnet 5.5")
    }

    private func makeOpenCodeSuccessor() -> HandoverSuccessor {
        HandoverSuccessor(providerID: "opencode", modelID: "opencode/deepseek-v4.1-flash-free",
                          providerName: "OpenCode", modelDisplayName: "deepseek-v4.1-flash-free")
    }

    private func makeOpenAIIdentity(destination: String = "https://api.openai.com/v1",
                                    credentialRevision: UInt64 = 1) -> HandoverIdentity {
        HandoverIdentity(
            modelID: "openai/gpt-5.4",
            connection: ConnectionIdentity(
                provider: "openai",
                destination: URL(string: destination),
                credentialRevision: credentialRevision
            ),
            accountMark: .none
        )
    }

    private func makeCodexIdentity(revision: UInt64, signedIn: Bool = true, uncertain: Bool = false) -> HandoverIdentity {
        HandoverIdentity(
            modelID: "codex/gpt-6.3-astra",
            connection: ConnectionIdentity(provider: "codex", accountRevision: revision),
            accountMark: .codex(revision: revision, signedIn: signedIn, uncertain: uncertain)
        )
    }

    private func makeClaudeIdentity(_ mark: ClaudeAccountMark, claudePath: String = "") -> HandoverIdentity {
        HandoverIdentity(
            modelID: "sonnet",
            connection: ConnectionIdentity(provider: "claude"),
            accountMark: .claude(mark),
            claudePath: claudePath
        )
    }

    private func makeOpenCodeIdentity(_ mark: OpenCodeSignInMark) -> HandoverIdentity {
        HandoverIdentity(
            modelID: "opencode/deepseek-v4.1-flash-free",
            connection: ConnectionIdentity(provider: "opencode"),
            accountMark: .openCode(mark)
        )
    }

    // MARK: - LimitedProvider

    func testLimitedProviderRecognizesOnlyClaudeAndCodex() {
        XCTAssertEqual(LimitedProvider(providerID: "claude"), .claude)
        XCTAssertEqual(LimitedProvider(providerID: "codex"), .codex)
        XCTAssertNil(LimitedProvider(providerID: "openai"))
        XCTAssertNil(LimitedProvider(providerID: "opencode"))
        XCTAssertNil(LimitedProvider(providerID: "ollama"))

        XCTAssertEqual(LimitedProvider(modelID: "sonnet"), .claude)
        XCTAssertEqual(LimitedProvider(modelID: "haiku"), .claude)
        XCTAssertEqual(LimitedProvider(modelID: "codex/gpt-6.3-astra"), .codex)
        XCTAssertNil(LimitedProvider(modelID: "openai/gpt-5.4"))
        XCTAssertNil(LimitedProvider(modelID: "opencode/free-model"))
        XCTAssertNil(LimitedProvider(modelID: "   "))
    }

    // MARK: - Plan limit store & expiry (+1 min buffer)

    func testRecordLimitTracksTrustedAndFallbackDatesAndExpiresAfterOneMinuteBuffer() {
        let clock = TestClock(baseDate)
        var store = AgentHandoverStore(now: { clock.now })

        // Trusted future date (2 hours ahead).
        let reset = baseDate.addingTimeInterval(7200)
        let record = store.recordLimit(for: .claude, rawResetsAt: reset)
        XCTAssertTrue(record.resetDateIsTrusted)
        XCTAssertEqual(record.resetsAt, reset)
        XCTAssertEqual(record.returnAfter, reset.addingTimeInterval(60))
        XCTAssertTrue(store.isLimited(.claude))

        // At exact reset time, still limited (needs +1 min buffer).
        clock.now = reset
        XCTAssertNotNil(store.activeLimit(for: .claude))
        clock.now = reset.addingTimeInterval(59)
        XCTAssertNotNil(store.activeLimit(for: .claude))

        // At reset + 60 s, limit expires.
        clock.now = reset.addingTimeInterval(60)
        XCTAssertNil(store.activeLimit(for: .claude))
        XCTAssertFalse(store.isLimited(.claude))

        // Missing or untrusted date falls back to now + 1 hour.
        let fallback = store.recordLimit(for: .codex, rawResetsAt: clock.now.addingTimeInterval(-10))
        XCTAssertFalse(fallback.resetDateIsTrusted)
        XCTAssertEqual(fallback.resetsAt, clock.now.addingTimeInterval(3600))
    }

    func testLimitedSuccessorCannotTakeOverAndSelfSuccessorIsRefused() {
        let now = baseDate
        var store = AgentHandoverStore(now: { now })
        store.recordLimit(for: .claude, rawResetsAt: now.addingTimeInterval(1800))
        let codexReset = now.addingTimeInterval(3600)
        store.recordLimit(for: .codex, rawResetsAt: codexReset)

        // Codex is also limited -> cannot succeed Claude.
        let codexPolicy = HandoverPolicy(mode: .auto, successor: makeCodexSuccessor())
        let decision = store.resolveDecision(for: .claude, policy: codexPolicy,
                                             currentSuccessorIdentity: makeCodexIdentity(revision: 1))
        XCTAssertEqual(decision, .stopSuccessorLimited(successor: makeCodexSuccessor(), until: codexReset))

        // Self-successor is refused.
        let selfPolicy = HandoverPolicy(mode: .auto, successor: makeClaudeSuccessor())
        XCTAssertEqual(
            store.resolveDecision(for: .claude, policy: selfPolicy,
                                  currentSuccessorIdentity: makeClaudeIdentity(.environment)),
            .stopSelfSuccessor
        )
    }

    // MARK: - Until-reset consent & auto demotion

    func testUntilResetConsentValidatesIdentityAndRevokesOnChange() {
        let clock = TestClock(baseDate)
        var store = AgentHandoverStore(now: { clock.now })
        let reset = clock.now.addingTimeInterval(1800)
        store.recordLimit(for: .claude, rawResetsAt: reset)

        let successor = makeOpenAISuccessor()
        let policy = HandoverPolicy(mode: .ask, successor: successor)
        let id1 = makeOpenAIIdentity(credentialRevision: 1)

        store.grantUntilReset(for: .claude, successor: successor, identity: id1)
        XCTAssertEqual(
            store.resolveDecision(for: .claude, policy: policy, currentSuccessorIdentity: id1),
            .proceedAutomatic(successor: successor, viaUntilResetConsent: true)
        )
        XCTAssertNotNil(store.activeUntilResetSubstitution(for: .claude, policy: policy))

        // Changing API key revokes the until-reset consent immediately and drops back to ask.
        let id2 = makeOpenAIIdentity(credentialRevision: 2)
        XCTAssertEqual(
            store.resolveDecision(for: .claude, policy: policy, currentSuccessorIdentity: id2),
            .askUser(successor: successor)
        )
        XCTAssertNil(store.activeUntilResetSubstitution(for: .claude, policy: policy))

        // Re-grant under id2, then advance past reset + 60 s -> expired.
        store.grantUntilReset(for: .claude, successor: successor, identity: id2)
        clock.now = reset.addingTimeInterval(60)
        XCTAssertNil(store.activeLimit(for: .claude))
        XCTAssertNil(store.activeUntilResetSubstitution(for: .claude, policy: policy))
    }

    func testAutoModeDemotesToAskWhenAddressKeyOrAccountChanges() {
        let now = baseDate
        var store = AgentHandoverStore(now: { now })
        store.recordLimit(for: .claude, rawResetsAt: now.addingTimeInterval(1800))

        let successor = makeOpenAISuccessor()
        let autoPolicy = HandoverPolicy(mode: .auto, successor: successor)
        let id1 = makeOpenAIIdentity(destination: "https://api.openai.com/v1", credentialRevision: 1)

        // First observation under auto proceeds automatically and records baseline.
        XCTAssertEqual(
            store.resolveDecision(for: .claude, policy: autoPolicy, currentSuccessorIdentity: id1),
            .proceedAutomatic(successor: successor, viaUntilResetConsent: false)
        )

        // Destination changes -> demoted to ask!
        let changedDest = makeOpenAIIdentity(destination: "https://proxy.example.com/v1", credentialRevision: 1)
        XCTAssertEqual(
            store.resolveDecision(for: .claude, policy: autoPolicy, currentSuccessorIdentity: changedDest),
            .askUser(successor: successor)
        )

        // Even if it reverts to id1 without user re-approving, demotion sticks until acknowledged or cleared.
        XCTAssertEqual(
            store.resolveDecision(for: .claude, policy: autoPolicy, currentSuccessorIdentity: id1),
            .askUser(successor: successor)
        )

        // Policy-level autoDemotedToAsk also forces ask.
        var freshStore = AgentHandoverStore(now: { now })
        freshStore.recordLimit(for: .claude, rawResetsAt: now.addingTimeInterval(1800))
        let demotedPolicy = HandoverPolicy(mode: .auto, successor: successor, autoDemotedToAsk: true)
        XCTAssertEqual(
            freshStore.resolveDecision(for: .claude, policy: demotedPolicy, currentSuccessorIdentity: id1),
            .askUser(successor: successor)
        )
    }

    func testClearLimitRemovesLimitAndAssociatedConsents() {
        let now = baseDate
        var store = AgentHandoverStore(now: { now })
        store.recordLimit(for: .claude, rawResetsAt: now.addingTimeInterval(1800))
        let successor = makeOpenAISuccessor()
        store.grantUntilReset(for: .claude, successor: successor, identity: makeOpenAIIdentity())
        XCTAssertTrue(store.isLimited(.claude))

        store.clearLimit(for: .claude)
        XCTAssertFalse(store.isLimited(.claude))
        XCTAssertNil(store.activeUntilResetSubstitution(for: .claude,
                                                        policy: HandoverPolicy(mode: .ask, successor: successor)))
    }

    // MARK: - HandoverIdentity & HandoverAccountMark (Codex, Claude, OpenCode, API)

    func testCodexIdentityAllowsZeroToOneOnlyDuringReadinessCheck() {
        let unread = makeCodexIdentity(revision: 0, signedIn: false)
        let firstRead = makeCodexIdentity(revision: 1, signedIn: true)
        let secondAccount = makeCodexIdentity(revision: 2, signedIn: true)
        let uncertain = makeCodexIdentity(revision: 1, signedIn: true, uncertain: true)
        let signedOut = makeCodexIdentity(revision: 1, signedIn: false)

        // During readiness check: 0 -> 1 is allowed.
        XCTAssertTrue(unread.matches(firstRead, allowInitialCodexRead: true))
        // After readiness check (right before send): 0 -> 1 is forbidden, 1 -> 1 is required.
        XCTAssertFalse(unread.matches(firstRead, allowInitialCodexRead: false))
        XCTAssertTrue(firstRead.matches(firstRead, allowInitialCodexRead: false))
        // Any account change (1 -> 2), uncertainty, or sign-out is rejected in both phases.
        XCTAssertFalse(firstRead.matches(secondAccount, allowInitialCodexRead: true))
        XCTAssertFalse(firstRead.matches(secondAccount, allowInitialCodexRead: false))
        XCTAssertFalse(firstRead.matches(uncertain, allowInitialCodexRead: true))
        XCTAssertFalse(firstRead.matches(signedOut, allowInitialCodexRead: true))
        XCTAssertFalse(unread.matches(unread, allowInitialCodexRead: true))
    }

    func testClaudeIdentityRejectsUnknownAccountChangeAndPathChange() {
        let acctA = makeClaudeIdentity(.account(Data([1, 2, 3])), claudePath: "/opt/homebrew/bin/claude")
        let acctB = makeClaudeIdentity(.account(Data([4, 5, 6])), claudePath: "/opt/homebrew/bin/claude")
        let env = makeClaudeIdentity(.environment, claudePath: "/opt/homebrew/bin/claude")
        let unknown = makeClaudeIdentity(.unknown, claudePath: "/opt/homebrew/bin/claude")
        let otherPath = makeClaudeIdentity(.account(Data([1, 2, 3])), claudePath: "/usr/local/bin/claude")

        XCTAssertTrue(acctA.matches(acctA, allowInitialCodexRead: false))
        XCTAssertTrue(env.matches(env, allowInitialCodexRead: false))
        XCTAssertFalse(acctA.matches(acctB, allowInitialCodexRead: false))
        XCTAssertFalse(acctA.matches(env, allowInitialCodexRead: false))
        XCTAssertFalse(acctA.matches(unknown, allowInitialCodexRead: false))
        XCTAssertFalse(unknown.matches(unknown, allowInitialCodexRead: true))
        XCTAssertFalse(acctA.matches(otherPath, allowInitialCodexRead: false))
    }

    func testOpenCodeIdentityRejectsUnknownAndMetadataChange() {
        let fileA = OpenCodeSignInMark.present(device: 1, inode: 100, size: 50, seconds: 10, nanoseconds: 0)
        let fileB = OpenCodeSignInMark.present(device: 1, inode: 101, size: 50, seconds: 10, nanoseconds: 0)
        let idA = makeOpenCodeIdentity(fileA)
        let idB = makeOpenCodeIdentity(fileB)
        let idAbsent = makeOpenCodeIdentity(.absent)
        let idUnknown = makeOpenCodeIdentity(.unknown)

        XCTAssertTrue(idA.matches(idA, allowInitialCodexRead: false))
        XCTAssertTrue(idAbsent.matches(idAbsent, allowInitialCodexRead: false))
        XCTAssertFalse(idA.matches(idB, allowInitialCodexRead: false))
        XCTAssertFalse(idA.matches(idAbsent, allowInitialCodexRead: false))
        XCTAssertFalse(idA.matches(idUnknown, allowInitialCodexRead: false))
        XCTAssertFalse(idUnknown.matches(idUnknown, allowInitialCodexRead: true))
    }

    // MARK: - HandoverPromptBuilder (K3)

    func testPromptBuilderSeparatesThreePartsAndOmitsConversationAndErrors() {
        var log = ActionStepLog()
        log.record(ActionStepRecord(kind: .open, target: "Mail", outcome: .succeeded))
        log.record(ActionStepRecord(kind: .type, target: "Subject", targetIsField: true, outcome: .succeeded))
        log.record(ActionStepRecord(kind: .confirm, target: "Send email?", outcome: .succeeded))
        log.record(ActionStepRecord(kind: .click, target: "Save Draft", outcome: .unknown))

        let screen = """
            <screen time="12:34:56">
            app: Mail  window: "New Message"
            elements:
            #1 button "Send" @100,200
            </screen>
            """

        let parts = HandoverPromptBuilder.buildFirstMessage(
            instructions: ["Draft email to Alex", "Actually mention Tuesday"],
            stepLog: log,
            freshScreen: screen
        )

        // Part 1: ordered task instructions only.
        XCTAssertEqual(parts.instructionsSection, "<user>\nDraft email to Alex\nActually mention Tuesday\n</user>")
        // Part 2: sanitized steps, no `.confirm` entries, no `#id`.
        XCTAssertTrue(parts.stepsSection.contains("Opened \"Mail\" (succeeded)"))
        XCTAssertTrue(parts.stepsSection.contains("Typed text into field \"Subject\" (succeeded)"))
        XCTAssertTrue(parts.stepsSection.contains("Clicked \"Save Draft\" (outcome unknown)"))
        XCTAssertFalse(parts.stepsSection.contains("Send email?"))
        XCTAssertFalse(parts.stepsSection.contains("#"))
        // Part 3: fresh screen.
        XCTAssertEqual(parts.screenSection, screen)
        // Guidance requirements.
        XCTAssertTrue(parts.message.contains("Do not repeat steps that already succeeded"))
        XCTAssertTrue(parts.message.contains("verify on the current screen"))
        XCTAssertTrue(parts.message.contains("ask the user with `say` and `done` instead of guessing"))
    }

    // MARK: - Voice classification during handover card

    func testVoiceCommandStopsOnlyOnExplicitRefusalAndNeverApproves() {
        for phrase in ["nie", "Nie.", "ANULUJ!", "stop", "zatrzymaj", "no", "Cancel", "abort", "never mind"] {
            XCTAssertEqual(HandoverVoiceCommand.classify(phrase), .stop, "Expected stop for '\(phrase)'")
        }
        for phrase in ["tak", "yes", "ok", "dokończ", "continue", "używaj codex", "open Safari", ""] {
            XCTAssertEqual(HandoverVoiceCommand.classify(phrase), .chooseOnCard, "Expected chooseOnCard for '\(phrase)'")
        }
    }

    // MARK: - Reset time formatting & critical messages

    func testTimeFormattingShowsHourOnlySameDayAndWeekdayOtherwise() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = calendar.date(from: DateComponents(year: 2026, month: 12, day: 25, hour: 10, minute: 0))!
        let sameDay = calendar.date(from: DateComponents(year: 2026, month: 12, day: 25, hour: 14, minute: 30))!
        let nextDay = calendar.date(from: DateComponents(year: 2026, month: 12, day: 26, hour: 14, minute: 30))!
        let locale = Locale(identifier: "en_US_POSIX")

        XCTAssertEqual(HandoverTimeFormatting.resetLabel(for: sameDay, now: now, calendar: calendar, locale: locale),
                       "14:30")
        XCTAssertEqual(HandoverTimeFormatting.resetLabel(for: nextDay, now: now, calendar: calendar, locale: locale),
                       "Sat 14:30")
    }

    func testUnknownCriticalOutcomeMessagesCoverAllHandoffCriticalOperations() {
        XCTAssertFalse(HandoverMessages.unknownCriticalOutcomeMessage(for: [.send]).isEmpty)
        XCTAssertFalse(HandoverMessages.unknownCriticalOutcomeMessage(for: [.publish]).isEmpty)
        XCTAssertFalse(HandoverMessages.unknownCriticalOutcomeMessage(for: [.pay]).isEmpty)
        XCTAssertFalse(HandoverMessages.unknownCriticalOutcomeMessage(for: [.delete]).isEmpty)
        XCTAssertFalse(HandoverMessages.unknownCriticalOutcomeMessage(for: [.submit]).isEmpty)
        XCTAssertNotEqual(
            HandoverMessages.unknownCriticalOutcomeMessage(for: [.send]),
            HandoverMessages.unknownCriticalOutcomeMessage(for: [.submit])
        )
        // Mixed critical operations fall back to the general step message.
        XCTAssertEqual(
            HandoverMessages.unknownCriticalOutcomeMessage(for: [.send, .delete]),
            HandoverMessages.unknownCriticalOutcomeMessage(for: [.submit])
        )
    }

    func testAutoObserveBaselineDetectsPreLimitAccountChangeAndAllowsCodexZeroToOne() {
        let now = baseDate
        var store = AgentHandoverStore(now: { now })
        let claudeSuccessor = makeClaudeSuccessor()
        let claudePolicy = HandoverPolicy(mode: .auto, successor: claudeSuccessor)

        // Baseline recorded at launch before any limit occurs.
        store.observeAutomaticIdentity(for: .codex, policy: claudePolicy,
                                       currentIdentity: makeClaudeIdentity(.account(Data([1]))))
        // Account changes BEFORE the first limit happens.
        store.observeAutomaticIdentity(for: .codex, policy: claudePolicy,
                                       currentIdentity: makeClaudeIdentity(.account(Data([2]))))
        store.recordLimit(for: .codex, rawResetsAt: now.addingTimeInterval(3600))
        XCTAssertEqual(
            store.resolveDecision(for: .codex, policy: claudePolicy,
                                  currentSuccessorIdentity: makeClaudeIdentity(.account(Data([2])))),
            .askUser(successor: claudeSuccessor),
            "Pre-limit account change must demote .auto to .ask"
        )

        // Codex 0 -> 1 is the first read, NOT an account change.
        var codexStore = AgentHandoverStore(now: { now })
        let codexSuccessor = makeCodexSuccessor()
        let codexPolicy = HandoverPolicy(mode: .auto, successor: codexSuccessor)
        codexStore.observeAutomaticIdentity(for: .claude, policy: codexPolicy,
                                            currentIdentity: makeCodexIdentity(revision: 0, signedIn: false))
        codexStore.observeAutomaticIdentity(for: .claude, policy: codexPolicy,
                                            currentIdentity: makeCodexIdentity(revision: 1, signedIn: true))
        codexStore.recordLimit(for: .claude, rawResetsAt: now.addingTimeInterval(3600))
        XCTAssertEqual(
            codexStore.resolveDecision(for: .claude, policy: codexPolicy,
                                       currentSuccessorIdentity: makeCodexIdentity(revision: 1, signedIn: true)),
            .proceedAutomatic(successor: codexSuccessor, viaUntilResetConsent: false),
            "Codex 0 -> 1 first read must NOT demote .auto"
        )
        // Codex 1 -> 2 IS an account change and demotes .auto to .ask.
        XCTAssertEqual(
            codexStore.resolveDecision(for: .claude, policy: codexPolicy,
                                       currentSuccessorIdentity: makeCodexIdentity(revision: 2, signedIn: true)),
            .askUser(successor: codexSuccessor)
        )
    }
}
