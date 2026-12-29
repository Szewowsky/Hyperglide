import SwiftUI
import GlideCore

/// The live preview at the top of the look settings: a small desktop with the orb, a window, and one mark on it.
struct AppearanceStage: View {
    let style: AppearanceStyle
    let kind: HintSampleView.Kind
    let replay: Int
    var orbState: OrbState = .idle
    @Binding var light: Bool
    let compact: Bool
    /// A color or a size is being dragged: everything follows it at once.
    var isDragging = false
    let onReplay: () -> Void

    @State private var sentence = CGRect.zero
    @State private var turns = 0.0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var height: CGFloat { compact ? 176 : 218 }
    /// Room for the largest orb, its corners included.
    private var orbCenter: CGFloat { 46 }

    var body: some View {
        let _ = AppearanceWork.note(.stage)
        GeometryReader { geometry in
            let window = Self.window(in: geometry.size, compact: compact)
            let button = Self.button(in: window, compact: compact)
            ZStack(alignment: .topLeading) {
                AppearanceWallpaper(colors: style.colors, light: light)
                    .transaction { if $0.animation != nil { $0.animation = AppearanceMotion.flow } }
                let rows = Self.stepButtons(in: window, compact: compact)
                mockWindow(buttons: (kind == .steps ? rows : [button]).map { $0.offsetBy(dx: -window.minX, dy: -window.minY) })
                    .frame(width: window.width, height: window.height)
                    .offset(x: window.minX, y: window.minY)
                if style.showsOrb {
                    OrbView(style: style, state: orbState, size: style.orbSize, flowsColor: !isDragging)
                        .position(x: geometry.size.width / 2, y: orbCenter)
                        .transition(reduceMotion ? .opacity : .scale(scale: 0.6).combined(with: .opacity))
                }
                HintSampleView(style: style, kind: kind, caption: AppearanceCopy.caption(kind), target: target(button, in: window), replay: replay,
                               stepTargets: rows, avoiding: avoiding(button, in: window), onLight: light, flows: !isDragging, fullReach: true)
                    .frame(width: geometry.size.width, height: geometry.size.height)
                    .allowsHitTesting(false)
            }
            .coordinateSpace(name: Self.space)
        }
        .frame(height: height)
        .environment(\.colorScheme, light ? .light : .dark)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(L10n.tr("settings.appearance.stage.label")), \(AppearanceCopy.name(kind))")
        .overlay(alignment: .topLeading) { backgroundSwitch.padding(10) }
        .overlay(alignment: .topTrailing) { replayButton.padding(10) }
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(.white.opacity(0.07)))
    }

    private static let space = "appearance-stage"

    private func target(_ button: CGRect, in window: CGRect) -> CGRect {
        switch kind {
        case .highlight: sentence == .zero ? button : sentence
        case .path: Self.trail(beside: button, in: window)
        default: button
        }
    }

    /// What a caption must not cover: the other words, and the window's upper edge.
    private func avoiding(_ button: CGRect, in window: CGRect) -> [CGRect] {
        let edge = CGRect(x: window.minX, y: window.minY - 12, width: window.width, height: 22)
        switch kind {
        case .steps: return []
        case .highlight: return [button, edge]
        case .arrow: return [sentence, edge]
        case .box, .circle, .path: return [sentence]
        }
    }

    /// Room for a line drawn freely beside the button, with its caption after it.
    static func trail(beside button: CGRect, in window: CGRect) -> CGRect {
        CGRect(x: button.maxX + 14, y: button.midY - 17, width: min(140, window.maxX - button.maxX - 74), height: 34)
    }

    /// The sample window: centered, running off the bottom edge.
    static func window(in stage: CGSize, compact: Bool) -> CGRect {
        let width = min(430, stage.width - (compact ? 56 : 80)), top: CGFloat = compact ? 88 : 96
        return CGRect(x: ((stage.width - width) / 2).rounded(), y: top, width: width, height: stage.height - top + 20)
    }

    /// The button pointed at, with room for a mark and its caption on the right.
    static func button(in window: CGRect, compact: Bool) -> CGRect {
        CGRect(x: window.minX + (window.width * (compact ? 0.27 : 0.4)).rounded(), y: window.minY + (compact ? 42 : 54), width: 82, height: 28)
    }

    /// The three buttons of "Steps", one above another.
    static func stepButtons(in window: CGRect, compact: Bool) -> [CGRect] {
        (0..<3).map {
            CGRect(x: window.minX + 20, y: window.minY + (compact ? 6 : 11) + CGFloat($0) * (compact ? 27 : 36),
                   width: 86, height: compact ? 22 : 28)
        }
    }

    private func mockWindow(buttons: [CGRect]) -> some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        return ZStack(alignment: .topLeading) {
            shape.fill(light ? Color(HexColor(0xfbfbfc)) : Color(HexColor(0x1c1e23)))
                .shadow(color: .black.opacity(light ? 0.16 : 0.4), radius: 14, y: 8)
            shape.strokeBorder(light ? .black.opacity(0.1) : .white.opacity(0.14), lineWidth: 0.5)
            Text(L10n.tr("settings.appearance.stage.sentence"))
                .font(.system(size: 13))
                .lineLimit(1)
                .fixedSize()
                .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .named(Self.space)) }) { sentence = $0.insetBy(dx: -3, dy: -1) }
                .offset(x: 20, y: compact ? 13 : 18)
                .opacity(buttons.count > 1 ? 0 : 1)
            let titles = ["settings.appearance.stage.button.import", "settings.appearance.stage.button.captions", "settings.appearance.stage.button"]
            ForEach(Array(zip(buttons, titles.suffix(buttons.count))), id: \.1) { button, title in
                Text(L10n.tr(title))
                    .font(.system(size: 13))
                    .frame(width: button.width, height: button.height)
                    .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(light ? .black.opacity(0.07) : .white.opacity(0.09)))
                    .offset(x: button.minX, y: button.minY)
            }
        }
        .foregroundStyle(light ? Color(HexColor(0x1c222b)) : Color(HexColor(0xeef1f6)))
    }

    private var backgroundSwitch: some View {
        HStack(spacing: 0) {
            ForEach([false, true], id: \.self) { value in
                let label = L10n.tr(value ? "settings.appearance.stage.background.light" : "settings.appearance.stage.background.dark")
                Button {
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.25)) { light = value }
                } label: {
                    Image(systemName: value ? "sun.max.fill" : "moon.fill")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.white.opacity(light == value ? 1 : 0.5))
                        .frame(width: 26, height: 20)
                        .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(.white.opacity(light == value ? 0.2 : 0)))
                        .contentShape(Rectangle())
                }
                .buttonStyle(AppearancePress(scale: 0.94))
                .help(label)
                .accessibilityLabel(label)
                .accessibilityAddTraits(light == value ? .isSelected : [])
            }
        }
        .padding(2)
        .background(StagePlate())
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L10n.tr("settings.appearance.stage.background"))
    }

    private var replayButton: some View {
        Button {
            withAnimation(reduceMotion ? nil : .spring(response: 0.6, dampingFraction: 0.85)) { turns -= 1 }
            onReplay()
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "arrow.counterclockwise")
                    .font(.system(size: 10, weight: .semibold))
                    .rotationEffect(.degrees(turns * 360))
                    .accessibilityHidden(true)
                Text(L10n.tr("settings.appearance.stage.replay")).font(.system(size: 12, weight: .medium))
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 9)
            .frame(height: 24)
            .background(StagePlate())
            .contentShape(Rectangle())
        }
        .buttonStyle(AppearancePress(scale: 0.96))
    }
}

