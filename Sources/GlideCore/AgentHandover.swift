import Foundation

/// Subscription-backed providers whose plan usage limits can trigger a handover to a successor model.
/// API keys and OpenCode do not track plan limits in this version.
public enum LimitedProvider: String, Sendable, Equatable, Hashable, CaseIterable {
    case claude
    case codex

    public var providerID: String { rawValue }

    public init?(providerID: String) {
        switch providerID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "claude": self = .claude
        case "codex": self = .codex
        default: return nil
        }
    }

    /// Maps a Hyperglide model id ("sonnet", "codex/gpt-6.3-astra", "openai/gpt-5") to a limited provider,
    /// returning nil for API-key and OpenCode models.
    public init?(modelID: String) {
        let trimmed = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let slash = trimmed.firstIndex(of: "/") {
            self.init(providerID: String(trimmed[..<slash]))
        } else {
            self = .claude
        }
    }
}

/// User preference for what happens when a limited provider hits its plan limit.
/// Ordered from strictest to mildest: `stop`, `ask`, `auto`.
public enum HandoverMode: String, Sendable, Equatable, CaseIterable {
    case stop
    case ask
    case auto
}

/// Configured successor model and destination displayed on the handover card and used to run the takeover.
public struct HandoverSuccessor: Sendable, Equatable {
    /// Provider id ("claude", "codex", "openai", "ollama", "opencode", "custom-openai", ...).
    public var providerID: String
    /// Full Hyperglide model id ("sonnet", "codex/gpt-6.3-astra", "openai/gpt-5.4", ...).
    public var modelID: String
    /// Human-readable provider name ("Codex", "Claude Code", "OpenAI", ...).
    public var providerName: String
    /// Human-readable model name ("GPT-6.3 Astra", "Sonnet 5.5", ...).
    public var modelDisplayName: String
    /// Redacted server address shown for custom servers, Ollama, and LM Studio (nil for built-in cloud/CLI providers).
    public var destinationAddress: String?
    /// True when `destinationAddress` points to this Mac (loopback), so the UI shows "Server on this Mac".
    public var isLoopback: Bool

    public init(providerID: String, modelID: String, providerName: String, modelDisplayName: String,
                destinationAddress: String? = nil, isLoopback: Bool = false) {
        self.providerID = providerID
        self.modelID = modelID
        self.providerName = providerName
        self.modelDisplayName = modelDisplayName
        self.destinationAddress = destinationAddress
        self.isLoopback = isLoopback
    }
}

/// Application policy returned to `AgentController` when `LimitedProvider` is out of quota.
public struct HandoverPolicy: Sendable, Equatable {
    public var mode: HandoverMode
    public var successor: HandoverSuccessor?
    /// True when the saved destination of an `.auto` successor changed since it was approved, forcing `.ask`.
    public var autoDemotedToAsk: Bool

    public init(mode: HandoverMode = .ask, successor: HandoverSuccessor? = nil, autoDemotedToAsk: Bool = false) {
        self.mode = mode
        self.successor = successor
        self.autoDemotedToAsk = autoDemotedToAsk
    }

    public static let none = HandoverPolicy(mode: .ask, successor: nil)
}

/// Opaque, in-memory-only account continuity mark bound to a handover offer and consent.
/// Never exposes raw account identifiers, emails, or HMAC bytes outside `GlideCore`.
public struct HandoverAccountMark: Sendable, Equatable {
    enum Storage: Sendable, Equatable {
        /// API-key or local HTTP server without a separate CLI account; verified through `ConnectionIdentity`.
        case none
        case codex(revision: UInt64, signedIn: Bool, uncertain: Bool)
        case claude(ClaudeAccountMark)
        case openCode(OpenCodeSignInMark)
    }

    let storage: Storage

    init(storage: Storage) {
        self.storage = storage
    }

    public static let none = HandoverAccountMark(storage: .none)

    public static func codex(snapshot: CodexAccountTracker.Snapshot) -> HandoverAccountMark {
        HandoverAccountMark(storage: .codex(
            revision: snapshot.accountRevision,
            signedIn: snapshot.status == .chatGPT,
            uncertain: snapshot.continuity == .uncertain
        ))
    }

    public static func codex(revision: UInt64, signedIn: Bool, uncertain: Bool = false) -> HandoverAccountMark {
        HandoverAccountMark(storage: .codex(revision: revision, signedIn: signedIn, uncertain: uncertain))
    }

    @MainActor
    public static func currentClaude() -> HandoverAccountMark {
        ClaudeCLI.currentHandoverAccountMark()
    }

    public static func openCode(_ mark: OpenCodeSignInMark) -> HandoverAccountMark {
        HandoverAccountMark(storage: .openCode(mark))
    }

    static func claude(_ mark: ClaudeAccountMark) -> HandoverAccountMark {
        HandoverAccountMark(storage: .claude(mark))
    }

    /// True when the account cannot be verified; any `.unknown` / uncertain mark forbids handover.
    public var isUnknown: Bool {
        switch storage {
        case .none:
            return false
        case let .codex(_, _, uncertain):
            return uncertain
        case .claude(.unknown):
            return true
        case .claude:
            return false
        case .openCode(.unknown):
            return true
        case .openCode:
            return false
        }
    }

    /// True when the account is positively confirmed for sending a message to the successor.
    public var isConfirmedForSending: Bool {
        switch storage {
        case .none:
            return true
        case let .codex(revision, signedIn, uncertain):
            return signedIn && revision > 0 && !uncertain
        case .claude(.unknown):
            return false
        case .claude:
            return true
        case .openCode(.unknown):
            return false
        case .openCode:
            return true
        }
    }

