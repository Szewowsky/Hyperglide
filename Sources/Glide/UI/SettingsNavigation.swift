import Foundation
import GlideCore

/// The wordmark shown in the Settings window title and at the top of its sidebar. Spelled exactly like this.
enum SettingsBrand {
    static let wordmark = Brand.name
}

/// Top-level sections in the Settings sidebar.
enum SettingsSection: String, CaseIterable, Identifiable, Hashable {
    case appearance
    case ai
    case voice
    case shortcuts
    case commands
    case astraClips
    case behavior
    case permissions
    /// Only where agents can be connected (`SettingsNavigationModel.sections`), so it isn't in `allCases`.
    case agents

    static let allCases: [SettingsSection] = [.appearance, .ai, .voice, .shortcuts, .commands, .astraClips, .behavior, .permissions]

    var id: String { rawValue }

    var title: String {
        switch self {
        case .appearance: return L10n.tr("settings.section.appearance.title")
        case .ai: return L10n.tr("settings.section.ai.title")
        case .voice: return L10n.tr("settings.section.voice.title")
        case .shortcuts: return L10n.tr("settings.section.shortcuts.title")
        case .commands: return L10n.tr("settings.section.commands.title")
        case .astraClips: return L10n.tr("settings.section.astra_clips.title")
        case .behavior: return L10n.tr("settings.section.behavior.title")
        case .permissions: return L10n.tr("settings.section.permissions.title")
        case .agents: return L10n.tr("settings.section.agents.title")
        }
    }

    var subtitle: String {
        switch self {
        case .appearance: return L10n.tr("settings.section.appearance.subtitle")
        case .ai: return L10n.tr("settings.section.ai.subtitle")
        case .voice: return L10n.tr("settings.section.voice.subtitle")
        case .shortcuts: return L10n.tr("settings.section.shortcuts.subtitle")
        case .commands: return L10n.tr("settings.section.commands.subtitle")
        case .astraClips: return L10n.tr("settings.section.astra_clips.subtitle")
        case .behavior: return L10n.tr("settings.section.behavior.subtitle")
        case .permissions: return L10n.tr("settings.section.permissions.subtitle")
        case .agents: return L10n.tr("settings.section.agents.subtitle.tasks")
        }
    }

    var systemImage: String {
        switch self {
        case .appearance: return "paintpalette"
        case .ai: return "cpu"
        case .voice: return "waveform"
        case .shortcuts: return "command"
        case .commands: return "text.quote"
        case .astraClips: return "record.circle"
        case .behavior: return "slider.horizontal.3"
        case .permissions: return "lock"
        case .agents: return "link"
        }
    }

    /// 1-based keyboard shortcut index (`⌘1`…`⌘8`, `⌘9` for the section after them).
    var shortcutNumber: Int {
        (Self.allCases.firstIndex(of: self) ?? Self.allCases.count) + 1
    }

    static func section(forShortcutNumber number: Int) -> SettingsSection? {
        let index = number - 1
        guard allCases.indices.contains(index) else { return nil }
        return allCases[index]
    }

    func stepped(by delta: Int, in all: [SettingsSection] = allCases) -> SettingsSection {
        guard let current = all.firstIndex(of: self), !all.isEmpty else { return self }
        let next = min(max(current + delta, 0), all.count - 1)
        return all[next]
    }
}

/// Target within the AI Settings section when opened from the bar, setup hints, or shortcuts.
enum SettingsAITarget: Equatable, Sendable {
    case overview
    case catalog
    case connections
    case limit
    case provider(String)
}

/// Coordinates active section selection and cancels any in-progress shortcut recording when switching tabs.
@MainActor
final class SettingsNavigationModel: ObservableObject {
    @Published var selectedSection: SettingsSection
    /// In the order of the sidebar.
    let sections: [SettingsSection]

    init(initialSection: SettingsSection = .ai, hasAgents: Bool = false) {
        self.selectedSection = initialSection
        sections = SettingsSection.allCases + (hasAgents ? [.agents] : [])
    }

    func select(_ section: SettingsSection, canceling shortcuts: ShortcutCenter?) {
        guard section != selectedSection else { return }
        shortcuts?.recorder.stop()
        selectedSection = section
    }

    func moveSelection(by delta: Int, canceling shortcuts: ShortcutCenter?) {
        select(selectedSection.stepped(by: delta, in: sections), canceling: shortcuts)
    }

    @discardableResult
    func selectShortcutNumber(_ number: Int, canceling shortcuts: ShortcutCenter?) -> Bool {
        guard let target = sections.first(where: { $0.shortcutNumber == number }) else { return false }
        select(target, canceling: shortcuts)
        return true
    }
}

