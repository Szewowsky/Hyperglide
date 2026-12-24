import AppKit
import ApplicationServices
import AVFoundation
import CoreGraphics
import Speech

/// Reads and requests the four privacy permissions Glide uses.
///
/// Screen Recording and Accessibility have no "not determined" state through these APIs, so
/// they report `.denied` until granted. Microphone and Speech Recognition use the real
/// tri-state status.
@MainActor
final class PermissionsManager: PermissionsProviding {
    /// Injectable OS seams so tests can simulate macOS 27.2 and 27.3, permission status,
    /// System Settings window geometry, link opening, and relaunch without touching real macOS TCC.
    struct Environment {
        var osVersion: () -> PermissionOSVersion = { .current }
        var screenRecordingGranted: () -> Bool = { CGPreflightScreenCaptureAccess() }
        var requestScreenRecording: () -> Bool = { CGRequestScreenCaptureAccess() }
        var accessibilityGranted: () -> Bool = { AXIsProcessTrusted() }
        var requestAccessibilityPrompt: () -> Bool = {
            // "AXTrustedCheckOptionPrompt" is the value of kAXTrustedCheckOptionPrompt (a mutable C global).
            let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
            return AXIsProcessTrustedWithOptions(options)
        }
        var openURL: (URL) -> Bool = { NSWorkspace.shared.open($0) }
        var settingsWindowFrame: @MainActor () -> CGRect? = { SystemSettingsWindowLocator.windowFrame() }
        var isSystemSettingsRunning: @MainActor () -> Bool = { SystemSettingsWindowLocator.isRunning() }
        var appBundleURL: () -> URL? = { PermissionAppBundle.currentURL() }
        var appBundleInstallState: () -> PermissionBundleInstallState? = { nil }
        var expectedBundleIdentifier: () -> String? = { Bundle.main.bundleIdentifier }
        var validateRelaunchBundle: (URL, String?) -> Bool = { url, expected in
            PermissionAppBundle.isValidRelaunchBundle(url, expectedBundleIdentifier: expected)
        }
        var hasOpenModalOrSheet: @MainActor () -> Bool = { AppRelauncher.hasOpenModalOrSheet() }
        var startRelaunch: @MainActor (URL) throws -> Void = { PermissionsManager.relaunchShell = try AppRelauncher.start($0) }
        /// Whether the shell started above still waits for this process to end. It gives up after a minute.
        var isRelaunchWaiting: @MainActor () -> Bool = { PermissionsManager.relaunchShell?.isRunning == true }
        var terminateApp: @MainActor () -> Void = { NSApp.terminate(nil) }
    }

    private let env: Environment
    private static var relaunchShell: Process?

    init(environment: Environment = Environment()) {
        self.env = environment
    }

    var osVersion: PermissionOSVersion { env.osVersion() }

    func state(_ kind: PermissionKind) -> PermissionState {
        switch kind {
        case .screenRecording:
            return env.screenRecordingGranted() ? .granted : .denied
        case .accessibility:
            return env.accessibilityGranted() ? .granted : .denied
        case .microphone:
            return Self.state(of: AVCaptureDevice.authorizationStatus(for: .audio))
        case .speechRecognition:
            return Self.state(of: SFSpeechRecognizer.authorizationStatus())
        }
    }

    func accessStatus(_ kind: PermissionKind) -> PermissionAccessStatus {
        PermissionAccessStatus.from(kind: kind, state: state(kind), osVersion: osVersion)
    }

