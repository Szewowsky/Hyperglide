import AppKit
import GlideCore
import SwiftUI

/// Explicit UI state of the Screen (Step 4) and Clicking (Step 5) onboarding steps.
/// Permission grant is derived exclusively from live macOS reads (`UIPermissionMonitor.accessStatus`).
enum OnboardingPermissionStepState: Equatable, Sendable {
    case beforePermission
    case cardOpen
    case returnedWithoutPermission
    case stillDeniedAfterRelaunch
    case granted
    case grantedUnknownScope

    var isGranted: Bool {
        switch self {
        case .granted, .grantedUnknownScope: return true
        case .beforePermission, .cardOpen, .returnedWithoutPermission, .stillDeniedAfterRelaunch: return false
        }
    }
}

/// Coordinates transient wizard state for Steps 4 (Screen) and 5 (Clicking): whether the Permission Card
/// is open, whether the user returned without macOS confirming permission, and relaunch return copy.
@MainActor
final class OnboardingPermissionStepsState: ObservableObject {
    @Published var screenCardOpen = false
    @Published var screenReturnedWithoutPermission = false
    @Published var screenReturnedAfterRelaunch = false
    @Published var screenStillDeniedAfterRelaunch = false
    @Published var screenRelaunchError: String?
    @Published var clickingCardOpen = false
    @Published var clickingReturnedWithoutPermission = false

    func syncOnOpen(permissions: UIPermissionMonitor, settings: AppSettings) {
        let screenGranted = permissions.accessStatus(.screenRecording).isGranted
        if settings.onboardingScreenRelaunchAttempted {
            if screenGranted {
                screenReturnedAfterRelaunch = true
                screenStillDeniedAfterRelaunch = false
                screenReturnedWithoutPermission = false
                settings.setOnboardingScreenRelaunchAttempted(false)
            } else {
                screenStillDeniedAfterRelaunch = true
                screenReturnedAfterRelaunch = false
                screenReturnedWithoutPermission = false
            }
        } else if screenGranted {
            screenStillDeniedAfterRelaunch = false
            screenReturnedWithoutPermission = false
        }
        if permissions.accessStatus(.accessibility).isGranted {
            clickingReturnedWithoutPermission = false
        }
    }

    func noteCardOpened(for kind: PermissionKind, settings: AppSettings) {
        switch kind {
        case .screenRecording:
            screenCardOpen = true
            screenReturnedWithoutPermission = false
            screenStillDeniedAfterRelaunch = false
            screenRelaunchError = nil
            settings.setOnboardingScreenRelaunchAttempted(false)
        case .accessibility:
            clickingCardOpen = true
            clickingReturnedWithoutPermission = false
        case .microphone, .speechRecognition:
            break
        }
    }

    func noteCardClosed(for kind: PermissionKind, granted: Bool, settings: AppSettings) {
        switch kind {
        case .screenRecording:
            screenCardOpen = false
            screenReturnedWithoutPermission = !granted
            if granted {
                screenStillDeniedAfterRelaunch = false
                settings.setOnboardingScreenRelaunchAttempted(false)
            }
        case .accessibility:
            clickingCardOpen = false
            clickingReturnedWithoutPermission = !granted
        case .microphone, .speechRecognition:
            break
        }
    }

    func syncPermissionChange(permissions: UIPermissionMonitor, settings: AppSettings) {
        syncPermissionChange(statuses: permissions.accessStatuses, settings: settings)
    }

    /// Uses the newly-published `statuses` dictionary directly so Combine's `willSet` emission never lags by one poll.
    func syncPermissionChange(statuses: [PermissionKind: PermissionAccessStatus], settings: AppSettings) {
        if statuses[.screenRecording]?.isGranted == true {
            if settings.onboardingScreenRelaunchAttempted {
                if !screenReturnedAfterRelaunch { screenReturnedAfterRelaunch = true }
                settings.setOnboardingScreenRelaunchAttempted(false)
            }
            if screenCardOpen { screenCardOpen = false }
            if screenReturnedWithoutPermission { screenReturnedWithoutPermission = false }
            if screenStillDeniedAfterRelaunch { screenStillDeniedAfterRelaunch = false }
            if screenRelaunchError != nil { screenRelaunchError = nil }
        }
        if statuses[.accessibility]?.isGranted == true {
            if clickingCardOpen { clickingCardOpen = false }
            if clickingReturnedWithoutPermission { clickingReturnedWithoutPermission = false }
        }
    }

