import GlideCore
import XCTest

final class MicrophoneArbiterTests: XCTestCase {

    // MARK: - Priority & single owner invariants

    func testEveryInteractiveOwnerPreemptsStandbyAndReturnsControlOnRelease() {
        let interactiveOwners: [MicrophoneOwner] = [
            .pushToTalk, .conversation, .astraClip, .trialVoice, .microphoneCheck
        ]
        for owner in interactiveOwners {
            var arbiter = MicrophoneArbiter(standbyDeviceUID: "mic-1")
            XCTAssertNil(arbiter.currentOwner)

            // Enable and open standby.
            let openAction = arbiter.setStandbyWanted(true)
            guard case .openStandby(let standbyLease) = openAction else {
                return XCTFail("Expected openStandby for \(owner), got \(openAction)")
            }
            XCTAssertTrue(arbiter.confirmStandbyOpen(leaseID: standbyLease.id, livePresenceReasons: []))
            XCTAssertTrue(arbiter.standbyDidOpen(leaseID: standbyLease.id))
            XCTAssertEqual(arbiter.currentOwner, .standby)

            // Exclusive owner preempts standby immediately.
            let claim = arbiter.claimExclusive(owner, deviceUID: "mic-1", allowHandoff: false)
            XCTAssertEqual(claim.action, .closeStandby(leaseID: standbyLease.id), "owner: \(owner)")
            XCTAssertEqual(arbiter.currentOwner, owner)
            XCTAssertEqual(arbiter.standbyState, .paused([.otherOwner]))
            XCTAssertGreaterThan(owner.priority, MicrophoneOwner.standby.priority)

            // Releasing exclusive owner grants standby a fresh lease with a strictly higher ID.
            let releaseAction = arbiter.releaseExclusive(leaseID: claim.lease.id)
            guard case .openStandby(let nextLease) = releaseAction else {
                return XCTFail("Expected openStandby after releasing \(owner), got \(releaseAction)")
            }
            XCTAssertGreaterThan(nextLease.id, claim.lease.id)
            XCTAssertEqual(arbiter.currentOwner, .standby)
        }
    }

    func testStandbyNeverOpensWhenNotWantedEvenWhenReasonsClear() {
        var arbiter = MicrophoneArbiter()
        XCTAssertEqual(arbiter.setPauseReason(.screenLocked, active: true), .none)
        XCTAssertEqual(arbiter.setPauseReason(.screenLocked, active: false), .none)
        let claim = arbiter.claimExclusive(.pushToTalk)
        XCTAssertEqual(claim.action, .none)
        XCTAssertEqual(arbiter.releaseExclusive(leaseID: claim.lease.id), .none)
        XCTAssertEqual(arbiter.standbyState, .off)
        XCTAssertNil(arbiter.currentOwner)
    }

    // MARK: - State × Event matrix