    func request(_ kind: PermissionKind) async -> PermissionState {
        switch kind {
        case .screenRecording:
            if env.screenRecordingGranted() { return .granted }
            // Shows the system alert the first time; later calls just return the current state.
            if env.requestScreenRecording() { return .granted }
            openSystemSettings(.screenRecording)
            return .denied

        case .accessibility:
            if env.accessibilityGranted() { return .granted }
            if osVersion.hasPerAppAccessibilityScope {
                openSystemSettings(.accessibility)
                return env.accessibilityGranted() ? .granted : .denied
            }
            return env.requestAccessibilityPrompt() ? .granted : .denied

        case .microphone:
            let before = AVCaptureDevice.authorizationStatus(for: .audio)
            if before == .denied || before == .restricted {
                openSystemSettings(.microphone)
                return .denied
            }
            return Self.state(of: await SystemAuthorization.requestMicrophone())

        case .speechRecognition:
            let before = SFSpeechRecognizer.authorizationStatus()
            if before == .denied || before == .restricted {
                openSystemSettings(.speechRecognition)
                return .denied
            }
            return Self.state(of: await SystemAuthorization.requestSpeechRecognition())
        }
    }

    func openSystemSettings(_ kind: PermissionKind) {
        guard let url = Self.systemSettingsURL(for: kind) else { return }
        _ = env.openURL(url)
    }

    static func systemSettingsURL(for kind: PermissionKind) -> URL? {
        let anchor: String
        switch kind {
        case .screenRecording: anchor = "Privacy_ScreenCapture"
        case .accessibility: anchor = "Privacy_Accessibility"
        case .microphone: anchor = "Privacy_Microphone"
        case .speechRecognition: anchor = "Privacy_SpeechRecognition"
        }
        return URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)")
    }

    func settingsWindowFrame() -> CGRect? {
        env.settingsWindowFrame()
    }

    func isSystemSettingsRunning() -> Bool {
        env.isSystemSettingsRunning()
    }

    func appBundleURL() -> URL? {
        env.appBundleURL()
    }

    func appBundleInstallState() -> PermissionBundleInstallState {
        env.appBundleInstallState() ?? PermissionAppBundle.installState(for: env.appBundleURL())
    }

    func relaunchApp() throws {
        if env.hasOpenModalOrSheet() {
            throw PermissionRelaunchError.openModalOrSheet
        }
        guard let bundleURL = env.appBundleURL(),
              env.validateRelaunchBundle(bundleURL, env.expectedBundleIdentifier()) else {
            throw PermissionRelaunchError.missingBundle
        }
        // macOS may have refused the last quit. Two waiting shells would open two copies; none would open none.
        if !env.isRelaunchWaiting() { try env.startRelaunch(bundleURL) }
        env.terminateApp()
    }

    private static func state(of status: AVAuthorizationStatus) -> PermissionState {
        switch status {
        case .authorized: return .granted
        case .notDetermined: return .notDetermined
        case .denied, .restricted: return .denied
        @unknown default: return .denied
        }
    }

    private static func state(of status: SFSpeechRecognizerAuthorizationStatus) -> PermissionState {
        switch status {
        case .authorized: return .granted
        case .notDetermined: return .notDetermined
        case .denied, .restricted: return .denied
        @unknown default: return .denied
        }
    }
}

/// Async wrappers around the system authorization prompts, shared by `PermissionsManager`
/// and `SpeechListener`. Each asks only when the user hasn't decided yet and otherwise
/// returns the current status without showing anything.
///
/// The app bundle must declare `NSMicrophoneUsageDescription` and
/// `NSSpeechRecognitionUsageDescription`, or macOS terminates the process on request.
enum SystemAuthorization {

    static func requestSpeechRecognition() async -> SFSpeechRecognizerAuthorizationStatus {
        let current = SFSpeechRecognizer.authorizationStatus()
        guard current == .notDetermined else { return current }
        // The handler runs on an arbitrary queue; resuming a continuation from any thread is fine.
        return await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status)
            }
        }
    }

    static func requestMicrophone() async -> AVAuthorizationStatus {
        let current = AVCaptureDevice.authorizationStatus(for: .audio)
        guard current == .notDetermined else { return current }
        _ = await AVCaptureDevice.requestAccess(for: .audio)
        return AVCaptureDevice.authorizationStatus(for: .audio)
    }
}
