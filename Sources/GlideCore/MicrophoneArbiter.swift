import Foundation

/// Identifies a feature that owns or requests exclusive access to the audio input hardware.
/// Standby always has strictly lower priority than every interactive feature.
public enum MicrophoneOwner: String, Hashable, Sendable, CaseIterable {
    case pushToTalk
    case conversation
    case astraClip
    case trialVoice
    case microphoneCheck
    case standby

    /// Higher values take precedence when deciding who owns the microphone.
    public var priority: Int {
        switch self {
        case .standby: return 0
        case .microphoneCheck: return 10
        case .trialVoice: return 20
        case .conversation: return 30
        case .astraClip: return 40
        case .pushToTalk: return 50
        }
    }

    public var isExclusive: Bool { self != .standby }
}

/// Every condition that keeps standby's microphone closed.
/// Standby opens hardware only when the active set of reasons is completely empty.
public enum StandbyPauseReason: String, Hashable, Sendable, CaseIterable {
    case screenLocked
    case systemAsleep
    case displayAsleep
    case sessionInactive
    case sessionStateUnknown
    case microphonePermissionMissing
    case noInputDevice
    case modelLoading
    case modelNotReady
    case unsupportedLanguage
    case replySpeaking
    case otherOwner

    /// Presence-related reasons driven by system lock/sleep/session state.
    public static let presenceReasons: Set<StandbyPauseReason> = [
        .screenLocked,
        .systemAsleep,
        .displayAsleep,
        .sessionInactive,
        .sessionStateUnknown,
    ]

    /// Presence-related reasons readable live from macOS session/display APIs
    /// (excludes `.systemAsleep`, which comes only from workspace sleep/wake notifications).
    public static let liveReadablePresenceReasons: Set<StandbyPauseReason> = [
        .screenLocked,
        .displayAsleep,
        .sessionInactive,
        .sessionStateUnknown,
    ]
}

/// Unique token representing a single ownership claim.
/// Late completions or releases carrying an older `id` never revoke or open a newer lease.
public struct MicrophoneLease: Equatable, Hashable, Sendable {
    public let id: UInt64
    public let owner: MicrophoneOwner
    public let deviceUID: String

    public init(id: UInt64, owner: MicrophoneOwner, deviceUID: String) {
        self.id = id
        self.owner = owner
        self.deviceUID = deviceUID
    }
}

/// Lifecycle of the standby microphone managed by `MicrophoneArbiter`.
public enum StandbyMicrophoneState: Equatable, Sendable {
    /// Standby is turned off by the user.
    case off
    /// Standby is turned on, but at least one pause reason keeps the microphone closed.
    case paused(Set<StandbyPauseReason>)
    /// Standby holds a lease and is opening hardware asynchronously.
    case opening(leaseID: UInt64, deviceUID: String)
    /// Standby holds a lease and its hardware microphone is actively running.
    case open(leaseID: UInt64, deviceUID: String)

    public var leaseID: UInt64? {
        switch self {
        case .opening(let id, _), .open(let id, _): return id
        case .off, .paused: return nil
        }
    }

    public var isOpen: Bool {
        if case .open = self { return true }
        return false
    }
}

/// Action returned by `MicrophoneArbiter` telling the hardware coordinator what to do next.
public enum MicrophoneArbiterAction: Equatable, Sendable {
    case none
    /// Open standby hardware for `lease`. Caller must verify live presence before actually starting audio.
    case openStandby(MicrophoneLease)
    /// Interrupt standby and close any opening or open hardware belonging to `leaseID`.
    case closeStandby(leaseID: UInt64)
    /// Interrupt standby, close `oldLeaseID`, and open standby on a new device for `newLease`.
    case reopenStandby(closingLeaseID: UInt64, openingLease: MicrophoneLease)
    /// Interrupt standby and hand its already-open microphone (same device) directly to the new owner.
    case handoffStandby(fromLeaseID: UInt64, toLease: MicrophoneLease)
}

/// Result of claiming an exclusive (non-standby) microphone lease.
public struct ExclusiveClaimResult: Equatable, Sendable {
    public let lease: MicrophoneLease
    public let action: MicrophoneArbiterAction

    public init(lease: MicrophoneLease, action: MicrophoneArbiterAction) {
        self.lease = lease
        self.action = action
    }
}

