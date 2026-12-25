import Foundation

/// Tracks the logical command line Hyperglide has typed into a single field (in any app) since the
/// last executed line there, and decides when an incremental shell command requires user consent.
///
/// Pure value type with no AppKit dependencies so every split, edit, continuation, and truncation
/// rule is unit-testable directly in `GlideCoreTests`.
public struct TypedLine: Sendable, Equatable {
    /// Maximum number of characters retained per tracked candidate after full-line evaluation.
    public static let maxLength = 2_000
    private static let maxCandidates = 6
    private static let maxUncertainCandidates = 2
    private static let maxUncertainEvaluations = 8

    /// Outcome of evaluating a prospective edit before any key or text is dispatched to the system.
    public struct Evaluation: Sendable, Equatable {
        /// The line state if this edit completes normally.
        public var nextLine: TypedLine
        /// All dangerous shell patterns matched during this evaluation (empty when none matched).
        public var matchedPatterns: Set<RiskGate.DangerousShellPattern>
        /// The first matching command line reported by `RiskGate`, if any.
        public var matchedCommand: String?
        /// True when the line just became dangerous or matched a pattern not covered by the last approval.
        public var becameDangerousOrNewPattern: Bool
        /// True when a paste (including multi-line `set` or long `type`) must prompt before sending.
        public var shouldAskOnPaste: Bool
        /// True when any logical line in this evaluation carries detected shell risk (sticky across truncation).
        public var hasDetectedRisk: Bool
        /// True when an embedded newline would execute an uncertain or truncated line with a suspicious command word/flag.
        public var hasUncertainReturnRisk: Bool
        /// Full logical line before truncation when the line is certain; `nil` when uncertain or backspaced.
        public var certainFullText: String?

        /// True when appending outside a terminal must prompt right now (Rule 1).
        public var shouldAskOnAppend: Bool { becameDangerousOrNewPattern }
        /// True when `ConsentAnswer` must forbid approving the confirmation card with Return.
        public var disallowsReturnApproval: Bool {
            hasDetectedRisk || hasUncertainReturnRisk || becameDangerousOrNewPattern
        }
    }

    /// Candidate text versions kept for evaluation (1 entry when certain; branched on Backspace with
    /// index 0 always holding the fully-deleted version; at most 2 fragments when uncertain). Always non-empty.
    private var candidates: [String] = [""]
    /// Contiguous text typed since the last uncertain edit, so typing `rm ` in pieces after ⌃A still
    /// composes as one prefix before the earlier text. Bounded to at most 2 entries (`[shortest, longest]`).
    private var recentUncertain: [String] = [""]

    public private(set) var isUncertain = false
    public private(set) var wasBackspaced = false
    /// Set by `taskEnded()` so terminals keep reporting the line as unknown until the next Return.
    public private(set) var unknownSinceTaskEnd = false
    public private(set) var hasContent = false
    public private(set) var wasTruncated = false
    /// Part of the line came from a clipboard whose text may be a secret: it is judged like the rest, but the line is never shown.
    public private(set) var hidesText = false
    /// Sticky until a non-continuation Return or `taskEnded()`, even after edits or 2000-char truncation.
    public private(set) var hasDetectedRisk = false
    public private(set) var detectedPatterns: Set<RiskGate.DangerousShellPattern> = []
    public private(set) var approvedPatterns: Set<RiskGate.DangerousShellPattern> = []
    public private(set) var hasBeenApproved = false
    public private(set) var changedSinceApproval = false
    public private(set) var hasSuspiciousFragment = false

    public init() {}

    /// True only when Hyperglide knows the exact sequence of characters it entered on this line.
    public var isCertain: Bool {
        !isUncertain && !wasBackspaced && !unknownSinceTaskEnd
    }

    /// What may be shown on a consent card as the text Hyperglide typed, or `nil` when uncertain,
    /// backspaced, unknown after task end, empty, or partly from a clipboard that may hold a secret.
    public var certainDisplayText: String? {
        guard isCertain, !hidesText, hasContent, let text = candidates.first, !text.isEmpty else { return nil }
        return wasTruncated ? "… " + text : text
    }

    /// True when pressing Return outside a terminal must prompt the user (Rule 2, uncertain-line rule,
    /// and truncated-line rule). A yes covers the line as it was shown: `rm -rf \` approved says nothing of the
    /// `~/Documents` typed after its Return, so any change asks again.
    public var shouldAskOnReturn: Bool {
        if hasDetectedRisk {
            return !hasBeenApproved || changedSinceApproval || isUncertain
        }
        return (isUncertain || wasTruncated) && hasSuspiciousFragment
    }

