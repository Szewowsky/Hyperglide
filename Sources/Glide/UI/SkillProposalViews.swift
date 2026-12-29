import GlideCore
import SwiftUI

@MainActor
enum SkillProposalText {
    static func titleKey(_ proposal: SkillProposal) -> String {
        switch proposal.content.change {
        case .add: "skills.proposal.title.add"
        case .update: "skills.proposal.title.update"
        case .remove: "skills.proposal.title.remove"
        }
    }

    static func kind(_ proposal: SkillProposal) -> String {
        switch proposal.content.change {
        case .add: L10n.tr("skills.proposal.kind.add")
        case .update: L10n.tr("skills.proposal.kind.update")
        case .remove: L10n.tr("skills.proposal.kind.remove")
        }
    }

    static func author(_ proposal: SkillProposal) -> String {
        proposal.author.map(SkillDocument.markInvisibleCharacters) ?? L10n.tr("mcp.settings.unnamed")
    }

    static func question(of draft: SkillDraftState) -> String {
        guard let proposal = draft.proposal else { return "" }
        switch proposal.content.change {
        case .add: return L10n.format("skills.proposal.question.add", proposal.name)
        case .update: return L10n.format("skills.proposal.question.update", proposal.name, String(draft.comparison?.newRevision ?? 0))
        case .remove: return L10n.format("skills.proposal.question.remove", proposal.name, String(draft.base?.revision?.revision ?? 0))
        }
    }

    static func attemptRefused(isRemoval: Bool) -> String {
        L10n.format("bar.confirm.attempt_refused_no_return", L10n.tr(isRemoval ? "skills.remove.confirm" : "skills.proposal.save"))
    }
}

/// "To review" above the library. A row only opens the review.
struct SkillProposalList: View {
    @ObservedObject var library: SkillLibrary
    let proposals: [SkillProposal]
    @ObservedObject private var l10n = AppLocalization.shared
    @FocusState private var focus: UUID?
    @State private var hovered: UUID?

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            ForEach(proposals) { proposal in row(proposal) }
        }
        // Room for the focus ring.
        .padding(.horizontal, 3)
    }

    private func row(_ proposal: SkillProposal) -> some View {
        Button { open(proposal) } label: {
            HStack(spacing: 10) {
                Image(systemName: symbol(proposal))
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Color.uiNotice)
                    .frame(width: 28, height: 28)
                    .background(SettingsTheme.well, in: Circle())
                VStack(alignment: .leading, spacing: 2) {
                    Text(proposal.name)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(SettingsTheme.ink)
                    Text("\(SkillProposalText.kind(proposal)) • \(SkillProposalText.author(proposal))")
                        .font(.system(size: 11.5))
                        .foregroundStyle(SettingsTheme.inkSecondary)
                }
                .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(hovered == proposal.id ? SettingsTheme.rowHover : .clear, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .onHover { inside in
            if inside { hovered = proposal.id } else if hovered == proposal.id { hovered = nil }
        }
        .modifier(SkillDecisionFocus(focus: $focus, control: proposal.id) { open(proposal) })
        .onKeyPress(keys: [.return], phases: .down) { _ in
            open(proposal)
            return .handled
        }
        .onKeyPress(keys: [.upArrow, .downArrow]) { press in
            move(from: proposal, by: press.key == .upArrow ? -1 : 1)
            return .handled
        }
        .disabled(library.isBusy)
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel(l10n.format("skills.proposal.row.a11y", SkillProposalText.kind(proposal), proposal.name, SkillProposalText.author(proposal)))
        .accessibilityHint(l10n.tr("skills.proposal.row.hint"))
        .accessibilityAction { open(proposal) }
    }

    private func open(_ proposal: SkillProposal) { Task { await library.openProposal(proposal.id) } }

    private func move(from proposal: SkillProposal, by step: Int) {
        guard let index = proposals.firstIndex(where: { $0.id == proposal.id }) else { return }
        focus = proposals[max(0, min(proposals.count - 1, index + step))].id
    }

    private func symbol(_ proposal: SkillProposal) -> String {
        switch proposal.content.change {
        case .add: "plus"
        case .update: "pencil"
        case .remove: "trash"
        }
    }
}

/// Who proposes what, above the comparison.
struct SkillProposalNote: View {
    let proposal: SkillProposal
    let base: SkillEditBase?
    @ObservedObject private var l10n = AppLocalization.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(verbatim: proposal.name)
                    .font(.system(size: 14, weight: .semibold))
                Spacer(minLength: 0)
                Text(l10n.format("skills.proposal.from", SkillProposalText.author(proposal)))
                    .font(.system(size: 12, weight: .medium))
            }
            if !proposal.isAuthorConfirmed, proposal.author != nil { note("skills.proposal.name_note") }
            switch proposal.content.change {
            case .add: note("skills.proposal.note.add")
            case .update: note(text: l10n.format("skills.proposal.note.update", String(base?.attachments.count ?? 0)))
            case .remove: note("skills.proposal.note.remove")
            }
            note("skills.proposal.note.time")
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(SettingsCardBackground())
    }

    private func note(_ key: String) -> some View { note(text: l10n.tr(key)) }

    private func note(text: String) -> some View {
        Text(text).font(.system(size: 11.5)).foregroundStyle(SettingsTheme.inkSecondary)
    }
}

/// The approved local assignments, which pass to the new version only when the user says so.
struct SkillAssignmentConfirmation: View {
    @ObservedObject var library: SkillLibrary
    @ObservedObject private var l10n = AppLocalization.shared
    @FocusState private var focus: Bool?

