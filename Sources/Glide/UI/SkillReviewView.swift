import GlideCore
import SwiftUI

/// The words of a review. No value of the user's is in them, so they may be announced.
@MainActor
enum SkillReviewText {
    static func role(_ role: SkillFieldRole) -> String {
        switch role {
        case .title: return L10n.tr("skills.review.role.title")
        case .tags: return L10n.tr("skills.review.role.tags")
        case .thumbnail: return L10n.tr("skills.review.role.thumbnail")
        case .description: return L10n.tr("skills.review.role.description")
        case .search: return L10n.tr("skills.review.role.search")
        }
    }

    static func name(of step: SkillReviewPlan.Step) -> String {
        switch step.subject {
        case .navigation(let way): return L10n.format("skills.review.step.go", SkillDocument.markInvisibleCharacters(in: way.name))
        case .field(let role): return self.role(role)
        case .other(let label): return SkillDocument.markInvisibleCharacters(in: label)
        case .finish: return L10n.tr("skills.review.step.finish")
        }
    }

    static func blocker(_ blocker: SkillReviewBlocker) -> String {
        switch blocker {
        case .incompleteRead: return L10n.tr("skills.review.blocker.incomplete")
        case .wrongApp: return L10n.tr("skills.review.blocker.app")
        case .unknownForm: return L10n.tr("skills.review.blocker.unknown")
        case .otherFieldMaySave: return L10n.tr("skills.review.blocker.other_save")
        case .foldedForm(let roles):
            return roles.isEmpty ? L10n.tr("skills.review.blocker.folded")
                : L10n.format("skills.review.blocker.folded_fields", roles.map(role).joined(separator: ", "))
        case .missingFilm: return L10n.tr("skills.review.blocker.film")
        case .missingChannel: return L10n.tr("skills.review.blocker.channel")
        case .targetConflict: return L10n.tr("skills.review.blocker.conflict")
        case .targetChanged: return L10n.tr("skills.review.blocker.changed")
        case .ambiguousField(let field): return L10n.format("skills.review.blocker.ambiguous", role(field))
        case .unknownField(let field): return L10n.format("skills.review.blocker.unknown_field", role(field))
        case .savesItself(let field): return L10n.format("skills.review.blocker.autosave", role(field))
        case .unknownSave(let field): return L10n.format("skills.review.blocker.unknown_save", role(field))
        case .sendsBeforeSave(let field): return L10n.format("skills.review.blocker.sends", role(field))
        case .unreadableValue(let field): return L10n.format("skills.review.blocker.unreadable", role(field))
        }
    }

    /// `isDamaged`: the form may hold a picture that changed, so it isn't time to save yet.
    static func reason(_ reason: SkillReviewPlan.Reason, isDamaged: Bool = false) -> String {
        switch reason {
        case .lastStep where isDamaged: return L10n.tr("skills.review.reason.last_step_damaged")
        case .noData: return L10n.tr("skills.review.reason.no_data")
        case .chooseTags: return L10n.tr("skills.review.reason.choose_tags")
        case .pickFile: return L10n.tr("skills.review.reason.pick_file")
        case .sendsFile: return L10n.tr("skills.review.reason.sends_file")
        case .sendsText: return L10n.tr("skills.review.reason.sends_text")
        case .unknownData: return L10n.tr("skills.review.reason.unknown_data")
        case .unsafeText: return L10n.tr("skills.review.reason.unsafe_text")
        case .lastStep: return L10n.tr("skills.review.reason.last_step")
        case .unchanged: return L10n.tr("skills.review.reason.unchanged")
        case .typeYourself: return L10n.tr("skills.review.reason.type_yourself")
        case .givesFile: return L10n.tr("skills.review.reason.gives_file")
        case .blocked(let blocker): return blocker.role == nil ? L10n.tr("skills.review.reason.blocked") : self.blocker(blocker)
        }
    }

    /// Without the name of the file.
    static func describe(_ record: SkillImageRecord) -> String {
        L10n.format("skills.file.describe", record.format == .png ? "PNG" : "JPEG", String(record.width), String(record.height), String(record.byteCount))
    }

