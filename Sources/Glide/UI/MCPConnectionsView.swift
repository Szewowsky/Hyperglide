import AppKit
import GlideCore
import SwiftUI

extension MCPAccess.Problem {
    var detailKey: String {
        switch self {
        case .unavailable: "mcp.settings.problem.unavailable"
        case .reapprove: "mcp.settings.problem.reapprove"
        case .unconfirmed: "mcp.settings.problem.new_key"
        case .notSaved: "mcp.settings.problem.not_saved"
        }
    }
}

/// Settings of connected agents: what each may do, when it was last used and how to end it.
struct MCPConnectionsView: View {
    @ObservedObject var connections: MCPConnections
    /// Setting up T3 Code, above the list.
    var t3: T3Connection? = nil
    @ObservedObject private var l10n = AppLocalization.shared
    @State private var asked: MCPConnection?
    /// VoiceOver goes to “Tasks” of this connection.
    @AccessibilityFocusState private var focused: MCPConnection.ID?
    /// Tests bring their own; the system's panel then never opens.
    var pickFolder: @MainActor () async -> URL? = MCPConnectionsView.askForFolder
    var pickApp: @MainActor () async -> URL? = TaskAppsView.askForApp

    /// Where “Show permission” leads.
    private static let setup = "t3.setup"

    var body: some View {
        ScrollViewReader { form($0) }
    }

    private func form(_ scroll: ScrollViewProxy) -> some View {
        Form {
            if connections.isListening == false {
                Section {
                    SettingsStatusBanner(
                        symbol: "exclamationmark.triangle.fill", tone: .warning, headline: l10n.tr("mcp.settings.not_listening.title"),
                        detail: l10n.tr("mcp.settings.not_listening.detail"), actionTitle: l10n.tr("mcp.settings.problem.retry"),
                        onAction: { connections.start() })
                }
            }
            if let problem = connections.problem {
                Section {
                    SettingsStatusBanner(
                        symbol: "exclamationmark.triangle.fill", tone: .warning, headline: l10n.tr("mcp.settings.problem.title"),
                        detail: l10n.tr(problem.detailKey),
                        actionTitle: l10n.tr(problem == .notSaved || problem == .unavailable ? "mcp.settings.problem.retry" : "mcp.settings.problem.understood"),
                        onAction: { connections.saveAgain() })
                }
            }
            if let remote = connections.remote {
                RemoteAccessView(remote: remote, onShowConsent: { showConsent(scroll) }, pickApp: pickApp)
            }
            if let apps = connections.taskApps { TaskAppsView(model: apps, pickApp: pickApp) }
            if let t3 {
                T3SetupView(t3: t3, accessProblem: connections.problem).id(Self.setup)
                // T3 keeps the greeting of the previous helper, so the first call after an update may fail. Of every helper it
                // starts: a one-time connection may have left nothing in the list by then.
                Section {
                    SettingsInfoRow(systemImage: "arrow.clockwise", title: l10n.tr("t3.after_update.title"), detail: l10n.tr("t3.after_update.detail"))
                }
                MCPCommandGuideView(helper: t3.helper)
            }
            if connections.connections.isEmpty {
                Section {
                    SettingsInfoRow(systemImage: "link", title: l10n.tr("mcp.settings.empty.title"), detail: l10n.tr("mcp.settings.empty.detail"))
                }
            } else {
                ForEach(connections.connections) { section($0) }
                Section {} footer: { SettingsFooterText(l10n.tr("mcp.settings.footer")) }
            }
        }
        .settingsForm()
        .inWindowHintHost()
        .onAppear { connections.taskApps?.appear() }
        .alert(l10n.format("mcp.settings.disconnect.question", asked.map(name) ?? ""), isPresented: Binding(get: { asked != nil }, set: { if !$0 { asked = nil } }),
               presenting: asked) { connection in
            Button(l10n.tr("provider.key.cancel"), role: .cancel) {}
            Button(l10n.tr("mcp.settings.disconnect"), role: .destructive) { connections.disconnect(connection.id) }
        } message: { _ in Text(l10n.tr("mcp.settings.disconnect.detail")) }
    }