    /// True when a Return confirmation on this line must never be approved by pressing Return.
    public var disallowsReturnApprovalOnReturn: Bool {
        hasDetectedRisk || ((isUncertain || wasTruncated) && hasSuspiciousFragment)
    }

    // MARK: - Prospective evaluation (before posting events)

    /// Evaluates appending `text` (plain typed characters, key character, or Tab). Multi-line strings
    /// are routed through `previewPaste(_:replaces:)` so embedded newlines are handled consistently.
    public func previewAppend(_ text: String) -> Evaluation {
        guard !text.isEmpty else {
            return Evaluation(
                nextLine: self,
                matchedPatterns: [],
                matchedCommand: nil,
                becameDangerousOrNewPattern: false,
                shouldAskOnPaste: false,
                hasDetectedRisk: hasDetectedRisk,
                hasUncertainReturnRisk: false,
                certainFullText: certainDisplayText
            )
        }
        if text.contains(where: Self.isLineBreak) {
            return previewPaste(text, replaces: false)
        }
        return evaluateSingleLineAppend(text)
    }

    /// Evaluates pasting `text` onto the current line, or replacing the line (`replaces: true`, for `set`).
    /// Embedded newlines act as Return (respecting shell continuations `\`, `|`, `&&`, `||`, open quotes).
    public func previewPaste(_ text: String, replaces: Bool = false) -> Evaluation {
        var current = replaces ? TypedLine() : self
        guard !text.isEmpty else {
            return Evaluation(
                nextLine: current,
                matchedPatterns: [],
                matchedCommand: nil,
                becameDangerousOrNewPattern: false,
                shouldAskOnPaste: false,
                hasDetectedRisk: current.hasDetectedRisk,
                hasUncertainReturnRisk: false,
                certainFullText: current.certainDisplayText
            )
        }

        if !text.contains(where: Self.isLineBreak) {
            var eval = current.evaluateSingleLineAppend(text)
            eval.shouldAskOnPaste = eval.becameDangerousOrNewPattern
            return eval
        }

        let segments = Self.splitLines(text)
        let originalApproved = current.approvedPatterns
        let originalWasApproved = current.hasBeenApproved
        var allMatched: Set<RiskGate.DangerousShellPattern> = []
        var firstCommand: String?
        var anyBecameDangerousOrNew = false
        var anyReturnPrompt = false
        var anyDetectedRisk = current.hasDetectedRisk
        var anyUncertainReturnRisk = false

        // Also scan raw pasted text so multi-line constructs like `curl a |\nsh` are never missed.
        if let rawMatch = RiskGate.dangerousShellMatch(text) {
            allMatched.formUnion(rawMatch.patterns)
            firstCommand = rawMatch.command
            anyDetectedRisk = true
            if !originalWasApproved || !rawMatch.patterns.isSubset(of: originalApproved) {
                anyBecameDangerousOrNew = true
            }
        }

        for (index, segment) in segments.enumerated() {
            if !segment.isEmpty {
                let step = current.evaluateSingleLineAppend(segment)
                allMatched.formUnion(step.matchedPatterns)
                if firstCommand == nil { firstCommand = step.matchedCommand }
                if step.becameDangerousOrNewPattern { anyBecameDangerousOrNew = true }
                if step.hasDetectedRisk { anyDetectedRisk = true }
                current = step.nextLine
            }
            let hasFollowingNewline = index + 1 < segments.count
            if hasFollowingNewline {
                if current.shouldAskOnReturn {
                    anyReturnPrompt = true
                    if (current.isUncertain || current.wasTruncated) && current.hasSuspiciousFragment {
                        anyUncertainReturnRisk = true
                    }
                }
                if current.hasDetectedRisk { anyDetectedRisk = true }
                _ = current.applyReturn()
            }
        }

        let certainFull: String?
        if isCertain, replaces || !hidesText {
            if replaces {
                certainFull = text
            } else {
                let prefix = candidates.first ?? ""
                let combined = prefix + text
                certainFull = wasTruncated ? "… " + combined : combined
            }
        } else {
            certainFull = nil
        }

        return Evaluation(
            nextLine: current,
            matchedPatterns: allMatched,
            matchedCommand: firstCommand,
            becameDangerousOrNewPattern: anyBecameDangerousOrNew,
            shouldAskOnPaste: anyBecameDangerousOrNew || anyReturnPrompt,
            hasDetectedRisk: anyDetectedRisk || current.hasDetectedRisk,
            hasUncertainReturnRisk: anyUncertainReturnRisk,
            certainFullText: certainFull
        )
    }