/// Structured readiness state for Astra Clips so Settings can explain blockers (such as Sonnet being active)
/// and offer direct one-click fixes.
struct SettingsAstraClipSummary: Equatable {
    enum Tone: Equatable {
        case ready
        case needsSwitchToAstra
        case blocked
        case off
    }

    enum QuickAction: Equatable {
        case switchToAstra
        case enableScreenshots
        case enableCodexImages
        case openShortcuts
    }

    let tone: Tone
    let badgeText: String
    let headline: String
    let detail: String
    let activeModelLabel: String
    let shortcutLabel: String
    let quickAction: QuickAction?

    /// Longest clip: recording stops and the clip is sent on its own after this many seconds.
    static var maxClipSeconds: Int {
        Int(AstraCapture.defaultMaxDuration.components.seconds)
    }

    @MainActor
    static func evaluate(settings: AppSettings, shortcuts: ShortcutCenter) -> SettingsAstraClipSummary {
        let modelLabel = ModelChoice.named(settings.model).menuTitle
        let keyLabel = settings.astraClipHotKey?.displayName ?? L10n.tr("settings.astra.value.off")

        if !settings.astraClipConsent {
            let detail: String
            let action: QuickAction?
            if !settings.isAstraClipModelSelected {
                detail = L10n.format("settings.astra.summary.off_detail_switch", modelLabel)
                action = .switchToAstra
            } else {
                detail = L10n.format("settings.astra.summary.off_detail_ready", keyLabel)
                action = nil
            }
            return SettingsAstraClipSummary(
                tone: .off,
                badgeText: L10n.tr("settings.astra.summary.off_badge"),
                headline: L10n.tr("settings.astra.summary.off_headline"),
                detail: detail,
                activeModelLabel: modelLabel,
                shortcutLabel: keyLabel,
                quickAction: action
            )
        }

        if !settings.isAstraClipModelSelected {
            return SettingsAstraClipSummary(
                tone: .needsSwitchToAstra,
                badgeText: L10n.tr("settings.astra.summary.needs_astra_badge"),
                headline: L10n.tr("settings.astra.summary.needs_astra_headline"),
                detail: L10n.format("settings.astra.summary.needs_astra_detail", modelLabel),
                activeModelLabel: modelLabel,
                shortcutLabel: keyLabel,
                quickAction: .switchToAstra
            )
        }

        if settings.screenshotPolicy == .never {
            return SettingsAstraClipSummary(
                tone: .blocked,
                badgeText: L10n.tr("settings.astra.summary.screenshots_badge"),
                headline: L10n.tr("settings.astra.summary.screenshots_headline"),
                detail: L10n.tr("settings.astra.summary.screenshots_detail"),
                activeModelLabel: modelLabel,
                shortcutLabel: keyLabel,
                quickAction: .enableScreenshots
            )
        }

        if !settings.codexAcceptsImages {
            return SettingsAstraClipSummary(
                tone: .blocked,
                badgeText: L10n.tr("settings.astra.summary.images_badge"),
                headline: L10n.tr("settings.astra.summary.images_headline"),
                detail: L10n.tr("settings.astra.summary.images_detail"),
                activeModelLabel: modelLabel,
                shortcutLabel: keyLabel,
                quickAction: .enableCodexImages
            )
        }

        guard let key = settings.astraClipHotKey else {
            return SettingsAstraClipSummary(
                tone: .blocked,
                badgeText: L10n.tr("settings.astra.summary.no_shortcut_badge"),
                headline: L10n.tr("settings.astra.summary.no_shortcut_headline"),
                detail: L10n.tr("settings.astra.summary.no_shortcut_detail"),
                activeModelLabel: modelLabel,
                shortcutLabel: keyLabel,
                quickAction: .openShortcuts
            )
        }

        if shortcuts.registered[.astraClip] != nil {
            return SettingsAstraClipSummary(
                tone: .ready,
                badgeText: L10n.format("settings.astra.summary.ready_badge", key.displayName),
                headline: L10n.format("settings.astra.summary.ready_headline", key.displayName),
                detail: L10n.format("settings.astra.summary.ready_detail", key.displayName, String(maxClipSeconds)),
                activeModelLabel: modelLabel,
                shortcutLabel: key.displayName,
                quickAction: nil
            )
        }

        let problem = shortcuts.problems[.astraClip]
        return SettingsAstraClipSummary(
            tone: .blocked,
            badgeText: L10n.tr("settings.astra.summary.inactive_badge"),
            headline: L10n.tr("settings.astra.summary.inactive_headline"),
            detail: problem ?? L10n.format("settings.astra.summary.inactive_detail", key.displayName),
            activeModelLabel: modelLabel,
            shortcutLabel: key.displayName,
            quickAction: .openShortcuts
        )
    }
}