    private func showConsent(_ scroll: ScrollViewProxy) {
        if let connection = connections.connections.first(where: { $0.isApproved && $0.admits(.tasks) }) {
            scroll.scrollTo(connection.id, anchor: .center)
            focused = connection.id
        } else {
            scroll.scrollTo(Self.setup, anchor: .center)
        }
    }

    private func name(_ connection: MCPConnection) -> String { connection.name ?? l10n.tr("mcp.settings.unnamed") }

    private func section(_ connection: MCPConnection) -> some View {
        Section {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(name(connection)).font(.system(size: 13, weight: .medium))
                    Text(status(connection)).font(.system(size: 11.5)).foregroundStyle(.secondary)
                    Text(lastUsed(connection)).font(.system(size: 11.5)).foregroundStyle(.secondary)
                }
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityElement(children: .combine)
                Spacer(minLength: 8)
                Button(l10n.tr(isProfile(connection) ? "mcp.settings.forget" : "mcp.settings.disconnect"), role: .destructive) { disconnect(connection) }
                    .controlSize(.small)
                    .accessibilityLabel("\(l10n.tr(isProfile(connection) ? "mcp.settings.forget" : "mcp.settings.disconnect")): \(name(connection))")
            }
            if connection.isApproved {
                ForEach(connections.offered.filter(connection.admits), id: \.self) { grant in
                    Toggle(isOn: Binding(get: { connection.grants.contains(grant) }, set: { set(grant, $0, for: connection.id) })) {
                        Text(grant.title).font(.system(size: 13))
                        Text(grant.detail).font(.system(size: 11.5))
                    }
                    .modifier(TasksConsent(connection: grant == .tasks ? connection.id : nil, focused: $focused))
                }
                if connection.projects == .all {
                    Text(l10n.tr("t3.scope")).font(.system(size: 11.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                if connection.grants.contains(.shelf), connections.offered.contains(.shelf) { folder(connection) }
            }
        }
    }

    // MARK: The folder for images

    @ViewBuilder
    private func folder(_ connection: MCPConnection) -> some View {
        MCPFolderRow(folder: connection.folder, name: name(connection)) { pick(for: connection.id) } onStop: {
            connections.stopSharingFolder(with: connection.id)
        }
        if let question = connections.folderQuestion, question.connection == connection.id { ask(question, name(connection)) }
        if let problem = connections.folderProblem, problem.connection == connection.id {
            SettingsFieldError(l10n.tr(text(of: problem.reason)))
        }
    }

    private func text(of reason: MCPConnections.FolderProblem.Reason) -> String {
        switch reason {
        case .unreadable: "mcp.folder.problem.unreadable"
        case .tooBroad: "mcp.folder.problem.too_broad"
        case .changed: "mcp.folder.problem.changed"
        }
    }

    /// In the list and not in an alert: Return would approve there.
    private func ask(_ question: MCPConnections.FolderQuestion, _ name: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "questionmark.circle.fill").foregroundStyle(Color.uiNotice).accessibilityHidden(true)
                Text(l10n.format("mcp.folder.question", name)).font(.system(size: 13, weight: .medium)).accessibilityAddTraits(.isHeader)
            }
            Text(MCPFolderRow.shown(question.folder)).font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
            Text(l10n.format("mcp.folder.warning", name)).font(.system(size: 11.5)).foregroundStyle(.secondary)
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                Button(l10n.tr("provider.key.cancel")) { connections.declineProposedFolder() }
                Button(l10n.tr("mcp.folder.share")) {
                    connections.shareProposedFolder(input: NSApp?.currentEvent.map(DeliberateDecisionInput.init(event:)),
                                                    now: ProcessInfo.processInfo.systemUptime, voiceOver: NSWorkspace.shared.isVoiceOverEnabled)
                }
                .prominentAccentButton()
            }
            .controlSize(.small)
        }
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .contain)
        .onAppear { AccessibilityNotification.Announcement(l10n.format("mcp.folder.question", name)).post() }
    }

    private func pick(for id: MCPConnection.ID) {
        Task {
            guard let folder = await pickFolder() else { return }
            connections.propose(folder, for: id, now: ProcessInfo.processInfo.systemUptime)
        }
    }

    private static func askForFolder() async -> URL? {
        guard let window = NSApp?.keyWindow else { return nil }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = L10n.tr("mcp.folder.panel.choose")
        panel.message = L10n.tr("mcp.folder.panel.message")
        panel.sharingType = .none
        return await withCheckedContinuation { continuation in
            panel.beginSheetModal(for: window) { continuation.resume(returning: $0 == .OK ? panel.url : nil) }
        }
    }

    private func set(_ grant: MCPGrant, _ isOn: Bool, for id: MCPConnection.ID) {
        connections.set(grant, isOn, for: id, input: NSApp?.currentEvent.map(DeliberateDecisionInput.init(event:)),
                        now: ProcessInfo.processInfo.systemUptime, voiceOver: NSWorkspace.shared.isVoiceOverEnabled)
    }

    private func isProfile(_ connection: MCPConnection) -> Bool { if case .profile = connection.id { true } else { false } }

    /// Only a permanent connection asks first: its secret can't be brought back.
    private func disconnect(_ connection: MCPConnection) {
        if case .permanent = connection.id { asked = connection } else { connections.disconnect(connection.id) }
    }

    private func status(_ connection: MCPConnection) -> String {
        switch connection.id {
        // Approved isn't connected yet: the client has to get an answer first.
        case .channel where connection.liveChannels == 0, .permanent where connection.isApproved && connection.liveChannels == 0:
            l10n.tr(connection.openChannels > 0 ? "mcp.settings.status.waiting" : "mcp.settings.status.idle")
        case .channel: l10n.tr("mcp.settings.status.channel")
        case .profile: l10n.tr("mcp.settings.status.profile")
        // No session will show a code for it.
        case .permanent where !connection.isApproved && connection.projects == .selected:
            l10n.tr("t3.unsupported.title") + ". " + l10n.tr("t3.unsupported.detail")
        case .permanent where !connection.isApproved: l10n.tr("mcp.settings.status.unapproved")
        case .permanent: l10n.format("mcp.settings.status.permanent", String(connection.liveChannels))
        }
    }

    private func lastUsed(_ connection: MCPConnection) -> String {
        guard let date = connection.lastUsed else { return l10n.tr("mcp.settings.never_used") }
        return l10n.format("mcp.settings.last_used", date.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened).locale(l10n.language.locale)))
    }
}

