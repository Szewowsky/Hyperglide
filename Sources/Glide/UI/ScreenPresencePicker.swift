import SwiftUI
import GlideCore

/// How Hyperglide stands on the screen: the bar's layout and the orb under the notch, with a live preview above.
/// Saves `hybridBar` and `appearance.showsOrb` at once; nothing here moves while nothing changes.
struct ScreenPresencePicker: View {
    @ObservedObject var settings: AppSettings
    var compact = false
    /// A title and one sentence between the preview and the choices.
    var heading: OnboardingHeading?
    /// Opens the orb's own look; without it the link isn't shown.
    var onOpenAppearance: (() -> Void)?

    @State private var orbState = OrbState.idle
    @State private var greeting: Task<Void, Never>?
    @Namespace private var ring
    @ObservedObject private var l10n = AppLocalization.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var showsOrb: Bool { settings.appearance.showsOrb }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ScreenPresencePreview(style: settings.appearance, hybrid: settings.hybridBar, orbState: orbState,
                                  height: heading == nil ? ScreenPresencePreview.height : ScreenPresencePreview.onboardingHeight)
            if let heading {
                heading.padding(.top, 6).padding(.bottom, 4)
            }
            HStack(spacing: 10) {
                card(hybrid: false)
                card(hybrid: true)
            }
            .onMoveCommand { direction in
                switch direction {
                case .left, .up: choose(hybrid: false)
                case .right, .down: choose(hybrid: true)
                default: break
                }
            }
            orbSwitch
        }
        .onChange(of: settings.appearance.orb) { _, _ in greet(after: 0) }
        .onDisappear {
            greeting?.cancel()
            orbState = .idle
        }
    }

    private func card(hybrid: Bool) -> some View {
        let title = l10n.tr(hybrid ? "settings.behavior.bar.hybrid" : "settings.behavior.bar.classic")
        let detail = l10n.tr(hybrid ? "presence.bar.hybrid.detail" : "presence.bar.classic.detail")
        return AppearanceCard(label: title, hint: detail, isSelected: settings.hybridBar == hybrid, ring: ring, action: { choose(hybrid: hybrid) }) { _ in
            VStack(alignment: .leading, spacing: 0) {
                BarLayoutSample(hybrid: hybrid, colors: settings.appearance.colors)
                    .frame(height: compact ? 62 : 70)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.system(size: 13, weight: .semibold)).foregroundStyle(SettingsTheme.ink)
                    Text(detail).font(.system(size: 11.5)).foregroundStyle(SettingsTheme.inkSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(SettingsTheme.well)
        }
    }

    private var orbSwitch: some View {
        let title = l10n.tr("presence.orb.title")
        let detail = l10n.tr(heading != nil ? "onboarding.presence.orb.detail" : "presence.orb.detail")
        return HStack(alignment: .center, spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 13, weight: .semibold)).foregroundStyle(SettingsTheme.ink)
                    .accessibilityHidden(true)
                Text(detail).font(.system(size: 11.5)).foregroundStyle(SettingsTheme.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityHidden(true)
                if let onOpenAppearance {
                    Button(action: onOpenAppearance) {
                        HStack(spacing: 3) {
                            Text(l10n.tr("presence.orb.look"))
                            Image(systemName: "chevron.right").font(.system(size: 8.5, weight: .bold)).accessibilityHidden(true)
                        }
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(Color.uiAccent)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(l10n.tr("presence.orb.look"))
                    .padding(.top, 2)
                }
            }
            Spacer(minLength: 0)
            Toggle(title, isOn: Binding(get: { showsOrb }, set: { setOrb($0) }))
                .labelsHidden()
                .toggleStyle(.switch)
                .tint(Color.uiAccent)
                .accessibilityHint(detail)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(SettingsTheme.well))
    }

    private func choose(hybrid: Bool) {
        guard settings.hybridBar != hybrid else { return }
        withAnimation(ScreenPresencePreview.motion(reduceMotion)) { settings.hybridBar = hybrid }
    }

    private func setOrb(_ shows: Bool) {
        guard shows != showsOrb else { return }
        withAnimation(ScreenPresencePreview.motion(reduceMotion)) { settings.appearance.showsOrb = shows }
        if shows { greet(after: 0.36) } else { greeting?.cancel(); orbState = .idle }
    }

    /// A new orb listens for about a second, then rests.
    private func greet(after delay: Double) {
        greeting?.cancel()
        orbState = .idle
        guard showsOrb, !reduceMotion else { return }
        greeting = Task {
            if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
            if !Task.isCancelled { await OrbGreeting.play { orbState = $0 } }
        }
    }
}

