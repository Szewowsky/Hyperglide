import SwiftUI
import GlideCore

/// "Appearance": the look of the marks, the orb and the accent, with a live preview pinned above the choices.
/// Nothing here moves while the pointer rests.
struct SettingsAppearanceView: View {
    var compact = false

    @State private var editor: AppearanceEditor
    @State private var paneWidth: CGFloat = 0
    @State private var scrollWidth: CGFloat = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(settings: AppSettings, compact: Bool = false) {
        self.compact = compact
        _editor = State(initialValue: AppearanceEditor(settings: settings))
    }

    private var margin: CGFloat { compact ? 20 : 28 }
    /// The strip an always-visible scroll bar takes; given back by the margin, so the cards end where the stage does.
    private var gutter: CGFloat { scrollWidth > 0 ? min(max(paneWidth - scrollWidth, 0), margin) : Self.lastGutter }
    /// So that the section opens at its final width.
    @MainActor private static var lastGutter: CGFloat = 0

    var body: some View {
        let _ = AppearanceWork.note(.section)
        VStack(spacing: 0) {
            VStack(spacing: 8) {
                StagePane(editor: editor, compact: compact)
                KindPane(editor: editor, compact: compact)
            }
            .frame(maxWidth: Self.maxWidth)
            .padding(.horizontal, margin)
            .padding(.top, compact ? 10 : 14)
            .padding(.bottom, 6)

            ScrollView {
                VStack(alignment: .leading, spacing: compact ? 18 : 20) {
                    PresetPane(editor: editor, compact: compact)
                    ColorPane(editor: editor, compact: compact)
                    OrbPane(editor: editor, compact: compact)
                    LinePane(editor: editor)
                }
                .frame(maxWidth: Self.maxWidth)
                .padding(.leading, margin)
                .padding(.trailing, margin - gutter)
                .padding(.top, 10)
                .padding(.bottom, 24)
                .frame(maxWidth: .infinity)
                .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { width in
                    scrollWidth = width
                    if paneWidth > 0 { Self.lastGutter = gutter }
                }
            }
            .overlay(alignment: .top) {
                LinearGradient(colors: [SettingsTheme.canvas, SettingsTheme.canvas.opacity(0)], startPoint: .top, endPoint: .bottom)
                    .frame(height: 10)
                    .allowsHitTesting(false)
            }
        }
        .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { paneWidth = $0 }
        .onChange(of: reduceMotion, initial: true) { editor.reduceMotion = reduceMotion }
        .onAppear { editor.open() }
        .onDisappear { editor.close() }
    }

    private static let maxWidth: CGFloat = 760
}

// MARK: - Panes

// Each pane reads only the parts of the look it shows, so an event redraws just what follows it.

private struct StagePane: View {
    let editor: AppearanceEditor
    let compact: Bool
    @ObservedObject private var l10n = AppLocalization.shared

    var body: some View {
        AppearanceStage(style: editor.live, kind: editor.kind, replay: editor.replay, orbState: editor.stageOrb,
                        light: Bindable(editor).lightStage, compact: compact, isDragging: editor.isDragging, onReplay: editor.playAgain)
    }
}

private struct KindPane: View {
    let editor: AppearanceEditor
    let compact: Bool
    @ObservedObject private var l10n = AppLocalization.shared

    var body: some View {
        AppearanceKindRow(style: editor.saved, selection: editor.kind, compact: compact, onSelect: editor.show)
    }
}

private struct PresetPane: View {
    let editor: AppearanceEditor
    let compact: Bool
    @ObservedObject private var l10n = AppLocalization.shared
    @Namespace private var ring