    /// Checks whether `later` represents the same verified account as `self`.
    /// - Parameter allowInitialCodexRead: true only across the readiness check itself, allowing Codex
    ///   to advance from revision 0 (unread since launch) to revision 1 (first confirmed ChatGPT read).
    ///   False at every check after readiness (including right before `session.send`).
    public func continues(to later: HandoverAccountMark, allowInitialCodexRead: Bool) -> Bool {
        guard !isUnknown, !later.isUnknown, later.isConfirmedForSending else { return false }
        switch (storage, later.storage) {
        case (.none, .none):
            return true
        case let (.codex(beforeRev, beforeSignedIn, _), .codex(afterRev, afterSignedIn, _)):
            guard afterSignedIn, afterRev > 0 else { return false }
            if allowInitialCodexRead {
                return beforeRev == afterRev || (beforeRev == 0 && afterRev == 1)
            }
            return beforeSignedIn && beforeRev > 0 && beforeRev == afterRev
        case let (.claude(before), .claude(after)):
            return before != .unknown && before == after
        case let (.openCode(before), .openCode(after)):
            return before.isSame(as: after)
        default:
            return false
        }
    }
}

/// Complete identity bound to a handover card and verified both after readiness and immediately before sending.
public struct HandoverIdentity: Sendable, Equatable {
    public var modelID: String
    public var connection: ConnectionIdentity
    public var accountMark: HandoverAccountMark
    /// Configured `claude` executable path when the successor is Claude Code (empty otherwise).
    public var claudePath: String

    public init(modelID: String, connection: ConnectionIdentity, accountMark: HandoverAccountMark,
                claudePath: String = "") {
        self.modelID = modelID
        self.connection = connection
        self.accountMark = accountMark
        self.claudePath = claudePath
    }

    /// Verifies that provider, model, server destination, key version, executable path, and account mark
    /// still match without uncertainty.
    public func matches(_ later: HandoverIdentity, allowInitialCodexRead: Bool) -> Bool {
        guard modelID == later.modelID,
              claudePath == later.claudePath,
              connection.provider == later.connection.provider,
              connection.destination == later.connection.destination,
              connection.credentialRevision == later.connection.credentialRevision else {
            return false
        }
        let accountRevisionOK: Bool
        if allowInitialCodexRead {
            accountRevisionOK = connection.accountRevision == later.connection.accountRevision
                || (connection.accountRevision == 0 && later.connection.accountRevision == 1)
        } else {
            accountRevisionOK = connection.accountRevision == later.connection.accountRevision
        }
        guard accountRevisionOK else { return false }
        return accountMark.continues(to: later.accountMark, allowInitialCodexRead: allowInitialCodexRead)
    }

    /// Checks non-account configuration continuity (provider, model, destination, key version, path)
    /// for detecting settings changes even before a Codex account has been read for the first time.
    public func configurationMatches(_ later: HandoverIdentity) -> Bool {
        modelID == later.modelID
            && claudePath == later.claudePath
            && connection.provider == later.connection.provider
            && connection.destination == later.connection.destination
            && connection.credentialRevision == later.connection.credentialRevision
    }
}

/// Live readiness state of the successor shown while the handover card is open.
public enum HandoverReadinessState: Sendable, Equatable {
    case checking
    case ready
    case failed(String)
}

/// Structured summary of what the successor will receive if the user approves handover.
public struct HandoverPayloadSummary: Sendable, Equatable {
    public var includesInstructions: Bool
    public var includesStepLog: Bool
    public var includesFreshScreen: Bool
    public var mayIncludeScreenshot: Bool

    public init(includesInstructions: Bool = true, includesStepLog: Bool, includesFreshScreen: Bool = true,
                mayIncludeScreenshot: Bool) {
        self.includesInstructions = includesInstructions
        self.includesStepLog = includesStepLog
        self.includesFreshScreen = includesFreshScreen
        self.mayIncludeScreenshot = mayIncludeScreenshot
    }
}

/// Structured data delivered to `AgentUI.agentAskHandover(_:)` so the UI can render the handover card.
public struct HandoverOffer: Sendable, Equatable {
    public var limitedProvider: LimitedProvider
    public var resetsAt: Date
    public var resetDateIsTrusted: Bool
    public var successor: HandoverSuccessor
    public var payload: HandoverPayloadSummary
    /// True when continuing an interrupted task; false when starting a new task while the limit is already active.
    public var isMidTask: Bool
    public var readiness: HandoverReadinessState
    public var timeoutSeconds: TimeInterval

    public init(limitedProvider: LimitedProvider, resetsAt: Date, resetDateIsTrusted: Bool,
                successor: HandoverSuccessor, payload: HandoverPayloadSummary, isMidTask: Bool,
                readiness: HandoverReadinessState = .checking, timeoutSeconds: TimeInterval = 60) {
        self.limitedProvider = limitedProvider
        self.resetsAt = resetsAt
        self.resetDateIsTrusted = resetDateIsTrusted
        self.successor = successor
        self.payload = payload
        self.isMidTask = isMidTask
        self.readiness = readiness
        self.timeoutSeconds = timeoutSeconds
    }
}

/// User decision returned from `AgentUI.agentAskHandover(_:)`.
public enum HandoverChoice: Sendable, Equatable {
    /// Approve this single task only; the next task asks again before sending anything.
    case thisTaskOnly
    /// Approve subsequent tasks to this verified successor until the primary provider's limit resets.
    case untilReset
    /// Cancel the handover and stop the task; nothing is sent to the successor.
    case stop
}

/// Active substitution state reported to UI (command bar, model card, Shelf gate).
public struct HandoverSubstitution: Sendable, Equatable {
    public enum Scope: Sendable, Equatable {
        case currentTaskOnly
        case untilReset
    }

    public var limitedProvider: LimitedProvider
    public var resetsAt: Date
    public var resetDateIsTrusted: Bool
    public var successor: HandoverSuccessor
    public var scope: Scope

    public init(limitedProvider: LimitedProvider, resetsAt: Date, resetDateIsTrusted: Bool,
                successor: HandoverSuccessor, scope: Scope) {
        self.limitedProvider = limitedProvider
        self.resetsAt = resetsAt
        self.resetDateIsTrusted = resetDateIsTrusted
        self.successor = successor
        self.scope = scope
    }
}

