import SwiftUI
import GlideCore

/// Optional sibling action shown alongside a provider row (e.g., "Hide from list" or "Restore"),
/// kept outside the main row `Button` so keyboard focus and VoiceOver operate independently.
struct AIProviderRowSecondaryAction {
    let title: String
    let accessibilityLabel: String
    let accessibilityHint: String?
    let action: () -> Void
}

/// Distinct hover targets inside a provider connection row so hovering the sibling secondary
/// button (e.g. "Hide" / "Restore") never lights up the main card at the same time.
enum AIProviderRowHoverState: Equatable {
    case none
    case card
    case secondaryAction

    static func resolve(primaryHovered: Bool, secondaryHovered: Bool) -> AIProviderRowHoverState {
        if secondaryHovered { return .secondaryAction }
        if primaryHovered { return .card }
        return .none
    }
}

/// Dark rounded provider row matching `SettingsTheme` and the approved provider mockup:
/// leading icon, provider name + status badge & model detail, and an optional orange right-side action.
struct AIProviderConnectionRow: View {
    /// Opaque graphite fills so hovering or selecting never replaces the card surface with low-alpha white.
    static let cardRestingColor = SettingsTheme.card
    static let cardHoveredColor = Color(red: 0.136, green: 0.141, blue: 0.156)
    static let cardSelectedColor = Color(red: 0.165, green: 0.169, blue: 0.180)
    static let cardSelectedHoveredColor = Color(red: 0.188, green: 0.193, blue: 0.206)
    static let secondaryButtonRestingColor = Color(red: 0.145, green: 0.150, blue: 0.165)
    static let secondaryButtonHoveredColor = Color(red: 0.228, green: 0.236, blue: 0.256)

    let entry: ProviderCatalogEntry
    let status: AIProviderRowStatus
    var isSelected: Bool = false
    var secondaryAction: AIProviderRowSecondaryAction? = nil
    /// Synthetic hover override for visual regression previews; `nil` in live UI.
    var previewHoverState: AIProviderRowHoverState? = nil
    let action: () -> Void

    @State private var primaryHovered = false
    @State private var secondaryHovered = false
    @State private var isNarrow = false

    private var hoverState: AIProviderRowHoverState {
        previewHoverState ?? AIProviderRowHoverState.resolve(primaryHovered: primaryHovered, secondaryHovered: secondaryHovered)
    }

    private var isCardHovered: Bool { hoverState == .card }
    private var isSecondaryHovered: Bool { hoverState == .secondaryAction }

