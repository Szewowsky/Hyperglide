import AppKit
import SwiftUI
import GlideCore

@MainActor
final class OrbBubbleModel: ObservableObject {
    @Published var text = ""
    @Published var isWriting = false
    /// What goes on after these words, next to the buttons; nil when nothing does.
    @Published var status: OrbStageModel.Label?
    @Published var isPinned = false
    @Published var isExpanded = false
    /// A whole answer of one short line: the buttons stand next to it.
    @Published var isOneLine = false
    @Published var width: CGFloat = OrbBubbleCard.widest
    @Published var maxHeight: CGFloat = 400
    @Published var side = OrbPlacement.BubbleSide.below
    /// Where the orb's middle is along the card's top edge, from 0 to 1.
    @Published var birthX: CGFloat = 0.5
    /// Grown out of the orb.
    @Published var isOpen = false
    @Published var style = AppearanceStyle()
    var reduceMotion = false

    var onClose: () -> Void = {}
    var onPin: () -> Void = {}
    var onExpand: () -> Void = {}
    var onCopy: () -> Void = {}
    var onOpenBar: () -> Void = {}
    var onHeight: (CGFloat) -> Void = { _ in }
}

/// The answer under the orb. Its text starts at the top left and stays there; the card only grows down.
struct OrbBubbleCard: View {
    static let widest: CGFloat = 340
    static let narrowest: CGFloat = 176
    static let sidePadding: CGFloat = 15
    static let topPadding: CGFloat = 12
    static let footerHeight: CGFloat = 32
    static let lineHeight: CGFloat = 20
    static let shortLines = 4
    /// Around the card, for the spring that opens it.
    static let margin: CGFloat = 16
    static let tallest: CGFloat = 440

    static let buttonsWidth: CGFloat = 3 * 26 + 2

    /// The card for an answer that is already whole: as wide as its lines need, with the buttons beside a single short one.
    static func fit(_ text: String) -> (width: CGFloat, oneLine: Bool) {
        let font = NSFont.systemFont(ofSize: 14)
        let lines = text.split(whereSeparator: \.isNewline).map { (String($0) as NSString).size(withAttributes: [.font: font]).width }
        let needed = ceil(lines.max() ?? 0) + 2 * sidePadding + 6
        if lines.count <= 1, needed + buttonsWidth - 4 <= widest { return (needed + buttonsWidth - 4, true) }
        return (min(widest, max(narrowest, needed)), false)
    }

    @ObservedObject var model: OrbBubbleModel
    @ObservedObject private var l10n = AppLocalization.shared
    @State private var textHeight: CGFloat = 0

    private var shortHeight: CGFloat { CGFloat(Self.shortLines) * Self.lineHeight }
    private var overflows: Bool { textHeight > shortHeight + 2 }
    private var openHeight: CGFloat {
        let room = min(Self.tallest, model.maxHeight) - Self.topPadding - Self.footerHeight
        return min(textHeight, max(shortHeight, room))
    }
    private var shownHeight: CGFloat {
        guard textHeight > 0 else { return Self.lineHeight }
        return model.isExpanded ? openHeight : min(textHeight, shortHeight)
    }
    private var growth: Animation? { model.reduceMotion || !model.isOpen ? nil : .smooth(duration: 0.2) }
    private var birthPoint: UnitPoint {
        switch model.side {
        case .below: return UnitPoint(x: model.birthX, y: 0)
        case .right: return .topLeading
        case .left: return .topTrailing
        }
    }

    var body: some View {
        card
            .scaleEffect(model.isOpen || model.reduceMotion ? 1 : 0.55, anchor: birthPoint)
            .opacity(model.isOpen ? 1 : 0)
            .padding(Self.margin)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .inWindowHintHost()
            .environment(\.look, model.style)
            .environment(\.colorScheme, .dark)
    }

