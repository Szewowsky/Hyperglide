import GlideCore
import SwiftUI

extension SkillReviewText {
    /// How a run ended. No value or name from the window is in it, so `spoken` may be announced.
    /// `isDamaged`: the form may hold a picture that changed. Then nothing here may say that it is time to save.
    static func ended(_ ending: SkillRun.Ending, of run: SkillRun,
                      isDamaged: Bool = false) -> (symbol: String, tone: Color, title: String, detail: String, spoken: String) {
        let mayHaveFile = run.file?.needsCopy == true
        // "Fill in the fields" only while there is one left with a value for it.
        let isFilled = !run.fields.isEmpty && !remaining(in: run, ending).contains { $0.after != nil }
        let sheetNote = run.file == .opening ? " " + L10n.tr("skills.run.end.sheet_may_be_open") : ""
        let detail: String
        switch ending {
        case .lastStep where isDamaged, .fileChosen where isDamaged, .notConfirmed where isDamaged && mayHaveFile:
            detail = L10n.tr("skills.file.damaged")
        case .lastStep: detail = L10n.tr(isFilled ? "skills.run.end.last_step.filled" : "skills.run.end.last_step")
        case .refused(let refusal): detail = self.refusal(refusal)
        case .windowLost: detail = L10n.tr("skills.run.end.window_lost")
        case .windowChanged:
            let touched = run.fields.map(\.role) + (mayHaveFile ? [.thumbnail] : [])
            detail = touched.isEmpty ? L10n.tr("skills.run.end.window_changed")
                : L10n.format("skills.run.end.window_changed.fields", touched.map(role).joined(separator: ", "))
        case .notConfirmed:
            if mayHaveFile {
                detail = L10n.tr(run.file == .tried ? "skills.run.end.file_tried" : "skills.run.end.file_not_confirmed")
            } else {
                detail = run.fields.last { !$0.isConfirmed }.map { L10n.format("skills.run.end.not_confirmed.field", role($0.role)) }
                    ?? L10n.tr("skills.run.end.not_confirmed")
            }
        case .fileChosen: detail = L10n.tr(isFilled ? "skills.run.end.file_chosen.filled" : "skills.run.end.file_chosen")
        case .fileUnavailable: detail = L10n.tr("skills.run.end.file_unavailable")
        case .fileChanged: detail = L10n.tr(mayHaveFile ? "skills.file.damaged" : "skills.run.end.file_changed")
        case .sheetUnknown: detail = L10n.tr("skills.run.end.sheet_unknown")
        case .materialChanged: detail = L10n.tr("skills.run.end.material_changed") + sheetNote
        case .skillChanged: detail = L10n.tr("skills.run.end.skill_changed") + sheetNote
        case .recipientChanged: detail = L10n.tr("skills.run.end.recipient")
        case .modelLimit: detail = L10n.tr("skills.run.end.model_limit")
        case .modelFailed: detail = L10n.tr("skills.run.end.model_failed")
        case .tooLong: detail = L10n.tr("skills.run.end.too_long")
        case .stopped: detail = L10n.tr(run.hasActed ? "skills.run.end.stopped" : "skills.run.end.stopped_before")
        }
        let title = L10n.tr(ending == .stopped ? "skills.run.stopped" : "skills.run.your_turn")
        return (ending == .stopped ? "stop.fill" : "person.fill", ending == .stopped ? SettingsTheme.ink : .uiNotice, title, detail,
                "\(title). \(detail)")
    }

    /// What the user still has to do: their own steps and, once a run is over, the values it didn't get into their fields and
    /// a picture that no form got. One that a form got has its own note.
    static func remaining(in run: SkillRun, _ ending: SkillRun.Ending?) -> [SkillReviewPlan.Step] {
        let unfilled = ending == nil ? [] : run.unfilled
        return run.plan.steps.filter { step in
            if step.reason == .givesFile { return ending != nil && run.file?.needsCopy != true }
            return step.owner == .user && step.reason != .unchanged || unfilled.contains(step)
        }
    }

