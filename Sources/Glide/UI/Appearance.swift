import AppKit
import Combine
import SwiftUI
import GlideCore

/// The look in use. `AppDelegate` copies it from the settings; everything that draws reads it here.
@MainActor
final class AppearanceStore: ObservableObject {
    static let shared = AppearanceStore()

    @Published private(set) var style: AppearanceStyle
    private var following: AnyCancellable?

    private init() { style = Self.current }

    /// Takes over the settings' look now and after every change of it.
    func follow(_ settings: AppSettings) {
        following = settings.$appearance.sink { [weak self] style in
            MainActor.assumeIsolated { self?.set(style) }
        }
    }

    func set(_ style: AppearanceStyle) {
        guard style != self.style else { return }
        Self.lock.withLock { Self.stored = style }
        self.style = style
    }

    /// The look as of now, from any thread.
    nonisolated static var current: AppearanceStyle { lock.withLock { stored } }
    nonisolated private static let lock = NSLock()
    nonisolated(unsafe) private static var stored = AppearanceStyle()
}

extension NSColor {
    convenience init(_ color: HexColor) { self.init(srgbRed: color.red, green: color.green, blue: color.blue, alpha: 1) }
}

extension Color {
    init(_ color: HexColor) { self.init(.sRGB, red: color.red, green: color.green, blue: color.blue) }

    /// The look's accent for buttons, selections and links.
    static let uiAccent = Color(LookColor.accent)
    /// Text and icons on a `uiAccent` fill.
    static let uiOnAccent = Color(LookColor.onAccent)
    /// Lighter and darker neighbors of the accent, for gradients.
    static let uiLight = Color(LookColor.light)
    static let uiSoft = Color(LookColor.soft)
    static let uiDeep = Color(LookColor.deep)
    /// Questions, consents and warnings: the same orange in every look.
    static let uiNotice = Color(nsColor: Brand.notice)
}

/// Resolved while a view is drawn, so views that never observed the look still take a new color at once.
private enum LookColor: ShapeStyle, Hashable {
    case accent, onAccent, light, soft, deep

    func resolve(in environment: EnvironmentValues) -> Color.Resolved {
        let colors = environment.look.colors
        let accent = colors.accent(dark: environment.colorScheme == .dark)
        let color: HexColor = switch self {
        case .accent: accent
        case .onAccent: colors.ink(on: accent)
        case .light: colors.light
        case .soft: colors.soft
        case .deep: colors.deep
        }
        return Color.Resolved(colorSpace: .sRGB, red: Float(color.red), green: Float(color.green), blue: Float(color.blue))
    }
}

/// The graphite surfaces of the app's own windows with a hint of the look's color in them.
enum LookSurface: ShapeStyle, Hashable {
    case canvas, sidebar, card, elevated

    /// The graphite it starts from, how much of the color goes in, and the plain gray it must not outshine.
    private var recipe: (base: HexColor, tint: Double, limit: HexColor) {
        switch self {
        case .canvas: (HexColor(0x0f1013), 0.05, HexColor(0x0e0f11))
        case .sidebar: (HexColor(0x141519), 0.06, HexColor(0x131416))
        case .card: (HexColor(0x1a1b20), 0.06, HexColor(0x191a1d))
        case .elevated: (HexColor(0x25272e), 0.08, HexColor(0x242529))
        }
    }

    /// The color only shifts the hue: the surface stays as dark as the plain gray, so text on it reads as well in every look.
    func color(in look: AppearanceStyle) -> HexColor {
        let (base, tint, limit) = recipe
        var color = base.mixed(with: look.colors.main, by: tint)
        while color.luminance > limit.luminance { color = color.mixed(with: HexColor(0), by: 0.02) }
        return color
    }

    func resolve(in environment: EnvironmentValues) -> Color.Resolved {
        let color = color(in: environment.look)
        return Color.Resolved(colorSpace: .sRGB, red: Float(color.red), green: Float(color.green), blue: Float(color.blue))
    }
}

private struct LookKey: EnvironmentKey {
    static var defaultValue: AppearanceStyle { AppearanceStore.current }
}

extension EnvironmentValues {
    /// The look views below draw with. Override it to preview another one.
    var look: AppearanceStyle {
        get { self[LookKey.self] }
        set { self[LookKey.self] = newValue }
    }
}

extension View {
    /// For the root view of a window: the look in use, and every later change of it.
    func followsLook() -> some View { modifier(FollowsLook()) }
    /// A prominent accent-filled button whose label explicitly uses `Color.uiOnAccent` when enabled.
    func prominentAccentButton() -> some View { modifier(ProminentAccentButton()) }
}

private struct ProminentAccentButton: ViewModifier {
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.controlActiveState) private var controlActiveState

    func body(content: Content) -> some View {
        content
            .buttonStyle(.borderedProminent)
            .tint(Color.uiAccent)
            .foregroundStyle(isEnabled ? (controlActiveState == .inactive ? Color.primary : Color.uiOnAccent) : Color.secondary)
    }
}

private struct FollowsLook: ViewModifier {
    @ObservedObject private var store = AppearanceStore.shared
    func body(content: Content) -> some View {
        content.environment(\.look, store.style).background(WindowTint(look: store.style).accessibilityHidden(true))
    }
}

/// Keeps the title bar in step with the canvas below it, in windows whose background is `SettingsTheme.nsCanvas`.
private struct WindowTint: NSViewRepresentable {
    let look: AppearanceStyle

    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ view: Probe, context: Context) { view.tint() }

    final class Probe: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); tint() }

        func tint() {
            guard let window, SettingsTheme.isCanvas(window.backgroundColor) else { return }
            window.backgroundColor = SettingsTheme.nsCanvas
        }
    }
}
