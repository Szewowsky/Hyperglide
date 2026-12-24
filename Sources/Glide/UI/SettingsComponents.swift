import AppKit
import SwiftUI
import GlideCore

/// Graphite palette with a hint of the look's color: the Settings window is always dark (see `SettingsWindowController`).
enum SettingsTheme {
    /// Window and detail pane, near-black graphite.
    static let canvas = Color(LookSurface.canvas)
    /// The canvas for a window's background. `followsLook()` renews it when the look changes.
    static var nsCanvas: NSColor {
        NSColor(name: canvasName) { _ in NSColor(LookSurface.canvas.color(in: AppearanceStore.current)) }
    }
    static func isCanvas(_ color: NSColor) -> Bool { color.type == .catalog && color.colorNameComponent == canvasName }
    private static let canvasName = "HyperglideCanvas"
    /// Sidebar, one step lighter than the canvas.
    static let sidebar = Color(LookSurface.sidebar)
    /// Cards and grouped rows.
    static let card = Color(LookSurface.card)
    /// Floating surfaces (toasts).
    static let elevated = Color(LookSurface.elevated)
    static let hairline = Color.white.opacity(0.07)
    static let rowActive = Color.white.opacity(0.075)
    static let rowHover = Color.white.opacity(0.04)
    static let well = Color.white.opacity(0.05)
    static let ink = Color.white.opacity(0.92)
    static let inkSecondary = Color.white.opacity(0.56)
    static let inkTertiary = Color.white.opacity(0.36)
    /// Slow settle of the active row pill (Avara-style glide between items).
    static let selectionSpring = Animation.spring(response: 0.5, dampingFraction: 0.86)
    /// Quick slide of the hover pill.
    static let hoverSpring = Animation.spring(response: 0.28, dampingFraction: 0.9)
}

/// Rounded graphite card with a hairline edge.
struct SettingsCardBackground: View {
    var cornerRadius: CGFloat = 12

    var body: some View {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            .fill(SettingsTheme.card)
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(SettingsTheme.hairline)
            )
    }
}

/// A key or key combo drawn as a quiet keycap (`⌃⌥Space`, `⌘D`, `esc`).
struct SettingsKeycap: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 11, weight: .medium, design: .rounded))
            .monospacedDigit()
            .foregroundStyle(SettingsTheme.ink.opacity(0.85))
            .padding(.horizontal, 7)
            .padding(.vertical, 2.5)
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(Color.white.opacity(0.06))
                    .overlay(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.09))
                    )
            )
            .lineLimit(1)
            .fixedSize()
    }
}

extension View {
    /// Grouped native form on the graphite canvas.
    func settingsForm() -> some View {
        formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .contentMargins(.top, 4, for: .scrollContent)
    }
}

/// Header at the top of the right-hand Settings detail pane.
struct SettingsDetailHeader: View {
    let section: SettingsSection
    var badgeText: String? = nil
    var badgeTone: SettingsBadgeTone = .neutral
    var compact: Bool = false
    @ObservedObject private var l10n = AppLocalization.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(section.title)
                    .font(.system(size: compact ? 18 : 21, weight: .semibold))
                    .tracking(-0.2)
                    .foregroundStyle(SettingsTheme.ink)
                Spacer(minLength: 8)
                if let badgeText {
                    SettingsBadgePill(text: badgeText, tone: badgeTone)
                }
            }
            Text(section.subtitle)
                .font(.system(size: 12.5))
                .foregroundStyle(SettingsTheme.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, compact ? 20 : 30)
        .padding(.top, compact ? 18 : 26)
        .padding(.bottom, compact ? 8 : 12)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

enum SettingsBadgeTone: Equatable {
    case neutral
    case accent
    case positive
    case warning

    var foreground: Color {
        switch self {
        case .neutral: return .secondary
        case .accent: return .uiAccent
        case .positive: return .green
        case .warning: return .uiNotice
        }
    }

    var background: Color {
        switch self {
        case .neutral: return Color.white.opacity(0.06)
        case .accent: return Color.uiAccent.opacity(0.13)
        case .positive: return Color.green.opacity(0.12)
        case .warning: return Color.uiNotice.opacity(0.13)
        }
    }
}

/// Compact rounded pill used for shortcut keys, permission counts, and readiness status.
struct SettingsBadgePill: View {
    let text: String
    var tone: SettingsBadgeTone = .neutral
    var monospaced: Bool = false

