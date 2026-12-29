import AppKit
import SwiftUI
import GlideCore

/// The names of the look's parts, as shown in Settings.
enum AppearanceCopy {
    static func name(_ group: String, _ value: String) -> String {
        let key = "settings.appearance.\(group).\(value)"
        return L10n.tr(key)
    }

    static func name(_ preset: AppearanceStyle.Preset) -> String { name("preset", preset.rawValue) }
    static func name(_ palette: AppearanceStyle.Palette) -> String { name("palette", palette.rawValue) }
    static func name(_ line: AppearanceStyle.Line) -> String { name("line", line.rawValue) }
    static func name(_ weight: AppearanceStyle.Weight) -> String { name("weight", weight.rawValue) }
    static func name(_ motion: AppearanceStyle.Motion) -> String { name("motion", motion.rawValue) }
    static func name(_ orb: AppearanceStyle.Orb) -> String { name("orb", orb.rawValue) }
    static func name(_ shape: AppearanceStyle.OrbShape) -> String { name("orb.shape", shape.rawValue) }
    static func name(_ kind: HintSampleView.Kind) -> String { name("kind", kind.rawValue) }
    static func detail(_ orb: AppearanceStyle.Orb) -> String { name("orb.\(orb.rawValue)", "detail") }
    static func caption(_ kind: HintSampleView.Kind) -> String { name("caption", kind.rawValue) }

    /// A quiet word when a custom color could be taken for the warning orange or the error red.
    static func clash(of style: AppearanceStyle) -> String? {
        guard style.palette == .custom else { return nil }
        let shown = [style.colors.main, style.colors.accent(dark: true)]
        func gap(_ color: UInt32) -> Double { shown.map { $0.distance(to: HexColor(color)) }.min() ?? 1 }
        let notice = gap(0xff6b29), error = gap(0xff453a)
        guard min(notice, error) < 0.1 else { return nil }
        return L10n.tr(notice <= error ? "settings.appearance.color.near_notice" : "settings.appearance.color.near_error")
    }
}

/// How often parts of the section were evaluated or drawn, for tests.
@MainActor
enum AppearanceWork {
    enum Part: Hashable { case section, stage, wallpaper, thumbnail, layers }
    static var counts: [Part: Int] = [:]
    static func note(_ part: Part) { counts[part, default: 0] += 1 }
}

/// How the section moves: one family of short springs, and nothing with Reduce Motion.
enum AppearanceMotion {
    static let choice = Animation.spring(response: 0.3, dampingFraction: 0.82)
    static let lift = choice
    static let press = Animation.spring(response: 0.2, dampingFraction: 0.82)
    /// A new color spreading over the window.
    static let flow = Animation.easeInOut(duration: 0.25)
}

/// The desktop behind a sample, tinted by the palette: two glows in the lower corners over a deep vertical blend.
/// A new palette flows into it when the change is animated.
struct AppearanceWallpaper: View, Animatable {
    private var paint: Paint
    var animatableData: Paint {
        get { paint }
        set { paint = newValue }
    }

    init(colors: PaletteColors, light: Bool = false) {
        let white = HexColor(0xffffff)
        paint = Paint([
            light ? colors.soft.mixed(with: white, by: 0.84) : colors.deep.mixed(with: HexColor(0x0a0e18), by: 0.8),
            light ? HexColor(0xf6f7fa) : colors.violet.mixed(with: HexColor(0x0d121f), by: 0.78),
            light ? colors.soft.mixed(with: white, by: 0.55) : colors.main.mixed(with: HexColor(0x0b0f1a), by: 0.42),
            light ? colors.dark.mixed(with: white, by: 0.62) : colors.dark.mixed(with: HexColor(0x0b0f1a), by: 0.5),
        ])
    }

    /// The top, the bottom, the left and the right glow.
    struct Paint: VectorArithmetic {
        private var parts: [SIMD4<Double>]

        init(_ colors: [HexColor]) { parts = colors.map { SIMD4($0.red, $0.green, $0.blue, 0) } }
        private init(parts: [SIMD4<Double>]) { self.parts = parts }

        func color(_ index: Int) -> Color { Color(.sRGB, red: parts[index].x, green: parts[index].y, blue: parts[index].z) }

        static let zero = Paint(parts: Array(repeating: .zero, count: 4))
        static func + (a: Self, b: Self) -> Self { Paint(parts: zip(a.parts, b.parts).map { $0 + $1 }) }
        static func - (a: Self, b: Self) -> Self { Paint(parts: zip(a.parts, b.parts).map { $0 - $1 }) }
        mutating func scale(by amount: Double) { parts = parts.map { $0 * amount } }
        var magnitudeSquared: Double { parts.reduce(0) { $0 + ($1 * $1).sum() } }
    }

