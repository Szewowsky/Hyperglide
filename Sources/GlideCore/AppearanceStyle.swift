import Foundation

/// How Hyperglide looks: its color, the marks it draws on screen and the orb. It only changes the look, never how long
/// a mark stays, what a recording shows or what is asked.
public struct AppearanceStyle: Codable, Equatable, Sendable {
    public enum Palette: String, Codable, CaseIterable, Sendable {
        case logo, lagoon, dusk, orchid, flamingo, neon, lime, graphite
        /// Built from `customHex`.
        case custom
    }

    public enum Line: String, Codable, CaseIterable, Sendable { case clean, gradient, pen, sketch, glow }
    public enum Weight: String, Codable, CaseIterable, Sendable {
        case thin, medium, bold
        /// The stroke in points.
        public var width: Double {
            switch self {
            case .thin: return 1.75
            case .medium: return 2.25
            case .bold: return 2.75
            }
        }
    }
    public enum Motion: String, Codable, CaseIterable, Sendable { case smooth, springy, trail, instant }
    public enum Orb: String, Codable, CaseIterable, Sendable { case wave, drop, buddy, clasp, frame }
    public enum OrbShape: String, Codable, CaseIterable, Sendable { case ball, bare, tile, outline }

    /// A ready-made combination of color, line, weight and motion. The orb is chosen on its own.
    public enum Preset: String, Codable, CaseIterable, Sendable {
        case hyperglide, aurora, ink, notebook, afterglow, quiet

        var parts: (palette: Palette, line: Line, weight: Weight, motion: Motion) {
            switch self {
            case .hyperglide: return (.logo, .clean, .medium, .smooth)
            case .aurora: return (.neon, .gradient, .bold, .trail)
            case .ink: return (.graphite, .pen, .bold, .smooth)
            case .notebook: return (.flamingo, .sketch, .medium, .springy)
            case .afterglow: return (.lagoon, .glow, .medium, .trail)
            case .quiet: return (.dusk, .clean, .thin, .instant)
            }
        }
    }

    public static let orbSizes: ClosedRange<Double> = 28...64

    public var palette: Palette
    /// "#rrggbb"; used only by `.custom`.
    public var customHex: String
    public var line: Line
    public var weight: Weight
    public var motion: Motion
    /// The preset applied last: after a change of its parts the look is still "based on" it.
    public private(set) var basePreset: Preset
    /// A dark plate behind the caption of a mark. Without it the caption has only a soft shadow.
    public var captionPlate: Bool
    public var showsOrb: Bool
    public var orb: Orb
    public var orbShape: OrbShape
    public var orbSize: Double

    public init(preset: Preset = .hyperglide, customHex: String = "#0270fd", captionPlate: Bool = false, showsOrb: Bool = true,
                orb: Orb = .buddy, orbShape: OrbShape = .ball, orbSize: Double = 44) {
        (palette, line, weight, motion) = preset.parts
        basePreset = preset
        self.customHex = customHex
        self.captionPlate = captionPlate
        self.showsOrb = showsOrb
        self.orb = orb
        self.orbShape = orbShape
        self.orbSize = min(max(orbSize, Self.orbSizes.lowerBound), Self.orbSizes.upperBound)
    }

    /// The preset this look is, or nil after a change of one of its parts.
    public var preset: Preset? {
        Preset.allCases.first { $0.parts == (palette, line, weight, motion) }
    }

    public mutating func apply(_ preset: Preset) {
        (palette, line, weight, motion) = preset.parts
        basePreset = preset
    }

    // MARK: Saving

    /// Every part is read on its own, so a value from a newer version costs only that part.
    public init(from decoder: Decoder) throws {
        let saved = try decoder.container(keyedBy: CodingKeys.self)
        func read<Value: Decodable>(_ key: CodingKeys, or fallback: Value) -> Value {
            ((try? saved.decodeIfPresent(Value.self, forKey: key)) ?? nil) ?? fallback
        }
        let plain = AppearanceStyle()
        self.init(customHex: read(.customHex, or: plain.customHex), captionPlate: read(.captionPlate, or: plain.captionPlate),
                  showsOrb: read(.showsOrb, or: plain.showsOrb), orb: read(.orb, or: plain.orb),
                  orbShape: read(.orbShape, or: plain.orbShape), orbSize: read(.orbSize, or: plain.orbSize))
        palette = read(.palette, or: plain.palette)
        line = read(.line, or: plain.line)
        weight = read(.weight, or: plain.weight)
        motion = read(.motion, or: plain.motion)
        basePreset = preset ?? read(.basePreset, or: plain.basePreset)
        if HexColor(hex: customHex) == nil { customHex = plain.customHex }
    }

    // MARK: Colors

