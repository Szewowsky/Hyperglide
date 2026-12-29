import Foundation

/// A verified skill revision eligible to appear in the command bar's local `/` list and be opened via voice or slash.
/// Only integrity-verified snapshots may be converted into this type.
public struct SkillSlashCandidate: Identifiable, Equatable, Sendable {
    public var id: String { name }
    public let name: String
    public let description: String
    public let revision: Int
    public let combinedDigest: String

    public init(name: String, description: String, revision: Int, combinedDigest: String) {
        self.name = name
        self.description = description
        self.revision = revision
        self.combinedDigest = combinedDigest
    }

    public func matchesFilter(_ query: String) -> Bool {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        return name.localizedStandardContains(trimmed)
            || description.localizedStandardContains(trimmed)
            || ("/" + name).localizedStandardContains(trimmed)
    }

    public func isSameRevision(as other: SkillSlashCandidate) -> Bool {
        name == other.name && revision == other.revision && combinedDigest == other.combinedDigest
    }
}

/// Why an explicit slash or voice skill command did not open the private review.
public enum SkillInvocationRefusal: Equatable, Sendable {
    case path
    case shelfReference
    case questionNotAllowed
    case unknown(String)
    case ambiguous([SkillSlashCandidate])
    case aliasNotAllowed
    case unavailable
    case busy
    case changed
    case tooLong(bytes: Int, limit: Int)
}

/// Outcome of resolving raw user input against verified skills before alias expansion or model submission.
public enum SkillInvocationResolution: Equatable, Sendable {
    /// Ordinary input: not a slash skill command and not an explicit voice skill command.
    case notSkillCommand
    /// Exact verified skill revision selected, with trailing arguments kept verbatim as literal data.
    case selected(SkillSlashCandidate, args: String)
    /// Explicit skill invocation attempt that must neither launch nor reach the model.
    case refused(SkillInvocationRefusal)
}

/// Pure parser and local filter for `/` skill commands and explicit voice skill commands (Preview 11, spec v6 §3).
///
/// Rules:
/// - Evaluated on raw input BEFORE alias expansion (`CommandAlias`).
/// - Only exact verified skill names (or explicit selection from the local `/` list) launch.
/// - Never launches from a file path, Shelf entry reference, typo, ambiguous prefix/alias, question, or negation.
/// - Trailing arguments are preserved verbatim as literal data and checked against `SkillReviewRequest.maxBytes`.
public enum SkillInvocationParser {
    public enum Source: Equatable, Sendable {
        case slash
        case voice
    }

    public struct ExplicitCommand: Equatable, Sendable {
        public let source: Source
        public let rawTarget: String
        public let args: String
        public let hasExplicitSeparator: Bool
        public let isQuestion: Bool

        public init(
            source: Source,
            rawTarget: String,
            args: String,
            hasExplicitSeparator: Bool,
            isQuestion: Bool = false
        ) {
            self.source = source
            self.rawTarget = rawTarget
            self.args = args
            self.hasExplicitSeparator = hasExplicitSeparator
            self.isQuestion = isQuestion
        }
    }

    // MARK: - Slash input helpers

    /// True when input starts with `/` (used both for the local skill filter and immediate capture hiding).
    public static func isSlashInput(_ input: String) -> Bool {
        let trimmed = input.drop(while: { $0.isWhitespace })
        return trimmed.first == "/"
    }

    /// One split for filtering, Tab, row clicks and Return, including inline arguments after a colon.
    public static func slashTokenAndArgs(in input: String) -> (namePart: String, args: String)? {
        guard isSlashInput(input), let command = parseExplicitCommand(input) else { return nil }
        return (command.rawTarget, command.args)
    }

    /// Filters verified candidates locally for the `/` dropdown. Path-like inputs always yield an empty list.
    public static func filter(_ candidates: [SkillSlashCandidate], forInput input: String) -> [SkillSlashCandidate] {
        guard let parts = slashTokenAndArgs(in: input) else { return [] }
        // Support `/name:args` while filtering on the token before `:`.
        let nameToken = parts.namePart
        if looksLikePath(nameToken) { return [] }
        let sorted = candidates.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        guard !nameToken.isEmpty else { return sorted }
        let exact = sorted.filter { $0.name.lowercased() == nameToken.lowercased() }
        if exact.isEmpty && isShelfReference(nameToken) { return [] }
        let lower = nameToken.lowercased()
        let prefix = sorted.filter { $0.name.lowercased().hasPrefix(lower) }
        let prefixNames = Set(prefix.map(\.name))
        let nameContains = sorted.filter { !prefixNames.contains($0.name) && $0.name.lowercased().contains(lower) }
        let seen = prefixNames.union(nameContains.map(\.name))
        let descContains = sorted.filter { !seen.contains($0.name) && $0.matchesFilter(nameToken) }
        return prefix + nameContains + descContains
    }