/// Why a handover card ended without approval, so the UI never displays "Done".
public enum HandoverDeclineReason: Sendable, Equatable {
    case user
    case noAnswer
}

/// Typed UI signals emitted across the handover lifecycle so ticket 05 can render progress, history lines, and notices.
public enum HandoverNotice: Sendable, Equatable {
    /// Shown while freezing the executor after `.planLimitDetected` / `.planLimit` when a successor is configured.
    case finishingCurrentStep
    /// Emitted when the successor takes over (history line: "Continuing with: Codex").
    case takingOver(successor: HandoverSuccessor)
    /// Voice words other than stop/cancel arrived while the handover card is open.
    case chooseOnCard
    /// Successor readiness check failed or timed out.
    case readinessFailed(String)
    /// Stopped before handover because a send/publish/pay/delete/submit step had an unknown outcome.
    case unknownCriticalOutcome(operations: [ConsentOperation], successor: HandoverSuccessor)
    /// Handover ended without approval (explicit decline/stop or 60 s timeout).
    case declined(successor: HandoverSuccessor, reason: HandoverDeclineReason)
    /// Both the limited primary provider and the successor failed (one handover per task).
    case bothFailed(primaryReason: String, successorReason: String,
                    limitedProvider: LimitedProvider? = nil,
                    resetsAt: Date? = nil,
                    resetDateIsTrusted: Bool = false)
    /// Plan limit reached while no successor is configured, so the UI offers "Choose who takes over".
    case limitReachedNoSuccessor(limitedProvider: LimitedProvider)
}

/// In-memory plan-limit record for a single `LimitedProvider`. Never written to disk.
public struct PlanLimitRecord: Sendable, Equatable {
    public var provider: LimitedProvider
    public var recordedAt: Date
    public var resetsAt: Date
    public var resetDateIsTrusted: Bool
    /// Non-secret account mark of the limited primary provider when the limit was recorded.
    /// Switching to another account clears this limit on the next new task.
    public var accountMark: HandoverAccountMark?

    /// Next new task returns to the primary provider only after `resetsAt + 60 s`.
    public var returnAfter: Date {
        resetsAt.addingTimeInterval(AgentHandoverStore.returnBufferInterval)
    }

    public init(provider: LimitedProvider, recordedAt: Date, resetsAt: Date, resetDateIsTrusted: Bool,
                accountMark: HandoverAccountMark? = nil) {
        self.provider = provider
        self.recordedAt = recordedAt
        self.resetsAt = resetsAt
        self.resetDateIsTrusted = resetDateIsTrusted
        self.accountMark = accountMark
    }
}

/// In-memory "use until reset" approval bound to a specific verified successor identity.
public struct UntilResetConsent: Sendable, Equatable {
    public var limitedProvider: LimitedProvider
    public var successor: HandoverSuccessor
    public var identity: HandoverIdentity
    public var expiresAt: Date

    public init(limitedProvider: LimitedProvider, successor: HandoverSuccessor,
                identity: HandoverIdentity, expiresAt: Date) {
        self.limitedProvider = limitedProvider
        self.successor = successor
        self.identity = identity
        self.expiresAt = expiresAt
    }
}

/// Decision produced by `AgentHandoverStore.resolveDecision` for a limited primary provider.
public enum HandoverDecision: Sendable, Equatable {
    case stopNoSuccessor
    case stopModeIsStop
    case stopSelfSuccessor
    case stopSuccessorLimited(successor: HandoverSuccessor, until: Date)
    case proceedAutomatic(successor: HandoverSuccessor, viaUntilResetConsent: Bool)
    case askUser(successor: HandoverSuccessor)
}

/// Pure in-memory store for active plan limits, "use until reset" consents, and `.auto` identity baselines.
/// Restarting the app creates a fresh store, clearing all limits and consents.
public struct AgentHandoverStore: Sendable {
    /// Spec: return to the primary model on the next new task after `resetsAt + 1 min`.
    public static let returnBufferInterval: TimeInterval = 60

    private let now: @Sendable () -> Date
    private var limits: [LimitedProvider: PlanLimitRecord] = [:]
    private var consents: [LimitedProvider: UntilResetConsent] = [:]
    /// Last confirmed identity observed under `.auto` per limited provider; a change demotes `.auto` to `.ask`.
    private var autoBaselines: [LimitedProvider: HandoverIdentity] = [:]
    /// Limited providers whose `.auto` mode has been demoted to `.ask` after an in-session successor identity change.
    private var autoDemoted: Set<LimitedProvider> = []
    /// Successor provider ids whose address, key, or account changed during this app run.
    private var invalidatedSuccessorProviders: Set<String> = []

    public init(now: @escaping @Sendable () -> Date = { Date() }) {
        self.now = now
    }

    /// Removes expired plan limits and their associated consents.
    public mutating func pruneExpired() {
        let current = now()
        for (provider, record) in limits where current >= record.returnAfter {
            limits.removeValue(forKey: provider)
            consents.removeValue(forKey: provider)
        }
        for (provider, consent) in consents where current >= consent.expiresAt {
            consents.removeValue(forKey: provider)
        }
    }

    /// Records a plan limit for `provider` in memory (even when no successor is configured).
    @discardableResult
    public mutating func recordLimit(for provider: LimitedProvider, rawResetsAt: Date?,
                                     accountMark: HandoverAccountMark? = nil) -> PlanLimitRecord {
        pruneExpired()
        let current = now()
        let trusted = PlanLimitReset.trustedDate(rawResetsAt, now: current)
        let effective = trusted ?? PlanLimitReset.effectiveDate(nil, now: current)
        let record = PlanLimitRecord(
            provider: provider,
            recordedAt: current,
            resetsAt: effective,
            resetDateIsTrusted: trusted != nil,
            accountMark: accountMark
        )
        limits[provider] = record
        // Tighten an existing consent's expiry if the new reset window is shorter or clear stale ones.
        if let consent = consents[provider], consent.expiresAt > record.returnAfter {
            consents[provider]?.expiresAt = record.returnAfter
        }
        return record
    }

