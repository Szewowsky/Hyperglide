import Foundation

/// How the model says that a task from an agent is over, besides `done`.
public enum AgentTaskEnding: Sendable, Equatable {
    /// It needs a decision or information from the user.
    case question(String)
    /// It can't be done, or it didn't work.
    case blocked(String)
    /// The next step is the user's.
    case confirm(String)

    var command: String {
        switch self {
        case .question: return "question"
        case .blocked: return "blocked"
        case .confirm: return "confirm"
        }
    }

    var words: String {
        switch self {
        case let .question(words), let .blocked(words), let .confirm(words): return words
        }
    }

    var reason: AgentTaskReason {
        switch self {
        case .question: return .question
        case .blocked: return .notCompleted
        case .confirm: return .confirmation
        }
    }
}

/// Messages that only a task from an agent sends.
extension TurnMessage {
    /// How the block starts that turns the rules on (`SystemPrompt.agentTasks`). A message of the user's own never starts like
    /// this, and text on screen can't either.
    static let agentTaskMark = "<task_rules "

    /// First message of a task from an agent.
    static func agentTask(_ instruction: String, app: String, images: Bool, observation: String) -> String {
        "\(agentTaskMark)app=\"\(AgentTaskText.attribute(app))\" images=\"\(images ? "yes" : "no")\"/>\n\n"
            + task(AgentTaskText.instruction(instruction), observation: observation)
    }

    /// `text`, which starts an agent's task, for a model that turned out not to read pictures.
    static func withoutImages(_ text: String) -> String {
        let end = text.firstIndex(of: "\n") ?? text.endIndex // The app's name has no line break and no quotes of its own.
        return text[..<end].replacingOccurrences(of: "\" images=\"yes\"/>", with: "\" images=\"no\"/>") + text[end...]
    }

    /// Whether `text` starts an agent's task.
    static func startsAgentTask(_ text: String) -> Bool { text.hasPrefix(agentTaskMark) }

    /// Rules always come first. Codex also puts the transcript before pictures in the user's own tasks.
    static func orderedParts<Part>(for text: String, texts: [Part], images: [Part], backend: ModelBackend? = nil) -> [Part] {
        startsAgentTask(text) || backend == .codex ? texts + images : images + texts
    }

    /// Whether `text` brings an instruction: a new task or a steer, an agent's task included. A message the loop sends in the
    /// middle of a task never ends like this.
    static func bringsInstruction(_ text: String) -> Bool { text.hasSuffix("</user>") }

    /// Sent once when a reply neither did anything nor said how the task ended.
    static func endingReminder(observation: String, problems: [String]) -> String {
        let why = problems.isEmpty ? ""
            : " (" + problems.prefix(3).map { ObservationFormatter.clean($0, max: 200) }.joined(separator: "; ") + ")"
        return """
            \(observation)

            Your last reply did nothing and didn't say how the task ended\(why). Reply with commands only. Go on with the task, or end \
            it with exactly one of these on its own line: `done` if it succeeded, `question "…"` if you need something from the user, \
            `blocked "…"` if it can't be done or didn't work, `confirm "…"` if the next step is the user's.
            """
    }

    /// The next `<screen>` with something the model has to know about its task.
    static func note(_ note: String, observation: String) -> String {
        "\(observation)\n\n\(note) Reply with commands only."
    }

    static let noScreenshots = "There are no screenshots in this task, and there won't be any: work from the element list. "
        + "Asking for one again ends the task."

    /// Asked once when `done` follows a failed step and nothing has worked since.
    static func didItSucceed(after failure: (command: String, error: String)) -> String {
        let step = ObservationFormatter.clean(failure.command, max: 80), error = ObservationFormatter.clean(failure.error, max: 200)
        return "You wrote done, but the last step you tried failed (“\(step)”: \(error)) and none has worked since. "
            + "Did the task succeed? If it did, or if what you looked for isn't there, reply with done alone. "
            + "If it didn't, reply with blocked \"…\" and say what stands in the way."
    }
}

