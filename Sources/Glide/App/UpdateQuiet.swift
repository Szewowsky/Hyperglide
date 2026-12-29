import AppKit
import GlideCore

/// What the update waits for. The window stays away because of the first group; a restart also waits for the second one.
enum UpdateBlocker: String, CaseIterable {
    case setup, question, task, command, voice, recording, presentation, clip, settingsEdit
    /// Lost by a restart, but no reason to keep the window away.
    case draft, openEditor, voiceModelDownload, savingSettings, settingsSaveFailed
    /// A page may still read the copy of a picture that a skill gave it.
    case skillFile
    /// The file sheet that a skill opened may still be there. Closing it is enough, also when no copy is left.
    case skillSheet

    /// What it is and what to do about it, for someone who has just asked for the restart.
    var message: String {
        let key = "update.wait.\(rawValue)"
        return L10n.tr(key)
    }
}

/// The one answer to "is it quiet?": asked before the update window opens by itself, when "Restart" is clicked, and once
/// more right before the app is replaced.
@MainActor
struct UpdateQuiet {
    enum Moment {
        /// The window is about to open by itself.
        case prompt
        /// The app is about to quit and open again. Nothing may be lost.
        case restart
    }

    let settings: AppSettings
    let panel: CommandPanelController
    let studio: GlideStudioMode
    let voiceModel: VoiceModelStore
    var agentIsBusy: @MainActor () -> Bool
    var commandIsBusy: @MainActor () -> Bool
    /// The microphone, a held shortcut, or a reply being read aloud.
    var voiceIsActive: @MainActor () -> Bool
    /// A recording started in Screen Studio itself, as last read. It turns on no Presentation Mode.
    var otherRecording: @MainActor () -> Bool = { false }
    var clip: @MainActor () -> AstraClipController?
    var onboarding: @MainActor () -> OnboardingWindowController?
    /// Asked last: making the Settings window takes a moment.
    var settingsWindow: @MainActor () -> SettingsWindowController?
    /// True when changed controlled settings failed to reach disk.
    var settingsSaveFailed: @MainActor () -> Bool = { false }
    /// A skill at work, its file sheet, or a form that may still need a copy of its picture.
    var skill: @MainActor () -> UpdateBlocker? = { nil }
    var windows: @MainActor () -> [NSWindow] = { NSApp.windows }

    /// The first thing in the way, or nil when it is quiet.
    func blocker(for moment: Moment) -> UpdateBlocker? {
        if onboarding()?.isOpen == true { return .setup }
        // Before the task: a task that asks waits for the answer, not the other way round.
        if panel.hasPendingConfirmation { return .question }
        let skill = skill()
        if agentIsBusy() || skill == .task { return .task }
        // A picked model being checked: a restart would forget the pick.
        if commandIsBusy() || settings.checkingModelID != nil { return .command }
        // Words heard but not handed over yet count too.
        if voiceIsActive() || panel.model.isListening || panel.model.settlingTranscript != nil { return .voice }
        if let clip = clip(), clip.status != .idle || clip.isConnectionInUse { return .clip }
        if studio.isRecording || otherRecording() { return .recording }
        if studio.isManual { return .presentation }
        if settingsWindow()?.hasOpenEdit == true { return .settingsEdit }
        guard moment == .restart else { return nil }
        if let skill { return skill }
        if !panel.model.input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return .draft }
        // An editor in any window (a Shelf caption, a phrase, a question). macOS also refuses to quit over one.
        if AppRelauncher.hasOpenModalOrSheet(windows: windows()) { return .openEditor }
        if case .downloading = voiceModel.state { return .voiceModelDownload }
        if settingsSaveFailed() { return .settingsSaveFailed }
        return nil
    }
}
