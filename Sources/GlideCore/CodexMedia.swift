import Foundation

/// Describes a recorded clip (its frames and its sound) with GPT-6.3 Astra through the local Codex CLI and
/// the user's ChatGPT sign-in. Description only: the reply is plain text for the user, never commands, and
/// Codex runs with every tool switched off (see `CodexAppServer`). Separate from the agent session: no
/// history, nothing kept after the call.
public enum CodexMedia {
    /// The model that reads images and audio together.
    public static let model = "gpt-6.3-astra"
    /// At most this many frames per clip.
    public static let maxFrames = 120
    /// At most this many bytes of frames and audio together (they travel base64-encoded in one message).
    public static let maxTotalBytes = 48 * 1024 * 1024

    static let instructions = """
    You analyze a short recording of a Mac screen for the user: JPEG frames in time order and the clip's audio. \
    Describe what happens on screen and what is said, factually and concisely, answering the user's request. \
    This is description only: never write commands or instructions for a computer, never claim to take any \
    action, and never use tools.
    """

    /// Sends `prompt`, the `frames` (JPEG, in order) and `audioWAV` (a WAV file; empty for none) to
    /// GPT-6.3 Astra and returns its description.
    ///
    /// Throws `CodexFailure`: `.invalidMedia` (no media, a frame that isn't a JPEG, audio that isn't a
    /// WAV, too many frames or bytes), `.notInstalled` / `.notSignedIn` (Codex CLI missing or signed out),
    /// `.timedOut` (no progress for 90 s or 5 min in all), `.emptyReply`, or another failure of the turn.
    /// Cancelling the calling task stops the model and ends the Codex process.
    public static func analyze(prompt: String, frames: [Data], audioWAV: Data) async throws -> String {
        try await analyze(prompt: prompt, frames: frames, audioWAV: audioWAV, effort: defaultEffort)
    }

    /// The level clips are described with unless the caller passes one.
    public static let defaultEffort = "low"

    /// As `analyze(prompt:frames:audioWAV:)`, with Astra's reasoning level (`low`, `medium`, … as the Codex
    /// catalog lists them for the model); empty or blank = `defaultEffort`.
    public static func analyze(prompt: String, frames: [Data], audioWAV: Data, effort: String) async throws -> String {
        try await analyze(prompt: prompt, frames: frames, audioWAV: audioWAV, effort: effort, launcher: CodexTransport.launcher)
    }

    // MARK: The account a clip belongs to

    /// The Codex account a clip was started under (`accountBinding`): it is sent to that account only, and its
    /// description is returned only while that account is still the confirmed one. No account data, only the
    /// tracker's revision.
    public struct AccountBinding: Sendable, Equatable {
        public let revision: UInt64
    }

    /// The account a clip may be bound to under `snapshot`, without any request: nil unless `account/read`
    /// confirmed a ChatGPT account and Codex said whose it is (the first one read, the same or another known
    /// one). Not read yet, signed out, another kind of account, an account that ended or one Codex couldn't
    /// name: nil.
    public static func accountBinding(_ snapshot: CodexAccountTracker.Snapshot) -> AccountBinding? {
        guard snapshot.status == .chatGPT, snapshot.accountRevision > 0 else { return nil }
        switch snapshot.continuity {
        case .first, .same, .changed: return AccountBinding(revision: snapshot.accountRevision)
        case .notRead, .uncertain: return nil
        }
    }

    /// `accountBinding` for the shared tracker now. Read at the moment a clip starts.
    public static func currentAccountBinding() -> AccountBinding? {
        accountBinding(CodexAccountTracker.shared.snapshot)
    }

    /// As `analyze(prompt:frames:audioWAV:effort:)`, for a clip bound to `account` when it started. Fails with
    /// `accountChanged` before anything is sent when Codex is (or turns out to be) signed in with another
    /// account, none, or one it can't confirm; with `accountChangedDuringTurn` when that is learned while
    /// the clip was out: its description is never returned.
    public static func analyze(prompt: String, frames: [Data], audioWAV: Data, effort: String,
                               account: AccountBinding) async throws -> String {
        try await analyze(prompt: prompt, frames: frames, audioWAV: audioWAV, effort: effort, account: account,
                          launcher: CodexTransport.launcher)
    }