/// The dark plate under the stage's own controls, readable on any wallpaper.
private struct StagePlate: View {
    var body: some View {
        RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color(HexColor(0x0a0d17)).opacity(0.72))
    }
}

/// The row under the stage: which kind of mark it shows.
struct AppearanceKindRow: View {
    let style: AppearanceStyle
    let selection: HintSampleView.Kind
    let compact: Bool
    let onSelect: (HintSampleView.Kind) -> Void

    @Namespace private var pill

    var body: some View {
        HStack(spacing: 4) {
            ForEach(HintSampleView.Kind.allCases, id: \.self) { kind in
                Item(style: style, kind: kind, isSelected: kind == selection, compact: compact, pill: pill) { onSelect(kind) }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L10n.tr("settings.appearance.kind.title"))
    }

    private struct Item: View {
        let style: AppearanceStyle
        let kind: HintSampleView.Kind
        let isSelected: Bool
        let compact: Bool
        let pill: Namespace.ID
        let action: () -> Void

        @State private var hovered = false
        @State private var visits = 0
        @Environment(\.accessibilityReduceMotion) private var reduceMotion

        private var title: String {
            compact && kind == .path ? L10n.tr("settings.appearance.kind.path.short") : AppearanceCopy.name(kind)
        }

        var body: some View {
            Button(action: action) {
                VStack(spacing: 2) {
                    AppearanceMarkIcon(style: style, kind: kind, replay: visits).equatable()
                    Text(title)
                        .font(.system(size: 11.5))
                        .foregroundStyle(isSelected || hovered ? SettingsTheme.ink : SettingsTheme.inkSecondary)
                        .lineLimit(1)
                        .fixedSize()
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, compact ? 3 : 5)
                .background {
                    if isSelected {
                        RoundedRectangle(cornerRadius: 9, style: .continuous).fill(.white.opacity(0.09))
                            .matchedGeometryEffect(id: "kind", in: pill)
                    } else if hovered {
                        RoundedRectangle(cornerRadius: 9, style: .continuous).fill(.white.opacity(0.05))
                    }
                }
                .contentShape([.interaction, .focusEffect], RoundedRectangle(cornerRadius: 9, style: .continuous))
            }
            .buttonStyle(AppearancePress())
            .onHover { inside in
                hovered = inside
                if inside, !reduceMotion { visits += 1 }
            }
            .help(AppearanceCopy.name(kind))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(AppearanceCopy.name(kind))
            .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
            .accessibilityAction(.default, action)
        }
    }
}

/// A mark in miniature: drawn at twice the size and scaled down, so it keeps its proportions.
private struct AppearanceMarkIcon: View, Equatable {
    let style: AppearanceStyle
    let kind: HintSampleView.Kind
    let replay: Int