    static func imageProblem(_ problem: SkillImageMaterial.Problem) -> String {
        switch problem {
        case .unreadable: return L10n.tr("skills.file.problem.unreadable")
        case .tooLarge: return L10n.format("skills.file.problem.too_large", String(SkillImageMaterial.maxBytes / 1_048_576))
        case .notPNGOrJPEG: return L10n.tr("skills.file.problem.type")
        }
    }

    static func status(of model: SkillReviewModel) -> (symbol: String, tone: Color, text: String) {
        let notice = "exclamationmark.triangle.fill"
        if model.request.isTooLong {
            return (notice, .red, L10n.format("skills.review.status.too_long", String(model.request.byteCount), String(SkillReviewRequest.maxBytes)))
        }
        switch model.startNotice {
        case .changed: return (notice, .uiNotice, L10n.tr("skills.run.not_started.changed"))
        case .busy: return (notice, .uiNotice, L10n.tr(model.interruption == nil ? "skills.run.not_started.busy" : "skills.run.paused.busy"))
        case .expired: return (notice, .uiNotice, L10n.tr("skills.run.not_started.expired"))
        case .sheetOpen: return (notice, .uiNotice, L10n.tr("skills.file.sheet_open"))
        case nil: break
        }
        if model.isTakingMaterials, !model.isOver { return ("tray", SettingsTheme.inkSecondary, L10n.tr("skills.agent.taking")) }
        switch model.stage {
        case .start: return ("macwindow", SettingsTheme.inkSecondary, L10n.tr("skills.review.status.start"))
        case .pointing: return ("macwindow", SettingsTheme.inkSecondary, L10n.tr("skills.review.status.pointing"))
        case .checking: return ("macwindow", SettingsTheme.inkSecondary, L10n.tr("skills.review.status.checking"))
        case .edited: return (notice, .uiNotice, L10n.tr("skills.review.status.edited"))
        case .failed(.unreadable): return (notice, .red, L10n.tr("skills.review.status.unreadable"))
        case .failed(.verificationUnavailable): return (notice, .red, L10n.tr("skills.review.status.verify_failed"))
        case .failed(.otherWindow): return (notice, .red, L10n.tr("skills.review.status.other_window"))
        case .failed(.requestOver): return ("xmark.circle.fill", SettingsTheme.inkSecondary, L10n.tr("skills.agent.over"))
        case .failed(.wrongMaterial): return (notice, .red, L10n.tr("skills.agent.wrong_material"))
        case .failed(.skillChanged): return (notice, .red, L10n.tr("skills.review.status.skill_changed"))
        case .checked(let plan):
            if !plan.blockers.isEmpty { return (notice, .uiNotice, L10n.tr("skills.review.status.blocked")) }
            if !model.changedFields.isEmpty || model.recipientChanged {
                return (notice, .uiNotice, L10n.tr("skills.review.status.changed"))
            }
            if plan.needsTagsChoice { return (notice, .uiNotice, L10n.tr("skills.review.status.choose_tags")) }
            if model.offersRuns, !plan.hasWork { return ("person.fill", SettingsTheme.inkSecondary, L10n.tr("skills.run.nothing")) }
            return ("checkmark.circle.fill", .green, L10n.tr("skills.review.status.ready"))
        }
    }
}

struct SkillReviewView: View {
    @ObservedObject var model: SkillReviewModel
    @ObservedObject var controller: SkillReviewWindow
    @ObservedObject private var l10n = AppLocalization.shared
    @State private var width = SkillReviewWindow.defaultContentSize.width

    private var isCompact: Bool { width < 560 }
    private var margin: CGFloat { isCompact ? 20 : 28 }

