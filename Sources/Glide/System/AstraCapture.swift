import AppKit
import CoreGraphics
import CoreMedia
import Foundation
import GlideCore
import ScreenCaptureKit

// MARK: - Errors

enum AstraCaptureError: Error, LocalizedError, Equatable {
    case screenRecordingPermissionDenied
    case noDisplayAvailable
    case alreadyCapturing
    case notStarted
    case captureFailed(String)
    /// “No screenshots” leaves nothing to record.
    case leftOut(ScreenshotRules.Refusal)

    var errorDescription: String? {
        switch self {
        case .screenRecordingPermissionDenied:
            return L10n.tr("astra.capture.error.permission")
        case .noDisplayAvailable:
            return L10n.tr("astra.capture.error.no_display")
        case .alreadyCapturing:
            return L10n.tr("astra.capture.error.already_capturing")
        case .notStarted:
            return L10n.tr("astra.capture.error.not_started")
        case .captureFailed(let message):
            return L10n.format("astra.capture.error.failed", message)
        case .leftOut(let refusal):
            return refusal.errorDescription
        }
    }
}

// MARK: - Backend abstraction (for unit tests without recording the real screen)

protocol AstraCaptureStream: AnyObject, Sendable {
    func startCapture() async throws
    func stopCapture() async throws
}

@MainActor
protocol AstraCaptureBackend: AnyObject {
    func hasScreenRecordingPermission() -> Bool
    /// - Parameter scope: What the clip may show. Without anything to show it throws, never the whole screen instead.
    func createStream(
        recorder: AstraCaptureRecorder,
        maxDimension: Int,
        frameInterval: TimeInterval,
        scope: PictureScope,
        capturesAudio: Bool,
        onUnexpectedError: @escaping @Sendable (Error) -> Void
    ) async throws -> any AstraCaptureStream
}

// MARK: - Public API

/// Local, in-memory ScreenCaptureKit capturer for short screen + system-audio clips (macOS 14+).
///
/// Captures chronological JPEG frames (1–2 fps, up to 1280 px on the longest edge) from the
/// display under the cursor while excluding Glide's own windows and process audio, alongside
/// system audio encoded as mono PCM16 WAV (microphone is never captured).
///
/// What it shows comes from `ScreenshotRules`, read once at the start. A switch that changes meanwhile ends the clip from outside
/// (`AstraClipController`).
///
/// Enforces a hard 10-second limit that stops the underlying stream even if the shortcut
/// release event is lost. When no audio samples arrive or the entire capture is digital
/// silence, `finish()` succeeds and returns `audioWAV = Data()`.
@MainActor
final class AstraCapture {
    nonisolated static let defaultMaxDuration: Duration = .seconds(10)
    nonisolated static let defaultFrameInterval: TimeInterval = 0.5
    nonisolated static let defaultMaxDimension = 1280
    nonisolated static let defaultMaxFrames = 20
    nonisolated static let defaultMaxFrameBytes = 8 * 1024 * 1024
    nonisolated static let defaultSampleRate = 16_000

    private enum State {
        case idle
        case starting(generation: UInt64, recorder: AstraCaptureRecorder)
        case recording(generation: UInt64, stream: any AstraCaptureStream, recorder: AstraCaptureRecorder)
        case limitReached(generation: UInt64, recorder: AstraCaptureRecorder)
        case finishing(generation: UInt64, recorder: AstraCaptureRecorder)
        case failed(AstraCaptureError)
    }

    private let backend: any AstraCaptureBackend
    /// nil: the whole screen with sound, whatever the switches say. Only with a made-up system: the real one needs rules.
    private let rules: ScreenshotRules?
    private let maxDuration: Duration
    private let maxDimension: Int
    private let frameInterval: TimeInterval
    private let maxFrames: Int
    private let maxFrameBytes: Int
    private let sampleRate: Int
    private let maxDurationSeconds: Double

    private var state: State = .idle
    private var generation: UInt64 = 0
    private var timeoutTask: Task<Void, Never>?
    private var pendingStreamStopTask: Task<Void, Never>?

    convenience init(rules: ScreenshotRules) {
        self.init(backend: LiveAstraCaptureBackend(), rules: rules)
    }