    private static func refusal(_ refusal: SkillRunRefusal) -> String {
        switch refusal {
        case .unknownControl: return L10n.tr("skills.run.refused.control")
        case .unknownValue: return L10n.tr("skills.run.refused.value")
        case .unknownMaterial: return L10n.tr("skills.run.refused.material")
        case .valuesFirst: return L10n.tr("skills.run.refused.values_first")
        case .coordinates: return L10n.tr("skills.run.refused.coordinates")
        case .keys: return L10n.tr("skills.run.refused.keys")
        case .clipboard: return L10n.tr("skills.run.refused.clipboard")
        case .address: return L10n.tr("skills.run.refused.address")
        case .app: return L10n.tr("skills.run.refused.app")
        case .typing: return L10n.tr("skills.run.refused.typing")
        case .question, .unreadable: return L10n.tr("skills.run.refused.unreadable")
        }
    }
}

/// The question before a start, in place of the buttons of the review, so the steps stay readable above it.
struct SkillStartQuestionView: View {
    enum Control: Hashable { case cancel, start }

    @ObservedObject var model: SkillReviewModel
    let plan: SkillReviewPlan
    let margin: CGFloat
    @ObservedObject private var l10n = AppLocalization.shared
    @FocusState private var focus: Control?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Image(systemName: "questionmark.circle.fill").font(.system(size: 16)).foregroundStyle(Color.uiNotice).accessibilityHidden(true)
                Text(l10n.tr("skills.run.question"))
                    .font(.system(size: 15, weight: .semibold))
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
            }
            // A long name must not push the buttons out of a small window.
            ViewThatFits(in: .vertical) {
                details
                ScrollView { details }
            }
            Text(l10n.format("bar.confirm.scope_note", String(Int(CommandPanelController.confirmTimeout))))
                .font(.system(size: 11.5))
                .foregroundStyle(SettingsTheme.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(alignment: .center, spacing: 10) {
                if model.question?.isOnBar == true {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(l10n.tr("skills.start_card.waiting_on_bar"))
                            .font(.system(size: 12.5))
                            .foregroundStyle(SettingsTheme.inkSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    button(.cancel) { Button(l10n.tr("bar.confirm.cancel")) { press(.cancel) }.keyboardShortcut(.cancelAction) }
                } else {
                    // Its place is kept from the start, so the buttons never move.
                    Text(l10n.format("bar.confirm.attempt_refused_no_return", l10n.tr("skills.run.start")))
                        .font(.system(size: 11.5))
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .opacity(model.isAttemptRefused ? 1 : 0)
                        .accessibilityHidden(!model.isAttemptRefused)
                    button(.cancel) { Button(l10n.tr("bar.confirm.cancel")) { press(.cancel) }.keyboardShortcut(.cancelAction) }
                    button(.start) {
                        Button(l10n.tr("skills.run.start")) { press(.start) }
                            .prominentAccentButton()
                            .accessibilityHint(l10n.tr("bar.confirm.continue_hint_no_return"))
                    }
                }
            }
            .tint(Color.uiSoft)
        }
        .padding(.horizontal, margin)
        .padding(.vertical, 14)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(l10n.tr("skills.run.question"))
        // On the safe answer. Return approves nothing here.
        .defaultFocus($focus, .cancel)
        .onAppear { focus = .cancel }
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 8) {
            let presses = plan.navigation.map(\.name) + (plan.attachment == nil ? [] : [SkillReviewText.role(.thumbnail)])
            if !presses.isEmpty {
                text(l10n.format("skills.run.question.presses", presses.map {
                    l10n.format("skills.run.question.quoted", SkillDocument.markInvisibleCharacters(in: $0))
                }.joined(separator: ", ")))
            }
            if !plan.materials.isEmpty {
                text(l10n.format("skills.run.question.fills", plan.materials.map { SkillReviewText.role($0.role) }.joined(separator: ", ")))
            }
            if let record = plan.attachment { file(record) }
            text(l10n.format("skills.run.question.recipient", "\(plan.recipient.provider), \(plan.recipient.model)"))
            text(l10n.tr(plan.materials.isEmpty ? "skills.run.question.never" : "skills.run.question.never.fills"))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// The very picture, and the one film, channel and page it may go to.
    private func file(_ record: SkillImageRecord) -> some View {
        HStack(alignment: .top, spacing: 10) {
            if let image = model.image, image.record == record {
                SkillImageView(image: image.image, name: SkillReviewText.role(.thumbnail), height: 54).frame(width: 96)
            }
            VStack(alignment: .leading, spacing: 4) {
                text(l10n.format("skills.run.question.file", SkillReviewText.describe(record),
                                 SkillDocument.markInvisibleCharacters(in: plan.target.film ?? l10n.tr("skills.review.not_seen")),
                                 SkillDocument.markInvisibleCharacters(in: plan.target.channel ?? l10n.tr("skills.review.not_seen")),
                                 SkillDocument.markInvisibleCharacters(in: plan.target.source?.display ?? plan.appName)))
                text(l10n.tr("skills.run.question.file_private"))
            }
        }
    }

    private func press(_ control: Control) {
        switch control {
        case .cancel: model.declineStart()
        case .start: model.approveStart()
        }
    }

    private func button<Content: View>(_ control: Control, @ViewBuilder _ content: () -> Content) -> some View {
        content().modifier(SkillDecisionFocus(focus: $focus, control: control) { press(control) })
    }

    private func text(_ text: String) -> some View {
        Text(text).font(.system(size: 13)).fixedSize(horizontal: false, vertical: true)
    }
}

