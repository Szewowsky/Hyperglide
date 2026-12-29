import GlideCore
import SwiftUI

/// What an edited skill changes, frozen when the review opens so it always describes the bytes that will be saved.
struct SkillComparison: Equatable {
    enum Preview: Equatable {
        case text(String, hasHidden: Bool)
        case image(SkillImage)
        case binary
        case tooLarge
    }

    /// Why there may be no earlier text to compare with.
    enum Source: Equatable {
        /// Nothing under this name yet.
        case new
        case approved(Int)
        /// The files were changed after this approved revision.
        case changedSince(Int)
        case neverApproved
        /// Nothing replaces this approved revision.
        case removing(Int)
    }

    let source: Source
    let newRevision: Int
    let instructionRows: [SkillTextDiff.Row]
    let files: [SkillFileChange]
    let attachments: SkillAttachmentReview
    let oldAssignments: SkillLocalAssignments?

    var previews: [String: Preview] { attachments.previews }

    /// `files` are all the files to be saved. `markdown` takes the place of their `SKILL.md`.
    init(base: SkillEditBase?, files toSave: [String: Data], markdown: String, attachments ready: SkillAttachmentReview? = nil) throws {
        var updated = toSave
        updated[SkillLimits.instructionFileName] = Data(markdown.utf8)
        let manifest = try SkillFolderManifest.compute(files: updated.map { ($0.key, $0.value) })
        if base == nil {
            source = .new
        } else if let base, base.isVerified, let revision = base.revision {
            source = .approved(revision.revision)
        } else if let approved = base?.approved {
            source = .changedSince(approved.revision)
        } else {
            source = .neverApproved
        }
        newRevision = (base?.revision?.revision ?? 0) &+ 1
        if let base, base.isVerified {
            instructionRows = SkillTextDiff.rows(from: base.instruction ?? Data(), to: Data(markdown.utf8))
        } else {
            instructionRows = []
        }
        // A replacement can also discard local changes that were never approved.
        let previous: [SkillManifestFile]?
        if ready != nil, let base, !base.isVerified {
            previous = try SkillFolderManifest.compute(files: base.files.map { ($0.key, $0.value) }).files
        } else {
            previous = base?.approved?.files
        }
        files = SkillFileChange.compare(old: previous, new: manifest.files)
        oldAssignments = base?.approved?.assignments
        attachments = ready ?? SkillAttachmentReview(files: toSave, base: base)
    }

    /// Everything that goes away with the approved version.
    init(removing base: SkillEditBase) throws {
        source = .removing(base.revision?.revision ?? 0)
        newRevision = 0
        instructionRows = []
        let manifest = try SkillFolderManifest.compute(files: base.files.map { ($0.key, $0.value) })
        files = SkillFileChange.compare(old: manifest.files, new: [])
        oldAssignments = base.approved?.assignments
        attachments = SkillAttachmentReview(files: base.files, base: base)
    }

    static func preview(_ data: Data) -> Preview {
        if let image = SkillImage(data) { return .image(image) }
        guard data.count <= SkillLimits.maxInstructionBytes else { return .tooLarge }
        guard !data.contains(0), let text = String(data: data, encoding: .utf8) else { return .binary }
        return .text(SkillDocument.markReviewSource(in: text),
                     hasHidden: !SkillDocument.detectInvisibleCharacters(in: text).isEmpty || SkillDocument.countHTMLComments(in: text) > 0)
    }
}

/// What there is to see in every attachment, and the lines that differ from the approved one.
struct SkillAttachmentReview: Equatable, Sendable {
    let previews: [String: SkillComparison.Preview]
    let changes: [String: [SkillTextDiff.Row]]

    init(files: [String: Data], base: SkillEditBase?) {
        let attachments = files.filter { $0.key != SkillLimits.instructionFileName }
        let previews = attachments.mapValues(SkillComparison.preview)
        var changes: [String: [SkillTextDiff.Row]] = [:]
        for (path, data) in attachments {
            guard let base, base.isVerified, let old = base.files[path], old != data,
                  case .text = previews[path], case .text = SkillComparison.preview(old) else { continue }
            changes[path] = SkillTextDiff.rows(from: old, to: data)
        }
        self.previews = previews
        self.changes = changes
    }
}

