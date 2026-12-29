import AppKit
import GlideCore
import SwiftUI
import UniformTypeIdentifiers

extension ClosedApps.Reason {
    var detailKey: String {
        switch self {
        case .agent: "tasks.apps.refused.agent"
        case .terminal: "tasks.apps.refused.terminal"
        case .editor: "tasks.apps.refused.editor"
        case .browser: "tasks.apps.refused.browser"
        case .webApp: "tasks.apps.refused.web_app"
        case .web: "tasks.apps.refused.web"
        case .system: "tasks.apps.refused.system"
        case .passwords: "tasks.apps.refused.passwords"
        case .automation: "tasks.apps.refused.automation"
        case .remoteScreen: "tasks.apps.refused.remote_screen"
        }
    }
}

extension TaskApps.Refusal {
    var detailKey: String {
        switch reason {
        case .closed(let reason): reason.detailKey
        case .unreadable: "tasks.apps.refused.unreadable"
        case .notSaved: "tasks.apps.refused.not_saved"
        }
    }
}

extension TaskApps.Failure {
    var detailKey: String {
        switch reason {
        case .denied: "tasks.apps.check.denied"
        case .unanswered: "tasks.apps.check.unanswered"
        case .otherCopy: "tasks.apps.check.other_copy"
        }
    }
}

/// The apps tasks from agents may work in, as sections of “Agents” in Settings.
struct TaskAppsView: View {
    @ObservedObject var model: TaskApps
    /// Tests bring their own; the system's panel then never opens.
    var pickApp: @MainActor () async -> URL? = TaskAppsView.askForApp
    @ObservedObject private var screenshots = ScreenshotSwitches.shared
    @ObservedObject private var l10n = AppLocalization.shared

    var body: some View {
        Section {
            if model.apps.isEmpty, model.refusal == nil {
                empty
            } else {
                if model.areAllUnchecked { allUnchecked }
                ForEach(model.apps) { row($0) }
                if let refusal = model.refusal { refused(refusal) }
            }
            if model.isUnsaved { SettingsFieldError(l10n.tr("tasks.apps.not_saved")) }
            if !model.apps.isEmpty || model.refusal != nil {
                Button(l10n.tr(model.refusal == nil ? "tasks.apps.add" : "tasks.apps.add.other"), action: add).controlSize(.small)
            }
        } header: {
            Text(l10n.tr("tasks.apps.title"))
        } footer: {
            if model.apps.contains(where: { $0.state == .ready }) { SettingsFooterText(l10n.tr("tasks.apps.footer")) }
        }
        Section {
            SettingsInfoRow(systemImage: "lock", title: l10n.tr("tasks.apps.closed.title"), detail: l10n.tr("tasks.apps.closed.detail"))
                .accessibilityElement(children: .combine)
        }
    }

