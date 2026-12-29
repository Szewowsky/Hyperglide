import Foundation

/// The apps the user switched to “No screenshots”. Their picture is never taken; their text still goes to the model.
public struct AppsWithoutScreenshots: Equatable, Sendable {
    /// Identifier in lowercase → name. The name is kept for an app that is no longer on this Mac.
    public private(set) var names: [String: String] = [:]
    /// Something was saved, but not a list of identifiers with names, or not all of it. Which apps were on it is unknown, so there are no pictures at all until the user
    /// confirms a new one.
    public private(set) var isUnreadable = false

    /// A saved list with an app that has no name: some apps on it are unknown. What new settings start with after ones that
    /// couldn't be read.
    public static let unknown = ["": ""]

    /// `saved`: as it came from the preferences. nil: nothing was ever saved.
    public init(saved: Any? = nil) {
        guard let saved else { return }
        guard let list = saved as? [String: Any] else {
            isUnreadable = true
            return
        }
        for (id, name) in list {
            guard Self.isIdentifier(id), let name = name as? String else { isUnreadable = true; continue }
            names[id.lowercased()] = name
        }
    }

    /// An app without a proper one can't have the switch.
    public static func isIdentifier(_ text: String) -> Bool { !text.isEmpty && !text.contains(where: \.isWhitespace) }

    /// What goes into the preferences.
    public var saved: [String: String] { isUnreadable ? names.merging(Self.unknown) { name, _ in name } : names }

    /// One switch for every copy and process of an app.
    public func contains(_ bundleID: String) -> Bool { names[bundleID.lowercased()] != nil }

    /// Whether tasks in this app may have pictures.
    public func allowsPictures(of bundleID: String) -> Bool { !isUnreadable && !contains(bundleID) }

    /// Never takes anything off. No identifier: an app nobody knows, so the list is unreadable.
    public mutating func protect(_ bundleID: String) {
        guard Self.isIdentifier(bundleID) else { isUnreadable = true; return }
        if !contains(bundleID) { names[bundleID.lowercased()] = bundleID }
    }

    /// What `other` protects and this list doesn't, for `protect`.
    public func missing(from other: AppsWithoutScreenshots) -> [String] {
        (other.isUnreadable && !isUnreadable ? [""] : []) + other.names.keys.filter { !contains($0) }.sorted()
    }

    public mutating func set(_ isOn: Bool, _ bundleID: String, name: String) {
        guard Self.isIdentifier(bundleID) else { return }
        names[bundleID.lowercased()] = isOn ? name : nil
    }

    /// The user looked at the list and it is right.
    public mutating func confirm() { isUnreadable = false }
}

/// A running app as macOS describes it.
public struct RunningApp: Hashable, Sendable {
    /// -1: macOS doesn't say (Discord, Steam).
    public let processID: Int32
    public let bundleID: String?
    /// It has a Dock icon. The rest are services, helpers and apps that live in the menu bar.
    public let isRegular: Bool
    /// Its bundle, or the program itself without one.
    public let location: URL?

    public init(processID: Int32, bundleID: String?, isRegular: Bool, location: URL? = nil) {
        self.location = location
        self.processID = processID
        self.bundleID = bundleID
        self.isRegular = isRegular
    }
}

/// What a picture of the screen may show. The only decision there is: whatever takes pictures builds its filter from it.
public enum PictureScope: Equatable, Sendable {
    /// Nobody asked for “No screenshots”: the whole screen without Hyperglide.
    case everythingButHyperglide
    /// Only these. What isn't listed can't be seen, whatever it is.
    case only(Set<App>)
    /// No picture. Never a reason to fall back to the whole screen.
    case nothing

    public struct App: Hashable, Sendable {
        let processID: Int32
        let bundleID: String

        public init(processID: Int32, bundleID: String) {
            self.processID = processID
            self.bundleID = bundleID.lowercased()
        }
    }

    /// - Parameters:
    ///   - running: Asked only when an app has the switch.
    ///   - never: Hyperglide itself and the Dock.
    public init(_ list: AppsWithoutScreenshots, running: @autoclosure () -> [RunningApp], never: Set<String>) {
        guard !list.isUnreadable else { self = .nothing; return }
        guard !list.names.isEmpty else { self = .everythingButHyperglide; return }
        let apps = running().compactMap { app -> App? in
            guard app.isRegular, let id = app.bundleID, AppsWithoutScreenshots.isIdentifier(id), !list.contains(id), !never.contains(id.lowercased()) else { return nil }
            return App(processID: app.processID, bundleID: id)
        }
        self = apps.isEmpty ? .nothing : .only(Set(apps))
    }

    /// Both the process and the identifier have to match: one that differs is another app, or can't be told.
    public func shows(processID: Int32, bundleID: String?) -> Bool {
        switch self {
        case .everythingButHyperglide: return true
        case .nothing: return false
        case let .only(apps):
            guard let bundleID, !bundleID.isEmpty else { return false }
            return apps.contains(App(processID: processID, bundleID: bundleID)) || apps.contains(App(processID: -1, bundleID: bundleID))
        }
    }

    /// Which of the apps `ScreenCaptureKit` lists go into the filter. nil: none, so there is no filter either.
    public func picked<Listed>(from listed: [Listed], processID: (Listed) -> Int32, bundleID: (Listed) -> String) -> [Listed]? {
        guard case .only = self else { return nil }
        let picked = listed.filter { shows(processID: processID($0), bundleID: bundleID($0)) }
        return picked.isEmpty ? nil : picked
    }
}

extension TurnMessage {
    /// For the user's own task in an app no picture shows. The first request for one gets this, the second ends the task.
    static func noScreenshots(of app: String) -> String {
        "There is no screenshot of \(ObservationFormatter.clean(app, max: 60)), and there won't be one: the user keeps it out of "
            + "screenshots. Work from the element list. Asking for a screenshot of it again ends the task."
    }
}
