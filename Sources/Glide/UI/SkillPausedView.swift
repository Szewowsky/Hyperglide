import GlideCore
import SwiftUI

extension SkillReviewText {
    /// Why a skill waits. The user's words are not in it, so `spoken` may be announced.
    static func interrupted(_ cause: SkillInterruption.Cause) -> (title: String, detail: String, spoken: String) {
        let title = L10n.tr("skills.run.paused")
        let detail = L10n.tr(cause == .takeover ? "skills.run.paused.takeover" : "skills.run.paused.command")
        return (title, detail, "\(title). \(detail)")
    }
}

/// The user's decision after an interruption, in place of the other buttons. Return and time choose nothing.
struct SkillPausedView: View {
    enum Control: Hashable { case stop, change, resume, newTask }

    @ObservedObject var model: SkillReviewModel
    let interruption: SkillInterruption
    let margin: CGFloat
    @ObservedObject private var l10n = AppLocalization.shared
    @FocusState private var focus: Control?

    private var words: String? {
        if case .command(let words, _) = interruption.cause { return words }
        return nil
    }

    private var notice: String? {
        switch model.startNotice {
        case .busy: return l10n.tr("skills.run.paused.busy")
        case .sheetOpen: return l10n.tr("skills.file.sheet_open")
        case .changed, .expired, nil: return nil
        }
    }

    var body: some View {
        let why = SkillReviewText.interrupted(interruption.cause)
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Image(systemName: "pause.fill").font(.system(size: 16)).foregroundStyle(Color.uiNotice).accessibilityHidden(true)
                Text(why.title).font(.system(size: 15, weight: .semibold)).accessibilityAddTraits(.isHeader)
            }
            Text(why.detail).font(.system(size: 13)).fixedSize(horizontal: false, vertical: true)
            if let words {
                VStack(alignment: .leading, spacing: 4) {
                    Text(l10n.tr("skills.run.paused.words"))
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(SettingsTheme.inkSecondary)
                    ScrollView {
                        Text(SkillDocument.markInvisibleCharacters(in: words))
                            .font(.system(size: 13))
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(height: 52)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(l10n.tr("skills.run.paused.words"))
                .accessibilityValue(SkillDocument.markInvisibleCharacters(in: words))
            }
            // Its place is kept from the start, so the buttons never move.
            Text(notice ?? l10n.tr("skills.run.paused.refused"))
                .font(.system(size: 11.5))
                .fixedSize(horizontal: false, vertical: true)
                .opacity(model.isAttemptRefused || notice != nil ? 1 : 0)
                .accessibilityHidden(!model.isAttemptRefused && notice == nil)
            // The mouse may have been heading for Stop when its movement paused the skill.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) { goingOn; ending }.fixedSize()
                VStack(alignment: .trailing, spacing: 10) {
                    HStack(spacing: 10) { goingOn }
                    HStack(spacing: 10) { ending }
                }
                .fixedSize()
                VStack(alignment: .trailing, spacing: 10) { goingOn; ending }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
            .tint(Color.uiSoft)
        }
        .padding(.horizontal, margin)
        .padding(.vertical, 12)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(why.title)
        .defaultFocus($focus, .stop)
        .onAppear { focus = .stop }
    }

    @ViewBuilder
    private var ending: some View {
        button(.change) { Button(l10n.tr("skills.run.change")) { press(.change) } }
        button(.stop) {
            Button(l10n.tr("bar.stop.button")) { press(.stop) }
                .keyboardShortcut(.cancelAction)
                .accessibilityLabel(l10n.tr("bar.stop.a11y"))
        }
    }

    @ViewBuilder
    private var goingOn: some View {
        button(.resume) {
            Button(l10n.tr("skills.run.continue")) { press(.resume) }
                .accessibilityHint(l10n.tr(words == nil ? "skills.run.continue.takeover_hint" : "skills.run.continue.hint"))
        }
        .disabled(!model.isSettled)
        if words != nil {
            button(.newTask) { Button(l10n.tr("skills.run.new_task")) { press(.newTask) } }
                .disabled(!model.isSettled)
        }
    }

    private func button<Content: View>(_ control: Control, @ViewBuilder _ content: () -> Content) -> some View {
        content().modifier(SkillDecisionFocus(focus: $focus, control: control) { press(control) })
    }

    private func press(_ control: Control) {
        switch control {
        case .stop: model.stopRun()
        case .change: model.changeData()
        case .resume: model.continueUnchanged()
        case .newTask: model.startNewTask()
        }
    }
}