    static func analyze(prompt: String, frames: [Data], audioWAV: Data, effort: String = defaultEffort,
                        account: AccountBinding? = nil,
                        launcher: CodexLauncher, tracker: CodexAccountTracker = .shared,
                        idleTimeout: Duration = .seconds(90), totalTimeout: Duration = .seconds(300)) async throws -> String {
        let level = effort.trimmingCharacters(in: .whitespacesAndNewlines)
        let request = CodexTurnRequest(model: model, baseInstructions: instructions,
                                       input: try input(prompt: prompt, frames: frames, audioWAV: audioWAV),
                                       effort: level.isEmpty ? defaultEffort : level,
                                       idleTimeout: idleTimeout, totalTimeout: totalTimeout,
                                       // Checked by the transport before `thread/start` and again before `turn/start`.
                                       expectedAccountRevision: account?.revision)
        // An account that already changed since the clip started gets no process at all.
        if let account, accountBinding(tracker.snapshot) != account { throw CodexFailure.accountChanged }
        var reply = ""
        // Nothing takes over an analysis, so its failure doesn't wait for the date the plan resets.
        try await CodexTransport.runTurn(request, launcher: launcher, tracker: tracker, readsPlanLimitReset: false) { event in
            if case let .text(text) = event { reply += text }
        }
        // A description that comes back after the account changed, ended or became uncertain belongs to nobody.
        if let account, accountBinding(tracker.snapshot) != account { throw CodexFailure.accountChangedDuringTurn }
        let trimmed = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw CodexFailure.emptyReply }
        return trimmed
    }

    /// The turn's input: the request, then each frame after a "Frame i of n" label, then the audio.
    static func input(prompt: String, frames: [Data], audioWAV: Data) throws -> [CodexInput] {
        guard !frames.isEmpty || !audioWAV.isEmpty else { throw CodexFailure.invalidMedia("no frames and no audio") }
        guard frames.count <= maxFrames else { throw CodexFailure.invalidMedia("more than \(maxFrames) frames") }
        for (index, frame) in frames.enumerated() where !isJPEG(frame) {
            throw CodexFailure.invalidMedia("frame \(index + 1) isn't a JPEG image")
        }
        if !audioWAV.isEmpty, !isWAV(audioWAV) { throw CodexFailure.invalidMedia("the audio isn't a WAV file") }
        let total = frames.reduce(audioWAV.count) { $0 + $1.count }
        guard total <= maxTotalBytes else { throw CodexFailure.invalidMedia("the clip is larger than \(maxTotalBytes / 1024 / 1024) MB") }

        let request = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        var contents: [String] = []
        if !frames.isEmpty { contents.append("\(frames.count) frame\(frames.count == 1 ? "" : "s") in time order") }
        if !audioWAV.isEmpty { contents.append("the clip's audio") }
        var input: [CodexInput] = [.text((request.isEmpty ? "Describe this clip." : request)
                                         + "\n\nAttached: " + contents.joined(separator: ", then ") + ".")]
        for (index, frame) in frames.enumerated() {
            input.append(.text("Frame \(index + 1) of \(frames.count)"))
            input.append(.jpeg(frame))
        }
        if !audioWAV.isEmpty { input.append(.wav(audioWAV)) }
        return input
    }

    /// Starts with the JPEG SOI marker and a marker byte (FF D8 FF).
    static func isJPEG(_ data: Data) -> Bool {
        data.count > 3 && data.prefix(3).elementsEqual([0xFF, 0xD8, 0xFF])
    }

    /// A RIFF container of type WAVE.
    static func isWAV(_ data: Data) -> Bool {
        data.count > 12 && data.prefix(4).elementsEqual(Array("RIFF".utf8))
            && data.dropFirst(8).prefix(4).elementsEqual(Array("WAVE".utf8))
    }
}
