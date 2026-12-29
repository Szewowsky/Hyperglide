import Foundation
import XCTest
@testable import Glide

@MainActor
final class AstraClipControllerTests: XCTestCase {
    private enum StubError: Error, Equatable {
        case startFailed
        case finishFailed
        case analyzeFailed
        case lateError
        case bindRefused
    }

    private struct RecordedAnalyzeCall: Equatable {
        let prompt: String
        let frames: [Data]
        let audioWAV: Data
    }

    @MainActor
    private final class Harness {
        var startCount = 0
        var finishCount = 0
        var cancelCount = 0
        var analyzeCalls: [RecordedAnalyzeCall] = []
        var statuses: [AstraClipController.Status] = []
        var results: [String] = []
        var errors: [Error] = []

        var startImpl: () async throws -> Void = {}
        var finishImpl: () async throws -> AstraClipController.ClipData = {
            (frames: [Data([0x01, 0x02])], audioWAV: Data([0x03, 0x04]))
        }
        var analyzeImpl: (String, [Data], Data) async throws -> String = { _, _, _ in "clip summary" }
        /// With `bound`: what the press binds (a token standing for, say, the account), or a refusal.
        var bindCount = 0
        var bindImpl: () throws -> String = { "bound" }
        /// The token each analysis was sent with, in order.
        var analyzedTokens: [String] = []

        /// As `makeController`, with the analysis bound at every press (`bindAnalysis`).
        func makeBoundController() -> AstraClipController {
            AstraClipController(
                isEnabled: true,
                prompt: "Test prompt",
                startCapture: { [weak self] in
                    guard let self else { return }
                    self.startCount += 1
                    try await self.startImpl()
                },
                finishCapture: { [weak self] in
                    guard let self else { return ([], Data()) }
                    self.finishCount += 1
                    return try await self.finishImpl()
                },
                cancelCapture: { [weak self] in
                    self?.cancelCount += 1
                },
                rules: nil,
                bindAnalysis: { [weak self] in
                    guard let self else { return { _, _, _ in "" } }
                    self.bindCount += 1
                    let token = try self.bindImpl()
                    return { [weak self] prompt, frames, audioWAV in
                        guard let self else { return "" }
                        self.analyzedTokens.append(token)
                        self.analyzeCalls.append(RecordedAnalyzeCall(prompt: prompt, frames: frames, audioWAV: audioWAV))
                        return try await self.analyzeImpl(prompt, frames, audioWAV)
                    }
                },
                onStatus: { [weak self] status in
                    self?.statuses.append(status)
                },
                onResult: { [weak self] result in
                    self?.results.append(result)
                },
                onError: { [weak self] error in
                    self?.errors.append(error)
                }
            )
        }

        func makeController(
            isEnabled: Bool = true,
            prompt: String = "Test prompt",
            maxRecordingDuration: Duration = .seconds(10)
        ) -> AstraClipController {
            AstraClipController(
                isEnabled: isEnabled,
                prompt: prompt,
                maxRecordingDuration: maxRecordingDuration,
                startCapture: { [weak self] in
                    guard let self else { return }
                    self.startCount += 1
                    try await self.startImpl()
                },
                finishCapture: { [weak self] in
                    guard let self else { return ([], Data()) }
                    self.finishCount += 1
                    return try await self.finishImpl()
                },
                cancelCapture: { [weak self] in
                    self?.cancelCount += 1
                },
                analyze: { [weak self] prompt, frames, audioWAV in
                    guard let self else { return "" }
                    self.analyzeCalls.append(RecordedAnalyzeCall(prompt: prompt, frames: frames, audioWAV: audioWAV))
                    return try await self.analyzeImpl(prompt, frames, audioWAV)
                },
                onStatus: { [weak self] status in
                    self?.statuses.append(status)
                },
                onResult: { [weak self] result in
                    self?.results.append(result)
                },
                onError: { [weak self] error in
                    self?.errors.append(error)
                }
            )
        }
    }