/// Text from an agent, made safe to put in a message: nothing in it can open or close a block, and nothing in it is invisible.
/// What can do neither stays as it is, because the model may have to type it.
enum AgentTaskText {
    /// The agent's words, for `<user>`.
    static func instruction(_ text: String) -> String { neutral(text, closesAlone: false) }

    /// An app's name, for a quoted attribute.
    static func attribute(_ text: String) -> String {
        var result = String.UnicodeScalarView()
        for scalar in neutral(text, closesAlone: true).unicodeScalars {
            if quotes.contains(scalar) {
                result.append("'")
            } else {
                result.append(["\n", "\r", "\t"].contains(scalar) ? " " : scalar)
            }
        }
        return String(result)
    }

    /// `closesAlone`: a `>` counts also without a `<` before it. In the agent's words it is then an arrow or a comparison.
    private static func neutral(_ text: String, closesAlone: Bool) -> String {
        var result = String.UnicodeScalarView()
        var isOpen = closesAlone
        let scalars = Array(text.unicodeScalars)
        for (index, scalar) in scalars.enumerated() {
            // Scalars, not characters: `<` with a combining mark after it is another character, but reads the same.
            if opening.contains(scalar) {
                result.append("‹")
                isOpen = true
            } else if isOpen, closing.contains(scalar) {
                result.append("›")
            } else if scalar.properties.generalCategory == .spaceSeparator {
                result.append(" ")
            } else if scalar.properties.generalCategory == .lineSeparator || scalar.properties.generalCategory == .paragraphSeparator {
                result.append("\n")
            } else if SkillDocument.isInvisibleOrControl(scalar), !joinsEmoji(scalars, at: index) {
                result.append(contentsOf: String(format: "[U+%04X]", scalar.value).unicodeScalars)
            } else {
                result.append(scalar)
            }
        }
        return String(result)
    }

    /// The parts of an emoji that show nothing by themselves: ⚠️, 👨‍👩‍👧, 1️⃣.
    private static func joinsEmoji(_ scalars: [Unicode.Scalar], at index: Int) -> Bool {
        guard index > 0 else { return false }
        let before = scalars[index - 1], after = index + 1 < scalars.count ? scalars[index + 1] : nil
        switch scalars[index] {
        case "\u{FE0F}": return isEmoji(before) || after == "\u{20E3}"
        case "\u{200D}": return (isEmoji(before) || before == "\u{FE0F}") && after.map(isEmoji) == true
        default: return false
        }
    }

    /// Not the digits, `#` and `*`, which count as emoji too.
    private static func isEmoji(_ scalar: Unicode.Scalar) -> Bool { scalar.properties.isEmoji && scalar.value > 0x7F }

    // Characters that read as `<`, `>` or `"`, whatever the font.
    private static let opening: Set<Unicode.Scalar> = [
        "<", "\u{FF1C}", "\u{FE64}", "\u{226E}", "\u{2039}", "\u{2329}", "\u{3008}", "\u{27E8}", "\u{276C}", "\u{276E}", "\u{2770}",
        "\u{29FC}", "\u{02C2}", "\u{1438}", "\u{16B2}", "\u{1D236}",
    ]
    private static let closing: Set<Unicode.Scalar> = [
        ">", "\u{FF1E}", "\u{FE65}", "\u{226F}", "\u{203A}", "\u{232A}", "\u{3009}", "\u{27E9}", "\u{276D}", "\u{276F}", "\u{2771}",
        "\u{29FD}", "\u{02C3}", "\u{1433}", "\u{1D237}",
    ]
    private static let quotes: Set<Unicode.Scalar> = [
        "\"", "“", "”", "„", "‟", "«", "»", "\u{FF02}", "\u{2033}", "\u{2036}", "\u{301D}", "\u{301E}", "\u{301F}",
    ]
}
