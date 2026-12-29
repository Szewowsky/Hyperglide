import Foundation

/// The conversation of one skill run: a session of its own that starts empty and ends with the run. Nothing of it is
/// kept, and nothing said elsewhere is in it.
@MainActor
final class SkillConversation {
    enum Failure: Error, Equatable {
        case planLimit
        case failed
    }

    private let session: ClaudeSessioning
    private var isOpen = true
    private var hasStarted = false
    private var text = ""
    private var waiting: CheckedContinuation<String, Error>?

    init(_ session: ClaudeSessioning) {
        self.session = session
        session.eventHandler = { [weak self] in self?.handle($0) }
        session.terminationHandler = { [weak self] _ in self?.answer(.failure(Failure.failed)) }
    }

    /// The whole reply. Nothing in it runs before it is complete.
    func ask(_ message: String) async throws -> String {
        // An account that changed under the conversation gets nothing more of it.
        // One whose process ended is over too: a new process wouldn't know what was said.
        guard isOpen, waiting == nil, !hasStarted || session.isRunning, !session.accountMayHaveChanged else { throw Failure.failed }
        text = ""
        return try await withCheckedThrowingContinuation { continuation in
            waiting = continuation
            do {
                if !hasStarted { try session.start() }
                guard waiting != nil, isOpen, session.isRunning, !session.accountMayHaveChanged else { throw Failure.failed }
                hasStarted = true
                try session.send(text: message, imageJPEG: nil, priority: nil)
            } catch {
                answer(.failure(Failure.failed))
            }
        }
    }

    /// For good. A reply that is still being written ends as a failure, and its events reach nobody.
    func close() {
        guard isOpen else { return }
        isOpen = false
        session.eventHandler = nil
        session.terminationHandler = nil
        if waiting != nil { session.interrupt() }
        session.shutdown()
        text = ""
        answer(.failure(Failure.failed))
    }

    private func handle(_ event: ClaudeEvent) {
        guard waiting != nil else { return }
        switch event {
        case .textDelta(let delta): text += delta
        case .assistant(let whole, let synthetic):
            if text.isEmpty, !synthetic { text = whole }
        case .planLimitDetected: answer(.failure(Failure.planLimit))
        case .result(let result):
            if case .planLimit = result.errorKind { return answer(.failure(Failure.planLimit)) }
            // A reply cut off at the output limit may end in half a command.
            guard !result.isError, result.terminalReason != TurnResult.outputLimitReason, !session.accountHasChanged else {
                return answer(.failure(Failure.failed))
            }
            answer(.success(text))
        default: break
        }
    }

    private func answer(_ result: Result<String, Error>) {
        let continuation = waiting
        waiting = nil
        continuation?.resume(with: result)
    }
}