    private func settleMainActor(turns: Int = 6) async {
        for _ in 0..<turns {
            await Task.yield()
        }
    }

    func testDisabledByDefaultIgnoresShortcutAndCancel() async {
        let h = Harness()
        let controller = h.makeController(isEnabled: false)

        XCTAssertFalse(controller.isEnabled)
        XCTAssertEqual(controller.status, .idle)

        controller.shortcutPressed()
        await settleMainActor()
        controller.shortcutReleased()
        await settleMainActor()
        XCTAssertFalse(controller.cancel())

        XCTAssertEqual(h.startCount, 0)
        XCTAssertEqual(h.finishCount, 0)
        XCTAssertEqual(h.cancelCount, 0)
        XCTAssertTrue(h.analyzeCalls.isEmpty)
        XCTAssertTrue(h.statuses.isEmpty)
        XCTAssertTrue(h.results.isEmpty)
        XCTAssertTrue(h.errors.isEmpty)
        XCTAssertEqual(controller.status, .idle)
    }

    func testHoldAndReleaseRunsSingleAnalysisAndTransitionsStatus() async {
        let h = Harness()
        let stubFrames = [Data([0xAA]), Data([0xBB])]
        let stubAudio = Data([0xCC, 0xDD])
        h.finishImpl = { (frames: stubFrames, audioWAV: stubAudio) }
        h.analyzeImpl = { _, _, _ in "Observed two frames and audio." }

        let controller = h.makeController(isEnabled: true, prompt: "Explain the clip")

        controller.shortcutPressed()
        XCTAssertEqual(controller.status, .starting)
        await settleMainActor()

        XCTAssertEqual(h.startCount, 1)
        XCTAssertEqual(controller.status, .recording)

        controller.shortcutReleased()
        XCTAssertEqual(controller.status, .analyzing)
        await settleMainActor()

        XCTAssertEqual(h.finishCount, 1)
        XCTAssertEqual(h.analyzeCalls, [
            RecordedAnalyzeCall(prompt: "Explain the clip", frames: stubFrames, audioWAV: stubAudio)
        ])
        XCTAssertEqual(h.results, ["Observed two frames and audio."])
        XCTAssertTrue(h.errors.isEmpty)
        XCTAssertEqual(h.statuses, [.starting, .recording, .analyzing, .idle])
        XCTAssertEqual(controller.status, .idle)
    }

    func testDuplicateReleaseProducesSingleAnalysis() async {
        let h = Harness()
        let controller = h.makeController(isEnabled: true)

        controller.shortcutPressed()
        await settleMainActor()
        XCTAssertEqual(controller.status, .recording)

        // Duplicate release events (e.g. key-up followed by modifier-up) must trigger only one analysis.
        controller.shortcutReleased()
        controller.shortcutReleased()
        await settleMainActor()

        XCTAssertEqual(h.finishCount, 1)
        XCTAssertEqual(h.analyzeCalls.count, 1)
        XCTAssertEqual(h.results.count, 1)
    }

    func testKeyRepeatsAreIgnoredWhileStartingAndRecording() async {
        let h = Harness()
        var startContinuation: CheckedContinuation<Void, Error>?
        h.startImpl = {
            try await withCheckedThrowingContinuation { continuation in
                startContinuation = continuation
            }
        }
        let controller = h.makeController(isEnabled: true)

        controller.shortcutPressed()
        controller.shortcutPressed() // repeat during starting
        await settleMainActor()
        XCTAssertEqual(h.startCount, 1)

        startContinuation?.resume()
        await settleMainActor()
        XCTAssertEqual(controller.status, .recording)

        controller.shortcutPressed() // repeat during recording
        controller.shortcutPressed()
        await settleMainActor()
        XCTAssertEqual(h.startCount, 1)
        XCTAssertEqual(h.cancelCount, 0)

        controller.shortcutReleased()
        await settleMainActor()
        XCTAssertEqual(h.finishCount, 1)
        XCTAssertEqual(h.analyzeCalls.count, 1)
    }

