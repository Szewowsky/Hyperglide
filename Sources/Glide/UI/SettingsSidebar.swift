import SwiftUI
import GlideCore

enum SettingsSidebarSaveMode: Equatable {
    case autosave
    case manualSave
    case unsavedChanges
}

/// Graphite navigation rail: the Hyperglide wordmark, evenly spaced section rows, an active pill that glides
/// to the selected row and a lighter hover pill (Avara-style), keyboard navigation (`↑`/`↓` when focused and
/// `⌘1`…`⌘8`), and quiet status dots.
struct SettingsSidebarView: View {
    @ObservedObject var navigation: SettingsNavigationModel
    @ObservedObject var settings: AppSettings
    @ObservedObject var permissions: UIPermissionMonitor
    @ObservedObject var shortcuts: ShortcutCenter
    @ObservedObject var saveStatus: SettingsSaveStatus = .clean
    var compact: Bool = false
    var saveMode: SettingsSidebarSaveMode = .autosave
    var onSelectSection: ((SettingsSection) -> Void)? = nil
    var onLicenses: () -> Void = {}
    var onDone: () -> Void = {}

    @FocusState private var listFocused: Bool
    @State private var hovered: SettingsSection?
    /// The change of section comes from here, not from elsewhere in the app.
    @State private var glides = false
    @State private var licensesHovered = false
    @State private var doneHovered = false
    @Namespace private var pills
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var l10n = AppLocalization.shared

    static func width(compact: Bool) -> CGFloat { compact ? 184 : 216 }
    private var rowHorizontalInset: CGFloat { compact ? 8 : 10 }
    private var rowIconSpacing: CGFloat { compact ? 9 : 11 }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            brandHeader

            VStack(spacing: 2) {
                ForEach(navigation.sections) { section in
                    SettingsSidebarRow(
                        section: section,
                        isSelected: navigation.selectedSection == section,
                        isHovered: hovered == section,
                        statusDot: statusDotColor(for: section),
                        statusNotice: statusNoticeText(for: section),
                        compact: compact,
                        pills: pills,
                        onHover: { inside in
                            withAnimation(reduceMotion ? nil : SettingsTheme.hoverSpring) {
                                if inside { hovered = section } else if hovered == section { hovered = nil }
                            }
                        },
                        action: { select(section) }
                    )
                }
            }
            .animation(glides && !reduceMotion ? SettingsTheme.selectionSpring : nil, value: navigation.selectedSection)
            .onChange(of: navigation.selectedSection) { glides = false }
            .padding(.horizontal, rowHorizontalInset)

