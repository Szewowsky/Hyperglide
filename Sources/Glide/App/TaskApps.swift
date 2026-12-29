import AppKit
import GlideCore
import SwiftUI

/// The allowed apps as Settings need them: what is on the list, why something wasn't added and how a check went. `AllowedApps`
/// decides what may be on it.
@MainActor
final class TaskApps: ObservableObject {
    /// What the window asks of macOS. Tests answer it, so no real app is started or touched.
    struct Environment {
        var read: @MainActor (URL) -> InstalledApp? = { InstalledApps.read($0) }
        /// The copy macOS would open, which is also the one `AllowedApps` judges.
        var location: @MainActor (String) -> URL? = { InstalledApps.location($0) }
        var running: @MainActor (String) -> [InstalledApps.Copy] = { InstalledApps.running($0) }
        var open: @MainActor (URL) async -> InstalledApps.Copy? = { await InstalledApps.open($0) }
        var control: @MainActor (pid_t) async -> InstalledApps.Control = { await InstalledApps.control($0) }
        var icon: @MainActor (String) -> NSImage? = { id in
            NSWorkspace.shared.urlForApplication(withBundleIdentifier: id).map { NSWorkspace.shared.icon(forFile: $0.path) }
        }
        var announce: @MainActor (String) -> Void = { AccessibilityNotification.Announcement($0).post() }
        var sleep: @MainActor (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    }

    struct Refusal: Equatable {
        enum Reason: Equatable {
            case closed(ClosedApps.Reason)
            /// Without an identifier it can't be told apart from others.
            case unreadable
            case notSaved
        }

        let name: String
        let id: String?
        let reason: Reason
    }

    struct Failure: Equatable {
        enum Reason: Equatable {
            case denied, unanswered
            /// macOS runs one from another place, and the rules judged the one it would open.
            case otherCopy
        }
        let id: String
        let reason: Reason
    }

    /// How many times a starting app is asked, half a second apart.
    static let tries = 20

    let list: AllowedApps
    @Published private(set) var apps: [AllowedApps.App] = []
    @Published private(set) var refusal: Refusal?
    /// The app being checked now.
    @Published private(set) var checked: String?
    @Published private(set) var failure: Failure?
    /// The disk doesn't have the last change (`AllowedApps.isUnsaved`), or the last check couldn't be saved.
    var isUnsaved: Bool { list.isUnsaved || checkNotSaved }
    private var checkNotSaved = false

    private let environment: Environment
    private var check: Task<Void, Never>?