    init(
        backend: any AstraCaptureBackend,
        rules: ScreenshotRules? = nil,
        maxDuration: Duration = AstraCapture.defaultMaxDuration,
        frameInterval: TimeInterval = AstraCapture.defaultFrameInterval,
        maxDimension: Int = AstraCapture.defaultMaxDimension,
        maxFrames: Int = AstraCapture.defaultMaxFrames,
        maxFrameBytes: Int = AstraCapture.defaultMaxFrameBytes,
        sampleRate: Int = AstraCapture.defaultSampleRate
    ) {
        self.backend = backend
        self.rules = rules
        self.maxDuration = maxDuration
        self.frameInterval = frameInterval
        self.maxDimension = maxDimension
        self.maxFrames = maxFrames
        self.maxFrameBytes = maxFrameBytes
        self.sampleRate = sampleRate
        let rawMaxDurationSeconds = Double(maxDuration.components.seconds)
            + Double(maxDuration.components.attoseconds) / 1e18
        self.maxDurationSeconds = max(0.05, rawMaxDurationSeconds)
    }

    deinit {
        timeoutTask?.cancel()
        switch state {
        case .idle, .failed:
            break
        case .starting(_, let recorder),
             .recording(_, _, let recorder),
             .limitReached(_, let recorder),
             .finishing(_, let recorder):
            recorder.discard()
        }
    }

    func start() async throws {
        try Task.checkCancellation()

        switch state {
        case .idle, .failed:
            break
        case .starting, .recording, .limitReached, .finishing:
            throw AstraCaptureError.alreadyCapturing
        }

        guard backend.hasScreenRecordingPermission() else {
            state = .idle
            throw AstraCaptureError.screenRecordingPermissionDenied
        }

        generation &+= 1
        let myGeneration = generation
        let sessionRecorder = makeRecorder()
        state = .starting(generation: myGeneration, recorder: sessionRecorder)

        // Wait for any previous stream teardown before starting a new ScreenCaptureKit stream.
        if let pendingStop = pendingStreamStopTask {
            await pendingStop.value
            guard isActiveStart(myGeneration) else {
                abandonStartingStateIfNeeded(generation: myGeneration, recorder: sessionRecorder)
                throw CancellationError()
            }
        }

        let stream: any AstraCaptureStream
        do {
            if let refusal = rules?.refusal { throw AstraCaptureError.leftOut(refusal) }
            stream = try await backend.createStream(
                recorder: sessionRecorder,
                maxDimension: maxDimension,
                frameInterval: frameInterval,
                scope: rules?.scope ?? .everythingButHyperglide,
                capturesAudio: rules?.allowsSound ?? true,
                onUnexpectedError: { [weak self] error in
                    Task { @MainActor [weak self] in
                        self?.handleStreamError(error, generation: myGeneration)
                    }
                }
            )
        } catch {
            if isActiveStart(myGeneration) {
                sessionRecorder.discard()
                state = .idle
                throw mapError(error)
            }
            abandonStartingStateIfNeeded(generation: myGeneration, recorder: sessionRecorder)
            throw CancellationError()
        }

        guard isActiveStart(myGeneration) else {
            abandonStartingStateIfNeeded(generation: myGeneration, recorder: sessionRecorder)
            throw CancellationError()
        }

        sessionRecorder.begin()
        do {
            try await stream.startCapture()
        } catch {
            sessionRecorder.discard()
            if isActiveStart(myGeneration) {
                state = .idle
                throw mapError(error)
            }
            abandonStartingStateIfNeeded(generation: myGeneration, recorder: sessionRecorder)
            throw CancellationError()
        }

        guard isActiveStart(myGeneration) else {
            // cancel() or Task.cancel() ran while `stream.startCapture()` was awaiting: tear down the stream immediately.
            abandonStartingStateIfNeeded(generation: myGeneration, recorder: sessionRecorder)
            enqueueStop(stream)
            await pendingStreamStopTask?.value
            throw CancellationError()
        }

        state = .recording(generation: myGeneration, stream: stream, recorder: sessionRecorder)
        scheduleHardLimit(for: myGeneration)
    }

    func finish() async throws -> (frames: [Data], audioWAV: Data) {
        try Task.checkCancellation()

        switch state {
        case .idle, .finishing:
            throw AstraCaptureError.notStarted
        case .starting:
            // Abort the in-flight startup cleanly rather than leaving an orphan stream.
            cancel()
            throw AstraCaptureError.notStarted
        case .failed(let error):
            state = .idle
            throw error
        case .recording(let myGeneration, let stream, let recorder):
            timeoutTask?.cancel()
            timeoutTask = nil
            recorder.stopAccepting()
            state = .finishing(generation: myGeneration, recorder: recorder)
            enqueueStop(stream)
            return try await completeFinish(generation: myGeneration, recorder: recorder)

        case .limitReached(let myGeneration, let recorder):
            timeoutTask?.cancel()
            timeoutTask = nil
            state = .finishing(generation: myGeneration, recorder: recorder)
            return try await completeFinish(generation: myGeneration, recorder: recorder)
        }
    }