    var body: some View {
        let assignments = library.draft?.reviewedAssignments ?? .empty
        VStack(alignment: .leading, spacing: 6) {
            Toggle(l10n.tr("skills.proposal.assignments.confirm"), isOn: Binding(
                get: { library.draft?.confirmsAssignments == true }, set: { library.draft?.confirmsAssignments = $0 }
            ))
            .toggleStyle(.checkbox)
            .font(.system(size: 13, weight: .medium))
            .modifier(SkillDecisionFocus(focus: $focus, control: true) { library.draft?.confirmsAssignments.toggle() })
            Text(l10n.format("skills.proposal.assignments.detail", list(assignments.requiredData), list(assignments.apps)))
                .font(.system(size: 11.5))
                .foregroundStyle(SettingsTheme.inkSecondary)
        }
        .disabled(library.isSaving || library.draft?.question != nil)
        .fixedSize(horizontal: false, vertical: true)
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(SettingsCardBackground())
    }

    private func list(_ values: [String]) -> String {
        values.isEmpty ? l10n.tr("skills.detail.not_specified") : SkillDocument.markInvisibleCharacters(in: values.joined(separator: ", "))
    }
}

/// Below the review: what to do with the proposal, and at the end the question.
struct SkillProposalFooter: View {
    private enum Control: Hashable { case edit, decline, close, next, back, confirm }

    @ObservedObject var library: SkillLibrary
    let draft: SkillDraftState
    let canContinue: Bool
    @ObservedObject private var l10n = AppLocalization.shared
    @FocusState private var focus: Control?

    var body: some View {
        if let question = draft.question { ask(question) } else { choices }
    }

    private var choices: some View {
        let isWaitingForAssignments = draft.needsAssignmentConfirmation && !draft.confirmsAssignments
        return VStack(alignment: .leading, spacing: 10) {
            if isWaitingForAssignments { note(l10n.tr("skills.proposal.assignments.needed")) }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    first
                    Spacer(minLength: 0)
                    second(isWaitingForAssignments)
                }
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 10) { first }
                    HStack(spacing: 10) {
                        Spacer(minLength: 0)
                        second(isWaitingForAssignments)
                    }
                }
            }
        }
        .disabled(library.isSaving)
    }

    @ViewBuilder
    private var first: some View {
        if !draft.isRemoval { button(.edit, "skills.edit.button") }
        button(.decline, "skills.proposal.decline")
    }

    @ViewBuilder
    private func second(_ isWaitingForAssignments: Bool) -> some View {
        button(.close, "skills.proposal.close").keyboardShortcut(.cancelAction)
        // No default button: the Return that opened the review must not end it.
        button(.next, "skills.proposal.next").prominentAccentButton().disabled(!canContinue || isWaitingForAssignments)
    }

    private func ask(_ question: SkillProposalQuestion) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Image(systemName: "questionmark.circle.fill")
                    .font(.system(size: 16)).foregroundStyle(Color.uiNotice).accessibilityHidden(true)
                Text(SkillProposalText.question(of: draft))
                    .font(.system(size: 15, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
            }
            note(draft.isRemoval ? l10n.format("skills.proposal.question.remove.detail", String(draft.base?.files.count ?? 0))
                 : l10n.tr("skills.proposal.question.save.detail"))
            // Its place is kept from the start, so the buttons never move.
            Text(SkillProposalText.attemptRefused(isRemoval: draft.isRemoval))
                .font(.system(size: 11.5))
                .opacity(question.isAttemptRefused ? 1 : 0)
                .accessibilityHidden(!question.isAttemptRefused)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    button(.decline, "skills.proposal.decline")
                    Spacer(minLength: 0)
                    answers
                }
                VStack(alignment: .leading, spacing: 10) {
                    button(.decline, "skills.proposal.decline")
                    HStack(spacing: 10) {
                        Spacer(minLength: 0)
                        answers
                    }
                }
            }
            .disabled(library.isSaving)
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(12)
        .background(SettingsCardBackground())
        .accessibilityElement(children: .contain)
        .accessibilityLabel(SkillProposalText.question(of: draft))
        // On the safe answer. Return approves nothing here.
        .defaultFocus($focus, .back)
        .onAppear { focus = .back }
    }

    @ViewBuilder
    private var answers: some View {
        button(.back, "skills.proposal.back").keyboardShortcut(.cancelAction)
        if library.isSaving { ProgressView().controlSize(.small) }
        Group {
            if draft.isRemoval {
                Button(l10n.tr("skills.remove.confirm"), role: .destructive) { press(.confirm) }
                    .buttonStyle(.bordered)
                    .modifier(SkillDecisionFocus(focus: $focus, control: .confirm) { press(.confirm) })
            } else {
                button(.confirm, "skills.proposal.save").prominentAccentButton()
            }
        }
        .accessibilityHint(l10n.tr("bar.confirm.continue_hint_no_return"))
    }

    private func button(_ control: Control, _ key: String) -> some View {
        Button(l10n.tr(key)) { press(control) }
            .fixedSize()
            .modifier(SkillDecisionFocus(focus: $focus, control: control) { press(control) })
    }

    private func press(_ control: Control) {
        switch control {
        case .edit: library.returnDraftToEdit()
        case .decline: library.declineProposal()
        case .close: library.cancelDraft()
        case .next: library.askAboutProposal()
        case .back: library.leaveQuestion()
        case .confirm: library.confirmProposal()
        }
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.system(size: 11.5)).foregroundStyle(SettingsTheme.inkSecondary).fixedSize(horizontal: false, vertical: true)
    }
}