/// Tab and Space work whatever the keyboard settings of the Mac are.
struct SkillDecisionFocus<Control: Hashable>: ViewModifier {
    let focus: FocusState<Control?>.Binding
    let control: Control
    let press: () -> Void

    func body(content: Content) -> some View {
        content
            .focusable()
            .focused(focus, equals: control)
            .focusEffectDisabled()
            .onKeyPress(keys: [.space], phases: .down) { _ in
                press()
                return .handled
            }
            .overlay {
                if focus.wrappedValue == control {
                    RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.white.opacity(0.9), lineWidth: 2)
                        .padding(-3)
                        .accessibilityHidden(true)
                }
            }
    }
}

/// A run and its result, in the private window of the review.
struct SkillRunView: View {
    @ObservedObject var model: SkillReviewModel
    let controller: SkillReviewWindow
    @ObservedObject var run: SkillRun
    let margin: CGFloat
    @ObservedObject private var l10n = AppLocalization.shared

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if model.interruption == nil { state }
                    if model.keepsCopies { section(SkillReviewText.role(.thumbnail)) { card { SkillKeptCopyNote(model: model) } } }
                    if !run.fields.isEmpty { fields }
                    if !run.moves.isEmpty { done }
                    yours
                }
                .padding(.horizontal, margin)
                .padding(.vertical, 4)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Rectangle().fill(SettingsTheme.hairline).frame(height: 1)
            if let interruption = model.interruption {
                SkillPausedView(model: model, interruption: interruption, margin: margin)
            } else {
                buttons
            }
        }
    }

    private var buttons: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) { Spacer(minLength: 0); buttonRow }
            VStack(alignment: .trailing, spacing: 8) { buttonRow }.frame(maxWidth: .infinity, alignment: .trailing)
        }
        .tint(Color.uiSoft)
        .padding(.horizontal, margin)
        .padding(.vertical, 12)
    }

    @ViewBuilder
    private var buttonRow: some View {
        if run.ending == nil {
            Button(l10n.tr("bar.stop.button")) { model.stopRun() }
                .keyboardShortcut(.cancelAction)
                .accessibilityLabel(l10n.tr("bar.stop.a11y"))
        } else {
            if model.successor != nil {
                Button(l10n.tr("skills.run.successor.review")) { model.reviewWithSuccessor() }
            }
            Button(l10n.tr("skills.run.review_again")) { model.reviewAgain() }
            // Asks first while a form may still need the copy of the picture.
            Button(l10n.tr("skills.run.finish")) { controller.requestClose() }
                .prominentAccentButton()
                .keyboardShortcut(.cancelAction)
        }
    }

    private var state: some View {
        card {
            if let ending = run.ending {
                let end = SkillReviewText.ended(ending, of: run, isDamaged: model.isDamaged(run.plan))
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Image(systemName: end.symbol).font(.system(size: 16)).foregroundStyle(end.tone).accessibilityHidden(true)
                    Text(end.title).font(.system(size: 15, weight: .semibold)).accessibilityAddTraits(.isHeader)
                }
                line(end.detail)
                if model.startNotice == .busy { line(l10n.tr("skills.run.not_started.busy")) }
                if let next = model.successor {
                    line(l10n.format("skills.run.successor", "\(next.provider), \(next.model)"))
                }
                note(l10n.tr(run.fields.isEmpty ? "skills.run.end.nothing_saved" : "skills.run.end.typed"))
            } else {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text(l10n.tr("skills.run.working")).font(.system(size: 15, weight: .semibold)).accessibilityAddTraits(.isHeader)
                }
                switch run.state {
                case .moving(let way): line(l10n.format("skills.run.moving", SkillDocument.markInvisibleCharacters(in: way.name)))
                case .filling(let role): line(l10n.format("skills.run.filling", SkillReviewText.role(role)))
                case .givingFile: line(l10n.tr("skills.run.giving_file"))
                default: line(l10n.tr(run.isPaused ? "skills.run.checking_again" : "skills.run.thinking"))
                }
                note(l10n.tr("skills.run.how_to_stop"))
            }
        }
    }

    /// The fields of this run, by what was read in them after the last edit.
    private var fields: some View {
        section(l10n.tr("skills.run.fields")) {
            card {
                ForEach(run.fields, id: \.role) { field in
                    let name = SkillReviewText.role(field.role)
                    let isOpen = !field.isDone && run.ending == nil && !run.isPaused
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Image(systemName: field.isDone ? "checkmark.circle.fill" : isOpen ? "cursorarrow.rays" : "exclamationmark.triangle.fill")
                                .foregroundStyle(field.isDone ? .green : isOpen ? Color.uiSoft : Color.uiNotice)
                                .accessibilityHidden(true)
                            line(l10n.format(field.isDone ? "skills.run.field.done" : isOpen ? "skills.run.filling"
                                : field.isConfirmed ? "skills.run.field.partly" : "skills.run.field.unknown", name))
                        }
                        // What to go back to, when the change isn't whole.
                        let before = field.isDone || isOpen ? nil : run.plan.steps.first { $0.subject == .field(field.role) }?.now
                        if before != field.seen { reading("skills.run.field.seen", field.seen) }
                        if let before { reading("skills.run.field.before", before) }
                    }
                    .accessibilityElement(children: .combine)
                }
            }
        }
    }

    private var done: some View {
        section(l10n.tr("skills.run.done")) {
            card {
                ForEach(Array(run.moves.enumerated()), id: \.offset) { _, move in
                    let name = SkillDocument.markInvisibleCharacters(in: move.navigation.name)
                    // While it is being pressed it is neither done nor in doubt.
                    let isOpen = !move.isConfirmed && run.ending == nil && !run.isPaused
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: move.isConfirmed ? "checkmark.circle.fill" : isOpen ? "cursorarrow.rays" : "exclamationmark.triangle.fill")
                            .foregroundStyle(move.isConfirmed ? .green : isOpen ? Color.uiSoft : Color.uiNotice)
                            .accessibilityHidden(true)
                        line(l10n.format(move.isConfirmed || isOpen ? "skills.run.move.done" : "skills.run.move.unknown", name))
                    }
                    .accessibilityElement(children: .combine)
                }
            }
        }
    }

    /// What is left, with the values to type.
    private var yours: some View {
        section(l10n.tr("skills.run.yours")) {
            ForEach(Array(SkillReviewText.remaining(in: run, run.ending).enumerated()), id: \.offset) { index, step in
                card {
                    Text("\(index + 1). \(SkillReviewText.name(of: step))")
                        .font(.system(size: 13, weight: .semibold))
                        .fixedSize(horizontal: false, vertical: true)
                    if let value = Self.text(step.after) {
                        Text(value).font(.system(size: 13)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    }
                    if let reason = step.reason { note(SkillReviewText.reason(reason == .givesFile ? .pickFile : reason, isDamaged: model.isDamaged(run.plan))) }
                    if step.owner == .hyperglide, step.reason != .givesFile {
                        // After a changed entry this value may be the old one.
                        note(l10n.tr(run.ending == .materialChanged ? "skills.run.unfilled.material" : "skills.run.unfilled"))
                    }
                }
                .accessibilityElement(children: .combine)
            }
        }
    }

    @ViewBuilder
    private func reading(_ key: String, _ shown: SkillReviewPlan.Shown) -> some View {
        if let value = Self.text(shown) { note(l10n.format(key, value.isEmpty ? l10n.tr("skills.review.value.empty") : value)) }
    }

    private static func text(_ shown: SkillReviewPlan.Shown?) -> String? {
        switch shown {
        case .text(let text): return SkillDocument.markInvisibleCharacters(in: text)
        case .tags(let tags): return tags.map(SkillDocument.markInvisibleCharacters).joined(separator: ", ")
        case .image(let record): return SkillReviewText.describe(record)
        case .unknown, nil: return nil
        }
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.system(size: 13, weight: .semibold)).accessibilityAddTraits(.isHeader)
            content()
        }
    }

    private func card<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8, content: content)
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(SettingsCardBackground())
    }

    private func line(_ text: String) -> some View {
        Text(text).font(.system(size: 13)).fixedSize(horizontal: false, vertical: true)
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.system(size: 11.5)).foregroundStyle(SettingsTheme.inkSecondary).fixedSize(horizontal: false, vertical: true)
    }
}