    var body: some View {
        Group {
            if let run = model.run {
                VStack(spacing: 0) { header; SkillRunView(model: model, controller: controller, run: run, margin: margin) }
            } else {
                review
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(SettingsTheme.canvas)
        .foregroundStyle(SettingsTheme.ink)
        .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { width = $0 }
        .environment(\.colorScheme, .dark)
        .tint(Color.uiAccent)
        .followsLook()
        .alert(l10n.tr("skills.review.discard.title"), isPresented: $controller.confirmsDiscard) {
            Button(l10n.tr("skills.review.discard.keep"), role: .cancel) {}
            Button(l10n.tr("skills.review.discard.confirm"), role: .destructive) { controller.closeNow() }
        }
        .alert(l10n.tr("skills.file.close.title"), isPresented: $controller.confirmsCopyRemoval) {
            Button(l10n.tr("skills.file.close.keep"), role: .cancel) {}
            Button(l10n.tr("skills.file.close.confirm"), role: .destructive) { controller.closeNow() }
        } message: {
            Text(l10n.tr("skills.file.close.message"))
        }
    }

    private var review: some View {
        VStack(spacing: 0) {
            header
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        skillCard
                        if model.note != nil || model.doubtfulMove != nil || model.doubtfulField != nil || model.keepsCopies { fromLastRun }
                        goalSection
                        dataSection
                        if let plan = model.plan {
                            resultSection(plan).id("result")
                        }
                    }
                    .padding(.horizontal, margin)
                    .padding(.vertical, 4)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                // Only after a check the user asked for.
                .onChange(of: model.plan?.digest) { _, digest in
                    if digest != nil { proxy.scrollTo("result", anchor: .top) }
                }
            }
            Rectangle().fill(SettingsTheme.hairline).frame(height: 1)
            if let interruption = model.interruption {
                SkillPausedView(model: model, interruption: interruption, margin: margin)
            } else if model.isStarting {
                HStack {
                    Spacer()
                    Button(l10n.tr("bar.stop.button")) { model.stopRun() }
                        .keyboardShortcut(.cancelAction)
                        .accessibilityLabel(l10n.tr("bar.stop.a11y"))
                }
                .tint(Color.uiSoft)
                .padding(.horizontal, margin)
                .padding(.vertical, 12)
            } else if model.question != nil, let plan = model.plan {
                SkillStartQuestionView(model: model, plan: plan, margin: margin).layoutPriority(1)
            } else {
                footer
            }
        }
    }