    func testStateByEventTableForStandbyLifecycle() {
        // 1. State = .off
        do {
            var a = MicrophoneArbiter(standbyDeviceUID: "dev")
            XCTAssertEqual(a.standbyState, .off)
            XCTAssertFalse(a.standbyDidOpen(leaseID: 1))
            XCTAssertFalse(a.confirmStandbyOpen(leaseID: 1, livePresenceReasons: []))
            XCTAssertEqual(a.standbyOpenFailed(leaseID: 1, reason: .noInputDevice), .none)
            XCTAssertEqual(a.standbyDeviceLost(leaseID: 1), .none)
            XCTAssertEqual(a.standbyNeedsReopen(leaseID: 1), .none)
            XCTAssertEqual(a.setStandbyDeviceUID("dev-2"), .none)
            XCTAssertEqual(a.standbyState, .off)
        }

        // 2. State = .paused
        do {
            var a = MicrophoneArbiter(standbyDeviceUID: "dev")
            _ = a.setPauseReason(.screenLocked, active: true)
            XCTAssertEqual(a.setStandbyWanted(true), .none)
            XCTAssertEqual(a.standbyState, .paused([.screenLocked]))
            XCTAssertNil(a.currentOwner)
            // Device change while paused updates target UID without opening.
            XCTAssertEqual(a.setStandbyDeviceUID("dev-2"), .none)
            XCTAssertEqual(a.standbyDeviceUID, "dev-2")
            XCTAssertEqual(a.standbyState, .paused([.screenLocked]))
            // Exclusive claim while paused adds .otherOwner, emits .none.
            let ptt = a.claimExclusive(.pushToTalk, deviceUID: "dev-2", allowHandoff: true)
            XCTAssertEqual(ptt.action, .none)
            XCTAssertEqual(a.standbyState, .paused([.screenLocked, .otherOwner]))
            // Unlocking while PTT still active stays paused on .otherOwner.
            XCTAssertEqual(a.setPauseReason(.screenLocked, active: false), .none)
            XCTAssertEqual(a.standbyState, .paused([.otherOwner]))
            // Disabling while paused returns to .off with .none.
            XCTAssertEqual(a.setStandbyWanted(false), .none)
            XCTAssertEqual(a.standbyState, .off)
            XCTAssertEqual(a.currentOwner, .pushToTalk)
        }

        // 3. State = .opening
        do {
            var a = MicrophoneArbiter(standbyDeviceUID: "dev")
            guard case .openStandby(let l1) = a.setStandbyWanted(true) else { return XCTFail() }
            XCTAssertEqual(a.standbyState, .opening(leaseID: l1.id, deviceUID: "dev"))
            // Exclusive claim while opening revokes l1 (no handoff because not open yet).
            let ptt = a.claimExclusive(.pushToTalk, deviceUID: "dev", allowHandoff: true)
            XCTAssertEqual(ptt.action, .closeStandby(leaseID: l1.id))
            XCTAssertEqual(a.standbyState, .paused([.otherOwner]))
            // Late standbyDidOpen for l1 is rejected.
            XCTAssertFalse(a.standbyDidOpen(leaseID: l1.id))
            // Late standbyOpenFailed for l1 is ignored and does not poison pause reasons.
            XCTAssertEqual(a.standbyOpenFailed(leaseID: l1.id, reason: .noInputDevice), .none)
            XCTAssertEqual(a.effectivePauseReasons, [.otherOwner])
        }

        // 4. State = .open
        do {
            var a = MicrophoneArbiter(standbyDeviceUID: "dev")
            guard case .openStandby(let l1) = a.setStandbyWanted(true) else { return XCTFail() }
            XCTAssertTrue(a.confirmStandbyOpen(leaseID: l1.id, livePresenceReasons: []))
            XCTAssertTrue(a.standbyDidOpen(leaseID: l1.id))
            XCTAssertEqual(a.standbyState, .open(leaseID: l1.id, deviceUID: "dev"))
            // Changing device while open triggers reopenStandby.
            let reopen = a.setStandbyDeviceUID("dev-2")
            guard case .reopenStandby(let oldID, let l2) = reopen else { return XCTFail("got \(reopen)") }
            XCTAssertEqual(oldID, l1.id)
            XCTAssertEqual(l2.deviceUID, "dev-2")
            XCTAssertTrue(a.confirmStandbyOpen(leaseID: l2.id, livePresenceReasons: []))
            XCTAssertTrue(a.standbyDidOpen(leaseID: l2.id))
            // Route change triggers reopenStandby.
            let routeReopen = a.standbyNeedsReopen(leaseID: l2.id)
            guard case .reopenStandby(let closedL2, let l3) = routeReopen else { return XCTFail("got \(routeReopen)") }
            XCTAssertEqual(closedL2, l2.id)
            XCTAssertGreaterThan(l3.id, l2.id)
            // Disabling while opening revokes l3.
            XCTAssertEqual(a.setStandbyWanted(false), .closeStandby(leaseID: l3.id))
            XCTAssertEqual(a.standbyState, .off)
        }
    }

    // MARK: - Overlapping pause reasons & live presence checks

    func testOverlappingPauseReasonsRequireAllToClearBeforeOpening() {
        var arbiter = MicrophoneArbiter()
        _ = arbiter.setStandbyWanted(true)
        guard case .opening(let l1, _) = arbiter.standbyState else { return XCTFail() }
        XCTAssertTrue(arbiter.standbyDidOpen(leaseID: l1))

        // Add overlapping reasons: sleep, lock, display sleep, reply speaking, exclusive owner.
        XCTAssertEqual(arbiter.setPauseReason(.systemAsleep, active: true), .closeStandby(leaseID: l1))
        XCTAssertEqual(arbiter.setPauseReason(.screenLocked, active: true), .none)
        XCTAssertEqual(arbiter.setPauseReason(.displayAsleep, active: true), .none)
        XCTAssertEqual(arbiter.setPauseReason(.replySpeaking, active: true), .none)
        let clip = arbiter.claimExclusive(.astraClip)
        XCTAssertEqual(clip.action, .none)

        // Removing them one by one keeps standby paused until the very last clears.
        XCTAssertEqual(arbiter.setPauseReason(.systemAsleep, active: false), .none, "woke up, still locked")
        XCTAssertEqual(arbiter.setPauseReason(.displayAsleep, active: false), .none)
        XCTAssertEqual(arbiter.releaseExclusive(leaseID: clip.lease.id), .none)
        XCTAssertEqual(arbiter.setPauseReason(.replySpeaking, active: false), .none)
        XCTAssertEqual(arbiter.standbyState, .paused([.screenLocked]))

        // Clearing the final reason opens standby with a new lease.
        let finalAction = arbiter.setPauseReason(.screenLocked, active: false)
        guard case .openStandby(let l2) = finalAction else {
            return XCTFail("Expected openStandby when last reason cleared, got \(finalAction)")
        }
        XCTAssertGreaterThan(l2.id, clip.lease.id)
    }