    /// Replaces only the leading `/token` with `/<candidate.name> `, keeping any typed trailing arguments verbatim.
    public static func autocomplete(_ candidate: SkillSlashCandidate, in input: String) -> String {
        let leadingWhitespace = input.prefix(while: { $0.isWhitespace })
        guard let parts = slashTokenAndArgs(in: input) else {
            return "\(leadingWhitespace)/\(candidate.name) "
        }
        let prefix = "\(leadingWhitespace)/\(candidate.name) "
        if parts.args.isEmpty {
            return prefix
        }
        return prefix + parts.args
    }

    // MARK: - Explicit command parsing (before alias expansion)

    /// Parses raw input into an explicit slash or voice skill command, or `nil` for ordinary text/commands.
    /// Slices arguments directly from `rawInput` so colons (`https://a.pl`, `10:30`), multiple spaces,
    /// newlines, and trailing whitespace remain verbatim.
    public static func parseExplicitCommand(_ rawInput: String) -> ExplicitCommand? {
        guard let start = rawInput.firstIndex(where: { !$0.isWhitespace }) else { return nil }

        if rawInput[start] == "/" {
            let afterSlash = rawInput.index(after: start)
            let tokenEnd = rawInput[afterSlash...].firstIndex(where: { $0.isWhitespace || $0 == ":" }) ?? rawInput.endIndex
            let rawTarget = String(rawInput[afterSlash..<tokenEnd])
            if tokenEnd < rawInput.endIndex && rawInput[tokenEnd] == ":" {
                let afterColon = rawInput.index(after: tokenEnd)
                let argsStart = skipHorizontalWhitespace(in: rawInput, from: afterColon)
                let args = String(rawInput[argsStart...])
                return ExplicitCommand(source: .slash, rawTarget: rawTarget, args: args, hasExplicitSeparator: true)
            }
            if tokenEnd < rawInput.endIndex && rawInput[tokenEnd].isWhitespace {
                let argsStart = rawInput[tokenEnd].isNewline
                    ? tokenEnd
                    : skipHorizontalWhitespace(in: rawInput, from: tokenEnd)
                let args = String(rawInput[argsStart...])
                return ExplicitCommand(source: .slash, rawTarget: rawTarget, args: args, hasExplicitSeparator: true)
            }
            return ExplicitCommand(source: .slash, rawTarget: rawTarget, args: "", hasExplicitSeparator: false)
        }

        return parseExplicitVoice(rawInput, from: start)
    }

    /// Whether these words are for a skill at all. While skills can't be started here, "/Users/me/report.pdf summarize it" is an
    /// ordinary task about a file, as it was before there were any.
    public static func isSkillCommand(_ rawInput: String, startsSkills: Bool) -> Bool {
        guard let command = parseExplicitCommand(rawInput) else { return false }
        return startsSkills || command.source != .slash || !looksLikePath(command.rawTarget)
    }

    private static let voicePrefixPatterns: [String] = [
        // Punctuation can be attached to a word by speech recognition. A hyphenated word like "skill-creator" is not a command.
        #"^(?:(?:hej|ok|okay)[\s,.!:;…]+)?(?:hyperglide[\s,.!:;…]+)?(?:prosz[eę][\s,.!:;…]+)?(?:uruchom|odpal|w[łl][aą]cz|otw[oó]rz)[\s,]+skilla?(?!\w|-\w)[.!…;]*"#,
        #"^(?:(?:hey|ok|okay)[\s,.!:;…]+)?(?:hyperglide[\s,.!:;…]+)?(?:please[\s,.!:;…]+)?(?:run|launch|start|open)[\s,]+(?:the[\s,]+)?skill(?!\w|-\w)[.!…;]*"#,
    ]

