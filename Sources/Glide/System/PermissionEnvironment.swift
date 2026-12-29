import AppKit
import CoreGraphics
import Foundation
import GlideCore

/// macOS version components used to pick permission flows without referencing newer SDK symbols.
struct PermissionOSVersion: Equatable, Sendable {
    var major: Int
    var minor: Int
    var patch: Int = 0

    /// macOS 27.2 and earlier accept dragging the `.app` icon onto Privacy & Security lists.
    /// From macOS 27.3 onward, list drops are ignored and only the `+` button works.
    var supportsAppDragToPermissionList: Bool {
        major < 27 || (major == 27 && minor <= 2)
    }

    /// From macOS 27.3 onward, `AXIsProcessTrusted()` returns true even when the user allowed only
    /// chosen apps, and per-app Accessibility denial (`AXError.apiDisabled`) exists.
    var hasPerAppAccessibilityScope: Bool {
        !supportsAppDragToPermissionList
    }

    static var current: PermissionOSVersion {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return PermissionOSVersion(major: v.majorVersion, minor: v.minorVersion, patch: v.patchVersion)
    }

    static let macOS27_0_1 = PermissionOSVersion(major: 27, minor: 0, patch: 1)
    static let macOS27_2 = PermissionOSVersion(major: 27, minor: 2, patch: 0)
    static let macOS27_3 = PermissionOSVersion(major: 27, minor: 3, patch: 0)
}

/// Live permission state read from macOS (never inferred from UI gestures).
enum PermissionAccessStatus: Equatable, Sendable {
    case denied
    case granted
    /// macOS 27.3+: `AXIsProcessTrusted()` returned true, but the allowed-apps scope is unknown.
    case grantedUnknownScope

    var isGranted: Bool {
        switch self {
        case .granted, .grantedUnknownScope: return true
        case .denied: return false
        }
    }

    static func from(kind: PermissionKind, state: PermissionState, osVersion: PermissionOSVersion) -> PermissionAccessStatus {
        guard state == .granted else { return .denied }
        if kind == .accessibility && osVersion.hasPerAppAccessibilityScope {
            return .grantedUnknownScope
        }
        return .granted
    }
}

/// Where Hyperglide is running from, so the Permission Card can tell the user to move it to Applications first
/// when launched from a read-only disk image (DMG) or macOS App Translocation randomized folder.
enum PermissionBundleInstallState: Equatable, Sendable {
    case installed
    case readOnlyVolume
    case translocated

    var needsMoveToApplications: Bool {
        self != .installed
    }
}

/// Typed error thrown by Shelf, T3 draft, FieldPaste, and capture paths when a required macOS permission is missing
/// or macOS refused control of a specific app (`kAXErrorAPIDisabled` on macOS 27.3+).
struct PermissionMissingError: LocalizedError, Equatable, Sendable {
    let requirement: PermissionRequirement

    init(_ requirement: PermissionRequirement) {
        self.requirement = requirement
    }

    var kind: PermissionKind {
        switch requirement {
        case .screenRecording: return .screenRecording
        case .accessibility: return .accessibility
        }
    }

    var errorDescription: String? {
        MissingPermissionCopy.message(for: requirement)
    }
}

/// Error returned when `AppRelauncher` cannot launch a fresh copy of Hyperglide.
enum PermissionRelaunchError: LocalizedError, Equatable, Sendable {
    case missingBundle
    case launchFailed
    case openModalOrSheet
    /// The user chose to stay, so there is nothing to report.
    case keptByUser

    var errorDescription: String? {
        switch self {
        case .keptByUser:
            return nil
        case .openModalOrSheet:
            return L10n.tr("update.wait.openEditor")
        case .missingBundle, .launchFailed:
            return L10n.tr("permission.relaunch.failed")
        }
    }
}