    var body: some View {
        let cardShape = RoundedRectangle(cornerRadius: 11, style: .continuous)
        Group {
            if let secondaryAction, isNarrow {
                VStack(alignment: .leading, spacing: 0) {
                    primaryButton(trailingPadding: 12, bottomPadding: 6)
                    HStack(spacing: 8) {
                        Spacer(minLength: 0)
                        secondaryButton(secondaryAction)
                    }
                    .padding(.horizontal, 12)
                    .padding(.bottom, 9)
                }
            } else {
                HStack(alignment: .center, spacing: 8) {
                    primaryButton(trailingPadding: secondaryAction == nil ? 12 : 0, bottomPadding: 9)
                    if let secondaryAction {
                        secondaryButton(secondaryAction)
                            .padding(.trailing, 12)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(rowBackground)
        .clipShape(cardShape)
        .contentShape(cardShape)
        .onGeometryChange(for: Bool.self, of: { $0.size.width < 480 }) { narrow in
            if isNarrow != narrow {
                isNarrow = narrow
            }
        }
    }

    private var cardFillColor: Color {
        if isSelected {
            return isCardHovered ? Self.cardSelectedHoveredColor : Self.cardSelectedColor
        }
        return isCardHovered ? Self.cardHoveredColor : Self.cardRestingColor
    }

    private var cardBorderColor: Color {
        if isSelected {
            return Color.uiAccent.opacity(isCardHovered ? 0.58 : 0.45)
        }
        return isCardHovered ? Color.white.opacity(0.14) : SettingsTheme.hairline
    }

    private var rowBackground: some View {
        let shape = RoundedRectangle(cornerRadius: 11, style: .continuous)
        return shape
            .fill(cardFillColor)
            .overlay(shape.strokeBorder(cardBorderColor))
    }

    private func primaryButton(trailingPadding: CGFloat, bottomPadding: CGFloat) -> some View {
        Button(action: action) {
            HStack(alignment: .center, spacing: 10) {
                iconBadge
                VStack(alignment: .leading, spacing: 3) {
                    titleAndBadge
                    Text(status.detailText)
                        .font(.system(size: 11.5))
                        .foregroundStyle(SettingsTheme.inkSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                actionLabel
            }
            .padding(.leading, 12)
            .padding(.trailing, trailingPadding)
            .padding(.top, 9)
            .padding(.bottom, bottomPadding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { inside in
            primaryHovered = inside
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(entry.localizedTitle), \(status.badgeText)")
        .accessibilityValue(status.detailText)
        .accessibilityHint(status.actionTitle)
    }

    private var titleAndBadge: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                Text(entry.localizedTitle)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(SettingsTheme.ink)
                    .lineLimit(1)
                SettingsBadgePill(text: status.badgeText, tone: status.tone)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(entry.localizedTitle)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(SettingsTheme.ink)
                    .fixedSize(horizontal: false, vertical: true)
                SettingsBadgePill(text: status.badgeText, tone: status.tone)
            }
        }
    }

    private func secondaryButton(_ secondary: AIProviderRowSecondaryAction) -> some View {
        let buttonShape = RoundedRectangle(cornerRadius: 6.5, style: .continuous)
        return Button(action: secondary.action) {
            Text(secondary.title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(isSecondaryHovered ? SettingsTheme.ink : SettingsTheme.inkSecondary)
                .lineLimit(1)
                .padding(.horizontal, 9)
                .padding(.vertical, 4.5)
                .background(
                    buttonShape
                        .fill(isSecondaryHovered ? Self.secondaryButtonHoveredColor : Self.secondaryButtonRestingColor)
                )
                .overlay(
                    buttonShape
                        .strokeBorder(Color.white.opacity(isSecondaryHovered ? 0.24 : 0.10), lineWidth: 0.75)
                )
                .contentShape(buttonShape)
        }
        .buttonStyle(.plain)
        .fixedSize()
        .onHover { inside in
            secondaryHovered = inside
        }
        .accessibilityLabel(secondary.accessibilityLabel)
        .accessibilityHint(secondary.accessibilityHint ?? "")
    }

    private var iconBadge: some View {
        Image(systemName: entry.systemImage)
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(status.actionProminent ? Color.uiAccent : SettingsTheme.inkSecondary)
            .frame(width: 28, height: 28)
            .background(Circle().fill(status.actionProminent ? Color.uiAccent.opacity(0.14) : SettingsTheme.well))
            .accessibilityHidden(true)
    }

    private var actionLabel: some View {
        HStack(spacing: 5) {
            Text(status.actionTitle)
                .font(.system(size: 11.5, weight: .semibold))
                .lineLimit(1)
            Image(systemName: "chevron.right")
                .font(.system(size: 9.5, weight: .semibold))
                .accessibilityHidden(true)
        }
        .foregroundStyle(status.actionProminent ? Color.uiOnAccent : Color.uiAccent)
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(
            Capsule(style: .continuous)
                .fill(status.actionProminent ? Color.uiAccent : Color.uiAccent.opacity(0.13))
        )
        .fixedSize()
    }
}

/// Five-path provider catalog shared by Settings → AI ("Add provider") and onboarding.
struct AIProviderCatalogView: View {
    @ObservedObject var center: AIProviderCenterState
    var selectedID: String? = nil
    let onSelectProvider: (String) -> Void
    @ObservedObject private var l10n = AppLocalization.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ForEach(ProviderCatalogPath.allCases) { path in
                VStack(alignment: .leading, spacing: 6) {
                    pathHeader(path)
                    VStack(spacing: 6) {
                        ForEach(ProviderCatalog.entries(in: path)) { entry in
                            let isHidden = center.liveSettings.isProviderHidden(entry.id)
                            AIProviderConnectionRow(
                                entry: entry,
                                status: center.rowStatus(for: entry),
                                isSelected: selectedID == entry.id,
                                secondaryAction: isHidden ? restoreAction(for: entry) : nil,
                                action: { onSelectProvider(entry.id) }
                            )
                        }
                    }
                    if path == .apiKey {
                        Button {
                            center.focusCatalogPath(.customServer)
                            onSelectProvider(ModelPreset.customOpenAI.id)
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: "server.rack")
                                    .font(.system(size: 11))
                                Text(l10n.tr("provider.catalog.api_custom_link"))
                                    .font(.system(size: 11.5, weight: .medium))
                            }
                            .foregroundStyle(Color.uiAccent)
                        }
                        .buttonStyle(.plain)
                        .padding(.top, 2)
                        .accessibilityHint(l10n.tr("provider.catalog.path.custom_server.subtitle"))
                    }
                }
            }
        }
    }

    private func restoreAction(for entry: ProviderCatalogEntry) -> AIProviderRowSecondaryAction {
        AIProviderRowSecondaryAction(
            title: l10n.tr("provider.center.action.restore"),
            accessibilityLabel: l10n.format("provider.center.action.restore.a11y", entry.localizedTitle),
            accessibilityHint: l10n.tr("provider.center.action.restore.hint"),
            action: {
                center.restoreProvider(entry.id)
                AccessibilityNotification.Announcement(
                    l10n.format("provider.center.a11y.restored", entry.localizedTitle)
                ).post()
            }
        )
    }

    private func pathHeader(_ path: ProviderCatalogPath) -> some View {
        HStack(spacing: 7) {
            Image(systemName: path.systemImage)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(center.focusedPath == path ? Color.uiAccent : SettingsTheme.inkSecondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(path.title)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(SettingsTheme.ink)
                Text(path.subtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(SettingsTheme.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.top, 2)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}