    func testImmediateReleaseNeverStartsCaptureAfterCancellation() async {
        let h = Harness()
        let controller = h.makeController()
        controller.shortcutPressed()
        controller.shortcutReleased()
        await settleMainActor()

        XCTAssertEqual(controller.status, .idle)
        XCTAssertEqual(h.startCount, 0)
        XCTAssertTrue(h.analyzeCalls.isEmpty)
    }

    func testCancelledFinishCannotStopTheNextRecording() async {
        let h = Harness()
        let controller = h.makeController()
        controller.shortcutPressed()
        await settleMainActor()
        XCTAssertEqual(controller.status, .recording)

        controller.shortcutReleased()
        controller.cancel()
        controller.shortcutPressed()
        await settleMainActor()

        XCTAssertEqual(h.finishCount, 0)
        XCTAssertTrue(h.analyzeCalls.isEmpty)
        XCTAssertEqual(controller.status, .recording)
        controller.shortcutReleased()
        await settleMainActor()
        XCTAssertEqual(h.finishCount, 1)
        XCTAssertEqual(h.analyzeCalls.count, 1)
    }

    func testReleaseDuringStartCancelsAndIgnoresLateStartCompletion() async {
        let h = Harness()
        var startContinuation: CheckedContinuation<Void, Error>?
        h.startImpl = {
            try await withCheckedThrowingContinuation { continuation in
                startContinuation = continuation
            }
        }
        let controller = h.makeController(isEnabled: true)

        controller.shortcutPressed()
        await settleMainActor()
        XCTAssertEqual(controller.status, .starting)

        // User releases before capture start finishes.
        controller.shortcutReleased()
        XCTAssertEqual(controller.status, .idle)
        XCTAssertEqual(h.cancelCount, 1)

        // Late start completion must not transition to recording or analyze.
        startContinuation?.resume()
        await settleMainActor()

        XCTAssertEqual(controller.status, .idle)
        XCTAssertEqual(h.finishCount, 0)
        XCTAssertTrue(h.analyzeCalls.isEmpty)
        XCTAssertTrue(h.results.isEmpty)
        XCTAssertTrue(h.errors.isEmpty)
        XCTAssertGreaterThanOrEqual(h.cancelCount, 1)
    }

    func testReleaseDuringStartIgnoresLateStartError() async {
        let h = Harness()
        var startContinuation: CheckedContinuation<Void, Error>?
        h.startImpl = {
            try await withCheckedThrowingContinuation { continuation in
                startContinuation = continuation
            }
        }
        let controller = h.makeController(isEnabled: true)

        controller.shortcutPressed()
        await settleMainActor()
        controller.shortcutReleased()

        startContinuation?.resume(throwing: StubError.lateError)
        await settleMainActor()

        XCTAssertEqual(controller.status, .idle)
        XCTAssertTrue(h.errors.isEmpty)
        XCTAssertTrue(h.analyzeCalls.isEmpty)
    }

    func testEscapeCancelDuringRecordingTransmitsNothingAndIgnoresSubsequentRelease() async {
        let h = Harness()
        let controller = h.makeController(isEnabled: true)

        controller.shortcutPressed()
        await settleMainActor()
        XCTAssertEqual(controller.status, .recording)

        XCTAssertTrue(controller.cancel())
        XCTAssertEqual(controller.status, .idle)
        XCTAssertEqual(h.cancelCount, 1)
        XCTAssertEqual(h.finishCount, 0)
        XCTAssertTrue(h.analyzeCalls.isEmpty)

        // Auto-repeat while key is still held after Esc and eventual release must do nothing.
        controller.shortcutPressed()
        controller.shortcutReleased()
        await settleMainActor()

        XCTAssertEqual(h.startCount, 1)
        XCTAssertEqual(h.finishCount, 0)
        XCTAssertTrue(h.analyzeCalls.isEmpty)
        XCTAssertTrue(h.results.isEmpty)

        // Pressing again after physical release starts a fresh clip.
        controller.shortcutPressed()
        await settleMainActor()
        controller.shortcutReleased()
        await settleMainActor()

        XCTAssertEqual(h.startCount, 2)
        XCTAssertEqual(h.finishCount, 1)
        XCTAssertEqual(h.analyzeCalls.count, 1)
        XCTAssertEqual(h.results.count, 1)
    }