/// The switch “Show permission” leads to. The others stay as they are.
private struct TasksConsent: ViewModifier {
    /// nil for another consent.
    let connection: MCPConnection.ID?
    let focused: AccessibilityFocusState<MCPConnection.ID?>.Binding

    func body(content: Content) -> some View {
        if let connection { content.id(connection).accessibilityFocused(focused, equals: connection) } else { content }
    }
}

/// Which folder a connection may take images from. Without one nothing can be imported and no path is told.
private struct MCPFolderRow: View {
    let folder: MCPFolder?
    /// Of the connection, for VoiceOver.
    let name: String
    let onPick: () -> Void
    let onStop: () -> Void
    @ObservedObject private var l10n = AppLocalization.shared
    @State private var isGone = false

    static func shown(_ folder: MCPFolder) -> String { SkillDocument.markInvisibleCharacters(in: folder.path) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(l10n.tr("mcp.folder.title")).font(.system(size: 13))
                if let folder { Text(Self.shown(folder)).font(.system(size: 12, design: .monospaced)).textSelection(.enabled) }
                Text(l10n.tr(folder == nil ? "mcp.folder.none" : "mcp.folder.shared")).font(.system(size: 11.5)).foregroundStyle(.secondary)
            }
            if isGone { SettingsFieldError(l10n.tr("mcp.folder.problem.changed")) }
            HStack(spacing: 8) {
                button(folder == nil ? "mcp.folder.choose" : "mcp.folder.change", onPick)
                if folder != nil { button("mcp.folder.stop", onStop) }
            }
            .controlSize(.small)
        }
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .contain)
        .task(id: folder) {
            isGone = false
            guard let folder else { return }
            // A disk may be slow to answer.
            isGone = await Task.detached { !folder.isCurrent }.value
        }
    }

    private func button(_ key: String, _ action: @escaping () -> Void) -> some View {
        Button(l10n.tr(key), action: action).accessibilityLabel("\(l10n.tr(key)): \(name)")
    }
}
