import Combine
import Foundation

/// Session and preference state for presentation mode, capture consent, and push-to-talk audio cues.
@MainActor
final class GlideStudioMode: ObservableObject {
    static let shared = GlideStudioMode(defaults: TrackedSettingsDefaults.live)

    /// User-toggled presentation mode for the current session only (never persisted).
    @Published var isManual = false

    /// Automatically driven by AppDelegate while Screen Studio is recording (never persisted).
    @Published var isRecording = false

    /// Session-only consent to allow capturing the command bar in recordings and streams (never persisted).
    @Published var showCommandBarInCapture = false

    /// Session-only consent to allow capturing the note shelf window in recordings and streams (never persisted).
    @Published var showNoteShelfInCapture = false

    /// Session-only consent to allow capturing the orb, its short status label, and Stop (never persisted).
    @Published var showOrbInCapture = false

    /// Session-only consent to allow capturing the reply bubble content in recordings and streams (never persisted).
    @Published var showBubbleInCapture = false

    /// Session-only consent to allow capturing approval and Apple Speech consent cards in recordings and streams (never persisted).
    @Published var showConfirmationInCapture = false

    /// Whether push-to-talk start/end sound cues are enabled (persisted, defaults to true).
    @Published var soundsEnabled: Bool {
        didSet {
            defaults.set(soundsEnabled, forKey: Keys.soundsEnabled)
        }
    }

    /// True whenever presentation mode is active manually or via an active Screen Studio recording.
    var isActive: Bool { isManual || isRecording }

    /// Audio cues play only when enabled and presentation mode is inactive so cues do not leak into recordings.
    var shouldPlayCues: Bool { soundsEnabled && !isActive }

    /// Invoked from the status menu to clear current overlay annotations.
    var onClearDrawings: (() -> Void)?

    /// Emits distinct presentation-active transitions synchronously as `isManual` or `isRecording` changes.
    var isActivePublisher: AnyPublisher<Bool, Never> {
        $isManual
            .combineLatest($isRecording)
            .map { $0 || $1 }
            .removeDuplicates()
            .eraseToAnyPublisher()
    }

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        soundsEnabled = defaults.object(forKey: Keys.soundsEnabled) as? Bool ?? true
    }

    private enum Keys {
        static let soundsEnabled = "glideStudioSoundsEnabled"
    }

    /// For `ControlledSettings`.
    nonisolated static let savedKeys = [Keys.soundsEnabled]
}