    private func completeFinish(
        generation myGeneration: UInt64,
        recorder: AstraCaptureRecorder
    ) async throws -> (frames: [Data], audioWAV: Data) {
        await pendingStreamStopTask?.value

        guard case .finishing(let activeGen, _) = state, activeGen == myGeneration, !Task.isCancelled else {
            recorder.discard()
            if case .finishing(let activeGen, _) = state, activeGen == myGeneration {
                state = .idle
            }
            throw CancellationError()
        }

        let result = await recorder.drainAndFinalize()
        guard case .finishing(let activeGen, _) = state, activeGen == myGeneration, !Task.isCancelled else {
            recorder.discard()
            if case .finishing(let activeGen, _) = state, activeGen == myGeneration {
                state = .idle
            }
            throw CancellationError()
        }
        state = .idle
        return result
    }

    func cancel() {
        timeoutTask?.cancel()
        timeoutTask = nil
        generation &+= 1

        switch state {
        case .idle, .failed:
            state = .idle
        case .starting(_, let recorder),
             .limitReached(_, let recorder),
             .finishing(_, let recorder):
            recorder.discard()
            state = .idle
        case .recording(_, let stream, let recorder):
            recorder.discard()
            state = .idle
            enqueueStop(stream)
        }
    }

    /// - Parameter area: The display's size in points, for a picture of listed apps only: without an explicit area macOS starts such
    ///   a picture at the corner of a window. nil for the whole screen.
    static func configuration(width: Int, height: Int, frameInterval: TimeInterval, area: CGSize?, capturesAudio: Bool) -> SCStreamConfiguration {
        let configuration = SCStreamConfiguration()
        configuration.width = width
        configuration.height = height
        configuration.pixelFormat = kCVPixelFormatType_32BGRA
        configuration.colorSpaceName = CGColorSpace.sRGB
        configuration.showsCursor = true
        configuration.queueDepth = 3
        let clampedInterval = max(0.25, frameInterval)
        configuration.minimumFrameInterval = CMTime(seconds: clampedInterval, preferredTimescale: 600)
        if let area { configuration.sourceRect = CGRect(origin: .zero, size: area) }

        // System audio only (no microphone).
        configuration.capturesAudio = capturesAudio
        configuration.excludesCurrentProcessAudio = true
        configuration.sampleRate = 48_000
        configuration.channelCount = 1
        if #available(macOS 15.0, *) {
            configuration.captureMicrophone = false
        }
        return configuration
    }

    // MARK: - Helpers

    private func makeRecorder() -> AstraCaptureRecorder {
        AstraCaptureRecorder(
            maxDimension: maxDimension,
            frameInterval: frameInterval,
            maxFrames: maxFrames,
            maxFrameBytes: maxFrameBytes,
            sampleRate: sampleRate,
            maxDurationSeconds: maxDurationSeconds
        )
    }

    private func abandonStartingStateIfNeeded(generation myGeneration: UInt64, recorder: AstraCaptureRecorder) {
        recorder.discard()
        if case .starting(let activeGen, _) = state, activeGen == myGeneration {
            state = .idle
        }
    }

    private func isActiveStart(_ myGeneration: UInt64) -> Bool {
        guard !Task.isCancelled else { return false }
        if case .starting(let activeGen, _) = state {
            return activeGen == myGeneration
        }
        return false
    }

    private func scheduleHardLimit(for myGeneration: UInt64) {
        timeoutTask?.cancel()
        let limit = maxDuration
        timeoutTask = Task { [weak self] in
            try? await Task.sleep(for: limit)
            guard !Task.isCancelled, let self else { return }
            self.handleHardLimitReached(generation: myGeneration)
        }
    }

    private func handleHardLimitReached(generation myGeneration: UInt64) {
        guard case .recording(let activeGen, let stream, let recorder) = state, activeGen == myGeneration else { return }
        timeoutTask = nil
        recorder.stopAccepting()
        state = .limitReached(generation: myGeneration, recorder: recorder)
        enqueueStop(stream)
    }

    private func handleStreamError(_ error: Error, generation myGeneration: UInt64) {
        guard case .recording(let activeGen, _, let recorder) = state, activeGen == myGeneration else { return }
        timeoutTask?.cancel()
        timeoutTask = nil
        recorder.discard()
        state = .failed(mapError(error))
    }

    private func enqueueStop(_ stream: any AstraCaptureStream) {
        let previous = pendingStreamStopTask
        pendingStreamStopTask = Task {
            await previous?.value
            try? await stream.stopCapture()
        }
    }

    private func mapError(_ error: Error) -> AstraCaptureError {
        if let captureError = error as? AstraCaptureError {
            return captureError
        }
        return .captureFailed(error.localizedDescription)
    }
}

