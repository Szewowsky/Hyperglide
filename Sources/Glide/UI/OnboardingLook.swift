import AppKit
import SwiftUI
import GlideCore

/// The first-run window's seven steps, in order.
enum OnboardingPage: Int, CaseIterable, Codable, Sendable {
    case climate = 0
    case presence = 1
    case ai = 2
    case screen = 3
    case clicking = 4
    case microphone = 5
    case trial = 6

    /// 1-based step number for the footer counter and menu item ("krok X z 7").
    var stepNumber: Int { rawValue + 1 }

    /// Stable string identifier stored in preferences (never renamed).
    var storageKey: String {
        switch self {
        case .climate: return "climate"
        case .presence: return "presence"
        case .ai: return "ai"
        case .screen: return "screen"
        case .clicking: return "clicking"
        case .microphone: return "microphone"
        case .trial: return "trial"
        }
    }

    init?(storageKey: String) {
        switch storageKey {
        case "climate": self = .climate
        case "presence": self = .presence
        case "ai": self = .ai
        case "screen": self = .screen
        case "clicking": self = .clicking
        case "microphone": self = .microphone
        case "trial": self = .trial
        default: return nil
        }
    }
}

/// Which page is on screen and how tall each one is. The window follows it (`OnboardingWindowController.fitHeight`).
@MainActor
final class OnboardingPager: ObservableObject {
    /// Minimum quiet interval after changing steps before the primary button, Return, or Space may act.
    static let stepActionSettleDelay: TimeInterval = 0.4

    @Published private(set) var page: OnboardingPage
    /// The page is taller than the screen, so it scrolls.
    @Published var overflows = false

    private(set) var heights: [OnboardingPage: CGFloat] = [:]
    private(set) var extraHeight: CGFloat = 0
    /// Monotonic clock for the post-step-change settle window; tests can replace it.
    var now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    /// Live AppKit event currently being dispatched by the onboarding window, if any.
    var currentEvent: NSEvent?
    private var changedAt: TimeInterval = -.infinity
    private var primaryActionChangedAt: TimeInterval = -.infinity
    private var lastPrimaryActionRole: String?
    /// Before another page comes: what is being typed is taken over first.
    var willLeave: () -> Void = {}
    var onHeightChange: () -> Void = {}
    /// Called immediately after `page` changes so unfinished progress is persisted at once.
    var onPageChange: (OnboardingPage) -> Void = { _ in }

    init(page: OnboardingPage) { self.page = page }

    func go(to page: OnboardingPage) {
        guard page != self.page else { return }
        willLeave()
        changedAt = now()
        lastPrimaryActionRole = nil
        self.page = page
        onPageChange(page)
        onHeightChange()
    }

    /// Records the primary button's current meaning within the active step. Whenever its meaning changes
    /// (for example "Send" -> "Let's go" or "Grant access" -> "Next"), the 0.4 s settle window restarts so
    /// one double-click or held key can never confirm two different decisions.
    func notePrimaryActionRole(_ role: String) {
        if let previous = lastPrimaryActionRole, previous != role {
            primaryActionChangedAt = now()
        }
        lastPrimaryActionRole = role
    }

    private var lastTransitionAt: TimeInterval {
        max(changedAt, primaryActionChangedAt)
    }

    func next() { OnboardingPage(rawValue: page.rawValue + 1).map(go) }
    func back() { OnboardingPage(rawValue: page.rawValue - 1).map(go) }
    /// "Skip" at the bottom always skips one step, never the whole wizard.
    func skip() { next() }

    /// The content's own height, whatever the window has now.
    func measured(_ height: CGFloat, of page: OnboardingPage) {
        guard height > 0, abs((heights[page] ?? 0) - height) > 0.5 else { return }
        heights[page] = height
        if page == self.page { onHeightChange() }
    }

    /// Extra vertical chrome above the footer (e.g. the settings save failure banner).
    func measuredExtraHeight(_ height: CGFloat) {
        let clamped = max(0, height)
        guard abs(extraHeight - clamped) > 0.5 else { return }
        extraHeight = clamped
        onHeightChange()
    }

    /// True during the 0.4 s cooldown right after moving to a new step or after the primary button changes meaning.
    var isInPrimaryActionSettleWindow: Bool {
        now() - lastTransitionAt < Self.stepActionSettleDelay
    }

    /// Guards the primary action on every step against key repeats, double-clicks, and Return/Space/clicks
    /// landing within 0.4 s of a step change or primary-button role change, so one press can never confirm two decisions.
    func acceptsPrimaryAction(_ event: NSEvent? = nil) -> Bool {
        let resolved = event ?? currentEvent ?? NSApp?.currentEvent
        if let resolved {
            if resolved.type == .keyDown, resolved.isARepeat { return false }
            if [.leftMouseDown, .leftMouseUp].contains(resolved.type),
               resolved.clickCount > 1,
               now() - lastTransitionAt <= max(Self.stepActionSettleDelay, NSEvent.doubleClickInterval) {
                return false
            }
        }
        return !isInPrimaryActionSettleWindow
    }