    func testConfirmStandbyOpenBlocksOnLockedOrUnknownLivePresence() {
        var arbiter = MicrophoneArbiter()
        guard case .openStandby(let l1) = arbiter.setStandbyWanted(true) else { return XCTFail() }
        XCTAssertFalse(arbiter.confirmStandbyOpen(leaseID: l1.id, livePresenceReasons: [.screenLocked]))
        XCTAssertEqual(arbiter.standbyState, .paused([.screenLocked]))

        // Unlock -> tries to open again -> live probe returns unknown (nil CGSession dict) -> still blocked.
        guard case .openStandby(let l2) = arbiter.setPauseReason(.screenLocked, active: false) else { return XCTFail() }
        XCTAssertFalse(arbiter.confirmStandbyOpen(leaseID: l2.id, livePresenceReasons: [.sessionStateUnknown]))
        XCTAssertEqual(arbiter.standbyState, .paused([.sessionStateUnknown]))

        // Sync clean live presence -> opens cleanly.
        guard case .openStandby(let l3) = arbiter.syncPresenceReasons([]) else { return XCTFail() }
        XCTAssertTrue(arbiter.confirmStandbyOpen(leaseID: l3.id, livePresenceReasons: []))
        XCTAssertTrue(arbiter.standbyDidOpen(leaseID: l3.id))
        XCTAssertTrue(arbiter.standbyState.isOpen)
    }

    // MARK: - Late releases, duplicate releases, handoff, device loss

    func testStaleOrDuplicateExclusiveReleaseNeverAffectsNewerOwnerOrStandby() {
        var arbiter = MicrophoneArbiter()
        _ = arbiter.setStandbyWanted(true)
        let first = arbiter.claimExclusive(.conversation)
        let second = arbiter.claimExclusive(.pushToTalk)
        XCTAssertEqual(arbiter.currentOwner, .pushToTalk)

        // Release first lease twice: second still owns the microphone, standby stays paused.
        XCTAssertEqual(arbiter.releaseExclusive(leaseID: first.lease.id), .none)
        XCTAssertEqual(arbiter.releaseExclusive(leaseID: first.lease.id), .none)
        XCTAssertEqual(arbiter.currentOwner, .pushToTalk)
        XCTAssertEqual(arbiter.standbyState, .paused([.otherOwner]))

        // Releasing unknown lease ID does nothing.
        XCTAssertEqual(arbiter.releaseExclusive(leaseID: 9999), .none)
        XCTAssertEqual(arbiter.currentOwner, .pushToTalk)

        // Releasing second finally returns mic to standby.
        guard case .openStandby = arbiter.releaseExclusive(leaseID: second.lease.id) else {
            return XCTFail("Expected standby to reopen after all exclusive leases released")
        }
    }

    func testPushToTalkHandoffOnlyOnSameOpenDevice() {
        var arbiter = MicrophoneArbiter(standbyDeviceUID: "mic-A")
        guard case .openStandby(let l1) = arbiter.setStandbyWanted(true) else { return XCTFail() }
        XCTAssertTrue(arbiter.standbyDidOpen(leaseID: l1.id))

        // Same device + allowHandoff = true -> direct handoff without closing hardware.
        let sameDevice = arbiter.claimExclusive(.pushToTalk, deviceUID: "mic-A", allowHandoff: true)
        XCTAssertEqual(sameDevice.action, .handoffStandby(fromLeaseID: l1.id, toLease: sameDevice.lease))

        // Release -> reopen standby on mic-A.
        guard case .openStandby(let l2) = arbiter.releaseExclusive(leaseID: sameDevice.lease.id) else { return XCTFail() }
        XCTAssertTrue(arbiter.standbyDidOpen(leaseID: l2.id))

        // Different device -> closeStandby (never handoff across different devices).
        let otherDevice = arbiter.claimExclusive(.pushToTalk, deviceUID: "mic-B", allowHandoff: true)
        XCTAssertEqual(otherDevice.action, .closeStandby(leaseID: l2.id))
    }

    func testDeviceLossPausesStandbyUntilDeviceReturnsAndIgnoresStaleLoss() {
        var arbiter = MicrophoneArbiter(standbyDeviceUID: "usb-mic")
        guard case .openStandby(let l1) = arbiter.setStandbyWanted(true) else { return XCTFail() }
        XCTAssertTrue(arbiter.standbyDidOpen(leaseID: l1.id))

        XCTAssertEqual(arbiter.standbyDeviceLost(leaseID: l1.id), .closeStandby(leaseID: l1.id))
        XCTAssertEqual(arbiter.standbyState, .paused([.noInputDevice]))

        // Device returns -> opens lease l2.
        guard case .openStandby(let l2) = arbiter.setPauseReason(.noInputDevice, active: false) else { return XCTFail() }
        XCTAssertTrue(arbiter.standbyDidOpen(leaseID: l2.id))

        // Late device-lost notification from l1 must NOT close l2.
        XCTAssertEqual(arbiter.standbyDeviceLost(leaseID: l1.id), .none)
        XCTAssertEqual(arbiter.standbyState, .open(leaseID: l2.id, deviceUID: "usb-mic"))
    }
}