/// Tracks whether the user opened System Settings for Screen Recording in this process while
/// `CGPreflightScreenCaptureAccess()` still returns false (stale until relaunch). Resets automatically on relaunch.
@MainActor
final class ScreenPermissionRelaunchState: ObservableObject {
    @Published private(set) var openedSettingsWithoutGrant = false

    func markSettingsOpened(currentlyGranted: Bool) {
        let next = !currentlyGranted
        if openedSettingsWithoutGrant != next {
            openedSettingsWithoutGrant = next
        }
    }

    func sync(granted: Bool) {
        if granted && openedSettingsWithoutGrant {
            openedSettingsWithoutGrant = false
        }
    }
}

/// One-sentence localized copy shown in the command bar when a command stops due to missing macOS permission
/// or per-app control denial.
enum MissingPermissionCopy {
    static func message(for requirement: PermissionRequirement, screenSettingsOpened: Bool = false) -> String {
        switch requirement {
        case .screenRecording:
            if screenSettingsOpened {
                return L10n.tr("permission.missing.bar.screen.relaunch")
            }
            return L10n.tr("permission.missing.bar.screen")
        case .accessibility(let appName):
            if let appName, !appName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return L10n.format("permission.missing.bar.app_denied", appName)
            }
            return L10n.tr("permission.missing.bar.clicking")
        }
    }

    /// Brief reason shown after "Not now" snoozed reminders for the rest of the day.
    static func quietMessage(for requirement: PermissionRequirement, screenSettingsOpened: Bool = false) -> String {
        switch requirement {
        case .screenRecording:
            if screenSettingsOpened {
                return L10n.tr("permission.missing.bar.screen.relaunch.quiet")
            }
            return L10n.tr("permission.missing.bar.screen.quiet")
        case .accessibility(let appName):
            if let appName, !appName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return L10n.format("permission.missing.bar.app_denied", appName)
            }
            return L10n.tr("permission.missing.bar.clicking.quiet")
        }
    }
}

/// Manages "Not now" ("Nie teraz") per-permission snoozing until the end of the current local calendar day.
/// Uses `Calendar.autoupdatingCurrent` so timezone changes take effect immediately, and keeps per-app
/// denial snoozes separate from overall Accessibility reminders.
@MainActor
final class PermissionReminderPolicy {
    private let settings: AppSettings
    private let now: () -> Date
    private let calendarProvider: () -> Calendar

    init(
        settings: AppSettings,
        now: @escaping () -> Date = { Date() },
        calendar: @escaping () -> Calendar = { .autoupdatingCurrent }
    ) {
        self.settings = settings
        self.now = now
        self.calendarProvider = calendar
    }

    func dayStamp(for date: Date) -> String {
        let cal = calendarProvider()
        let comps = cal.dateComponents([.year, .month, .day], from: date)
        let y = comps.year ?? 0
        let m = comps.month ?? 0
        let d = comps.day ?? 0
        return String(format: "%04d-%02d-%02d", y, m, d)
    }

    func isSnoozed(_ kind: PermissionKind, at date: Date? = nil) -> Bool {
        let stored = settings.permissionReminderSnoozedDay(for: kind)
        guard !stored.isEmpty else { return false }
        return stored == dayStamp(for: date ?? now())
    }

    func snoozeUntilEndOfDay(_ kind: PermissionKind, at date: Date? = nil) {
        settings.setPermissionReminderSnoozedDay(dayStamp(for: date ?? now()), for: kind)
    }

    func isSnoozed(_ requirement: PermissionRequirement, at date: Date? = nil) -> Bool {
        switch requirement {
        case .screenRecording:
            return isSnoozed(PermissionKind.screenRecording, at: date)
        case .accessibility(let appName):
            if let appName, !appName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let stored = settings.permissionReminderSnoozedDay(forApp: appName)
                guard !stored.isEmpty else { return false }
                return stored == dayStamp(for: date ?? now())
            }
            return isSnoozed(PermissionKind.accessibility, at: date)
        }
    }

    func snoozeUntilEndOfDay(_ requirement: PermissionRequirement, at date: Date? = nil) {
        switch requirement {
        case .screenRecording:
            snoozeUntilEndOfDay(PermissionKind.screenRecording, at: date)
        case .accessibility(let appName):
            if let appName, !appName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                settings.setPermissionReminderSnoozedDay(dayStamp(for: date ?? now()), forApp: appName)
            } else {
                snoozeUntilEndOfDay(PermissionKind.accessibility, at: date)
            }
        }
    }
}