/// Pure, deterministic single-owner arbiter for Hyperglide's microphone (no AppKit, no AVFoundation).
///
/// Guarantees:
/// - At most one owner holds the microphone at any time.
/// - Interactive owners (push-to-talk, conversation, Astra clip, trial voice, microphone check) always
///   preempt standby immediately.
/// - Standby opens only when wanted AND every pause reason (including other owners and live presence
///   blockers) is cleared.
/// - Monotonically increasing lease IDs ensure a late release, late open completion, or late failure
///   from an earlier lease never closes a newer owner's microphone or opens a stale one.
/// - Push-to-talk claiming on the same device while standby is already open triggers a direct handoff
///   so hardware is not closed and reopened (preserving the first spoken word).
public struct MicrophoneArbiter: Equatable, Sendable {
    private var nextLeaseID: UInt64 = 0
    private var activeExclusiveLeases: [UInt64: MicrophoneLease] = [:]
    private var explicitPauseReasons: Set<StandbyPauseReason> = []

    public private(set) var standbyWanted = false
    public private(set) var standbyDeviceUID = ""
    public private(set) var standbyState: StandbyMicrophoneState = .off

    public init(standbyDeviceUID: String = "") {
        self.standbyDeviceUID = standbyDeviceUID
    }

    /// Complete set of reasons currently keeping standby paused (including `.otherOwner` when an
    /// exclusive lease is active).
    public var effectivePauseReasons: Set<StandbyPauseReason> {
        var reasons = explicitPauseReasons
        if !activeExclusiveLeases.isEmpty {
            reasons.insert(.otherOwner)
        } else {
            reasons.remove(.otherOwner)
        }
        return reasons
    }

    /// The single current owner of the microphone, or nil when nothing holds or is opening it.
    public var currentOwner: MicrophoneOwner? {
        if let highest = activeExclusiveLeases.values.max(by: { lhs, rhs in
            if lhs.owner.priority != rhs.owner.priority {
                return lhs.owner.priority < rhs.owner.priority
            }
            return lhs.id < rhs.id
        }) {
            return highest.owner
        }
        switch standbyState {
        case .opening, .open:
            return .standby
        case .off, .paused:
            return nil
        }
    }

    /// True when any interactive owner currently holds an active exclusive lease.
    public var hasExclusiveOwner: Bool { !activeExclusiveLeases.isEmpty }

    /// Active exclusive lease IDs (for diagnostics and testing).
    public var exclusiveLeaseIDs: Set<UInt64> { Set(activeExclusiveLeases.keys) }

    // MARK: - Exclusive owners

    /// Claims exclusive ownership for an interactive feature (never `.standby`).
    /// Immediately preempts standby; if standby is already `.open` on the same device and `allowHandoff`
    /// is true (push-to-talk), returns `.handoffStandby` instead of `.closeStandby`.
    public mutating func claimExclusive(
        _ owner: MicrophoneOwner,
        deviceUID: String = "",
        allowHandoff: Bool = false
    ) -> ExclusiveClaimResult {
        precondition(owner.isExclusive, "Use setStandbyWanted(true) for standby")
        let lease = allocateLease(owner: owner, deviceUID: deviceUID)
        activeExclusiveLeases[lease.id] = lease

        let action: MicrophoneArbiterAction
        switch standbyState {
        case .open(let standbyLeaseID, let openDeviceUID):
            standbyState = .paused(effectivePauseReasons)
            if allowHandoff && openDeviceUID == deviceUID {
                action = .handoffStandby(fromLeaseID: standbyLeaseID, toLease: lease)
            } else {
                action = .closeStandby(leaseID: standbyLeaseID)
            }
        case .opening(let standbyLeaseID, _):
            standbyState = .paused(effectivePauseReasons)
            action = .closeStandby(leaseID: standbyLeaseID)
        case .paused:
            standbyState = .paused(effectivePauseReasons)
            action = .none
        case .off:
            action = .none
        }

        return ExclusiveClaimResult(lease: lease, action: action)
    }