    var body: some View {
        let chosen = editor.live.preset, base = editor.live.basePreset
        VStack(alignment: .leading, spacing: 8) {
            AppearanceHeading(title: l10n.tr("settings.appearance.presets.title"),
                              detail: chosen == nil ? L10n.format("settings.appearance.presets.based_on", AppearanceCopy.name(base)) : nil) {
                if chosen == nil {
                    Button(l10n.tr("settings.appearance.presets.restore")) { editor.choose(recolors: true) { $0.apply($0.basePreset) } }
                        .buttonStyle(AppearanceQuietButton())
                        .transition(.opacity)
                }
            }
            let cards = AppearanceStyle.Preset.allCases
            Grid(horizontalSpacing: 10, verticalSpacing: 10) {
                ForEach(0..<2, id: \.self) { row in
                    GridRow {
                        ForEach(cards[(row * 3)..<(row * 3 + 3)], id: \.self) { preset in
                            AppearanceCard(label: AppearanceCopy.name(preset), isSelected: chosen == preset, ring: ring,
                                           action: { editor.choose(recolors: true) { $0.apply(preset) } }) { visits in
                                AppearancePresetSample(preset: preset, replay: visits, compact: compact).equatable()
                            }
                        }
                    }
                }
            }
        }
    }
}

private struct ColorPane: View {
    let editor: AppearanceEditor
    let compact: Bool
    @ObservedObject private var l10n = AppLocalization.shared
    @Namespace private var ring

    var body: some View {
        let style = editor.live
        VStack(alignment: .leading, spacing: 8) {
            // The note takes the place of the name, so nothing below moves while a color is dragged past a warning.
            AppearanceHeading(title: l10n.tr("settings.appearance.color.title"),
                              detail: AppearanceCopy.clash(of: style) ?? AppearanceCopy.name(style.palette))
            HStack(spacing: compact ? 7 : 11) {
                ForEach(AppearanceStyle.Palette.allCases.filter { $0 != .custom }, id: \.self) { palette in
                    swatch(palette, of: style)
                }
                Rectangle().fill(SettingsTheme.hairline).frame(width: 1, height: 22)
                swatch(.custom, of: style)
                ColorPicker(l10n.tr("settings.appearance.color.pick"), selection: customColor, supportsOpacity: false)
                    .labelsHidden()
                    .help(l10n.tr("settings.appearance.color.pick"))
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(SettingsCardBackground())
        }
    }

    private func swatch(_ palette: AppearanceStyle.Palette, of style: AppearanceStyle) -> some View {
        var sample = style
        sample.palette = palette
        return AppearanceSwatch(label: AppearanceCopy.name(palette), colors: sample.colors, isSelected: style.palette == palette,
                                ring: ring, symbol: palette == .custom ? "eyedropper" : nil, size: compact ? 25 : 28) {
            editor.choose(recolors: true) { $0.palette = palette }
        }
    }

    private var customColor: Binding<Color> {
        Binding(get: { Color(HexColor(hex: editor.live.customHex) ?? HexColor(0x0270fd)) },
                set: { picked in
                    guard let hex = Self.hex(of: picked) else { return }
                    editor.drag(replays: true) { $0.customHex = hex; $0.palette = .custom }
                })
    }

    /// "#rrggbb" of a picked color, brought into sRGB.
    private static func hex(of color: Color) -> String? {
        guard let color = NSColor(color).usingColorSpace(.sRGB) else { return nil }
        func part(_ value: CGFloat) -> Double { min(max(Double(value), 0), 1) }
        return HexColor(red: part(color.redComponent), green: part(color.greenComponent), blue: part(color.blueComponent)).hex
    }
}

private struct OrbPane: View {
    let editor: AppearanceEditor
    let compact: Bool
    @ObservedObject private var l10n = AppLocalization.shared
    @Namespace private var ring