    nonisolated static func == (a: Self, b: Self) -> Bool {
        a.kind == b.kind && a.replay == b.replay && a.style.colors == b.style.colors && a.style.line == b.style.line
            && a.style.weight == b.style.weight && a.style.motion == b.style.motion
    }

    private let size = CGSize(width: 92, height: 56)
    private var target: CGRect {
        switch kind {
        case .arrow: CGRect(x: 50, y: 18, width: 38, height: 20)
        case .path: CGRect(x: 15, y: 13, width: 62, height: 30)
        default: CGRect(x: 25, y: 18, width: 42, height: 20)
        }
    }

    private var targets: [CGRect] {
        kind == .steps ? (0..<3).map { CGRect(x: 52, y: 4 + CGFloat($0) * 18, width: 32, height: 12) } : [target]
    }

    var body: some View {
        let _ = AppearanceWork.note(.thumbnail)
        ZStack(alignment: .topLeading) {
            ForEach(kind == .path ? [] : targets, id: \.minY) { target in
                RoundedRectangle(cornerRadius: target.height / 4, style: .continuous).fill(.white.opacity(0.16))
                    .frame(width: target.width, height: target.height)
                    .offset(x: target.minX, y: target.minY)
            }
            HintSampleView(style: style, kind: kind, target: target, replay: replay, stepTargets: targets)
                .frame(width: size.width, height: size.height)
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .scaleEffect(0.5)
        .frame(width: size.width / 2, height: size.height / 2)
        .allowsHitTesting(false)
    }
}
