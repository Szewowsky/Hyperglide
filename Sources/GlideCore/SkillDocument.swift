import CryptoKit
import Foundation

/// Limits enforced on every Agent Skills folder (spec v6 §3).
public enum SkillLimits {
    public static let maxFiles = 100
    public static let maxTotalBytes = 20 * 1024 * 1024 // 20 MiB
    public static let maxInstructionBytes = 256 * 1024 // 256 KiB
    public static let maxNameLength = 64
    public static let maxDescriptionLength = 1024
    public static let instructionFileName = "SKILL.md"
}

/// Validation errors for standard Agent Skills `SKILL.md` documents and folder entries.
public enum SkillDocumentError: Error, Equatable, Sendable {
    case emptyDocument
    case instructionTooLarge(bytes: Int, limit: Int)
    case invalidEncoding
    case missingFrontmatter
    case unclosedFrontmatter
    case malformedFrontmatterLine(lineNumber: Int)
    case unsupportedYAML(lineNumber: Int)
    case duplicateFrontmatterKey(String)
    case missingName
    case invalidName(String)
    case nameFolderMismatch(declared: String, folder: String)
    case missingDescription
    case descriptionTooLong(length: Int, limit: Int)
    case emptyBody
    case invalidRelativePath(String)
    case pathCollision(String, String)
    case tooManyFiles(count: Int, limit: Int)
    case folderTooLarge(bytes: Int, limit: Int)
}

/// A parsed frontmatter field preserving its raw YAML lines for review.
public struct SkillFrontmatterField: Equatable, Sendable {
    public let key: String
    public let rawValue: String
    public let rawBlock: String

    public init(key: String, rawValue: String, rawBlock: String) {
        self.key = key
        self.rawValue = rawValue
        self.rawBlock = rawBlock
    }
}

/// Parsed standard Agent Skills `SKILL.md` document.
/// Standard fields `name` and `description` are required; optional `license`, `compatibility`,
/// `metadata`, and `allowed-tools` are preserved without granting any runtime permissions.
public struct SkillDocument: Equatable, Sendable {
    public let name: String
    public let description: String
    public let license: String?
    public let compatibility: String?
    public let metadata: [String: String]
    public let allowedTools: String?
    public let rawFrontmatter: String
    public let frontmatterFields: [SkillFrontmatterField]
    public let body: String
    public let rawMarkdown: String

    /// Invisible, ignorable, control, or line/paragraph separator characters detected anywhere in `rawMarkdown`.
    public let invisibleCharacters: [SkillInvisibleCharacterFinding]
    /// HTML comment spans (`<!-- ... -->` or unclosed `<!--`) detected anywhere in `rawMarkdown`.
    public let htmlCommentCount: Int
    /// YAML comment spans (`# ...` outside quotes and block scalars) detected in frontmatter.
    public let yamlCommentCount: Int

    public var commentCount: Int {
        htmlCommentCount + yamlCommentCount
    }

    public var hasHiddenContent: Bool {
        !invisibleCharacters.isEmpty || htmlCommentCount > 0 || yamlCommentCount > 0
    }

    /// Standard author metadata field if declared.
    public var authorDisplay: String? {
        metadata["author"]?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
    }

    /// Renders `rawMarkdown` for review with invisible/control characters replaced by `[U+XXXX]`
    /// and HTML/YAML comments visibly tagged without hiding their text. Raw bytes stay untouched.
    public var reviewMarkdown: String {
        Self.markReviewSource(in: rawMarkdown)
    }

    /// Parses and validates a standard `SKILL.md` file from its raw bytes.
    public static func parse(data: Data, expectedFolderName: String? = nil) throws -> SkillDocument {
        guard !data.isEmpty else { throw SkillDocumentError.emptyDocument }
        if data.count > SkillLimits.maxInstructionBytes {
            throw SkillDocumentError.instructionTooLarge(bytes: data.count, limit: SkillLimits.maxInstructionBytes)
        }
        guard let text = String(data: data, encoding: .utf8) else {
            throw SkillDocumentError.invalidEncoding
        }
        return try parse(markdown: text, expectedFolderName: expectedFolderName)
    }

    /// Parses and validates a standard `SKILL.md` string.
    public static func parse(markdown: String, expectedFolderName: String? = nil) throws -> SkillDocument {
        let byteCount = markdown.utf8.count
        guard byteCount > 0 else { throw SkillDocumentError.emptyDocument }
        if byteCount > SkillLimits.maxInstructionBytes {
            throw SkillDocumentError.instructionTooLarge(bytes: byteCount, limit: SkillLimits.maxInstructionBytes)
        }

        // Handle optional UTF-8 BOM at offset 0 for parsing, while keeping it reported as invisible content.
        let parseSource = markdown.hasPrefix("\u{FEFF}") ? String(markdown.dropFirst()) : markdown
        let normalized = parseSource.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)

        guard let first = lines.first, first == "---" else {
            throw SkillDocumentError.missingFrontmatter
        }
        guard let closingIndex = lines.dropFirst().firstIndex(of: "---") else {
            throw SkillDocumentError.unclosedFrontmatter
        }