    private static func parseExplicitVoice(_ rawInput: String, from start: String.Index) -> ExplicitCommand? {
        let slice = rawInput[start...]
        // Quoted strings are literal text, never skill invocations.
        if let first = slice.unicodeScalars.first, first.properties.isQuotationMark || first == "`" {
            return nil
        }
        // Negated phrases never launch skills.
        let prefixProbe = slice.prefix(24).lowercased()
        let negationStarts = ["nie ", "bez ", "anuluj ", "odwołaj ", "odwolaj ", "przestań ", "przestan ",
                              "nigdy ", "stop ", "don't ", "dont ", "do not ", "never ", "cancel ", "no ", "without "]
        if negationStarts.contains(where: { prefixProbe.hasPrefix($0) }) {
            return nil
        }

        var matchedRange: Range<String.Index>?
        for pattern in voicePrefixPatterns {
            if let range = rawInput.range(of: pattern, options: [.regularExpression, .caseInsensitive], range: start..<rawInput.endIndex) {
                matchedRange = range
                break
            }
        }
        guard let matchedRange else { return nil }

        let remainderStart = skipHorizontalWhitespace(in: rawInput, from: matchedRange.upperBound)
        if remainderStart == rawInput.endIndex || rawInput[remainderStart...].allSatisfy(\.isWhitespace) {
            return ExplicitCommand(source: .voice, rawTarget: "", args: "", hasExplicitSeparator: false)
        }
        let firstRemainder = rawInput[remainderStart]
        if firstRemainder == "?" || firstRemainder == "？" {
            let afterQ = rawInput.index(after: remainderStart)
            if afterQ == rawInput.endIndex || rawInput[afterQ...].allSatisfy(\.isWhitespace) {
                return ExplicitCommand(source: .voice, rawTarget: "", args: "", hasExplicitSeparator: false, isQuestion: true)
            }
        }
        // A single colon or comma right after "skill:" / "skill," separates prefix from target.
        let targetStart: String.Index
        if firstRemainder == ":" || firstRemainder == "," {
            targetStart = skipHorizontalWhitespace(in: rawInput, from: rawInput.index(after: remainderStart))
        } else {
            targetStart = remainderStart
        }
        if targetStart == rawInput.endIndex || rawInput[targetStart...].allSatisfy(\.isWhitespace) {
            return ExplicitCommand(source: .voice, rawTarget: "", args: "", hasExplicitSeparator: false)
        }
        // Keep the entire remainder verbatim from `rawInput` so colons (`https://a.pl`, `10:30`),
        // multiple spaces, and newlines are never split or glued back together.
        return ExplicitCommand(source: .voice, rawTarget: String(rawInput[targetStart...]), args: "", hasExplicitSeparator: false)
    }

    // MARK: - Path and Shelf guards

    /// True when `target` resembles a file/directory path rather than a skill identifier.
    /// Standard skill names only allow `[a-z0-9-]` (no `/`, `\`, `.`, `~`, `:`, `_`).
    public static func looksLikePath(_ target: String) -> Bool {
        let trimmed = target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let firstToken = trimmed.split(whereSeparator: { $0.isWhitespace }).first.map(String.init) ?? trimmed
        return tokenLooksLikePath(firstToken)
    }

    private static func tokenLooksLikePath(_ token: String) -> Bool {
        guard !token.isEmpty else { return false }
        if token.hasPrefix("/") || token.hasPrefix("~") || token.hasPrefix(".") {
            return true
        }
        if token.contains("/") || token.contains("\\") || token.contains(".") || token.contains("~") {
            return true
        }
        return false
    }