    func screenState(permissions: UIPermissionMonitor, settings: AppSettings) -> OnboardingPermissionStepState {
        if permissions.accessStatus(.screenRecording).isGranted {
            return .granted
        }
        if screenCardOpen {
            return .cardOpen
        }
        if screenStillDeniedAfterRelaunch || settings.onboardingScreenRelaunchAttempted {
            return .stillDeniedAfterRelaunch
        }
        if screenReturnedWithoutPermission {
            return .returnedWithoutPermission
        }
        return .beforePermission
    }

    func clickingState(permissions: UIPermissionMonitor) -> OnboardingPermissionStepState {
        switch permissions.accessStatus(.accessibility) {
        case .granted:
            return .granted
        case .grantedUnknownScope:
            return .grantedUnknownScope
        case .denied:
            if clickingCardOpen { return .cardOpen }
            if clickingReturnedWithoutPermission { return .returnedWithoutPermission }
            return .beforePermission
        }
    }
}

// MARK: - Step 4: Screen Recording

struct OnboardingScreenStepView: View {
    @ObservedObject var settings: AppSettings
    @ObservedObject var permissions: UIPermissionMonitor
    @ObservedObject var steps: OnboardingPermissionStepsState
    var onRelaunch: () -> Void
    @ObservedObject private var l10n = AppLocalization.shared