    /// Releases a previously claimed exclusive lease.
    /// A stale, unknown, or duplicate `leaseID` is ignored and never affects newer leases or standby.
    @discardableResult
    public mutating func releaseExclusive(leaseID: UInt64) -> MicrophoneArbiterAction {
        guard activeExclusiveLeases.removeValue(forKey: leaseID) != nil else {
            return .none
        }
        return reconcileStandby()
    }

    // MARK: - Standby control

    /// Turns standby on or off. Turning it off immediately revokes any opening/open standby lease;
    /// turning it on opens standby only when `effectivePauseReasons` is empty.
    @discardableResult
    public mutating func setStandbyWanted(_ wanted: Bool) -> MicrophoneArbiterAction {
        guard wanted != standbyWanted else { return .none }
        standbyWanted = wanted
        if !wanted {
            let oldLease = standbyState.leaseID
            standbyState = .off
            return oldLease.map { .closeStandby(leaseID: $0) } ?? .none
        }
        return reconcileStandby()
    }

    /// Updates the input device UID standby should use. If standby is already opening or open on a
    /// different device, revokes the old lease and issues a fresh one for the new device.
    @discardableResult
    public mutating func setStandbyDeviceUID(_ deviceUID: String) -> MicrophoneArbiterAction {
        guard deviceUID != standbyDeviceUID else { return .none }
        standbyDeviceUID = deviceUID
        switch standbyState {
        case .opening(let oldID, _), .open(let oldID, _):
            guard standbyWanted, effectivePauseReasons.isEmpty else {
                standbyState = standbyWanted ? .paused(effectivePauseReasons) : .off
                return .closeStandby(leaseID: oldID)
            }
            let newLease = allocateLease(owner: .standby, deviceUID: deviceUID)
            standbyState = .opening(leaseID: newLease.id, deviceUID: deviceUID)
            return .reopenStandby(closingLeaseID: oldID, openingLease: newLease)
        case .off, .paused:
            return .none
        }
    }

    // MARK: - Pause reasons

    /// Adds or removes a single pause reason (`.otherOwner` is managed by exclusive leases and ignored here).
    @discardableResult
    public mutating func setPauseReason(_ reason: StandbyPauseReason, active: Bool) -> MicrophoneArbiterAction {
        guard reason != .otherOwner else { return .none }
        if active {
            explicitPauseReasons.insert(reason)
        } else {
            explicitPauseReasons.remove(reason)
        }
        return reconcileStandby()
    }

    /// Replaces all presence reasons (`screenLocked`, `systemAsleep`, `displayAsleep`, `sessionInactive`,
    /// `sessionStateUnknown`) from a live system reading, preserving non-presence reasons.
    @discardableResult
    public mutating func syncPresenceReasons(_ livePresence: Set<StandbyPauseReason>) -> MicrophoneArbiterAction {
        let filtered = livePresence.intersection(StandbyPauseReason.presenceReasons)
        explicitPauseReasons.subtract(StandbyPauseReason.presenceReasons)
        explicitPauseReasons.formUnion(filtered)
        return reconcileStandby()
    }

    /// Replaces only the live-readable presence reasons (`screenLocked`, `displayAsleep`, `sessionInactive`,
    /// `sessionStateUnknown`), preserving `.systemAsleep` and all non-presence reasons.
    @discardableResult
    public mutating func syncLiveReadablePresenceReasons(_ livePresence: Set<StandbyPauseReason>) -> MicrophoneArbiterAction {
        let filtered = livePresence.intersection(StandbyPauseReason.liveReadablePresenceReasons)
        explicitPauseReasons.subtract(StandbyPauseReason.liveReadablePresenceReasons)
        explicitPauseReasons.formUnion(filtered)
        return reconcileStandby()
    }

    // MARK: - Standby hardware callbacks

    /// Called right before hardware opens for `leaseID`, after reading live macOS session/display state.
    /// Returns true ONLY if `leaseID` is still the active `.opening` lease AND `livePresenceReasons` is
    /// empty AND no other pause reason appeared meanwhile. Any live blocker is merged into the pause set.
    public mutating func confirmStandbyOpen(
        leaseID: UInt64,
        livePresenceReasons: Set<StandbyPauseReason>
    ) -> Bool {
        let filtered = livePresenceReasons.intersection(StandbyPauseReason.presenceReasons)
        if !filtered.isEmpty {
            explicitPauseReasons.formUnion(filtered)
        } else {
            // A clean live reading clears a stale unknown-state marker.
            explicitPauseReasons.remove(.sessionStateUnknown)
        }
        guard case .opening(let currentID, _) = standbyState,
              currentID == leaseID,
              standbyWanted,
              effectivePauseReasons.isEmpty else {
            if case .opening(let currentID, _) = standbyState, currentID == leaseID {
                standbyState = standbyWanted ? .paused(effectivePauseReasons) : .off
            } else if case .paused = standbyState {
                standbyState = .paused(effectivePauseReasons)
            }
            return false
        }
        return true
    }

