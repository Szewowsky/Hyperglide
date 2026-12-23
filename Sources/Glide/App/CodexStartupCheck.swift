import Combine
import Foundation
import GlideCore

/// Reads the account of the Codex model the user activated earlier, by itself after every launch, so the first command
/// just works. The check is the quick choice of that very model (`AppSettings.requestModelSelection`): free, no token
/// renewal, nothing sent to a model, one at a time, cancellable from the bar, ended by any newer choice.
///
/// A check that learned nothing (no network yet, a program that didn't start, a time limit) is repeated after each of
/// `retryDelays`, then only when the bar opens or a command needs it. An answer about the account, or that Codex is
/// missing, ends it (`ModelStartGate.hasUnreadCodexAccount`). The user's Cancel ends the attempts made by themselves: Esc
/// right after launch often only closes the bar, so the next opening or command still checks. Opens nothing; in memory
/// only.
@MainActor
final class CodexStartupCheck {
    /// Wi-Fi often comes up well after the apps that start with the Mac.
    static let retryDelays: [Duration] = [.seconds(5), .seconds(15), .seconds(45), .seconds(120)]

    private let settings: AppSettings
    private let keys: APIKeyStore
    private let gate: ModelStartGate
    private let accountPanelIsBusy: @MainActor () -> Bool
    private let sleep: @MainActor (Duration) async throws -> Void
    /// A check ended and the active Codex still has no confirmed account: why, localized.
    private let onProblem: @MainActor (String) -> Void

    private var delays = retryDelays[...]
    private var retry: Task<Void, Never>?
    /// `AppSettings.modelSelectionGeneration` of the check started here, while it runs.
    private var ownGeneration: UInt64?
    /// Ended here (`giveWay`, `stop`), not by the user or a newer choice.
    private var isEndingOwn = false
    /// The app quits.
    private var isOver = false
    private var panelRuns: AnyCancellable?

    init(settings: AppSettings, keys: APIKeyStore, gate: ModelStartGate,
         accountPanelIsBusy: @escaping @MainActor () -> Bool = { CodexAccountStatusModel.runsUnderWay > 0 },
         sleep: @escaping @MainActor (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
         onProblem: @escaping @MainActor (String) -> Void) {
        self.settings = settings
        self.keys = keys
        self.gate = gate
        self.accountPanelIsBusy = accountPanelIsBusy
        self.sleep = sleep
        self.onProblem = onProblem
        // Posted on the main actor, received at once: this check's process ends before the panel's own one starts.
        panelRuns = NotificationCenter.default.publisher(for: CodexAccountStatusModel.willRun)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.giveWay() } }
    }

    /// Checks now if the account is still unread: at launch, when the bar opens, for a command that needs it. Not
    /// during work, another check, or a check or sign-in in an account panel. Returns whether a check started.
    @discardableResult
    func checkIfNeeded() -> Bool {
        guard !isOver, gate.hasUnreadCodexAccount(settings: settings), settings.checkingModelID == nil,
              settings.activationBusyProblem() == nil, !accountPanelIsBusy() else { return false }
        retry?.cancel()
        retry = nil
        settings.requestModelSelection(settings.model, keys: keys, onCancel: { [weak self] in self?.cancelled() },
                                       completion: { [weak self] in self?.finished($0) })
        if settings.checkingModelID != nil { ownGeneration = settings.modelSelectionGeneration }
        return true
    }

    /// The app quits: no retry, and the process of a check under way ends with it.
    func stop() {
        isOver = true
        panelRuns = nil
        retry?.cancel()
        retry = nil
        endOwnCheck()
    }

    private func finished(_ problem: String?) {
        ownGeneration = nil
        guard let problem else { return }
        scheduleRetry()
        // Another request may have confirmed the account meanwhile, or another model was activated.
        if gate.lacksCodexAccount(settings: settings), settings.activationBusyProblem() == nil { onProblem(problem) }
    }

    /// The check ended without an answer: by the user, or for a newer choice, which is under way one turn later.
    private func cancelled() {
        ownGeneration = nil
        guard !isEndingOwn else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            if self.settings.checkingModelID == nil { self.delays = [] } else { self.scheduleRetry() }
        }
    }

    /// An account panel starts its own check or sign-in: that one answers. If it learns nothing, a retry follows.
    private func giveWay() {
        guard endOwnCheck() else { return }
        scheduleRetry()
    }

    /// Never ends a choice made elsewhere.
    @discardableResult
    private func endOwnCheck() -> Bool {
        guard let ownGeneration, settings.checkingModelID != nil,
              settings.modelSelectionGeneration == ownGeneration else { return false }
        isEndingOwn = true
        settings.cancelModelSelection()
        isEndingOwn = false
        return true
    }

    private func scheduleRetry() {
        guard !isOver, retry == nil, gate.hasUnreadCodexAccount(settings: settings),
              let delay = delays.popFirst() else { return }
        retry = Task { @MainActor [weak self, sleep] in
            do { try await sleep(delay) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.retry = nil
            // Something else is under way: the next delay.
            if !self.checkIfNeeded() { self.scheduleRetry() }
        }
    }
}
