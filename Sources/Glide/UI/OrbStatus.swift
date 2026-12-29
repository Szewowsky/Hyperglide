import Foundation
import GlideCore

/// What the orb, its label and Stop show, read from the command bar's state. The orb has no state of its own.
struct OrbStatus: Equatable {
    /// How the last work ended. Shown for a moment only.
    enum Ending: Equatable { case done, stopped, failed }

    struct Inputs: Equatable {
        var phase: AgentPhase = .idle
        var listening = false
        /// From 0 to 1.
        var level = 0.0
        /// Words just said, not yet picked up by a task.
        var transcribing = false
        /// The card in the bar asks for a consent.
        var asksConsent = false
        /// The card in the bar asks where the voice may go (Apple Speech or Standby first-enable).
        var asksAboutVoice = false
        /// Standby presentation when no higher-priority state wins.
        var standby: OrbStandbyDisplay = .off
        /// Short transient notice near the orb (e.g. standby toggled on/off or "Too long, say it shorter").
        var transientNotice: String? = nil
        /// The card in the bar asks whether another AI should finish a rate-limited task.
        var asksHandover = false
        var clip: CommandBarClipStatus.Stage?
        var writingReply = false
        var ending: Ending?
        var remoteTask: CommandPanelModel.RemoteTask?
        var activity: String?
        var escapeArmed = false
    }

    var state: OrbState
    /// The label's words; nil at rest.
    var text: String?
    /// The sign next to the words, so the state never rests on color.
    var symbol: String
    var canStop: Bool

    static let longestLabel = 30

    @MainActor
    static func resolve(_ inputs: Inputs) -> OrbStatus {
        let standbyListening = inputs.standby == .listeningCommand
        let isListening = inputs.listening || standbyListening
        let canStop = inputs.phase.isBusy || isListening || inputs.clip != nil || inputs.asksConsent || inputs.asksAboutVoice || inputs.asksHandover
        func status(_ state: OrbState, _ text: String?, _ symbol: String) -> OrbStatus {
            OrbStatus(state: state, text: inputs.escapeArmed && canStop ? L10n.tr("bar.task_label.escape_armed") : text,
                      symbol: symbol, canStop: canStop)
        }
        if inputs.asksConsent || (inputs.phase == .confirming && !inputs.asksHandover && !inputs.asksAboutVoice) {
            return status(.asking, L10n.tr("orb.state.consent"), "questionmark.circle.fill")
        }
        if inputs.asksAboutVoice || inputs.asksHandover { return status(.asking, L10n.tr("orb.state.question"), "questionmark.circle.fill") }
        if isListening { return status(.listening(level: min(max(inputs.level, 0), 1)), L10n.tr("orb.state.listening"), "mic.fill") }
        switch inputs.clip {
        case .preparing, .recording: return status(.acting, L10n.tr("orb.state.recording"), "record.circle")
        case .analyzing: return status(.thinking, L10n.tr("orb.state.watching"), "sparkles")
        case nil: break
        }
        if inputs.phase == .paused { return status(.stopped, L10n.tr("orb.state.paused"), "pause.fill") }
        if inputs.phase.isBusy, inputs.writingReply { return status(.answering, L10n.tr("orb.state.answering"), "text.bubble.fill") }
        switch inputs.phase {
        case .starting: return status(.thinking, L10n.tr("bar.task_label.starting"), "sparkles")
        case .thinking: return status(.thinking, inputs.activity.map(shortened) ?? L10n.tr("orb.state.thinking"), "sparkles")
        case .acting: return status(.acting, inputs.activity.map(shortened) ?? L10n.tr("orb.state.acting"), "cursorarrow.rays")
        default: break
        }
        if inputs.transcribing { return status(.thinking, L10n.tr("orb.state.thinking"), "sparkles") }
        if inputs.writingReply { return status(.answering, L10n.tr("orb.state.answering"), "text.bubble.fill") }
        if inputs.ending != nil, let task = inputs.remoteTask {
            switch task.state {
            case .done: return status(.done, task.title, "checkmark")
            case .yourTurn: return status(.asking, task.title, "hand.raised.fill")
            case .interrupted: return status(.stopped, task.title, "stop.fill")
            case .error: return status(.failed, task.title, "exclamationmark.triangle.fill")
            case .running: break
            }
        }
        switch inputs.ending {
        case .done: return status(.done, L10n.tr("orb.state.done"), "checkmark")
        case .stopped: return status(.stopped, L10n.tr("orb.state.stopped"), "stop.fill")
        case .failed: return status(.failed, L10n.tr("orb.state.failed"), "exclamationmark.triangle.fill")
        case nil: break
        }
        if let notice = inputs.transientNotice, !notice.isEmpty {
            return OrbStatus(state: .idle, text: notice, symbol: inputs.standby == .watching ? "ear" : "", canStop: false)
        }
        switch inputs.standby {
        case .watching:
            return OrbStatus(state: .idle, text: L10n.tr("orb.state.standby"), symbol: "ear", canStop: false)
        case .paused:
            return OrbStatus(state: .idle, text: L10n.tr("orb.state.standby_paused"), symbol: "mic.slash.fill", canStop: false)
        case .listeningCommand:
            return status(.listening(level: min(max(inputs.level, 0), 1)), L10n.tr("orb.state.listening"), "mic.fill")
        case .off:
            return status(.idle, nil, "")
        }
    }

    static func shortened(_ text: String) -> String {
        let line = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        guard line.count > longestLabel else { return line }
        return line.prefix(longestLabel - 1).trimmingCharacters(in: .whitespaces) + "…"
    }
}

extension OrbState {
    var isListening: Bool { if case .listening = self { return true } else { return false } }

    @MainActor var spokenName: String {
        switch self {
        case .idle: return L10n.tr("orb.state.idle")
        case .listening: return L10n.tr("orb.state.listening")
        case .thinking: return L10n.tr("orb.state.thinking")
        case .acting: return L10n.tr("orb.state.acting")
        case .asking: return L10n.tr("orb.state.consent")
        case .answering: return L10n.tr("orb.state.answering")
        case .done: return L10n.tr("orb.state.done")
        case .muted: return L10n.tr("orb.menu.mic_off")
        case .failed: return L10n.tr("orb.state.failed")
        case .stopped: return L10n.tr("orb.state.stopped")
        }
    }
}
