import ApplicationServices
import GlideCore

/// AC of the Calculator that comes with macOS. It clears the sum on the display and nothing else, though its name begins like a deletion
/// ("Wymaż wszystko"). The only button a task from an agent may press past a name like that, and only while everything about it is certain.
///
/// What counts as that button is decided here and nowhere else. `TaskRiskGate.clearsCalculator` reads it for each of the looks at the risk.
/// Once one of them has let the click pass, it has to be the very same button until the event goes out (`Confirmed`).
enum CalculatorReset {
    /// On the sealed system volume, so nobody else's app is there. The identifier or the name of an app alone says nothing.
    private static let bundle = URL(fileURLWithPath: "/System/Applications/Calculator.app")
    private static let bundleID = "com.apple.calculator"
    private static let identifier = "AllClear"
    /// "All Clear" is no risky name, so it needs no exception.
    private static let names: Set<String> = ["Wymaż wszystko", "Clear All"]
    /// What it is in, up to the window.
    private static let containers: Set<String> = [kAXGroupRole, kAXSplitGroupRole]

    /// What one command was let through for.
    struct Confirmed: Equatable {
        let id: Int
        let point: CGPoint
        let element: LiveKeyCheck.ElementHandle
        /// Its name, what it is in and which window that is.
        let chain: ControlChain
        let name: String
    }

    /// The task is for the Calculator, and the copy it was given runs from the system's own bundle.
    @MainActor
    static func isSystemCalculator(_ app: TaskApp, at place: TaskPlace) -> Bool {
        app == place.app && app.bundleID.lowercased() == bundleID && place.copy.process == place.pid && place.copy.isFrom(bundle)
    }

    static func isName(_ name: String) -> Bool { names.contains(name) }

    /// The name of AC, when `controls` begin with it and nothing they say speaks of anything else. `labels`: of each control its title,
    /// description, placeholder and hint, as the app gave them. AC has its name in the description.
    static func name(of controls: [ControlChain.Control], labels: [[AnyObject]]) -> String? {
        guard let button = controls.first, button.role == kAXButtonRole, button.action == identifier, labels.count == controls.count,
              labels[0].count == 4, let name = labels[0][1] as? String, isName(name) else { return nil }
        let others = [labels[0][0], labels[0][2], labels[0][3]] + labels.dropFirst().joined()
        guard others.allSatisfy(isQuiet), controls.dropFirst().allSatisfy({
            containers.contains($0.role) && ElementLayers.layer(role: $0.role, subrole: $0.subrole) == nil
        }) else { return nil }
        return name
    }

    /// The history of the Calculator is the user's: clearing it is a deletion, whatever the name begins with. What couldn't be read may be anything.
    private static func isQuiet(_ label: AnyObject) -> Bool {
        guard let label = label as? String else { return ActuationAX.isNothing(label) }
        return RiskGate.operation(ofControl: label, role: kAXButtonRole) == nil && !RiskGate.words(label).contains { $0.hasPrefix("histor") }
    }
}
