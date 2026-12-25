import AVFoundation
import Combine
import CoreAudio
import Foundation
import GlideCore

/// Injectable system dependencies for `MicrophoneCoordinator`.
/// Tests replace hardware, presence probes, clock, and sleep so no test touches a real microphone or waits on wall time.
@MainActor
struct MicrophoneCoordinatorEnvironment {
    var openMicrophone: HeldMicrophone.Open
    var microphoneAllowed: @MainActor () -> Bool
    var hasInputDevice: @MainActor (_ uid: String) -> Bool
    var readLivePresence: @Sendable () -> LiveSystemPresence
    var scheduleHardware: @Sendable (@escaping @Sendable () -> Void) -> Void
    var now: @Sendable () -> TimeInterval
    var sleep: @MainActor (TimeInterval) async -> Void
    var replyCooldownSeconds: TimeInterval
    var openRetryDelays: [TimeInterval] = [1, 3, 10]
    var presenceRetryIntervalSeconds: TimeInterval = 1.5
    var maxPresenceRetries: Int = 5
    var deliverActivitySynchronously: Bool
    var observeSystemAudioDevices: Bool

    static let live = MicrophoneCoordinatorEnvironment(
        openMicrophone: { uid, sink, stillWanted in
            try EngineMicrophone(uid: uid, sink: sink, requireExactDevice: true, stillWanted: stillWanted)
        },
        microphoneAllowed: { AVCaptureDevice.authorizationStatus(for: .audio) == .authorized },
        hasInputDevice: { uid in AudioInputDevices.isInputDeviceAvailable(uid: uid) },
        readLivePresence: { LiveSystemPresence.readLive() },
        scheduleHardware: { work in HeldMicrophone.queue.async(execute: work) },
        now: { ProcessInfo.processInfo.systemUptime },
        sleep: { try? await Task.sleep(for: .seconds($0)) },
        replyCooldownSeconds: 0.5,
        openRetryDelays: [1, 3, 10],
        presenceRetryIntervalSeconds: 1.5,
        maxPresenceRetries: 5,
        deliverActivitySynchronously: false,
        observeSystemAudioDevices: true
    )
}

/// Thread-safe cancellation box for an in-flight standby hardware open.
private final class StandbyOpenToken: @unchecked Sendable {
    private let lock = NSLock()
    private var wanted = true

    var isWanted: Bool { lock.withLock { wanted } }

    func cancel() {
        lock.withLock { wanted = false }
    }
}

/// Owns the single `MicrophoneArbiter` and coordinates hardware access between standby and every
/// interactive microphone user (push-to-talk, conversation, Astra clip, setup trial, microphone check).
///
/// Separate from `AppDelegate.isVoiceCaptureActive` and `VoiceModelStore.capturing`:
/// standby watching never blocks spoken replies, updates, or Astra clips, and exposes its own
/// `isStandbyMicrophoneOpen` publisher for `ActiveMicrophoneIndicator`.
@MainActor
final class MicrophoneCoordinator: ObservableObject {
    @Published private(set) var isStandbyEnabled = false
    /// True strictly while standby owns an open hardware microphone (feeds `ActiveMicrophoneIndicator`).
    @Published private(set) var isStandbyMicrophoneOpen = false
    @Published private(set) var standbyPhase: StandbyPhase = .off
    @Published private(set) var standbyPauseReasons: Set<StandbyPauseReason> = []

    let standbySession: StandbySession
    private let voiceModel: VoiceModelStore
    private let environment: MicrophoneCoordinatorEnvironment

    private var arbiter: MicrophoneArbiter
    private var localeIdentifier: String
    private var openingLease: (leaseID: UInt64, token: StandbyOpenToken, sink: SpeechAudioSink)?
    private var activeStandbyMic: (leaseID: UInt64, deviceUID: String, mic: any OpenMicrophone, sink: SpeechAudioSink)?
    private var pendingHandoff: (toLeaseID: UInt64, deviceUID: String, mic: any OpenMicrophone, standbySink: SpeechAudioSink)?
    nonisolated(unsafe) private var configObserver: NSObjectProtocol?