        let frontmatterLines = Array(lines[1..<closingIndex])
        // A YAML reader may end a comment or a block at these separators and see a different key.
        for (index, line) in frontmatterLines.enumerated() where line.unicodeScalars.contains(where: {
            $0 == "\u{85}" || $0 == "\u{2028}" || $0 == "\u{2029}"
        }) {
            throw SkillDocumentError.unsupportedYAML(lineNumber: index + 2)
        }
        let bodyLines = Array(lines[(closingIndex + 1)...])
        let rawFrontmatter = frontmatterLines.joined(separator: "\n")
        let body = bodyLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)

        let parsed = try parseFrontmatter(lines: frontmatterLines)
        guard let nameField = parsed.fields["name"] else {
            throw SkillDocumentError.missingName
        }
        let nameValue = nameField.rawValue
        if !parsed.wasQuoted.contains("name"), isNonStringYAMLLiteral(nameValue) {
            throw SkillDocumentError.invalidName(nameValue)
        }
        let name = nameValue
        try validateName(name)
        if let expectedFolderName, name != expectedFolderName {
            throw SkillDocumentError.nameFolderMismatch(declared: name, folder: expectedFolderName)
        }

        guard let descField = parsed.fields["description"] else {
            throw SkillDocumentError.missingDescription
        }
        let descValue = descField.rawValue
        if !parsed.wasQuoted.contains("description"), isNonStringYAMLLiteral(descValue) {
            throw SkillDocumentError.unsupportedYAML(lineNumber: parsed.lineNumbers["description"] ?? 1)
        }
        let description = descValue.trimmingCharacters(in: .whitespacesAndNewlines)
        try validateDescription(description)

        guard !body.isEmpty else {
            throw SkillDocumentError.emptyBody
        }

        let license = parsed.fields["license"]?.rawValue.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
        let compatibility = parsed.fields["compatibility"]?.rawValue.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
        let allowedTools = parsed.fields["allowed-tools"]?.rawValue.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty

        // A quoted YAML escape can decode to a control absent from the source bytes.
        let decoded = parsed.orderedFields.filter { $0.key != "metadata" }.map(\.rawValue)
            + parsed.orderedFields.map(\.key) + Array(parsed.metadata.keys) + Array(parsed.metadata.values)
        var hidden = detectInvisibleCharacters(in: markdown)
        let rawCodes = Set(hidden.map(\.codePoint))
        hidden += detectInvisibleCharacters(in: decoded.joined()).filter { !rawCodes.contains($0.codePoint) }
        return SkillDocument(
            name: name,
            description: description,
            license: license,
            compatibility: compatibility,
            metadata: parsed.metadata,
            allowedTools: allowedTools,
            rawFrontmatter: rawFrontmatter,
            frontmatterFields: parsed.orderedFields,
            body: body,
            rawMarkdown: markdown,
            invisibleCharacters: hidden,
            htmlCommentCount: countHTMLComments(in: markdown),
            yamlCommentCount: parsed.yamlCommentCount
        )
    }

    /// Builds a valid standard Agent Skills `SKILL.md` string from form inputs.
    /// Generated `name`, `description`, and optional scalar values are always double-quoted
    /// so values such as `123`, `true`, `null`, or strings with control characters stay strings.
    public static func buildMarkdown(
        name: String,
        description: String,
        instructions: String,
        license: String? = nil,
        compatibility: String? = nil,
        metadata: [(String, String)] = [],
        allowedTools: String? = nil
    ) throws -> String {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        try validateName(trimmedName)
        let trimmedDescription = description.trimmingCharacters(in: .whitespacesAndNewlines)
        try validateDescription(trimmedDescription)
        let trimmedBody = instructions.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedBody.isEmpty else { throw SkillDocumentError.emptyBody }

        var lines = [
            "---",
            "name: \(yamlDoubleQuoted(trimmedName))",
            "description: \(yamlDoubleQuoted(trimmedDescription))",
        ]
        if let license = license?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty {
            lines.append("license: \(yamlDoubleQuoted(license))")
        }
        if let compatibility = compatibility?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty {
            lines.append("compatibility: \(yamlDoubleQuoted(compatibility))")
        }
        if !metadata.isEmpty {
            lines.append("metadata:")
            for (k, v) in metadata {
                lines.append("  \(yamlDoubleQuoted(k)): \(yamlDoubleQuoted(v))")
            }
        }
        if let allowedTools = allowedTools?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty {
            lines.append("allowed-tools: \(yamlDoubleQuoted(allowedTools))")
        }
        lines.append("---")
        lines.append("")
        lines.append(trimmedBody)
        lines.append("")
        let markdown = lines.joined(separator: "\n")
        if markdown.utf8.count > SkillLimits.maxInstructionBytes {
            throw SkillDocumentError.instructionTooLarge(bytes: markdown.utf8.count, limit: SkillLimits.maxInstructionBytes)
        }
        return markdown
    }

    /// Standard Agent Skills name: 1-64 chars, only lowercase ASCII letters, digits, and single internal hyphens.
    public static func validateName(_ name: String) throws {
        guard !name.isEmpty, name.count <= SkillLimits.maxNameLength else {
            throw SkillDocumentError.invalidName(name)
        }
        guard !name.hasPrefix("-"), !name.hasSuffix("-"), !name.contains("--") else {
            throw SkillDocumentError.invalidName(name)
        }
        for scalar in name.unicodeScalars {
            let v = scalar.value
            let isLowerAlpha = (0x61...0x7A).contains(v)
            let isDigit = (0x30...0x39).contains(v)
            let isHyphen = v == 0x2D
            guard isLowerAlpha || isDigit || isHyphen else {
                throw SkillDocumentError.invalidName(name)
            }
        }
    }

    public static func validateDescription(_ description: String) throws {
        let trimmed = description.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw SkillDocumentError.missingDescription
        }
        guard trimmed.count <= SkillLimits.maxDescriptionLength else {
            throw SkillDocumentError.descriptionTooLong(length: trimmed.count, limit: SkillLimits.maxDescriptionLength)
        }
    }

    /// Checks whether two skill names collide (case-insensitive and Unicode NFC-normalized).
    public static func normalizedCollisionKey(_ name: String) -> String {
        name.precomposedStringWithCanonicalMapping.lowercased()
    }

    // MARK: - Invisible characters, HTML comments & YAML comments

    public static func isInvisibleOrControl(_ scalar: Unicode.Scalar) -> Bool {
        let v = scalar.value
        if v == 0x09 || v == 0x0A || v == 0x0D { return false } // tab, LF, CR
        if scalar.properties.isDefaultIgnorableCodePoint || (scalar.properties.generalCategory == .spaceSeparator && v != 0x20) { return true }
        switch scalar.properties.generalCategory {
        case .control, .format, .lineSeparator, .paragraphSeparator:
            return true
        default:
            break
        }
        switch v {
        case 0x2800, // Braille Pattern Blank
             0x115F, 0x1160, 0x3164, 0xFFA0, // Hangul / halfwidth fillers
             0x180B...0x180F, // Mongolian variation selectors & vowel separator
             0xFE00...0xFE0F, // Variation Selectors
             0xE0000...0xE007F, // Tags
             0xE0100...0xE01EF: // Variation Selectors Supplement
            return true
        default:
            return false
        }
    }

    public static func detectInvisibleCharacters(in text: String) -> [SkillInvisibleCharacterFinding] {
        var counts: [UInt32: Int] = [:]
        var order: [UInt32] = []
        for scalar in text.unicodeScalars where isInvisibleOrControl(scalar) {
            if counts[scalar.value] == nil { order.append(scalar.value) }
            counts[scalar.value, default: 0] += 1
        }
        return order.map { value in
            SkillInvisibleCharacterFinding(codePoint: value, count: counts[value] ?? 0)
        }
    }

    public static func markInvisibleCharacters(in text: String) -> String {
        var result = ""
        result.reserveCapacity(text.count)
        for scalar in text.unicodeScalars {
            if isInvisibleOrControl(scalar) {
                result += String(format: "[U+%04X]", scalar.value)
            } else {
                result.unicodeScalars.append(scalar)
            }
        }
        return result
    }

    public static func countHTMLComments(in text: String) -> Int {
        var count = 0
        var searchStart = text.startIndex
        while let openRange = text.range(of: "<!--", options: .literal, range: searchStart..<text.endIndex) {
            count += 1
            if let closeRange = text.range(of: "-->", options: .literal, range: openRange.upperBound..<text.endIndex) {
                searchStart = closeRange.upperBound
            } else {
                break
            }
        }
        return count
    }

    /// Marks invisible characters as `[U+XXXX]`, wraps HTML comments (`<!-- ... -->`) and
    /// tags YAML comments inside the frontmatter so reviewers always see hidden content verbatim.
    public static func markReviewSource(in markdown: String) -> String {
        let bomPrefix = markdown.hasPrefix("\u{FEFF}") ? "[U+FEFF]" : ""
        let stripped = markdown.hasPrefix("\u{FEFF}") ? String(markdown.dropFirst()) : markdown
        let normalized = stripped.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)

        var outputLines: [String] = []
        if let first = lines.first, first == "---",
           let closingIndex = lines.dropFirst().firstIndex(of: "---") {
            outputLines.append(first)
            var inBlockScalar = false
            for idx in 1..<closingIndex {
                let line = lines[idx]
                let trimmed = line.trimmingCharacters(in: yamlSpaces)
                if inBlockScalar {
                    if line.hasPrefix(" ") || line.hasPrefix("\t") || trimmed.isEmpty {
                        outputLines.append(line)
                        continue
                    } else {
                        inBlockScalar = false
                    }
                }
                if trimmed.hasPrefix("#") {
                    let indent = line.prefix(while: { $0 == " " || $0 == "\t" })
                    let comment = line.dropFirst(indent.count)
                    outputLines.append("\(indent)[YAML-COMMENT \(comment)]")
                } else {
                    let marked = markInlineYAMLComment(in: line)
                    outputLines.append(marked.text)
                    if marked.startsBlockScalar {
                        inBlockScalar = true
                    }
                }
            }
            outputLines.append(lines[closingIndex])
            for idx in (closingIndex + 1)..<lines.count {
                outputLines.append(lines[idx])
            }
        } else {
            outputLines = lines
        }

        let joined = outputLines.joined(separator: "\n")
        let withHTML = markHTMLComments(in: joined)
        return bomPrefix + markInvisibleCharacters(in: withHTML)
    }

    private static func markHTMLComments(in text: String) -> String {
        var result = ""
        var searchStart = text.startIndex
        while let openRange = text.range(of: "<!--", options: .literal, range: searchStart..<text.endIndex) {
            result += text[searchStart..<openRange.lowerBound]
            if let closeRange = text.range(of: "-->", options: .literal, range: openRange.upperBound..<text.endIndex) {
                result += "[HTML-COMMENT "
                result += text[openRange.lowerBound..<closeRange.upperBound]
                result += "]"
                searchStart = closeRange.upperBound
            } else {
                result += "[HTML-COMMENT "
                result += text[openRange.lowerBound..<text.endIndex]
                result += "]"
                searchStart = text.endIndex
                break
            }
        }
        result += text[searchStart..<text.endIndex]
        return result
    }

    private static func markInlineYAMLComment(in line: String) -> (text: String, startsBlockScalar: Bool) {
        let split = splitInlineYAMLComment(in: line)
        let codeTrimmed = split.code.trimmingCharacters(in: yamlSpaces)
        var startsBlock = false
        if let colon = codeTrimmed.firstIndex(of: ":") {
            let after = codeTrimmed[codeTrimmed.index(after: colon)...].trimmingCharacters(in: yamlSpaces)
            if after == "|" || after == "|-" || after == ">" || after == ">-" {
                startsBlock = true
            }
        }
        if let comment = split.comment {
            return ("\(split.code)[YAML-COMMENT \(comment)]", startsBlock)
        }
        return (line, startsBlock)
    }

    /// Splits a YAML line at the first unquoted `#` that begins a comment (start of line or preceded by space/tab).
    private static func splitInlineYAMLComment(in line: String) -> (code: String, comment: String?) {
        let scalars = line.unicodeScalars
        var quote: Unicode.Scalar?
        var escaped = false
        var tokenStart = true
        var inValue = false
        var separated = true
        var i = scalars.startIndex
        while i < scalars.endIndex {
            let ch = scalars[i]
            let next = scalars.index(after: i)
            if let delimiter = quote {
                if escaped {
                    escaped = false
                } else if delimiter == "\"", ch == "\\" {
                    escaped = true
                } else if ch == delimiter {
                    if delimiter == "'", next < scalars.endIndex, scalars[next] == "'" {
                        i = scalars.index(after: next)
                        continue
                    }
                    quote = nil
                }
            } else if separated, ch == "#" {
                return (String(scalars[..<i]), String(scalars[i...]))
            } else if !inValue, ch == ":" {
                inValue = true
                tokenStart = true
            } else if ch != " ", ch != "\t" {
                if tokenStart, ch == "'" || ch == "\"" { quote = ch }
                tokenStart = false
            }
            separated = ch == " " || ch == "\t"
            i = next
        }
        return (line, nil)
    }

    private static let yamlSpaces = CharacterSet(charactersIn: " \t")

    // MARK: - Strict YAML Frontmatter Parser

    private struct ParsedFrontmatter {
        var orderedFields: [SkillFrontmatterField] = []
        var fields: [String: SkillFrontmatterField] = [:]
        var metadata: [String: String] = [:]
        var wasQuoted: Set<String> = []
        var lineNumbers: [String: Int] = [:]
        var yamlCommentCount: Int = 0
    }

    private static func parseFrontmatter(lines: [String]) throws -> ParsedFrontmatter {
        var result = ParsedFrontmatter()
        var index = 0
        while index < lines.count {
            let lineNumber = index + 2
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: yamlSpaces)
            if trimmed.isEmpty {
                index += 1
                continue
            }
            if trimmed.hasPrefix("#") {
                result.yamlCommentCount += 1
                index += 1
                continue
            }
            if line.hasPrefix("\t") {
                throw SkillDocumentError.unsupportedYAML(lineNumber: lineNumber)
            }
            guard !line.hasPrefix(" ") else {
                throw SkillDocumentError.malformedFrontmatterLine(lineNumber: lineNumber)
            }
            if trimmed.hasPrefix("- ") || trimmed == "-" || trimmed.hasPrefix("? ") || trimmed == "?" || trimmed.hasPrefix("<<:") {
                throw SkillDocumentError.unsupportedYAML(lineNumber: lineNumber)
            }

            let split = splitInlineYAMLComment(in: line)
            guard let keySplit = try splitYAMLKeyValue(in: split.code, lineNumber: lineNumber) else {
                throw SkillDocumentError.malformedFrontmatterLine(lineNumber: lineNumber)
            }
            let key = keySplit.key
            let rest = keySplit.value

            if result.fields[key] != nil {
                throw SkillDocumentError.duplicateFrontmatterKey(key)
            }

            if isBlockScalarHeader(rest) {
                if split.comment != nil {
                    result.yamlCommentCount += 1
                }
                guard key != "name", key != "metadata", ["|", "|-", ">", ">-"].contains(rest) else {
                    throw SkillDocumentError.unsupportedYAML(lineNumber: lineNumber)
                }
                let folded = rest.hasPrefix(">")
                var blockLines = [line]
                var indentedLines: [String] = []
                var next = index + 1
                while next < lines.count {
                    let candidate = lines[next]
                    let candidateTrimmed = candidate.trimmingCharacters(in: yamlSpaces)
                    if candidate.hasPrefix(" ") || candidateTrimmed.isEmpty {
                        blockLines.append(candidate)
                        indentedLines.append(candidate)
                        next += 1
                    } else if candidate.hasPrefix("\t") {
                        throw SkillDocumentError.unsupportedYAML(lineNumber: next + 2)
                    } else {
                        break
                    }
                }
                while indentedLines.last?.trimmingCharacters(in: yamlSpaces).isEmpty == true {
                    indentedLines.removeLast()
                    blockLines.removeLast()
                }
                let stripped = stripCommonIndent(indentedLines)
                guard stripped.allSatisfy({ !$0.hasPrefix(" ") && !$0.hasPrefix("\t") }) else {
                    throw SkillDocumentError.unsupportedYAML(lineNumber: lineNumber)
                }
                var resolvedValue = ""
                for (offset, line) in stripped.enumerated() {
                    if offset > 0 {
                        if !folded || line.isEmpty { resolvedValue += "\n" }
                        else if !stripped[offset - 1].isEmpty { resolvedValue += " " }
                    }
                    resolvedValue += line
                }
                result.wasQuoted.insert(key)
                let field = SkillFrontmatterField(key: key, rawValue: resolvedValue, rawBlock: blockLines.joined(separator: "\n"))
                result.orderedFields.append(field)
                result.fields[key] = field
                result.lineNumbers[key] = lineNumber
                index = next
                continue
            }

            if split.comment != nil {
                result.yamlCommentCount += 1
            }

            // Gather indented continuation lines (if any).
            var blockLines = [line]
            var indentedLines: [String] = []
            var next = index + 1
            while next < lines.count {
                let candidate = lines[next]
                let candidateTrimmed = candidate.trimmingCharacters(in: yamlSpaces)
                if candidate.hasPrefix(" ") || candidateTrimmed.isEmpty {
                    blockLines.append(candidate)
                    indentedLines.append(candidate)
                    next += 1
                } else if candidate.hasPrefix("\t") {
                    throw SkillDocumentError.unsupportedYAML(lineNumber: next + 2)
                } else {
                    break
                }
            }
            while indentedLines.last?.trimmingCharacters(in: yamlSpaces).isEmpty == true {
                indentedLines.removeLast()
                blockLines.removeLast()
            }

            // Multi-line plain or quoted scalars are explicitly rejected instead of truncated.
            if !rest.isEmpty && !indentedLines.isEmpty {
                throw SkillDocumentError.unsupportedYAML(lineNumber: lineNumber)
            }

            let resolvedValue: String
            var isQuoted = false
            if rest.isEmpty && !indentedLines.isEmpty {
                if key == "metadata" {
                    let baseIndent = indentedLines
                        .first { !$0.trimmingCharacters(in: yamlSpaces).isEmpty }?
                        .prefix(while: { $0 == " " }).count ?? 0
                    var seenMetaKeys = Set<String>()
                    for (offset, subline) in indentedLines.enumerated() {
                        let subLineNumber = index + 3 + offset
                        let subTrimmed = subline.trimmingCharacters(in: yamlSpaces)
                        if subTrimmed.isEmpty { continue }
                        if subTrimmed.hasPrefix("#") {
                            result.yamlCommentCount += 1
                            continue
                        }
                        if subline.prefix(while: { $0 == " " }).count != baseIndent {
                            throw SkillDocumentError.unsupportedYAML(lineNumber: subLineNumber)
                        }
                        if subline.hasPrefix("\t") || subTrimmed.hasPrefix("- ") || subTrimmed == "-" {
                            throw SkillDocumentError.unsupportedYAML(lineNumber: subLineNumber)
                        }
                        let subSplit = splitInlineYAMLComment(in: subTrimmed)
                        if subSplit.comment != nil {
                            result.yamlCommentCount += 1
                        }
                        guard let metaKV = try splitYAMLKeyValue(in: subSplit.code, lineNumber: subLineNumber) else {
                            throw SkillDocumentError.malformedFrontmatterLine(lineNumber: subLineNumber)
                        }
                        if seenMetaKeys.contains(metaKV.key) {
                            throw SkillDocumentError.duplicateFrontmatterKey("metadata.\(metaKV.key)")
                        }
                        seenMetaKeys.insert(metaKV.key)
                        let metaVal = try parseYAMLScalar(metaKV.value, lineNumber: subLineNumber)
                        result.metadata[metaKV.key] = metaVal.value
                    }
                    resolvedValue = stripCommonIndent(indentedLines).joined(separator: "\n")
                } else {
                    // Reject nested maps or lists under scalar fields like `name`, `description`, etc.
                    throw SkillDocumentError.unsupportedYAML(lineNumber: lineNumber)
                }
            } else {
                let scalar = try parseYAMLScalar(rest, lineNumber: lineNumber)
                resolvedValue = scalar.value
                isQuoted = scalar.wasQuoted
            }

            let field = SkillFrontmatterField(key: key, rawValue: resolvedValue, rawBlock: blockLines.joined(separator: "\n"))
            result.orderedFields.append(field)
            result.fields[key] = field
            result.lineNumbers[key] = lineNumber
            if isQuoted { result.wasQuoted.insert(key) }
            index = next
        }
        return result
    }

    private static func isBlockScalarHeader(_ value: String) -> Bool {
        guard let first = value.first else { return false }
        return first == "|" || first == ">"
    }

    private static func splitYAMLKeyValue(in code: String, lineNumber: Int) throws -> (key: String, value: String)? {
        let trimmed = code.trimmingCharacters(in: yamlSpaces)
        guard !trimmed.isEmpty else { return nil }
        let key: String
        let afterColon: String
        if trimmed.hasPrefix("\"") || trimmed.hasPrefix("'") {
            let quote = trimmed.first!
            var idx = trimmed.index(after: trimmed.startIndex)
            var escaping = false
            var endQuote: String.Index?
            while idx < trimmed.endIndex {
                let ch = trimmed[idx]
                if quote == "\"" {
                    if escaping { escaping = false }
                    else if ch == "\\" { escaping = true }
                    else if ch == quote { endQuote = idx; break }
                } else {
                    if ch == quote {
                        let nextIdx = trimmed.index(after: idx)
                        if nextIdx < trimmed.endIndex && trimmed[nextIdx] == quote {
                            idx = nextIdx
                        } else {
                            endQuote = idx
                            break
                        }
                    }
                }
                idx = trimmed.index(after: idx)
            }
            guard let endQuote else {
                throw SkillDocumentError.malformedFrontmatterLine(lineNumber: lineNumber)
            }
            let keyToken = String(trimmed[...endQuote])
            let parsedKey = try parseYAMLScalar(keyToken, lineNumber: lineNumber)
            key = parsedKey.value
            let rest = trimmed[trimmed.index(after: endQuote)...].drop(while: { $0 == " " || $0 == "\t" })
            guard rest.first == ":" else {
                throw SkillDocumentError.malformedFrontmatterLine(lineNumber: lineNumber)
            }
            let after = rest.dropFirst()
            if !after.isEmpty && after.first != " " {
                throw SkillDocumentError.malformedFrontmatterLine(lineNumber: lineNumber)
            }
            afterColon = String(after)
        } else {
            guard let colon = trimmed.firstIndex(of: ":") else { return nil }
            let after = trimmed[trimmed.index(after: colon)...]
            if !after.isEmpty && after.first != " " {
                throw SkillDocumentError.malformedFrontmatterLine(lineNumber: lineNumber)
            }
            key = String(trimmed[..<colon]).trimmingCharacters(in: yamlSpaces)
            guard !key.isEmpty, key.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) ||
                (48...57).contains($0) || $0 == 45 || $0 == 95 }) else {
                throw SkillDocumentError.unsupportedYAML(lineNumber: lineNumber)
            }
            afterColon = String(after)
        }
        guard !key.isEmpty else { return nil }
        let value = afterColon.trimmingCharacters(in: yamlSpaces)
        return (key, value)
    }

    private static func parseYAMLScalar(_ raw: String, lineNumber: Int) throws -> (value: String, wasQuoted: Bool) {
        guard let first = raw.unicodeScalars.first else { return ("", false) }
        if first == "[" || first == "{" || first == "&" || first == "*" || first == "!" || first == "|" || first == ">" {
            throw SkillDocumentError.unsupportedYAML(lineNumber: lineNumber)
        }
        if first == "\"" {
            return (try parseDoubleQuotedYAML(raw, lineNumber: lineNumber), true)
        }
        if first == "'" {
            return (try parseSingleQuotedYAML(raw, lineNumber: lineNumber), true)
        }
        // Reject unquoted plain scalars containing mapping indicators or reserved leading chars.
        if ["@", "`", "%", "?", "]", "}", ","].contains(first) {
            throw SkillDocumentError.unsupportedYAML(lineNumber: lineNumber)
        }
        if raw.contains(": ") || raw.contains("\t") || raw.hasSuffix(":") {
            throw SkillDocumentError.unsupportedYAML(lineNumber: lineNumber)
        }
        if raw.hasPrefix("- ") || raw == "-" {
            throw SkillDocumentError.unsupportedYAML(lineNumber: lineNumber)
        }
        return (raw, false)
    }

    private static func parseDoubleQuotedYAML(_ raw: String, lineNumber: Int) throws -> String {
        let chars = Array(raw.unicodeScalars)
        var i = 1
        var out = ""
        var closed = false
        while i < chars.count {
            let ch = chars[i]
            if ch == "\"" {
                closed = true
                i += 1
                break
            } else if ch == "\\" {
                i += 1
                guard i < chars.count else {
                    throw SkillDocumentError.malformedFrontmatterLine(lineNumber: lineNumber)
                }
                let esc = chars[i]
                switch esc {
                case "0": out.append("\0")
                case "a": out.append("\u{0007}")
                case "b": out.append("\u{0008}")
                case "t", "\t": out.append("\t")
                case "n": out.append("\n")
                case "v": out.append("\u{000B}")
                case "f": out.append("\u{000C}")
                case "r": out.append("\r")
                case "e": out.append("\u{001B}")
                case " ": out.append(" ")
                case "\"": out.append("\"")
                case "/": out.append("/")
                case "\\": out.append("\\")
                case "x":
                    out.unicodeScalars.append(try parseHexScalar(chars: chars, start: &i, length: 2, lineNumber: lineNumber))
                case "u":
                    out.unicodeScalars.append(try parseHexScalar(chars: chars, start: &i, length: 4, lineNumber: lineNumber))
                case "U":
                    out.unicodeScalars.append(try parseHexScalar(chars: chars, start: &i, length: 8, lineNumber: lineNumber))
                default:
                    throw SkillDocumentError.malformedFrontmatterLine(lineNumber: lineNumber)
                }
            } else {
                out.unicodeScalars.append(ch)
            }
            i += 1
        }
        guard closed else {
            throw SkillDocumentError.malformedFrontmatterLine(lineNumber: lineNumber)
        }
        if i < chars.count {
            let trailing = String(String.UnicodeScalarView(chars[i...])).trimmingCharacters(in: yamlSpaces)
            if !trailing.isEmpty {
                throw SkillDocumentError.malformedFrontmatterLine(lineNumber: lineNumber)
            }
        }
        return out
    }

    private static func parseHexScalar(chars: [Unicode.Scalar], start index: inout Int, length: Int, lineNumber: Int) throws -> Unicode.Scalar {
        guard index + length < chars.count else {
            throw SkillDocumentError.malformedFrontmatterLine(lineNumber: lineNumber)
        }
        let hex = String(String.UnicodeScalarView(chars[(index + 1)...(index + length)]))
        guard let value = UInt32(hex, radix: 16), let scalar = Unicode.Scalar(value) else {
            throw SkillDocumentError.malformedFrontmatterLine(lineNumber: lineNumber)
        }
        index += length
        return scalar
    }

    private static func parseSingleQuotedYAML(_ raw: String, lineNumber: Int) throws -> String {
        let chars = Array(raw.unicodeScalars)
        var i = 1
        var out = ""
        var closed = false
        while i < chars.count {
            let ch = chars[i]
            if ch == "'" {
                if i + 1 < chars.count && chars[i + 1] == "'" {
                    out.append("'")
                    i += 2
                    continue
                }
                closed = true
                i += 1
                break
            } else {
                out.unicodeScalars.append(ch)
                i += 1
            }
        }
        guard closed else {
            throw SkillDocumentError.malformedFrontmatterLine(lineNumber: lineNumber)
        }
        if i < chars.count {
            let trailing = String(String.UnicodeScalarView(chars[i...])).trimmingCharacters(in: yamlSpaces)
            if !trailing.isEmpty {
                throw SkillDocumentError.malformedFrontmatterLine(lineNumber: lineNumber)
            }
        }
        return out
    }

    private static func isNonStringYAMLLiteral(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return false }
        let lower = trimmed.lowercased()
        if ["null", "~", "true", "false", "yes", "no", "on", "off", ".inf", "-.inf", "+.inf", ".nan"].contains(lower) {
            return true
        }
        if trimmed.range(of: #"^\d{4}-\d{1,2}-\d{1,2}(?:$|[Tt ])"#, options: .regularExpression) != nil { return true }
        if Int64(trimmed) != nil || Double(trimmed) != nil {
            return true
        }
        if lower.hasPrefix("0x"), Int64(trimmed.dropFirst(2), radix: 16) != nil {
            return true
        }
        if lower.hasPrefix("0o"), Int64(trimmed.dropFirst(2), radix: 8) != nil {
            return true
        }
        return false
    }

    private static func stripCommonIndent(_ lines: [String]) -> [String] {
        let indents = lines.compactMap { line -> Int? in
            let stripped = line.trimmingCharacters(in: yamlSpaces)
            guard !stripped.isEmpty else { return nil }
            return line.prefix(while: { $0 == " " || $0 == "\t" }).count
        }
        let minIndent = indents.min() ?? 0
        return lines.map { line in
            guard line.count >= minIndent else { return line.trimmingCharacters(in: yamlSpaces) }
            return String(line.dropFirst(minIndent))
        }
    }

    static func yamlDoubleQuoted(_ value: String) -> String {
        var escaped = ""
        escaped.reserveCapacity(value.count + 2)
        for scalar in value.unicodeScalars {
            switch scalar.value {
            case 0x5C: escaped += "\\\\"
            case 0x22: escaped += "\\\""
            case 0x09: escaped += "\\t"
            case 0x0A: escaped += "\\n"
            case 0x0D: escaped += "\\r"
            case 0x00: escaped += "\\0"
            case 0x07: escaped += "\\a"
            case 0x08: escaped += "\\b"
            case 0x0B: escaped += "\\v"
            case 0x0C: escaped += "\\f"
            case 0x1B: escaped += "\\e"
            default:
                if isInvisibleOrControl(scalar) {
                    if scalar.value <= 0xFF {
                        escaped += String(format: "\\x%02X", scalar.value)
                    } else if scalar.value <= 0xFFFF {
                        escaped += String(format: "\\u%04X", scalar.value)
                    } else {
                        escaped += String(format: "\\U%08X", scalar.value)
                    }
                } else {
                    escaped.unicodeScalars.append(scalar)
                }
            }
        }
        return "\"\(escaped)\""
    }
}