    /// Active limit for `provider`, or nil if none is active, `resetsAt + 1 min` has passed, or
    /// `currentAccountMark` differs from the account that hit the limit (which clears the limit).
    public mutating func activeLimit(for provider: LimitedProvider,
                                     currentAccountMark: HandoverAccountMark? = nil) -> PlanLimitRecord? {
        pruneExpired()
        guard let record = limits[provider] else { return nil }
        if let recordedMark = record.accountMark, let currentAccountMark {
            let allowInitial = Self.isUnreadCodex(recordedMark)
            if !recordedMark.continues(to: currentAccountMark, allowInitialCodexRead: allowInitial) {
                limits.removeValue(forKey: provider)
                consents.removeValue(forKey: provider)
                return nil
            }
        }
        return record
    }

    private static func isUnreadCodex(_ mark: HandoverAccountMark) -> Bool {
        if case let .codex(revision, _, uncertain) = mark.storage {
            return revision == 0 && !uncertain
        }
        return false
    }

    /// Read-only inspection without mutating (returns nil if expired).
    public func peekActiveLimit(for provider: LimitedProvider) -> PlanLimitRecord? {
        guard let record = limits[provider], now() < record.returnAfter else { return nil }
        return record
    }

    public mutating func isLimited(_ provider: LimitedProvider) -> Bool {
        activeLimit(for: provider) != nil
    }

    public mutating func isProviderLimited(_ providerID: String) -> Bool {
        guard let provider = LimitedProvider(providerID: providerID) else { return false }
        return isLimited(provider)
    }

    /// Records a "use until reset" approval bound to `identity` and the current limit's expiry.
    public mutating func grantUntilReset(for limitedProvider: LimitedProvider, successor: HandoverSuccessor,
                                         identity: HandoverIdentity) {
        guard let record = activeLimit(for: limitedProvider),
              identity.accountMark.isConfirmedForSending else { return }
        consents[limitedProvider] = UntilResetConsent(
            limitedProvider: limitedProvider,
            successor: successor,
            identity: identity,
            expiresAt: record.returnAfter
        )
    }

    /// Returns the active "use until reset" consent for `limitedProvider` if still valid and matching
    /// `currentIdentity`. If the successor's address, key, or account changed, clears the consent and
    /// demotes `.auto` back to `.ask`.
    public mutating func validUntilResetConsent(for limitedProvider: LimitedProvider, policy: HandoverPolicy,
                                                currentIdentity: HandoverIdentity?) -> UntilResetConsent? {
        pruneExpired()
        guard limits[limitedProvider] != nil, let consent = consents[limitedProvider] else { return nil }
        guard policy.mode != .stop,
              let successor = policy.successor,
              successor.providerID == consent.successor.providerID,
              successor.modelID == consent.successor.modelID,
              !isProviderLimited(successor.providerID) else {
            return nil
        }
        guard let currentIdentity,
              consent.identity.matches(currentIdentity, allowInitialCodexRead: false) else {
            // Identity changed or became unknown: revoke consent and demote `.auto` to `.ask`.
            consents.removeValue(forKey: limitedProvider)
            autoDemoted.insert(limitedProvider)
            return nil
        }
        return consent
    }

    /// Records a confirmed identity observed for `.auto` so later address/key/account changes demote `.auto` to `.ask`.
    public mutating func recordAutoBaseline(for limitedProvider: LimitedProvider, identity: HandoverIdentity) {
        guard !identity.accountMark.isUnknown else { return }
        autoBaselines[limitedProvider] = identity
    }

    /// Observes the configured `.auto` successor's identity at launch or settings/connection changes.
    /// Captures the initial baseline before the first limit occurs, allows Codex `0 -> 1` as the first read
    /// (not a change), and demotes `.auto` to `.ask` if the same successor's address, key, or account changes.
    /// Changing only the model within the same successor provider never clears an existing demotion flag; only switching to another
    /// successor provider, or leaving `.auto` and choosing it again, clears it. "Stop the task" and "No one chosen" also end a yes "until
    /// the reset".
    public mutating func observeAutomaticIdentity(for limitedProvider: LimitedProvider, policy: HandoverPolicy,
                                                  currentIdentity: HandoverIdentity?) {
        guard policy.mode == .auto, policy.successor != nil else {
            autoBaselines.removeValue(forKey: limitedProvider)
            autoDemoted.remove(limitedProvider)
            if let successor = policy.successor { invalidatedSuccessorProviders.remove(successor.providerID) }
            if policy.mode == .stop || policy.successor == nil { consents.removeValue(forKey: limitedProvider) }
            return
        }
        if policy.autoDemotedToAsk {
            autoDemoted.insert(limitedProvider)
            return
        }
        guard let currentIdentity else { return }
        if currentIdentity.accountMark.isUnknown {
            if autoBaselines[limitedProvider] != nil {
                autoDemoted.insert(limitedProvider)
                consents.removeValue(forKey: limitedProvider)
            }
            return
        }
        if let baseline = autoBaselines[limitedProvider] {
            if baseline.connection.provider != currentIdentity.connection.provider {
                // User explicitly configured a different successor provider for `.auto`.
                autoBaselines[limitedProvider] = currentIdentity
                autoDemoted.remove(limitedProvider)
                return
            }
            if !Self.autoProviderBaselineMatches(baseline, current: currentIdentity) {
                autoDemoted.insert(limitedProvider)
                consents.removeValue(forKey: limitedProvider)
            } else if baseline.modelID != currentIdentity.modelID
                        || (!baseline.accountMark.isConfirmedForSending && currentIdentity.accountMark.isConfirmedForSending) {
                // Same provider & verified account: update model or upgrade Codex 0 -> 1 without clearing `autoDemoted`.
                autoBaselines[limitedProvider] = currentIdentity
            }
        } else {
            autoBaselines[limitedProvider] = currentIdentity
        }
    }