    public var colors: PaletteColors {
        func fixed(_ a: UInt32, _ b: UInt32, _ c: UInt32, _ d: UInt32, _ e: UInt32, _ f: UInt32, _ spark: UInt32) -> PaletteColors {
            PaletteColors(light: .init(a), soft: .init(b), main: .init(c), deep: .init(d), violet: .init(e), dark: .init(f), spark: .init(spark))
        }
        switch palette {
        case .logo: return fixed(0x01f4fd, 0x01a7fd, 0x0270fd, 0x1230dc, 0x3a20f4, 0x4a0ffa, 0xdffcff)
        case .lagoon: return fixed(0x8dfff0, 0x2de2d0, 0x0aa9b4, 0x07667f, 0x0b6fae, 0x1450b8, 0xeafffb)
        case .dusk: return fixed(0xcfe1ff, 0x8db4ff, 0x5a80ff, 0x3040c4, 0x6a46ec, 0x8d39e8, 0xf4f8ff)
        case .orchid: return fixed(0xf6ccff, 0xdd92ff, 0xb054ff, 0x6b1fc9, 0xa02ff0, 0x7420ea, 0xfff2ff)
        case .flamingo: return fixed(0xffd3cf, 0xff9dbb, 0xff5fa8, 0x96207f, 0xcf37b4, 0x8f2ce4, 0xfff4f2)
        case .neon: return fixed(0x6ff7ff, 0x5ab4ff, 0x7d68ff, 0x4a1fb8, 0xc933f2, 0xff3fc0, 0xefffff)
        case .lime: return fixed(0xe9ff9e, 0xb4f060, 0x5fc944, 0x21813f, 0x1f9168, 0x137583, 0xfbffe8)
        case .graphite: return fixed(0xffffff, 0xd6dce7, 0xa0aaba, 0x5a6475, 0x7f8a9b, 0x626d7e, 0xffffff)
        case .custom: return HexColor(hex: customHex).map(PaletteColors.init(custom:)) ?? AppearanceStyle().colors
        }
    }
}

/// The stops of one palette, named after their place in the logo's ribbons: from the lit edge to the shadow, and the spark
/// on the crossbar.
public struct PaletteColors: Equatable, Sendable {
    public var light, soft, main, deep, violet, dark, spark: HexColor
    private var isCustom = false

    public init(light: HexColor, soft: HexColor, main: HexColor, deep: HexColor, violet: HexColor, dark: HexColor, spark: HexColor) {
        self.light = light; self.soft = soft; self.main = main; self.deep = deep
        self.violet = violet; self.dark = dark; self.spark = spark
    }

    /// A whole palette around one color. A gray one gives the graphite palette.
    init(custom color: HexColor) {
        let (lightness, chroma, hue) = color.oklch
        guard chroma >= 0.035 else {
            var gray = AppearanceStyle()
            gray.palette = .graphite
            self = gray.colors
            return
        }
        let strength = min(max(chroma / 0.2, 0.45), 1.1)
        func stop(_ lightness: Double, _ chroma: Double, _ turn: Double) -> HexColor {
            HexColor(lightness: lightness, chroma: chroma * strength, hue: hue + turn)
        }
        self.init(light: stop(0.89, 0.13, -26), soft: stop(0.75, 0.16, -12),
                  main: lightness > 0.45 && lightness < 0.8 ? color : stop(0.62, 0.2, 0),
                  deep: stop(0.43, 0.18, 4), violet: stop(0.52, 0.21, 14), dark: stop(0.47, 0.22, 24),
                  spark: HexColor(lightness: 0.98, chroma: 0.02, hue: hue - 20))
        isCustom = true
    }

    /// For buttons, switches and selections: the main color, darkened where white text on it would be hard to read.
    public var accent: HexColor { main.oklch.lightness > 0.6 ? main.mixed(with: deep, by: 0.45) : main }

    /// `accent` moved toward the light or dark end of the palette until it can be read on a dark or a light window.
    /// Factory palettes darken toward `deep` to reach 4.5:1 for white ink when the OKLab shift is at most 0.05
    /// (never dropping below the dark-mode luminance floor of 0.17); otherwise they keep the dark ink.
    /// Custom colors skip this extra adjustment and rely on pure black or white ink (`ink(on:)`).
    public func accent(dark: Bool) -> HexColor {
        let ends: [HexColor] = dark ? [soft, light, HexColor(0xffffff)] : [deep, self.dark, HexColor(0x000000)]
        func reads(_ color: HexColor) -> Bool { dark ? color.luminance >= 0.17 : color.luminance <= 0.24 }
        var color = accent
        for end in ends {
            for _ in 0..<5 where !reads(color) { color = color.mixed(with: end, by: 0.3) }
        }
        guard !isCustom else { return color }
        let white = HexColor(0xffffff), darkInk = HexColor(0x101318)
        if Self.contrast(color, white) >= 4.5 { return color }
        for step in 1...200 {
            let candidate = color.mixed(with: deep, by: Double(step) * 0.005)
            if dark && candidate.luminance < 0.17 { break }
            if color.distance(to: candidate) > 0.05 { break }
            if Self.contrast(candidate, white) >= 4.5 { return candidate }
        }
        if Self.contrast(color, darkInk) >= 4.5 { return color }
        for step in 1...200 {
            let candidate = color.mixed(with: soft, by: Double(step) * 0.005)
            if Self.contrast(candidate, darkInk) >= 4.5 { return candidate }
        }
        return color
    }