    var body: some View {
        let style = editor.saved
        VStack(alignment: .leading, spacing: 8) {
            AppearanceHeading(title: l10n.tr("settings.appearance.orb.title"), detail: AppearanceCopy.name(style.orb))
            HStack(spacing: 8) {
                ForEach(AppearanceStyle.Orb.allCases, id: \.self) { orb in
                    AppearanceOrbCard(style: style, orb: orb, ring: ring) {
                        editor.choose { $0.orb = orb }
                        editor.greet()
                    }
                }
            }
            .disabled(!style.showsOrb)
            .opacity(style.showsOrb ? 1 : 0.4)
            Text(AppearanceCopy.detail(style.orb))
                .font(.system(size: 12))
                .foregroundStyle(SettingsTheme.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .contentTransition(.opacity)
                .padding(.horizontal, 2)
                .padding(.bottom, 2)
            VStack(spacing: 0) {
                AppearanceRow(title: l10n.tr("settings.appearance.orb.shows"), isFirst: true) {
                    Toggle(l10n.tr("settings.appearance.orb.shows"),
                           isOn: Binding(get: { style.showsOrb }, set: { shows in editor.choose { $0.showsOrb = shows } }))
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .tint(Color.uiAccent)
                }
                Group {
                    AppearanceRow(title: l10n.tr("settings.appearance.orb.shape")) {
                        AppearanceSegments(label: l10n.tr("settings.appearance.orb.shape"), options: AppearanceStyle.OrbShape.allCases,
                                           selection: style.orbShape, title: { AppearanceCopy.name($0) }) { shape in editor.choose { $0.orbShape = shape } }
                    }
                    AppearanceRow(title: l10n.tr("settings.appearance.orb.size")) {
                        OrbSizeSlider(editor: editor, compact: compact)
                    }
                }
                .disabled(!style.showsOrb)
                .opacity(style.showsOrb ? 1 : 0.4)
            }
            .background(SettingsCardBackground())
        }
    }
}

/// Only the orb on the stage follows it, live under the finger; the mark has no reason to play again.
private struct OrbSizeSlider: View {
    let editor: AppearanceEditor
    let compact: Bool
    @ObservedObject private var l10n = AppLocalization.shared

    var body: some View {
        let size = editor.live.orbSize, value = L10n.format("settings.appearance.orb.size.value", String(Int(size)))
        HStack(spacing: 10) {
            Slider(value: Binding(get: { size }, set: { size in editor.drag(replays: false) { $0.orbSize = size.rounded() } }),
                   in: AppearanceStyle.orbSizes) { Text(l10n.tr("settings.appearance.orb.size")) }
                .labelsHidden()
                .controlSize(.small)
                .tint(Color.uiAccent)
                .frame(width: compact ? 150 : 200)
                .accessibilityValue(value)
            Text(value)
                .font(.system(size: 12))
                .monospacedDigit()
                .foregroundStyle(SettingsTheme.inkSecondary)
                .frame(width: 38, alignment: .trailing)
                .accessibilityHidden(true)
        }
        .padding(.trailing, 4)
    }
}

private struct LinePane: View {
    let editor: AppearanceEditor
    @ObservedObject private var l10n = AppLocalization.shared
    @Namespace private var ring

    var body: some View {
        let style = editor.saved
        VStack(alignment: .leading, spacing: 8) {
            AppearanceHeading(title: l10n.tr("settings.appearance.line.title"), detail: AppearanceCopy.name(style.line))
            HStack(spacing: 8) {
                ForEach(AppearanceStyle.Line.allCases, id: \.self) { line in
                    AppearanceCard(label: AppearanceCopy.name(line), isSelected: style.line == line, ring: ring,
                                   action: { editor.choose { $0.line = line } }) { visits in
                        AppearanceLineSample(style: style, line: line, replay: visits).equatable()
                    }
                }
            }
            VStack(spacing: 0) {
                AppearanceRow(title: l10n.tr("settings.appearance.weight.title"), isFirst: true) {
                    AppearanceSegments(label: l10n.tr("settings.appearance.weight.title"), options: AppearanceStyle.Weight.allCases,
                                       selection: style.weight, title: { AppearanceCopy.name($0) }) { weight in editor.choose { $0.weight = weight } }
                }
                AppearanceRow(title: l10n.tr("settings.appearance.motion.title")) {
                    AppearanceSegments(label: l10n.tr("settings.appearance.motion.title"), options: AppearanceStyle.Motion.allCases,
                                       selection: style.motion, title: { AppearanceCopy.name($0) }) { motion in editor.choose { $0.motion = motion } }
                }
                AppearanceRow(title: l10n.tr("settings.appearance.caption_style.title")) {
                    AppearanceSegments(label: l10n.tr("settings.appearance.caption_style.title"), options: [false, true], selection: style.captionPlate,
                                       title: { AppearanceCopy.name("caption_style", $0 ? "plate" : "plain") }) { plate in editor.choose { $0.captionPlate = plate } }
                }
            }
            .background(SettingsCardBackground())
            .padding(.top, 4)
        }
    }
}

// MARK: - Samples

/// A preset on its own wallpaper: a button, an arrow drawn its way, and the name.
struct AppearancePresetSample: View, Equatable {
    let preset: AppearanceStyle.Preset
    var replay = 0
    var compact = false
    @ObservedObject private var l10n = AppLocalization.shared