    private static func autoBaselineMatches(_ baseline: HandoverIdentity, current: HandoverIdentity) -> Bool {
        if baseline.accountMark.isConfirmedForSending {
            return baseline.matches(current, allowInitialCodexRead: false)
        }
        if Self.isUnreadCodex(baseline.accountMark) {
            if Self.isUnreadCodex(current.accountMark) {
                return baseline.configurationMatches(current)
            }
            return baseline.matches(current, allowInitialCodexRead: true)
        }
        return baseline.configurationMatches(current) && !current.accountMark.isUnknown
    }

    /// Checks provider, destination, key, executable path, and account continuity while ignoring `modelID`
    /// so switching only the model under the same provider cannot mask a changed account or clear demotion.
    private static func autoProviderBaselineMatches(_ baseline: HandoverIdentity, current: HandoverIdentity) -> Bool {
        guard baseline.claudePath == current.claudePath,
              baseline.connection.provider == current.connection.provider,
              baseline.connection.destination == current.connection.destination,
              baseline.connection.credentialRevision == current.connection.credentialRevision else {
            return false
        }
        if baseline.accountMark.isConfirmedForSending {
            return baseline.connection.accountRevision == current.connection.accountRevision
                && baseline.accountMark.continues(to: current.accountMark, allowInitialCodexRead: false)
        }
        if Self.isUnreadCodex(baseline.accountMark) {
            if Self.isUnreadCodex(current.accountMark) {
                return true
            }
            let revOK = baseline.connection.accountRevision == current.connection.accountRevision
                || (baseline.connection.accountRevision == 0 && current.connection.accountRevision == 1)
            return revOK && baseline.accountMark.continues(to: current.accountMark, allowInitialCodexRead: true)
        }
        return !current.accountMark.isUnknown
    }

    /// Resolves whether a handover should stop, ask the user, or proceed automatically.
    public mutating func resolveDecision(for limitedProvider: LimitedProvider, policy: HandoverPolicy,
                                         currentSuccessorIdentity: HandoverIdentity?) -> HandoverDecision {
        pruneExpired()
        if policy.mode == .stop {
            return .stopModeIsStop
        }
        guard let successor = policy.successor else {
            return .stopNoSuccessor
        }
        if successor.providerID == limitedProvider.providerID {
            return .stopSelfSuccessor
        }
        if let successorLimited = LimitedProvider(providerID: successor.providerID),
           let successorRecord = activeLimit(for: successorLimited) {
            return .stopSuccessorLimited(successor: successor, until: successorRecord.resetsAt)
        }

        // Check active "until reset" consent first (may revoke & demote if successor identity changed).
        if validUntilResetConsent(for: limitedProvider, policy: policy,
                                  currentIdentity: currentSuccessorIdentity) != nil {
            return .proceedAutomatic(successor: successor, viaUntilResetConsent: true)
        }

        guard policy.mode == .auto else {
            return .askUser(successor: successor)
        }

        // For `.auto`: any saved-address change, in-session invalidation, or baseline mismatch returns to `.ask`.
        if policy.autoDemotedToAsk
            || autoDemoted.contains(limitedProvider)
            || invalidatedSuccessorProviders.contains(successor.providerID) {
            autoDemoted.insert(limitedProvider)
            return .askUser(successor: successor)
        }

        if let currentSuccessorIdentity {
            if let baseline = autoBaselines[limitedProvider] {
                if !Self.autoBaselineMatches(baseline, current: currentSuccessorIdentity) {
                    autoDemoted.insert(limitedProvider)
                    consents.removeValue(forKey: limitedProvider)
                    return .askUser(successor: successor)
                }
                if !baseline.accountMark.isConfirmedForSending,
                   currentSuccessorIdentity.accountMark.isConfirmedForSending {
                    autoBaselines[limitedProvider] = currentSuccessorIdentity
                }
            } else if !currentSuccessorIdentity.accountMark.isUnknown {
                autoBaselines[limitedProvider] = currentSuccessorIdentity
            }
        }

        return .proceedAutomatic(successor: successor, viaUntilResetConsent: false)
    }

    /// Clears a provider's limit record and its "until reset" consent (manual model selection,
    /// sign-out, account change, or connection removal). Intentionally preserves `.auto` baselines
    /// and demotion marks so changing the primary model never hides a successor account change.
    public mutating func clearLimit(for provider: LimitedProvider) {
        limits.removeValue(forKey: provider)
        consents.removeValue(forKey: provider)
    }

    /// Clears all active "until reset" consents without erasing limit records (e.g. when the user
    /// manually selects a third model while a limited provider is substituted).
    public mutating func clearAllUntilResetConsents() {
        consents.removeAll()
    }

    public mutating func clearLimit(forProviderID providerID: String) {
        if let provider = LimitedProvider(providerID: providerID) {
            clearLimit(for: provider)
        }
        invalidateSuccessor(providerID: providerID)
    }

    /// Called when a successor provider's address, key, or account changes in session:
    /// revokes any "until reset" consent targeting it and demotes `.auto` targeting it back to `.ask`.
    public mutating func invalidateSuccessor(providerID: String) {
        invalidatedSuccessorProviders.insert(providerID)
        for (limited, consent) in consents where consent.successor.providerID == providerID {
            consents.removeValue(forKey: limited)
            autoDemoted.insert(limited)
        }
        for (limited, baseline) in autoBaselines where baseline.connection.provider == providerID {
            autoDemoted.insert(limited)
        }
    }

    /// The user said "use it until the reset" on the card for an account that had changed. Later checks compare with this account, so
    /// they don't take that yes back. `.auto` itself stays demoted: only choosing it again in Settings restores it.
    public mutating func acceptIdentityUntilReset(for limitedProvider: LimitedProvider, identity: HandoverIdentity) {
        guard !identity.accountMark.isUnknown else { return }
        autoDemoted.insert(limitedProvider)
        autoBaselines[limitedProvider] = identity
    }