public struct SkillInvisibleCharacterFinding: Equatable, Sendable {
    public let codePoint: UInt32
    public let count: Int

    public var label: String {
        String(format: "U+%04X", codePoint)
    }

    public init(codePoint: UInt32, count: Int) {
        self.codePoint = codePoint
        self.count = count
    }
}

/// Validates relative paths inside a skill folder (no traversal, absolute paths, backslashes, or collisions).
public enum SkillPathValidator {
    public static func validateRelativePath(_ path: String) throws -> String {
        guard !path.isEmpty, !path.unicodeScalars.contains("\\") else {
            throw SkillDocumentError.invalidRelativePath(path)
        }
        // The filesystem separates components at every slash, even before a combining mark.
        let parts = path.unicodeScalars.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        for part in parts {
            // Control characters could also imitate the separators of the folder digest.
            guard !part.isEmpty, part != ".", part != "..",
                  !part.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) else {
                throw SkillDocumentError.invalidRelativePath(path)
            }
        }
        return parts.joined(separator: "/").precomposedStringWithCanonicalMapping
    }

    public static func validateUniquePaths(_ paths: [String]) throws -> [String] {
        var seen: [String: String] = [:]
        var normalized: [String] = []
        for raw in paths {
            let valid = try validateRelativePath(raw)
            let key = valid.lowercased()
            if let existing = seen[key] {
                throw SkillDocumentError.pathCollision(existing, valid)
            }
            seen[key] = valid
            normalized.append(valid)
        }
        return normalized.sorted()
    }
}