    private var card: some View {
        VStack(spacing: 0) {
            ScrollView(.vertical) {
                Text(CommandPanelCommandText.attributed(model.text, baseSize: 14))
                    .font(.system(size: 14))
                    .lineSpacing(3)
                    .foregroundStyle(.white.opacity(0.95))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                    .padding(.horizontal, Self.sidePadding)
                    .onGeometryChange(for: CGFloat.self, of: { ceil($0.size.height) }) { textHeight = $0 }
            }
            .scrollDisabled(!model.isExpanded || textHeight <= openHeight)
            .scrollIndicators(model.isExpanded ? .automatic : .hidden)
            .frame(height: shownHeight)
            .mask(alignment: .bottom) { fade }
            .padding(.top, Self.topPadding)
            if model.isOneLine { Color.clear.frame(height: Self.topPadding) } else { footer }
        }
        .overlay(alignment: .topTrailing) {
            if model.isOneLine { buttons.padding(.trailing, 8).frame(height: Self.lineHeight + 2 * Self.topPadding) }
        }
        .frame(width: model.width)
        .background(OrbSurfaceFill(shape: RoundedRectangle(cornerRadius: 16, style: .continuous)))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        // A card still closed takes its size at once: it grows out of the orb whole.
        .animation(growth, value: shownHeight)
        .animation(growth, value: model.isOneLine)
        .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { model.onHeight($0) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(l10n.tr("orb.bubble.a11y"))
    }

    /// The last short line fades out while more is hidden below it.
    private var fade: some View {
        VStack(spacing: 0) {
            Color.black
            if overflows && !model.isExpanded {
                LinearGradient(colors: [.black, .black.opacity(0.25)], startPoint: .top, endPoint: .bottom).frame(height: Self.lineHeight)
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 1) {
            if overflows && !model.isExpanded {
                Button(l10n.tr("orb.bubble.show_all"), action: model.onExpand)
                    .buttonStyle(OrbBubbleTextStyle())
                    .padding(.leading, -7)
            } else if let status = model.status {
                Label(status.text, systemImage: status.symbol)
                    .labelStyle(OrbBubbleStatusStyle())
                    .id(status.text)
                    .transition(.opacity)
            }
            Spacer(minLength: 8)
            buttons
        }
        .animation(.easeOut(duration: 0.11), value: model.status?.text)
        .padding(.leading, Self.sidePadding)
        .padding(.trailing, 8)
        .frame(height: Self.footerHeight)
    }

    private var buttons: some View {
        HStack(spacing: 1) {
            OrbBubbleIcon(symbol: "doc.on.doc", doneSymbol: "checkmark", title: l10n.tr("orb.bubble.copy"), action: model.onCopy)
            OrbBubbleIcon(symbol: model.isPinned ? "pin.fill" : "pin", title: l10n.tr(model.isPinned ? "orb.bubble.unpin" : "orb.bubble.pin"),
                          isOn: model.isPinned, action: model.onPin)
            OrbBubbleIcon(symbol: "xmark", title: l10n.tr("orb.bubble.close"), action: model.onClose)
        }
    }
}

private struct OrbBubbleStatusStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 5) {
            configuration.icon.font(.system(size: 9.5, weight: .bold)).foregroundStyle(Color.uiSoft)
            configuration.title.font(.system(size: 12, weight: .medium)).foregroundStyle(.white.opacity(0.6)).lineLimit(1)
        }
    }
}

private struct OrbBubbleTextStyle: ButtonStyle {
    @State private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12.5, weight: .semibold))
            .foregroundStyle(Color.uiSoft)
            .padding(.horizontal, 7)
            .frame(height: 24)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(.white.opacity(configuration.isPressed ? 0.2 : hovered ? 0.11 : 0)))
            .contentShape(Rectangle())
            .onHover { hovered = $0 }
    }
}

private struct OrbBubbleIcon: View {
    let symbol: String
    /// Shown for a moment after a press.
    var doneSymbol: String?
    let title: String
    var isOn = false
    let action: () -> Void
    @State private var hovered = false
    @State private var isDone = false

    var body: some View {
        Button {
            action()
            if doneSymbol != nil { isDone = true }
        } label: {
            Image(systemName: isDone ? doneSymbol ?? symbol : symbol)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(isOn || isDone ? Color.uiSoft : Color.white.opacity(hovered ? 0.95 : 0.52))
                .frame(width: 26, height: 24)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(.white.opacity(hovered ? 0.13 : 0)))
                .contentShape(Rectangle())
        }
        .buttonStyle(OrbPressStyle())
        .onHover { hovered = $0 }
        .orbHint(title)
        .accessibilityLabel(title)
        .task(id: isDone) {
            guard isDone else { return }
            do { try await Task.sleep(for: .seconds(1.4)) } catch { return }
            isDone = false
        }
    }
}