    /// Evaluates pressing Backspace `count` times, always keeping the fully-deleted version and the
    /// un-deleted version. Exceeding the candidate cap marks the line uncertain while retaining both extremes.
    public func previewBackspace(count: Int = 1) -> Evaluation {
        guard count > 0 else {
            return Evaluation(
                nextLine: self,
                matchedPatterns: [],
                matchedCommand: nil,
                becameDangerousOrNewPattern: false,
                shouldAskOnPaste: false,
                hasDetectedRisk: hasDetectedRisk,
                hasUncertainReturnRisk: false,
                certainFullText: certainDisplayText
            )
        }
        var next = self
        if next.hasBeenApproved { next.changedSinceApproval = true }
        guard next.hasContent else {
            next.markUncertain()
            return Evaluation(
                nextLine: next,
                matchedPatterns: [],
                matchedCommand: nil,
                becameDangerousOrNewPattern: false,
                shouldAskOnPaste: false,
                hasDetectedRisk: next.hasDetectedRisk,
                hasUncertainReturnRisk: false,
                certainFullText: nil
            )
        }

        next.wasBackspaced = true
        let toEvaluate: [String]
        if next.isUncertain {
            let nonEmptyRecent = next.recentUncertain.filter { !$0.isEmpty }
            if !nonEmptyRecent.isEmpty {
                let minRecentLen = nonEmptyRecent.map(\.count).min() ?? 0
                next.recentUncertain = Self.branchedBackspace(next.recentUncertain, count: count, limit: Self.maxUncertainCandidates)
                if count > minRecentLen {
                    let remainder = count - minRecentLen
                    next.candidates = Self.branchedBackspace(next.candidates, count: remainder, limit: Self.maxUncertainCandidates)
                }
            } else {
                next.candidates = Self.branchedBackspace(next.candidates, count: count, limit: Self.maxUncertainCandidates)
            }
            toEvaluate = Self.boundedUncertainEvaluations(oldList: next.candidates, newList: next.recentUncertain)
        } else {
            // However many are pressed, the version with all of them deleted and the one with none stay: fixing a typo
            // doesn't make the line uncertain.
            next.candidates = Self.branchedBackspace(next.candidates, count: count, limit: Self.maxCandidates)
            toEvaluate = next.candidates
        }

        var matched: Set<RiskGate.DangerousShellPattern> = []
        var firstCommand: String?
        for candidate in toEvaluate {
            if let match = RiskGate.dangerousShellMatch(candidate) {
                matched.formUnion(match.patterns)
                if firstCommand == nil { firstCommand = match.command }
            }
            if !next.hasSuspiciousFragment, Self.containsSuspiciousFragment(candidate) {
                next.hasSuspiciousFragment = true
            }
        }

        let became: Bool
        if !matched.isEmpty {
            next.hasDetectedRisk = true
            next.detectedPatterns.formUnion(matched)
            became = !next.hasBeenApproved || !matched.isSubset(of: next.approvedPatterns)
        } else {
            became = false
        }

        return Evaluation(
            nextLine: next,
            matchedPatterns: matched,
            matchedCommand: firstCommand,
            becameDangerousOrNewPattern: became,
            shouldAskOnPaste: became,
            hasDetectedRisk: next.hasDetectedRisk,
            hasUncertainReturnRisk: false,
            certainFullText: nil
        )
    }

    // MARK: - Mutating state transitions

    /// Records that the user approved the current line (and its matched patterns).
    public mutating func markApproved(patterns: Set<RiskGate.DangerousShellPattern>? = nil) {
        hasBeenApproved = true
        changedSinceApproval = false
        approvedPatterns.formUnion(patterns ?? detectedPatterns)
    }

    /// The yes doesn't count anymore; the text and the risk found in it stay.
    public mutating func revokeApproval() {
        hasBeenApproved = false
        changedSinceApproval = false
        approvedPatterns = []
    }

