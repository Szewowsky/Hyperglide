/// What one field may hold: usually the one line Hyperglide typed there. While an app doesn't say which field has the keyboard, or
/// names its field anew at every read, there are several. Each is judged on its own, as `TypedLine` does: a danger in any of them
/// counts, and none is shown. So a yes covers the edit it was asked for, and Return asks again while one of them is dangerous.
public struct PossibleLines: Sendable, Equatable {
    /// More can't be followed. When one is given up, Return asks.
    static let limit = 12

    /// Outcome of evaluating an edit before it is sent (`TypedLine.Evaluation`), for all lines together.
    public struct Evaluation: Sendable, Equatable {
        /// The lines if this edit completes normally.
        public var nextLine: PossibleLines
        public var matchedPatterns: Set<RiskGate.DangerousShellPattern>
        public var matchedCommand: String?
        public var becameDangerousOrNewPattern: Bool
        public var shouldAskOnPaste: Bool
        public var hasDetectedRisk: Bool
        public var hasUncertainReturnRisk: Bool
        /// The whole line, when there is only one and it is certain.
        public var certainFullText: String?

        public var shouldAskOnAppend: Bool { becameDangerousOrNewPattern }
        public var disallowsReturnApproval: Bool { hasDetectedRisk || hasUncertainReturnRisk || becameDangerousOrNewPattern }
    }

    /// Never empty, no line twice.
    private var lines: [TypedLine] = [TypedLine()]
    private var gaveUpOne = false

    /// An empty line.
    public init() {}

    /// The field may also hold one of `other`.
    public mutating func add(_ other: PossibleLines) {
        gaveUpOne = gaveUpOne || other.gaveUpOne
        set(lines + other.lines)
    }

    private mutating func set(_ all: [TypedLine]) {
        var distinct: [TypedLine] = []
        for line in all where !distinct.contains(line) { distinct.append(line) }
        lines = Array(distinct.prefix(Self.limit))
        if distinct.dropFirst(Self.limit).contains(where: { $0.hasContent || $0.isUncertain }) { gaveUpOne = true }
    }

    private mutating func change(_ edit: (inout TypedLine) -> Void) {
        set(lines.map { line in
            var line = line
            edit(&line)
            return line
        })
    }

    // MARK: What is known

    public var hasContent: Bool { lines.contains(where: \.hasContent) }
    public var hasDetectedRisk: Bool { lines.contains(where: \.hasDetectedRisk) }
    public var detectedPatterns: Set<RiskGate.DangerousShellPattern> { lines.reduce(into: []) { $0.formUnion($1.detectedPatterns) } }
    public var unknownSinceTaskEnd: Bool { lines.contains(where: \.unknownSinceTaskEnd) }
    public var isUncertain: Bool { lines.count > 1 || gaveUpOne || lines.contains(where: \.isUncertain) }
    public var shouldAskOnReturn: Bool { gaveUpOne || lines.contains(where: \.shouldAskOnReturn) || (lines.count > 1 && hasDetectedRisk) }
    public var disallowsReturnApprovalOnReturn: Bool { gaveUpOne || lines.contains(where: \.disallowsReturnApprovalOnReturn) }
    public var certainDisplayText: String? { lines.count == 1 && !gaveUpOne ? lines[0].certainDisplayText : nil }

    // MARK: Before an edit

    public func previewAppend(_ text: String) -> Evaluation { evaluate { $0.previewAppend(text) } }

    public func previewPaste(_ text: String, replaces: Bool = false) -> Evaluation {
        replaces ? PossibleLines().evaluate { $0.previewPaste(text, replaces: true) } : evaluate { $0.previewPaste(text) }
    }

    public func previewBackspace(count: Int = 1) -> Evaluation { evaluate { $0.previewBackspace(count: count) } }

    private func evaluate(_ judge: (TypedLine) -> TypedLine.Evaluation) -> Evaluation {
        let each = lines.map(judge)
        var next = self
        next.set(each.map(\.nextLine))
        return Evaluation(
            nextLine: next,
            matchedPatterns: each.reduce(into: []) { $0.formUnion($1.matchedPatterns) },
            matchedCommand: each.lazy.compactMap(\.matchedCommand).first,
            becameDangerousOrNewPattern: each.contains(where: \.becameDangerousOrNewPattern),
            shouldAskOnPaste: each.contains(where: \.shouldAskOnPaste),
            hasDetectedRisk: each.contains(where: \.hasDetectedRisk),
            hasUncertainReturnRisk: each.contains(where: \.hasUncertainReturnRisk),
            certainFullText: each.count == 1 && !gaveUpOne ? each[0].certainFullText : nil
        )
    }

    // MARK: After an edit

    public mutating func markApproved(patterns: Set<RiskGate.DangerousShellPattern>? = nil) { change { $0.markApproved(patterns: patterns) } }
    public mutating func revokeApproval() { change { $0.revokeApproval() } }
    public mutating func markUncertain() { change { $0.markUncertain() } }
    public mutating func markInterrupted(whileTyping text: String) { change { $0.markInterrupted(whileTyping: text) } }
    public mutating func hideText() { change { $0.hideText() } }

    public mutating func noteHiddenPaste(hadSuspiciousFragment: Bool, matchedPatterns: Set<RiskGate.DangerousShellPattern>,
                                         hasDetectedRisk: Bool, approved: Bool) {
        change {
            $0.noteHiddenPaste(hadSuspiciousFragment: hadSuspiciousFragment, matchedPatterns: matchedPatterns,
                               hasDetectedRisk: hasDetectedRisk, approved: approved)
        }
    }

    /// Applies Return. False when the line ended, whichever it was; a line that goes on (`\\`, `|`, an open quote) keeps the
    /// empty one beside it when another would have ended.
    @discardableResult
    public mutating func applyReturn() -> Bool {
        var goingOn: [TypedLine] = []
        for var line in lines where line.applyReturn() { goingOn.append(line) }
        guard !goingOn.isEmpty else {
            self = PossibleLines()
            return false
        }
        set(goingOn.count < lines.count ? goingOn + [TypedLine()] : goingOn)
        return true
    }

    /// Called when the task ends: the text and risk are gone, and the line stays marked unknown until the next Return.
    public mutating func taskEnded() {
        self = PossibleLines()
        change { $0.taskEnded() }
    }
}
