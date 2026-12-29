import AppKit
import Combine
import SwiftUI
import GlideCore

/// The look while it is being edited. `live` follows every event and only the stage and the control in use read it. `saved`
/// is the look in the settings: a change of color gets there once it settles, because it repaints the whole window.
@MainActor @Observable
final class AppearanceEditor {
    private(set) var live: AppearanceStyle
    private(set) var saved: AppearanceStyle
    private(set) var kind = HintSampleView.Kind.arrow
    /// The mark on the stage draws itself anew each time this changes.
    private(set) var replay = 0
    private(set) var stageOrb = OrbState.idle
    private(set) var isDragging = false
    var lightStage = false

    @ObservationIgnored var reduceMotion = false
    @ObservationIgnored private let settings: AppSettings
    @ObservationIgnored private var following: Set<AnyCancellable> = []
    @ObservationIgnored private var settling: Task<Void, Never>?
    /// The mark plays again once the color dragged last has settled.
    @ObservationIgnored private var replaysWhenSettled = false
    @ObservationIgnored private var greeting: Task<Void, Never>?

    /// Long enough to join quick clicks and a drag into one save, and for the ring to have arrived.
    static let settleTime = Duration.milliseconds(200)

    init(settings: AppSettings) {
        self.settings = settings
        live = settings.appearance
        saved = settings.appearance
    }

    /// Follows changes made elsewhere for as long as the section is on screen.
    func open() {
        guard following.isEmpty else { return }
        settings.$appearance.sink { [weak self] style in
            MainActor.assumeIsolated { self?.take(style) }
        }.store(in: &following)
        NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification).sink { [weak self] _ in
            MainActor.assumeIsolated { self?.commit() }
        }.store(in: &following)
        replay += 1
    }

    /// Nothing chosen is lost when the section goes away.
    func close() {
        commit()
        following = []
        greeting?.cancel()
        if stageOrb != .idle { stageOrb = .idle }
    }

    private func take(_ style: AppearanceStyle) {
        // The orb turned on or off in a menu while a color settles: the save to come must not take that back.
        if settling != nil, style.showsOrb != saved.showsOrb { live.showsOrb = style.showsOrb }
        if saved != style { saved = style }
        if settling == nil, live != style { live = style }
    }

    // MARK: Changes

    /// One choice. A `recolors` change shows on the stage now and everywhere else when the clicks stop.
    func choose(recolors: Bool = false, _ edit: (inout AppearanceStyle) -> Void) {
        let style = edited(edit)
        if isDragging { isDragging = false }
        replaysWhenSettled = false
        withAnimation(reduceMotion ? nil : AppearanceMotion.choice) {
            live = style
            replay += 1
        }
        if recolors { settle() } else { commit() }
    }

    /// A marker has no line to speak of, so a line chosen while it is on the stage is shown on an arrow.
    func chooseLine(_ line: AppearanceStyle.Line) {
        if kind == .highlight { withAnimation(reduceMotion ? nil : AppearanceMotion.choice) { kind = .arrow } }
        choose { $0.line = line }
    }

    /// One event of a stream: a color or a size being dragged. The mark plays again after a change of its color.
    func drag(replays: Bool, _ edit: (inout AppearanceStyle) -> Void) {
        let style = edited(edit)
        guard style != live else { return }
        if !isDragging { isDragging = true }
        live = style
        if replays { replaysWhenSettled = true }
        settle()
    }

    func show(_ kind: HintSampleView.Kind) {
        withAnimation(reduceMotion ? nil : AppearanceMotion.choice) {
            self.kind = kind
            replay += 1
        }
    }

    func playAgain() { replay += 1 }

    /// The orb on the stage listens for a moment, so a new one shows its character.
    func greet() {
        guard !reduceMotion else { return }
        greeting?.cancel()
        greeting = Task { await OrbGreeting.play { stageOrb = $0 } }
    }

    private func edited(_ edit: (inout AppearanceStyle) -> Void) -> AppearanceStyle {
        var style = live
        edit(&style)
        // Parts chosen one by one can add up to a preset: from then on it is the base.
        if let preset = style.preset { style.apply(preset) }
        return style
    }

    private func settle() {
        settling?.cancel()
        settling = Task {
            try? await Task.sleep(for: Self.settleTime)
            guard !Task.isCancelled else { return }
            commit()
            if replaysWhenSettled { replay += 1 }
            replaysWhenSettled = false
        }
    }

    private func commit() {
        settling?.cancel()
        settling = nil
        if isDragging { isDragging = false }
        guard settings.appearance != live else { return }
        withAnimation(reduceMotion ? nil : AppearanceMotion.flow) { settings.appearance = live }
    }
}