// MARK: - Integrity Manifest & Local Revision (outside YAML / skill folder)

public struct SkillManifestFile: Codable, Equatable, Sendable {
    public let path: String
    public let byteCount: Int
    public let sha256: String

    public init(path: String, byteCount: Int, sha256: String) {
        self.path = path
        self.byteCount = byteCount
        self.sha256 = sha256
    }
}

public struct SkillFolderManifest: Equatable, Sendable {
    public let files: [SkillManifestFile]
    public let totalBytes: Int
    public let folderDigest: String

    public init(files: [SkillManifestFile], totalBytes: Int, folderDigest: String) {
        self.files = files
        self.totalBytes = totalBytes
        self.folderDigest = folderDigest
    }

    public static func compute(files: [(path: String, data: Data)]) throws -> SkillFolderManifest {
        if files.count > SkillLimits.maxFiles {
            throw SkillDocumentError.tooManyFiles(count: files.count, limit: SkillLimits.maxFiles)
        }
        _ = try SkillPathValidator.validateUniquePaths(files.map(\.path))
        var total = 0
        var entries: [SkillManifestFile] = []
        entries.reserveCapacity(files.count)
        for file in files {
            let path = try SkillPathValidator.validateRelativePath(file.path)
            total += file.data.count
            if total > SkillLimits.maxTotalBytes {
                throw SkillDocumentError.folderTooLarge(bytes: total, limit: SkillLimits.maxTotalBytes)
            }
            entries.append(SkillManifestFile(
                path: path,
                byteCount: file.data.count,
                sha256: sha256Hex(file.data)
            ))
        }
        entries.sort { $0.path < $1.path }
        let digest = computeFolderDigest(entries)
        return SkillFolderManifest(files: entries, totalBytes: total, folderDigest: digest)
    }

