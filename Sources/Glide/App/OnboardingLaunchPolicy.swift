import Foundation

/// How onboarding ended, persisted separately from the legacy `hasCompletedOnboarding` boolean.
/// Terminal values are never removed from preferences (`ControlledSettings`).
enum OnboardingOutcome: String, Equatable, Sendable {
    /// Not completed or skipped yet.
    case none = ""
    /// Completed through the wizard.
    case completed = "completed"
    /// Ended early with "Skip setup" ("Pomiń konfigurację").
    case skipped = "skipped"
}

/// The five profile states in the Preview 9 first-launch table.
enum OnboardingProfileState: Equatable, Sendable {
    /// Clean profile: onboarding never started, no prior version.
    case fresh
    /// Unfinished onboarding closed on `step`.
    case incomplete(step: OnboardingPage)
    /// Completed or skipped once (regardless of missing macOS permissions).
    case finished
    /// First launch after update (or existing profile without a version number) with finished onboarding.
    case updatedFinished
    /// First launch after update (or existing profile without a version number) with unfinished onboarding.
    case updatedIncomplete
}

/// How the app was launched.
enum OnboardingLaunchKind: Equatable, Sendable {
    /// Opened manually by the user.
    case manual
    /// Started automatically at macOS login.
    case loginItem
    /// First launch after an app update (or from an existing profile without a stored version stamp).
    case afterUpdate
}

/// What UI should open automatically at launch.
enum OnboardingLaunchAction: Equatable, Sendable {
    /// Open the onboarding wizard at `step`.
    case openWizard(step: OnboardingPage)
    /// Show the command bar without stealing keyboard focus.
    case showBarWithoutFocus
    /// Open nothing; if unfinished, onboarding waits in the status menu.
    case openNothing
}

/// What the status menu setup item displays and which step clicking it opens.
struct OnboardingMenuAction: Equatable, Sendable {
    enum Label: Equatable, Sendable {
        /// Standard setup item ("Setup & Permissions…" / "Konfiguracja i uprawnienia…").
        case setup
        /// "Finish setup (step X of 7)" / "Dokończ konfigurację (krok X z 7)".
        case finishStep(stepNumber: Int, totalSteps: Int)
        /// "Finish setup" / "Dokończ konfigurację" (updated profile with unfinished onboarding).
        case finish
    }

    let label: Label
    let targetStep: OnboardingPage
}

/// Pure launch-policy decision for Preview 9 first-run behavior:
/// profile state x launch kind -> launch action and status-menu entry.
enum OnboardingLaunchPolicy {
    struct Resolution: Equatable, Sendable {
        let profile: OnboardingProfileState
        let launchKind: OnboardingLaunchKind
        let action: OnboardingLaunchAction
        let menu: OnboardingMenuAction
    }

    /// Resolves `(profile, launchKind)` from persisted flags and runtime context, then computes launch and menu actions.
    static func resolve(
        isOnboardingFinished: Bool,
        savedStep: OnboardingPage?,
        isLegacyIncomplete: Bool,
        lastLaunchedVersion: String,
        currentVersion: String,
        hasExistingProfile: Bool,
        launchedAsLoginItem: Bool
    ) -> Resolution {
        let storedVersion = lastLaunchedVersion.trimmingCharacters(in: .whitespacesAndNewlines)
        let activeVersion = currentVersion.trimmingCharacters(in: .whitespacesAndNewlines)
        let isUpdate: Bool
        if !storedVersion.isEmpty {
            isUpdate = storedVersion != activeVersion
        } else {
            isUpdate = hasExistingProfile
        }

        let launchKind: OnboardingLaunchKind
        if launchedAsLoginItem {
            launchKind = .loginItem
        } else if isUpdate {
            launchKind = .afterUpdate
        } else {
            launchKind = .manual
        }

        let profile: OnboardingProfileState
        if isOnboardingFinished {
            profile = isUpdate ? .updatedFinished : .finished
        } else if let savedStep {
            profile = .incomplete(step: savedStep)
        } else if isUpdate || isLegacyIncomplete {
            profile = .updatedIncomplete
        } else {
            profile = .fresh
        }

        return Resolution(
            profile: profile,
            launchKind: launchKind,
            action: decide(profile: profile, launch: launchKind),
            menu: menuAction(profile: profile)
        )
    }

    /// Pure decision table: profile state x launch kind -> launch action.
    static func decide(profile: OnboardingProfileState, launch: OnboardingLaunchKind) -> OnboardingLaunchAction {
        switch launch {
        case .loginItem, .afterUpdate:
            return .openNothing
        case .manual:
            switch profile {
            case .fresh:
                return .openWizard(step: .climate)
            case .incomplete(let step):
                return .openWizard(step: step)
            case .finished, .updatedFinished:
                return .showBarWithoutFocus
            case .updatedIncomplete:
                return .openWizard(step: .ai)
            }
        }
    }

    /// Pure menu decision: profile state -> menu label and target step when clicked.
    static func menuAction(profile: OnboardingProfileState) -> OnboardingMenuAction {
        switch profile {
        case .fresh:
            return OnboardingMenuAction(label: .setup, targetStep: .climate)
        case .incomplete(let step):
            return OnboardingMenuAction(
                label: .finishStep(stepNumber: step.stepNumber, totalSteps: OnboardingPage.allCases.count),
                targetStep: step
            )
        case .finished, .updatedFinished:
            return OnboardingMenuAction(label: .setup, targetStep: .ai)
        case .updatedIncomplete:
            return OnboardingMenuAction(label: .finish, targetStep: .ai)
        }
    }

    /// Current menu action for live `AppSettings` (used by `StatusItemController` and menu click handler).
    @MainActor
    static func menuAction(for settings: AppSettings) -> OnboardingMenuAction {
        let profile: OnboardingProfileState
        if settings.isOnboardingFinished {
            profile = .finished
        } else if let savedStep = settings.onboardingStep {
            profile = .incomplete(step: savedStep)
        } else if settings.onboardingUpdatedIncomplete {
            profile = .updatedIncomplete
        } else {
            profile = .fresh
        }
        return menuAction(profile: profile)
    }
}
