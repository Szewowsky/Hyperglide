import Foundation
import XCTest
@testable import GlideCore

final class SkillChangesTests: XCTestCase {
    private func rows(_ old: String, _ new: String, context: Int = 1) -> [String] {
        SkillTextDiff.rows(from: Data(old.utf8), to: Data(new.utf8), context: context).map { row in
            switch row.kind {
            case .same: " \(row.text)"
            case .removed: "-\(row.text)"
            case .added: "+\(row.text)"
            case .skipped(let count): "~\(count)"
            }
        }
    }

    func testShowsChangedLinesWithContextAndCountsTheRest() {
        XCTAssertEqual(rows("a\nb\nc\nd\ne\nf", "a\nb\nc\nD\ne\nf\ng"), ["~2", " c", "-d", "+D", " e", " f", "+g"])
        XCTAssertEqual(rows("same", "same"), [])
        XCTAssertEqual(rows("a\nb", "a"), [" a", "-b"])
        XCTAssertEqual(rows("a", "a\n"), [" a", "+"])
    }

    func testNeverHidesLineEndingsInvisibleCharactersOrUnicodeForm() {
        XCTAssertEqual(rows("a\r\nb", "a\nb"), ["-a[U+000D]", "+a", " b"])
        XCTAssertEqual(rows("safe", "sa\u{200B}fe"), ["-safe", "+sa[U+200B]fe"])
        XCTAssertEqual(rows("\u{0105}", "a\u{0328}"), ["-\u{0105}", "+a[U+0328]"])
        // None of these may look like two equal lines.
        XCTAssertEqual(rows("a", "a  "), ["-a", "+a[U+0020][U+0020]"])
        XCTAssertEqual(rows("a b", "a\tb"), ["-a b", "+a[U+0009]b"])
        XCTAssertEqual(rows("a\r\nb", "a \r\nb"), ["-a[U+000D]", "+a[U+0020][U+000D]", " b"])
        XCTAssertEqual(rows("x\n\ty ", "z\n\ty "), ["-x", "+z", " \ty "], "a line that stays is shown as it is")
    }

    func testTwoSpellingsOfOneLetterNeverLookAlike() {
        for (old, new, before, after) in [
            ("5 K", "5 \u{212A}", "5 K", "5 [U+212A]"), ("\u{C5}", "\u{212B}", "\u{C5}", "[U+212B]"), ("a;", "a\u{37E}", "a;", "a[U+037E]"),
            // Korean and Bengali: none of the parts is a combining mark with an order of its own.
            ("\u{AC01}", "\u{1100}\u{1161}\u{11A8}", "\u{AC01}", "[U+1100][U+1161][U+11A8]"),
            ("\u{995}\u{9CB}", "\u{995}\u{9C7}\u{9BE}", "\u{995}\u{9CB}", "[U+0995][U+09C7][U+09BE]"),
            // Neither is the usual spelling.
            ("\u{212B}", "A\u{30A}", "[U+212B]", "A[U+030A]"), ("a\u{323}\u{307}", "a\u{307}\u{323}", "a[U+0323][U+0307]", "a[U+0307][U+0323]"),
        ] {
            XCTAssertEqual(rows(old, new), ["-" + before, "+" + after])
            XCTAssertEqual(rows(new, old), ["-" + after, "+" + before])
        }
    }

    func testLargeReplacementStaysCompleteAndQuick() {
        let old = (0..<60_000).map { "o\($0)" }.joined(separator: "\n")
        let new = (0..<60_000).map { "n\($0)" }.joined(separator: "\n")
        let result = SkillTextDiff.rows(from: Data(old.utf8), to: Data(new.utf8))
        XCTAssertEqual(result.filter { $0.kind == .removed }.count, 60_000)
        XCTAssertEqual(result.filter { $0.kind == .added }.count, 60_000)
    }

    func testFileChangesCoverEveryFile() {
        func file(_ path: String, _ sha: String) -> SkillManifestFile { .init(path: path, byteCount: 1, sha256: sha) }
        let changes = SkillFileChange.compare(old: [file("SKILL.md", "1"), file("a", "1"), file("gone", "1")],
                                              new: [file("SKILL.md", "2"), file("a", "1"), file("new", "1")])
        XCTAssertEqual(changes.map(\.path), ["SKILL.md", "a", "gone", "new"])
        XCTAssertEqual(changes.map(\.kind), [.changed, .unchanged, .removed, .added])
        XCTAssertEqual(changes.map { $0.previous?.sha256 }, ["1", "1", "1", nil], "Both fingerprints are there to compare")
        XCTAssertEqual(SkillFileChange.compare(old: nil, new: [file("a", "1")]).map(\.kind), [.added])
    }

    func testLaterRevisionsAreConsistentAndZeroIsNot() throws {
        let manifest = try SkillFolderManifest.compute(files: [("SKILL.md", Data("x".utf8))])
        func record(_ number: Int) -> SkillRevisionRecord {
            SkillRevisionRecord(skillName: "a", revision: number, manifest: manifest, approvedAt: Date(timeIntervalSince1970: 1))
        }
        XCTAssertTrue(record(2).hasConsistentInternalDigests)
        XCTAssertFalse(record(0).hasConsistentInternalDigests)
        XCTAssertNotEqual(record(1).combinedDigest, record(2).combinedDigest)
    }
}
