import AppKit
import SwiftUI
import GlideCore

/// What the orb's window draws. Separate from the bubble, so a word of an answer never redraws the orb.
@MainActor
final class OrbStageModel: ObservableObject {
    struct Label: Equatable {
        var text: String
        var symbol: String
        /// From under the orb's middle, to stay on the screen.
        var shift: CGFloat = 0
        var above = false
        /// How much further from the orb, past the row with remote access.
        var beyond: CGFloat = 0
    }

    /// The row with remote access.
    struct Access: Equatable {
        /// nil until turned off.
        var minutes: Int?
        /// From under the orb's middle, to stay on the screen.
        var shift: CGFloat = 0
        var above = false
    }

    @Published var style = AppearanceStyle()
    @Published var state = OrbState.idle
    @Published var label: Label?
    /// Next to the orb for as long as remote access is on. The label stands beyond it.
    @Published var access: Access?
    @Published var showsStop = false
    /// "⋯" on the right: while the pointer is here or the card is open.
    @Published var showsOpener = false
    @Published var isPressed = false
    /// How far the ball gives while it is dragged or thrown: a direction and at most `OrbStage.mostStretch`.
    @Published var stretch = CGVector.zero
    var reduceMotion = false

    var onPress: () -> Void = {}
    var onStop: () -> Void = {}
    var onTurnOffAccess: () -> Void = {}
    var onGoHome: () -> Void = {}
    var onOpenCard: () -> Void = {}

    var body: OrbBody { OrbBody(style) }
}

/// The orb in the middle of its window, Stop always on its left, the label under it.
struct OrbStage: View {
    static let labelGap: CGFloat = 7
    static let labelHeight: CGFloat = 28
    static let widestLabel: CGFloat = 260
    /// Room for the orb's own movement and Stop's touch area.
    static let margin: CGFloat = 14
    static let mostStretch: CGFloat = 0.1

    /// The stretch for a speed in points a second; the direction is the screen's, y up.
    static func stretch(for speed: CGVector) -> CGVector {
        let length = hypot(speed.dx, speed.dy)
        guard length > 60 else { return .zero }
        let amount = mostStretch * (1 - exp(-length / 1400))
        return CGVector(dx: speed.dx / length * amount, dy: speed.dy / length * amount)
    }

    static func windowSize(_ body: OrbBody, hasAccess: Bool = false) -> CGSize {
        let row = hasAccess ? OrbAccessRow.height + labelGap : 0
        // The row is moved to stay on the screen: beside its edge almost all of it is on one side of the orb.
        let reach = hasAccess ? 2 * max(OrbAccessRow.widest / 2, OrbAccessRow.widest - body.side) : 0
        return CGSize(width: max(widestLabel, 2 * body.side, reach) + 2 * margin,
                      height: body.size + 2 * max(labelGap + labelHeight + row + margin, OrbView.margin(size: body.size)))
    }

    private static let labelFont = NSFont.systemFont(ofSize: 12.5, weight: .semibold)
    /// At its widest, with the sign.
    static func labelWidth(_ text: String) -> CGFloat {
        min(widestLabel, ceil((text as NSString).size(withAttributes: [.font: labelFont]).width) + 14 + 6 + 11 + 13)
    }

    @ObservedObject var model: OrbStageModel
    var hintHost: InWindowHintHost? = nil
    @ObservedObject private var l10n = AppLocalization.shared