/// The top of a small desktop: the menu bar with its notch, the orb and the open bar, placed by the app's own rules.
struct ScreenPresencePreview: View {
    static let height: CGFloat = 150
    /// As tall as the stage on the page before (`AppearanceStage`), so the titles stand at one height.
    static let onboardingHeight: CGFloat = 168

    let style: AppearanceStyle
    let hybrid: Bool
    var orbState = OrbState.idle
    var height = Self.height

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var l10n = AppLocalization.shared

    static func motion(_ reduceMotion: Bool) -> Animation {
        reduceMotion ? .easeInOut(duration: 0.18) : .spring(response: 0.42, dampingFraction: 0.78)
    }

    struct Layout: Equatable {
        static let menuBar: CGFloat = 34
        static let notch = CGSize(width: 186, height: 33)

        var scale: CGFloat
        /// In the preview, from its top left corner.
        var orb: CGRect
        var bar: CGRect

        static func barSize(hybrid: Bool) -> CGSize {
            CGSize(width: CommandBarSurface.expandedWidth, height: CommandPanelView.rowHeight + (hybrid ? 52 : CommandBarComposer.toolbarHeight) + 4)
        }

        /// The scale leaves room for the orb also while it is off, so turning it on never zooms the desktop.
        init(size: CGSize, orbSize: CGFloat, showsOrb: Bool, hybrid: Bool) {
            let needed = Self.menuBar + OrbPlacement.edge + orbSize + CommandBarAnchor.topInset + Self.barSize(hybrid: true).height + 14
            let scale = max(0.1, min(size.height / needed, (size.width - 36) / CommandBarSurface.expandedWidth))
            let frame = CGRect(x: 0, y: 0, width: size.width / scale, height: size.height / scale)
            let visible = CGRect(x: 0, y: 0, width: frame.width, height: frame.height - Self.menuBar)
            let body = OrbBody(size: orbSize)
            let orb = body.frame(at: OrbPlacement.home(body, on: OrbScreen(id: "", frame: frame, visible: visible)))
            let area = OrbPlacement.barArea(visible, orb: showsOrb ? orb : nil, anchor: .center)
            let bar = CommandBarAnchor.center.frame(size: Self.barSize(hybrid: hybrid), in: area)
            func shown(_ rect: CGRect) -> CGRect {
                CGRect(x: rect.minX * scale, y: (frame.height - rect.maxY) * scale, width: rect.width * scale, height: rect.height * scale)
            }
            self.scale = scale
            self.orb = shown(orb)
            self.bar = shown(bar)
        }
    }

    var body: some View {
        GeometryReader { geometry in
            let layout = Layout(size: geometry.size, orbSize: CGFloat(style.orbSize), showsOrb: style.showsOrb, hybrid: hybrid)
            ZStack(alignment: .topLeading) {
                AppearanceWallpaper(colors: style.colors)
                ZStack {
                    OpenBarSample(hybrid: hybrid, scale: layout.scale)
                        .frame(width: layout.bar.width, height: layout.bar.height)
                        .position(x: layout.bar.midX, y: layout.bar.midY)
                        .transition(.opacity)
                        // Reduce Motion: the bar fades over to its other place instead of gliding there.
                        .id(reduceMotion && style.showsOrb)
                }
                if style.showsOrb {
                    OrbView(style: style, state: orbState, size: layout.orb.width)
                        .position(x: layout.orb.midX, y: layout.orb.midY)
                        .transition(reduceMotion ? .opacity : .modifier(active: OrbBirth(layout: layout, height: height, born: false),
                                                                        identity: OrbBirth(layout: layout, height: height, born: true)))
                }
                MenuBarSample(scale: layout.scale)
                    .frame(width: geometry.size.width, height: Layout.menuBar * layout.scale)
            }
            .animation(Self.motion(reduceMotion), value: style.showsOrb)
            .animation(Self.motion(reduceMotion), value: hybrid)
        }
        .frame(height: height)
        .environment(\.colorScheme, .dark)
        .environment(\.look, style)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(.white.opacity(0.07)))
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isImage)
        .accessibilityLabel(l10n.format(style.showsOrb ? "presence.preview.orb" : "presence.preview.bar",
                                        l10n.tr(hybrid ? "settings.behavior.bar.hybrid" : "settings.behavior.bar.classic")))
    }
}