/// One condition Astra clips need, shown as a row in the Astra Clips checklist.
struct SettingsAstraClipCheck: Equatable, Identifiable {
    enum Kind: String, CaseIterable {
        case consent
        case model
        case screenshots
        case images
        case shortcut
    }

    let kind: Kind
    let title: String
    let value: String
    let isMet: Bool

    var id: String { kind.rawValue }

    /// Every condition, in the order the summary checks them, each with its current value.
    @MainActor
    static func evaluate(settings: AppSettings, shortcuts: ShortcutCenter) -> [SettingsAstraClipCheck] {
        let screenshots: String = switch settings.screenshotPolicy {
        case .auto: L10n.tr("settings.astra.value.auto")
        case .always: L10n.tr("settings.astra.value.always")
        case .never: L10n.tr("settings.astra.value.never")
        }
        return [
            SettingsAstraClipCheck(kind: .consent, title: L10n.tr("settings.astra.check.consent"),
                                   value: L10n.tr(settings.astraClipConsent ? "settings.astra.value.on" : "settings.astra.value.off"),
                                   isMet: settings.astraClipConsent),
            SettingsAstraClipCheck(kind: .model, title: L10n.tr("settings.astra.check.model"),
                                   value: ModelChoice.named(settings.model).menuTitle,
                                   isMet: settings.isAstraClipModelSelected),
            SettingsAstraClipCheck(kind: .screenshots, title: L10n.tr("settings.astra.check.screenshots"),
                                   value: screenshots,
                                   isMet: settings.screenshotPolicy != .never),
            SettingsAstraClipCheck(kind: .images, title: L10n.tr("settings.astra.check.images"),
                                   value: L10n.tr(settings.codexAcceptsImages ? "settings.astra.value.on" : "settings.astra.value.off"),
                                   isMet: settings.codexAcceptsImages),
            SettingsAstraClipCheck(kind: .shortcut, title: L10n.tr("settings.astra.check.shortcut"),
                                   value: settings.astraClipHotKey?.displayName ?? L10n.tr("settings.astra.value.off"),
                                   isMet: shortcuts.registered[.astraClip] != nil),
        ]
    }
}

/// Accurate speech-recognition & audio privacy descriptions for Voice settings.
enum SettingsVoiceCopy {
    /// Where the switches that are not in this window live.
    static var menuBarNote: String { L10n.tr("settings.voice.menubar_note") }

    static func systemMicrophoneLabel(defaultDeviceName: String?) -> String {
        if let name = defaultDeviceName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            return L10n.format("settings.voice.system_mic_named", name)
        }
        return L10n.tr("settings.voice.system_mic_plain")
    }

    static func activeMicrophoneSummary(selectedUID: String, savedName: String,
                                        devices: [AudioInputDevice], defaultDeviceName: String?) -> String {
        let defaultName = defaultDeviceName?.trimmingCharacters(in: .whitespacesAndNewlines)
        if selectedUID.isEmpty {
            if let defaultName, !defaultName.isEmpty {
                return L10n.format("settings.voice.active_mic_default_named", defaultName)
            }
            return L10n.tr("settings.voice.active_mic_default_plain")
        }
        if let match = devices.first(where: { $0.uid == selectedUID }) {
            return match.isDefault
                ? L10n.format("settings.voice.active_mic_default_named", match.name)
                : match.name
        }
        let fallback = savedName.trimmingCharacters(in: .whitespacesAndNewlines)
        let label = fallback.isEmpty ? selectedUID : fallback
        if let defaultName, !defaultName.isEmpty {
            return L10n.format("settings.voice.active_mic_missing_named", label, defaultName)
        }
        return L10n.format("settings.voice.active_mic_missing_plain", label)
    }

    /// What ends an utterance in a conversation, and how to get the other way back.
    static func commitDescription(for mode: VoiceCommitMode, pause: Double) -> String {
        let numberLocale = Locale(identifier: L10n.currentLanguage == .polish ? "pl_PL" : "en_US")
        func seconds(_ value: Double) -> String {
            value.formatted(.number.locale(numberLocale).precision(.fractionLength(0...2))) + " s"
        }
        switch mode {
        case .auto:
            let p = seconds(pause)
            return L10n.format("settings.voice.commit_desc.auto",
                               seconds(UtteranceEnd.silence),
                               seconds(UtteranceEnd.unfinishedSilence),
                               p)
        case .fixed:
            return L10n.format("settings.voice.commit_desc.fixed", seconds(pause))
        }
    }

    static func privacyDescription(for accuracy: VoiceAccuracy) -> String {
        switch accuracy {
        case .best, .parakeetV3:
            return L10n.format("settings.voice.privacy.local", accuracy.displayName)
        case .appleOnly:
            return L10n.tr("settings.voice.privacy.apple")
        }
    }
}
