import GlideCore
import SwiftUI

/// Settings → Behavior → Updates: this version, the daily check, and "Check now" with its answer in words.
struct SettingsUpdatesSection: View {
    @ObservedObject var settings: AppSettings
    @ObservedObject var updates: UpdateModel
    @ObservedObject private var l10n = AppLocalization.shared

    var body: some View {
        Section {
            LabeledContent {
                HStack(spacing: 10) {
                    if updates.check == .checking { ProgressView().controlSize(.small).accessibilityHidden(true) }
                    if updates.state != .none { Button(l10n.tr("update.settings.show"), action: updates.onShowWindow).buttonStyle(.borderedProminent).tint(Color.uiAccent) }
                    Button(l10n.tr("update.settings.check"), action: updates.onCheck).disabled(updates.check == .checking)
                }
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(l10n.format("update.settings.version", updates.installed.shortText, String(updates.installed.build)))
                        .textSelection(.enabled)
                    if let status = updates.statusText {
                        Text(status).font(.system(size: 11.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
                .accessibilityElement(children: .combine)
            }
            Toggle(l10n.tr("update.settings.automatic"), isOn: $settings.checksForUpdates)
                .accessibilityHint(l10n.tr("update.settings.privacy"))
        } header: {
            Text(l10n.tr("update.settings.header"))
        } footer: {
            SettingsFooterText(l10n.tr("update.settings.privacy"))
        }
    }
}