    var body: some View {
        let _ = OnboardingRedraws.count()
        let state = steps.screenState(permissions: permissions, settings: settings)
        VStack(alignment: .leading, spacing: 14) {
            OnboardingScreenScene(appearance: settings.appearance, granted: state.isGranted)
                .padding(.bottom, 2)

            OnboardingHeading(
                page: .screen,
                title: l10n.tr("onboarding.screen.title"),
                detail: l10n.tr("onboarding.screen.detail")
            )

            OnboardingPermissionComparisonCard(
                withText: l10n.tr("onboarding.screen.with"),
                withoutText: l10n.tr("onboarding.screen.without")
            )

            statusBanner(for: state)
            if let relaunchError = steps.screenRelaunchError {
                Text(relaunchError)
                    .font(.system(size: 12))
                    .foregroundStyle(Color.uiNotice)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(l10n.format(
            "onboarding.step.a11y",
            String(OnboardingPage.screen.stepNumber),
            l10n.tr("onboarding.screen.title"),
            l10n.tr(state.isGranted ? "onboarding.step.done" : "onboarding.step.not_done")
        ))
    }

    @ViewBuilder
    private func statusBanner(for state: OnboardingPermissionStepState) -> some View {
        switch state {
        case .beforePermission:
            EmptyView()
        case .cardOpen:
            OnboardingPermissionStatusBanner(
                tone: .info,
                title: l10n.tr("onboarding.permission.card_open.title"),
                detail: l10n.tr("onboarding.screen.card_open.detail")
            )
        case .returnedWithoutPermission:
            OnboardingPermissionStatusBanner(
                tone: .info,
                title: l10n.tr("onboarding.screen.returned.title"),
                detail: l10n.tr("onboarding.screen.returned.detail"),
                actionTitle: l10n.tr("onboarding.screen.relaunch"),
                onAction: onRelaunch
            )
        case .stillDeniedAfterRelaunch:
            OnboardingPermissionStatusBanner(
                tone: .info,
                title: l10n.tr("onboarding.screen.still_denied.title"),
                detail: l10n.tr("onboarding.screen.still_denied.detail")
            )
        case .granted, .grantedUnknownScope:
            OnboardingPermissionStatusBanner(
                tone: .positive,
                title: l10n.tr("onboarding.screen.granted.title"),
                detail: l10n.tr(steps.screenReturnedAfterRelaunch
                    ? "onboarding.screen.granted.returned_detail"
                    : "onboarding.permission.granted.detail")
            )
        }
    }
}

// MARK: - Step 5: Clicking (Accessibility)

struct OnboardingClickingStepView: View {
    @ObservedObject var settings: AppSettings
    @ObservedObject var permissions: UIPermissionMonitor
    @ObservedObject var steps: OnboardingPermissionStepsState
    var onOpenSettings: () -> Void
    @ObservedObject private var l10n = AppLocalization.shared

    var body: some View {
        let _ = OnboardingRedraws.count()
        let state = steps.clickingState(permissions: permissions)
        VStack(alignment: .leading, spacing: 14) {
            OnboardingClickingScene(appearance: settings.appearance, granted: state.isGranted)
                .padding(.bottom, 2)

            OnboardingHeading(
                page: .clicking,
                title: l10n.tr("onboarding.clicking.title"),
                detail: l10n.tr("onboarding.clicking.detail")
            )

            OnboardingPermissionComparisonCard(
                withText: l10n.tr("onboarding.clicking.with"),
                withoutText: l10n.tr("onboarding.clicking.without")
            )

            statusBanner(for: state)
            if let relaunchError = steps.screenRelaunchError {
                Text(relaunchError)
                    .font(.system(size: 12))
                    .foregroundStyle(Color.uiNotice)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(l10n.format(
            "onboarding.step.a11y",
            String(OnboardingPage.clicking.stepNumber),
            l10n.tr("onboarding.clicking.title"),
            l10n.tr(state.isGranted ? "onboarding.step.done" : "onboarding.step.not_done")
        ))
    }

    @ViewBuilder
    private func statusBanner(for state: OnboardingPermissionStepState) -> some View {
        switch state {
        case .beforePermission:
            EmptyView()
        case .cardOpen:
            OnboardingPermissionStatusBanner(
                tone: .info,
                title: l10n.tr("onboarding.permission.card_open.title"),
                detail: l10n.tr(permissions.osVersion.hasPerAppAccessibilityScope
                    ? "onboarding.clicking.card_open.detail_27_3"
                    : "onboarding.clicking.card_open.detail")
            )
        case .returnedWithoutPermission, .stillDeniedAfterRelaunch:
            OnboardingPermissionStatusBanner(
                tone: .info,
                title: l10n.tr("onboarding.clicking.returned.title"),
                detail: l10n.tr("onboarding.clicking.returned.detail")
            )
        case .granted:
            OnboardingPermissionStatusBanner(
                tone: .positive,
                title: l10n.tr("onboarding.clicking.granted.title"),
                detail: l10n.tr("onboarding.permission.granted.detail")
            )
        case .grantedUnknownScope:
            OnboardingPermissionStatusBanner(
                tone: .positive,
                title: l10n.tr("onboarding.clicking.granted.title"),
                detail: l10n.tr("onboarding.clicking.unknown_scope.detail"),
                actionTitle: l10n.tr("onboarding.permission.open_settings"),
                onAction: onOpenSettings
            )
        }
    }
}

// MARK: - Shared Components

/// Two-row comparison card: "With it" / "Without it" matching the accepted mockup.
private struct OnboardingPermissionComparisonCard: View {
    let withText: String
    let withoutText: String
    @ObservedObject private var l10n = AppLocalization.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            row(
                symbol: "checkmark",
                symbolColor: Color.uiSoft,
                heading: l10n.tr("onboarding.permission.with"),
                body: withText
            )
            Rectangle().fill(SettingsTheme.hairline).frame(height: 1)
            row(
                symbol: "minus",
                symbolColor: SettingsTheme.inkSecondary,
                heading: l10n.tr("onboarding.permission.without"),
                body: withoutText
            )
        }
        .background(SettingsCardBackground())
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func row(symbol: String, symbolColor: Color, heading: String, body: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(symbolColor)
                .frame(width: 20, height: 18, alignment: .center)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(heading)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(SettingsTheme.ink)
                Text(body)
                    .font(.system(size: 12.5))
                    .foregroundStyle(SettingsTheme.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .accessibilityElement(children: .contain)
    }
}

/// Status banner shown below the comparison card when the card is open, user returned without grant, or macOS confirmed.
private struct OnboardingPermissionStatusBanner: View {
    enum Tone {
        case info
        case positive
    }

    let tone: Tone
    let title: String
    let detail: String
    var actionTitle: String? = nil
    var onAction: (() -> Void)? = nil

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: tone == .positive ? "checkmark.circle.fill" : "info.circle")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(tone == .positive ? Color.green : SettingsTheme.inkSecondary)
                .frame(width: 20, alignment: .center)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(SettingsTheme.ink)
                    .fixedSize(horizontal: false, vertical: true)
                Text(detail)
                    .font(.system(size: 12.5))
                    .foregroundStyle(SettingsTheme.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 8)

            if let actionTitle, let onAction {
                Button(actionTitle, action: onAction)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .fixedSize()
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.white.opacity(0.055))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(SettingsTheme.hairline, lineWidth: 1)
        )
    }
}

// MARK: - Top Visual Scenes (168 pt, idle at rest)

private struct OnboardingScreenScene: View {
    let appearance: AppearanceStyle
    let granted: Bool
    @ObservedObject private var l10n = AppLocalization.shared

    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let buttonRect = CGRect(x: width / 2 - 44, y: 124, width: 88, height: 28)
            ZStack(alignment: .topLeading) {
                AppearanceWallpaper(colors: appearance.colors)

                // Mini app card, blurred while Screen Recording is off.
                OnboardingPermissionSampleAppCard(
                    caption: l10n.tr("settings.appearance.stage.sentence"),
                    buttonTitle: l10n.tr("settings.appearance.stage.button"),
                    buttonAccented: false
                )
                .frame(width: min(312, width - 48), height: 92)
                .position(x: width / 2, y: 118)
                .blur(radius: granted ? 0 : 6.0)
                .saturation(granted ? 1 : 0.4)
                .opacity(granted ? 1 : 0.55)

                OrbView(style: appearance, state: .idle, size: 44)
                    .position(x: width / 2, y: 40)

                if granted {
                    ViewfinderFrame(rect: buttonRect)
                        .stroke(Color.uiSoft, style: StrokeStyle(lineWidth: 2.2, lineCap: .round, lineJoin: .round))
                } else {
                    HStack(spacing: 6) {
                        Image(systemName: "eye.slash")
                            .font(.system(size: 12, weight: .medium))
                        Text(l10n.tr("onboarding.screen.scene.hidden"))
                            .font(.system(size: 12, weight: .medium))
                    }
                    .foregroundStyle(.white.opacity(0.92))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .background(Capsule().fill(Color(red: 0.04, green: 0.05, blue: 0.09).opacity(0.86)))
                    .overlay(Capsule().strokeBorder(Color.white.opacity(0.14), lineWidth: 0.75))
                    .position(x: width / 2, y: 122)
                }
            }
        }
        .frame(height: 168)
        .environment(\.colorScheme, .dark)
        .environment(\.look, appearance)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(.white.opacity(0.07)))
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isImage)
        .accessibilityLabel(l10n.tr("onboarding.screen.title"))
    }
}

