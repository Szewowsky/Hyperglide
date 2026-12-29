import GlideCore
import SwiftUI

/// Where the user is in the card: the code, then the access, then the question. The logo's two crescents hold the current
/// step; a finished one is a way back. Only the crescents move, and only after the user changed the step.
struct MCPPairingRail: View {
    static let height: CGFloat = 40

    @ObservedObject var model: MCPPairingModel
    @ObservedObject private var l10n = AppLocalization.shared

    var body: some View {
        HStack(spacing: 2) {
            ForEach(MCPPairingModel.Step.allCases, id: \.self) { step in
                let name = l10n.tr(step.key), number = step.rawValue + 1
                if step == model.step {
                    MCPPairingClasp(opens: model.opensClasp) { label("\(number)", name) }
                        .id(step)
                        .foregroundStyle(SettingsTheme.ink)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("\(number). \(name)")
                        .accessibilityAddTraits([.isStaticText, .isSelected])
                } else if step.rawValue < model.step.rawValue {
                    Button { model.onPress(.step(step)) } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "checkmark").font(.system(size: 11, weight: .semibold))
                            Text(name)
                        }
                        .padding(.horizontal, 11)
                        .frame(height: 30)
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(SettingsTheme.inkSecondary)
                    .overlay {
                        if model.focus == .step(step) { Capsule(style: .circular).strokeBorder(Color.white.opacity(0.9), lineWidth: 2).accessibilityHidden(true) }
                    }
                    .accessibilityLabel(l10n.format("mcp.card.step.back", name))
                } else {
                    label("\(number)", name)
                        .padding(.horizontal, 11)
                        .foregroundStyle(SettingsTheme.inkSecondary)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("\(number). \(name)")
                }
            }
        }
        .font(.system(size: 12.5, weight: .medium))
        .lineLimit(1)
        .fixedSize()
        .padding(.horizontal, 5)
        .frame(height: Self.height)
        // The continuous style leaves a line beside each end.
        .background(OrbSurfaceFill(shape: Capsule(style: .circular)))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(l10n.tr("mcp.card.steps"))
    }

    private func label(_ number: String, _ name: String) -> some View {
        HStack(spacing: 6) {
            Text(number).monospacedDigit()
            Text(name)
        }
        .frame(height: 30)
    }
}

/// What stands between the two crescents of the logo. The right one slides out like a drawer.
private struct MCPPairingClasp<Content: View>: View {
    let opens: Bool
    @ViewBuilder let content: Content
    @State private var isOpen = false

    var body: some View {
        content
            .fontWeight(.semibold)
            .padding(.horizontal, 19)
            .background(Capsule().fill(SettingsTheme.well))
            .overlay(alignment: .topLeading) {
                MCPPairingCrescent(points: OrbLogo.leftCrescent)
                    .fill(LinearGradient(colors: [.uiLight, .uiSoft], startPoint: .top, endPoint: .bottom))
                    .frame(width: 13.5, height: 24)
                    .padding([.leading, .top], 1)
            }
            .overlay(alignment: .bottomTrailing) {
                MCPPairingCrescent(points: OrbLogo.rightCrescent)
                    .fill(LinearGradient(colors: [.uiSoft, .uiAccent], startPoint: .top, endPoint: .bottom))
                    .frame(width: 15.5, height: 24)
                    .padding([.trailing, .bottom], 1)
                    .offset(x: opens && !isOpen ? -26 : 0)
                    .opacity(opens && !isOpen ? 0.3 : 1)
            }
            .padding(.horizontal, 2)
            .onAppear {
                guard opens else { return }
                withAnimation(AppearanceMotion.choice) { isOpen = true }
            }
    }
}

/// One crescent of the logo, in its own proportions.
private struct MCPPairingCrescent: Shape {
    let points: [OrbLogo.Point]

    func path(in rect: CGRect) -> Path {
        let xs = points.map(\.x), ys = points.map(\.y)
        guard let left = xs.min(), let right = xs.max(), let top = ys.min(), let bottom = ys.max() else { return Path() }
        let scale = min(rect.width / (right - left), rect.height / (bottom - top))
        return Path { path in
            path.addLines(points.map { CGPoint(x: rect.minX + ($0.x - left) * scale, y: rect.minY + ($0.y - top) * scale) })
            path.closeSubpath()
        }
    }
}

/// What this connection can reach now and what it would reach after an approval.
struct MCPPairingAccess: View {
    @ObservedObject var model: MCPPairingModel
    @ObservedObject private var l10n = AppLocalization.shared

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            side("mcp.card.now") { Text(l10n.tr("mcp.card.no_access")).foregroundStyle(SettingsTheme.inkSecondary) }
            Image(systemName: "arrow.right")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(SettingsTheme.inkSecondary)
                .frame(maxHeight: .infinity)
            side("mcp.card.after") {
                // Room for every consent, so the switches below stay where they are.
                ZStack(alignment: .topLeading) {
                    if model.step == .access { Text(model.names(of: Set(model.card?.offered ?? []))).hidden() }
                    Text(model.names(of: model.allowed)).foregroundStyle(SettingsTheme.ink)
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(SettingsTheme.well))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(l10n.tr("mcp.card.now")): \(l10n.tr("mcp.card.no_access")). \(model.accessAfter)")
    }

    private func side(_ key: String, @ViewBuilder _ value: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(l10n.tr(key)).font(.system(size: 11.5)).foregroundStyle(SettingsTheme.inkSecondary)
            value().font(.system(size: 13, weight: .medium)).fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// What is asked, the part that may scroll, and the buttons. On a low screen only the middle one gives way. Measured in one
/// pass, so a step never comes up in the height of the one before.
struct MCPPairingColumn: Layout {
    static let spacing: CGFloat = 14
    let maxHeight: CGFloat

    private func heights(_ width: CGFloat, _ parts: Subviews) -> [CGFloat] {
        let free = ProposedViewSize(width: width, height: nil)
        let top = parts[0].sizeThatFits(free).height, bottom = parts[2].sizeThatFits(free).height
        let room = max(60, maxHeight - top - bottom - 2 * Self.spacing)
        return [top, min(room, parts[1].sizeThatFits(ProposedViewSize(width: width, height: room)).height), bottom]
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.replacingUnspecifiedDimensions().width
        return CGSize(width: width, height: heights(width, subviews).reduce(2 * Self.spacing, +))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for (part, height) in zip(subviews, heights(bounds.width, subviews)) {
            part.place(at: CGPoint(x: bounds.minX, y: y), proposal: ProposedViewSize(width: bounds.width, height: height))
            y += height + Self.spacing
        }
    }
}
