import AppKit
import SwiftUI
import XCTest
import GlideCore
@testable import Glide

/// The look chosen in Settings reaches views that never observe it.
@MainActor
final class AppearanceTests: XCTestCase {
    override func tearDown() async throws { AppearanceStore.shared.set(AppearanceStyle()) }

    private struct Unaware: View {
        var body: some View {
            HStack(spacing: 0) {
                Rectangle().fill(Color.uiAccent).frame(width: 20, height: 20)
                Rectangle().fill(Color.black).overlay(Color.uiAccent.opacity(0.5)).frame(width: 20, height: 20)
                Canvas { context, size in
                    context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(.uiAccent))
                }.frame(width: 20, height: 20)
                Rectangle().fill(Color.uiNotice).frame(width: 20, height: 20)
            }
        }
    }

    private func pixels(_ view: NSView) throws -> [NSColor] {
        view.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        let scale = CGFloat(rep.pixelsWide) / view.bounds.width
        return try [10, 30, 50, 70].map { x in
            try XCTUnwrap(rep.colorAt(x: Int(x * scale), y: rep.pixelsHigh / 2)?.usingColorSpace(.sRGB))
        }
    }

    func testAChangeOfTheLookRecolorsAWindowThatIsAlreadyOpen() async throws {
        let host = NSHostingView(rootView: Unaware().environment(\.colorScheme, .dark).followsLook())
        host.frame = NSRect(x: 0, y: 0, width: 80, height: 20)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = host
        let before = try pixels(host)

        var pink = AppearanceStyle()
        pink.palette = .flamingo
        AppearanceStore.shared.set(pink)
        for _ in 0..<20 { try await Task.sleep(for: .milliseconds(10)); host.layoutSubtreeIfNeeded() }
        let after = try pixels(host)

        XCTAssertGreaterThan(before[0].blueComponent, 0.8)
        XCTAssertLessThan(before[0].redComponent, 0.3)
        for index in 0...2 {
            XCTAssertGreaterThan(after[index].redComponent, before[index].redComponent + 0.2, "part \(index)")
        }
        XCTAssertEqual(after[3].redComponent, before[3].redComponent, accuracy: 0.01, "warnings keep their color")
        XCTAssertGreaterThan(after[3].redComponent, 0.9)
    }

    func testAnAnimatedChangeOfTheLookFlowsThroughTheTint() async throws {
        let host = NSHostingView(rootView: Unaware().environment(\.colorScheme, .dark).followsLook())
        host.frame = NSRect(x: 0, y: 0, width: 80, height: 20)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.close() }
        let before = try pixels(host)[0].redComponent
        var pink = AppearanceStyle()
        pink.palette = .flamingo
        withAnimation(.linear(duration: 0.6)) { AppearanceStore.shared.set(pink) }
        var seen: [CGFloat] = []
        for _ in 0..<12 { try await Task.sleep(for: .milliseconds(40)); seen.append(try pixels(host)[0].redComponent) }
        try await Task.sleep(for: .milliseconds(500))
        let after = try pixels(host)[0].redComponent
        XCTAssertGreaterThan(after, before + 0.2)
        XCTAssertTrue(seen.contains { $0 > before + 0.05 && $0 < after - 0.05 }, "\(before) \(seen) \(after)")
    }

    func testTheStoreFollowsTheSettings() {
        let settings = AppSettings(defaults: nil)
        AppearanceStore.shared.follow(settings)
        settings.appearance.apply(.aurora)
        XCTAssertEqual(AppearanceStore.current.palette, .neon)
        XCTAssertEqual(AppearanceStore.shared.style.palette, .neon)
        settings.appearance.customHex = "#ff0000"
        settings.appearance.palette = .custom
        XCTAssertGreaterThan(Brand.accent.redComponent, 0.6)
    }

    func testSurfacesTakeAHintOfTheColorAndStayAsDarkAsPlainGraphite() {
        let plain: [(LookSurface, HexColor)] = [(.canvas, HexColor(0x0e0f11)), (.sidebar, HexColor(0x131416)),
                                                (.card, HexColor(0x191a1d)), (.elevated, HexColor(0x242529))]
        var looks = AppearanceStyle.Palette.allCases.map { palette in
            var style = AppearanceStyle(); style.palette = palette; return style
        }
        for hex in ["#ffffff", "#ffff00", "#000000", "#ff0000"] {
            var style = AppearanceStyle(customHex: hex); style.palette = .custom; looks.append(style)
        }
        for look in looks {
            for (surface, gray) in plain {
                XCTAssertLessThanOrEqual(surface.color(in: look).luminance, gray.luminance, "\(surface) \(look.palette) \(look.customHex)")
            }
            XCTAssertLessThan(LookSurface.canvas.color(in: look).luminance, LookSurface.sidebar.color(in: look).luminance)
            XCTAssertLessThan(LookSurface.sidebar.color(in: look).luminance, LookSurface.card.color(in: look).luminance)
        }
        var red = AppearanceStyle(customHex: "#ff0000"); red.palette = .custom
        let blue = LookSurface.card.color(in: AppearanceStyle()), warm = LookSurface.card.color(in: red)
        XCTAssertGreaterThan(blue.blue - blue.red, warm.blue - warm.red + 0.03)
    }

    func testTheWindowBackgroundFollowsTheLookButOnlyWhereItIsTheCanvas() async throws {
        func window(_ color: NSColor) -> NSWindow {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 80, height: 20), styleMask: [.titled], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            window.backgroundColor = color
            window.contentView = NSHostingView(rootView: Unaware().followsLook())
            return window
        }
        func rgb(_ window: NSWindow) throws -> [CGFloat] {
            let color = try XCTUnwrap(window.backgroundColor.usingColorSpace(.sRGB))
            return [color.redComponent, color.greenComponent, color.blueComponent]
        }
        let own = window(SettingsTheme.nsCanvas), other = window(.black)
        var red = AppearanceStyle(customHex: "#ff0000")
        red.palette = .custom
        AppearanceStore.shared.set(red)
        for _ in 0..<20 { try await Task.sleep(for: .milliseconds(10)); own.contentView?.layoutSubtreeIfNeeded() }
        let expected = LookSurface.canvas.color(in: red), shown = try rgb(own)
        XCTAssertEqual(Double(shown[0]), expected.red, accuracy: 0.004)
        XCTAssertEqual(Double(shown[2]), expected.blue, accuracy: 0.004)
        XCTAssertTrue(SettingsTheme.isCanvas(own.backgroundColor))
        XCTAssertEqual(try rgb(other), [0, 0, 0])
    }

    func testTheAccentCanBeReadInEveryPaletteAndInAnyCustomColor() {
        var looks = AppearanceStyle.Palette.allCases.map { palette in
            var style = AppearanceStyle(); style.palette = palette; return style
        }
        for hex in ["#000080", "#ffff00", "#ff0000", "#00ff00", "#ffffff", "#000000", "#0000ff"] {
            var style = AppearanceStyle(customHex: hex); style.palette = .custom; looks.append(style)
        }
        func contrast(_ a: HexColor, _ b: HexColor) -> Double {
            (max(a.luminance, b.luminance) + 0.05) / (min(a.luminance, b.luminance) + 0.05)
        }
        for look in looks {
            let dark = look.colors.accent(dark: true), light = look.colors.accent(dark: false)
            XCTAssertGreaterThanOrEqual(contrast(dark, HexColor(0x0e0f11)), 3.8, "\(look.palette) \(look.customHex)")
            XCTAssertGreaterThanOrEqual(contrast(light, HexColor(0xffffff)), 3.5, "\(look.palette) \(look.customHex)")
            for accent in [dark, light] {
                XCTAssertGreaterThanOrEqual(contrast(accent, PaletteColors.ink(on: accent)), 3, "\(look.palette) \(look.customHex)")
            }
        }
    }
}