private struct OnboardingClickingScene: View {
    let appearance: AppearanceStyle
    let granted: Bool
    @ObservedObject private var l10n = AppLocalization.shared

    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let buttonCenter = CGPoint(x: width / 2, y: 138)
            ZStack(alignment: .topLeading) {
                AppearanceWallpaper(colors: appearance.colors)

                OnboardingPermissionSampleAppCard(
                    caption: l10n.tr(granted ? "onboarding.clicking.scene.saving" : "settings.appearance.stage.sentence"),
                    buttonTitle: l10n.tr("settings.appearance.stage.button"),
                    buttonAccented: granted
                )
                .frame(width: min(312, width - 48), height: 92)
                .position(x: width / 2, y: 118)

                OrbView(style: appearance, state: .idle, size: 44)
                    .position(x: width / 2, y: 40)

                if !granted {
                    // Static hint arrow pointing to Export while Clicking permission is off.
                    StaticHintArrow(
                        from: CGPoint(x: width / 2 - 96, y: 138),
                        to: CGPoint(x: width / 2 - 50, y: 138)
                    )
                    .stroke(Color.uiSoft, style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))

                    Text(l10n.tr("settings.appearance.caption.arrow"))
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(Color.uiSoft)
                        .position(x: width / 2 - 132, y: 138)
                }