    init(preset: AppearanceStyle.Preset, replay: Int = 0, compact: Bool = false) {
        self.preset = preset
        self.replay = replay
        self.compact = compact
    }

    nonisolated static func == (a: Self, b: Self) -> Bool { a.preset == b.preset && a.replay == b.replay && a.compact == b.compact }

    var body: some View {
        let _ = AppearanceWork.note(.thumbnail)
        let style = AppearanceStyle(preset: preset)
        GeometryReader { geometry in
            let button = CGRect(x: geometry.size.width - (compact ? 82 : 98), y: compact ? 10 : 18, width: compact ? 72 : 80, height: compact ? 22 : 27)
            ZStack(alignment: .topLeading) {
                AppearanceWallpaper(colors: style.colors)
                Text(L10n.tr("settings.appearance.stage.button"))
                    .font(.system(size: compact ? 11.5 : 12.5, weight: .medium))
                    .foregroundStyle(Color(HexColor(0xeef1f6)))
                    .frame(width: button.width, height: button.height)
                    .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(.white.opacity(0.14)))
                    .offset(x: button.minX, y: button.minY)
                HintSampleView(style: style, target: button, replay: replay, route: arc(to: button))
                    .frame(width: geometry.size.width, height: geometry.size.height)
                Text(AppearanceCopy.name(preset))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                    .shadow(color: .black.opacity(0.55), radius: 2.5, y: 1)
                    .padding(.leading, 12)
                    .padding(.bottom, 9)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: compact ? 88 : 112)
        .environment(\.colorScheme, .dark)
        .allowsHitTesting(false)
    }

    /// Level for most of its way, then up to the button, all of it above the name.
    private func arc(to button: CGRect) -> [CGPoint] {
        let tip = CGPoint(x: button.midX, y: button.maxY + 7), reach = compact ? CGSize(width: 40, height: 20) : CGSize(width: 50, height: 28)
        let start = CGPoint(x: tip.x - reach.width, y: tip.y + reach.height)
        return OverlayShapes.resampled(OverlayShapes.bezier(start, CGPoint(x: start.x + reach.width * 0.62, y: start.y),
                                                            CGPoint(x: tip.x, y: tip.y + reach.height * 0.8), tip))
    }
}

/// One line style in the current color and weight.
struct AppearanceLineSample: View, Equatable {
    let style: AppearanceStyle
    let line: AppearanceStyle.Line
    var replay = 0
    @ObservedObject private var l10n = AppLocalization.shared

    init(style: AppearanceStyle, line: AppearanceStyle.Line, replay: Int = 0) {
        self.style = style
        self.line = line
        self.replay = replay
    }

    nonisolated static func == (a: Self, b: Self) -> Bool {
        a.line == b.line && a.replay == b.replay && a.style.colors == b.style.colors && a.style.weight == b.style.weight && a.style.motion == b.style.motion
    }

    var body: some View {
        let _ = AppearanceWork.note(.thumbnail)
        VStack(spacing: 4) {
            GeometryReader { geometry in
                HintSampleView(style: sample, target: .zero, replay: replay, route: Self.wave(in: geometry.size))
            }
            .frame(height: 44)
            Text(AppearanceCopy.name(line))
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(SettingsTheme.ink)
                .lineLimit(1)
                .fixedSize()
        }
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity)
        .background(SettingsTheme.card)
        .allowsHitTesting(false)
    }