/// The orb grows out of the notch, which is drawn above it, and goes back the same way.
private struct OrbBirth: ViewModifier {
    let layout: ScreenPresencePreview.Layout
    let height: CGFloat
    let born: Bool

    func body(content: Content) -> some View {
        content
            .scaleEffect(born ? 1 : 0.3, anchor: UnitPoint(x: 0.5, y: layout.orb.midY / height))
            .offset(y: born ? 0 : -layout.orb.maxY + layout.scale * 6)
    }
}

struct MenuBarSample: View {
    let scale: CGFloat

    var body: some View {
        let notch = ScreenPresencePreview.Layout.notch
        ZStack(alignment: .top) {
            Rectangle().fill(.black.opacity(0.26))
            HStack(spacing: 13 * scale) {
                Image(systemName: "apple.logo").font(.system(size: 15 * scale, weight: .medium))
                word(34, 0.85)
                word(26, 0.5)
                word(30, 0.5)
                Spacer(minLength: 0)
                Image(systemName: "waveform").font(.system(size: 14 * scale, weight: .semibold))
                Image(systemName: "wifi").font(.system(size: 13 * scale, weight: .semibold))
                Image(systemName: "battery.75percent").font(.system(size: 15 * scale))
                word(38, 0.7)
            }
            .foregroundStyle(.white.opacity(0.88))
            .padding(.horizontal, 18 * scale)
            .frame(maxHeight: .infinity)
            UnevenRoundedRectangle(bottomLeadingRadius: 11 * scale, bottomTrailingRadius: 11 * scale, style: .continuous)
                .fill(.black)
                .frame(width: notch.width * scale, height: notch.height * scale)
        }
    }

    private func word(_ width: CGFloat, _ opacity: Double) -> some View {
        Capsule().fill(.white.opacity(opacity)).frame(width: width * scale, height: 5 * scale)
    }
}