    /// Compatibility alias used by step 7 and tests; enforces the same 0.4 s / repeat / double-click rules.
    func acceptsFinish(_ event: NSEvent? = nil) -> Bool {
        acceptsPrimaryAction(event)
    }
}

/// One duration and one curve for the pages and the window around them.
enum OnboardingMotion {
    static let duration = 0.28
    static let curve: (Double, Double, Double, Double) = (0.25, 0.8, 0.3, 1)
    static let slide: CGFloat = 28

    static var move: Animation { .timingCurve(curve.0, curve.1, curve.2, curve.3, duration: duration) }
    static func fade(entering: Bool, reduceMotion: Bool) -> Animation {
        if reduceMotion { return .easeInOut(duration: 0.2) }
        // They overlap, so the window is never empty in between.
        return entering ? .easeOut(duration: 0.2).delay(0.04) : .easeIn(duration: 0.16)
    }
}

/// A step in its place: the current one in the middle, the others a little to their side and out of reach.
/// Every step stays in memory, so nothing typed on the AI step is lost by going back.
struct OnboardingPageSlot<Content: View>: View {
    let page: OnboardingPage
    @ObservedObject var pager: OnboardingPager
    @ViewBuilder let content: Content
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let isCurrent = pager.page == page
        let side = (page.rawValue - pager.page.rawValue).signum()
        ScrollView(.vertical) {
            content
                .padding(.horizontal, 28)
                .padding(.top, 40)
                .padding(.bottom, 18)
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { pager.measured($0, of: page) }
        }
        .scrollDisabled(!pager.overflows)
        .scrollIndicators(pager.overflows ? .automatic : .never)
        .opacity(isCurrent ? 1 : 0)
        .animation(OnboardingMotion.fade(entering: isCurrent, reduceMotion: reduceMotion), value: isCurrent)
        .offset(x: reduceMotion ? 0 : CGFloat(side) * OnboardingMotion.slide)
        .animation(reduceMotion ? nil : OnboardingMotion.move, value: pager.page)
        .zIndex(isCurrent ? 1 : 0)
        .disabled(!isCurrent)
        .allowsHitTesting(isCurrent)
        .accessibilityHidden(!isCurrent)
    }
}

/// The question a page asks, and one sentence under it.
struct OnboardingHeading: View {
    let page: OnboardingPage
    let title: String
    let detail: String
    /// Optional substring inside `title` highlighted in `Color.uiSoft` (used by Step 7 for the sample command).
    var highlightedSuffix: String? = nil

    private var renderedTitle: AttributedString {
        var text = AttributedString(title)
        text.foregroundColor = SettingsTheme.ink
        if let highlightedSuffix, !highlightedSuffix.isEmpty,
           let range = text.range(of: highlightedSuffix) {
            text[range].foregroundColor = Color.uiSoft
        }
        return text
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(renderedTitle)
                .font(.system(size: 21, weight: .semibold))
                .tracking(-0.2)
                .modifier(OnboardingSpokenTitle(page: page))
            Text(detail)
                .font(.system(size: 13))
                .foregroundStyle(SettingsTheme.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A page's title: VoiceOver goes to it when the page comes.
struct OnboardingSpokenTitle: ViewModifier {
    let page: OnboardingPage
    @EnvironmentObject private var pager: OnboardingPager
    @AccessibilityFocusState private var isSpoken: Bool

    func body(content: Content) -> some View {
        content
            .accessibilityAddTraits(.isHeader)
            .accessibilityFocused($isSpoken)
            .onChange(of: pager.page) { _, current in if current == page { isSpoken = true } }
    }
}

// MARK: - The climate

/// The six presets under a live stage. A choice is saved at once.
struct OnboardingClimatePage: View {
    @ObservedObject var settings: AppSettings
    let isCurrent: Bool

    @State private var replay = 0
    @State private var light = false
    @Namespace private var ring
    @ObservedObject private var l10n = AppLocalization.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            AppearanceStage(style: settings.appearance, kind: .arrow, replay: replay, light: $light, compact: true, onReplay: { replay += 1 })
                .padding(.bottom, 2)
            OnboardingHeading(page: .climate, title: l10n.tr("onboarding.look.climate.title"), detail: l10n.tr("onboarding.look.climate.detail"))
            Grid(horizontalSpacing: 10, verticalSpacing: 10) {
                let presets = AppearanceStyle.Preset.allCases
                ForEach(0..<2, id: \.self) { row in
                    GridRow {
                        ForEach(presets[(row * 3)..<(row * 3 + 3)], id: \.self) { preset in
                            AppearanceCard(label: AppearanceCopy.name(preset), isSelected: settings.appearance.preset == preset, ring: ring,
                                           action: { choose(preset) }) { visits in
                                OnboardingPresetSample(preset: preset, replay: visits)
                            }
                        }
                    }
                }
            }
            .onMoveCommand(perform: movePreset)
        }
        .onAppear { if isCurrent { replay += 1 } }
        .onChange(of: isCurrent) { _, current in if current { replay += 1 } }
    }

    private func movePreset(_ direction: MoveCommandDirection) {
        let presets = AppearanceStyle.Preset.allCases
        let current = settings.appearance.preset.flatMap { presets.firstIndex(of: $0) } ?? 0
        let delta: Int = switch direction {
        case .left: -1
        case .right: 1
        case .up: -3
        case .down: 3
        @unknown default: 0
        }
        guard delta != 0 else { return }
        let next = (current + delta + presets.count) % presets.count
        choose(presets[next])
    }

    private func choose(_ preset: AppearanceStyle.Preset) {
        var style = settings.appearance
        style.apply(preset)
        if style != settings.appearance {
            withAnimation(reduceMotion ? nil : AppearanceMotion.choice) { settings.appearance = style }
        }
        replay += 1
    }
}

/// A preset on its own wallpaper, as in Settings > Appearance.
private struct OnboardingPresetSample: View {
    let preset: AppearanceStyle.Preset
    let replay: Int

