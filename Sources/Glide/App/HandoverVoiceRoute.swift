import Foundation
import GlideCore

/// Keeps what is said on the plan-limit card away from the model, local commands, the field and the history. Every utterance is
/// tied to the card that was open as it began (`HandoverVoiceGate`), so it doesn't matter how long its words take to come.
@MainActor
final class HandoverVoiceRoute {
    private var gate = HandoverVoiceGate()
    private let panel: CommandPanelController
    /// Hands words to the open card, where only a "no" counts.
    private let answerCard: (String, InputSource) -> Void

    init(panel: CommandPanelController, speech: SpeechListener, answerCard: @escaping (String, InputSource) -> Void) {
        self.panel = panel
        self.answerCard = answerCard
        speech.cardForUtterance = { [unowned self] in self.gate.stamp }
        panel.onHandoverCardChange = { [weak self, weak speech] cardID in
            self?.gate.cardChanged(to: cardID)
            speech?.handoverCardChanged()
        }
    }

    /// True when `input` ends here: the open card got it, or it was said on a card that is gone. `card` is the utterance's
    /// (`SpeechListener.deliveredCard`).
    func takes(_ input: String, source: InputSource, card: HandoverVoiceGate.Stamp?) -> Bool {
        let decision: HandoverVoiceGate.Decision
        if source == .voice, let card {
            decision = gate.decision(for: card)
        } else {
            decision = panel.hasPendingHandover ? .forwardToCard : .normal
        }
        guard decision != .normal else { return false }
        panel.clearVoiceTranscribing()
        if source == .voice { panel.setLiveTranscript(nil) }
        let words = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if decision == .forwardToCard, !words.isEmpty { answerCard(words, source) }
        return true
    }
}