    var body: some View {
        let _ = AppearanceWork.note(.wallpaper)
        let (top, bottom, left, right) = (paint.color(0), paint.color(1), paint.color(2), paint.color(3))
        Canvas { context, size in
            let whole = Path(CGRect(origin: .zero, size: size))
            context.fill(whole, with: .linearGradient(Gradient(colors: [top, bottom]), startPoint: .zero, endPoint: CGPoint(x: 0, y: size.height)))
            func glow(_ color: Color, center: UnitPoint, radius: CGSize, end: CGFloat) {
                var glow = context
                glow.translateBy(x: center.x * size.width, y: center.y * size.height)
                glow.scaleBy(x: radius.width * size.width, y: radius.height * size.height)
                glow.fill(Path(ellipseIn: CGRect(x: -1, y: -1, width: 2, height: 2)),
                          with: .radialGradient(Gradient(stops: [.init(color: color, location: 0),
                                                                 .init(color: color.opacity(0), location: end)]),
                                                center: .zero, startRadius: 0, endRadius: 1))
            }
            glow(right, center: UnitPoint(x: 1.01, y: 0.95), radius: CGSize(width: 0.85, height: 0.9), end: 0.7)
            glow(left, center: UnitPoint(x: 0.05, y: 1.05), radius: CGSize(width: 0.9, height: 0.8), end: 0.72)
            if let grain = Self.grain { context.fill(whole, with: .tiledImage(grain)) }
        }
    }

    /// Specks one or two steps of 255 strong, one per pixel: they break up the bands of a dark, slow gradient.
    private static let grain: Image? = {
        let side = 128
        var seed: UInt32 = 0x9e37_79b9
        var pixels: [UInt8] = []
        for _ in 0..<(side * side) {
            seed ^= seed << 13; seed ^= seed >> 17; seed ^= seed << 5
            let alpha = UInt8((seed >> 8) % 3), white = (seed >> 16) % 2 == 0
            pixels += [UInt8](repeating: white ? alpha : 0, count: 3) + [alpha]
        }
        guard let data = CGDataProvider(data: Data(pixels) as CFData), let space = CGColorSpace(name: CGColorSpace.sRGB),
              let tile = CGImage(width: side, height: side, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: side * 4, space: space,
                                 bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue), provider: data,
                                 decode: nil, shouldInterpolate: false, intent: .defaultIntent) else { return nil }
        return Image(decorative: tile, scale: 2)
    }()
}

/// Heading of one group: the name, what is chosen beside it, and an optional button at the end.
struct AppearanceHeading<Trailing: View>: View {
    let title: String
    var detail: String?
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(SettingsTheme.ink)
                .accessibilityAddTraits(.isHeader)
            if let detail {
                Text(detail)
                    .font(.system(size: 12))
                    .foregroundStyle(SettingsTheme.inkSecondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                    .contentTransition(.opacity)
            }
            Spacer(minLength: 8)
            trailing
        }
        .padding(.horizontal, 2)
        .frame(height: 20)
    }
}

extension AppearanceHeading where Trailing == EmptyView {
    init(title: String, detail: String? = nil) { self.init(title: title, detail: detail) { EmptyView() } }
}

/// A card to choose from: it lifts a little under the pointer, gives way when pressed, and its white ring glides
/// over from the card chosen before. `content` gets the number of times the pointer came in, to play a sample once.
struct AppearanceCard<Content: View>: View {
    let label: String
    var hint: String?
    let isSelected: Bool
    let ring: Namespace.ID
    var onEnter: () -> Void = {}
    let action: () -> Void
    @ViewBuilder let content: (_ visits: Int) -> Content

    @State private var hovered = false
    @State private var visits = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: 12, style: .continuous) }

    var body: some View {
        Button(action: action) {
            content(visits)
                .overlay { shape.fill(.white.opacity(hovered ? 0.045 : 0)).allowsHitTesting(false) }
                .clipShape(shape)
                .overlay { shape.strokeBorder(.white.opacity(hovered ? 0.14 : 0.06)) }
                .overlay {
                    if isSelected {
                        shape.strokeBorder(.white, lineWidth: 2)
                            .matchedGeometryEffect(id: "ring", in: ring)
                    }
                }
                .contentShape([.interaction, .focusEffect], shape)
        }
        .buttonStyle(AppearancePress())
        .shadow(color: .black.opacity(hovered ? 0.32 : 0), radius: 9, y: 5)
        .offset(y: hovered && !reduceMotion ? -2 : 0)
        .zIndex(isSelected ? 1 : 0)
        .onHover { inside in
            guard inside != hovered else { return }
            withAnimation(reduceMotion ? nil : AppearanceMotion.lift) { hovered = inside }
            guard inside, !reduceMotion else { return }
            visits += 1
            onEnter()
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityHint(hint ?? "")
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction(.default, action)
    }
}

