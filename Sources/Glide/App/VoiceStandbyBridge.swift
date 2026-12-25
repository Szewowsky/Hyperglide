import AppKit
import Combine
import Foundation
import GlideCore

/// Connects `MicrophoneCoordinator` to interactive microphone users, `SpeechListener` shortcut handoff,
/// `ReplySpeaker`, `AwayObserver`, `AstraClipController`, and voice settings — extracted from `AppDelegate`
/// so every critical wiring path can be verified directly in unit and integration tests.
@MainActor
final class VoiceStandbyBridge {
    let microphoneCoordinator: MicrophoneCoordinator

    private var pttLease: MicrophoneLease?
    private var conversationLease: MicrophoneLease?
    private var astraClipLease: MicrophoneLease?
    private var trialVoiceLease: MicrophoneLease?
    private var cancellables: Set<AnyCancellable> = []

    init(microphoneCoordinator: MicrophoneCoordinator) {
        self.microphoneCoordinator = microphoneCoordinator
    }

    // MARK: - SpeechListener shortcut handoff

    /// Returns a `SpeechEnvironment` whose `takeRunningMicrophone` claims any handed-off standby hardware.
    func makeSpeechEnvironment(base: SpeechEnvironment? = nil) -> SpeechEnvironment {
        var env = base ?? .live
        env.takeRunningMicrophone = { [weak self] uid, sink in
            self?.microphoneCoordinator.takeHandedOffMicrophone(uid: uid, sink: sink)
        }
        return env
    }

    // MARK: - ReplySpeaker wiring

    /// Connects `ReplySpeaker`'s speaking signal to `MicrophoneCoordinator` (pauses standby while speaking + 0.5 s).
    func wireReplySpeaker(_ speaker: ReplySpeaker) {
        speaker.onSpeakingChanged = { [weak self] speaking in
            self?.microphoneCoordinator.handleReplySpeakingChanged(speaking)
        }
    }

    /// True when `ReplySpeaker` must suppress reading a reply aloud.
    /// Only standby `.listeningCommand` suppresses replies; plain `.watching` (including background prefix
    /// checks of ambient speech) never suppresses spoken replies.
    func shouldSuppressReplySpeech(
        isVoiceCaptureActive: Bool,
        isAstraClipCapturing: Bool,
        isStudioActive: Bool
    ) -> Bool {
        isVoiceCaptureActive
            || isAstraClipCapturing
            || isStudioActive
            || microphoneCoordinator.isStandbyListeningForCommand
    }

    // MARK: - Away / Lock observer wiring

    /// Builds an `AwayObserver` whose lock/sleep/session-resign and unlock/wake signals feed `MicrophoneCoordinator`.
    func makeAwayObserver(
        workspaceCenter: NotificationCenter = NSWorkspace.shared.notificationCenter,
        lockCenter: DistributedNotificationCenter = .default(),
        lockEvent: Notification.Name = AwayObserver.screenLocked,
        unlockEvent: Notification.Name = AwayObserver.screenUnlocked,
        readPresence: @escaping @Sendable () -> LiveSystemPresence = { LiveSystemPresence.readLive() },
        onResetVoice: @escaping @MainActor () -> Void
    ) -> AwayObserver {
        AwayObserver(
            workspaceCenter: workspaceCenter,
            lockCenter: lockCenter,
            lockEvent: lockEvent,
            unlockEvent: unlockEvent,
            readPresence: readPresence,
            onReasonChange: { [weak self] reason, active in
                self?.microphoneCoordinator.handlePresenceReason(reason, active: active)
            },
            onAway: onResetVoice
        )
    }

    // MARK: - Settings observation (uses publisher values, never pre-write properties)

