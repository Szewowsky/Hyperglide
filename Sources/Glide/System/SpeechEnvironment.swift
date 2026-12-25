import AVFoundation
import Foundation
import GlideCore
import os
import Speech

/// What `SpeechListener` needs from macOS. Tests substitute it, so they never touch a microphone, a permission
/// prompt or the Speech framework.
@MainActor
struct SpeechEnvironment {
    /// Both ask the user if they haven't decided yet.
    var requestSpeechRecognition: () async -> SFSpeechRecognizerAuthorizationStatus
    var requestMicrophone: () async -> AVAuthorizationStatus
    /// Never asks.
    var microphoneAllowed: () -> Bool
    var openMicrophone: HeldMicrophone.Open
    /// Optional handoff hook: when standby already has an open microphone on `uid`, returns it
    /// redirected to `sink` instead of closing and reopening hardware.
    var takeRunningMicrophone: (@MainActor (_ uid: String, _ sink: SpeechAudioSink) -> (any OpenMicrophone)?)? = nil
    var makeRecognizer: (Locale) async throws -> LiveSpeechEngine
    var makeRecorder: () -> UtteranceRecorder
    var perf: PerfTrace
    /// Uptime in seconds, and waiting by the same clock (it ends early when the task is cancelled).
    var now: @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    var sleep: @MainActor (TimeInterval) async -> Void = { try? await Task.sleep(for: .seconds($0)) }

    static let live = SpeechEnvironment(
        requestSpeechRecognition: { await SystemAuthorization.requestSpeechRecognition() },
        requestMicrophone: { await SystemAuthorization.requestMicrophone() },
        microphoneAllowed: { AVCaptureDevice.authorizationStatus(for: .audio) == .authorized },
        openMicrophone: { uid, sink, stillWanted in
            try EngineMicrophone(uid: uid, sink: sink, stillWanted: stillWanted)
        },
        makeRecognizer: { try await makeAppleRecognizer(locale: $0) },
        makeRecorder: { UtteranceRecorder() },
        perf: .shared)

    /// SpeechAnalyzer when it can serve the language now (macOS 26+), else `SFSpeechRecognizer`. If
    /// SpeechAnalyzer's model for the language is missing it downloads in the background for next time;
    /// only when no `SFSpeechRecognizer` is available either does listening wait for that download.
    ///
    /// Called only for a session the user let Apple Speech hear (R6), before its first buffer. Choosing the other
    /// engine is for a language or model SpeechAnalyzer doesn't have (`make` returns nil). When SpeechAnalyzer fails
    /// to start, that error ends the attempt: `SFSpeechRecognizer` may use Apple's servers, and a failure is no reason
    /// to send the voice somewhere else.
    private static func makeAppleRecognizer(locale: Locale) async throws -> LiveSpeechEngine {
        #if compiler(>=6.2)
        if #available(macOS 26, *) {
            do {
                if let analyzer = try await AnalyzerSpeechEngine.make(locale: locale, waitForModel: false) {
                    return analyzer
                }
            } catch {
                Logger(subsystem: "app.hyperglide", category: "speech")
                    .error("SpeechAnalyzer failed to start: \(error.localizedDescription, privacy: .private)")
                throw error
            }
        }
        #endif
        do {
            return LegacySpeechEngine(recognizer: try LegacySpeechEngine.makeRecognizer(locale: locale))
        } catch {
            #if compiler(>=6.2)
            if #available(macOS 26, *),
               let analyzer = try await AnalyzerSpeechEngine.make(locale: locale, waitForModel: true) {
                return analyzer
            }
            #endif
            throw error
        }
    }
}

/// Remembers, until Glide quits, the languages SpeechAnalyzer has no transcriber for (Polish, for one), so
/// listening doesn't ask again on every start.
@MainActor
final class SpeechLocaleSupport {
    static let shared = SpeechLocaleSupport()
    private var unsupported: Set<String> = []

    /// The transcriber's locale for `locale`, from `lookUp` unless the answer is known to be none.
    func resolve(_ locale: Locale, _ lookUp: () async -> Locale?) async -> Locale? {
        guard !unsupported.contains(locale.identifier) else { return nil }
        let found = await lookUp()
        if found == nil { markUnsupported(locale) }
        return found
    }

    func markUnsupported(_ locale: Locale) { unsupported.insert(locale.identifier) }
}