    /// Active substitution info for the UI when either an "until reset" consent or an active `.auto`
    /// policy (not demoted) currently governs `limitedProvider`.
    public func activeUntilResetSubstitution(for limitedProvider: LimitedProvider,
                                             policy: HandoverPolicy) -> HandoverSubstitution? {
        guard let record = peekActiveLimit(for: limitedProvider),
              policy.mode != .stop,
              let successor = policy.successor,
              successor.providerID != limitedProvider.providerID,
              !isProviderLimitedReadOnly(successor.providerID) else {
            return nil
        }
        if let consent = consents[limitedProvider],
           now() < consent.expiresAt,
           successor.providerID == consent.successor.providerID,
           successor.modelID == consent.successor.modelID {
            return HandoverSubstitution(
                limitedProvider: limitedProvider,
                resetsAt: record.resetsAt,
                resetDateIsTrusted: record.resetDateIsTrusted,
                successor: successor,
                scope: .untilReset
            )
        }
        if policy.mode == .auto,
           !policy.autoDemotedToAsk,
           !autoDemoted.contains(limitedProvider),
           !invalidatedSuccessorProviders.contains(successor.providerID) {
            return HandoverSubstitution(
                limitedProvider: limitedProvider,
                resetsAt: record.resetsAt,
                resetDateIsTrusted: record.resetDateIsTrusted,
                successor: successor,
                scope: .untilReset
            )
        }
        return nil
    }

    private func isProviderLimitedReadOnly(_ providerID: String) -> Bool {
        guard let provider = LimitedProvider(providerID: providerID) else { return false }
        return peekActiveLimit(for: provider) != nil
    }

    public mutating func clearAll() {
        limits.removeAll()
        consents.removeAll()
        autoBaselines.removeAll()
        autoDemoted.removeAll()
        invalidatedSuccessorProviders.removeAll()
    }
}

/// Builds the successor's first message from exactly three isolated parts:
/// (1) this task's user instructions, (2) the privacy-sanitized step log, and (3) a fresh `<screen>` observation.
/// Never includes earlier conversation, predecessor replies, old screens, clipboard contents, or raw `takeFeedback()`.
public enum HandoverPromptBuilder {
    public struct Parts: Sendable, Equatable {
        /// Ordered user instructions belonging solely to the current task.
        public var instructionsSection: String
        /// Privacy-sanitized steps recorded by the executor during this task.
        public var stepsSection: String
        /// Fresh `<screen>` block observed after switching to the successor.
        public var screenSection: String
        /// Complete first turn message sent to the successor's fresh conversation.
        public var message: String
    }

    public static let guidance = """
        Another assistant reached its usage limit while working on this task. You are continuing it in a fresh conversation.
        Finish the user's task from the current screen.
        Do not repeat steps that already succeeded.
        If a step has an unknown outcome, verify on the current screen whether it already took effect before acting.
        If the user's instruction refers to an earlier conversation you cannot see, ask the user with `say` and `done` instead of guessing.
        Reply with commands only.
        """

    /// Guidance added to a new task sent to a substitute model (spec step 8), because the user's
    /// instruction may refer to an earlier conversation held with the rate-limited primary model.
    public static let newTaskSubstitutionGuidance =
        "You are substituting for another assistant that reached its usage limit. If the user's instruction refers to an earlier conversation you cannot see, ask the user with `say` and `done` instead of guessing."

    public static func buildNewTaskForSuccessor(instruction: String, freshScreen: String) -> String {
        let base = TurnMessage.task(instruction, observation: freshScreen)
        return "\(base)\n\n\(newTaskSubstitutionGuidance)"
    }

    public static func buildFirstMessage(instructions: [String], stepLog: ActionStepLog,
                                         freshScreen: String) -> Parts {
        let cleanedInstructions = instructions
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let instructionsBody = cleanedInstructions.joined(separator: "\n")
        let instructionsSection = "<user>\n\(instructionsBody)\n</user>"

        let formattedSteps = stepLog.formattedForSuccessor().trimmingCharacters(in: .whitespacesAndNewlines)
        let stepsBody = formattedSteps.isEmpty ? "(none)" : formattedSteps
        let stepsSection = "<completed_steps>\n\(stepsBody)\n</completed_steps>"

        let screenSection = freshScreen.trimmingCharacters(in: .whitespacesAndNewlines)

        let message = [
            screenSection,
            stepsSection,
            instructionsSection,
            guidance,
        ].joined(separator: "\n\n")

        return Parts(
            instructionsSection: instructionsSection,
            stepsSection: stepsSection,
            screenSection: screenSection,
            message: message
        )
    }
}

/// Ties what was said to the handover card it was said on, so words that are recognized after that card has closed never reach the
/// model, a local command, the field or the history. Every utterance takes a `stamp` as it begins; the gate counts each time a card
/// opens or closes.
public struct HandoverVoiceGate: Equatable, Sendable {
    /// Which card was open, and how often that had changed, as an utterance began.
    public struct Stamp: Equatable, Sendable {
        fileprivate let changes: UInt64
        fileprivate let cardID: UUID?
    }

    public enum Decision: Equatable, Sendable {
        /// No card was open at any moment since the utterance began.
        case normal
        /// The card is open and heard these words, or opened while they were said: only a "no" counts there.
        case forwardToCard
        /// A card was open at some moment since the utterance began and is gone, or another one took its place.
        case discard
    }

    private var openCardID: UUID?
    private var changes: UInt64 = 0

    public init() {}

    public mutating func cardChanged(to cardID: UUID?) {
        guard cardID != openCardID else { return }
        openCardID = cardID
        changes &+= 1
    }

    public var stamp: Stamp { Stamp(changes: changes, cardID: openCardID) }

    public func decision(for stamp: Stamp) -> Decision {
        if let openCardID {
            return stamp.cardID == nil || stamp.cardID == openCardID ? .forwardToCard : .discard
        }
        return stamp.changes == changes ? .normal : .discard
    }
}