    func testEscapeCancelDuringFinishDoesNotTransmitToAnalyze() async {
        let h = Harness()
        var finishContinuation: CheckedContinuation<AstraClipController.ClipData, Error>?
        h.finishImpl = {
            try await withCheckedThrowingContinuation { continuation in
                finishContinuation = continuation
            }
        }
        let controller = h.makeController(isEnabled: true)

        controller.shortcutPressed()
        await settleMainActor()
        controller.shortcutReleased()
        await settleMainActor()
        XCTAssertEqual(controller.status, .analyzing)
        XCTAssertEqual(h.finishCount, 1)

        // Esc pressed while finishCapture() is still awaiting.
        XCTAssertTrue(controller.cancel())
        XCTAssertEqual(controller.status, .idle)
        XCTAssertEqual(h.cancelCount, 1)

        // Late finish completion must NOT call analyze().
        finishContinuation?.resume(returning: (frames: [Data([0x01])], audioWAV: Data([0x02])))
        await settleMainActor()

        XCTAssertTrue(h.analyzeCalls.isEmpty)
        XCTAssertTrue(h.results.isEmpty)
        XCTAssertTrue(h.errors.isEmpty)
    }

    func testEscapeCancelDuringAnalyzeIgnoresLateResultAndLateError() async {
        let h = Harness()
        var analyzeContinuation: CheckedContinuation<String, Error>?
        h.analyzeImpl = { _, _, _ in
            try await withCheckedThrowingContinuation { continuation in
                analyzeContinuation = continuation
            }
        }
        let controller = h.makeController(isEnabled: true)

        // 1) Late result after Esc
        controller.shortcutPressed()
        await settleMainActor()
        controller.shortcutReleased()
        await settleMainActor()
        XCTAssertEqual(controller.status, .analyzing)
        XCTAssertEqual(h.analyzeCalls.count, 1)

        XCTAssertTrue(controller.cancel())
        XCTAssertEqual(controller.status, .idle)
        XCTAssertEqual(h.cancelCount, 0, "capture already finished before analyze")

        analyzeContinuation?.resume(returning: "stale result")
        await settleMainActor()
        XCTAssertTrue(h.results.isEmpty)
        XCTAssertTrue(h.errors.isEmpty)

        // 2) Late error after Esc
        analyzeContinuation = nil
        controller.shortcutPressed()
        await settleMainActor()
        controller.shortcutReleased()
        await settleMainActor()
        XCTAssertTrue(controller.cancel())

        analyzeContinuation?.resume(throwing: StubError.lateError)
        await settleMainActor()
        XCTAssertTrue(h.results.isEmpty)
        XCTAssertTrue(h.errors.isEmpty)
    }

    func testMaxRecordingLimitStopsRecordingAndAnalyzesOnceAcrossLaterRelease() async throws {
        let h = Harness()
        let controller = h.makeController(
            isEnabled: true,
            maxRecordingDuration: .milliseconds(40)
        )

        controller.shortcutPressed()
        await settleMainActor()
        XCTAssertEqual(controller.status, .recording)

        try await eventually { !h.results.isEmpty && controller.status == .idle }
        await settleMainActor()

        XCTAssertEqual(h.finishCount, 1)
        XCTAssertEqual(h.analyzeCalls.count, 1)
        XCTAssertEqual(h.results, ["clip summary"])
        XCTAssertEqual(controller.status, .idle)

        // Key auto-repeat while still holding after 10s limit must be ignored.
        controller.shortcutPressed()
        await settleMainActor()
        XCTAssertEqual(h.startCount, 1)

        // Physical release after 10s limit must not trigger a second analysis.
        controller.shortcutReleased()
        await settleMainActor()
        XCTAssertEqual(h.finishCount, 1)
        XCTAssertEqual(h.analyzeCalls.count, 1)
        XCTAssertEqual(h.results, ["clip summary"])
    }