    /// True when `target` refers to a Shelf (Półka) entry instead of a verified skill name.
    /// Preserves hyphens inside tokens so valid skill names such as `note-taking` or `shelf-tools`
    /// are never misclassified as Shelf references.
    public static func isShelfReference(_ target: String) -> Bool {
        let trimmed = target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let sample = trimmed.prefix(200)
        let cleaned = stripTrailingSentencePunctuation(sample)
        let normalized = String(cleaned)
            .replacingOccurrences(of: "ł", with: "l")
            .replacingOccurrences(of: "Ł", with: "l")
            .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "pl_PL"))
            .lowercased()
        let words = normalized.split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "-" }).map(String.init)
        guard !words.isEmpty else { return false }
        let joined = words.joined(separator: " ")

        if words.count == 1 {
            let w = words[0]
            if w.allSatisfy(\.isNumber) { return true }
            if w.range(of: #"^a\d+$"#, options: .regularExpression) != nil { return true }
            if ["polka", "polki", "polce", "polke", "shelf", "wpis", "entry"].contains(w) { return true }
            return false
        }
        let shelfPrefixes = [
            "z polki", "na polce", "do polki", "polka ", "wpis ", "wpis a",
            "pierwszy wpis", "drugi wpis", "trzeci wpis", "ostatni wpis", "najnowszy wpis",
            "pierwszy tekst", "drugi tekst", "trzeci tekst", "ostatni tekst", "najnowszy tekst",
            "from shelf", "from the shelf", "on shelf", "on the shelf", "shelf ", "entry ",
            "first entry", "second entry", "third entry", "last entry", "latest entry",
            "first text", "last text", "latest text", "note ",
        ]
        if shelfPrefixes.contains(where: { joined == $0.trimmingCharacters(in: .whitespaces) || joined.hasPrefix($0) }) {
            return true
        }
        if joined.range(of: #"\b(?:z polki|from (?:the )?shelf)\b"#, options: .regularExpression) != nil {
            return true
        }
        return false
    }

    // MARK: - Resolution

    /// Resolves raw user input strictly against `candidates` (the verified skill list).
    /// When the user explicitly picked a row in the local `/` dropdown (by arrow key, Tab, or click),
    /// pass `selectedFromList`. Default highlight must NOT be passed as `selectedFromList`.
    public static func resolve(
        _ rawInput: String,
        candidates: [SkillSlashCandidate],
        selectedFromList: SkillSlashCandidate? = nil
    ) -> SkillInvocationResolution {
        guard let cmd = parseExplicitCommand(rawInput) else {
            return .notSkillCommand
        }

        if cmd.isQuestion {
            return .refused(.questionNotAllowed)
        }

        // Check path first for slash commands so `/Users/foo/SKILL.md` is always refused before any list selection.
        if cmd.source == .slash && looksLikePath(cmd.rawTarget) {
            return .refused(.path)
        }

        if cmd.rawTarget.isEmpty {
            if cmd.source == .slash, let selected = selectedFromList,
               let exact = candidates.first(where: { $0.isSameRevision(as: selected) }) {
                return finish(exact, args: cmd.args)
            }
            return .refused(.unknown(""))
        }

        switch cmd.source {
        case .slash:
            // Explicit selection from the local `/` dropdown wins over an exact match of another row
            // (e.g. typing `/foo`, pressing ↓ to highlight `/foo-bar`, then Enter).
            if let selected = selectedFromList,
               selected.matchesFilter(cmd.rawTarget),
               let verified = candidates.first(where: { $0.isSameRevision(as: selected) }) {
                return finish(verified, args: cmd.args)
            }
            let lower = cmd.rawTarget.lowercased()
            let exactMatches = candidates.filter { $0.name.lowercased() == lower }
            if exactMatches.count == 1 {
                return finish(exactMatches[0], args: cmd.args)
            }
            if exactMatches.count > 1 {
                return .refused(.ambiguous(exactMatches))
            }
            if isShelfReference(cmd.rawTarget) {
                return .refused(.shelfReference)
            }
            // Without explicit selection from the list, an ambiguous prefix or typo never launches.
            let prefixMatches = candidates.filter { $0.name.lowercased().hasPrefix(lower) }
            if prefixMatches.count > 1 {
                return .refused(.ambiguous(prefixMatches))
            }
            return .refused(.unknown(cmd.rawTarget))

        case .voice:
            return matchVoiceTarget(cmd.rawTarget, candidates: candidates)
        }
    }

    private struct VoiceToken {
        /// Full non-whitespace token span in the target string.
        let range: Range<String.Index>
        /// Token span with trailing sentence punctuation (`.`, `!`, `…`, `,`, `;`) stripped when non-empty.
        let cleanRange: Range<String.Index>
        /// Trailing delimiter end (including one optional `:` right after a clean name).
        let afterDelimiter: String.Index
        /// Substring end before an inline colon (e.g. `youtube-studio:foo` -> `youtube-studio`).
        let colonSplitEnd: String.Index?
    }

    private static func matchVoiceTarget(
        _ targetText: String,
        candidates: [SkillSlashCandidate]
    ) -> SkillInvocationResolution {
        guard let start = targetText.firstIndex(where: { !$0.isWhitespace }) else {
            return .refused(.unknown(""))
        }
        let slice = targetText[start...]

        // Pre-index candidates once in O(C) and bound token scanning to the longest candidate name,
        // keeping matching independent of argument length (no O(N^2) scanning on long text).
        var byName: [String: [SkillSlashCandidate]] = [:]
        var maxSkillTokens = 1
        for candidate in candidates {
            let key = candidate.name.lowercased()
            byName[key, default: []].append(candidate)
            let parts = key.split(separator: "-", omittingEmptySubsequences: false).count
            if parts > maxSkillTokens { maxSkillTokens = parts }
        }

        // Check a few leading tokens (at most maxSkillTokens + 1 to detect bare questions like "uruchom skill youtube studio?").
        let tokens = leadingVoiceTokens(in: targetText, from: start, limit: maxSkillTokens + 1)
        guard let firstToken = tokens.first else {
            return .refused(.unknown(""))
        }

        // Detect a bare question such as "uruchom skill X?" or "uruchom skill youtube studio?"
        // before attempting exact match, while still allowing "?" inside arguments ("uruchom skill X: Jak?").
        let trimmedEnd = targetText.lastIndex(where: { !$0.isWhitespace }).map { targetText.index(after: $0) } ?? start
        let lastSliceChar = targetText[targetText.index(before: trimmedEnd)]
        let endsWithQuestionMark = lastSliceChar == "?" || lastSliceChar == "？"
        let hasInlineColonInFirst = firstToken.colonSplitEnd != nil
        if endsWithQuestionMark, let last = tokens.last, last.range.upperBound == trimmedEnd {
            let name = voiceKey(in: targetText, tokens: tokens[...], lastEnd: targetText.index(before: trimmedEnd))
            if byName[name] != nil { return .refused(.questionNotAllowed) }
        }

        // Match longest leading token sequence against exact verified skill names.
        let searchableCount = min(tokens.count, maxSkillTokens)
        if searchableCount > 0 {
            for count in stride(from: searchableCount, through: 1, by: -1) {
                let last = tokens[count - 1]
                // 1) Try exact match with an inline colon on the final token (e.g. "youtube-studio:https://a.pl").
                if let colonEnd = last.colonSplitEnd {
                    let key = voiceKey(in: targetText, tokens: tokens[0..<count], lastEnd: colonEnd)
                    if let matches = byName[key] {
                        if matches.count > 1 { return .refused(.ambiguous(matches)) }
                        let argsStart = skipHorizontalWhitespace(in: targetText, from: targetText.index(after: colonEnd))
                        return finish(matches[0], args: String(targetText[argsStart...]))
                    }
                }
                // 2) Try exact match on clean tokens (trailing `.`, `!`, `…`, `,`, `;`, `:` stripped from boundary).
                let key = voiceKey(in: targetText, tokens: tokens[0..<count], lastEnd: last.cleanRange.upperBound)
                if let matches = byName[key] {
                    if matches.count > 1 { return .refused(.ambiguous(matches)) }
                    let argsStart = voiceArgsStart(in: targetText, after: last.afterDelimiter)
                    return finish(matches[0], args: String(targetText[argsStart...]))
                }
            }
        }

        // No verified skill matched a leading token. Refuse bare questions locally so they never hit the model.
        if endsWithQuestionMark && !hasInlineColonInFirst {
            return .refused(.questionNotAllowed)
        }

        // Path check on the cleaned leading token (trailing `.`, `!`, `…` on spoken names is NOT a path).
        let firstCheckEnd = firstToken.colonSplitEnd ?? firstToken.cleanRange.upperBound
        let cleanedFirst = String(targetText[firstToken.cleanRange.lowerBound..<firstCheckEnd])
        if tokenLooksLikePath(cleanedFirst) {
            return .refused(.path)
        }

        // Shelf reference check on a bounded leading phrase (before any colon separator).
        let shelfProbe: Substring
        if let colonIndex = slice.prefix(200).firstIndex(of: ":") {
            shelfProbe = slice[..<colonIndex]
        } else {
            shelfProbe = slice.prefix(200)
        }
        if isShelfReference(String(shelfProbe)) {
            return .refused(.shelfReference)
        }

        // Check ambiguous prefix on the bounded leading candidate key (never scanning long trailing args).
        let prefixProbeEnd = tokens[min(tokens.count, maxSkillTokens) - 1].cleanRange.upperBound
        let directKey = voiceKey(in: targetText, tokens: tokens[0..<min(tokens.count, maxSkillTokens)], lastEnd: prefixProbeEnd)
        if !directKey.isEmpty {
            let prefixMatches = candidates.filter { $0.name.lowercased().hasPrefix(directKey) }
            if prefixMatches.count > 1 {
                return .refused(.ambiguous(prefixMatches))
            }
        }
        return .refused(.unknown(cleanedFirst))
    }

    private static func finish(_ candidate: SkillSlashCandidate, args: String) -> SkillInvocationResolution {
        let bytes = args.utf8.count
        if bytes > SkillReviewRequest.maxBytes {
            return .refused(.tooLong(bytes: bytes, limit: SkillReviewRequest.maxBytes))
        }
        return .selected(candidate, args: args)
    }

    private static func voiceKey(in text: String, tokens: ArraySlice<VoiceToken>, lastEnd: String.Index) -> String {
        guard !tokens.isEmpty else { return "" }
        var parts: [String] = []
        parts.reserveCapacity(tokens.count)
        for (offset, token) in tokens.enumerated() {
            let end = (offset == tokens.count - 1) ? lastEnd : token.cleanRange.upperBound
            guard end > token.cleanRange.lowerBound else { return "" }
            parts.append(text[token.cleanRange.lowerBound..<end].lowercased())
        }
        return parts.joined(separator: "-")
    }

    private static func voiceArgsStart(in text: String, after delimiterEnd: String.Index) -> String.Index {
        guard delimiterEnd < text.endIndex else { return text.endIndex }
        if text[delimiterEnd].isNewline {
            return delimiterEnd
        }
        return skipHorizontalWhitespace(in: text, from: delimiterEnd)
    }

    private static func skipHorizontalWhitespace(in text: String, from index: String.Index) -> String.Index {
        var cursor = index
        while cursor < text.endIndex && text[cursor].isWhitespace && !text[cursor].isNewline {
            cursor = text.index(after: cursor)
        }
        return cursor
    }

    private static func isVoiceTrailingPunctuation(_ ch: Character) -> Bool {
        ch == "." || ch == "!" || ch == "…" || ch == "," || ch == ";"
    }

    private static func stripTrailingSentencePunctuation(_ text: Substring) -> Substring {
        var end = text.endIndex
        while end > text.startIndex && isVoiceTrailingPunctuation(text[text.index(before: end)]) {
            end = text.index(before: end)
        }
        return end > text.startIndex ? text[..<end] : text
    }

    private static func leadingVoiceTokens(in text: String, from start: String.Index, limit: Int) -> [VoiceToken] {
        guard limit > 0 else { return [] }
        var tokens: [VoiceToken] = []
        tokens.reserveCapacity(limit)
        var cursor = start
        while cursor < text.endIndex && tokens.count < limit {
            while cursor < text.endIndex && text[cursor].isWhitespace {
                cursor = text.index(after: cursor)
            }
            guard cursor < text.endIndex else { break }
            let tokenStart = cursor
            while cursor < text.endIndex && !text[cursor].isWhitespace {
                cursor = text.index(after: cursor)
            }
            let tokenEnd = cursor

            // Strip trailing `:`, `.`, `!`, `…`, `,`, `;` for spoken name matching while keeping delimiter end.
            var cleanEnd = tokenEnd
            var afterDelimiter = tokenEnd
            if cleanEnd > tokenStart && text[text.index(before: cleanEnd)] == ":" {
                cleanEnd = text.index(before: cleanEnd)
            }
            let stripped = stripTrailingSentencePunctuation(text[tokenStart..<cleanEnd])
            if stripped.endIndex > tokenStart {
                cleanEnd = stripped.endIndex
            } else {
                // Token consists solely of punctuation (e.g. `.` or `..`): keep it intact for path checks.
                cleanEnd = tokenEnd
                afterDelimiter = tokenEnd
            }

            let colonSplitEnd = text[tokenStart..<cleanEnd].firstIndex(of: ":")
            tokens.append(VoiceToken(
                range: tokenStart..<tokenEnd,
                cleanRange: tokenStart..<cleanEnd,
                afterDelimiter: afterDelimiter,
                colonSplitEnd: colonSplitEnd
            ))
            // Punctuation ends a spoken name. Later words are arguments, even if a longer skill exists.
            if cleanEnd != tokenEnd || colonSplitEnd != nil || (cursor < text.endIndex && text[cursor].isNewline) { break }
        }
        return tokens
    }
}