/// Classifies voice/text input arriving while the handover card is awaiting a button click.
/// Voice can only stop/cancel; it can never approve a handover or steer the task.
public enum HandoverVoiceCommand {
    public enum Action: Sendable, Equatable {
        case stop
        case chooseOnCard
    }

    private static let stopPhrases: Set<String> = [
        // Polish
        "nie", "anuluj", "stop", "zatrzymaj", "przerwij", "rezygnuj", "zrezygnuj",
        "nie chcę", "nie chce", "nie rób", "nie rob", "nie rób tego", "nie rob tego",
        // English
        "no", "cancel", "abort", "never mind", "nevermind", "don't", "dont", "do not",
    ]

    public static func classify(_ text: String) -> Action {
        let trimmed = text
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: ".!?,;:…\"'„”"))
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        guard !trimmed.isEmpty else { return .chooseOnCard }
        return stopPhrases.contains(trimmed) ? .stop : .chooseOnCard
    }
}

/// Formats plan-limit reset times according to spec: time alone for the same day ("14:00"),
/// otherwise short weekday + time ("pt. 14:00" / "Fri 14:00").
public enum HandoverTimeFormatting {
    public static func resetLabel(for date: Date, now: Date, calendar: Calendar = .current,
                                  locale: Locale = .current) -> String {
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.locale = locale
        formatter.timeZone = calendar.timeZone
        if calendar.isDate(date, inSameDayAs: now) {
            formatter.dateFormat = "HH:mm"
        } else {
            formatter.dateFormat = "EEE HH:mm"
        }
        return formatter.string(from: date)
    }
}

/// Formats plan-limit reset times, countdown buckets, and unknown-critical headlines per Preview 10 design.
public enum HandoverLimitFormatting {
    /// Time-only string using the system's 12/24-hour clock preference (e.g. "14:00" or "2:00 PM").
    public static func timeString(for date: Date, calendar: Calendar = .current,
                                  timeLocale: Locale = .autoupdatingCurrent) -> String {
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.locale = timeLocale
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = DateFormatter.dateFormat(fromTemplate: "j:mm", options: 0, locale: timeLocale) ?? "HH:mm"
        return formatter.string(from: date)
    }

    /// Fragment for the card title and error reason:
    /// - Today: "o 14:00" / "at 2:00 PM"
    /// - Within 6 days: "w pt. o 14:00" / "on Fri at 2:00 PM" (Polish Tuesday: "we wt. o 14:00")
    /// - 7-8+ days: "2 stycznia o 14:00" / "on January 2 at 2:00 PM"
    public static func whenClause(for date: Date, now: Date, language: ResolvedInterfaceLanguage,
                                  calendar: Calendar = .current,
                                  timeLocale: Locale = .autoupdatingCurrent) -> String {
        let time = timeString(for: date, calendar: calendar, timeLocale: timeLocale)
        let appLocale = language.locale
        let startNow = calendar.startOfDay(for: now)
        let startTarget = calendar.startOfDay(for: date)
        let days = calendar.dateComponents([.day], from: startNow, to: startTarget).day ?? 0
        if days == 0 {
            return L10n.format("limit.when.today", language: language, time)
        }
        if (1...6).contains(days) {
            let weekdayFmt = DateFormatter()
            weekdayFmt.calendar = calendar
            weekdayFmt.locale = appLocale
            weekdayFmt.timeZone = calendar.timeZone
            weekdayFmt.dateFormat = "EEE"
            let dayName = weekdayFmt.string(from: date)
            let isTuesday = calendar.component(.weekday, from: date) == 3
            let key = (language == .polish && isTuesday) ? "limit.when.tuesday" : "limit.when.weekday"
            return L10n.format(key, language: language, dayName, time)
        }
        let dateFmt = DateFormatter()
        dateFmt.calendar = calendar
        dateFmt.locale = appLocale
        dateFmt.timeZone = calendar.timeZone
        dateFmt.dateFormat = DateFormatter.dateFormat(fromTemplate: "dMMMM", options: 0, locale: appLocale) ?? "d MMM"
        let fullDate = dateFmt.string(from: date)
        return L10n.format("limit.when.date", language: language, fullDate, time)
    }

    /// Short fragment after "do" / "until" in buttons and the substitution bar:
    /// - Today (or untrusted reset date): "14:00" / "2:00 PM"
    /// - Within 6 days: "pt. 14:00" / "Fri 2:00 PM"
    /// - 7-8+ days: "2 sty 14:00" / "Jan 2 2:00 PM"
    public static func untilFragment(for date: Date, now: Date, resetDateIsTrusted: Bool = true,
                                     language: ResolvedInterfaceLanguage,
                                     calendar: Calendar = .current,
                                     timeLocale: Locale = .autoupdatingCurrent) -> String {
        let time = timeString(for: date, calendar: calendar, timeLocale: timeLocale)
        guard resetDateIsTrusted else { return time }
        let appLocale = language.locale
        let startNow = calendar.startOfDay(for: now)
        let startTarget = calendar.startOfDay(for: date)
        let days = calendar.dateComponents([.day], from: startNow, to: startTarget).day ?? 0
        if days == 0 {
            return time
        }
        if (1...6).contains(days) {
            let weekdayFmt = DateFormatter()
            weekdayFmt.calendar = calendar
            weekdayFmt.locale = appLocale
            weekdayFmt.timeZone = calendar.timeZone
            weekdayFmt.dateFormat = "EEE"
            return "\(weekdayFmt.string(from: date)) \(time)"
        }
        let dateFmt = DateFormatter()
        dateFmt.calendar = calendar
        dateFmt.locale = appLocale
        dateFmt.timeZone = calendar.timeZone
        dateFmt.dateFormat = DateFormatter.dateFormat(fromTemplate: "dMMM", options: 0, locale: appLocale) ?? "d MMM"
        let shortDate = dateFmt.string(from: date).trimmingCharacters(in: CharacterSet(charactersIn: "."))
        return "\(shortDate) \(time)"
    }