    private var empty: some View {
        VStack(spacing: 6) {
            Image(systemName: "square.grid.2x2").font(.system(size: 26)).foregroundStyle(SettingsTheme.inkSecondary).accessibilityHidden(true)
            Text(l10n.tr("tasks.apps.empty.title")).font(.system(size: 13, weight: .semibold))
            Text(l10n.tr("tasks.apps.empty.detail")).font(.system(size: 11.5)).foregroundStyle(.secondary).frame(maxWidth: 300)
            Button(l10n.tr("tasks.apps.add"), action: add).prominentAccentButton().padding(.top, 8)
        }
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity)
    }

    private var allUnchecked: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Color.uiNotice).accessibilityHidden(true)
            Text(l10n.tr("tasks.apps.all_unchecked")).fixedSize(horizontal: false, vertical: true)
        }
        .font(.system(size: 13))
    }

    // MARK: One app

    private func row(_ app: AllowedApps.App) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 12) {
                icon(app.id)
                VStack(alignment: .leading, spacing: 2) {
                    Text(app.name).font(.system(size: 13, weight: .medium))
                    state(of: app)
                    // Apps that can't have tasks have no card either.
                    if app.state == .ready || app.state == .unchecked, !screenshots.list.allowsPictures(of: app.id) {
                        note("tasks.apps.no_screenshots")
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityElement(children: .combine)
                Spacer(minLength: 0)
                if app.state == .unchecked { TaskAppCheckButton(model: model, app: app) }
                Button { model.remove(app.id) } label: {
                    Image(systemName: "xmark").font(.system(size: 11, weight: .medium)).frame(width: 24, height: 24).contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .tint(SettingsTheme.inkSecondary)
                .accessibilityLabel(l10n.format("tasks.apps.remove.named", app.name))
            }
            // Under the whole row: beside the buttons it would break into many lines.
            if let failure = failure(of: app) { SettingsFieldError(l10n.tr(failure.detailKey)).padding(.leading, 40) }
        }
    }

    private func failure(of app: AllowedApps.App) -> TaskApps.Failure? { app.state == .unchecked && model.failure?.id == app.id ? model.failure : nil }

    @ViewBuilder
    private func icon(_ id: String?) -> some View {
        Group {
            if let image = id.flatMap(model.icon) {
                Image(nsImage: image).resizable()
            } else {
                Image(systemName: "app.dashed").font(.system(size: 20)).foregroundStyle(SettingsTheme.inkSecondary)
            }
        }
        .frame(width: 28, height: 28)
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private func state(of app: AllowedApps.App) -> some View {
        switch app.state {
        case .ready:
            // Without a check there is nothing to say: the general consent of macOS covers every app.
            if model.list.needsCheck { sign("checkmark.circle.fill", .green, "tasks.apps.checked") }
        case .unchecked:
            sign("circle.dashed", .uiNotice, "tasks.apps.unchecked")
            if failure(of: app) == nil { note("tasks.apps.unchecked.detail") }
        case .closed(let reason):
            sign("lock.fill", .uiNotice, "tasks.apps.closed.sign")
            note(reason.detailKey)
        case .missing:
            sign("questionmark.circle.fill", .uiNotice, "tasks.apps.missing")
        }
    }

    private func sign(_ symbol: String, _ color: Color, _ key: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: symbol).foregroundStyle(color).accessibilityHidden(true)
            Text(l10n.tr(key)).foregroundStyle(.secondary)
        }
        .font(.system(size: 11.5, weight: .medium))
    }

    private func note(_ key: String) -> some View {
        Text(l10n.tr(key)).font(.system(size: 11.5)).foregroundStyle(.secondary)
    }

    private func refused(_ refusal: TaskApps.Refusal) -> some View {
        HStack(alignment: .top, spacing: 12) {
            icon(refusal.id)
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red).accessibilityHidden(true)
                    Text(l10n.format("tasks.apps.refused.title", refusal.name))
                }
                .font(.system(size: 13, weight: .medium))
                note(refusal.detailKey)
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: Choosing

    fileprivate static var input: DeliberateDecisionInput? { NSApp?.currentEvent.map(DeliberateDecisionInput.init(event:)) }

    private func add() { Self.add(to: model, pickApp) }

    static func add(to model: TaskApps, _ pickApp: @escaping @MainActor () async -> URL?) {
        guard TaskApps.admits(input, now: ProcessInfo.processInfo.systemUptime, voiceOver: NSWorkspace.shared.isVoiceOverEnabled) else { return }
        Task {
            guard let app = await pickApp() else { return }
            model.add(app)
        }
    }

    static func askForApp() async -> URL? {
        guard let window = NSApp?.keyWindow else { return nil }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.applicationBundle]
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        panel.prompt = L10n.tr("tasks.apps.panel.choose")
        panel.message = L10n.tr("tasks.apps.panel.message")
        panel.sharingType = .none
        return await withCheckedContinuation { continuation in
            panel.beginSheetModal(for: window) { continuation.resume(returning: $0 == .OK ? panel.url : nil) }
        }
    }
}

/// Starts an app and asks macOS about it, or stops that.
struct TaskAppCheckButton: View {
    @ObservedObject var model: TaskApps
    let app: AllowedApps.App
    @ObservedObject private var l10n = AppLocalization.shared

    var body: some View {
        if model.checked == app.id {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small).accessibilityLabel(l10n.format("tasks.apps.checking.named", app.name))
                Button(l10n.tr("provider.key.cancel")) { model.stopChecking() }
                    .controlSize(.small)
                    .accessibilityLabel("\(l10n.tr("provider.key.cancel")): \(app.name)")
            }
        } else {
            Button(l10n.tr("tasks.apps.check")) {
                model.openAndCheck(app.id, input: TaskAppsView.input, now: ProcessInfo.processInfo.systemUptime, voiceOver: NSWorkspace.shared.isVoiceOverEnabled)
            }
            .controlSize(.small)
            .fixedSize()
            .disabled(model.checked != nil)
            .accessibilityLabel(l10n.format("tasks.apps.check.named", app.name))
        }
    }
}