    func testErrorsAtEachStageResetStateAndReportOnce() async {
        let h = Harness()
        let controller = h.makeController(isEnabled: true)

        // 1) Start failure
        h.startImpl = { throw StubError.startFailed }
        controller.shortcutPressed()
        await settleMainActor()
        XCTAssertEqual(controller.status, .idle)
        XCTAssertEqual(h.errors as? [StubError], [.startFailed])
        // Holding repeat after error does not re-trigger; release clears key state.
        controller.shortcutPressed()
        await settleMainActor()
        XCTAssertEqual(h.startCount, 1)
        controller.shortcutReleased()

        // 2) Finish failure (must not call analyze)
        h.startImpl = {}
        h.finishImpl = { throw StubError.finishFailed }
        controller.shortcutPressed()
        await settleMainActor()
        controller.shortcutReleased()
        await settleMainActor()
        XCTAssertEqual(controller.status, .idle)
        XCTAssertEqual(h.errors as? [StubError], [.startFailed, .finishFailed])
        XCTAssertTrue(h.analyzeCalls.isEmpty)

        // 3) Analyze failure
        h.finishImpl = { (frames: [Data([0x09])], audioWAV: Data([0x0A])) }
        h.analyzeImpl = { _, _, _ in throw StubError.analyzeFailed }
        controller.shortcutPressed()
        await settleMainActor()
        controller.shortcutReleased()
        await settleMainActor()
        XCTAssertEqual(controller.status, .idle)
        XCTAssertEqual(h.errors as? [StubError], [.startFailed, .finishFailed, .analyzeFailed])
    }

    func testSupersedingInFlightAnalysisIgnoresFirstLateResult() async {
        let h = Harness()
        var firstAnalyzeContinuation: CheckedContinuation<String, Error>?
        var callIndex = 0
        h.analyzeImpl = { _, _, _ in
            callIndex += 1
            if callIndex == 1 {
                return try await withCheckedThrowingContinuation { continuation in
                    firstAnalyzeContinuation = continuation
                }
            }
            return "second result"
        }

        let controller = h.makeController(isEnabled: true)

        // Clip 1 enters analyzing.
        controller.shortcutPressed(prompt: "first")
        await settleMainActor()
        controller.shortcutReleased()
        await settleMainActor()
        XCTAssertEqual(controller.status, .analyzing)

        // Clip 2 starts and completes while Clip 1's analyze is still pending.
        controller.shortcutPressed(prompt: "second")
        await settleMainActor()
        controller.shortcutReleased()
        await settleMainActor()

        XCTAssertEqual(h.results, ["second result"])
        XCTAssertEqual(controller.status, .idle)

        // Clip 1's late result arrives and must be ignored.
        firstAnalyzeContinuation?.resume(returning: "first late result")
        await settleMainActor()

        XCTAssertEqual(h.results, ["second result"])
        XCTAssertTrue(h.errors.isEmpty)
    }

    func testDisablingMidRecordingCancelsWithoutSending() async {
        let h = Harness()
        let controller = h.makeController(isEnabled: true)

        controller.shortcutPressed()
        await settleMainActor()
        XCTAssertEqual(controller.status, .recording)

        controller.isEnabled = false
        await settleMainActor()

        XCTAssertEqual(controller.status, .idle)
        XCTAssertEqual(h.cancelCount, 1)
        XCTAssertEqual(h.finishCount, 0)
        XCTAssertTrue(h.analyzeCalls.isEmpty)

        controller.shortcutReleased()
        await settleMainActor()
        XCTAssertTrue(h.analyzeCalls.isEmpty)
    }