/// The open, empty bar in one of its two layouts, with the measures of `CommandPanelView`.
private struct OpenBarSample: View {
    let hybrid: Bool
    let scale: CGFloat

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: (hybrid ? 24 : CommandPanelView.expandedRadius) * scale, style: .continuous)
        ZStack {
            shape.fill(hybrid
                ? LinearGradient(colors: [Color(white: 0.12), Color(white: 0.057)], startPoint: .topLeading, endPoint: .bottomTrailing)
                : LinearGradient(colors: [Color(white: 0.122), Color(white: 0.078)], startPoint: .top, endPoint: .bottom))
                .shadow(color: .black.opacity(0.35), radius: 14 * scale, y: 6 * scale)
            shape.strokeBorder(.white.opacity(0.13), lineWidth: 0.75)
            VStack(spacing: 0) {
                HStack(spacing: CommandPanelView.glyphGap * scale) {
                    Circle().fill(Color.uiAccent).frame(width: 7 * scale, height: 7 * scale)
                        .frame(width: CommandPanelView.glyphWidth * scale)
                    Text(L10n.tr("bar.prompt.talk_or_type"))
                        .font(.system(size: 15 * scale))
                        .foregroundStyle(.white.opacity(0.45))
                        .lineLimit(1)
                    Spacer(minLength: 0)
                }
                .padding(.leading, CommandPanelView.leadingPadding * scale)
                .frame(height: CommandPanelView.rowHeight * scale)
                ZStack {
                    if hybrid { hybridTools.transition(.opacity) } else { classicTools.transition(.opacity) }
                }
                .frame(maxHeight: .infinity)
                .padding(.bottom, 4 * scale)
            }
        }
    }

    private var hybridTools: some View {
        HStack(spacing: 13 * scale) {
            model
            strength
            Spacer(minLength: 0)
            tool("gearshape")
            tool("bookmark")
            Circle().fill(.white).frame(width: 34 * scale, height: 34 * scale)
                .overlay(Image(systemName: "mic").font(.system(size: 15 * scale, weight: .semibold)).foregroundStyle(.black))
        }
        .padding(.leading, 20 * scale)
        .padding(.trailing, 16 * scale)
    }

    private var classicTools: some View {
        HStack(spacing: 8 * scale) {
            model.padding(.horizontal, 9 * scale).frame(height: 26 * scale).background(Capsule().fill(.white.opacity(0.08)))
            strength.padding(.horizontal, 9 * scale).frame(height: 26 * scale).background(Capsule().fill(.white.opacity(0.08)))
            Spacer(minLength: 0)
            tool("gearshape")
            tool("bookmark")
            HStack(spacing: 5 * scale) {
                Image(systemName: "mic").font(.system(size: 12 * scale))
                word(34, 0.55)
            }
            .foregroundStyle(.white.opacity(0.8))
            .padding(.horizontal, 9 * scale)
            .frame(height: 26 * scale)
            .background(Capsule().fill(.white.opacity(0.07)))
            Circle().fill(.white.opacity(0.08)).frame(width: 26 * scale, height: 26 * scale)
                .overlay(Image(systemName: "arrow.up").font(.system(size: 12 * scale, weight: .bold)).foregroundStyle(.white.opacity(0.35)))
        }
        .padding(.leading, 32 * scale)
        .padding(.trailing, 8 * scale)
    }

    private var model: some View {
        HStack(spacing: 6 * scale) {
            Image(systemName: "sparkle").font(.system(size: 11 * scale, weight: .semibold)).foregroundStyle(Color.uiAccent)
            word(62, 0.5)
        }
    }

    private var strength: some View {
        HStack(alignment: .bottom, spacing: 1.5 * scale) {
            ForEach(0..<4, id: \.self) { index in
                Capsule().fill(.white.opacity(index < 2 ? 0.78 : 0.22)).frame(width: 2 * scale, height: (3 + CGFloat(index) * 2.4) * scale)
            }
        }
    }

    private func tool(_ symbol: String) -> some View {
        Image(systemName: symbol).font(.system(size: 13 * scale, weight: .medium)).foregroundStyle(.white.opacity(0.55))
    }

    private func word(_ width: CGFloat, _ opacity: Double) -> some View {
        Capsule().fill(.white.opacity(opacity)).frame(width: width * scale, height: 5 * scale)
    }
}

/// What tells the two layouts apart: the answer under the field, or above it.
private struct BarLayoutSample: View {
    let hybrid: Bool
    let colors: PaletteColors

    var body: some View {
        ZStack {
            AppearanceWallpaper(colors: colors)
            VStack(alignment: .leading, spacing: 0) {
                if hybrid {
                    answer.padding(.top, 9)
                    Spacer(minLength: 0)
                    Rectangle().fill(.white.opacity(0.1)).frame(height: 0.5)
                    field
                } else {
                    field
                    Rectangle().fill(.white.opacity(0.1)).frame(height: 0.5)
                    Spacer(minLength: 0)
                    answer.padding(.bottom, 9)
                }
            }
            .padding(.horizontal, 10)
            .frame(width: 136, height: 48)
            .background {
                RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color(white: 0.09))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(.white.opacity(0.15), lineWidth: 0.75))
                    .shadow(color: .black.opacity(0.35), radius: 6, y: 3)
            }
        }
        .environment(\.colorScheme, .dark)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private var answer: some View {
        VStack(alignment: .leading, spacing: 4) {
            Capsule().fill(.white.opacity(0.75)).frame(width: 104, height: 3)
            Capsule().fill(.white.opacity(0.75)).frame(width: 72, height: 3)
        }
    }

    private var field: some View {
        HStack(spacing: 5) {
            Circle().fill(Color.uiAccent).frame(width: 4, height: 4)
            Capsule().fill(.white.opacity(0.32)).frame(width: 40, height: 3)
            Spacer(minLength: 0)
            Circle().fill(.white.opacity(hybrid ? 1 : 0.3)).frame(width: hybrid ? 11 : 8, height: hybrid ? 11 : 8)
        }
        .frame(height: 21)
    }
}
