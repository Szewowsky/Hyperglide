import Foundation

/// Line-by-line comparison of two versions of a skill file, shown before approval.
/// Lines are compared as bytes, so a change of line endings or Unicode form is never hidden.
public enum SkillTextDiff {
    public enum Kind: Equatable, Sendable {
        case same
        case removed
        case added
        /// Unchanged lines left out between two changes.
        case skipped(Int)
    }

    public struct Row: Equatable, Sendable {
        public let kind: Kind
        /// Ready to display: invisible characters and carriage returns are written out.
        public let text: String

        public init(kind: Kind, text: String) {
            self.kind = kind
            self.text = text
        }
    }

    /// Above this many differing lines the whole block is shown as replaced, which stays exact and fast.
    static let maxComparedLines = 2_000

    public static func rows(from old: Data, to new: Data, context: Int = 2) -> [Row] {
        guard old != new else { return [] }
        let before = lines(old), after = lines(new)
        var start = 0
        while start < before.count, start < after.count, before[start] == after[start] { start += 1 }
        var end = 0
        while end < before.count - start, end < after.count - start,
              before[before.count - 1 - end] == after[after.count - 1 - end] { end += 1 }

        var all: [(Kind, Data)] = before[..<start].map { (.same, $0) }
        all += middle(Array(before[start..<(before.count - end)]), Array(after[start..<(after.count - end)]))
        all += before[(before.count - end)...].map { (.same, $0) }
        return collapse(all, context: context)
    }

    private static func lines(_ data: Data) -> [Data] {
        data.split(separator: 0x0A, omittingEmptySubsequences: false).map { Data($0) }
    }

    private static func middle(_ old: [Data], _ new: [Data]) -> [(Kind, Data)] {
        guard old.count + new.count <= maxComparedLines else {
            return old.map { (.removed, $0) } + new.map { (.added, $0) }
        }
        let difference = new.difference(from: old)
        let removed = Set(difference.removals.compactMap { if case .remove(let offset, _, _) = $0 { offset } else { nil } })
        let added = Set(difference.insertions.compactMap { if case .insert(let offset, _, _) = $0 { offset } else { nil } })
        var result: [(Kind, Data)] = []
        var i = 0, j = 0
        while i < old.count || j < new.count {
            if i < old.count, removed.contains(i) {
                result.append((.removed, old[i]))
                i += 1
            } else if j < new.count, added.contains(j) {
                result.append((.added, new[j]))
                j += 1
            } else {
                result.append((.same, old[i]))
                i += 1
                j += 1
            }
        }
        return result
    }

    private static func collapse(_ all: [(Kind, Data)], context: Int) -> [Row] {
        var keep = [Bool](repeating: false, count: all.count)
        for (index, line) in all.enumerated() where line.0 != .same {
            for near in max(0, index - context)...min(all.count - 1, index + context) { keep[near] = true }
        }
        // Swift compares strings by meaning, so these are the lines spelled with other characters that look the same.
        func texts(_ kind: Kind) -> Set<String> { Set(all.lazy.filter { $0.0 == kind }.map { String(decoding: $0.1, as: UTF8.self) }) }
        let respelled = texts(.removed).intersection(texts(.added))
        var rows: [Row] = []
        var skipped = 0
        for (index, line) in all.enumerated() {
            guard keep[index] else { skipped += 1; continue }
            if skipped > 0 { rows.append(Row(kind: .skipped(skipped), text: "")); skipped = 0 }
            rows.append(Row(kind: line.0, text: line.0 == .same ? display(line.1) : displayChanged(line.1, respelled)))
        }
        if skipped > 0 { rows.append(Row(kind: .skipped(skipped), text: "")) }
        return rows
    }

    /// Also what is only seen as a gap or not at all, so that no change looks like two equal lines.
    private static func displayChanged(_ line: Data, _ respelled: Set<String>) -> String {
        var text = String(decoding: line, as: UTF8.self)
        if respelled.contains(text) { text = text.map(spelledOut).joined() }
        let end = text.hasSuffix("\r") ? "\r" : "", body = end.isEmpty ? text[...] : text.dropLast()
        let kept = body.reversed().drop { $0 == " " }.count
        return display(Data((body.prefix(kept) + String(repeating: "[U+0020]", count: body.count - kept) + end).utf8)).replacingOccurrences(of: "\t", with: "[U+0009]")
    }

    /// A letter in its usual spelling (NFC) as it is, any other with the codes of its parts: a combining mark, the kelvin sign, the
    /// parts of a Korean syllable. Of two spellings of one letter at most one is the usual one, so the two never look alike.
    private static func spelledOut(_ letter: Character) -> String {
        let text = String(letter)
        guard !text.unicodeScalars.elementsEqual(text.precomposedStringWithCanonicalMapping.unicodeScalars) else { return text }
        return text.unicodeScalars.map { $0.isASCII ? String($0) : String(format: "[U+%04X]", $0.value) }.joined()
    }

    private static func display(_ line: Data) -> String {
        SkillDocument.markInvisibleCharacters(in: String(decoding: line, as: UTF8.self))
            .replacingOccurrences(of: "\r", with: "[U+000D]")
    }
}

/// What happened to one file between the approved version and the one under review.
public struct SkillFileChange: Equatable, Sendable, Identifiable {
    public enum Kind: Equatable, Sendable {
        case unchanged
        case changed
        case added
        case removed
    }

    public let path: String
    public let kind: Kind
    public let byteCount: Int
    public let sha256: String
    /// The approved file under the same path. Nil for a new file and when there is no approved list.
    public let previous: SkillManifestFile?
    public var id: String { path }

    /// `old` nil means there is no approved list to compare with, so every file counts as added.
    public static func compare(old: [SkillManifestFile]?, new: [SkillManifestFile]) -> [SkillFileChange] {
        let before = Dictionary((old ?? []).map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
        let kept = Set(new.map(\.path))
        let current = new.map { file in
            let kind: Kind = before[file.path].map { $0 == file ? .unchanged : .changed } ?? .added
            return SkillFileChange(path: file.path, kind: kind, byteCount: file.byteCount, sha256: file.sha256,
                                   previous: before[file.path])
        }
        let gone = (old ?? []).filter { !kept.contains($0.path) }.map {
            SkillFileChange(path: $0.path, kind: .removed, byteCount: $0.byteCount, sha256: $0.sha256, previous: $0)
        }
        return (current + gone).sorted { $0.path < $1.path }
    }
}
