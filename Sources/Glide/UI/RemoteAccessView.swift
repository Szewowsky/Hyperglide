import AppKit
import GlideCore
import SwiftUI

/// Remote access in “Agents” in Settings: what is missing, for how long to turn it on, or how much of it is left.
struct RemoteAccessView: View {
    @ObservedObject var remote: RemoteAccess
    @ObservedObject private var taskApps: TaskApps
    /// Shows the consent of T3 Code, or how to connect it. Changes nothing.
    private let onShowConsent: () -> Void
    private let pickApp: @MainActor () async -> URL?
    @State private var length = RemoteAccess.Length.hour
    @ObservedObject private var l10n = AppLocalization.shared

    init(remote: RemoteAccess, onShowConsent: @escaping () -> Void = {}, pickApp: @escaping @MainActor () async -> URL? = TaskAppsView.askForApp) {
        self.remote = remote
        taskApps = remote.taskApps
        self.onShowConsent = onShowConsent
        self.pickApp = pickApp
    }

    var body: some View {
        Section {
            if !remote.isAvailable {
                Text(l10n.tr("remote.unreleased")).font(.system(size: 13)).fixedSize(horizontal: false, vertical: true)
            } else if let status = remote.status {
                on(status)
                effects
            } else if remote.missing.isEmpty {
                choice
                effects
            } else {
                missing
            }
        } header: {
            HStack {
                Text(l10n.tr("remote.title"))
                Spacer()
                state
            }
        } footer: {
            if remote.status != nil { SettingsFooterText(l10n.tr("remote.turn_off.detail")) }
        }
        // What nobody reports: the consent of macOS and the model may have changed while the user was elsewhere.
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in remote.conditionsChanged() }
        .onAppear { remote.appear() }
    }

    private var state: some View {
        let isOn = remote.status != nil
        return HStack(spacing: 5) {
            Image(systemName: isOn ? "checkmark.circle.fill" : "minus.circle").foregroundStyle(isOn ? .green : SettingsTheme.inkSecondary).accessibilityHidden(true)
            Text(l10n.tr(isOn ? "remote.on" : "remote.off")).foregroundStyle(.secondary)
        }
        .font(.system(size: 11.5, weight: .medium))
        .accessibilityElement(children: .combine)
    }

    // MARK: On

    private func on(_ status: RemoteAccess.Status) -> some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(status.minutesLeft.map { l10n.plural("remote.left", $0) } ?? l10n.tr("remote.length.until_off"))
                    .font(.system(size: 21, weight: .semibold)).tracking(-0.2).monospacedDigit()
                note(ends(at: remote.endDate))
            }
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityElement(children: .combine)
            Spacer(minLength: 0)
            Button(l10n.tr("remote.turn_off")) { remote.turnOff() }.accessibilityLabel(l10n.tr("remote.turn_off.a11y"))
        }
    }

    private func ends(at date: Date?) -> String {
        guard let date else { return l10n.tr("remote.ends.until_off") }
        return l10n.format("remote.ends.at", date.formatted(Date.FormatStyle(date: .omitted, time: .shortened).locale(l10n.language.locale)))
    }

    // MARK: Turning it on

    private var choice: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(l10n.tr("remote.length")).font(.system(size: 13, weight: .medium)).accessibilityHidden(true)
            Picker(l10n.tr("remote.length"), selection: $length) {
                ForEach(RemoteAccess.Length.allCases, id: \.self) { Text(title(of: $0)).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            HStack(alignment: .center, spacing: 10) {
                // The hour moves while the window is open.
                TimelineView(.everyMinute) { _ in note(ends(at: remote.endDate(of: length))) }
                Spacer(minLength: 0)
                Button(l10n.tr("remote.turn_on")) {
                    remote.turnOn(length, input: Self.input, now: ProcessInfo.processInfo.systemUptime, voiceOver: NSWorkspace.shared.isVoiceOverEnabled)
                }
                .prominentAccentButton()
                .fixedSize()
            }
            if let problem = remote.problem { SettingsFieldError(l10n.tr(problem.detailKey)) }
        }
    }

    private func title(of length: RemoteAccess.Length) -> String {
        switch length {
        case .hour: l10n.tr("remote.length.hour")
        case .eightHours: l10n.tr("remote.length.eight")
        case .untilOff: l10n.tr("remote.length.until_off")
        }
    }

    private var effects: some View {
        VStack(alignment: .leading, spacing: 8) {
            effect(RemoteAccessSign.symbol, l10n.format("remote.effect.start", remote.apps.filter { $0.state == .ready }.map(\.name).joined(separator: ", ")))
            effect("display", l10n.tr("remote.effect.screen"))
            effect("hand.point.up.left", l10n.tr("remote.effect.step"))
            effect("computermouse", l10n.tr("remote.effect.mouse"))
        }
        .padding(.vertical, 2)
    }

    private func effect(_ symbol: String, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: symbol).font(.system(size: 13)).foregroundStyle(SettingsTheme.inkSecondary).frame(width: 18).accessibilityHidden(true)
            Text(text).font(.system(size: 12.5)).fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: Missing

    @ViewBuilder
    private var missing: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Color.uiNotice).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(l10n.plural("remote.missing", remote.missing.count)).font(.system(size: 13, weight: .semibold))
                note(l10n.tr("remote.missing.detail"))
            }
        }
        .accessibilityElement(children: .combine)
        ForEach(remote.missing, id: \.self) { row($0) }
        let met = RemoteAccess.Condition.allCases.filter { !remote.missing.contains($0) }
        if !met.isEmpty {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).accessibilityHidden(true)
                note(l10n.format("remote.ready", met.map(name).joined(separator: ", ")))
            }
            .accessibilityElement(children: .combine)
        }
    }

    private func name(_ condition: RemoteAccess.Condition) -> String {
        switch condition {
        case .consent: l10n.tr("remote.ready.consent")
        // Before macOS 27.3 there is nothing to check.
        case .app: l10n.tr(taskApps.list.needsCheck ? "remote.ready.app" : "remote.ready.app.allowed")
        case .model: l10n.tr("remote.ready.model")
        case .control: l10n.tr("remote.ready.control")
        case .asking: l10n.tr("remote.ready.asking")
        }
    }

    @ViewBuilder
    private func row(_ condition: RemoteAccess.Condition) -> some View {
        switch condition {
        case .consent:
            if remote.isConnected {
                row("remote.missing.consent", l10n.tr("remote.missing.consent.detail")) { button("remote.missing.consent.action", onShowConsent) }
            } else {
                row("remote.missing.consent", l10n.tr("remote.missing.connection.detail")) { button("remote.missing.connection.action", onShowConsent) }
            }
        case .app:
            if let app = remote.apps.first(where: { $0.state == .unchecked }) {
                row("remote.missing.unchecked", l10n.format("remote.missing.unchecked.detail", app.name)) { TaskAppCheckButton(model: taskApps, app: app) }
            } else {
                row("remote.missing.app", l10n.tr(remote.apps.isEmpty ? "remote.missing.app.detail" : "remote.missing.app.unusable")) {
                    button("tasks.apps.add") { TaskAppsView.add(to: taskApps, pickApp) }
                }
            }
        case .model:
            row("remote.missing.model", l10n.tr("remote.missing.model.detail")) { button("remote.missing.model.action") { remote.host.show(.ai) } }
        case .control:
            row("remote.missing.control", l10n.tr("remote.missing.control.detail")) { button("remote.missing.control.action") { remote.host.show(.permissions) } }
        case .asking:
            row("remote.missing.asking", l10n.tr("remote.missing.asking.detail")) {
                button("remote.missing.asking.action") {
                    remote.stopAsking(input: Self.input, now: ProcessInfo.processInfo.systemUptime, voiceOver: NSWorkspace.shared.isVoiceOverEnabled)
                }
            }
        }
    }

    private func row(_ title: String, _ detail: String, @ViewBuilder action: () -> some View) -> some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(l10n.tr(title)).font(.system(size: 13, weight: .medium))
                note(detail)
            }
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityElement(children: .combine)
            Spacer(minLength: 0)
            action()
        }
    }

    private func button(_ key: String, _ action: @escaping () -> Void) -> some View {
        Button(l10n.tr(key), action: action).controlSize(.small).fixedSize()
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.system(size: 11.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private static var input: DeliberateDecisionInput? { NSApp?.currentEvent.map(DeliberateDecisionInput.init(event:)) }
}

extension RemoteAccess.Problem {
    var detailKey: String {
        switch self {
        case .macNotOpen: "remote.problem.mac"
        case .screenNotKept: "remote.problem.screen"
        case .inputNotWatched: "remote.problem.input"
        }
    }
}

/// The sign of remote access, the same in Settings, beside the orb and in the menu bar.
enum RemoteAccessSign {
    static let symbol = "iphone.radiowaves.left.and.right"
}