    private var header: some View {
        let badge = Label(l10n.tr("skills.badge.hidden_capture"), systemImage: "eye.slash.fill")
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(SettingsTheme.inkSecondary)
            .fixedSize()
        let title = Text(l10n.tr(model.run == nil ? "skills.review.title" : "skills.run.title"))
            .font(.system(size: isCompact ? 18 : 21, weight: .semibold))
            .tracking(-0.2)
            .accessibilityAddTraits(.isHeader)
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) { title.fixedSize(); Spacer(minLength: 8); badge }
            VStack(alignment: .leading, spacing: 6) { title; badge }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, margin)
        .padding(.top, 14)
        .padding(.bottom, 12)
    }

    // MARK: What is asked, and by whom

    private var skillCard: some View {
        let apps = model.skill.revision.assignments.apps
        return card {
            row(l10n.tr("skills.review.skill"), model.skill.document.name)
            row(l10n.tr("skills.detail.version"),
                (model.request.origin == .draft ? l10n.tr("skills.run.draft_version")
                    : l10n.format("skills.detail.revision_format", String(model.skill.revision.revision)))
                    + " (\(model.skill.revision.combinedDigest.prefix(12)))")
            switch model.request.origin {
            case .library: row(l10n.tr("skills.review.origin"), l10n.tr("skills.review.origin.library"))
            case .draft: row(l10n.tr("skills.review.origin"), l10n.tr("skills.review.origin.draft"), note: l10n.tr("skills.run.draft_note"))
            case .agent(let name): row(l10n.tr("skills.review.origin"), l10n.format("skills.review.origin.agent", Self.marked(name)))
            }
            row(l10n.tr("skills.detail.apps"), apps.isEmpty ? l10n.tr("skills.detail.not_specified") : apps.joined(separator: ", "))
            row(l10n.tr("skills.review.recipient"), "\(model.recipient.provider), \(model.recipient.model)",
                note: l10n.tr("skills.review.recipient.note"))
        }
    }

    /// What the user has to know after coming back from a run.
    private var fromLastRun: some View {
        card {
            ForEach([model.doubtfulMove.map { Self.marked($0.name) }, model.doubtfulField.map(SkillReviewText.role)].compactMap { $0 }, id: \.self) { name in
                Label {
                    Text(l10n.format("skills.run.doubtful", name)).fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Color.uiNotice)
                }
                .font(.system(size: 13))
            }
            if model.keepsCopies { SkillKeptCopyNote(model: model) }
            if let note = model.note { row(l10n.tr("skills.run.note"), note, note: l10n.tr("skills.run.note.hint")) }
        }
    }

    private var goalSection: some View {
        section(l10n.tr("skills.review.goal")) {
            if !model.request.origin.isAgent {
                field(l10n.tr("skills.review.goal"), prompt: l10n.tr("skills.review.goal.placeholder"),
                      text: Binding(get: { model.request.goal }, set: { model.setGoal($0) }), lines: 1...4)
            } else {
                card {
                    row(l10n.tr("skills.review.goal"), model.request.goal)
                    ForEach(Array(model.request.arguments.enumerated()), id: \.offset) { _, argument in
                        row(Self.marked(argument.name), argument.value)
                    }
                }
                note(l10n.tr("skills.review.goal.agent_note"))
            }
        }
    }

    @ViewBuilder
    private var dataSection: some View {
        section(l10n.tr("skills.review.data")) {
            if model.roles.isEmpty {
                note(l10n.tr("skills.review.data.none"))
            }
            ForEach(model.roles, id: \.self) { role in
                VStack(alignment: .leading, spacing: 6) {
                    Text(SkillReviewText.role(role))
                        .font(.system(size: 13, weight: .medium))
                        .accessibilityHidden(role.kind != .image)
                    switch role.kind {
                    case .image:
                        if model.offersFiles { imageInput } else { note(l10n.tr("skills.review.reason.pick_file")) }
                    case .tags:
                        input(role, lines: 1...4)
                        note(l10n.tr("skills.review.data.tags_hint"))
                    case .text:
                        input(role, lines: role == .description ? 2...6 : 1...1)
                    }
                    if model.missingMaterials.contains(role) {
                        Label(l10n.tr("skills.agent.missing"), systemImage: "exclamationmark.triangle.fill")
                            .font(.system(size: 11.5))
                            .foregroundStyle(Color.uiNotice)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var imageInput: some View {
        if let image = model.image {
            card {
                SkillImageView(image: image.image, name: Self.marked(image.name))
                Text(Self.marked(image.name)).font(.system(size: 13)).fixedSize(horizontal: false, vertical: true)
                Text(SkillReviewText.describe(image.record)).font(.system(size: 11.5)).monospacedDigit().foregroundStyle(SettingsTheme.inkSecondary)
            }
        }
        HStack(spacing: 10) {
            Button(l10n.tr(model.image == nil ? "skills.file.choose" : "skills.file.choose_other")) {
                Task { await model.chooseImage(over: controller.window) }
            }
            .disabled(!model.canCheck || model.question != nil)
            if model.image != nil {
                Button(l10n.tr("skills.file.remove")) { model.setImage(nil) }
                    .disabled(!model.canCheck)
            }
        }
        .buttonStyle(.bordered)
        .tint(Color.uiSoft)
        if let problem = model.imageProblem {
            Label(SkillReviewText.imageProblem(problem), systemImage: "exclamationmark.triangle.fill")
                .font(.system(size: 11.5))
                .foregroundStyle(.red)
                .fixedSize(horizontal: false, vertical: true)
        }
        note(l10n.tr("skills.file.choose_note"))
    }

    private func input(_ role: SkillFieldRole, lines: ClosedRange<Int>) -> some View {
        field(SkillReviewText.role(role), prompt: "",
              text: Binding(get: { model.data[role] ?? "" }, set: { model.setData($0, for: role) }), lines: lines)
    }

    // MARK: What was found

    @ViewBuilder
    private func resultSection(_ plan: SkillReviewPlan) -> some View {
        VStack(alignment: .leading, spacing: 20) {
            if !plan.blockers.isEmpty {
                section(l10n.tr("skills.review.why_user")) {
                    card {
                        ForEach(plan.blockers, id: \.self) { blocker in
                            Label {
                                Text(SkillReviewText.blocker(blocker)).fixedSize(horizontal: false, vertical: true)
                            } icon: {
                                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Color.uiNotice)
                            }
                            .font(.system(size: 13))
                        }
                        if plan.blockers == [.targetChanged] {
                            Button(l10n.tr("skills.review.use_target")) { Task { await model.acceptTarget() } }
                                .buttonStyle(.bordered)
                                .tint(Color.uiSoft)
                        }
                    }
                }
            }
            section(l10n.tr("skills.review.window")) {
                card {
                    row(l10n.tr("skills.review.app"), "\(plan.appName) \(plan.appVersion)", note: Self.marked(plan.target.bundleID))
                    if let source = plan.target.source { row(l10n.tr("skills.review.page"), source.display + plan.target.path) }
                    row(l10n.tr("skills.review.film"), plan.target.film ?? l10n.tr("skills.review.not_seen"))
                    row(l10n.tr("skills.review.channel"), plan.target.channel ?? l10n.tr("skills.review.not_seen"))
                }
            }
            section(l10n.tr("skills.review.steps")) {
                if !model.changedFields.isEmpty || model.recipientChanged {
                    let names = model.changedFields.map(SkillReviewText.role)
                        + (model.recipientChanged ? [l10n.tr("skills.review.recipient")] : [])
                    Label(l10n.format("skills.review.changed_since", names.joined(separator: ", ")), systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 12.5))
                        .foregroundStyle(Color.uiNotice)
                        .fixedSize(horizontal: false, vertical: true)
                }
                ForEach(Array(plan.steps.enumerated()), id: \.offset) { index, step in
                    stepCard(step, number: index + 1, canChooseTags: plan.blockers.isEmpty)
                }
                note(l10n.tr(!plan.changedByHyperglide.isEmpty ? "skills.review.effects.fields"
                    : plan.navigation.isEmpty ? "skills.review.effects.none" : "skills.review.effects.navigation"))
            }
        }
    }

    private func stepCard(_ step: SkillReviewPlan.Step, number: Int, canChooseTags: Bool) -> some View {
        let name = SkillReviewText.name(of: step)
        let owner = l10n.tr(step.owner == .user ? "skills.review.owner.user" : "skills.review.owner.hyperglide")
        return card {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("\(number). \(name)")
                    .font(.system(size: 13, weight: .semibold))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                HStack(spacing: 4) {
                    Image(systemName: step.owner == .user ? "person.fill" : "cursorarrow.rays")
                        .foregroundStyle(step.owner == .user ? SettingsTheme.inkSecondary : Color.uiSoft)
                    Text(owner)
                }
                .font(.system(size: 11, weight: .medium))
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(SettingsTheme.well, in: Capsule(style: .continuous))
                .fixedSize()
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(l10n.format("skills.review.step.a11y", String(number), name, owner))
            .accessibilityAddTraits(.isHeader)
            if let location = step.fieldLocation { note(Self.marked(location)) }
            if step.after != nil {
                let now = value(l10n.tr("skills.review.now"), step.now)
                let after = value(l10n.tr("skills.review.after"), step.after ?? .unknown)
                if isCompact {
                    VStack(alignment: .leading, spacing: 8) { now; after }
                } else {
                    HStack(alignment: .top, spacing: 10) { now; after }
                }
            }
            if canChooseTags, case .field(.tags) = step.subject, case .tags(let old) = step.now, !old.isEmpty, step.after != nil {
                AppearanceSegments(label: l10n.tr("skills.review.tags.choice"), options: SkillTagsChoice.allCases, selection: model.tagsChoice,
                                   title: { l10n.tr($0 == .add ? "skills.review.tags.add" : "skills.review.tags.replace") }, onSelect: { choice in
                    if choice != model.tagsChoice { Task { await model.chooseTags(choice) } }
                })
            }
            if let reason = step.reason { note(SkillReviewText.reason(reason, isDamaged: model.plan.map(model.isDamaged) == true)) }
        }
    }

    private func value(_ label: String, _ shown: SkillReviewPlan.Shown) -> some View {
        let text: String
        var count = ""
        switch shown {
        case .unknown: text = l10n.tr("skills.review.value.unknown")
        case .text(let value): text = Self.marked(value)
        case .image(let record): text = SkillReviewText.describe(record)
        case .tags(let tags):
            text = tags.map(Self.marked).joined(separator: ", ")
            // The number tells a tag with a comma from two tags.
            count = " (\(tags.count))"
        }
        return VStack(alignment: .leading, spacing: 4) {
            Text(label + count)
                .font(.system(size: 11.5, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(SettingsTheme.inkSecondary)
            Text(shown.isEmpty ? l10n.tr("skills.review.value.empty") : text)
                .font(.system(size: 13))
                .foregroundStyle(shown.isEmpty || shown == .unknown ? SettingsTheme.inkSecondary : SettingsTheme.ink)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(SettingsTheme.well, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .accessibilityElement(children: .combine)
    }

    // MARK: The bottom

    private var footer: some View {
        let status = SkillReviewText.status(of: model)
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                if model.isBusy || model.isTakingMaterials {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: status.symbol).foregroundStyle(status.tone).accessibilityHidden(true)
                }
                Text(status.text).fixedSize(horizontal: false, vertical: true)
            }
            .font(.system(size: 12.5))
            // Room for two lines, so the buttons stay where they are.
            .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
            .accessibilityElement(children: .combine)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) { Spacer(minLength: 0); leaving; checking }
                VStack(alignment: .trailing, spacing: 8) {
                    HStack(spacing: 10) { leaving }
                    HStack(spacing: 10) { checking }
                }
                .frame(maxWidth: .infinity, alignment: .trailing)
            }
            // The accent itself is too dark for small text here.
            .tint(Color.uiSoft)
        }
        .padding(.horizontal, margin)
        .padding(.vertical, 12)
    }

    @ViewBuilder
    private var leaving: some View {
        Button(l10n.tr("skills.review.close")) { controller.requestClose() }
            .keyboardShortcut(.cancelAction)
        if model.stage != .checking, model.hasWindow {
            Button(l10n.tr("skills.review.other_window")) { Task { await model.pointToWindow() } }
                .disabled(!model.canCheck)
        }
    }

    @ViewBuilder
    private var checking: some View {
        if model.stage == .checking {
            Button(l10n.tr("skills.review.cancel_check")) { model.cancelCheck() }
        } else if model.hasWindow {
            if model.plan == nil {
                Button(l10n.tr("skills.review.check")) { Task { await model.check() } }
                    .prominentAccentButton()
                    .keyboardShortcut(.defaultAction)
                    .disabled(!model.canCheck)
            } else {
                // The result is there, so the main action is reading it, and then the start if there is one.
                Button(l10n.tr("skills.review.check")) { Task { await model.check() } }
                    .disabled(!model.canCheck)
                if model.offersRuns {
                    // Only asks. The answer needs its own press.
                    Button(l10n.tr("skills.run.ask")) { model.askToStart() }
                        .prominentAccentButton()
                        .disabled(!model.canStart)
                }
            }
        } else {
            Button(l10n.tr("skills.review.point")) { Task { await model.pointToWindow() } }
                .prominentAccentButton()
                .keyboardShortcut(.defaultAction)
                .disabled(!model.canCheck)
        }
    }

    // MARK: Pieces

    /// Invisible characters stand out, so nothing hides in a value.
    private static func marked(_ text: String) -> String { SkillDocument.markInvisibleCharacters(in: text) }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            content()
        }
    }

    private func card<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8, content: content)
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(SettingsCardBackground())
    }

    private func row(_ label: String, _ value: String, note: String? = nil) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(label)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(SettingsTheme.inkSecondary)
                .frame(width: isCompact ? 92 : 116, alignment: .leading)
            VStack(alignment: .leading, spacing: 2) {
                Text(value.isEmpty ? l10n.tr("skills.review.value.empty") : Self.marked(value))
                    .font(.system(size: 13))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                if let note { self.note(note) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .combine)
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11.5))
            .foregroundStyle(SettingsTheme.inkSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func field(_ label: String, prompt: String, text: Binding<String>, lines: ClosedRange<Int>) -> some View {
        TextField(label, text: text, prompt: Text(prompt), axis: lines.upperBound > 1 ? .vertical : .horizontal)
            .lineLimit(lines)
            .textFieldStyle(.roundedBorder)
            .labelsHidden()
            .font(.system(size: 13))
            .accessibilityLabel(label)
            .disabled(model.isOver)
    }
}