    func testActionLikeOutputIsDeliveredVerbatimForDisplayOnly() async {
        let h = Harness()
        let rawActionLookingOutput = "click 500,300\nkey cmd+q\n{\"action\":\"quit\"}"
        h.analyzeImpl = { _, _, _ in rawActionLookingOutput }
        let controller = h.makeController(isEnabled: true)

        controller.shortcutPressed()
        await settleMainActor()
        controller.shortcutReleased()
        await settleMainActor()

        XCTAssertEqual(h.results, [rawActionLookingOutput])
        XCTAssertTrue(h.errors.isEmpty)
    }

    func testResetClearsHeldKeyAndCancelsActiveSession() async {
        let h = Harness()
        let controller = h.makeController(isEnabled: true)

        controller.shortcutPressed()
        await settleMainActor()
        XCTAssertEqual(controller.status, .recording)
        XCTAssertTrue(controller.isKeyDown)

        controller.reset()
        XCTAssertEqual(controller.status, .idle)
        XCTAssertFalse(controller.isKeyDown)
        XCTAssertEqual(h.cancelCount, 1)

        // Subsequent press works immediately without requiring a physical release event.
        controller.shortcutPressed()
        await settleMainActor()
        controller.shortcutReleased()
        await settleMainActor()

        XCTAssertEqual(h.startCount, 2)
        XCTAssertEqual(h.analyzeCalls.count, 1)
    }

    func testLateStartCompletionFromCancelledSessionDoesNotCancelNewSessionCapture() async {
        let h = Harness()
        var firstStartContinuation: CheckedContinuation<Void, Error>?
        var startCallIndex = 0
        h.startImpl = {
            startCallIndex += 1
            if startCallIndex == 1 {
                try await withCheckedThrowingContinuation { continuation in
                    firstStartContinuation = continuation
                }
            }
        }
        let controller = h.makeController(isEnabled: true)

        // Session 1 starts, then user releases early during start.
        controller.shortcutPressed(prompt: "first")
        await settleMainActor()
        controller.shortcutReleased()
        XCTAssertEqual(h.cancelCount, 1)
        XCTAssertEqual(controller.status, .idle)

        // Session 2 starts immediately before Session 1's startCapture() resolves.
        controller.shortcutPressed(prompt: "second")
        await settleMainActor()
        XCTAssertEqual(controller.status, .recording)

        // Session 1's startCapture() resolves late: must NOT call cancelCapture() on Session 2.
        firstStartContinuation?.resume()
        await settleMainActor()
        XCTAssertEqual(h.cancelCount, 1)
        XCTAssertEqual(controller.status, .recording)

        controller.shortcutReleased()
        await settleMainActor()
        XCTAssertEqual(h.analyzeCalls.count, 1)
        XCTAssertEqual(h.analyzeCalls.first?.prompt, "second")
        XCTAssertEqual(h.results, ["clip summary"])
    }

    // MARK: The connection a clip holds