/// Locates the System Settings window in Cocoa screen coordinates using only window-server metadata
/// (`CGWindowListCopyWindowInfo`), which requires neither Accessibility nor Screen Recording permission.
enum SystemSettingsWindowLocator {
    static let bundleID = "com.apple.systempreferences"

    /// Whether System Settings is currently running.
    @MainActor
    static func isRunning() -> Bool {
        NSWorkspace.shared.runningApplications.contains {
            $0.bundleIdentifier == bundleID && !$0.isTerminated
        }
    }

    /// Returns the frontmost normal System Settings window frame in Cocoa global coordinates, or nil if unknown/closed.
    @MainActor
    static func windowFrame() -> CGRect? {
        guard let pid = NSWorkspace.shared.runningApplications
            .first(where: { $0.bundleIdentifier == bundleID && !$0.isTerminated })?.processIdentifier else {
            return nil
        }
        let windows = ScreenWindow.all()
        guard let quartzFrame = matchingQuartzFrame(forPID: pid, in: windows) else { return nil }
        return ScreenGeometry.cocoaRect(fromQuartz: quartzFrame)
    }

    /// Pure selection over a window list: frontmost layer-0 window of `pid` with non-trivial size.
    static func matchingQuartzFrame(forPID pid: pid_t, in windows: [ScreenWindow]) -> CGRect? {
        windows.first {
            $0.pid == pid && $0.layer == 0 && $0.alpha > 0 && $0.frame.width >= 300 && $0.frame.height >= 200
        }?.frame
    }
}

/// Resolves the current `.app` bundle URL and install location (Applications vs DMG / App Translocation).
enum PermissionAppBundle {
    static func currentURL(bundle: Bundle = .main) -> URL? {
        let url = bundle.bundleURL
        return url.pathExtension.lowercased() == "app" ? url : nil
    }

    static func installState(for url: URL?) -> PermissionBundleInstallState {
        guard let url else { return .installed }
        if url.path.contains("/AppTranslocation/") {
            return .translocated
        }
        let values = try? URL(fileURLWithPath: url.path).resourceValues(forKeys: [.volumeIsReadOnlyKey])
        if values?.volumeIsReadOnly == true {
            return .readOnlyVolume
        }
        return .installed
    }

    /// Verifies that `url` exists on disk as a bundle directory and declares the expected `CFBundleIdentifier`
    /// before relaunching, so moving the app while it is running never terminates without launching a replacement.
    static func isValidRelaunchBundle(_ url: URL, expectedBundleIdentifier: String? = Bundle.main.bundleIdentifier) -> Bool {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            return false
        }
        let infoPlistURL = url.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: infoPlistURL),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let bundleID = plist["CFBundleIdentifier"] as? String,
              !bundleID.isEmpty else {
            return false
        }
        if let expected = expectedBundleIdentifier, !expected.isEmpty {
            return bundleID == expected
        }
        return true
    }
}

/// One-shot file persistence for the command bar draft across a Screen Recording relaunch.
/// Stored in the app's Application Support folder with POSIX mode `0600`, read and deleted on next launch,
/// valid for at most 10 minutes, restores ONLY into the input field (never submits), and refuses secrets/API keys.
struct PendingBarDraftStore {
    static let fileName = "pending-bar-draft.json"
    static let maxAge: TimeInterval = 10 * 60

    private struct Payload: Codable {
        var text: String
        var savedAt: TimeInterval
    }

