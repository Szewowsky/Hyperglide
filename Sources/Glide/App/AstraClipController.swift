import Combine
import Foundation

/// Coordinates a push-and-hold screen + audio clip capture and read-only analysis
/// after the user has explicitly enabled clip analysis (`isEnabled`).
///
/// The controller communicates exclusively through injected closures so it remains
/// decoupled from shortcut monitors, capture implementations, UI presenters, and
/// transport clients. Analysis results delivered through `onResult` are strictly
/// read-only text for display and are never parsed or executed as actions.
@MainActor
final class AstraClipController {
    enum Status: Equatable, Sendable {
        case idle
        case starting
        case recording
        case analyzing
    }

    typealias ClipData = (frames: [Data], audioWAV: Data)
    typealias StartCapture = @MainActor () async throws -> Void
    typealias FinishCapture = @MainActor () async throws -> ClipData
    typealias CancelCapture = @MainActor () -> Void
    typealias AnalyzeClip = (_ prompt: String, _ frames: [Data], _ audioWAV: Data) async throws -> String
    /// Called on every press before anything is captured: the analysis this clip will be sent with, bound to
    /// what holds at the press (e.g. the account it may go to). Throwing refuses the press: nothing is
    /// captured or sent, a clip already analyzing goes on, and `onError` reports the error.
    typealias BindAnalysis = @MainActor () throws -> AnalyzeClip
    typealias StatusHandler = @MainActor (Status) -> Void
    typealias ResultHandler = @MainActor (String) -> Void
    typealias ErrorHandler = @MainActor (Error) -> Void

    nonisolated static let defaultMaxRecordingDuration: Duration = .seconds(10)
    nonisolated static let defaultPrompt =
        "Describe what is visible and audible in this clip and answer any question concisely. Read-only analysis: do not output or execute actions."

    private enum Phase: Equatable {
        case idle
        case starting(sessionID: UInt64)
        case recording(sessionID: UInt64)
        case finishing(sessionID: UInt64)
        case analyzing(sessionID: UInt64)

        var sessionID: UInt64? {
            switch self {
            case .idle:
                return nil
            case .starting(let id), .recording(let id), .finishing(let id), .analyzing(let id):
                return id
            }
        }

        var hasActiveCapture: Bool {
            switch self {
            case .starting, .recording, .finishing:
                return true
            case .idle, .analyzing:
                return false
            }
        }
    }

    /// Conscious user opt-in. Turning this off cancels any active session without sending data.
    var isEnabled: Bool {
        didSet {
            if !isEnabled {
                _ = cancel()
            }
        }
    }

    /// Default prompt passed to `analyze` when `shortcutPressed(prompt:)` is called without an override.
    var prompt: String

    private(set) var status: Status = .idle
    private(set) var isKeyDown = false

    /// Whether a clip holds the model connection: from the press until the analysis it sent has come back,
    /// also once that clip was cancelled or superseded and `status` is already `.idle`. While this is true no
    /// other model may be activated and the session clips use may not be changed.
    var isConnectionInUse: Bool { phase != .idle || analysesInFlight > 0 }

    /// Whether the clip goes with its sound. An app with “No screenshots” that runs at any moment of the clip takes all of it away.
    private(set) var hasSound = true

    private let maxRecordingDuration: Duration
    private let startCapture: StartCapture
    private let finishCapture: FinishCapture
    private let cancelCapture: CancelCapture
    private let bindAnalysis: BindAnalysis
    private let rules: ScreenshotRules?
    private var rulesSubscriptions: [AnyCancellable] = []
    /// The version of the rules at the press.
    private var activeRulesVersion: UInt64 = 0
    /// The clip that runs lost its sound. At most once for a clip, and not for one that starts without it.
    private let onSoundLeftOut: @MainActor () -> Void
    private let onStatus: StatusHandler
    private let onResult: ResultHandler
    private let onError: ErrorHandler

    private var phase: Phase = .idle
    private var nextSessionID: UInt64 = 0
    private var activePrompt: String = ""
    /// The analysis bound at the press of the session being recorded.
    private var activeAnalyze: AnalyzeClip?
    /// Calls of an analysis that have not returned yet, cancelled ones included.
    private var analysesInFlight = 0
    private var startTask: Task<Void, Never>?
    private var maxDurationTask: Task<Void, Never>?
    private var finishAndAnalyzeTask: Task<Void, Never>?