/// Gives way under the pointer.
struct AppearancePress: ButtonStyle {
    var scale: CGFloat = 0.98
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? scale : 1)
            .brightness(configuration.isPressed && reduceMotion ? -0.05 : 0)
            .animation(reduceMotion ? nil : AppearanceMotion.press, value: configuration.isPressed)
    }
}

/// A few short options in a row; the selection slides to the one clicked. With nil none of them is chosen yet.
struct AppearanceSegments<Value: Hashable>: View {
    let label: String
    let options: [Value]
    let selection: Value?
    let title: (Value) -> String
    let onSelect: (Value) -> Void

    @State private var hovered: Value?
    @Namespace private var pill
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        HStack(spacing: 0) {
            ForEach(options, id: \.self) { option in
                let isSelected = option == selection
                Button { onSelect(option) } label: {
                    Text(title(option))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(isSelected || hovered == option ? SettingsTheme.ink : SettingsTheme.inkSecondary)
                        .lineLimit(1)
                        .fixedSize()
                        .padding(.horizontal, 11)
                        .frame(height: 24)
                        .background {
                            if isSelected {
                                RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                                    .fill(Color(white: 0.23))
                                    .overlay(RoundedRectangle(cornerRadius: 6.5, style: .continuous).fill(Color.uiAccent.opacity(0.2)))
                                    .shadow(color: .black.opacity(0.3), radius: 1.5, y: 1)
                                    .matchedGeometryEffect(id: "pill", in: pill)
                            }
                        }
                        .contentShape([.interaction, .focusEffect], RoundedRectangle(cornerRadius: 6.5, style: .continuous))
                }
                .buttonStyle(AppearancePress())
                .zIndex(isSelected ? 0 : 1)
                .onHover { inside in
                    if inside { hovered = option } else if hovered == option { hovered = nil }
                }
                .accessibilityLabel(title(option))
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
        .padding(3)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(.white.opacity(0.06)))
        .opacity(isEnabled ? 1 : 0.5)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(label)
    }
}

/// A choice in a form: its name, then the segments at the end, or below it where they don't fit.
struct AppearanceChoice<Value: Hashable>: View {
    let title: String
    /// Said instead of the title where several choices share it.
    var label: String?
    let options: [Value]
    let selection: Value?
    let name: (Value) -> String
    let onSelect: (Value) -> Void

    var body: some View {
        let words = Text(title).font(.system(size: 13)).foregroundStyle(SettingsTheme.ink).fixedSize().accessibilityHidden(true)
        let segments = AppearanceSegments(label: label ?? title, options: options, selection: selection, title: name) { value in
            if value != selection { withAnimation(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? nil : AppearanceMotion.choice) { onSelect(value) } }
        }
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) { words; Spacer(minLength: 8); segments }
            VStack(alignment: .leading, spacing: 8) { words; segments }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// One setting in a card: its name, then the control at the end.
struct AppearanceRow<Control: View>: View {
    let title: String
    var isFirst = false
    @ViewBuilder var control: Control

    var body: some View {
        HStack(spacing: 12) {
            Text(title)
                .font(.system(size: 13))
                .foregroundStyle(SettingsTheme.ink)
                .accessibilityHidden(true)
            Spacer(minLength: 8)
            control
        }
        .padding(.leading, 14)
        .padding(.trailing, 10)
        .frame(minHeight: 46)
        .overlay(alignment: .top) {
            if !isFirst { Rectangle().fill(SettingsTheme.hairline).frame(height: 1) }
        }
    }
}

/// A round color to choose. The ring around the chosen one glides like the cards' ring.
struct AppearanceSwatch: View {
    let label: String
    let colors: PaletteColors
    let isSelected: Bool
    let ring: Namespace.ID
    var symbol: String?
    var size: CGFloat = 28
    let action: () -> Void

    @State private var hovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button(action: action) {
            Circle()
                .fill(LinearGradient(stops: [.init(color: Color(colors.light), location: 0), .init(color: Color(colors.main), location: 0.48),
                                             .init(color: Color(colors.dark), location: 1)],
                                     startPoint: UnitPoint(x: 0.07, y: 0.25), endPoint: UnitPoint(x: 0.93, y: 0.75)))
                .overlay {
                    if let symbol {
                        Image(systemName: symbol)
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(Color(colors.ink(on: colors.main)))
                    }
                }
                .frame(width: size, height: size)
                .scaleEffect(hovered && !reduceMotion ? 1.1 : 1)
                .background {
                    if isSelected {
                        Circle().strokeBorder(.white, lineWidth: 2)
                            .frame(width: size + 9, height: size + 9)
                            .matchedGeometryEffect(id: "ring", in: ring)
                    }
                }
                .contentShape([.interaction, .focusEffect], Circle())
        }
        .buttonStyle(AppearancePress(scale: 0.92))
        .onHover { inside in withAnimation(reduceMotion ? nil : AppearanceMotion.lift) { hovered = inside } }
        .help(label)
        .accessibilityLabel(label)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