    private static func wave(in size: CGSize) -> [CGPoint] {
        let start = CGPoint(x: size.width * 0.14, y: size.height * 0.68), end = CGPoint(x: size.width * 0.82, y: size.height * 0.32)
        let pull = size.width * 0.28
        return OverlayShapes.resampled(OverlayShapes.bezier(start, CGPoint(x: start.x + pull, y: start.y), CGPoint(x: end.x - pull, y: end.y), end))
    }

    private var sample: AppearanceStyle {
        var sample = style
        sample.line = line
        return sample
    }
}

/// One orb in the current color and shape, standing still in the pose that sets it apart. When the pointer comes in it lets
/// go, listens for a second and takes that pose again.
struct AppearanceOrbCard: View {
    let style: AppearanceStyle
    let orb: AppearanceStyle.Orb
    let ring: Namespace.ID
    let onSelect: () -> Void
    @ObservedObject private var l10n = AppLocalization.shared

    /// nil: at rest.
    @State private var state: OrbState?
    @State private var greeting: Task<Void, Never>?

    private var pose: OrbState {
        switch orb {
        case .wave: .listening(level: 0.7)
        case .drop, .buddy: .thinking
        case .clasp, .frame: .listening(level: 0)
        }
    }

    init(style: AppearanceStyle, orb: AppearanceStyle.Orb, ring: Namespace.ID, onSelect: @escaping () -> Void) {
        self.style = style
        self.orb = orb
        self.ring = ring
        self.onSelect = onSelect
    }

    var body: some View {
        AppearanceCard(label: AppearanceCopy.name(orb), hint: AppearanceCopy.detail(orb), isSelected: style.orb == orb, ring: ring,
                       onEnter: greet, action: onSelect) { _ in
            Sample(colors: style.colors, orb: sample, name: AppearanceCopy.name(orb), state: state ?? pose, isStill: state == nil && pose == .thinking)
                .equatable()
        }
        .onDisappear {
            greeting?.cancel()
            state = nil
        }
    }

    private struct Sample: View, Equatable {
        let colors: PaletteColors
        let orb: AppearanceStyle
        let name: String
        let state: OrbState
        let isStill: Bool

        nonisolated static func == (a: Self, b: Self) -> Bool {
            a.colors == b.colors && a.orb.orb == b.orb.orb && a.orb.orbShape == b.orb.orbShape && a.name == b.name && a.state == b.state && a.isStill == b.isStill
        }

        var body: some View {
            let _ = AppearanceWork.note(.thumbnail)
            VStack(spacing: 7) {
                // The sign belongs to the clasp: the others are told apart by their shape alone.
                OrbView(style: orb, state: state, size: 40, isStill: isStill, showsSign: orb.orb == .clasp)
                    .frame(height: 48)
                Text(name)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(SettingsTheme.ink)
                    .lineLimit(1)
                    .fixedSize()
            }
            .padding(.top, 11)
            .padding(.bottom, 9)
            .frame(maxWidth: .infinity)
            .background(SettingsTheme.card)
        }
    }

    private var sample: AppearanceStyle {
        var sample = style
        sample.orb = orb
        return sample
    }

    private func greet() {
        greeting?.cancel()
        greeting = Task {
            state = .idle
            try? await Task.sleep(for: .milliseconds(240))
            guard !Task.isCancelled else { return }
            await OrbGreeting.play { state = $0 }
            guard !Task.isCancelled else { return }
            state = nil
        }
    }
}

/// About a second of "listening" to a made-up voice, then rest.
@MainActor
enum OrbGreeting {
    static func play(_ show: (OrbState) -> Void) async {
        for level in [0.35, 0.85, 0.5, 0.95, 0.6, 0.25] {
            show(.listening(level: level))
            try? await Task.sleep(for: .milliseconds(170))
            if Task.isCancelled { return }
        }
        show(.idle)
    }
}

/// A text button that shows its plate only under the pointer.
struct AppearanceQuietButton: ButtonStyle {
    @State private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12))
            .foregroundStyle(hovered ? SettingsTheme.ink : SettingsTheme.inkSecondary)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(.white.opacity(configuration.isPressed ? 0.12 : hovered ? 0.08 : 0)))
            .contentShape(Rectangle())
            .onHover { hovered = $0 }
    }
}