    var body: some View {
        let size = model.body.size, reach = model.body.reach
        ZStack {
            orb(size)
            if model.showsStop {
                OrbStopButton(action: model.onStop)
                    .offset(x: -(reach + OrbPlacement.stopGap + OrbPlacement.stopDiameter / 2))
                    .transition(model.reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.6, anchor: .trailing)))
            }
            if model.showsOpener {
                OrbOpenerButton(action: model.onOpenCard)
                    .offset(x: reach + OrbPlacement.stopGap + OrbPlacement.openerDiameter / 2)
                    .transition(.opacity)
            }
            if let access = model.access {
                OrbAccessRow(minutes: access.minutes, action: model.onTurnOffAccess)
                    .offset(x: access.shift, y: (size / 2 + Self.labelGap + OrbAccessRow.height / 2) * (access.above ? -1 : 1))
                    .transition(.opacity)
            }
            ZStack {
                if let label = model.label {
                    OrbLabel(text: label.text, symbol: isSignOnOrb ? nil : label.symbol)
                        .id(label.text)
                        .offset(x: label.shift, y: (size / 2 + Self.labelGap + label.beyond + Self.labelHeight / 2) * (label.above ? -1 : 1))
                        .transition(.opacity)
                }
            }
            .animation(.easeOut(duration: 0.11), value: model.label?.text)
            .accessibilityHidden(true) // Said by the orb itself.
        }
        .animation(model.reduceMotion ? .easeOut(duration: 0.12) : .spring(response: 0.28, dampingFraction: 0.8), value: model.showsStop)
        .animation(.easeOut(duration: 0.12), value: model.showsOpener)
        .animation(.easeOut(duration: 0.12), value: model.access == nil)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .inWindowHintHost(host: hintHost)
        .environment(\.look, model.style)
    }

    /// Each state's sign is shown once: on the orb or in the label.
    private var isSignOnOrb: Bool { OrbSign(model.state)?.staysBesideLabel(on: model.style.orb) ?? false }

    /// The only part that follows the system's light or dark look; the rest is dark everywhere.
    private func orb(_ size: CGFloat) -> some View {
        OrbView(style: model.style, state: model.state, size: size, hasLabel: model.label != nil)
            // A whole disc to press, also where the chosen shape is hollow.
            .background(Circle().fill(Color.black.opacity(0.01)).frame(width: size, height: size))
            .scaleEffect(model.isPressed && !model.reduceMotion ? 0.96 : 1)
            .animation(.spring(response: 0.22, dampingFraction: 0.7), value: model.isPressed)
            .modifier(Stretched(by: model.stretch))
            .animation(.spring(response: 0.26, dampingFraction: 0.62), value: model.stretch)
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel(l10n.tr("orb.a11y.label"))
            .accessibilityValue(model.state.isListening ? model.state.spokenName : model.label?.text ?? model.state.spokenName)
            .accessibilityHint(l10n.tr("orb.a11y.hint"))
            .accessibilityAction { model.onPress() }
            .accessibilityAction(named: l10n.tr("orb.menu.model")) { model.onOpenCard() }
            .accessibilityAction(named: l10n.tr("orb.menu.home")) { model.onGoHome() }
    }
}

/// Longer along `stretch` and a little thinner across it.
private struct Stretched: ViewModifier {
    var by: CGVector

    func body(content: Content) -> some View {
        let amount = hypot(by.dx, by.dy), angle = Angle(radians: amount > 0 ? atan2(-by.dy, by.dx) : 0)
        content.rotationEffect(-angle).scaleEffect(x: 1 + amount, y: 1 - amount * 0.6).rotationEffect(angle)
    }
}

extension View {
    /// Instead of `help`: draws a small tooltip inside the same window and keeps the VoiceOver hint,
    /// so no separate system tooltip window can leak onto recordings.
    func orbHint(_ text: String, edge: InWindowHintEdge = .top) -> some View {
        inWindowHint(text, edge: edge).accessibilityHint(text)
    }
}

/// The dark, nearly solid material of everything around the orb: readable on any wallpaper, without live blur.
struct OrbSurfaceFill<S: InsettableShape>: View {
    let shape: S
    @Environment(\.look) private var look

    var body: some View {
        shape.fill(Color(HexColor(0x0c0f17).mixed(with: look.colors.main, by: 0.07)).opacity(0.97))
            .overlay(shape.strokeBorder(Color.white.opacity(0.17), lineWidth: 0.75))
    }
}

/// “Remote access · 42 min” with the button that ends it, all the time under the orb.
struct OrbAccessRow: View {
    static let height: CGFloat = 30
    /// Room for it in either language, with eight hours left.
    static let widest: CGFloat = 300

    /// With digits of one width, as they are drawn: the row changes only when their number does.
    private static let font = NSFont.monospacedDigitSystemFont(ofSize: 12.5, weight: .semibold), buttonFont = NSFont.systemFont(ofSize: 12, weight: .medium)

    @MainActor
    static func width(minutes: Int?) -> CGFloat {
        func width(_ text: String, _ font: NSFont) -> CGFloat { ceil((text as NSString).size(withAttributes: [.font: font]).width) }
        return min(widest, 12 + 18 + 7 + width(title + time(minutes), font) + 10 + width(L10n.tr("remote.turn_off"), buttonFont) + 18 + 5)
    }

    private static var title: String { L10n.tr("remote.title") }
    private static func time(_ minutes: Int?) -> String { minutes.map { " · " + L10n.format("remote.minutes", String($0)) } ?? "" }
    static func text(minutes: Int?) -> some View {
        (Text(title).foregroundColor(.white.opacity(0.95)) + Text(time(minutes)).foregroundColor(.white.opacity(0.66)))
            .font(.system(size: 12.5, weight: .semibold)).monospacedDigit().lineLimit(1)
    }

