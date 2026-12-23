import AppKit
import SwiftUI
import GlideCore

/// The first-run window's pages, in order.
enum OnboardingPage: Int, CaseIterable {
    case climate, presence, setup
}

/// Which page is on screen and how tall each one is. The window follows it (`OnboardingWindowController.fitHeight`).
@MainActor
final class OnboardingPager: ObservableObject {
    @Published private(set) var page: OnboardingPage
    /// The page is taller than the screen, so it scrolls.
    @Published var overflows = false

    private(set) var heights: [OnboardingPage: CGFloat] = [:]
    private var changed = Date.distantPast
    /// Before another page comes: what is being typed is taken over first.
    var willLeave: () -> Void = {}
    var onHeightChange: () -> Void = {}

    init(page: OnboardingPage) { self.page = page }

    func go(to page: OnboardingPage) {
        guard page != self.page else { return }
        willLeave()
        changed = Date()
        self.page = page
        onHeightChange()
    }

    func next() { OnboardingPage(rawValue: page.rawValue + 1).map(go) }
    func back() { OnboardingPage(rawValue: page.rawValue - 1).map(go) }
    /// The look can wait; the setup can't.
    func skip() { go(to: .setup) }

    /// The content's own height, whatever the window has now.
    func measured(_ height: CGFloat, of page: OnboardingPage) {
        guard height > 0, abs((heights[page] ?? 0) - height) > 0.5 else { return }
        heights[page] = height
        if page == self.page { onHeightChange() }
    }

    /// Start stands where Next was: the second click of a double click on Next is not a Start.
    /// The keyboard, VoiceOver and a click of its own always count.
    func acceptsFinish(_ event: NSEvent?) -> Bool {
        guard let event, [.leftMouseDown, .leftMouseUp].contains(event.type), event.clickCount > 1 else { return true }
        return Date().timeIntervalSince(changed) > NSEvent.doubleClickInterval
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

/// A page in its place: the current one in the middle, the others a little to their side and out of reach.
/// Every page stays in memory, so nothing typed on the setup page is lost by going back.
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

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.system(size: 21, weight: .semibold))
                .tracking(-0.2)
                .foregroundStyle(SettingsTheme.ink)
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
        }
        .onAppear { if isCurrent { replay += 1 } }
        .onChange(of: isCurrent) { _, current in if current { replay += 1 } }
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
}