    let folder: URL
    private let now: () -> Date

    var fileURL: URL { folder.appendingPathComponent(Self.fileName) }

    init(folder: URL, now: @escaping () -> Date = { Date() }) {
        self.folder = folder
        self.now = now
    }

    static func defaultFolder() -> URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Hyperglide", isDirectory: true)
    }

    static func defaultStore(now: @escaping () -> Date = { Date() }) -> PendingBarDraftStore? {
        guard let folder = defaultFolder() else { return nil }
        return PendingBarDraftStore(folder: folder, now: now)
    }

    /// Saves `text` atomically with POSIX mode `0600`. Refuses empty text and anything that looks like
    /// an API key or password (`ConsentGuard.looksSecret`), removing any stale file instead.
    @discardableResult
    func save(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !Self.containsSecret(trimmed) else {
            clear()
            return false
        }
        let files = FileManager.default
        let temp = folder.appendingPathComponent(".pending-bar-draft-\(UUID().uuidString).tmp")
        defer { try? files.removeItem(at: temp) }
        do {
            try files.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            guard !Self.isSymlink(folder), !Self.isSymlink(fileURL) else { return false }
            let payload = Payload(text: trimmed, savedAt: now().timeIntervalSince1970)
            let data = try JSONEncoder().encode(payload)
            let fd = open(temp.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
            guard fd >= 0 else { return false }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            try handle.write(contentsOf: data)
            try handle.synchronize()
            try handle.close()
            guard chmod(temp.path, 0o600) == 0 else { return false }
            guard rename(temp.path, fileURL.path) == 0 else { return false }
            return true
        } catch {
            return false
        }
    }

    /// Reads and unconditionally deletes the one-shot draft file. Returns nil if missing, unreadable,
    /// older than `maxAge` (10 minutes), a symlink, empty, or secret-like.
    func consume() -> String? {
        let url = fileURL
        defer { clear() }
        guard !Self.isSymlink(folder), Self.isRegularFile(url) else { return nil }
        guard let data = try? Data(contentsOf: url),
              let payload = try? JSONDecoder().decode(Payload.self, from: data) else {
            return nil
        }
        let age = now().timeIntervalSince1970 - payload.savedAt
        guard age >= -60, age <= Self.maxAge else { return nil }
        let trimmed = payload.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !Self.containsSecret(trimmed) else { return nil }
        return trimmed
    }

    func clear() {
        try? FileManager.default.removeItem(at: fileURL)
    }

    private static let secretWords: Set<String> = [
        "password", "passwords", "passcode", "passcodes", "pin", "pinu", "pinem", "pinie",
        "hasło", "hasła", "hasłu", "hasłem", "haśle", "haseł", "hasłom", "hasłami", "hasłach",
        "haslo", "hasla", "haslu", "haslem", "hasle", "hasel", "haslom", "haslami", "haslach",
    ]

    private static let codeWords: Set<String> = [
        "kod", "kodu", "kodem", "kodzie", "kody", "kodów", "kodow", "code", "codes",
    ]

    private static func containsSecret(_ text: String) -> Bool {
        if ConsentGuard.looksSecret(text) { return true }
        for line in text.split(whereSeparator: \.isNewline) {
            let trimmedLine = String(line).trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedLine.isEmpty && ConsentGuard.looksSecret(trimmedLine) {
                return true
            }
        }
        let words = text.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
        if words.contains(where: { secretWords.contains($0) }) {
            return true
        }
        if words.contains(where: { codeWords.contains($0) }),
           text.rangeOfCharacter(from: .decimalDigits) != nil {
            return true
        }
        return false
    }

    private static func isSymlink(_ url: URL) -> Bool {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return false }
        return (st.st_mode & S_IFMT) == S_IFLNK
    }

    private static func isRegularFile(_ url: URL) -> Bool {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return false }
        return (st.st_mode & S_IFMT) == S_IFREG
    }
}