    func testConnectionStaysInUseUntilACancelledAnalysisComesBack() async {
        let h = Harness()
        var pending: CheckedContinuation<String, Error>?
        h.analyzeImpl = { _, _, _ in
            try await withCheckedThrowingContinuation { continuation in
                pending = continuation
            }
        }
        let controller = h.makeController(isEnabled: true)
        XCTAssertFalse(controller.isConnectionInUse)

        // 1) Late result after Esc.
        controller.shortcutPressed()
        XCTAssertTrue(controller.isConnectionInUse, "held from the press")
        await settleMainActor()
        XCTAssertEqual(controller.status, .recording)
        XCTAssertTrue(controller.isConnectionInUse)
        controller.shortcutReleased()
        XCTAssertTrue(controller.isConnectionInUse)
        await settleMainActor()
        XCTAssertEqual(h.analyzeCalls.count, 1)

        XCTAssertTrue(controller.cancel())
        XCTAssertEqual(controller.status, .idle, "the bar ends the clip at once, as before")
        XCTAssertTrue(controller.isConnectionInUse, "the analysis it sent hasn't come back")
        await settleMainActor()
        XCTAssertTrue(controller.isConnectionInUse)

        pending?.resume(returning: "stale result")
        await settleMainActor()
        XCTAssertFalse(controller.isConnectionInUse)
        XCTAssertTrue(h.results.isEmpty)
        XCTAssertTrue(h.errors.isEmpty)
        XCTAssertEqual(h.statuses, [.starting, .recording, .analyzing, .idle])

        // 2) Late error after Esc.
        pending = nil
        controller.shortcutPressed()
        await settleMainActor()
        controller.shortcutReleased()
        await settleMainActor()
        XCTAssertTrue(controller.cancel())
        XCTAssertTrue(controller.isConnectionInUse)
        pending?.resume(throwing: StubError.lateError)
        await settleMainActor()
        XCTAssertFalse(controller.isConnectionInUse)
        XCTAssertTrue(h.results.isEmpty)
        XCTAssertTrue(h.errors.isEmpty)
    }

    func testASupersededAnalysisKeepsTheConnectionInUseUntilItComesBack() async {
        let h = Harness()
        var firstPending: CheckedContinuation<String, Error>?
        var callIndex = 0
        h.analyzeImpl = { _, _, _ in
            callIndex += 1
            if callIndex == 1 {
                return try await withCheckedThrowingContinuation { continuation in
                    firstPending = continuation
                }
            }
            return "second result"
        }
        let controller = h.makeController(isEnabled: true)

        controller.shortcutPressed(prompt: "first")
        await settleMainActor()
        controller.shortcutReleased()
        await settleMainActor()
        XCTAssertEqual(controller.status, .analyzing)

        controller.shortcutPressed(prompt: "second")
        await settleMainActor()
        controller.shortcutReleased()
        await settleMainActor()
        XCTAssertEqual(h.results, ["second result"])
        XCTAssertEqual(controller.status, .idle)
        XCTAssertTrue(controller.isConnectionInUse, "the first clip's analysis is still out")

        firstPending?.resume(returning: "first late result")
        await settleMainActor()
        XCTAssertFalse(controller.isConnectionInUse)
        XCTAssertEqual(h.results, ["second result"])
        XCTAssertTrue(h.errors.isEmpty)
    }

    func testTheConnectionIsFreeOnceAClipEndsWithoutAnAnalysisOut() async {
        let h = Harness()
        let controller = h.makeController(isEnabled: true)

        // A quick tap: released while the capture starts.
        controller.shortcutPressed()
        XCTAssertTrue(controller.isConnectionInUse)
        controller.shortcutReleased()
        XCTAssertFalse(controller.isConnectionInUse)
        await settleMainActor()
        XCTAssertFalse(controller.isConnectionInUse)

        // Esc while recording.
        controller.shortcutPressed()
        await settleMainActor()
        XCTAssertTrue(controller.cancel())
        XCTAssertFalse(controller.isConnectionInUse)
        controller.shortcutReleased()

        // Consent withdrawn while recording.
        controller.shortcutPressed()
        await settleMainActor()
        controller.isEnabled = false
        XCTAssertFalse(controller.isConnectionInUse)
        controller.shortcutReleased()
        controller.isEnabled = true

        // The capture fails, then the analysis fails, then one succeeds.
        h.finishImpl = { throw StubError.finishFailed }
        controller.shortcutPressed()
        await settleMainActor()
        controller.shortcutReleased()
        await settleMainActor()
        XCTAssertFalse(controller.isConnectionInUse)

        h.finishImpl = { (frames: [Data([0x09])], audioWAV: Data([0x0A])) }
        h.analyzeImpl = { _, _, _ in throw StubError.analyzeFailed }
        controller.shortcutPressed()
        await settleMainActor()
        controller.shortcutReleased()
        await settleMainActor()
        XCTAssertFalse(controller.isConnectionInUse)

        h.analyzeImpl = { _, _, _ in "fine" }
        controller.shortcutPressed()
        await settleMainActor()
        controller.shortcutReleased()
        await settleMainActor()
        XCTAssertFalse(controller.isConnectionInUse)
        XCTAssertEqual(h.results, ["fine"])
        XCTAssertEqual(h.errors as? [StubError], [.finishFailed, .analyzeFailed])
    }

