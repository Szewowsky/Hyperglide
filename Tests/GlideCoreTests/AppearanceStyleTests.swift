import XCTest
@testable import GlideCore

final class AppearanceStyleTests: XCTestCase {
    func testAPresetIsRecognizedUntilOneOfItsPartsChanges() {
        for preset in AppearanceStyle.Preset.allCases {
            var style = AppearanceStyle(preset: preset)
            XCTAssertEqual(style.preset, preset)
            style.orb = .wave
            style.captionPlate.toggle()
            XCTAssertEqual(style.preset, preset, "the orb and captions are chosen on their own")
            style.palette = .custom
            XCTAssertNil(style.preset)
            style.apply(preset)
            XCTAssertEqual(style.preset, preset)
        }
        XCTAssertEqual(AppearanceStyle().preset, .hyperglide)
    }

    func testAChangedLookRemembersThePresetItIsBasedOn() throws {
        var style = AppearanceStyle(preset: .aurora)
        style.line = .pen
        style.palette = .lime
        XCTAssertNil(style.preset)
        XCTAssertEqual(style.basePreset, .aurora)
        let read = try JSONDecoder().decode(AppearanceStyle.self, from: JSONEncoder().encode(style))
        XCTAssertEqual(read, style)
        style.apply(style.basePreset)
        XCTAssertEqual(style, AppearanceStyle(preset: .aurora))
        // Saved before the base was, or by a newer version: a whole preset is its own base, anything else gets the default.
        for (saved, base) in [(#"{"palette":"neon","line":"gradient","weight":"bold","motion":"trail"}"#, AppearanceStyle.Preset.aurora),
                              (#"{"palette":"lime"}"#, .hyperglide), (#"{"palette":"lime","basePreset":"disco"}"#, .hyperglide),
                              (#"{"palette":"lime","basePreset":"ink"}"#, .ink)] {
            XCTAssertEqual(try JSONDecoder().decode(AppearanceStyle.self, from: Data(saved.utf8)).basePreset, base, saved)
        }
    }

    func testAStyleSurvivesSavingAndAnUnknownPartCostsOnlyItself() throws {
        var style = AppearanceStyle(preset: .aurora, customHex: "#ff8800", captionPlate: true, showsOrb: false, orb: .frame, orbShape: .tile, orbSize: 60)
        style.weight = .thin
        XCTAssertEqual(try JSONDecoder().decode(AppearanceStyle.self, from: JSONEncoder().encode(style)), style)
        let newer = #"{"palette":"ultraviolet","line":"pen","orbSize":900,"customHex":"red","motion":7}"#
        let read = try JSONDecoder().decode(AppearanceStyle.self, from: Data(newer.utf8))
        XCTAssertEqual(read.palette, .logo)
        XCTAssertEqual(read.line, .pen)
        XCTAssertEqual(read.motion, .smooth)
        XCTAssertEqual(read.orbSize, 64)
        XCTAssertEqual(read.customHex, AppearanceStyle().customHex)
        XCTAssertEqual(try JSONDecoder().decode(AppearanceStyle.self, from: Data("{}".utf8)), AppearanceStyle())
    }

    func testColorsConvertThereAndBack() throws {
        for hex in ["#0270fd", "#ff5fa8", "#5fc944", "#ffffff", "#000000"] {
            let color = try XCTUnwrap(HexColor(hex: hex))
            XCTAssertEqual(color.hex, hex)
            let (l, c, h) = color.oklch
            let back = HexColor(lightness: l, chroma: c, hue: h)
            for (one, two) in [(color.red, back.red), (color.green, back.green), (color.blue, back.blue)] { XCTAssertEqual(one, two, accuracy: 0.004, hex) }
        }
        for bad in ["", "#12345", "#12345g", "1234567", "+12345"] { XCTAssertNil(HexColor(hex: bad), bad) }
    }

    /// White text stays readable on buttons in every palette, also in one built from any color.
    func testWhiteTextIsReadableOnTheAccent() {
        var styles = AppearanceStyle.Palette.allCases.map { palette -> AppearanceStyle in
            var style = AppearanceStyle()
            style.palette = palette
            return style
        }
        for hex in ["#ffee00", "#00ff66", "#ff0000", "#101010", "#fafafa", "#00e5ff"] {
            var style = AppearanceStyle(customHex: hex)
            style.palette = .custom
            styles.append(style)
        }
        for style in styles {
            let contrast = 1.05 / (style.colors.accent.luminance + 0.05)
            XCTAssertGreaterThanOrEqual(contrast, 3, "\(style.palette) \(style.customHex): \(contrast)")
        }
    }

    /// WCAG contrast on all eight factory palettes is at least 4.5, custom colors are left unchanged
    /// by the 4.5 nudge, and `ink(on:)` always picks whichever of white or dark ink has higher contrast.
    func testWCAGContrastOnFactoryPalettesAndCustomColorInkChoice() throws {
        func linear(_ channel: Double) -> Double {
            channel <= 0.04045 ? channel / 12.92 : pow((channel + 0.055) / 1.055, 2.4)
        }
        func luminance(_ color: HexColor) -> Double {
            0.2126 * linear(color.red) + 0.7152 * linear(color.green) + 0.0722 * linear(color.blue)
        }
        func wcag(_ a: HexColor, _ b: HexColor) -> Double {
            let (l1, l2) = (luminance(a), luminance(b))
            return (max(l1, l2) + 0.05) / (min(l1, l2) + 0.05)
        }

        let white = HexColor(0xffffff)
        let darkInk = HexColor(0x101318)
        let black = HexColor(0x000000)
        let factory = AppearanceStyle.Palette.allCases.filter { $0 != .custom }
        XCTAssertEqual(factory.count, 8)

        // Expected dark-mode inks: only Lime and Graphite keep #101318; the other six use white.
        let expectedDarkInks: [AppearanceStyle.Palette: HexColor] = [
            .logo: white, .lagoon: white, .dusk: white, .orchid: white,
            .flamingo: white, .neon: white, .lime: darkInk, .graphite: darkInk,
        ]
        for palette in factory {
            var style = AppearanceStyle()
            style.palette = palette
            for dark in [true, false] {
                let accent = style.colors.accent(dark: dark)
                let chosen = style.colors.ink(on: accent)
                let contrastWhite = wcag(accent, white)
                let contrastDark = wcag(accent, darkInk)
                let expected = contrastDark > contrastWhite ? darkInk : white
                XCTAssertEqual(chosen, expected, "\(palette) dark=\(dark)")
                XCTAssertGreaterThanOrEqual(wcag(accent, chosen), 4.5, "\(palette) dark=\(dark): \(accent.hex) on \(chosen.hex)")
                if dark {
                    XCTAssertEqual(chosen, expectedDarkInks[palette], "\(palette) dark ink choice")
                    XCTAssertGreaterThanOrEqual(accent.luminance, 0.17, "\(palette) dark luminance floor")
                }
            }
        }

        // Custom colors must not be shifted by the factory 4.5 nudge; `colors.ink(on:)` picks white or pure black #000000,
        // which always reaches at least 4.5:1 across sRGB.
        // `#0270fd` and `#6268e9` lie in the dead zone (0.1833 < L < 0.2039) and already pass the window-readability range.
        for hex in ["#0270fd", "#6268e9"] {
            let original = try XCTUnwrap(HexColor(hex: hex))
            var style = AppearanceStyle(customHex: hex)
            style.palette = .custom
            for dark in [true, false] {
                let accent = style.colors.accent(dark: dark)
                XCTAssertEqual(accent.hex, original.hex, "custom \(hex) dark=\(dark) must stay unchanged")
                let chosen = style.colors.ink(on: accent)
                let expected = wcag(accent, black) > wcag(accent, white) ? black : white
                XCTAssertEqual(chosen, expected, "custom \(hex) dark=\(dark)")
                XCTAssertGreaterThanOrEqual(wcag(accent, chosen), 4.5, "custom \(hex) dark=\(dark)")
            }
        }
        // `#d04396` (oklch L > 0.6) keeps only its pre-existing `accent`/window-readability shift, with no extra 4.5 nudge.
        do {
            var style = AppearanceStyle(customHex: "#d04396")
            style.palette = .custom
            let colors = style.colors
            for dark in [true, false] {
                let ends: [HexColor] = dark ? [colors.soft, colors.light, white] : [colors.deep, colors.dark, black]
                var expectedAccent = colors.accent
                for end in ends {
                    for _ in 0..<5 where !(dark ? expectedAccent.luminance >= 0.17 : expectedAccent.luminance <= 0.24) {
                        expectedAccent = expectedAccent.mixed(with: end, by: 0.3)
                    }
                }
                let actual = colors.accent(dark: dark)
                XCTAssertEqual(actual.hex, expectedAccent.hex, "custom #d04396 dark=\(dark) must not receive the factory 4.5 nudge")
                let chosen = colors.ink(on: actual)
                let expectedInk = wcag(actual, black) > wcag(actual, white) ? black : white
                XCTAssertEqual(chosen, expectedInk, "custom #d04396 dark=\(dark)")
                XCTAssertGreaterThanOrEqual(wcag(actual, chosen), 4.5, "custom #d04396 dark=\(dark)")
            }
        }

        // Ink selection across bright, mid and dark custom colors always chooses the higher-contrast of white or #000000 (>= 4.5).
        for hex in ["#ffff00", "#00ff66", "#5fc944", "#a0aaba", "#ff0000", "#000080", "#101010", "#fafafa", "#00e5ff", "#d04396"] {
            let color = try XCTUnwrap(HexColor(hex: hex))
            let chosen = PaletteColors.ink(on: color, custom: true)
            let contrastWhite = wcag(color, white)
            let contrastBlack = wcag(color, black)
            let expected = contrastBlack > contrastWhite ? black : white
            XCTAssertEqual(chosen, expected, hex)
            XCTAssertGreaterThanOrEqual(wcag(color, chosen), 4.5, hex)
        }
    }
}
