import AppKit
import GlideCore
import SwiftUI

struct T3SetupView: View {
    @ObservedObject var t3: T3Connection
    var accessProblem: MCPAccess.Problem? = nil
    @State var showsExisting = false
    @ObservedObject private var l10n = AppLocalization.shared

    var body: some View {
        if let id = t3.disconnectedID {
            Section {
                SettingsInfoRow(systemImage: "minus.circle", title: l10n.tr("t3.left.title"), detail: l10n.format("t3.left.detail", id.uuidString))
                Button(l10n.tr("mcp.settings.problem.understood")) { t3.dismissLeftInT3() }.controlSize(.small)
            }
        }
        if t3.connection?.isApproved != true && t3.connection?.projects != .selected,
           accessProblem == nil || (accessProblem == .reapprove && t3.awaitingCode) {
            Section {
                if t3.awaitingCode && (!t3.isSettingUp || accessProblem == .reapprove) {
                    note("t3.scope")
                    note("t3.request_code")
                    copyRow(t3.prompt)
                    if t3.problem == .notCopied { SettingsFieldError(l10n.tr("t3.problem.not_copied")) }
                    if accessProblem == nil {
                        Button(l10n.tr("t3.resume")) { t3.begin() }.controlSize(.small)
                    }
                } else if !t3.isSettingUp {
                    Toggle(l10n.tr("t3.remember"), isOn: $t3.remember)
                    note(t3.remember ? "mcp.card.scope.permanent" : "t3.channel.detail")
                    note("t3.scope")
                    if !t3.others.isEmpty { SettingsFooterText(l10n.format("t3.others", t3.others.joined(separator: ", "))) }
                    Button(l10n.tr("t3.start.action")) { t3.begin() }
                        .prominentAccentButton().controlSize(.small)
                } else {
                    SettingsInfoRow(systemImage: "desktopcomputer", title: l10n.tr("t3.manual.title"), detail: l10n.tr("t3.manual.detail"))
                    note("t3.scope")
                    DisclosureGroup(l10n.tr("t3.previous.title"), isExpanded: $showsExisting) {
                        VStack(alignment: .leading, spacing: 8) {
                            note("t3.previous.detail")
                            note("t3.previous.project")
                            note(t3.remember ? "t3.previous.match" : "t3.previous.no_key")
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    ForEach(t3.fields()) { field in
                        if field.id == "t3.field.variable" { note("t3.variable") }
                        copyRow(field)
                    }
                    if t3.remember {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(l10n.tr("t3.secret.title")).font(.system(size: 13, weight: .medium))
                            note("t3.secret.note")
                            Button(l10n.tr(t3.copied == .secret ? "ui.copied" : "t3.secret.action")) {
                                t3.copySecret(input: NSApp?.currentEvent.map(DeliberateDecisionInput.init(event:)),
                                              now: ProcessInfo.processInfo.systemUptime, voiceOver: NSWorkspace.shared.isVoiceOverEnabled)
                            }
                            .prominentAccentButton().controlSize(.small)
                            .accessibilityLabel(l10n.tr("t3.secret.action"))
                            .accessibilityValue(t3.copied == .secret ? l10n.tr("ui.copied") : "")
                        }
                    } else {
                        note("t3.no_key")
                        note("t3.channel.detail")
                    }
                    if let problem = t3.problem { SettingsFieldError(l10n.tr(key(problem))) }
                    SettingsInfoRow(systemImage: "text.bubble", title: l10n.tr("t3.ask.title"), detail: l10n.tr("t3.ask.detail"))
                    copyRow(t3.prompt)
                    SettingsInfoRow(systemImage: "number", title: l10n.tr("t3.compare.title"), detail: l10n.tr("t3.compare.detail"))
                    Button(l10n.tr("mcp.card.close")) { t3.restart() }.controlSize(.small)
                }
            } header: {
                Text(l10n.tr("t3.title"))
            }
        }
    }

    private func copyRow(_ field: T3Connection.Field) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(l10n.tr(field.id)).font(.system(size: 11.5)).foregroundStyle(.secondary)
                Text(field.value).font(.system(size: 12, design: .monospaced)).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            let label = l10n.tr(t3.copied == .field(field.id) ? "ui.copied" : "t3.field.action")
            Button(label) { t3.copyField(field) }
                .controlSize(.small).fixedSize()
                .accessibilityLabel(label + " · " + l10n.tr(field.id))
        }
    }

    private func note(_ key: String) -> some View {
        Text(l10n.tr(key)).font(.system(size: 11.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private func key(_ problem: T3Connection.Problem) -> String {
        switch problem {
        case .notCopied: "t3.problem.not_copied"
        case .notSaved: "t3.problem.not_saved"
        case .notDeliberate: "t3.problem.not_deliberate"
        case .untrusted: "t3.problem.untrusted"
        case .notListening: "mcp.settings.not_listening.detail"
        case .entriesUnavailable: "t3.problem.entries"
        case .access(let issue): issue.detailKey
        }
    }
}