/// The part of the review that says what is different: revision, `SKILL.md` lines, local assignments and every file.
struct SkillComparisonView: View {
    let comparison: SkillComparison
    let assignments: SkillLocalAssignments
    @ObservedObject private var l10n = AppLocalization.shared
    @State private var showInline = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            sourceNote
            if case .approved = comparison.source {
                section(l10n.tr("skills.changes.instruction")) { instructionChanges }
            }
            section(l10n.tr("skills.changes.assignments")) {
                VStack(alignment: .leading, spacing: 10) {
                    assignmentChange(l10n.tr("skills.detail.required_data"),
                                     old: comparison.oldAssignments?.requiredData, new: assignments.requiredData)
                    assignmentChange(l10n.tr("skills.detail.apps"), old: comparison.oldAssignments?.apps, new: assignments.apps)
                }
                .padding(12)
            }
            section(l10n.tr("skills.changes.files")) {
                // An import may bring a hundred files. Only those on screen are laid out.
                LazyVStack(alignment: .leading, spacing: 10) {
                    ForEach(comparison.files) { file in
                        SkillFileChangeRow(file: file, preview: comparison.previews[file.path],
                                           changes: comparison.attachments.changes[file.path] ?? [], isNewSkill: comparison.source == .new)
                    }
                }
                .padding(12)
            }
        }
    }

    @ViewBuilder
    private var sourceNote: some View {
        switch comparison.source {
        case .new:
            Text(l10n.format("skills.changes.new_format", String(comparison.newRevision)))
                .font(.system(size: 13, weight: .medium))
                .monospacedDigit()
        case .approved(let old):
            let revision = Text(l10n.format("skills.changes.revision_format", String(old), String(comparison.newRevision)))
                .font(.system(size: 13, weight: .medium)).monospacedDigit().fixedSize()
            if comparison.instructionRows.isEmpty {
                revision
            } else {
                let modes = AppearanceSegments(label: l10n.tr("skills.changes.layout"), options: [false, true], selection: showInline,
                                               title: { l10n.tr($0 ? "skills.changes.inline" : "skills.changes.split") },
                                               onSelect: { showInline = $0 })
                ViewThatFits(in: .horizontal) {
                    HStack { revision; Spacer(minLength: 10); modes }
                    VStack(alignment: .leading, spacing: 8) { revision; modes }
                }
            }
        case .removing(let old):
            warning(l10n.format("skills.proposal.removing", String(old)))
        case .changedSince(let old):
            warning(l10n.format("skills.changes.changed_since", String(old)))
        case .neverApproved:
            warning(l10n.tr("skills.changes.never_approved"))
        }
    }

    private func warning(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(Color.uiNotice)
                .accessibilityHidden(true)
            Text(text)
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(.system(size: 12))
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(SettingsCardBackground())
    }

    @ViewBuilder
    private var instructionChanges: some View {
        if comparison.instructionRows.isEmpty {
            Text(l10n.tr("skills.changes.none"))
                .font(.system(size: 12))
                .foregroundStyle(SettingsTheme.inkSecondary)
                .padding(12)
        } else {
            VStack(spacing: 0) {
                if showInline {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(comparison.instructionRows.enumerated()), id: \.offset) { _, row in
                            SkillDiffRow(row: row)
                        }
                    }
                    .padding(.vertical, 8)
                } else {
                    HStack(spacing: 0) {
                        columnTitle("skills.changes.before", symbol: "clock", tint: SettingsTheme.inkSecondary)
                        columnTitle("skills.changes.after", symbol: "pencil", tint: Color.uiSoft)
                    }
                    Divider()
                    LazyVStack(spacing: 0) {
                        ForEach(SkillDiffPair.align(comparison.instructionRows)) { pair in
                            if let context = pair.context {
                                SkillDiffRow(row: context)
                            } else {
                                HStack(alignment: .top, spacing: 0) {
                                    column(pair.before)
                                    column(pair.after)
                                }
                                .overlay { Rectangle().fill(SettingsTheme.hairline).frame(width: 1) }
                            }
                        }
                    }
                    .padding(.vertical, 8)
                }
            }
        }
    }

    private func columnTitle(_ key: String, symbol: String, tint: Color) -> some View {
        Label(l10n.tr(key), systemImage: symbol)
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(tint)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityAddTraits(.isHeader)
    }

    private func column(_ row: SkillTextDiff.Row?) -> some View {
        VStack(spacing: 0) {
            if let row { SkillDiffRow(row: row) } else { Color.clear.frame(height: 1) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func assignmentChange(_ label: String, old: [String]?, new: [String]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(SettingsTheme.inkSecondary)
            // Compared as bytes, like the digest: two spellings of the same letter are a change.
            if let old, old.map({ Array($0.utf8) }) != new.map({ Array($0.utf8) }) {
                valueRow(l10n.tr("skills.changes.before"), old)
                valueRow(l10n.tr("skills.changes.after"), new)
            } else {
                valueRow(old == nil ? nil : l10n.tr("skills.changes.kind.unchanged"), new)
            }
        }
    }

    private func valueRow(_ label: String?, _ values: [String]) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            if let label {
                Text(label)
                    .font(.system(size: 11.5))
                    .foregroundStyle(SettingsTheme.inkSecondary)
                    .frame(width: 84, alignment: .leading)
            }
            Text(values.isEmpty ? l10n.tr("skills.detail.not_specified")
                 : SkillDocument.markInvisibleCharacters(in: values.joined(separator: ", ")))
                .font(.system(size: 12))
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            content()
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(SettingsCardBackground())
        }
    }
}