    // MARK: What a clip is bound to at its press

    func testEachClipIsSentWithWhatWasBoundAtItsPress() async {
        let h = Harness()
        h.bindImpl = { "account 1" }
        let controller = h.makeBoundController()

        controller.shortcutPressed()
        await settleMainActor()
        XCTAssertEqual(controller.status, .recording)
        XCTAssertEqual(h.bindCount, 1)

        // The account changes while the key is held: this clip still carries the one of its press.
        h.bindImpl = { "account 2" }
        controller.shortcutPressed() // key repeat
        controller.shortcutReleased()
        await settleMainActor()
        XCTAssertEqual(h.bindCount, 1, "bound once per press")
        XCTAssertEqual(h.analyzedTokens, ["account 1"])
        XCTAssertEqual(h.results, ["clip summary"])

        controller.shortcutPressed()
        await settleMainActor()
        controller.shortcutReleased()
        await settleMainActor()
        XCTAssertEqual(h.analyzedTokens, ["account 1", "account 2"])
        XCTAssertFalse(controller.isConnectionInUse)
    }

    func testARefusedPressCapturesNothingAndLeavesARunningAnalysisAlone() async {
        let h = Harness()
        h.bindImpl = { throw StubError.bindRefused }
        let controller = h.makeBoundController()

        // Nothing running: refused, nothing captured, nothing shown as started.
        controller.shortcutPressed()
        controller.shortcutPressed() // key repeat
        await settleMainActor()
        XCTAssertEqual(h.bindCount, 1)
        XCTAssertEqual(h.errors as? [StubError], [.bindRefused])
        XCTAssertEqual(h.startCount, 0)
        XCTAssertTrue(h.statuses.isEmpty)
        XCTAssertEqual(controller.status, .idle)
        XCTAssertFalse(controller.isConnectionInUse)
        controller.shortcutReleased()
        await settleMainActor()
        XCTAssertEqual(h.finishCount, 0)
        XCTAssertTrue(h.analyzeCalls.isEmpty)

        // A clip analyzing when the next press is refused goes on and is delivered.
        var pending: CheckedContinuation<String, Error>?
        h.analyzeImpl = { _, _, _ in
            try await withCheckedThrowingContinuation { continuation in
                pending = continuation
            }
        }
        h.bindImpl = { "account 1" }
        controller.shortcutPressed()
        await settleMainActor()
        controller.shortcutReleased()
        await settleMainActor()
        XCTAssertEqual(controller.status, .analyzing)

        h.bindImpl = { throw StubError.bindRefused }
        controller.shortcutPressed()
        await settleMainActor()
        XCTAssertEqual(h.errors as? [StubError], [.bindRefused, .bindRefused])
        XCTAssertEqual(h.startCount, 1)
        XCTAssertEqual(controller.status, .analyzing)
        XCTAssertTrue(controller.isConnectionInUse)
        controller.shortcutReleased()

        pending?.resume(returning: "first clip")
        await settleMainActor()
        XCTAssertEqual(h.results, ["first clip"])
        XCTAssertEqual(h.analyzedTokens, ["account 1"])
        XCTAssertEqual(controller.status, .idle)
        XCTAssertFalse(controller.isConnectionInUse)
    }
}