    public static func computeFolderDigest(_ sortedFiles: [SkillManifestFile]) -> String {
        let canonical = sortedFiles.map { "\($0.path)\t\($0.byteCount)\t\($0.sha256)" }.joined(separator: "\n")
        return sha256Hex(Data(canonical.utf8))
    }

    public static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

/// Local execution metadata kept strictly outside the Agent Skills folder.
/// Changing any value here produces a new `assignmentsDigest` without touching `SKILL.md`.
public struct SkillLocalAssignments: Codable, Equatable, Sendable {
    public var requiredData: [String]
    public var apps: [String]

    public static let empty = SkillLocalAssignments()

    public init(requiredData: [String] = [], apps: [String] = []) {
        self.requiredData = requiredData
        self.apps = apps
    }

    public var hasHiddenContent: Bool {
        (requiredData + apps).contains { $0.unicodeScalars.contains(where: SkillDocument.isInvisibleOrControl) }
    }

    /// Parses a comma- or newline-separated field into trimmed, unique entries preserving order.
    public static func parseList(_ raw: String) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        let parts = raw.split(whereSeparator: { $0 == "," || $0.isNewline })
        for part in parts {
            let trimmed = part.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !seen.contains(trimmed) else { continue }
            seen.insert(trimmed)
            result.append(trimmed)
        }
        return result
    }