    private var replyCooldownTask: Task<Void, Never>?
    private var replyCooldownGeneration: UInt64 = 0
    private var openRetryTask: Task<Void, Never>?
    private var openRetryGeneration: UInt64 = 0
    private var openRetryAttempt = 0
    private var pausedDueToOpenFailure = false
    private var presenceRetryTask: Task<Void, Never>?
    private var presenceRetryGeneration: UInt64 = 0
    private var presenceRetryAttemptsUsed = 0
    private var awaitingReturnConfirmation = false
    private var standbyLevelHandler: (@Sendable (Float) -> Void)?
    private var cancellables: Set<AnyCancellable> = []
    nonisolated(unsafe) private var deviceListenerBlock: AudioObjectPropertyListenerBlock?
    private var observingDevices = false

    /// Forwarded standby events (used by ticket 12 routing).
    var onStandbyEvent: ((StandbyEvent) -> Void)?

    /// True strictly while standby has heard the wake phrase and is listening for the user's command.
    /// Used by `ReplySpeaker` suppression so plain `.watching` (including background prefix checks of
    /// non-wake ambient speech) never drops a spoken reply.
    var isStandbyListeningForCommand: Bool {
        isStandbyEnabled && standbyPhase == .listeningCommand
    }

    /// True while standby is actively capturing or decoding a command after the wake phrase
    /// (blocks updates; plain `.watching` does not).
    var isStandbyCommandInProgress: Bool {
        isStandbyListeningForCommand
    }

    var currentOwner: MicrophoneOwner? { arbiter.currentOwner }
    var standbyState: StandbyMicrophoneState { arbiter.standbyState }

