import Foundation
import GlideCore

/// The rules and texts of a held Astra clip, apart from AppDelegate so they can be tested.
enum AstraClipPolicy {
    /// What GPT-6.3 Astra is asked. The answer is shown and read aloud, never run.
    static let prompt = """
    Opisz po polsku, co widać na ekranie i co słychać w tym klipie (to może być fragment filmu, rozmowy \
    albo aplikacji): co się dzieje, kto i co mówi, ważne napisy na ekranie. Krótko i rzeczowo, najwyżej \
    kilka zdań. To tylko opis dla użytkownika: nie pisz poleceń, kroków ani instrukcji do wykonania na komputerze. \
    Pisz zwykłym tekstem, bez Markdown (bez gwiazdek, nagłówków, list, tabel i bloków kodu), bo opis jest też \
    czytany na głos.
    """

    /// `prompt` for a clip whose sound was left out, so that it isn't described as silence. It doesn't say why, or because of what.
    static func withoutSound(_ prompt: String) -> String {
        prompt + "\n\nTen klip celowo nie ma dźwięku. Opisz tylko to, co widać, i nie pisz, że było cicho ani co mogło być słychać."
    }

    /// A clip that may no longer be sent (consent, model, Screenshots or Codex's Image input changed).
    struct Blocked: LocalizedError, Equatable {
        let message: String
        var errorDescription: String? { message }
    }

    /// Why a press of the clip shortcut is refused, as a sentence for the panel; nil when a clip may start.
    /// Checked on every press: consent, model and screenshot setting first, then whatever else is using
    /// the screen or the microphone.
    static func refusal(settingsBlocker: String?, agentBusy: Bool, voiceActive: Bool) -> String? {
        if let settingsBlocker { return settingsBlocker }
        if agentBusy { return L10n.tr("astra.refusal.agent_busy") }
        if voiceActive { return L10n.tr("astra.refusal.voice_active") }
        return nil
    }

    @MainActor
    static func checkSkillBeforeCapture(sheets: SkillSheetGuard?, isWorking: () -> Bool) async throws {
        if isWorking() { throw Blocked(message: L10n.tr("astra.refusal.agent_busy")) }
        if let sheets, !(await sheets.isGone()) { throw Blocked(message: L10n.tr("skills.file.sheet_open")) }
        try Task.checkCancellation()
        if isWorking() { throw Blocked(message: L10n.tr("astra.refusal.agent_busy")) }
    }

    /// What the bar's clip row shows while a clip is prepared, recorded or analyzed; nil when idle. A short
    /// title and one line saying how it ends, so neither has to be cut.
    static func panelStatus(_ status: AstraClipController.Status, shortcut: String, hasSound: Bool = true,
                            recordingStartedAt: Date? = nil) -> CommandBarClipStatus? {
        switch status {
        case .idle:
            return nil
        case .starting:
            return CommandBarClipStatus(stage: .preparing, title: L10n.tr("astra.status.preparing.title"),
                                        detail: L10n.tr("astra.status.preparing.detail"))
        case .recording:
            return CommandBarClipStatus(stage: .recording, title: L10n.tr(hasSound ? "astra.status.recording.title" : "astra.status.recording.title_no_sound"),
                                        detail: L10n.format("astra.status.recording.detail", shortcut),
                                        startedAt: recordingStartedAt)
        case .analyzing:
            return CommandBarClipStatus(stage: .analyzing, title: L10n.tr("astra.status.analyzing.title"),
                                        detail: L10n.tr("astra.status.analyzing.detail"))
        }
    }

    /// Whether the clip is taking the screen and sound right now (other speech would end up in it).
    static func isCapturing(_ status: AstraClipController.Status) -> Bool {
        status == .starting || status == .recording
    }

    /// The description as plain text for the panel and Speak replies: Markdown the model added anyway
    /// (emphasis, headings, list markers, code fences and backticks) is dropped, the words stay.
    static func plainText(_ description: String) -> String {
        var lines: [String] = []
        for raw in description.components(separatedBy: .newlines) {
            var line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("```") { continue }
            line = line.replacingOccurrences(of: #"^#{1,6}\s+"#, with: "", options: .regularExpression)
            line = line.replacingOccurrences(of: #"^>\s?"#, with: "", options: .regularExpression)
            line = line.replacingOccurrences(of: #"^(?:[-*+•]|\d+[.)])\s+"#, with: "", options: .regularExpression)
            line = line.replacingOccurrences(of: #"\*\*|__|`"#, with: "", options: .regularExpression)
            line = line.replacingOccurrences(of: #"(?<![\p{L}\p{N}])[*_]|[*_](?![\p{L}\p{N}])"#, with: "",
                                             options: .regularExpression)
            line = line.trimmingCharacters(in: .whitespaces)
            if !line.isEmpty { lines.append(line) }
        }
        return lines.joined(separator: " ")
    }

    /// The reply as the panel shows it.
    static func displayText(_ description: String) -> String {
        "Astra: " + plainText(description)
    }

    static func errorText(_ error: Error) -> String {
        let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        return "Astra: " + message
    }

    /// `analyze` behind a last check of the settings at the moment of sending: a clip recorded while
    /// clips were allowed is discarded if the settings have changed to block it.
    static func guardedAnalyze(settings: AppSettings,
                               analyze: @escaping AstraClipController.AnalyzeClip) -> AstraClipController.AnalyzeClip {
        { prompt, frames, audioWAV in
            if let message = await settings.astraClipBlocker { throw Blocked(message: message) }
            // Cancelled meanwhile, for example by a “No screenshots” switch: nothing is sent.
            try Task.checkCancellation()
            return try await analyze(prompt, frames, audioWAV)
        }
    }

    /// What a clip that is sent to Codex is bound to at its press (`AstraClipController.BindAnalysis`): the
    /// Codex account confirmed at that moment (`CodexMedia.accountBinding`, read from `account` without any
    /// request), passed to `analyze` with the clip, behind the settings check of `guardedAnalyze`. No confirmed
    /// account refuses the press with `Blocked` (`accountRefusal`): nothing is captured.
    static func bindAnalysis(
        settings: AppSettings,
        account: @escaping @MainActor () -> CodexAccountTracker.Snapshot = { CodexAccountTracker.shared.snapshot },
        analyze: @escaping (_ account: CodexMedia.AccountBinding, _ prompt: String, _ frames: [Data],
                            _ audioWAV: Data) async throws -> String
    ) -> AstraClipController.BindAnalysis {
        {
            let snapshot = account()
            guard let binding = CodexMedia.accountBinding(snapshot) else {
                throw Blocked(message: accountRefusal(snapshot))
            }
            return guardedAnalyze(settings: settings) { prompt, frames, audioWAV in
                try await analyze(binding, prompt, frames, audioWAV)
            }
        }
    }

    /// Why a clip can't be bound to Codex's account under `snapshot`, in the words the AI settings use for the
    /// account. A ChatGPT account Codex couldn't name may be another one: the readiness check's sentence.
    static func accountRefusal(_ snapshot: CodexAccountTracker.Snapshot) -> String {
        if snapshot.status == .chatGPT { return L10n.tr("provider.account.changed_during_check") }
        let display = snapshot.status.map { CodexAccountDisplay.status($0) } ?? .notChecked
        return display.title + ". " + display.detail
    }
}
