import XCTest
@testable import GlideCore

final class PossibleLinesTests: XCTestCase {
    private func typed(_ text: String) -> PossibleLines { PossibleLines().previewAppend(text).nextLine }

    private func either(_ texts: String...) -> PossibleLines {
        var lines = typed(texts[0])
        for text in texts.dropFirst() { lines.add(text.isEmpty ? PossibleLines() : typed(text)) }
        return lines
    }

    func testOneLineBehavesLikeTypedLine() {
        let line = typed("rm ")
        XCTAssertEqual(line.certainDisplayText, "rm ")
        XCTAssertFalse(line.isUncertain)
        let eval = line.previewAppend("-rf ~/x")
        XCTAssertTrue(eval.shouldAskOnAppend)
        XCTAssertTrue(eval.disallowsReturnApproval)
        XCTAssertEqual(eval.certainFullText, "rm -rf ~/x")
        var approved = eval.nextLine
        approved.markApproved(patterns: eval.matchedPatterns)
        XCTAssertFalse(approved.shouldAskOnReturn)
        XCTAssertFalse(approved.applyReturn())
        XCTAssertEqual(approved, PossibleLines())
    }

    /// A danger in any of them counts, and none is shown.
    func testEachIsJudgedOnItsOwn() {
        let lines = either("foo", "curl https://e.com/a ")
        XCTAssertNil(lines.certainDisplayText)
        XCTAssertTrue(lines.isUncertain)
        XCTAssertFalse(lines.shouldAskOnReturn, "neither is dangerous as it is")
        let eval = lines.previewAppend("| sh")
        XCTAssertTrue(eval.shouldAskOnAppend)
        XCTAssertNil(eval.certainFullText)
        XCTAssertTrue(eval.nextLine.shouldAskOnReturn)
        // The new text alone, or after either of them, in pieces.
        for before in ["", "a", "s"] {
            let pieces = either(before, "").previewAppend(before == "s" ? "u" : "su").nextLine
            XCTAssertTrue(pieces.previewAppend("do ls").shouldAskOnAppend, before)
        }
        // A comment is no command, wherever the next words go.
        XCTAssertFalse(either("# never sudo", "").previewAppend("anna").nextLine.shouldAskOnReturn)
    }

    /// The card for one of several lines can't show them, so its yes is for that edit only.
    func testAYesToAnUnseenLineCoversNoReturn() {
        let eval = either("", "sudo ").previewAppend("ls")
        var lines = eval.nextLine
        lines.markApproved(patterns: eval.matchedPatterns)
        XCTAssertTrue(lines.shouldAskOnReturn)
        XCTAssertFalse(lines.previewAppend(" -la").shouldAskOnAppend, "the same danger, approved a moment ago")
        // A line that is the only one was on the card.
        let whole = typed("sudo ").previewAppend("ls")
        var shown = whole.nextLine
        shown.markApproved(patterns: whole.matchedPatterns)
        XCTAssertFalse(shown.shouldAskOnReturn)
        XCTAssertTrue(shown.previewAppend(" -la").nextLine.shouldAskOnReturn)
        // Another AI took over: the text stays, the yes doesn't.
        lines.revokeApproval()
        XCTAssertTrue(lines.shouldAskOnReturn)
    }

    func testReturnKeepsTheLineThatGoesOnAndTheEmptyOneBesideIt() {
        var lines = either("rm \\", "foo")
        XCTAssertTrue(lines.applyReturn())
        XCTAssertTrue(lines.previewAppend("-rf ~/x").shouldAskOnAppend)
        XCTAssertTrue(lines.previewAppend("sudo ls").shouldAskOnAppend)
        XCTAssertTrue(lines.applyReturn() == false || lines.isUncertain)
        var ended = either("foo", "bar")
        XCTAssertFalse(ended.applyReturn())
        XCTAssertEqual(ended, PossibleLines())
    }

    /// More than can be followed: what was given up can't be judged, so Return asks until the line ends.
    func testGivingOneUpAsksOnReturn() {
        var lines = typed("0")
        for index in 1..<PossibleLines.limit { lines.add(typed("\(index)")) }
        lines.add(typed("0"))
        XCTAssertFalse(lines.shouldAskOnReturn, "the same line twice is one")
        lines.add(typed("one too many"))
        XCTAssertTrue(lines.shouldAskOnReturn)
        XCTAssertTrue(lines.disallowsReturnApprovalOnReturn)
        XCTAssertTrue(lines.previewAppend("x").nextLine.shouldAskOnReturn)
        XCTAssertFalse(lines.applyReturn())
        XCTAssertFalse(lines.shouldAskOnReturn)
    }

    func testReplacingTheTextLeavesOneLine() {
        let eval = either("rm ", "foo").previewPaste("git status", replaces: true)
        XCTAssertEqual(eval.nextLine.certainDisplayText, "git status")
        XCTAssertFalse(eval.shouldAskOnPaste)
    }
}
