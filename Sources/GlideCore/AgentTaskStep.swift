import Foundation

/// What is left for the user after the risk control has ended a task from an agent, in Hyperglide's own words (`your_step`).
/// It never tells the text that was to be typed.
public enum AgentTaskStep: Sendable, Equatable {
    /// A button or a menu item, by its name on the screen.
    case press(String)
    /// The step has no button with a name: a shortcut, a drag.
    case finish(ConsentOperation)
    case password
    case typing
    /// Something changed or couldn't be checked. With the name of what was to be pressed, when there is one.
    case check(String?)

    /// A name from the screen is somebody else's text: it stays on one line, short, and can't close the quotes around it.
    public func words(in app: TaskApp) -> String {
        let app = Self.oneLine(app.name)
        func check() -> String { L10n.format("agent_task.step.check", app) }
        switch self {
        case .press(let label):
            return Self.name(label).map { L10n.format("agent_task.step.press", $0, app) } ?? check()
        case .check(let label):
            return label.flatMap(Self.name).map { L10n.format("agent_task.step.check_press", app, $0) } ?? check()
        case .password: return L10n.format("agent_task.step.password", app)
        case .typing: return L10n.format("agent_task.step.typing", app)
        case .finish(let operation):
            switch operation {
            case .send: return L10n.format("agent_task.step.send", app)
            case .publish: return L10n.format("agent_task.step.publish", app)
            case .pay: return L10n.format("agent_task.step.pay", app)
            case .delete: return L10n.format("agent_task.step.delete", app)
            case .submit: return L10n.format("agent_task.step.submit", app)
            case .password: return L10n.format("agent_task.step.password", app)
            case .click, .drag, .scroll, .type, .set, .key, .open, .shortcut: return check()
            }
        }
    }

    /// Whether a person can find a button by this name: a sign or an icon alone says nothing.
    public static func isName(_ label: String) -> Bool { label.contains { $0.isLetter || $0.isNumber } }

    private static func name(_ label: String) -> String? {
        let name = oneLine(label)
        return isName(name) ? name : nil
    }

    /// What nobody can see goes first: written out, it would take more room than the name. The length counts at the very end, in
    /// characters and in what they are made of.
    private static func oneLine(_ text: String) -> String {
        let visible = ObservationFormatter.clean(text, max: .max).unicodeScalars.filter { !SkillDocument.isInvisibleOrControl($0) }
        let neutral = AgentTaskText.attribute(String(String.UnicodeScalarView(visible)))
        let short = String(String.UnicodeScalarView(neutral.unicodeScalars.prefix(maxScalars)))
        return ObservationFormatter.clean(short, max: 40)
    }

    private static let maxScalars = 120

    /// What `action` would have done, by the screen the model saw.
    public static func left(of action: Action, on screen: ScreenObservation?) -> AgentTaskStep {
        switch action {
        case .click(let target, _, _, _):
            return screen.flatMap { RiskGate.element(at: target, in: $0) }.map { .press($0.label) } ?? .check(nil)
        case .drag(_, let to):
            guard let end = screen.flatMap({ RiskGate.element(at: to, in: $0, roles: nil) }) else { return .check(nil) }
            if RiskGate.riskyLabel(end) != nil { return .press(end.label) }
            return RiskGate.isTrash(end.label) ? .finish(.delete) : .check(nil)
        case .type(let text), .set(_, let text):
            return text.contains(where: \.isNewline) && RiskGate.isMessagingApp(screen: screen, openedApp: nil) ? .finish(.send) : .typing
        case .key(let combos):
            if combos.contains(where: { LiveKeyCheck.activatingKey(of: $0) != nil }), let focused = screen?.elements.first(where: \.focused),
               RiskGate.riskyLabel(focused) != nil { return .press(focused.label) }
            let operation = combos.lazy.compactMap { RiskGate.riskyShortcutOperation($0, bundleID: screen?.bundleID, appName: screen?.appName) }.first
            return operation.map { .finish($0) } ?? .check(nil)
        case .open, .move, .scroll, .wait, .look, .say, .annotate, .clearAnnotations, .confirm, .done:
            return .check(nil)
        }
    }

    /// The same step after the target changed or couldn't be read: the user looks first.
    var checked: AgentTaskStep {
        if case .press(let label) = self { return .check(label) }
        return self
    }
}
