import AppKit
import Combine
import Foundation
import GlideCore

/// How the orb should represent standby when no higher-priority state (task, question, active dictation) is on screen.
enum OrbStandbyDisplay: Equatable, Sendable {
    case off
    /// "Czuwam" with `ear`, zero motion.
    case watching
    /// "Słucham" with `mic.fill`, active listening animation after the wake phrase.
    case listeningCommand
    /// "Czuwanie wstrzymane" with `mic.slash.fill`, zero motion (after 2 s grace for brief pauses).
    case paused
}

/// Shared in-memory UI state for wake-phrase standby (never persisted to disk; defaults off at every launch).
/// Bridges `MicrophoneCoordinator` to the orb, both menus, and Settings → Voice, and enforces the 2-second
/// grace window so brief pauses (Hyperglide speaking or quick shortcut use) never flicker the orb or VoiceOver.
@MainActor
final class StandbyUIState: ObservableObject {
    static let briefPauseGraceSeconds: TimeInterval = 2.0

    @Published private(set) var isEnabled = false
    @Published private(set) var isMicrophoneOpen = false
    @Published private(set) var phase: StandbyPhase = .off
    @Published private(set) var pauseReasons: Set<StandbyPauseReason> = []
    /// True when the orb should display "Standby paused" (immediate for durable pauses; after 2 s for brief pauses).
    @Published private(set) var showsPausedOnOrb = false

    /// Called when the user toggles standby from Settings → Voice or either menu.
    var onRequestToggle: (@MainActor (Bool) -> Void)?
    /// Injectable VoiceOver announcement hook (tests substitute it).
    var announce: @MainActor (String) -> Void = { text in
        NSAccessibility.post(
            element: NSApp as Any,
            notification: .announcementRequested,
            userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.medium.rawValue]
        )
    }
    /// Injectable sleeper for the 2-second brief-pause grace window (tests substitute it).
    var sleep: @MainActor (TimeInterval) async -> Void = { try? await Task.sleep(for: .seconds($0)) }

    private var briefPauseTask: Task<Void, Never>?
    private var briefPauseGeneration: UInt64 = 0
    private var hasAnnouncedCurrentPause = false
    private var hasAnnouncedOpenForCurrentEnable = false

    init() {}

    var primaryPauseReason: StandbyPauseReason? {
        StandbyPauseReason.primary(in: pauseReasons)
    }

    var localizedPauseReason: String? {
        primaryPauseReason.map { L10n.tr($0.localizationKey) }
    }

    /// Current standby presentation for the orb (when no higher-priority state wins).
    var orbDisplay: OrbStandbyDisplay {
        guard isEnabled else { return .off }
        if isMicrophoneOpen && phase == .listeningCommand {
            return .listeningCommand
        }
        if showsPausedOnOrb {
            return .paused
        }
        return .watching
    }

    /// Menu status line title and SF Symbol when standby is enabled; nil when standby is off.
    var menuStatusLine: (title: String, symbol: String)? {
        guard isEnabled else { return nil }
        if let reason = localizedPauseReason {
            return (L10n.format("menu.standby.paused", reason), "mic.slash.fill")
        }
        if isMicrophoneOpen {
            return (L10n.tr("menu.standby.active"), "ear")
        }
        return (L10n.tr("orb.state.standby"), "ear")
    }

    /// Menu toggle item title (always "Turn On Standby" when off, "Turn Off Standby" when on).
    var menuToggleTitle: String {
        L10n.tr(isEnabled ? "menu.standby.turn_off" : "menu.standby.turn_on")
    }

    /// Updates UI state from `MicrophoneCoordinator`. Announces enabling only once the hardware
    /// microphone actually opens, disabling once, and pauses lasting >= 2 s once.
    func update(
        enabled: Bool,
        microphoneOpen: Bool,
        phase: StandbyPhase,
        pauseReasons: Set<StandbyPauseReason>,
        announceTransition: Bool = true
    ) {
        let wasEnabled = isEnabled
        isEnabled = enabled
        isMicrophoneOpen = microphoneOpen
        self.phase = phase
        self.pauseReasons = pauseReasons

        if !enabled {
            cancelBriefPauseTimer()
            showsPausedOnOrb = false
            hasAnnouncedCurrentPause = false
            hasAnnouncedOpenForCurrentEnable = false
            if announceTransition && wasEnabled {
                announce(L10n.tr("standby.turned_off"))
            }
            return
        }

        if announceTransition && microphoneOpen && !hasAnnouncedOpenForCurrentEnable {
            hasAnnouncedOpenForCurrentEnable = true
            announce(L10n.tr("standby.announce.on"))
        }

        guard !pauseReasons.isEmpty else {
            cancelBriefPauseTimer()
            showsPausedOnOrb = false
            hasAnnouncedCurrentPause = false
            return
        }

        if StandbyPauseReason.isBriefOnly(pauseReasons) {
            if showsPausedOnOrb { return }
            guard briefPauseTask == nil else { return }
            briefPauseGeneration &+= 1
            let token = briefPauseGeneration
            let sleeper = sleep
            let delay = Self.briefPauseGraceSeconds
            briefPauseTask = Task { @MainActor [weak self] in
                await sleeper(delay)
                guard let self, !Task.isCancelled, self.briefPauseGeneration == token else { return }
                self.briefPauseTask = nil
                guard self.isEnabled, !self.pauseReasons.isEmpty else { return }
                self.showsPausedOnOrb = true
                if announceTransition && !self.hasAnnouncedCurrentPause {
                    self.hasAnnouncedCurrentPause = true
                    self.announcePaused()
                }
            }
        } else {
            cancelBriefPauseTimer()
            let becamePaused = !showsPausedOnOrb
            showsPausedOnOrb = true
            if announceTransition && (becamePaused || !hasAnnouncedCurrentPause) {
                hasAnnouncedCurrentPause = true
                announcePaused()
            }
        }
    }

    /// Requests turning standby on or off through the wired owner (`AppDelegate`).
    func requestToggle(_ on: Bool) {
        onRequestToggle?(on)
    }

    private func announcePaused() {
        if let reason = localizedPauseReason {
            announce(L10n.format("menu.standby.paused", reason))
        } else {
            announce(L10n.tr("orb.state.standby_paused"))
        }
    }

    private func cancelBriefPauseTimer() {
        briefPauseGeneration &+= 1
        briefPauseTask?.cancel()
        briefPauseTask = nil
    }
}