/// What the user has to know as long as a form may still need the copy of the picture. It never says that the page has read
/// the file, because nobody can see that.
struct SkillKeptCopyNote: View {
    @ObservedObject var model: SkillReviewModel
    @ObservedObject private var l10n = AppLocalization.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(model.keptForms) { form in
                VStack(alignment: .leading, spacing: 8) {
                    if model.keptForms.count > 1 {
                        Text("\(l10n.tr("skills.review.film")): \(SkillDocument.markInvisibleCharacters(in: form.target.film ?? l10n.tr("skills.review.not_seen")))")
                            .font(.system(size: 13, weight: .semibold))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    ForEach(form.copies) { copy in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(SkillReviewText.describe(copy.record)).font(.system(size: 13)).monospacedDigit().fixedSize(horizontal: false, vertical: true)
                            if form.copies.count > 1 { small(state(of: copy, in: form)) }
                        }
                    }
                    // One instruction for one form, never two that disagree.
                    if form.isDamaged {
                        Label {
                            Text(l10n.tr("skills.file.damaged")).fixedSize(horizontal: false, vertical: true)
                        } icon: {
                            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Color.uiNotice)
                        }
                        .font(.system(size: 13))
                    } else {
                        Text(l10n.tr("skills.file.kept")).font(.system(size: 13, weight: .medium)).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            if model.keptForms.contains(where: { !$0.isDamaged }) { small(l10n.tr("skills.file.kept_note")) }
        }
        .accessibilityElement(children: .combine)
    }
    private func state(of copy: SkillKeptForm.Copy, in form: SkillKeptForm) -> String {
        guard form.inUse.contains(where: { $0.id == copy.id }) else { return l10n.tr("skills.file.copy.replaced") }
        return l10n.tr(copy.isDamaged ? "skills.file.copy.damaged" : "skills.file.copy.intact")
    }

    private func small(_ text: String) -> some View {
        Text(text).font(.system(size: 11.5)).foregroundStyle(SettingsTheme.inkSecondary).fixedSize(horizontal: false, vertical: true)
    }
}