    /// Marks the line uncertain (after arrows, selection, editing shortcuts, clicks, pause, unknown key,
    /// instant command, or mid-typing interruption) while keeping remembered text and risk for safety checks.
    public mutating func markUncertain() {
        if hasBeenApproved { changedSinceApproval = true }
        if isUncertain {
            let nonEmptyRecent = recentUncertain.filter { !$0.isEmpty }
            if !nonEmptyRecent.isEmpty {
                let composed = Self.boundedUncertainEvaluations(oldList: candidates, newList: nonEmptyRecent)
                candidates = Self.compactExtremes(composed.map { truncate($0) }, limit: Self.maxUncertainCandidates)
                recentUncertain = [""]
            } else {
                candidates = Self.compactExtremes(candidates, limit: Self.maxUncertainCandidates)
            }
        } else {
            isUncertain = true
            candidates = Self.compactExtremes(candidates, limit: Self.maxUncertainCandidates)
            recentUncertain = [""]
        }
    }

    /// Marks the line uncertain because typing `text` started dispatching and may stop partway through.
    /// Keeps both the previous text and `old + text` as uncertain fragments (never displayed as certain)
    /// so even a split command like interrupted `su` + `do ls` is caught.
    public mutating func markInterrupted(whileTyping text: String) {
        if !text.isEmpty {
            hasContent = true
            if Self.containsSuspiciousFragment(text) {
                hasSuspiciousFragment = true
            }
            let base = candidates.first ?? ""
            let withText = truncate(base + text)
            let combined = Self.compactExtremes([base, withText], limit: Self.maxUncertainCandidates)
            candidates = combined
        }
        markUncertain()
    }

    /// The line got text that may be a secret (a single word from the clipboard): judge it, never show it.
    public mutating func hideText() { hidesText = true }

    /// Records a paste of text that isn't kept at all (it looks like a secret, or a password manager marked it): the line is
    /// uncertain from here on, with any risk found while the paste was judged.
    public mutating func noteHiddenPaste(hadSuspiciousFragment: Bool,
                                         matchedPatterns: Set<RiskGate.DangerousShellPattern>,
                                         hasDetectedRisk: Bool,
                                         approved: Bool) {
        hasContent = true
        if hadSuspiciousFragment {
            hasSuspiciousFragment = true
        }
        if hasDetectedRisk || !matchedPatterns.isEmpty {
            self.hasDetectedRisk = true
            detectedPatterns.formUnion(matchedPatterns)
        }
        markUncertain()
        if approved {
            markApproved(patterns: matchedPatterns)
        }
    }

    /// Applies Return (or keypad Enter, Return with modifiers, ⌃J, ⌃M, ⌃O).
    /// Joins the line when it ends with `\`, `|`, `&&`, `||`, or an unclosed quote (`"` or `'`);
    /// otherwise clears the line and returns `false`.
    @discardableResult
    public mutating func applyReturn() -> Bool {
        if isUncertain {
            let hasRecent = recentUncertain.contains { !$0.isEmpty }
            let source = hasRecent ? recentUncertain : candidates
            let continued = source.compactMap { Self.continuationJoin($0) }
            if !continued.isEmpty {
                let truncated = Self.compactExtremes(continued.map { truncate($0) }, limit: Self.maxUncertainCandidates)
                if hasRecent {
                    recentUncertain = truncated
                } else {
                    candidates = truncated
                }
                if hasBeenApproved { changedSinceApproval = true }
                return true
            }
            self = TypedLine()
            return false
        }

        let continued = candidates.compactMap { Self.continuationJoin($0) }
        if !continued.isEmpty {
            candidates = Self.deduplicated(continued.map { truncate($0) }, limit: Self.maxCandidates)
            if hasBeenApproved { changedSinceApproval = true }
            return true
        }
        self = TypedLine()
        return false
    }

    /// Called when the task ends: drops all remembered text and risk, leaving the line marked unknown
    /// so a terminal will not claim certainty before the next Return.
    public mutating func taskEnded() {
        self = TypedLine()
        unknownSinceTaskEnd = true
    }

    // MARK: - Helpers