    public func digest() -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = (try? encoder.encode(self)) ?? Data()
        return SkillFolderManifest.sha256Hex(data)
    }
}

/// Local revision record stored strictly outside the approved skill folder.
/// Digest binds skill name, revision number, folder manifest, local assignments, author, and approval timestamp.
public struct SkillRevisionRecord: Codable, Equatable, Sendable {
    public static let localAuthor = "local"

    public let skillName: String
    public let revision: Int
    public let folderDigest: String
    public let files: [SkillManifestFile]
    public let assignments: SkillLocalAssignments
    public let assignmentsDigest: String
    public let combinedDigest: String
    public let approvedAt: Date
    public let author: String

    private struct DigestPayload: Encodable {
        let version: String
        let skillName: String
        let revision: Int
        let folderDigest: String
        let assignmentsDigest: String
        let author: String
        let approvedAtISO8601: String
    }

    public init(
        skillName: String,
        revision: Int,
        manifest: SkillFolderManifest,
        assignments: SkillLocalAssignments = .empty,
        approvedAt: Date,
        author: String = SkillRevisionRecord.localAuthor
    ) {
        let sortedFiles = manifest.files.sorted { $0.path < $1.path }
        let computedFolderDigest = SkillFolderManifest.computeFolderDigest(sortedFiles)
        let computedAssignmentsDigest = assignments.digest()
        // Round to whole seconds to match ISO-8601 encoding precisely across restarts.
        let normalizedDate = Date(timeIntervalSince1970: floor(approvedAt.timeIntervalSince1970))
        self.skillName = skillName
        self.revision = revision
        self.folderDigest = computedFolderDigest
        self.files = sortedFiles
        self.assignments = assignments
        self.assignmentsDigest = computedAssignmentsDigest
        self.combinedDigest = Self.computeCombinedDigest(
            skillName: skillName,
            revision: revision,
            folderDigest: computedFolderDigest,
            assignmentsDigest: computedAssignmentsDigest,
            author: author,
            approvedAt: normalizedDate
        )
        self.approvedAt = normalizedDate
        self.author = author
    }