    /// Observes voice locale and input device UID changes using each `@Published` publisher's emitted value.
    func observeVoiceSettings(
        _ settings: AppSettings,
        onVoiceModelSettingsChanged: @escaping @MainActor (_ kind: VoiceAccuracy, _ localeIdentifier: String) -> Void = { _, _ in }
    ) {
        settings.$voiceAccuracy
            .combineLatest(settings.$voiceLocale, settings.$localPushToTalk)
            .dropFirst()
            .sink { [weak self] kind, voiceLocale, _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    let localeID = AppSettings.speechLocale(forVoiceLocale: voiceLocale).identifier
                    self.microphoneCoordinator.setLocaleIdentifier(localeID)
                    onVoiceModelSettingsChanged(kind, localeID)
                }
            }
            .store(in: &cancellables)

        settings.$voiceInputDeviceUID
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] uid in
                MainActor.assumeIsolated {
                    self?.microphoneCoordinator.setStandbyDeviceUID(uid)
                }
            }
            .store(in: &cancellables)
    }

    // MARK: - Exclusive microphone leases

    var hasPTTLease: Bool { pttLease != nil }
    var hasAstraClipLease: Bool { astraClipLease != nil }

    func claimPTTLease(deviceUID: String) {
        releasePTTLease()
        pttLease = microphoneCoordinator.claimExclusive(
            .pushToTalk,
            deviceUID: deviceUID,
            allowHandoff: true
        )
    }

    func ensurePTTLease(deviceUID: String) {
        if pttLease == nil {
            claimPTTLease(deviceUID: deviceUID)
        }
    }

    func releasePTTLease() {
        let lease = pttLease
        pttLease = nil
        microphoneCoordinator.releaseExclusive(lease)
    }

    func discardUnusedHandoff() {
        microphoneCoordinator.discardUnusedHandoff()
    }

    func claimConversationLease(deviceUID: String) {
        releaseConversationLease()
        conversationLease = microphoneCoordinator.claimExclusive(
            .conversation,
            deviceUID: deviceUID
        )
    }

    func releaseConversationLease() {
        let lease = conversationLease
        conversationLease = nil
        microphoneCoordinator.releaseExclusive(lease)
    }

    /// Manages Astra Clip microphone ownership strictly from `AstraClipController.Status` transitions.
    /// Claiming on `.starting` (after `bindAnalysis` succeeds and any previous clip's `.idle` has fired)
    /// guarantees a superseded clip can never release a newer clip's lease and a refused press never leaks one.
    func handleAstraClipStatusChanged(_ status: AstraClipController.Status) {
        switch status {
        case .starting:
            claimAstraClipLease()
        case .recording:
            if astraClipLease == nil {
                claimAstraClipLease()
            }
        case .analyzing, .idle:
            releaseAstraClipLease()
        }
    }

    func claimAstraClipLease() {
        releaseAstraClipLease()
        astraClipLease = microphoneCoordinator.claimExclusive(.astraClip)
    }

    func releaseAstraClipLease() {
        let lease = astraClipLease
        astraClipLease = nil
        microphoneCoordinator.releaseExclusive(lease)
    }

    func claimTrialVoiceLease(deviceUID: String) {
        releaseTrialVoiceLease()
        trialVoiceLease = microphoneCoordinator.claimExclusive(
            .trialVoice,
            deviceUID: deviceUID
        )
    }

    func releaseTrialVoiceLease() {
        let lease = trialVoiceLease
        trialVoiceLease = nil
        microphoneCoordinator.releaseExclusive(lease)
    }

    func makeMicrophoneCheckClaimer(deviceUID: @escaping @MainActor () -> String) -> @MainActor () -> (@MainActor () -> Void) {
        { [weak self] in
            guard let self else { return {} }
            let lease = self.microphoneCoordinator.claimExclusive(.microphoneCheck, deviceUID: deviceUID())
            return { [weak self] in self?.microphoneCoordinator.releaseExclusive(lease) }
        }
    }

    /// Shuts down standby FIRST, then releases all exclusive leases so releasing a lease on app exit
    /// can never transiently schedule opening standby's microphone.
    func shutdown() {
        microphoneCoordinator.shutdown()
        releaseAllLeases()
    }

    func releaseAllLeases() {
        releasePTTLease()
        releaseConversationLease()
        releaseAstraClipLease()
        releaseTrialVoiceLease()
    }
}