    private func evaluateSingleLineAppend(_ text: String) -> Evaluation {
        var next = self
        next.hasContent = true
        if next.hasBeenApproved { next.changedSinceApproval = true }
        if Self.containsSuspiciousFragment(text) {
            next.hasSuspiciousFragment = true
        }

        var matched: Set<RiskGate.DangerousShellPattern> = []
        var firstCommand: String?
        let certainFull: String?

        if next.isUncertain {
            let fullRecent = next.recentUncertain.map { $0 + text }
            let evaluated = Self.boundedUncertainEvaluations(oldList: next.candidates, newList: fullRecent)
            for item in evaluated {
                if let match = RiskGate.dangerousShellMatch(item) {
                    matched.formUnion(match.patterns)
                    if firstCommand == nil { firstCommand = match.command }
                }
                if !next.hasSuspiciousFragment, Self.containsSuspiciousFragment(item) {
                    next.hasSuspiciousFragment = true
                }
            }
            next.recentUncertain = Self.compactExtremes(fullRecent.map { next.truncate($0) }, limit: Self.maxUncertainCandidates)
            certainFull = nil
        } else {
            let fullCandidates = next.candidates.map { $0 + text }
            for full in fullCandidates {
                if let match = RiskGate.dangerousShellMatch(full) {
                    matched.formUnion(match.patterns)
                    if firstCommand == nil { firstCommand = match.command }
                }
                if !next.hasSuspiciousFragment, Self.containsSuspiciousFragment(full) {
                    next.hasSuspiciousFragment = true
                }
            }
            if next.isCertain, !next.hidesText, fullCandidates.count == 1 {
                certainFull = next.wasTruncated ? "… " + fullCandidates[0] : fullCandidates[0]
            } else {
                certainFull = nil
            }
            next.candidates = Self.deduplicated(fullCandidates.map { next.truncate($0) }, limit: Self.maxCandidates)
        }

        let became: Bool
        if !matched.isEmpty {
            next.hasDetectedRisk = true
            next.detectedPatterns.formUnion(matched)
            became = !next.hasBeenApproved || !matched.isSubset(of: next.approvedPatterns)
        } else {
            became = false
        }

        return Evaluation(
            nextLine: next,
            matchedPatterns: matched,
            matchedCommand: firstCommand,
            becameDangerousOrNewPattern: became,
            shouldAskOnPaste: became,
            hasDetectedRisk: next.hasDetectedRisk,
            hasUncertainReturnRisk: false,
            certainFullText: certainFull
        )
    }

    private mutating func truncate(_ text: String) -> String {
        guard text.count > Self.maxLength else { return text }
        wasTruncated = true
        return String(text.suffix(Self.maxLength))
    }