    /// Every clip is sent with `analyze`, whatever the switches say. For tests: the app gives its rules.
    convenience init(
        isEnabled: Bool = false,
        prompt: String = AstraClipController.defaultPrompt,
        maxRecordingDuration: Duration = AstraClipController.defaultMaxRecordingDuration,
        startCapture: @escaping StartCapture,
        finishCapture: @escaping FinishCapture,
        cancelCapture: @escaping CancelCapture,
        analyze: @escaping AnalyzeClip,
        onStatus: @escaping StatusHandler = { _ in },
        onResult: @escaping ResultHandler = { _ in },
        onError: @escaping ErrorHandler = { _ in }
    ) {
        self.init(isEnabled: isEnabled, prompt: prompt, maxRecordingDuration: maxRecordingDuration,
                  startCapture: startCapture, finishCapture: finishCapture, cancelCapture: cancelCapture,
                  rules: nil, bindAnalysis: { analyze }, onStatus: onStatus, onResult: onResult, onError: onError)
    }

    /// Each clip is sent with the analysis `bindAnalysis` returns at its press, and only while the switches in `rules` stay as they
    /// were at that press.
    init(
        isEnabled: Bool = false,
        prompt: String = AstraClipController.defaultPrompt,
        maxRecordingDuration: Duration = AstraClipController.defaultMaxRecordingDuration,
        startCapture: @escaping StartCapture,
        finishCapture: @escaping FinishCapture,
        cancelCapture: @escaping CancelCapture,
        rules: ScreenshotRules?,
        bindAnalysis: @escaping BindAnalysis,
        onSoundLeftOut: @escaping @MainActor () -> Void = {},
        onStatus: @escaping StatusHandler = { _ in },
        onResult: @escaping ResultHandler = { _ in },
        onError: @escaping ErrorHandler = { _ in }
    ) {
        self.isEnabled = isEnabled
        self.prompt = prompt
        self.maxRecordingDuration = maxRecordingDuration
        self.startCapture = startCapture
        self.finishCapture = finishCapture
        self.cancelCapture = cancelCapture
        self.bindAnalysis = bindAnalysis
        self.onStatus = onStatus
        self.onResult = onResult
        self.onError = onError
        self.rules = rules
        self.onSoundLeftOut = onSoundLeftOut
        if let rules {
            rulesSubscriptions = [rules.changes.sink { [weak self] in self?.rulesChanged() },
                                  rules.protectedAppRan.sink { [weak self] in self?.leaveSoundOut() }]
        }
    }