/// Align replacements only inside the same change. Shared context is shown once.
struct SkillDiffPair: Identifiable {
    let id: Int
    var before: SkillTextDiff.Row?
    var after: SkillTextDiff.Row?
    var context: SkillTextDiff.Row?

    static func align(_ rows: [SkillTextDiff.Row]) -> [Self] {
        var result: [Self] = []
        var next = 0
        for (index, row) in rows.enumerated() {
            switch row.kind {
            case .same, .skipped:
                result.append(Self(id: index, context: row))
                next = result.count
            case .removed:
                result.append(Self(id: index, before: row))
            case .added:
                if next < result.count { result[next].after = row }
                else { result.append(Self(id: index, after: row)) }
                next += 1
            }
        }
        return result
    }
}

/// One line of the comparison. The sign and the spoken label carry the meaning, the color only helps.
private struct SkillDiffRow: View {
    let row: SkillTextDiff.Row
    @ObservedObject private var l10n = AppLocalization.shared

    var body: some View {
        switch row.kind {
        case .skipped(let count):
            Text(l10n.format("skills.changes.skipped", String(count)))
                .font(.system(size: 11))
                .foregroundStyle(SettingsTheme.inkSecondary)
                .padding(.horizontal, 12)
                .padding(.vertical, 4)
        case .same:
            line(" ", nil, .clear)
        case .removed:
            line("-", l10n.tr("skills.changes.kind.removed"), Color.red.opacity(0.13))
        case .added:
            line("+", l10n.tr("skills.changes.kind.added"), Color.green.opacity(0.13))
        }
    }

    private func line(_ sign: String, _ spoken: String?, _ fill: Color) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(sign)
                .frame(width: 10)
            Text(row.text.isEmpty ? " " : row.text)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.system(size: 12, design: .monospaced))
        .foregroundStyle(spoken == nil ? SettingsTheme.inkSecondary : SettingsTheme.ink)
        .padding(.horizontal, 12)
        .padding(.vertical, 2)
        .background(fill)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spoken.map { "\($0): \(row.text)" } ?? row.text)
    }
}

private struct SkillFileChangeRow: View {
    let file: SkillFileChange
    /// Nil for `SKILL.md`, whose full source has a section of its own, and for a removed file.
    let preview: SkillComparison.Preview?
    let changes: [SkillTextDiff.Row]
    let isNewSkill: Bool
    /// Longer texts open on request, so that a large import doesn't freeze the window.
    private static let opensAtOnce = 16 * 1024
    @State private var isOpen: Bool
    @ObservedObject private var l10n = AppLocalization.shared