    let minutes: Int?
    let action: () -> Void
    @State private var hovered = false
    @ObservedObject private var l10n = AppLocalization.shared

    var body: some View {
        HStack(spacing: 0) {
            Image(systemName: RemoteAccessSign.symbol).font(.system(size: 12, weight: .semibold)).foregroundStyle(Color.uiSoft)
                .frame(width: 18).padding(.trailing, 7).accessibilityHidden(true)
            Self.text(minutes: minutes).layoutPriority(1)
            Spacer(minLength: 10)
            Button(action: action) {
                Text(l10n.tr("remote.turn_off")).font(.system(size: 12, weight: .medium)).foregroundStyle(.white.opacity(0.95)).lineLimit(1)
                    .padding(.horizontal, 9)
                    .frame(height: 22)
                    .background(Capsule(style: .continuous).fill(.white.opacity(hovered ? 0.2 : 0.12)))
                    // As high as the row.
                    .padding(.vertical, 4)
                    .contentShape(Rectangle())
            }
            .buttonStyle(OrbPressStyle())
            .onHover { hovered = $0 }
            .accessibilityLabel(l10n.tr("remote.turn_off.a11y"))
        }
        .padding(.leading, 12)
        .padding(.trailing, 5)
        .frame(width: Self.width(minutes: minutes), height: Self.height)
        .background(OrbSurfaceFill(shape: Capsule(style: .continuous)))
        .accessibilityElement(children: .contain)
    }
}

struct OrbLabel: View {
    let text: String
    /// nil when the orb itself shows the sign.
    let symbol: String?

    var body: some View {
        HStack(spacing: 6) {
            if let symbol {
                Image(systemName: symbol).font(.system(size: 10.5, weight: .bold)).foregroundStyle(Color.uiSoft).frame(width: 14)
            }
            Text(text).font(.system(size: 12.5, weight: .semibold)).foregroundStyle(.white.opacity(0.95)).lineLimit(1)
        }
        .padding(.leading, symbol == nil ? 13 : 11)
        .padding(.trailing, 13)
        .frame(height: OrbStage.labelHeight)
        .frame(maxWidth: OrbStage.widestLabel)
        .fixedSize()
        .background(OrbSurfaceFill(shape: Capsule(style: .continuous)))
    }
}

private struct OrbStopButton: View {
    let action: () -> Void
    @State private var hovered = false
    @ObservedObject private var l10n = AppLocalization.shared

    var body: some View {
        Button(action: action) {
            RoundedRectangle(cornerRadius: 2, style: .continuous).fill(.white).frame(width: 8.5, height: 8.5)
                .frame(width: OrbPlacement.stopDiameter, height: OrbPlacement.stopDiameter)
                .background(OrbSurfaceFill(shape: Circle()))
                .overlay(Circle().fill(.white.opacity(hovered ? 0.14 : 0)))
                .padding(4)
                .background(Circle().fill(Color.black.opacity(0.01)))
                .contentShape(Circle())
        }
        .buttonStyle(OrbPressStyle())
        .onHover { hovered = $0 }
        .orbHint(l10n.tr("bar.stop.help"))
        .accessibilityLabel(l10n.tr("bar.stop.a11y"))
    }
}

/// Opens the card with the model and the reasoning level.
private struct OrbOpenerButton: View {
    let action: () -> Void
    @State private var hovered = false
    @ObservedObject private var l10n = AppLocalization.shared

    var body: some View {
        Button(action: action) {
            Image(systemName: "ellipsis")
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(.white.opacity(hovered ? 1 : 0.82))
                .frame(width: OrbPlacement.openerDiameter, height: OrbPlacement.openerDiameter)
                .background(OrbSurfaceFill(shape: Circle()))
                .overlay(Circle().fill(.white.opacity(hovered ? 0.14 : 0)))
                // Reaches the orb, so the pointer never leaves on its way here.
                .padding(OrbPlacement.stopGap)
                .background(Color.black.opacity(0.01))
                .contentShape(Rectangle())
        }
        .buttonStyle(OrbPressStyle())
        .onHover { hovered = $0 }
        .orbHint(l10n.tr("orb.menu.model"))
        .accessibilityLabel(l10n.tr("orb.menu.model"))
    }
}

struct OrbPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.92 : 1)
            .opacity(configuration.isPressed ? 0.8 : 1)
            .animation(.easeOut(duration: 0.09), value: configuration.isPressed)
    }
}