    var body: some View {
        let style = AppearanceStyle(preset: preset)
        GeometryReader { geometry in
            let button = CGRect(x: geometry.size.width - 86, y: 13, width: 74, height: 25)
            ZStack(alignment: .topLeading) {
                AppearanceWallpaper(colors: style.colors)
                Capsule().fill(.white.opacity(0.75))
                    .frame(width: 38, height: 4)
                    .frame(width: button.width, height: button.height)
                    .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(.white.opacity(0.14)))
                    .offset(x: button.minX, y: button.minY)
                HintSampleView(style: style, target: button, replay: replay)
                    .frame(width: geometry.size.width, height: geometry.size.height)
                Text(AppearanceCopy.name(preset))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                    .shadow(color: .black.opacity(0.55), radius: 2.5, y: 1)
                    .padding(.leading, 12)
                    .padding(.bottom, 10)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: 94)
        .environment(\.colorScheme, .dark)
        .allowsHitTesting(false)
    }
}

// MARK: - The presence

/// The bar's layout and the orb; with the orb on, also which one.
struct OnboardingPresencePage: View {
    @ObservedObject var settings: AppSettings
    @Namespace private var ring
    @ObservedObject private var l10n = AppLocalization.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ScreenPresencePicker(settings: settings, compact: true,
                                 heading: OnboardingHeading(page: .presence, title: l10n.tr("onboarding.look.presence.title"),
                                                            detail: l10n.tr("onboarding.look.presence.detail")))
            if settings.appearance.showsOrb {
                orbs.transition(reduceMotion ? .opacity : .opacity.combined(with: .offset(y: -10)))
            }
        }
    }

    private var orbs: some View {
        VStack(alignment: .leading, spacing: 8) {
            AppearanceHeading(title: l10n.tr("onboarding.look.orb.title"), detail: reduceMotion ? nil : l10n.tr("onboarding.look.orb.hint"))
                .padding(.top, 4)
            HStack(spacing: 8) {
                ForEach(AppearanceStyle.Orb.allCases, id: \.self) { orb in
                    AppearanceOrbCard(style: settings.appearance, orb: orb, ring: ring) {
                        guard settings.appearance.orb != orb else { return }
                        withAnimation(reduceMotion ? nil : AppearanceMotion.choice) { settings.appearance.orb = orb }
                    }
                }
            }
            .onMoveCommand(perform: moveOrb)
            Text(AppearanceCopy.detail(settings.appearance.orb))
                .font(.system(size: 12))
                .foregroundStyle(SettingsTheme.inkSecondary)
                .lineLimit(1)
                .contentTransition(.opacity)
                .padding(.horizontal, 2)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(l10n.tr("onboarding.look.orb.title"))
    }

    private func moveOrb(_ direction: MoveCommandDirection) {
        let orbs = AppearanceStyle.Orb.allCases
        let current = orbs.firstIndex(of: settings.appearance.orb) ?? 0
        let delta: Int = switch direction {
        case .left, .up: -1
        case .right, .down: 1
        @unknown default: 0
        }
        guard delta != 0 else { return }
        let next = (current + delta + orbs.count) % orbs.count
        withAnimation(reduceMotion ? nil : AppearanceMotion.choice) { settings.appearance.orb = orbs[next] }
    }
}