                PointerCursorGlyph()
                    .frame(width: 20, height: 22)
                    .shadow(color: .black.opacity(0.45), radius: 3, y: 2)
                    .position(
                        x: granted ? buttonCenter.x + 14 : min(width - 70, buttonCenter.x + 126),
                        y: granted ? buttonCenter.y + 8 : buttonCenter.y - 10
                    )
            }
        }
        .frame(height: 168)
        .environment(\.colorScheme, .dark)
        .environment(\.look, appearance)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(.white.opacity(0.07)))
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isImage)
        .accessibilityLabel(l10n.tr("onboarding.clicking.title"))
    }
}

private struct OnboardingPermissionSampleAppCard: View {
    let caption: String
    let buttonTitle: String
    let buttonAccented: Bool

    var body: some View {
        VStack(spacing: 12) {
            Text(caption)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(.white.opacity(0.86))
                .lineLimit(1)

            Text(buttonTitle)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(buttonAccented ? Color.uiOnAccent : .white.opacity(0.92))
                .padding(.horizontal, 18)
                .frame(height: 28)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(buttonAccented ? Color.uiAccent : Color.white.opacity(0.14))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(buttonAccented ? Color.uiSoft.opacity(0.9) : Color.white.opacity(0.18), lineWidth: 1)
                )
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.black.opacity(0.36))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.white.opacity(0.13), lineWidth: 0.75)
        )
    }
}

private struct ViewfinderFrame: Shape {
    let rect: CGRect

    func path(in _: CGRect) -> Path {
        let r = rect.insetBy(dx: -5, dy: -5)
        let arm: CGFloat = 10
        var path = Path()
        // Top-left
        path.move(to: CGPoint(x: r.minX, y: r.minY + arm))
        path.addLine(to: CGPoint(x: r.minX, y: r.minY))
        path.addLine(to: CGPoint(x: r.minX + arm, y: r.minY))
        // Top-right
        path.move(to: CGPoint(x: r.maxX - arm, y: r.minY))
        path.addLine(to: CGPoint(x: r.maxX, y: r.minY))
        path.addLine(to: CGPoint(x: r.maxX, y: r.minY + arm))
        // Bottom-left
        path.move(to: CGPoint(x: r.minX, y: r.maxY - arm))
        path.addLine(to: CGPoint(x: r.minX, y: r.maxY))
        path.addLine(to: CGPoint(x: r.minX + arm, y: r.maxY))
        // Bottom-right
        path.move(to: CGPoint(x: r.maxX - arm, y: r.maxY))
        path.addLine(to: CGPoint(x: r.maxX, y: r.maxY))
        path.addLine(to: CGPoint(x: r.maxX, y: r.maxY - arm))
        return path
    }
}

private struct StaticHintArrow: Shape {
    let from: CGPoint
    let to: CGPoint

    func path(in _: CGRect) -> Path {
        var path = Path()
        path.move(to: from)
        path.addLine(to: to)
        path.move(to: CGPoint(x: to.x - 6, y: to.y - 4.5))
        path.addLine(to: to)
        path.addLine(to: CGPoint(x: to.x - 6, y: to.y + 4.5))
        return path
    }
}

private struct PointerCursorGlyph: View {
    var body: some View {
        Canvas { context, size in
            var pointer = Path()
            pointer.move(to: CGPoint(x: 2, y: 2))
            pointer.addLine(to: CGPoint(x: 17, y: 10.4))
            pointer.addLine(to: CGPoint(x: 10.4, y: 12.2))
            pointer.addLine(to: CGPoint(x: 7, y: 18.6))
            pointer.closeSubpath()
            context.fill(pointer, with: .color(Color.uiAccent))
            context.stroke(pointer, with: .color(.white), style: StrokeStyle(lineWidth: 1.8, lineJoin: .round))
        }
    }
}