    /// Called when standby's asynchronous hardware open succeeds for `leaseID`.
    /// Returns true if `leaseID` is still current (transitions to `.open`); false if revoked meanwhile
    /// (caller MUST close the stale microphone immediately).
    public mutating func standbyDidOpen(leaseID: UInt64) -> Bool {
        guard case .opening(let currentID, let deviceUID) = standbyState,
              currentID == leaseID,
              standbyWanted,
              effectivePauseReasons.isEmpty else {
            return false
        }
        standbyState = .open(leaseID: currentID, deviceUID: deviceUID)
        return true
    }

    /// Called when standby's asynchronous hardware open fails for `leaseID`.
    /// Stale failures from older leases are ignored.
    @discardableResult
    public mutating func standbyOpenFailed(
        leaseID: UInt64,
        reason: StandbyPauseReason
    ) -> MicrophoneArbiterAction {
        guard standbyState.leaseID == leaseID else { return .none }
        if reason != .otherOwner {
            explicitPauseReasons.insert(reason)
        }
        standbyState = standbyWanted ? .paused(effectivePauseReasons) : .off
        return .none
    }

    /// Called when an active standby microphone loses its audio device (e.g. USB unplug).
    /// Stale notifications from older leases are ignored.
    @discardableResult
    public mutating func standbyDeviceLost(leaseID: UInt64) -> MicrophoneArbiterAction {
        guard standbyState.leaseID == leaseID else { return .none }
        explicitPauseReasons.insert(.noInputDevice)
        standbyState = standbyWanted ? .paused(effectivePauseReasons) : .off
        return .closeStandby(leaseID: leaseID)
    }

    /// Called when an active standby microphone needs reopening (e.g. route/sample-rate change while a device exists).
    /// Stale notifications from older leases are ignored.
    @discardableResult
    public mutating func standbyNeedsReopen(leaseID: UInt64) -> MicrophoneArbiterAction {
        guard standbyState.leaseID == leaseID else { return .none }
        guard standbyWanted, effectivePauseReasons.isEmpty else {
            standbyState = standbyWanted ? .paused(effectivePauseReasons) : .off
            return .closeStandby(leaseID: leaseID)
        }
        let newLease = allocateLease(owner: .standby, deviceUID: standbyDeviceUID)
        standbyState = .opening(leaseID: newLease.id, deviceUID: standbyDeviceUID)
        return .reopenStandby(closingLeaseID: leaseID, openingLease: newLease)
    }

    // MARK: - Private

    private mutating func allocateLease(owner: MicrophoneOwner, deviceUID: String) -> MicrophoneLease {
        nextLeaseID &+= 1
        if nextLeaseID == 0 { nextLeaseID = 1 }
        return MicrophoneLease(id: nextLeaseID, owner: owner, deviceUID: deviceUID)
    }

    private mutating func reconcileStandby() -> MicrophoneArbiterAction {
        guard standbyWanted else {
            if let oldID = standbyState.leaseID {
                standbyState = .off
                return .closeStandby(leaseID: oldID)
            }
            standbyState = .off
            return .none
        }

        let reasons = effectivePauseReasons
        if !reasons.isEmpty {
            let oldID = standbyState.leaseID
            standbyState = .paused(reasons)
            return oldID.map { .closeStandby(leaseID: $0) } ?? .none
        }

        switch standbyState {
        case .opening, .open:
            return .none
        case .off, .paused:
            let lease = allocateLease(owner: .standby, deviceUID: standbyDeviceUID)
            standbyState = .opening(leaseID: lease.id, deviceUID: standbyDeviceUID)
            return .openStandby(lease)
        }
    }
}