    public static func computeCombinedDigest(
        skillName: String,
        revision: Int,
        folderDigest: String,
        assignmentsDigest: String,
        author: String,
        approvedAt: Date
    ) -> String {
        let payload = DigestPayload(
            version: "skill-revision-v2",
            skillName: skillName,
            revision: revision,
            folderDigest: folderDigest,
            assignmentsDigest: assignmentsDigest,
            author: author,
            approvedAtISO8601: canonicalISO8601(approvedAt)
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = (try? encoder.encode(payload)) ?? Data()
        return SkillFolderManifest.sha256Hex(data)
    }

    private static func canonicalISO8601(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }

    /// Recomputes digests from stored fields to detect tampering inside the revision JSON itself.
    public var hasConsistentInternalDigests: Bool {
        let recomputedFolder = SkillFolderManifest.computeFolderDigest(files.sorted { $0.path < $1.path })
        let recomputedAssignments = assignments.digest()
        let recomputedCombined = Self.computeCombinedDigest(
            skillName: skillName,
            revision: revision,
            folderDigest: recomputedFolder,
            assignmentsDigest: recomputedAssignments,
            author: author,
            approvedAt: approvedAt
        )
        return revision >= 1
            && !author.isEmpty
            && folderDigest == recomputedFolder
            && assignmentsDigest == recomputedAssignments
            && combinedDigest == recomputedCombined
    }
}

private extension String {
    var nonEmpty: String? {
        isEmpty ? nil : self
    }
}
