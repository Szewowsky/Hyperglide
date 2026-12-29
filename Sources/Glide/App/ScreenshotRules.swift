import AppKit
import Combine
import GlideCore

/// The switches for windows that show them beside other settings. Follows the app's settings, like `AppearanceStore`.
@MainActor
final class ScreenshotSwitches: ObservableObject {
    static let shared = ScreenshotSwitches()

    @Published private(set) var list = AppsWithoutScreenshots()
    private var following: AnyCancellable?

    func follow(_ settings: AppSettings) {
        following = settings.$appsWithoutScreenshots.sink { [weak self] in self?.list = $0 }
    }
}

enum TaskPicture: Equatable {
    case visible(pid: pid_t, scope: PictureScope, version: UInt64)
    case protectedApp, notInFront, off
}

/// What pictures of the screen may show right now, for everything that takes them: tasks, the Shelf and Astra clips.
///
/// The list of apps is read again at every question. `version` grows with every change of a switch: a picture counts only if the
/// version is still the one it was started under.
@MainActor
final class ScreenshotRules {
    private(set) var version: UInt64 = 0
    /// After a switch changed, or an app started or quit. A stream made under the earlier rules has to go.
    let changes = PassthroughSubject<Void, Never>()
    /// An app with the switch started or quit, so it ran a moment ago, even if it is already gone.
    let protectedAppRan = PassthroughSubject<Void, Never>()

    /// Hyperglide's own windows are never in a picture, and the Dock shows miniatures of others.
    private static let never = Set(["app.hyperglide.mac", Bundle.main.bundleIdentifier?.lowercased(), "com.apple.dock"].compactMap { $0 })

    private var list: AppsWithoutScreenshots
    private let running: @MainActor () -> [RunningApp]
    private var subscriptions: Set<AnyCancellable> = []
    private var appsObservation: NSKeyValueObservation?

    convenience init(settings: AppSettings, running: @escaping @MainActor () -> [RunningApp] = ScreenshotRules.runningNow) {
        self.init(settings: settings, running: running, workspace: NSWorkspace.shared, apps: \.runningApplications)
    }

    /// - Parameter apps: Where `workspace` says which apps run. Its changes name the app that came or went.
    init<Workspace: NSObject>(settings: AppSettings, running: @escaping @MainActor () -> [RunningApp],
                              workspace: Workspace, apps: KeyPath<Workspace, [NSRunningApplication]>) {
        list = settings.appsWithoutScreenshots
        self.running = running
        // The new value comes along, before the settings store it.
        settings.$appsWithoutScreenshots.dropFirst().removeDuplicates().sink { [weak self] list in
            guard let self, list != self.list else { return }
            self.list = list
            self.version += 1
            self.invalidateTaskPicture()
            self.changes.send()
        }.store(in: &subscriptions)
        let center = NSWorkspace.shared.notificationCenter
        center.publisher(for: NSWorkspace.didLaunchApplicationNotification)
            .merge(with: center.publisher(for: NSWorkspace.didTerminateApplicationNotification))
            // The clip can finish before the queued invalidation, with the app already gone.
            .handleEvents(receiveOutput: { [weak self] note in
                if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication {
                    self?.ran([RunningApp(app)])
                }
            })
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.changes.send() }.store(in: &subscriptions)
        // Those two say nothing about an app that lives in the menu bar or in the background.
        appsObservation = workspace.observe(apps, options: [.old, .new]) { [weak self] _, change in
            self?.ran(((change.oldValue ?? []) + (change.newValue ?? [])).map(RunningApp.init))
        }
    }

    private nonisolated func ran(_ apps: @autoclosure () -> [RunningApp]) {
        guard Thread.isMainThread else {
            let snapshot = apps()
            DispatchQueue.main.async { [weak self] in self?.ran(snapshot) }
            return
        }
        MainActor.assumeIsolated {
            if !list.names.isEmpty, apps().contains(where: isProtected) { protectedAppRan.send() }
        }
    }

    /// Its own identifier has the switch. Or it is a helper inside the bundle of an app that has it: one with a Dock icon is an app
    /// of its own, with its own switch.
    private func isProtected(_ app: RunningApp) -> Bool {
        if let id = app.bundleID, list.contains(id) { return true }
        guard !app.isRegular, let path = app.location?.standardizedFileURL.pathComponents else { return false }
        return path.indices.dropLast().contains { end in
            path[end].lowercased().hasSuffix(".app")
                && Bundle(path: NSString.path(withComponents: Array(path[...end])))?.bundleIdentifier.map(list.contains) ?? false
        }
    }

    private(set) var taskVersion: UInt64 = 0

    func invalidateTaskPicture() { taskVersion += 1 }

    func picture(app: TaskApp, pid: pid_t, inFront: Bool, enabled: Bool) -> TaskPicture {
        guard inFront else { return .notInFront }
        guard pid > 0, AppsWithoutScreenshots.isIdentifier(app.bundleID), enabled else { return .off }
        guard list.allowsPictures(of: app.bundleID) else { return .protectedApp }
        return .visible(pid: pid, scope: .only([.init(processID: pid, bundleID: app.bundleID)]), version: taskVersion)
    }

    var scope: PictureScope { PictureScope(list, running: running(), never: Self.never) }

    /// Why there is no picture and no clip at all now, as a sentence for the user. It names no app.
    enum Refusal: LocalizedError, Equatable {
        case unreadable, nothingLeft, changed

        var errorDescription: String? {
            switch self {
            case .unreadable: L10n.tr("screenshots.refusal.unreadable")
            case .nothingLeft: L10n.tr("screenshots.refusal.nothing_left")
            case .changed: L10n.tr("screenshots.refusal.changed")
            }
        }
    }

    var refusal: Refusal? {
        if list.isUnreadable { return .unreadable }
        return scope == .nothing ? .nothingLeft : nil
    }

    /// Whether a clip may have sound: not while an app with the switch runs, in any form. macOS wasn't shown to keep every
    /// app's sound out (measurement 02).
    var allowsSound: Bool {
        guard !list.isUnreadable else { return false }
        return list.names.isEmpty || !running().contains(where: isProtected)
    }

    static func runningNow() -> [RunningApp] {
        NSWorkspace.shared.runningApplications.filter { !$0.isTerminated }.map(RunningApp.init)
    }

    func connect(to agent: AgentController) {
        agent.screenshotRulesVersion = { [weak self] in self?.version ?? 0 }
        // Only the switch: the app may not run yet when its task starts.
        agent.agentTaskAllowsScreenshots = { [weak self] app in
            self?.list.allowsPictures(of: app.bundleID) ?? false
        }
        agent.ownTaskAllowsScreenshots = { [weak self] screen in
            self?.scope.shows(processID: screen.pid, bundleID: screen.bundleID) ?? false
        }
    }
}

private extension RunningApp {
    init(_ app: NSRunningApplication) {
        self.init(processID: app.processIdentifier, bundleID: app.bundleIdentifier, isRegular: app.activationPolicy == .regular,
                  location: app.bundleURL ?? app.executableURL)
    }
}