    var body: some View {
        Text(text)
            .font(.system(size: 11, weight: .medium, design: monospaced ? .monospaced : .default))
            .monospacedDigit()
            .foregroundStyle(tone.foreground)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Capsule(style: .continuous).fill(tone.background))
            .lineLimit(1)
    }
}

/// Callout row inside a Form section for actionable status (e.g. Astra Clip blockers or active mic notes).
struct SettingsStatusBanner: View {
    let symbol: String
    let tone: SettingsBadgeTone
    let headline: String
    let detail: String
    var actionTitle: String? = nil
    var actionProminent: Bool = false
    var onAction: (() -> Void)? = nil

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(tone.foreground)
                .frame(width: 20, alignment: .center)
                .padding(.top, 1)

            VStack(alignment: .leading, spacing: 4) {
                Text(headline)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                Text(detail)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let actionTitle, let onAction {
                    actionButton(title: actionTitle, action: onAction)
                        .padding(.top, 4)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private func actionButton(title: String, action: @escaping () -> Void) -> some View {
        if actionProminent {
            Button(title, action: action)
                .prominentAccentButton()
                .controlSize(.small)
        } else {
            Button(title, action: action)
                .controlSize(.small)
        }
    }
}

/// Scannable icon + title + description row used instead of long paragraphs in section footers.
struct SettingsInfoRow: View {
    let systemImage: String
    let title: String
    let detail: String

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: systemImage)
                .font(.system(size: 12, weight: .regular))
                .foregroundStyle(SettingsTheme.inkSecondary)
                .frame(width: 26, height: 26)
                .background(Circle().fill(SettingsTheme.well))
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(.primary)
                Text(detail)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 1)
    }
}

/// Standardized wrapped secondary note for Form footers.
struct SettingsFooterText: View {
    let text: String

    init(_ text: String) {
        self.text = text
    }

    var body: some View {
        Text(text)
            .font(.system(size: 11.5))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Inline validation or save error directly under a field: symbol + `.red` text, 11.5 pt.
struct SettingsFieldError: View {
    let text: String
    var accessibilityText: String? = nil

    init(_ text: String, accessibilityText: String? = nil) {
        self.text = text
        self.accessibilityText = accessibilityText
    }

    var body: some View {
        Label(text, systemImage: "exclamationmark.triangle.fill")
            .font(.system(size: 11.5))
            .foregroundStyle(.red)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityLabel(accessibilityText ?? text)
    }
}

/// A way of talking to Glide: a tiny drawing of what appears on screen, the key, and one line of detail.
struct SettingsVoiceModeRow: View {
    enum Preview {
        /// The push-to-talk capsule: a waveform and a dot, no text.
        case wave
        /// ⌘D dictation: the transcript drawn as glyphs.
        case glyphs
    }

    let preview: Preview
    let key: String
    let title: String
    let detail: String

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            miniature
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 7) {
                    Text(title)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(SettingsTheme.ink)
                    SettingsKeycap(text: key)
                }
                Text(detail)
                    .font(.system(size: 11.5))
                    .foregroundStyle(SettingsTheme.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 3)
        .accessibilityElement(children: .combine)
    }

    private static let waveHeights: [CGFloat] = [3, 5, 8, 12, 7, 10, 15, 9, 13, 6, 9, 5, 3]

    private var miniature: some View {
        ZStack {
            Capsule(style: .continuous)
                .fill(Color.black.opacity(0.55))
                .overlay(Capsule(style: .continuous).strokeBorder(Color.white.opacity(0.1)))
            switch preview {
            case .wave:
                HStack(spacing: 4) {
                    HStack(spacing: 1.6) {
                        ForEach(Self.waveHeights.indices, id: \.self) { index in
                            Capsule().fill(Color.white.opacity(0.88))
                                .frame(width: 1.6, height: Self.waveHeights[index])
                        }
                    }
                    Circle().fill(Color.white.opacity(0.9)).frame(width: 4, height: 4)
                }
            case .glyphs:
                HStack(spacing: 1) {
                    ForEach(Array((L10n.currentLanguage == .polish ? "Otwórz T3" : "Open T3").enumerated()), id: \.offset) { index, character in
                        Text(String(character))
                            .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                            .foregroundStyle(Color.white.opacity(max(0.22, 0.95 - Double(index) * 0.08)))
                    }
                }
            }
        }
        .frame(width: 70, height: 26)
        .accessibilityHidden(true)
    }
}