    /// Call on key-down of the dedicated clip shortcut. Key auto-repeats while held are ignored.
    func shortcutPressed(prompt overridePrompt: String? = nil) {
        guard isEnabled, !isKeyDown else { return }
        isKeyDown = true

        // Bound before anything else: a refused press captures nothing and leaves a running analysis alone.
        let boundAnalyze: AnalyzeClip
        do {
            boundAnalyze = try bindAnalysis()
        } catch {
            onError(error)
            return
        }

        // Supersede any in-flight finishing/analyzing session so its late result is ignored.
        if phase != .idle {
            invalidateSession(cancelCaptureIfNeeded: true)
        }

        let sessionID = allocateSessionID()
        activePrompt = overridePrompt ?? prompt
        activeAnalyze = boundAnalyze
        activeRulesVersion = rules?.version ?? 0
        hasSound = rules?.allowsSound ?? true
        phase = .starting(sessionID: sessionID)
        setStatus(.starting)

        guard phase == .starting(sessionID: sessionID) else { return }

        startTask = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled, self.phase == .starting(sessionID: sessionID) else { return }
            do {
                try await self.startCapture()
                guard !Task.isCancelled,
                      self.phase == .starting(sessionID: sessionID),
                      self.isKeyDown else {
                    // Late start completion after release or cancel: ensure capture is stopped if still idle.
                    if self.phase == .idle {
                        self.cancelCapture()
                    }
                    return
                }
                self.beginRecording(sessionID: sessionID)
            } catch {
                guard !Task.isCancelled, self.phase == .starting(sessionID: sessionID) else { return }
                self.failSession(error)
            }
        }
    }

    /// Call on key-up (or modifier release) of the dedicated clip shortcut.
    /// Duplicate release signals or releases after a 10s auto-stop do not trigger a second analysis.
    func shortcutReleased() {
        guard isKeyDown else { return }
        isKeyDown = false

        switch phase {
        case .idle:
            return
        case .starting:
            invalidateSession(cancelCaptureIfNeeded: true)
        case .recording(let sessionID):
            commitRecording(sessionID: sessionID)
        case .finishing, .analyzing:
            // Recording already stopped (e.g. by maxRecordingDuration); let the single analysis finish.
            return
        }
    }

    /// Cancels any active capture or in-flight analysis (e.g. on Esc) without sending data or reporting late results.
    /// Preserves `isKeyDown` so a subsequent physical release does not re-trigger or emit anything.
    @discardableResult
    func cancel() -> Bool {
        guard phase != .idle else { return false }
        invalidateSession(cancelCaptureIfNeeded: true)
        return true
    }

    /// Full reset (e.g. system sleep, shortcut change, or app teardown).
    func reset() {
        isKeyDown = false
        _ = cancel()
    }

    // MARK: - Private

    /// A switch changed: the clip is discarded. An app only started or quit: it may cost the sound.
    private func rulesChanged() {
        guard let rules, phase != .idle else { return }
        if rules.version != activeRulesVersion { cancel() } else if !rules.allowsSound { leaveSoundOut() }
    }

    /// For the rest of this clip, also when the app is gone again.
    private func leaveSoundOut() {
        guard phase != .idle, hasSound else { return }
        hasSound = false
        onSoundLeftOut()
    }

    private func allocateSessionID() -> UInt64 {
        nextSessionID &+= 1
        if nextSessionID == 0 { nextSessionID = 1 }
        return nextSessionID
    }

    private func beginRecording(sessionID: UInt64) {
        startTask = nil
        phase = .recording(sessionID: sessionID)
        setStatus(.recording)

        guard phase == .recording(sessionID: sessionID) else { return }

        let limit = maxRecordingDuration
        maxDurationTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: limit)
            } catch {
                return
            }
            guard let self,
                  !Task.isCancelled,
                  self.phase == .recording(sessionID: sessionID) else {
                return
            }
            self.commitRecording(sessionID: sessionID)
        }
    }

    private func commitRecording(sessionID: UInt64) {
        guard phase == .recording(sessionID: sessionID) else { return }

        maxDurationTask?.cancel()
        maxDurationTask = nil
        let promptToUse = activePrompt
        guard let analyzeToUse = activeAnalyze else {
            invalidateSession(cancelCaptureIfNeeded: true)
            return
        }

        phase = .finishing(sessionID: sessionID)
        setStatus(.analyzing)

        guard phase == .finishing(sessionID: sessionID) else { return }

        finishAndAnalyzeTask = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled, self.phase == .finishing(sessionID: sessionID) else { return }
            do {
                var clip = try await self.finishCapture()
                guard !Task.isCancelled, self.phase == .finishing(sessionID: sessionID) else {
                    return
                }

                if let rules = self.rules, !rules.allowsSound { self.leaveSoundOut() }
                if !self.hasSound { clip.audioWAV = Data() }
                let prompt = self.hasSound ? promptToUse : AstraClipPolicy.withoutSound(promptToUse)

                self.phase = .analyzing(sessionID: sessionID)
                let result = try await self.runAnalysis(analyzeToUse, prompt, clip)
                guard !Task.isCancelled, self.phase == .analyzing(sessionID: sessionID) else {
                    return
                }

                self.finishAndAnalyzeTask = nil
                self.phase = .idle
                self.setStatus(.idle)
                self.onResult(result)
            } catch {
                guard !Task.isCancelled,
                      self.phase == .finishing(sessionID: sessionID)
                        || self.phase == .analyzing(sessionID: sessionID) else {
                    return
                }
                self.failSession(error)
            }
        }
    }

    /// Counts the call as in flight until it returns, however the session ended meanwhile.
    private func runAnalysis(_ analyze: AnalyzeClip, _ prompt: String, _ clip: ClipData) async throws -> String {
        analysesInFlight += 1
        defer { analysesInFlight -= 1 }
        return try await analyze(prompt, clip.frames, clip.audioWAV)
    }

    private func invalidateSession(cancelCaptureIfNeeded: Bool) {
        let shouldCancelCapture = cancelCaptureIfNeeded && phase.hasActiveCapture
        cancelAllTasks()
        phase = .idle
        setStatus(.idle)
        if shouldCancelCapture {
            cancelCapture()
        }
    }

    private func failSession(_ error: Error) {
        cancelAllTasks()
        phase = .idle
        setStatus(.idle)
        onError(error)
    }

    private func cancelAllTasks() {
        activeAnalyze = nil
        startTask?.cancel()
        startTask = nil
        maxDurationTask?.cancel()
        maxDurationTask = nil
        finishAndAnalyzeTask?.cancel()
        finishAndAnalyzeTask = nil
    }

    private func setStatus(_ newStatus: Status) {
        guard status != newStatus else { return }
        status = newStatus
        onStatus(newStatus)
    }
}