            Spacer(minLength: 12)
            footer
        }
        .frame(width: Self.width(compact: compact))
        .frame(maxHeight: .infinity)
        .background(SettingsTheme.sidebar)
        .overlay(alignment: .trailing) {
            Rectangle().fill(SettingsTheme.hairline).frame(width: 1)
        }
        .focusable()
        .focusEffectDisabled()
        .focused($listFocused)
        .onKeyPress(.upArrow) {
            move(by: -1)
            return .handled
        }
        .onKeyPress(.downArrow) {
            move(by: 1)
            return .handled
        }
    }

    private func select(_ section: SettingsSection) {
        // Only the pill glides: the section itself is there at once.
        glides = section != navigation.selectedSection
        if let onSelectSection {
            onSelectSection(section)
        } else {
            navigation.select(section, canceling: shortcuts)
        }
    }

    private func move(by delta: Int) {
        select(navigation.selectedSection.stepped(by: delta, in: navigation.sections))
    }

    /// The logo in the look's color, whatever orb is chosen. At rest it draws nothing.
    private var logo: AppearanceStyle {
        var logo = settings.appearance
        logo.orb = .wave
        logo.orbShape = .ball
        return logo
    }

    private var brandHeader: some View {
        // The logo stands over the column of icons and the name over the column of titles.
        HStack(spacing: rowIconSpacing - 2) {
            OrbView(style: logo, size: 28)
            Text(SettingsBrand.wordmark)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(SettingsTheme.ink)
                .lineLimit(1)
                .fixedSize()
        }
        .padding(.leading, rowHorizontalInset + 4)
        .padding(.top, compact ? 14 : 20)
        .padding(.bottom, compact ? 14 : 18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(SettingsBrand.wordmark), \(l10n.tr("settings.sidebar.subtitle"))")
        .accessibilityAddTraits(.isHeader)
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 2) {
            Rectangle()
                .fill(SettingsTheme.hairline)
                .frame(height: 1)
                .padding(.horizontal, 6)
                .padding(.bottom, 6)

            licensesRow

            if saveStatus.issue != nil {
                VStack(alignment: .leading, spacing: 6) {
                    SettingsSaveStatusView(status: saveStatus, compact: true)
                        .padding(.leading, 6)
                        .padding(.trailing, 8)
                        .padding(.top, 4)
                    if saveMode == .unsavedChanges {
                        saveStatusLabel(fontSize: 11.5, fixedWidth: false)
                            .padding(.leading, 6)
                            .padding(.trailing, 10)
                    }
                    doneButton(fullWidth: true)
                }
            } else {
                ViewThatFits(in: .horizontal) {
                    singleRowStatusAndDone
                    stackedStatusAndDone
                }
            }
        }
        .padding(.horizontal, rowHorizontalInset)
        .padding(.bottom, compact ? 10 : 12)
    }

    private var licensesRow: some View {
        Button(action: onLicenses) {
            HStack(spacing: rowIconSpacing) {
                Image(systemName: "doc.text")
                    .font(.system(size: 14))
                    .foregroundStyle(licensesHovered ? SettingsTheme.ink : SettingsTheme.inkSecondary)
                    .frame(width: 24, height: 24)

                Text(l10n.tr("settings.sidebar.licenses"))
                    .font(.system(size: 13, weight: .regular))
                    .foregroundStyle(licensesHovered ? SettingsTheme.ink : SettingsTheme.inkSecondary)
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 4)
            }
            .padding(.leading, 6)
            .padding(.trailing, 10)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                if licensesHovered {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(SettingsTheme.rowHover)
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { inside in
            withAnimation(reduceMotion ? nil : SettingsTheme.hoverSpring) {
                licensesHovered = inside
            }
        }
        .help(l10n.tr("settings.sidebar.licenses.help"))
        .accessibilityLabel(l10n.tr("settings.sidebar.licenses"))
    }

    private var singleRowStatusAndDone: some View {
        HStack(alignment: .center, spacing: 0) {
            saveStatusLabel(fontSize: 11.5, fixedWidth: true)
                .padding(.leading, 6)

            Spacer(minLength: 8)

            doneButton(fullWidth: false)
        }
        .padding(.vertical, 4)
        .frame(minHeight: 32)
    }

    private var stackedStatusAndDone: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 0) {
                saveStatusLabel(fontSize: 12, fixedWidth: false)
                Spacer(minLength: 4)
            }
            .padding(.leading, 6)
            .padding(.trailing, 10)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, alignment: .leading)

            doneButton(fullWidth: true)
        }
    }

    private var saveStatusIconName: String {
        switch saveMode {
        case .autosave: return "checkmark"
        case .manualSave: return "hand.raised"
        case .unsavedChanges: return "pencil.circle.fill"
        }
    }

    private var saveStatusText: String {
        switch saveMode {
        case .autosave: return l10n.tr("settings.sidebar.autosave")
        case .manualSave: return l10n.tr("provider.detail.manual_save")
        case .unsavedChanges: return l10n.tr("provider.detail.unsaved_changes")
        }
    }

    private var saveStatusColor: Color {
        saveMode == .unsavedChanges ? Color.uiNotice : SettingsTheme.inkSecondary
    }

    private func saveStatusLabel(fontSize: CGFloat, fixedWidth: Bool) -> some View {
        HStack(spacing: rowIconSpacing) {
            Image(systemName: saveStatusIconName)
                .font(.system(size: saveMode == .autosave ? 11 : 13, weight: saveMode == .autosave ? .semibold : .regular))
                .foregroundStyle(saveStatusColor)
                .frame(width: 24, height: 24)
                .accessibilityHidden(true)
            Text(saveStatusText)
                .font(.system(size: fontSize, weight: saveMode == .unsavedChanges ? .medium : .regular))
                .foregroundStyle(saveStatusColor)
                .lineLimit(1)
                .truncationMode(.tail)
                .fixedSize(horizontal: fixedWidth, vertical: false)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(saveStatusText)
    }

    private func doneButton(fullWidth: Bool) -> some View {
        Button(action: onDone) {
            Group {
                if fullWidth {
                    HStack(spacing: rowIconSpacing) {
                        Color.clear
                            .frame(width: 24, height: 24)
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text(l10n.tr("settings.sidebar.done"))
                                .font(.system(size: 12.5, weight: .medium))
                                .lineLimit(1)
                            Spacer(minLength: 6)
                            SettingsKeycap(text: "esc")
                        }
                    }
                    .padding(.leading, 6)
                    .padding(.trailing, 10)
                    .padding(.vertical, 4)
                    .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                        Text(l10n.tr("settings.sidebar.done"))
                            .font(.system(size: 11.5, weight: .medium))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                        SettingsKeycap(text: "esc")
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3.5)
                    .frame(minHeight: 26)
                }
            }
            .foregroundStyle(doneHovered ? SettingsTheme.ink : SettingsTheme.ink.opacity(0.84))
            .background(
                RoundedRectangle(cornerRadius: fullWidth ? 10 : 8, style: .continuous)
                    .fill(doneHovered ? SettingsTheme.rowHover : SettingsTheme.well)
                    .overlay(
                        RoundedRectangle(cornerRadius: fullWidth ? 10 : 8, style: .continuous)
                            .strokeBorder(SettingsTheme.hairline)
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: fullWidth ? 10 : 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .keyboardShortcut(.cancelAction) // Esc also closes
        .onHover { inside in
            withAnimation(reduceMotion ? nil : SettingsTheme.hoverSpring) {
                doneHovered = inside
            }
        }
        .help(l10n.tr("settings.sidebar.done.help"))
        .accessibilityLabel(l10n.tr("settings.sidebar.done"))
        .accessibilityHint(l10n.tr("settings.sidebar.done.help"))
    }

    private func statusDotColor(for section: SettingsSection) -> Color? {
        switch section {
        case .astraClips:
            let summary = SettingsAstraClipSummary.evaluate(settings: settings, shortcuts: shortcuts)
            switch summary.tone {
            case .ready: return .green
            case .needsSwitchToAstra, .blocked: return .uiNotice
            case .off: return nil
            }
        case .permissions, .appearance, .ai, .voice, .shortcuts, .commands, .behavior, .agents:
            return nil
        }
    }

    private func statusNoticeText(for section: SettingsSection) -> String? {
        guard section == .permissions else { return nil }
        let missingRequired = PermissionKind.allCases.contains {
            $0.isRequired && permissions.state($0) != .granted
        }
        return missingRequired ? l10n.tr("settings.sidebar.permissions.no_access") : nil
    }
}

/// The logo's left crescent in the look's color, beside the section shown.
private struct SidebarMark: View {
    var body: some View {
        Path { path in
            path.move(to: CGPoint(x: 4, y: 1))
            path.addQuadCurve(to: CGPoint(x: 1, y: 16), control: CGPoint(x: 1, y: 7))
        }
        .stroke(LinearGradient(colors: [.uiSoft, .uiAccent], startPoint: .top, endPoint: .bottom), style: StrokeStyle(lineWidth: 2, lineCap: .round))
        .frame(width: 5, height: 17)
    }
}

private struct SettingsSidebarRow: View {
    let section: SettingsSection
    let isSelected: Bool
    let isHovered: Bool
    let statusDot: Color?
    let statusNotice: String?
    let compact: Bool
    let pills: Namespace.ID
    let onHover: (Bool) -> Void
    let action: () -> Void

    @ObservedObject private var l10n = AppLocalization.shared

    var body: some View {
        Button(action: action) {
            HStack(alignment: statusNotice != nil && compact ? .top : .center, spacing: compact ? 9 : 11) {
                Image(systemName: section.systemImage)
                    .font(.system(size: 14))
                    .foregroundStyle(isSelected ? SettingsTheme.ink : SettingsTheme.inkSecondary)
                    .frame(width: 24, height: 24)

                if let statusNotice {
                    if compact {
                        stackedTitleAndNotice(statusNotice)
                    } else {
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 4) {
                                sectionTitleText.fixedSize(horizontal: true, vertical: false)
                                Spacer(minLength: 4)
                                noticeBadge(statusNotice).fixedSize(horizontal: true, vertical: false)
                            }
                            stackedTitleAndNotice(statusNotice)
                        }
                    }
                } else {
                    sectionTitleText
                    Spacer(minLength: 4)
                    if let statusDot {
                        Circle()
                            .fill(statusDot)
                            .frame(width: 6, height: 6)
                            .shadow(color: statusDot.opacity(0.6), radius: 3)
                    }
                }
            }
            .padding(.leading, 6)
            .padding(.trailing, 10)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background { pill }
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .keyboardShortcut(KeyEquivalent(Character("\(section.shortcutNumber)")), modifiers: .command)
        .onHover(perform: onHover)
        .accessibilityLabel(section.title)
        .accessibilityValue(statusNotice ?? "")
        .accessibilityHint(L10n.format("settings.sidebar.shortcut_hint", section.subtitle, String(section.shortcutNumber)))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var sectionTitleText: some View {
        Text(section.title)
            .font(.system(size: 13, weight: isSelected ? .medium : .regular))
            .foregroundStyle(isSelected ? SettingsTheme.ink : SettingsTheme.inkSecondary)
            .lineLimit(1)
            .truncationMode(.tail)
    }

    private func noticeBadge(_ text: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: "exclamationmark.circle.fill")
                .font(.system(size: 12))
                .foregroundStyle(Color.uiNotice)
                .accessibilityHidden(true)
            Text(text)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(SettingsTheme.ink)
                .lineLimit(1)
        }
    }

    private func stackedTitleAndNotice(_ text: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            sectionTitleText
            noticeBadge(text)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var pill: some View {
        ZStack {
            if isHovered && !isSelected {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(SettingsTheme.rowHover)
                    .matchedGeometryEffect(id: "hover", in: pills)
            }
            if isSelected {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(SettingsTheme.rowActive)
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.06))
                    )
                    .overlay(alignment: .leading) { SidebarMark().padding(.leading, 2) }
                    .matchedGeometryEffect(id: "active", in: pills)
            }
        }
    }
}