    init(
        voiceModel: VoiceModelStore,
        standbySession: StandbySession? = nil,
        localeIdentifier: String = "pl-PL",
        deviceUID: String = "",
        environment: MicrophoneCoordinatorEnvironment? = nil,
        standbyLevelHandler: (@Sendable (Float) -> Void)? = nil
    ) {
        let resolvedEnvironment = environment ?? .live
        self.voiceModel = voiceModel
        self.standbySession = standbySession ?? StandbySession(
            voiceModel: voiceModel,
            now: resolvedEnvironment.now,
            sleep: resolvedEnvironment.sleep
        )
        self.localeIdentifier = localeIdentifier
        self.environment = resolvedEnvironment
        self.standbyLevelHandler = standbyLevelHandler
        self.arbiter = MicrophoneArbiter(standbyDeviceUID: deviceUID)

        self.standbySession.onEvent = { [weak self] event in
            guard let self else { return }
            if case .phaseChanged = event {
                self.syncPublishedState()
            }
            self.onStandbyEvent?(event)
        }

        // Track Parakeet standby readiness transitions using the publisher's emitted value
        // (`@Published` delivers the new value before writing the stored property).
        voiceModel.$standbyState
            .dropFirst()
            .sink { [weak self] newState in
                MainActor.assumeIsolated {
                    self?.refreshModelAndLanguageState(overrideStandbyState: newState)
                }
            }
            .store(in: &cancellables)
        voiceModel.$state
            .dropFirst()
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshModelAndLanguageState() }
            }
            .store(in: &cancellables)

        refreshModelAndLanguageState()
    }

    deinit {
        if let configObserver {
            NotificationCenter.default.removeObserver(configObserver)
        }
        if observingDevices, let block = deviceListenerBlock {
            var devAddr = Self.devicesAddress
            var defAddr = Self.defaultInputAddress
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &devAddr, DispatchQueue.main, block)
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &defAddr, DispatchQueue.main, block)
        }
        openingLease?.token.cancel()
        replyCooldownTask?.cancel()
        openRetryTask?.cancel()
        presenceRetryTask?.cancel()
    }

    // MARK: - Exclusive claims (PTT, conversation, Astra clip, trial voice, mic check)

    /// Claims exclusive microphone ownership for an interactive feature.
    /// Preempts standby immediately. For `.pushToTalk` on the same device while standby is open,
    /// prepares an immediate zero-reopen handoff collected by `takeHandedOffMicrophone(uid:sink:)`.
    @discardableResult
    func claimExclusive(
        _ owner: MicrophoneOwner,
        deviceUID: String = "",
        allowHandoff: Bool = false
    ) -> MicrophoneLease {
        if owner == .pushToTalk || owner == .conversation {
            voiceModel.beginDictationPriority()
        }
        let result = arbiter.claimExclusive(owner, deviceUID: deviceUID, allowHandoff: allowHandoff)
        handle(result.action)
        syncPublishedState()
        return result.lease
    }

    /// Releases a previously claimed exclusive lease. Late or duplicate releases are safely ignored.
    func releaseExclusive(_ lease: MicrophoneLease?) {
        guard let lease else { return }
        let wasHeld = arbiter.exclusiveLeaseIDs.contains(lease.id)
        if wasHeld && (lease.owner == .pushToTalk || lease.owner == .conversation) {
            voiceModel.endDictationPriority()
        }
        if pendingHandoff?.toLeaseID == lease.id {
            discardUnusedHandoff()
        }
        let action = arbiter.releaseExclusive(leaseID: lease.id)
        handle(action)
        // A returning lease is a fresh chance to reopen after an earlier hardware open failure.
        if wasHeld && !arbiter.hasExclusiveOwner {
            retryAfterOpenFailureIfDeviceAvailable()
        }
        syncPublishedState()
    }

    /// Hands an already-open standby microphone directly to `SpeechListener` when `uid` matches
    /// and the hardware is still running. Redirects the tap to `sink` without closing hardware.
    func takeHandedOffMicrophone(uid: String, sink: SpeechAudioSink) -> (any OpenMicrophone)? {
        guard let handoff = pendingHandoff else { return nil }
        pendingHandoff = nil
        guard handoff.deviceUID == uid, handoff.mic.isRunning, handoff.mic.replaceSink(sink) else {
            handoff.standbySink.close()
            let mic = handoff.mic
            environment.scheduleHardware { mic.close() }
            return nil
        }
        // `replaceSink` already closed `handoff.standbySink`; ensure standby's recorder stays wiped.
        standbySession.clearSamples()
        return handoff.mic
    }

    /// Closes any pending handoff microphone that was not picked up (e.g. Apple Speech PTT or disallowed pre-roll).
    func discardUnusedHandoff() {
        guard let handoff = pendingHandoff else { return }
        pendingHandoff = nil
        handoff.standbySink.close()
        let mic = handoff.mic
        environment.scheduleHardware { mic.close() }
    }

    // MARK: - Standby control

    /// Enables or disables standby. Enabling opens hardware only if live presence, permissions,
    /// device, Parakeet model, and language are all clear; disabling closes immediately.
    func setStandbyEnabled(_ enabled: Bool) {
        if enabled {
            cancelOpenRetry(resetAttempts: true)
            startObservingSystemDevicesIfNeeded()
            refreshEnvironmentPrerequisites()
        } else {
            cancelOpenRetry(resetAttempts: true)
            cancelPresenceRetry()
            awaitingReturnConfirmation = false
            stopObservingSystemDevices()
        }
        let action = arbiter.setStandbyWanted(enabled)
        handle(action)
        if !enabled {
            standbySession.stop()
        }
        syncPublishedState()
    }

    /// Updates the input device UID used by standby. Reopens hardware on the new device when active.
    func setStandbyDeviceUID(_ deviceUID: String) {
        cancelOpenRetry(resetAttempts: true)
        let action = arbiter.setStandbyDeviceUID(deviceUID)
        handle(action)
        refreshDeviceAvailability()
        syncPublishedState()
    }

    /// Updates the speech locale used by standby and re-evaluates Parakeet language support.
    func setLocaleIdentifier(_ localeIdentifier: String) {
        guard localeIdentifier != self.localeIdentifier else { return }
        self.localeIdentifier = localeIdentifier
        standbySession.setLocaleIdentifier(localeIdentifier)
        refreshModelAndLanguageState()
    }

    // MARK: - Pause reasons (presence, ReplySpeaker, devices, permissions)

    /// Called by `AwayObserver` on departure (`active == true`) and return (`active == false`).
    func handlePresenceReason(_ reason: StandbyPauseReason, active: Bool) {
        if active {
            awaitingReturnConfirmation = false
            presenceRetryAttemptsUsed = 0
            cancelPresenceRetry()
            let action = arbiter.setPauseReason(reason, active: true)
            handle(action)
        } else {
            awaitingReturnConfirmation = true
            presenceRetryAttemptsUsed = 0
            cancelPresenceRetry()
            var action = arbiter.setPauseReason(reason, active: false)
            handle(action)
            // If an earlier live read failed transiently, re-probe now that a return event arrived.
            if arbiter.effectivePauseReasons.contains(.sessionStateUnknown) {
                let live = environment.readLivePresence().blockers
                if !live.contains(.sessionStateUnknown) {
                    action = arbiter.syncLiveReadablePresenceReasons(live)
                    handle(action)
                }
            }
            // A return event also gives an earlier failed hardware open a fresh try.
            retryAfterOpenFailureIfDeviceAvailable()
            // If macOS still reports this presence blocker (or unknown) right after the return event,
            // poll up to 5 times (1-2 s apart). Avoid polling unrelated blockers (e.g. screenLocked on dark wake).
            if arbiter.effectivePauseReasons.contains(reason)
                || arbiter.effectivePauseReasons.contains(.sessionStateUnknown) {
                schedulePresenceRetryIfNeeded()
            }
        }
        syncPublishedState()
    }

    /// Called by `ReplySpeaker.onSpeakingChanged`.
    /// Closes standby immediately when speaking begins and keeps it paused for 0.5 s after speech ends.
    func handleReplySpeakingChanged(_ speaking: Bool) {
        replyCooldownGeneration &+= 1
        replyCooldownTask?.cancel()
        replyCooldownTask = nil
        if speaking {
            handle(arbiter.setPauseReason(.replySpeaking, active: true))
            syncPublishedState()
            return
        }
        let token = replyCooldownGeneration
        let delay = environment.replyCooldownSeconds
        let sleeper = environment.sleep
        replyCooldownTask = Task { @MainActor [weak self] in
            await sleeper(delay)
            guard let self, !Task.isCancelled, self.replyCooldownGeneration == token else { return }
            self.replyCooldownTask = nil
            self.handle(self.arbiter.setPauseReason(.replySpeaking, active: false))
            self.syncPublishedState()
        }
    }

    /// Re-checks audio input device availability (called on CoreAudio device connect/disconnect).
    func refreshDeviceAvailability() {
        cancelOpenRetry(resetAttempts: true)
        let hasDevice = environment.hasInputDevice(arbiter.standbyDeviceUID)
        handle(arbiter.setPauseReason(.noInputDevice, active: !hasDevice))
        syncPublishedState()
    }

    /// Re-checks microphone permission status (e.g. when returning from System Settings or retrying standby).
    func refreshMicrophonePermission() {
        let allowed = environment.microphoneAllowed()
        handle(arbiter.setPauseReason(.microphonePermissionMissing, active: !allowed))
        if allowed {
            retryAfterOpenFailureIfDeviceAvailable()
        }
        syncPublishedState()
    }

    /// Re-checks Parakeet standby status for the current locale.
    func refreshModelAndLanguageState(overrideStandbyState: VoiceModelState? = nil) {
        let status = voiceModel.standbyStatus(
            forLocaleIdentifier: localeIdentifier,
            overrideStandbyState: overrideStandbyState
        )
        applyModelStatusToArbiter(status, allowLoadIfWanted: true)
        syncPublishedState()
    }

    /// Full shutdown (app termination): revokes standby, closes hardware, cancels timers.
    func shutdown() {
        replyCooldownGeneration &+= 1
        replyCooldownTask?.cancel()
        replyCooldownTask = nil
        cancelOpenRetry(resetAttempts: true)
        cancelPresenceRetry()
        awaitingReturnConfirmation = false
        discardUnusedHandoff()
        setStandbyEnabled(false)
    }

    // MARK: - Arbiter action execution

    private func refreshEnvironmentPrerequisites() {
        _ = arbiter.setPauseReason(.microphonePermissionMissing, active: !environment.microphoneAllowed())
        _ = arbiter.setPauseReason(.noInputDevice, active: !environment.hasInputDevice(arbiter.standbyDeviceUID))
        let status = voiceModel.standbyStatus(forLocaleIdentifier: localeIdentifier)
        applyModelStatusToArbiter(status, allowLoadIfWanted: false, triggerLoadNow: true)
    }

    private func applyModelStatusToArbiter(
        _ status: StandbyModelStatus,
        allowLoadIfWanted: Bool,
        triggerLoadNow: Bool = false
    ) {
        switch status {
        case .unsupportedLanguage:
            handle(arbiter.setPauseReason(.unsupportedLanguage, active: true))
            handle(arbiter.setPauseReason(.modelLoading, active: false))
            handle(arbiter.setPauseReason(.modelNotReady, active: false))
        case .ready:
            handle(arbiter.setPauseReason(.unsupportedLanguage, active: false))
            handle(arbiter.setPauseReason(.modelLoading, active: false))
            handle(arbiter.setPauseReason(.modelNotReady, active: false))
        case .notLoaded:
            handle(arbiter.setPauseReason(.unsupportedLanguage, active: false))
            handle(arbiter.setPauseReason(.modelNotReady, active: false))
            handle(arbiter.setPauseReason(.modelLoading, active: true))
            if triggerLoadNow || (allowLoadIfWanted && arbiter.standbyWanted) {
                voiceModel.prepareParakeetForStandby(allowDownload: false)
            }
        case .downloading, .preparing:
            handle(arbiter.setPauseReason(.unsupportedLanguage, active: false))
            handle(arbiter.setPauseReason(.modelNotReady, active: false))
            handle(arbiter.setPauseReason(.modelLoading, active: true))
        case .notDownloaded, .failed:
            handle(arbiter.setPauseReason(.unsupportedLanguage, active: false))
            handle(arbiter.setPauseReason(.modelLoading, active: false))
            handle(arbiter.setPauseReason(.modelNotReady, active: true))
        }
    }

    private func handle(_ action: MicrophoneArbiterAction) {
        switch action {
        case .none:
            break
        case .openStandby(let lease):
            beginStandbyOpen(lease)
        case .closeStandby(let leaseID):
            closeStandby(leaseID: leaseID)
        case .reopenStandby(let closingLeaseID, let openingLease):
            closeStandby(leaseID: closingLeaseID)
            beginStandbyOpen(openingLease)
        case .handoffStandby(let fromLeaseID, let toLease):
            prepareHandoff(fromLeaseID: fromLeaseID, toLease: toLease)
        }
    }

    private func beginStandbyOpen(_ lease: MicrophoneLease) {
        // Re-check permission, device, and live macOS session/display state BEFORE touching hardware.
        if !environment.microphoneAllowed() {
            _ = arbiter.standbyOpenFailed(leaseID: lease.id, reason: .microphonePermissionMissing)
            return
        }
        if !environment.hasInputDevice(lease.deviceUID) {
            _ = arbiter.standbyOpenFailed(leaseID: lease.id, reason: .noInputDevice)
            return
        }
        let liveBlockers = environment.readLivePresence().blockers
        guard arbiter.confirmStandbyOpen(leaseID: lease.id, livePresenceReasons: liveBlockers) else {
            return
        }

        let token = StandbyOpenToken()
        let sink = standbySession.makeAudioSink(
            now: environment.now,
            deliverActivitySynchronously: environment.deliverActivitySynchronously,
            levelHandler: standbyLevelHandler ?? { _ in }
        )
        openingLease = (lease.id, token, sink)

        let openMicrophone = environment.openMicrophone
        let readLivePresence = environment.readLivePresence
        let deviceUID = lease.deviceUID
        let leaseID = lease.id

        environment.scheduleHardware { [weak self] in
            guard token.isWanted else { return }
            let presenceBeforeHardware = readLivePresence().blockers
            guard presenceBeforeHardware.isEmpty else {
                Self.deliverOnMain {
                    self?.handlePresenceBlockedDuringOpen(leaseID: leaseID, blockers: presenceBeforeHardware)
                }
                return
            }
            let result = Result { try openMicrophone(deviceUID, sink, { token.isWanted }) }
            Self.deliverOnMain {
                self?.finishStandbyOpen(leaseID: leaseID, deviceUID: deviceUID, sink: sink, result: result)
            }
        }
    }

    private func handlePresenceBlockedDuringOpen(leaseID: UInt64, blockers: Set<StandbyPauseReason>) {
        if openingLease?.leaseID == leaseID {
            openingLease?.sink.close()
            openingLease = nil
        }
        _ = arbiter.confirmStandbyOpen(leaseID: leaseID, livePresenceReasons: blockers)
        if awaitingReturnConfirmation {
            schedulePresenceRetryIfNeeded()
        }
        syncPublishedState()
    }

    private func finishStandbyOpen(
        leaseID: UInt64,
        deviceUID: String,
        sink: SpeechAudioSink,
        result: Result<any OpenMicrophone, Error>
    ) {
        if openingLease?.leaseID == leaseID {
            openingLease = nil
        }
        switch result {
        case .success(let mic):
            guard arbiter.standbyDidOpen(leaseID: leaseID) else {
                // Revoked while opening (disabled, locked, or preempted): close stale hardware immediately.
                sink.close()
                environment.scheduleHardware { mic.close() }
                syncPublishedState()
                return
            }
            cancelOpenRetry(resetAttempts: true)
            cancelPresenceRetry()
            awaitingReturnConfirmation = false
            activeStandbyMic = (leaseID: leaseID, deviceUID: deviceUID, mic: mic, sink: sink)
            observeConfigurationChanges(for: mic, leaseID: leaseID)
            let status = standbySession.start(localeIdentifier: localeIdentifier)
            guard status == .ready else {
                // Model disappeared between check and open: close hardware immediately.
                let reason: StandbyPauseReason = {
                    switch status {
                    case .unsupportedLanguage: return .unsupportedLanguage
                    case .notLoaded, .downloading, .preparing: return .modelLoading
                    case .notDownloaded, .failed, .ready: return .modelNotReady
                    }
                }()
                closeActiveStandbyHardware(leaseID: leaseID)
                _ = arbiter.standbyOpenFailed(leaseID: leaseID, reason: reason)
                syncPublishedState()
                return
            }
            syncPublishedState()
            if !mic.isRunning {
                handleConfigurationChange(leaseID: leaseID)
            }
        case .failure(let error):
            sink.close()
            if error is CancellationError {
                syncPublishedState()
                return
            }
            let wasCurrent = arbiter.standbyState.leaseID == leaseID
            _ = arbiter.standbyOpenFailed(leaseID: leaseID, reason: .noInputDevice)
            if wasCurrent {
                pausedDueToOpenFailure = true
                scheduleOpenRetryIfNeeded()
            }
            syncPublishedState()
        }
    }

    // MARK: - Open-failure & unlock-presence retries

    private func scheduleOpenRetryIfNeeded() {
        guard arbiter.standbyWanted, pausedDueToOpenFailure, openRetryTask == nil else { return }
        guard openRetryAttempt < environment.openRetryDelays.count else { return }
        let delay = environment.openRetryDelays[openRetryAttempt]
        openRetryAttempt += 1
        openRetryGeneration &+= 1
        let token = openRetryGeneration
        let sleeper = environment.sleep
        openRetryTask = Task { @MainActor [weak self] in
            await sleeper(delay)
            guard let self, !Task.isCancelled, self.openRetryGeneration == token else { return }
            self.openRetryTask = nil
            guard self.arbiter.standbyWanted, self.pausedDueToOpenFailure else { return }
            // Only clear `.noInputDevice` when the selected device is present; other pause reasons remain intact.
            guard self.environment.hasInputDevice(self.arbiter.standbyDeviceUID) else { return }
            self.pausedDueToOpenFailure = false
            self.handle(self.arbiter.setPauseReason(.noInputDevice, active: false))
            self.syncPublishedState()
        }
    }

    private func retryAfterOpenFailureIfDeviceAvailable() {
        guard pausedDueToOpenFailure else { return }
        cancelOpenRetry(resetAttempts: true)
        guard arbiter.standbyWanted, environment.hasInputDevice(arbiter.standbyDeviceUID) else { return }
        handle(arbiter.setPauseReason(.noInputDevice, active: false))
    }

    private func cancelOpenRetry(resetAttempts: Bool) {
        openRetryGeneration &+= 1
        openRetryTask?.cancel()
        openRetryTask = nil
        if resetAttempts {
            openRetryAttempt = 0
            pausedDueToOpenFailure = false
        }
    }

    private func schedulePresenceRetryIfNeeded() {
        guard arbiter.standbyWanted, awaitingReturnConfirmation, presenceRetryTask == nil else { return }
        let liveBlockers = arbiter.effectivePauseReasons.intersection(StandbyPauseReason.liveReadablePresenceReasons)
        guard !liveBlockers.isEmpty else { return }
        let remaining = environment.maxPresenceRetries - presenceRetryAttemptsUsed
        guard remaining > 0 else { return }

        presenceRetryGeneration &+= 1
        let token = presenceRetryGeneration
        let interval = environment.presenceRetryIntervalSeconds
        let sleeper = environment.sleep
        presenceRetryTask = Task { @MainActor [weak self] in
            for _ in 0..<remaining {
                await sleeper(interval)
                guard let self, !Task.isCancelled, self.presenceRetryGeneration == token else { return }
                guard self.arbiter.standbyWanted, self.awaitingReturnConfirmation else {
                    self.presenceRetryTask = nil
                    return
                }
                self.presenceRetryAttemptsUsed += 1
                let live = self.environment.readLivePresence().blockers
                let action = self.arbiter.syncLiveReadablePresenceReasons(live)
                self.handle(action)
                self.syncPublishedState()
                if live.isEmpty {
                    self.presenceRetryTask = nil
                    return
                }
            }
            guard let self, self.presenceRetryGeneration == token else { return }
            self.presenceRetryTask = nil
        }
    }

    private func cancelPresenceRetry() {
        presenceRetryGeneration &+= 1
        presenceRetryTask?.cancel()
        presenceRetryTask = nil
    }

    private func closeStandby(leaseID: UInt64) {
        standbySession.interrupt()
        if let opening = openingLease, opening.leaseID == leaseID {
            opening.token.cancel()
            opening.sink.close()
            openingLease = nil
        }
        closeActiveStandbyHardware(leaseID: leaseID)
        standbySession.clearSamples()
    }

    private func closeActiveStandbyHardware(leaseID: UInt64) {
        guard let active = activeStandbyMic, active.leaseID == leaseID else { return }
        if let configObserver {
            NotificationCenter.default.removeObserver(configObserver)
            self.configObserver = nil
        }
        activeStandbyMic = nil
        active.sink.close()
        standbySession.clearSamples()
        let mic = active.mic
        environment.scheduleHardware { mic.close() }
    }

    private func prepareHandoff(fromLeaseID: UInt64, toLease: MicrophoneLease) {
        standbySession.interrupt()
        voiceModel.cancelActiveStandbyDecode()
        if let configObserver {
            NotificationCenter.default.removeObserver(configObserver)
            self.configObserver = nil
        }
        guard let active = activeStandbyMic, active.leaseID == fromLeaseID else { return }
        activeStandbyMic = nil
        pendingHandoff = (toLeaseID: toLease.id, deviceUID: active.deviceUID, mic: active.mic, standbySink: active.sink)
    }

    private func observeConfigurationChanges(for mic: any OpenMicrophone, leaseID: UInt64) {
        if let configObserver {
            NotificationCenter.default.removeObserver(configObserver)
        }
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: mic.notificationSource,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleConfigurationChange(leaseID: leaseID) }
        }
    }

    private func handleConfigurationChange(leaseID: UInt64) {
        guard activeStandbyMic?.leaseID == leaseID else { return }
        if !environment.hasInputDevice(arbiter.standbyDeviceUID) {
            handle(arbiter.standbyDeviceLost(leaseID: leaseID))
        } else {
            handle(arbiter.standbyNeedsReopen(leaseID: leaseID))
        }
        syncPublishedState()
    }

    private func syncPublishedState() {
        let enabled = arbiter.standbyWanted
        let micOpen = activeStandbyMic != nil && arbiter.standbyState.isOpen
        let reasons = arbiter.standbyWanted ? arbiter.effectivePauseReasons : []
        let phase: StandbyPhase = (!enabled || !micOpen) ? .off : standbySession.phase
        if isStandbyEnabled != enabled { isStandbyEnabled = enabled }
        if isStandbyMicrophoneOpen != micOpen { isStandbyMicrophoneOpen = micOpen }
        if standbyPauseReasons != reasons { standbyPauseReasons = reasons }
        if standbyPhase != phase { standbyPhase = phase }
    }

    private nonisolated static let devicesAddress = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDevices,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    private nonisolated static let defaultInputAddress = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDefaultInputDevice,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )

    private func startObservingSystemDevicesIfNeeded() {
        guard environment.observeSystemAudioDevices, !observingDevices else { return }
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            MainActor.assumeIsolated { self?.refreshDeviceAvailability() }
        }
        var devAddr = Self.devicesAddress
        var defAddr = Self.defaultInputAddress
        let systemObject = AudioObjectID(kAudioObjectSystemObject)
        AudioObjectAddPropertyListenerBlock(systemObject, &devAddr, DispatchQueue.main, block)
        AudioObjectAddPropertyListenerBlock(systemObject, &defAddr, DispatchQueue.main, block)
        deviceListenerBlock = block
        observingDevices = true
    }

    private func stopObservingSystemDevices() {
        guard observingDevices, let block = deviceListenerBlock else { return }
        var devAddr = Self.devicesAddress
        var defAddr = Self.defaultInputAddress
        let systemObject = AudioObjectID(kAudioObjectSystemObject)
        AudioObjectRemovePropertyListenerBlock(systemObject, &devAddr, DispatchQueue.main, block)
        AudioObjectRemovePropertyListenerBlock(systemObject, &defAddr, DispatchQueue.main, block)
        deviceListenerBlock = nil
        observingDevices = false
    }

    private nonisolated static func deliverOnMain(_ work: @escaping @MainActor () -> Void) {
        if Thread.isMainThread {
            MainActor.assumeIsolated(work)
        } else {
            DispatchQueue.main.async {
                MainActor.assumeIsolated(work)
            }
        }
    }
}
