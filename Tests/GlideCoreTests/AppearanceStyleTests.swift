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
}
