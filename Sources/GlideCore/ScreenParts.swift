import Foundation

/// The pieces of one `<screen>` block, so the same screen can be written in full or as a change list
/// against an earlier full one (`ScreenListMemory`).
struct ScreenParts {
    /// `<screen time=…>`, the app and window, app notes, the canvas and the screenshot line.
    var head: [String]
    /// The `app notes:` line, left out of change lists (the full list the change list builds on has it).
    var appNotes: String?
    var time: String
    /// nil when Accessibility is unavailable or denied for the front app.
    var section: ElementSection?
    /// Non-nil on macOS 27.3+ when macOS explicitly refused Accessibility control for the front app.
    var deniedAppName: String?
    var runningApps: String?

    struct Line: Equatable, Sendable {
        var id: Int
        var text: String
    }

    /// The element part of a screen.
    struct ElementSection: Equatable, Sendable {
        var menuLine: String?
        var layerHeaders: [String]
        var lines: [Line]
        var truncated: Bool
    }

    static let truncatedNote = "… (list truncated; scroll or take a screenshot to see more)"
    static let unavailableNote = "elements: unavailable (Accessibility permission missing) — use screenshot coordinates"
    static let noneFoundNote = "elements: none found — use a screenshot (`look screenshot`) and click by coordinates"

    init(_ obs: ScreenObservation) {
        typealias F = ObservationFormatter
        time = F.timeString(obs.timestamp)
        var head = ["<screen time=\"\(time)\">"]
        var header = "app: \(F.clean(obs.appName, max: 60))"
        if let w = obs.windowTitle, !w.isEmpty { header += "  window: \"\(F.clean(w, max: 80))\"" }
        head.append(header)
        appNotes = AppNotes.note(forBundleID: obs.bundleID).map { "app notes: " + F.clean($0, max: 300) }
        head.append(F.canvasLine(obs))
        if obs.screenshotJPEG != nil {
            head.append("screenshot: attached (same coordinate space as the canvas)")
        }
        self.head = head

        if let denied = obs.accessibilityDeniedForApp, !denied.isEmpty {
            deniedAppName = F.clean(denied, max: 60)
            section = nil
        } else if obs.accessibilityAvailable {
            deniedAppName = nil
            let menu = obs.elements.filter(\.isMenuBarItem)
            let menuItems: [String] = menu.map { "#\($0.id) \(F.clean($0.label, max: 24))" }
            let menuLine: String? = menu.isEmpty ? nil : "menu: " + menuItems.joined(separator: "  ")
            let rest = obs.elements.filter { !$0.isMenuBarItem }
            // When everything is in one layer (a dialog window), there's nothing behind to tell it from.
            let showLayer = rest.contains { $0.layer == nil } || Set(rest.map(\.layer)).count > 1
            let lines = rest.map { Line(id: $0.id, text: F.line(for: $0, canvas: obs.canvas, showLayer: showLayer)) }
            section = ElementSection(menuLine: menuLine, layerHeaders: F.layerHeaders(rest), lines: lines,
                                     truncated: obs.truncated && !rest.isEmpty)
        } else {
            deniedAppName = nil
            section = nil
        }
        if obs.runningApps.isEmpty {
            runningApps = nil
        } else {
            runningApps = "running apps: " + obs.runningApps.prefix(30).map { F.clean($0, max: 60) }.joined(separator: ", ")
        }
    }

    /// The element list in full, then the running apps.
    var fullBody: [String] {
        var out: [String] = []
        if let section {
            if let menuLine = section.menuLine { out.append(menuLine) }
            out.append(contentsOf: section.layerHeaders)
            if section.lines.isEmpty {
                out.append(Self.noneFoundNote)
            } else {
                out.append("elements:")
                out.append(contentsOf: section.lines.map(\.text))
                if section.truncated { out.append(Self.truncatedNote) }
            }
        } else if let deniedAppName {
            out.append("elements: unavailable (macOS denied Accessibility control for \"\(deniedAppName)\") — do not click, type, or use coordinates in this app")
        } else {
            out.append(Self.unavailableNote)
        }
        if let runningApps { out.append(runningApps) }
        return out
    }

    /// The whole block: head, app notes (unless left out), `body`, the command results and the closing tag.
    func assemble(body: [String], feedback: [String], includeAppNotes: Bool = true) -> String {
        var out = head
        if includeAppNotes, let appNotes { out.insert(appNotes, at: 2) }
        out.append(contentsOf: body)
        if !feedback.isEmpty {
            out.append("results of your last commands:")
            for f in feedback.suffix(12) { out.append("- " + ObservationFormatter.clean(f, max: 200)) }
        }
        out.append("</screen>")
        return out.joined(separator: "\n")
    }
}

extension Array where Element == String {
    /// Characters of the lines joined with line breaks.
    var joinedLength: Int { reduce(0) { $0 + $1.count + 1 } }
}