    init(list: AllowedApps, environment: Environment = Environment()) {
        self.list = list
        self.environment = environment
        list.onChange = { [weak self] in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.refresh() } }
        }
        refresh()
    }

    /// Tasks can't start in any app, though there are some, because none has been checked.
    var areAllUnchecked: Bool {
        apps.contains { $0.state == .unchecked } && !apps.contains { $0.state == .ready }
    }

    func icon(_ id: String) -> NSImage? { environment.icon(id) }

    /// The window comes up: apps may have been updated or removed meanwhile, and the disk may work again.
    func appear() {
        list.saveAgain()
        checkNotSaved = false
        refresh()
    }

    // A write failure can change without changing any row.
    func refresh() { apps = list.apps }

    /// Whether a press may lead to more access: the user's own click or space, as with a consent.
    static func admits(_ input: DeliberateDecisionInput?, now: TimeInterval, voiceOver: Bool) -> Bool {
        DeliberateDecisionInput.admits(input, shownAt: nil, now: now, voiceOver: voiceOver, minimumAge: CommandPanelController.confirmReturnDelay)
    }

    func add(_ url: URL) {
        refusal = nil
        guard let app = environment.read(url) else {
            return refuse(Refusal(name: url.deletingPathExtension().lastPathComponent, id: nil, reason: .unreadable))
        }
        switch list.add(app) {
        case .added:
            checkNotSaved = false
            refresh()
            // One that runs can be asked straight away, also when it was on the list. Another starts only when the user says so.
            // Only the very copy the user picked, and only when macOS would open that one.
            if list.needsCheck, let place = environment.location(app.id), InstalledApps.isSame(place, url),
               environment.running(app.id).contains(where: { $0.isFrom(place) }) { begin(app.id, at: place, mayOpen: false) }
        case .closed(let reason): refuse(Refusal(name: app.name, id: app.id, reason: .closed(reason)))
        case .notSaved: refuse(Refusal(name: app.name, id: app.id, reason: .notSaved))
        }
    }

    private func refuse(_ refusal: Refusal) {
        self.refusal = refusal
        environment.announce(L10n.format("tasks.apps.refused.title", refusal.name) + ". " + L10n.tr(refusal.detailKey))
    }

    func remove(_ id: String) {
        if checked == id { stopChecking() }
        if failure?.id == id { failure = nil }
        refusal = nil
        list.remove(id)
        checkNotSaved = false
        refresh()
    }

    func openAndCheck(_ id: String, input: DeliberateDecisionInput?, now: TimeInterval, voiceOver: Bool) {
        guard Self.admits(input, now: now, voiceOver: voiceOver) else { return }
        // It may have been closed or removed from the Mac since the list was drawn.
        refresh()
        guard isUnchecked(id), let place = environment.location(id) else { return }
        begin(id, at: place, mayOpen: true)
    }

    func stopChecking() {
        check?.cancel()
        check = nil
        checked = nil
    }

    private func isUnchecked(_ id: String) -> Bool { apps.contains { $0.id == id && $0.state == .unchecked } }

    /// Asks macOS about the copy it would open, which is the one the rules judge (`InstalledApps.installed`). An answer about another
    /// one, with the same identifier, says nothing.
    private func begin(_ id: String, at url: URL, mayOpen: Bool) {
        stopChecking()
        failure = nil
        let place = url.resolvingSymlinksInPath()
        checked = id
        check = Task { [weak self, environment] in
            let copies = environment.running(id)
            var copy = copies.first { $0.isFrom(place) }
            // While another one runs, macOS would only bring that forward.
            if mayOpen, copies.isEmpty, !Task.isCancelled { copy = await environment.open(place) }
            var answer = InstalledApps.Control.unclear
            if let copy, copy.isFrom(place) {
                for turn in 0..<Self.tries where answer == .unclear && !Task.isCancelled {
                    if turn > 0 { try? await environment.sleep(.milliseconds(500)) }
                    answer = await environment.control(copy.process)
                }
                // The app may have been moved, replaced or closed while it was asked. A refusal counts anyway.
                let isStillThere = environment.location(id).map { InstalledApps.isSame($0, place) } == true && environment.running(id).contains(copy)
                if answer == .allowed, !isStillThere { answer = .unclear }
            }
            // Stopped, taken off the list or replaced by another check.
            guard let self, !Task.isCancelled else { return }
            self.finish(id, answer, at: place.path)
        }
    }

    private func finish(_ id: String, _ answer: InstalledApps.Control, at path: String) {
        checked = nil
        check = nil
        switch answer {
        case .allowed: checkNotSaved = !list.setChecked(true, for: id, at: path)
        case .denied:
            list.setChecked(false, for: id)
            checkNotSaved = false
            failure = Failure(id: id, reason: .denied)
        case .unclear:
            let copies = environment.running(id), place = environment.location(id)
            let isAnotherRunning = !copies.isEmpty && !copies.contains { copy in place.map(copy.isFrom) == true }
            failure = Failure(id: id, reason: isAnotherRunning ? .otherCopy : .unanswered)
        }
        refresh()
        // The user may have gone to that app meanwhile.
        guard let app = apps.first(where: { $0.id == id }) else { return }
        environment.announce("\(app.name): " + L10n.tr(isUnsaved ? "tasks.apps.not_saved" : failure?.detailKey ?? "tasks.apps.checked"))
    }
}