// MARK: - Live ScreenCaptureKit backend

@MainActor
private final class LiveAstraCaptureBackend: AstraCaptureBackend {
    private let ownPID = ProcessInfo.processInfo.processIdentifier
    private let ownBundleID = Bundle.main.bundleIdentifier

    func hasScreenRecordingPermission() -> Bool {
        CGPreflightScreenCaptureAccess()
    }

    func createStream(
        recorder: AstraCaptureRecorder,
        maxDimension: Int,
        frameInterval: TimeInterval,
        scope: PictureScope,
        capturesAudio: Bool,
        onUnexpectedError: @escaping @Sendable (Error) -> Void
    ) async throws -> any AstraCaptureStream {
        let cursorSnapshot = AstraDisplaySelector.currentScreens()
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)

        let selectedDisplayID = AstraDisplaySelector.displayID(
            forMouseLocation: cursorSnapshot.mouseLocation,
            screens: cursorSnapshot.screens,
            mainDisplayID: cursorSnapshot.mainDisplayID
        )
        guard let display = (selectedDisplayID.flatMap { id in content.displays.first { $0.displayID == id } })
            ?? content.displays.first else {
            throw AstraCaptureError.noDisplayAvailable
        }

        let screenMatch = cursorSnapshot.screens.first { $0.displayID == display.displayID }
        let filter: SCContentFilter
        var area: CGSize?
        if scope == .everythingButHyperglide {
            let excludedApps = content.applications.filter { app in
                app.processID == ownPID || (ownBundleID != nil && app.bundleIdentifier == ownBundleID)
            }
            filter = SCContentFilter(display: display, excludingApplications: excludedApps, exceptingWindows: [])
        } else {
            guard let apps = scope.picked(from: content.applications, processID: \.processID, bundleID: \.bundleIdentifier) else {
                throw AstraCaptureError.leftOut(.nothingLeft)
            }
            filter = SCContentFilter(display: display, including: apps, exceptingWindows: [])
            area = screenMatch?.frame.size ?? display.frame.size
        }

        let rawPixelWidth = screenMatch.map { Int(($0.frame.width * $0.backingScaleFactor).rounded()) } ?? display.width
        let rawPixelHeight = screenMatch.map { Int(($0.frame.height * $0.backingScaleFactor).rounded()) } ?? display.height
        let targetSize = AstraDisplaySelector.fittedSize(
            width: rawPixelWidth,
            height: rawPixelHeight,
            maxDimension: maxDimension
        )

        let configuration = AstraCapture.configuration(width: targetSize.width, height: targetSize.height, frameInterval: frameInterval,
                                                       area: area, capturesAudio: capturesAudio)

        let output = LiveAstraStreamOutput(recorder: recorder, onUnexpectedError: onUnexpectedError)
        let stream = SCStream(filter: filter, configuration: configuration, delegate: output)
        try stream.addStreamOutput(output, type: .screen, sampleHandlerQueue: recorder.sampleQueue)
        if capturesAudio {
            try stream.addStreamOutput(output, type: .audio, sampleHandlerQueue: recorder.sampleQueue)
        }

        return LiveAstraStreamWrapper(stream: stream, output: output)
    }
}

private final class LiveAstraStreamWrapper: AstraCaptureStream, @unchecked Sendable {
    private let stream: SCStream
    private let output: LiveAstraStreamOutput

    init(stream: SCStream, output: LiveAstraStreamOutput) {
        self.stream = stream
        self.output = output
    }

    func startCapture() async throws {
        try await stream.startCapture()
    }

    func stopCapture() async throws {
        defer { withExtendedLifetime(output) {} }
        try await stream.stopCapture()
    }
}

private final class LiveAstraStreamOutput: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let recorder: AstraCaptureRecorder
    private let onUnexpectedError: @Sendable (Error) -> Void

    init(recorder: AstraCaptureRecorder, onUnexpectedError: @escaping @Sendable (Error) -> Void) {
        self.recorder = recorder
        self.onUnexpectedError = onUnexpectedError
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard CMSampleBufferIsValid(sampleBuffer) else { return }
        switch type {
        case .screen:
            guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                    as? [[SCStreamFrameInfo: Any]],
                  let rawStatus = attachments.first?[.status] as? Int,
                  let status = SCFrameStatus(rawValue: rawStatus),
                  status == .complete else {
                return
            }
            recorder.handleVideoSample(sampleBuffer, fallbackTimestamp: ProcessInfo.processInfo.systemUptime)
        case .audio:
            recorder.handleAudioSample(sampleBuffer)
        default:
            break
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        onUnexpectedError(error)
    }
}
