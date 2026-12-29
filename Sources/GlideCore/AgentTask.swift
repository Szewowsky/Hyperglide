import Foundation

/// The one app an agent's task works in.
public struct TaskApp: Sendable, Equatable {
    public let bundleID: String
    /// As the user sees it ("Notatki").
    public let name: String
    /// What else the app is called, such as its file name ("Notes").
    public let otherNames: [String]

    public init(bundleID: String, name: String, otherNames: [String] = []) {
        self.bundleID = bundleID
        self.name = name
        self.otherNames = otherNames
    }

    /// Whether `target` of an `open` is this app: a whole name, whatever its case. Never a similar one.
    public func isNamed(_ target: String) -> Bool {
        let wanted = target.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return ([bundleID, name] + otherNames).contains { $0.lowercased() == wanted }
    }
}

/// Whose task it is.
public enum TaskKind: Sendable, Equatable {
    /// The user's own.
    case own
    /// Asked for by an agent outside Hyperglide, for one app.
    case fromAgent(app: TaskApp)
}

/// The states and reasons an agent hears about. The raw values are part of the public tool protocol.
public enum AgentTaskState: String, Sendable, Equatable, CaseIterable {
    case running, done, interrupted, error
    case yourTurn = "your_turn"
}

public enum AgentTaskReason: String, Sendable, Equatable, CaseIterable {
    case confirmation, password, question
    case stopped
    case channelClosed = "channel_closed"
    case agentGone = "agent_gone"
    case userActive = "user_active"
    case macLocked = "mac_locked"
    case accessEnded = "access_ended"
    case appLeft = "app_left"
    case timeLimit = "time_limit"
    case notCompleted = "not_completed"
    case modelFailed = "model_failed"
    case planLimit = "plan_limit"
    case stepLimit = "step_limit"
    case appFailed = "app_failed"
    case appDenied = "app_denied"
    case screenUnreadable = "screen_unreadable"

    /// A reason belongs to exactly one state.
    public var state: AgentTaskState {
        switch self {
        case .confirmation, .password, .question: return .yourTurn
        case .stopped, .channelClosed, .agentGone, .userActive, .macLocked, .accessEnded, .appLeft, .timeLimit: return .interrupted
        case .notCompleted, .modelFailed, .planLimit, .stepLimit, .appFailed, .appDenied, .screenUnreadable: return .error
        }
    }
}

/// How a task ended: it is done, or it isn't and there is a reason.
public enum AgentTaskEnd: Sendable, Equatable {
    case done
    case because(AgentTaskReason)
}

/// What the commands sent to the system may have changed (section 6). It says nothing about their effect. The strongest wins.
public enum TaskChange: String, Sendable, Equatable, Comparable, CaseIterable {
    case no, unknown, yes

    public static func < (a: TaskChange, b: TaskChange) -> Bool { a.strength < b.strength }

    private var strength: Int {
        switch self {
        case .no: return 0
        case .unknown: return 1
        case .yes: return 2
        }
    }
}

extension Action {
    /// What this command counts as once any of it was sent to the system. Opening anything but the task's app shouldn't get past
    /// the gates; if it does, nobody knows what it changed.
    public func change(in app: TaskApp) -> TaskChange {
        switch self {
        case .type, .set, .drag: return .yes
        case .click, .key: return .unknown
        case .open(let target): return app.isNamed(target) ? .no : .unknown
        case .move, .scroll, .wait, .look, .say, .annotate, .clearAnnotations, .confirm, .done: return .no
        }
    }
}

/// What an agent may know about its task. `reason` and `changed` are nil while it runs, and `reason` when it is done.
public struct AgentTaskStatus: Sendable, Equatable {
    public let state: AgentTaskState
    public let reason: AgentTaskReason?
    public let changed: TaskChange?

    public static let running = AgentTaskStatus(state: .running, reason: nil, changed: nil)

    private init(state: AgentTaskState, reason: AgentTaskReason?, changed: TaskChange?) {
        self.state = state
        self.reason = reason
        self.changed = changed
    }

    init(_ end: AgentTaskEnd, changed: TaskChange) {
        switch end {
        case .done: self.init(state: .done, reason: nil, changed: changed)
        case .because(let reason): self.init(state: reason.state, reason: reason, changed: changed)
        }
    }
}

/// One task from an agent and how it ended.
public struct AgentTask: Sendable, Equatable {
    public let app: TaskApp
    public private(set) var status = AgentTaskStatus.running
    /// For the card only, never for the agent: everything the model said, in order, and the words it ended with. nil while the
    /// task runs, and when there is nothing.
    public var answer: String? { isRunning || said.isEmpty ? nil : said }
    /// What is left for the user, or the model's question. Only when it is the user's turn; `answer` ends with the same words.
    public private(set) var yourStep: String?
    private var said = ""
    /// For the card only: what was done, the last `stepLimit`. See AgentTaskSteps.swift.
    var steps: [AgentTaskCardStep] = []
    var next: AgentTaskCardStep?
    var typed: [String] = []
    /// A list is still safe to browse, but the next insertion may be anywhere.
    var clickedAfterTyping = false
    /// Something was typed that `typed` can't tell. From then on no step has a name.
    var typedUnknown = false

    /// In characters as the user sees them. The beginning goes.
    static let answerLimit = 2000

    public var isRunning: Bool { status.state == .running }

    public init(app: TaskApp) {
        self.app = app
    }

    /// The model said `text`. After the end it counts no more.
    mutating func hear(_ text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isRunning, !text.isEmpty else { return }
        said = String((said.isEmpty ? text : said + "\n" + text).suffix(Self.answerLimit))
    }

    /// The first cause counts; later ones change nothing. `words`: what the model ended the task with.
    mutating func end(_ end: AgentTaskEnd, changed: TaskChange, words: String? = nil) {
        guard isRunning else { return }
        if let words { hear(words) }
        typed = [] // Only needed for the names of steps still to come.
        clickedAfterTyping = false
        typedUnknown = false
        next = nil
        status = AgentTaskStatus(end, changed: changed)
        if let words, status.state == .yourTurn { yourStep = String(words.suffix(Self.answerLimit)) }
    }
}