    /// Bounded, deduplicated compositions checked when the cursor position is uncertain (at most
    /// `maxUncertainEvaluations` strings so worst-case evaluation stays well under 20 ms).
    private static func boundedUncertainEvaluations(oldList: [String], newList: [String]) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        out.reserveCapacity(maxUncertainEvaluations)
        func add(_ s: String) {
            guard !s.isEmpty, out.count < maxUncertainEvaluations, seen.insert(s).inserted else { return }
            out.append(s)
        }
        // Primary pair first (index 0 is always the fully-deleted / primary version).
        for old in oldList {
            for new in newList {
                if old.isEmpty {
                    add(new)
                } else if new.isEmpty {
                    add(old)
                } else {
                    add(old + new)
                    add(old + " " + new)
                    add(new + " " + old)
                    add(new + old)
                }
                if out.count >= maxUncertainEvaluations { return out }
            }
        }
        for new in newList {
            add(new)
            if out.count >= maxUncertainEvaluations { break }
        }
        return out
    }

    /// Always keeps the fully-deleted version at index 0 and the un-deleted longest version at index 1.
    /// Reports `overflowed == true` when more than `limit` distinct candidates were generated.
    private static func branchedBackspace(_ list: [String], count: Int, limit: Int) -> [String] {
        let shortest = list.min(by: { $0.count < $1.count }) ?? ""
        let longest = list.max(by: { $0.count < $1.count }) ?? ""
        let fullyDeleted = String(shortest.dropLast(min(count, shortest.count)))

        var seen = Set<String>()
        var unique: [String] = []
        func insert(_ s: String) {
            if seen.insert(s).inserted { unique.append(s) }
        }
        // Index 0: fully deleted; index 1: un-deleted. Never dropped by cap.
        insert(fullyDeleted)
        insert(longest)
        // Prefer shorter/newer deletions next.
        for item in list {
            let maxDrop = min(count, item.count)
            if maxDrop > 0 {
                insert(String(item.dropLast(maxDrop)))
                if maxDrop > 1 {
                    let lower = max(1, maxDrop - limit)
                    for k in stride(from: maxDrop - 1, through: lower, by: -1) {
                        insert(String(item.dropLast(k)))
                    }
                }
            }
            insert(item)
        }
        return unique.isEmpty ? [""] : Array(unique.prefix(limit))
    }

    /// Compacts a candidate list to at most `limit` items, always preserving shortest (index 0) and longest.
    private static func compactExtremes(_ items: [String], limit: Int) -> [String] {
        guard !items.isEmpty else { return [""] }
        let unique = deduplicated(items, limit: items.count)
        guard unique.count > limit else { return unique }
        let shortest = unique.min(by: { $0.count < $1.count }) ?? unique[0]
        let longest = unique.max(by: { $0.count < $1.count }) ?? unique[0]
        var result = [shortest]
        if longest != shortest && result.count < limit { result.append(longest) }
        for item in unique where result.count < limit && !result.contains(item) {
            result.append(item)
        }
        return result
    }

    private static func deduplicated(_ items: [String], limit: Int) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        out.reserveCapacity(min(items.count, limit))
        for item in items where seen.insert(item).inserted {
            out.append(item)
            if out.count >= limit { break }
        }
        return out.isEmpty ? [""] : out
    }

    private static func isLineBreak(_ ch: Character) -> Bool {
        ch == "\n" || ch == "\r" || ch == "\r\n"
    }

    /// Splits `text` on `\r\n`, `\n`, and `\r`, preserving a trailing empty element when `text` ends with a break.
    private static func splitLines(_ text: String) -> [String] {
        var result: [String] = []
        var current = ""
        for ch in text {
            if isLineBreak(ch) {
                result.append(current)
                current = ""
            } else {
                current.append(ch)
            }
        }
        result.append(current)
        return result
    }

    // MARK: - Shell continuations

    /// Returns the joined prefix if `text` ends with an odd `\`, `|`, `||`, `&&`, or an unclosed quote;
    /// `nil` if Return finishes the line. Avoids false continuations on Markdown tables (`| col |`),
    /// triple-quoted docstrings (`"""`), inch marks (`27"`), decades (`'90`), and apostrophes (`Don't`).
    static func continuationJoin(_ text: String) -> String? {
        guard !text.isEmpty else { return nil }
        // 1. Odd number of trailing backslashes joins without inserting a space (matches shell & RiskGate).
        var backslashes = 0
        for ch in text.reversed() {
            if ch == "\\" { backslashes += 1 } else { break }
        }
        if backslashes % 2 == 1 {
            return String(text.dropLast())
        }
        // 2. Trailing `|`, `||`, or `&&` (ignoring trailing spaces/tabs).
        //    Skip Markdown table rows whose first non-space character is `|`.
        var trimmedStart = text.startIndex
        while trimmedStart < text.endIndex, text[trimmedStart] == " " || text[trimmedStart] == "\t" {
            trimmedStart = text.index(after: trimmedStart)
        }
        var trimmedEnd = text.endIndex
        while trimmedEnd > trimmedStart {
            let prev = text.index(before: trimmedEnd)
            let ch = text[prev]
            if ch == " " || ch == "\t" { trimmedEnd = prev } else { break }
        }
        let trimmed = text[trimmedStart..<trimmedEnd]
        if trimmed.hasSuffix("&&") || (trimmed.hasSuffix("|") && !trimmed.hasPrefix("|")) {
            return text + " "
        }
        // 3. Unclosed single or double quote (ignoring `"""`, `27"`, `'90`, and `Don't`).
        if hasOpenQuote(text) {
            return text + " "
        }
        return nil
    }

    /// True when `text` ends inside an unclosed `"` or `'` quote.
    /// Ignores Python `"""` docstrings, inch marks immediately after a digit (`27"`), apostrophes before
    /// a digit (`'90`), and word-internal apostrophes (`Don't`, `It's`).
    static func hasOpenQuote(_ text: String) -> Bool {
        let chars = Array(text)
        var inSingle = false
        var inDouble = false
        var escaped = false
        var i = 0
        while i < chars.count {
            let ch = chars[i]
            if inSingle {
                if ch == "'" { inSingle = false }
                i += 1
            } else if inDouble {
                if escaped {
                    escaped = false
                    i += 1
                } else if ch == "\\" {
                    escaped = true
                    i += 1
                } else if ch == "\"" {
                    inDouble = false
                    i += 1
                } else {
                    i += 1
                }
            } else {
                if escaped {
                    escaped = false
                    i += 1
                } else if ch == "\\" {
                    escaped = true
                    i += 1
                } else if ch == "\"" {
                    // Triple double quote (Python/Swift docstring) does not open a shell quote.
                    if i + 2 < chars.count, chars[i + 1] == "\"", chars[i + 2] == "\"" {
                        i += 3
                        continue
                    }
                    // Inch mark directly after a digit (`27"`) does not open a shell quote.
                    let prevIsDigit = i > 0 && chars[i - 1].isNumber
                    if !prevIsDigit {
                        inDouble = true
                    }
                    i += 1
                } else if ch == "'" {
                    let prevIsLetter = i > 0 && chars[i - 1].isLetter
                    let nextIsLetter = i + 1 < chars.count && chars[i + 1].isLetter
                    let nextIsDigit = i + 1 < chars.count && chars[i + 1].isNumber
                    if !(prevIsLetter && nextIsLetter) && !nextIsDigit {
                        inSingle = true
                    }
                    i += 1
                } else {
                    i += 1
                }
            }
        }
        return inSingle || inDouble
    }

    // MARK: - Suspicious fragments (uncertain-line & truncated-line Return rule)

    private static let suspiciousCommands: Set<String> = [
        "rm", "sudo", "dd", "mkfs", "diskutil", "chmod", "chown", "curl", "wget", "osascript",
    ]

    private static let suspiciousLongFlags: Set<String> = [
        "--recursive", "--force", "--delete", "-delete",
    ]

    /// Option letters accepted by `rm` on macOS/POSIX (`-d -f -i -I -P -R -r -v -W -x`).
    private static let rmOptionLetters: Set<Character> = Set("dfiIPRrvWx")

    /// True when `text` contains any suspicious command word (`rm`, `sudo`, `dd`, `mkfs*`, `diskutil`,
    /// `chmod`, `chown`, `curl`, `wget`, `osascript`) or an `rm`-style option (`-rf`, `-R`, `-f`,
    /// `--recursive`, `--force`, `-delete`) as a standalone token. Non-ASCII letters are part of words
    /// so `Łódź-Fabryczna` and `-ryanair` do not match.
    public static func containsSuspiciousFragment(_ text: String) -> Bool {
        let chars = Array(text)
        let n = chars.count
        var i = 0
        while i < n {
            let ch = chars[i]
            // 1. Standalone option starting with `-` at start of line or after whitespace / shell quote/separator.
            if ch == "-" {
                let boundaryBefore = i == 0 || chars[i - 1].isWhitespace || "\"'`(;|&".contains(chars[i - 1])
                if boundaryBefore {
                    var j = i + 1
                    while j < n && (isWordChar(chars[j]) || chars[j] == "-") { j += 1 }
                    let boundaryAfter = j == n || !isWordChar(chars[j])
                    if boundaryAfter, j > i + 1 {
                        let token = String(chars[i..<j])
                        if suspiciousLongFlags.contains(token) { return true }
                        // Short `rm` flag: `-` followed only by `rm` option letters and containing r, R, or f.
                        if chars[i + 1] != "-", j - i <= 11 {
                            var allRmFlags = true
                            var hasRF = false
                            for k in (i + 1)..<j {
                                let c = chars[k]
                                if !rmOptionLetters.contains(c) { allRmFlags = false; break }
                                if c == "r" || c == "R" || c == "f" { hasRF = true }
                            }
                            if allRmFlags && hasRF { return true }
                        }
                    }
                    i = j
                    continue
                }
            }
            // 2. Whole command word (letters including non-ASCII, digits, `_`; `/` and `\` act as separators
            //    so `/bin/rm`, `\rm`, and `/sbin/mkfs.apfs` match without matching `farm`, `add`, or `pseudo`).
            if isWordChar(ch) {
                var j = i + 1
                while j < n && isWordChar(chars[j]) { j += 1 }
                let len = j - i
                if len >= 2 && len <= 16 {
                    let word = String(chars[i..<j]).lowercased()
                    if suspiciousCommands.contains(word) || word.hasPrefix("mkfs") {
                        return true
                    }
                }
                i = j
                continue
            }
            i += 1
        }
        return false
    }

    private static func isWordChar(_ ch: Character) -> Bool {
        ch.isLetter || ch.isNumber || ch == "_"
    }
}