    /// WCAG contrast ratio between two sRGB colors.
    public static func contrast(_ first: HexColor, _ second: HexColor) -> Double {
        let (l1, l2) = (first.luminance, second.luminance)
        return (max(l1, l2) + 0.05) / (min(l1, l2) + 0.05)
    }

    /// Text and icons on a surface filled with `color` using this palette's ink rule:
    /// white or pure black for custom colors, white or near-black (`#101318`) for factory palettes.
    public func ink(on color: HexColor) -> HexColor {
        Self.ink(on: color, custom: isCustom)
    }

    /// Text and icons on a surface filled with `color`: white or near-black (`#101318`) for factory palettes,
    /// or white or pure black (`#000000`) when `custom` is true, whichever has higher WCAG contrast.
    public static func ink(on color: HexColor, custom: Bool = false) -> HexColor {
        let white = HexColor(0xffffff), dark = HexColor(custom ? 0x000000 : 0x101318)
        return contrast(color, dark) > contrast(color, white) ? dark : white
    }
}

/// An sRGB color with components from 0 to 1.
public struct HexColor: Equatable, Sendable {
    public var red, green, blue: Double

    public init(red: Double, green: Double, blue: Double) { self.red = red; self.green = green; self.blue = blue }

    public init(_ hex: UInt32) {
        self.init(red: Double((hex >> 16) & 0xff) / 255, green: Double((hex >> 8) & 0xff) / 255, blue: Double(hex & 0xff) / 255)
    }

    /// "#rrggbb", with or without the "#".
    public init?(hex: String) {
        let digits = hex.hasPrefix("#") ? String(hex.dropFirst()) : hex
        guard digits.count == 6, digits.allSatisfy(\.isHexDigit), let value = UInt32(digits, radix: 16) else { return nil }
        self.init(value)
    }

    public var hex: String {
        String(format: "#%02x%02x%02x", Int((red * 255).rounded()), Int((green * 255).rounded()), Int((blue * 255).rounded()))
    }

    public func mixed(with other: HexColor, by amount: Double) -> HexColor {
        func mix(_ a: Double, _ b: Double) -> Double { a + (b - a) * amount }
        return HexColor(red: mix(red, other.red), green: mix(green, other.green), blue: mix(blue, other.blue))
    }

    /// How different two colors look: the OKLab distance. Below about 0.1 they are easily confused.
    public func distance(to other: HexColor) -> Double {
        func point(_ color: HexColor) -> (Double, Double, Double) {
            let (lightness, chroma, hue) = color.oklch
            return (lightness, chroma * cos(hue * .pi / 180), chroma * sin(hue * .pi / 180))
        }
        let (l1, a1, b1) = point(self), (l2, a2, b2) = point(other)
        return ((l1 - l2) * (l1 - l2) + (a1 - a2) * (a1 - a2) + (b1 - b2) * (b1 - b2)).squareRoot()
    }

    /// WCAG relative luminance.
    public var luminance: Double {
        let (r, g, b) = linear
        return 0.2126 * r + 0.7152 * g + 0.0722 * b
    }

    private var linear: (Double, Double, Double) {
        func line(_ c: Double) -> Double { c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
        return (line(red), line(green), line(blue))
    }

    /// OKLCH, in which equal steps look equal. The hue is in degrees.
    public var oklch: (lightness: Double, chroma: Double, hue: Double) {
        let (r, g, b) = linear
        let l = cbrt(0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b)
        let m = cbrt(0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b)
        let s = cbrt(0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b)
        let a = 1.9779984951 * l - 2.428592205 * m + 0.4505937099 * s
        let q = 0.0259040371 * l + 0.7827717662 * m - 0.808675766 * s
        let hue = (atan2(q, a) * 180 / .pi + 360).truncatingRemainder(dividingBy: 360)
        return (0.2104542553 * l + 0.793617785 * m - 0.0040720468 * s, hypot(a, q), hue)
    }

    public init(lightness: Double, chroma: Double, hue: Double) {
        let angle = hue * .pi / 180, a = chroma * cos(angle), b = chroma * sin(angle)
        let l = pow(lightness + 0.3963377774 * a + 0.2158037573 * b, 3)
        let m = pow(lightness - 0.1055613458 * a - 0.0638541728 * b, 3)
        let s = pow(lightness - 0.0894841775 * a - 1.291485548 * b, 3)
        func component(_ value: Double) -> Double {
            let positive = max(0, value)
            return min(1, positive <= 0.0031308 ? 12.92 * positive : 1.055 * pow(positive, 1 / 2.4) - 0.055)
        }
        self.init(red: component(4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s),
                  green: component(-1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s),
                  blue: component(-0.0041960863 * l - 0.7034186147 * m + 1.707614701 * s))
    }
}

/// What the orb shows. The state never rests on color alone: each has its own sign and caption.
public enum OrbState: Equatable, Sendable {
    case idle
    /// `level`: how loud the voice is, from 0 to 1.
    case listening(level: Double)
    case thinking, acting
    case asking, answering, done
    case muted, failed, stopped
}