    /// Countdown bucket shown on the handover card: 60, 50, 40, 30, 20, 10, then "under 10 s" (< 10).
    public static func countdownBucket(remainingSeconds: TimeInterval, timeoutSeconds: TimeInterval = 60) -> Int {
        if remainingSeconds < 10 { return 0 }
        let ceiling = max(10, Int(ceil(timeoutSeconds / 10.0)) * 10)
        let bucket = Int(ceil(remainingSeconds / 10.0)) * 10
        return min(ceiling, max(10, bucket))
    }

    public static func countdownText(remainingSeconds: TimeInterval, timeoutSeconds: TimeInterval = 60,
                                     language: ResolvedInterfaceLanguage) -> String {
        let bucket = countdownBucket(remainingSeconds: remainingSeconds, timeoutSeconds: timeoutSeconds)
        if bucket == 0 {
            return L10n.tr("limit.card.countdown_last", language: language)
        }
        return L10n.format("limit.card.countdown", language: language, String(bucket))
    }

    /// Time until the next countdown bucket transition so the UI updates at most once every 10 s.
    public static func delayUntilNextBucket(remainingSeconds: TimeInterval, timeoutSeconds: TimeInterval = 60) -> TimeInterval? {
        let bucket = countdownBucket(remainingSeconds: remainingSeconds, timeoutSeconds: timeoutSeconds)
        if bucket == 0 { return nil }
        let nextThreshold = Double(bucket - 10)
        return max(0.05, remainingSeconds - nextThreshold + 0.02)
    }

    /// Headline for an unknown critical operation outcome before handover.
    public static func unknownCriticalHeadline(for operations: [ConsentOperation],
                                               language: ResolvedInterfaceLanguage) -> String {
        let unique = Set(operations.filter(\.isHandoffCritical))
        guard unique.count == 1, let single = unique.first else {
            return L10n.tr("limit.check.submit", language: language)
        }
        switch single {
        case .send: return L10n.tr("limit.check.send", language: language)
        case .publish: return L10n.tr("limit.check.publish", language: language)
        case .pay: return L10n.tr("limit.check.pay", language: language)
        case .delete: return L10n.tr("limit.check.delete", language: language)
        case .submit: return L10n.tr("limit.check.submit", language: language)
        default: return L10n.tr("limit.check.submit", language: language)
        }
    }

    /// Localized primary limit reason using `limit.reason.exhausted` or `limit.reason.exhausted_no_date`.
    public static func exhaustedReason(for provider: LimitedProvider, resetsAt: Date?,
                                       resetDateIsTrusted: Bool, now: Date,
                                       language: ResolvedInterfaceLanguage,
                                       calendar: Calendar = .current,
                                       timeLocale: Locale = .autoupdatingCurrent) -> String {
        let name = provider == .claude ? "Claude" : "Codex"
        if resetDateIsTrusted, let resetsAt {
            let when = whenClause(for: resetsAt, now: now, language: language,
                                  calendar: calendar, timeLocale: timeLocale)
            return L10n.format("limit.reason.exhausted", language: language, name, when)
        }
        return L10n.format("limit.reason.exhausted_no_date", language: language, name)
    }

    /// Substitution line shared by the command bar and the orb model card.
    public static func substitutionText(_ substitution: HandoverSubstitution, now: Date,
                                        language: ResolvedInterfaceLanguage,
                                        calendar: Calendar = .current,
                                        timeLocale: Locale = .autoupdatingCurrent) -> String {
        let primary = substitution.limitedProvider == .claude ? "Claude" : "Codex"
        switch substitution.scope {
        case .currentTaskOnly:
            return L10n.format("limit.bar.this_task", language: language, substitution.successor.providerName, primary)
        case .untilReset:
            let until = untilFragment(for: substitution.resetsAt, now: now,
                                      resetDateIsTrusted: substitution.resetDateIsTrusted,
                                      language: language, calendar: calendar, timeLocale: timeLocale)
            return L10n.format("limit.bar.standing_in", language: language, substitution.successor.providerName, primary, until)
        }
    }
}

/// Localized user-facing messages owned by the handover mechanism itself.
public enum HandoverMessages {
    /// Error message when handover stops before sending anything because a critical step has an unknown outcome.
    public static func unknownCriticalOutcomeMessage(for operations: [ConsentOperation]) -> String {
        let unique = Set(operations.filter(\.isHandoffCritical))
        guard unique.count == 1, let single = unique.first else {
            return L10n.tr("agent.handover.unknown_step")
        }
        switch single {
        case .send: return L10n.tr("agent.handover.unknown_send")
        case .publish: return L10n.tr("agent.handover.unknown_publish")
        case .pay: return L10n.tr("agent.handover.unknown_pay")
        case .delete: return L10n.tr("agent.handover.unknown_delete")
        default: return L10n.tr("agent.handover.unknown_step")
        }
    }

    public static func bothFailedMessage(primaryReason: String, successorName: String,
                                         successorReason: String) -> String {
        let primary = primaryReason.trimmingCharacters(in: .whitespacesAndNewlines)
        let secondary = successorReason.trimmingCharacters(in: .whitespacesAndNewlines)
        return L10n.format("agent.handover.error.both_failed", primary, successorName, secondary)
    }

    public static func connectionChangedMessage(successorName: String) -> String {
        L10n.format("agent.handover.error.connection_changed", successorName)
    }

    public static func notReadyToStartMessage(successorName: String) -> String {
        L10n.format("agent.handover.error.not_ready", successorName)
    }

    public static func readinessTimeoutMessage(successorName: String) -> String {
        L10n.format("agent.handover.error.readiness_timeout", successorName)
    }

    public static func continuingWithMessage(successorName: String) -> String {
        L10n.format("agent.handover.continuing_with", successorName)
    }

    public static var finishingStepMessage: String {
        L10n.tr("agent.handover.finishing_step")
    }

    public static var chooseOnCardMessage: String {
        L10n.tr("agent.handover.choose_on_card")
    }
}