    init(file: SkillFileChange, preview: SkillComparison.Preview?, changes: [SkillTextDiff.Row], isNewSkill: Bool) {
        self.file = file
        self.preview = preview
        self.changes = changes
        self.isNewSkill = isNewSkill
        _isOpen = State(initialValue: (file.kind == .added || file.kind == .changed) && changes.isEmpty && file.byteCount <= Self.opensAtOnce)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(SkillDocument.markInvisibleCharacters(in: file.path))
                    .font(.system(size: 12, design: .monospaced))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                Text(l10n.format("skills.detail.bytes_format", String(file.byteCount)))
                    .font(.system(size: 11.5))
                    .monospacedDigit()
                    .foregroundStyle(SettingsTheme.inkSecondary)
                SettingsBadgePill(text: kindText, tone: file.kind == .unchanged || isNewSkill ? .neutral : .warning)
            }
            .accessibilityElement(children: .combine)
            switch preview {
            case nil:
                EmptyView()
            case .image(let image):
                SkillImageView(image: image, name: SkillDocument.markInvisibleCharacters(in: file.path))
                unreadable(l10n.format("skills.changes.image", String(image.width), String(image.height)))
            case .binary:
                unreadable(l10n.tr("skills.changes.binary"))
            case .tooLarge:
                unreadable(l10n.tr("skills.changes.too_large"))
            case .text(let text, let hasHidden):
                if hasHidden {
                    Label(l10n.tr("skills.draft.hidden_warning"), systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 11.5))
                        .foregroundStyle(Color.uiNotice)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !changes.isEmpty {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(changes.enumerated()), id: \.offset) { _, row in SkillDiffRow(row: row) }
                    }
                }
                DisclosureGroup(isExpanded: $isOpen) {
                    Text(text)
                        .font(.system(size: 12, design: .monospaced))
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 6)
                } label: {
                    Text(l10n.tr("skills.changes.show_content"))
                        .font(.system(size: 11.5))
                        .foregroundStyle(SettingsTheme.inkSecondary)
                }
                .accessibilityLabel(l10n.format("skills.changes.show_content_a11y", SkillDocument.markInvisibleCharacters(in: file.path)))
            }
        }
    }

    private func unreadable(_ text: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(text)
                .font(.system(size: 11.5))
            if file.kind == .changed, let previous = file.previous {
                fingerprint(l10n.format("skills.changes.fingerprint_approved", String(previous.byteCount)), previous.sha256)
                fingerprint(l10n.format("skills.changes.fingerprint_new", String(file.byteCount)), file.sha256)
            } else {
                fingerprint(nil, file.sha256)
            }
        }
        .foregroundStyle(SettingsTheme.inkSecondary)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func fingerprint(_ label: String?, _ sha256: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            if let label { Text(label).font(.system(size: 11.5, weight: .medium)).monospacedDigit() }
            Text("SHA-256 \(sha256)")
                .font(.system(size: 11, design: .monospaced))
                .textSelection(.enabled)
        }
        .padding(.top, label == nil ? 0 : 4)
        .accessibilityElement(children: .combine)
    }

    private var kindText: String {
        switch file.kind {
        case .unchanged: l10n.tr("skills.changes.kind.unchanged")
        case .changed: l10n.tr("skills.changes.kind.changed")
        case .added: l10n.tr("skills.changes.kind.added")
        case .removed: l10n.tr("skills.changes.kind.removed")
        }
    }
}

/// Outcome of the last change, shown where the user is looking: in the details or in the empty library.
struct SkillMessageCard: View {
    let text: String
    let isProblem: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: isProblem ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .foregroundStyle(isProblem ? Color.red : Color.green)
                .accessibilityHidden(true)
            Text(text)
                .font(.system(size: 12.5))
                .foregroundStyle(SettingsTheme.ink)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(SettingsCardBackground())
    }
}
