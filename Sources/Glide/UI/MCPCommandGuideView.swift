import GlideCore
import SwiftUI

enum MCPCommandGuide: String, CaseIterable {
    case claudeCode = "Claude Code"
    case codex = "Codex"

    var check: String {
        switch self {
        case .claudeCode: "claude mcp get hyperglide"
        case .codex: "codex mcp get hyperglide"
        }
    }

    var remove: String {
        switch self {
        case .claudeCode: "claude mcp remove --scope user hyperglide"
        case .codex: "codex mcp remove hyperglide"
        }
    }

    func add(helper: URL) -> String? {
        guard helper.isFileURL, helper.path.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        let quoted = "'" + helper.path.replacingOccurrences(of: "'", with: #"'\''"#, options: .literal) + "'"
        switch self {
        case .claudeCode:
            return "claude mcp add --scope user hyperglide -- \(quoted)"
        case .codex:
            // Codex 0.180.0 silently replaces an entry. Only its exact missing-name response permits a write.
            return #"if [ "$(\#(check) 2>&1)" = "Error: No MCP server named 'hyperglide' found." ]; then codex mcp add hyperglide -- \#(quoted); else \#(check); fi"#
        }
    }
}

/// A section of the Agents form. Only the user runs the commands, in a local Terminal.
struct MCPCommandGuideView: View {
    let helper: URL
    @State var isExpanded = false
    @State var client: MCPCommandGuide = .claudeCode
    @State var showsManagement = false
    var copyText: @MainActor (String) -> Void = SettingsCommandClipboard.writeToPasteboard
    @ObservedObject private var l10n = AppLocalization.shared

    var body: some View {
        Section {
            DisclosureGroup(l10n.tr("mcp.guide.title"), isExpanded: $isExpanded) {
                instructions
            }
        }
    }

    @ViewBuilder
    private var instructions: some View {
        VStack(alignment: .leading, spacing: 8) {
            SettingsFooterText(l10n.tr("mcp.guide.t3"))
            Picker(l10n.tr("mcp.guide.client"), selection: $client) {
                ForEach(MCPCommandGuide.allCases, id: \.self) { Text($0.rawValue) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
        }
        if let command = client.add(helper: helper) {
            VStack(alignment: .leading, spacing: 8) {
                SettingsInfoRow(systemImage: "1.circle", title: l10n.tr("mcp.guide.terminal"), detail: l10n.tr("mcp.guide.scope"))
                snippet(command, "mcp.guide.copy.add").padding(.leading, 36)
                if client == .codex {
                    SettingsFooterText(l10n.tr("mcp.guide.codex.warning")).padding(.leading, 36)
                }
            }
            VStack(alignment: .leading, spacing: 8) {
                SettingsInfoRow(systemImage: "2.circle", title: l10n.format("mcp.guide.chat", client.rawValue),
                                detail: l10n.tr("mcp.guide.send"))
                snippet(l10n.tr("mcp.guide.prompt"), "mcp.guide.copy.prompt").padding(.leading, 36)
            }
            SettingsInfoRow(systemImage: "3.circle", title: l10n.tr("mcp.guide.compare"), detail: l10n.tr("mcp.guide.duration"))
            DisclosureGroup(l10n.tr("mcp.guide.manage"), isExpanded: $showsManagement) {
                VStack(alignment: .leading, spacing: 8) {
                    SettingsFooterText(l10n.tr(client == .claudeCode ? "mcp.guide.check.claude" : "mcp.guide.check.codex"))
                    snippet(client.check, "mcp.guide.copy.check")
                    SettingsFooterText(l10n.tr("mcp.guide.remove"))
                    snippet(client.remove, "mcp.guide.copy.remove")
                }
            }
        } else {
            SettingsFieldError(l10n.tr("mcp.guide.path"))
        }
    }

    private func snippet(_ command: String, _ key: String) -> some View {
        UICommandSnippet(command: command, lineLimit: nil, copyLabel: l10n.format(key, client.rawValue), copyText: copyText)
            .id(command)
    }
}
