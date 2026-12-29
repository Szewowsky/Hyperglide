import GlideCore
import SwiftUI

/// Above the fields of a skill written by hand: which model to choose before an agent writes the text, and a prompt to take
/// to it. Copying is all it does: nothing from the draft is copied, nothing is sent and no model changes.
struct SkillAuthoringHint: View {
    let copy: @MainActor (String) -> Void
    let announce: @MainActor (String) -> Void
    @State private var copied = false
    @ObservedObject private var l10n = AppLocalization.shared

    var body: some View {
        let steps = l10n.format("skills.draft.agent_steps_format", l10n.tr("skills.draft.mode_raw"))
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "lightbulb")
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 6) {
                Text(l10n.tr("skills.draft.agent_model"))
                    .fixedSize(horizontal: false, vertical: true)
                Text(steps)
                    .fixedSize(horizontal: false, vertical: true)
                Button {
                    copy(SkillAuthoring.prompt)
                    copied = true
                    announce(l10n.tr("ui.copied"))
                } label: {
                    Label(l10n.tr(copied ? "ui.copied" : "skills.draft.agent_copy"), systemImage: copied ? "checkmark" : "doc.on.doc")
                }
                .controlSize(.small)
                .accessibilityHint(steps)
            }
        }
        .font(.system(size: 11.5))
        .foregroundStyle(SettingsTheme.inkSecondary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: copied) {
            guard copied else { return }
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            copied = false
        }
    }
}
