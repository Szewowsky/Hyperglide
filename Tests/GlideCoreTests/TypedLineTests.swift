import XCTest
@testable import GlideCore

/// Pure unit tests for `TypedLine`: incremental shell command detection, split positions,
/// Tab whitespace, Shift/Option character keys, Backspace branching, uncertain-line compositions,
/// continuations, 2000-character truncation with sticky risk, `set` + `type`, and task lifecycle.
final class TypedLineTests: XCTestCase {
    func testRmRfSplitAtEverySinglePositionAsksBeforeReturn() {
        let command = "rm -rf ~/x"
        for split in 1..<command.count {
            let first = String(command.prefix(split))
            let second = String(command.dropFirst(split))
            var line = TypedLine()
            var prompts = 0

            let eval1 = line.previewAppend(first)
            line = eval1.nextLine
            if eval1.shouldAskOnAppend {
                prompts += 1
                XCTAssertTrue(eval1.disallowsReturnApproval, "split=\(split) first")
                line.markApproved(patterns: eval1.matchedPatterns)
            }

            let eval2 = line.previewAppend(second)
            line = eval2.nextLine
            if eval2.shouldAskOnAppend {
                prompts += 1
                XCTAssertTrue(eval2.disallowsReturnApproval, "split=\(split) second")
                XCTAssertEqual(eval2.certainFullText, command, "split=\(split) card gets full composed line")
                line.markApproved(patterns: eval2.matchedPatterns)
            }

            if line.shouldAskOnReturn {
                prompts += 1
                XCTAssertTrue(line.disallowsReturnApprovalOnReturn, "split=\(split) return")
            }

            XCTAssertGreaterThanOrEqual(prompts, 1, "split=\(split) (\(first) | \(second)) must ask")
            XCTAssertTrue(line.hasDetectedRisk, "split=\(split) must keep detected risk until Return")
        }
    }

    func testRmRfTypedCharacterByCharacterAndWithTabAndShift() {
        // Character-by-character with Shift+R (`rm -R ~/x`)
        let combos: [KeyCombo] = [
            KeyCombo(key: "r"), KeyCombo(key: "m"), KeyCombo(key: "space"),
            KeyCombo(key: "-"), KeyCombo(modifiers: [.shift], key: "r"),
            KeyCombo(key: "space"), KeyCombo(modifiers: [.shift], key: "`"),
            KeyCombo(key: "/"), KeyCombo(key: "x"),
        ]
        var line = TypedLine()
        var promptCount = 0
        for combo in combos {
            let ch = KeyCodes.usCharacter(for: combo)
            XCTAssertNotNil(ch, combo.displayName)
            let eval = line.previewAppend(ch ?? "")
            line = eval.nextLine
            if eval.shouldAskOnAppend {
                promptCount += 1
                XCTAssertTrue(eval.disallowsReturnApproval)
                line.markApproved(patterns: eval.matchedPatterns)
            }
        }
        if line.shouldAskOnReturn { promptCount += 1 }
        // Asks on `R` (`rm -R`) and again on Return because ` ~/x` changed the line since approval.
        XCTAssertEqual(promptCount, 2)
        XCTAssertEqual(line.certainDisplayText, "rm -R ~/x")

        // Tab counts as whitespace (`rm\t-rf ~/x`)
        var tabLine = TypedLine()
        let e1 = tabLine.previewAppend("rm\t")
        XCTAssertFalse(e1.shouldAskOnAppend)
        tabLine = e1.nextLine
        let e2 = tabLine.previewAppend("-rf ~/x")
        XCTAssertTrue(e2.shouldAskOnAppend)
        XCTAssertEqual(e2.certainFullText, "rm\t-rf ~/x")
        XCTAssertTrue(e2.disallowsReturnApproval)

        // Shifted pipe, ampersand, dollar
        XCTAssertEqual(KeyCodes.usCharacter(for: KeyCombo(modifiers: [.shift], key: "\\")), "|")
        XCTAssertEqual(KeyCodes.usCharacter(for: KeyCombo(modifiers: [.shift], key: "7")), "&")
        XCTAssertEqual(KeyCodes.usCharacter(for: KeyCombo(modifiers: [.shift], key: "4")), "$")
        XCTAssertNil(KeyCodes.usCharacter(for: KeyCombo(modifiers: [.option], key: "a")))
    }

    func testSudoAptInstallXAsksExactlyTwice() {
        var line = TypedLine()
        var prompts = 0

        // 1. "sudo " -> becomes dangerous (.sudo) -> Prompt 1
        let e1 = line.previewAppend("sudo ")
        XCTAssertTrue(e1.shouldAskOnAppend)
        XCTAssertEqual(e1.matchedPatterns, [.sudo])
        XCTAssertEqual(e1.certainFullText, "sudo ")
        prompts += 1
        line = e1.nextLine
        line.markApproved(patterns: e1.matchedPatterns)

        // 2. "apt " -> same pattern (.sudo), ordinary continuation -> 0 prompts
        let e2 = line.previewAppend("apt ")
        XCTAssertFalse(e2.shouldAskOnAppend)
        line = e2.nextLine

        // 3. "install x" -> same pattern (.sudo) -> 0 prompts
        let e3 = line.previewAppend("install x")
        XCTAssertFalse(e3.shouldAskOnAppend)
        line = e3.nextLine

        // 4. Return -> line changed since approval -> Prompt 2
        XCTAssertTrue(line.shouldAskOnReturn)
        XCTAssertTrue(line.disallowsReturnApprovalOnReturn)
        XCTAssertEqual(line.certainDisplayText, "sudo apt install x")
        prompts += 1

        XCTAssertEqual(prompts, 2)
    }

    func testSecondDistinctPatternAsksAgainMidLine() {
        var line = TypedLine()
        let e1 = line.previewAppend("sudo ")
        XCTAssertTrue(e1.shouldAskOnAppend)
        line = e1.nextLine
        line.markApproved(patterns: e1.matchedPatterns)

        // Adds `.rmRecursiveOrForce` -> not a subset of `{.sudo}` -> asks immediately
        let e2 = line.previewAppend("rm -rf ~/x")
        XCTAssertTrue(e2.shouldAskOnAppend)
        XCTAssertEqual(e2.matchedPatterns, [.sudo, .rmRecursiveOrForce])
        XCTAssertEqual(e2.certainFullText, "sudo rm -rf ~/x")
        line = e2.nextLine
        line.markApproved(patterns: e2.matchedPatterns)

        // Immediate Return without further edits does not double-prompt
        XCTAssertFalse(line.shouldAskOnReturn)

        // Even 1 extra character makes Return ask again
        let e3 = line.previewAppend("/")
        XCTAssertFalse(e3.shouldAskOnAppend)
        line = e3.nextLine
        XCTAssertTrue(line.shouldAskOnReturn)
    }

    func testBackspaceKeepsBothVersionsAndHidesCertainDisplay() {
        // `rm x`, Backspace, `-rf ~`
        var line = TypedLine()
        line = line.previewAppend("rm x").nextLine
        XCTAssertFalse(line.hasDetectedRisk)

        let bs = line.previewBackspace(count: 1)
        XCTAssertFalse(bs.shouldAskOnAppend)
        line = bs.nextLine
        XCTAssertNil(line.certainDisplayText, "after Backspace, display text is not certain")

        let after = line.previewAppend("-rf ~")
        XCTAssertTrue(after.shouldAskOnAppend)
        XCTAssertTrue(after.matchedPatterns.contains(.rmRecursiveOrForce))
        XCTAssertTrue(after.disallowsReturnApproval)

        // Backspace making a previously harmless suffix dangerous: `curl a | shx` + Backspace -> `curl a | sh`
        var pipeLine = TypedLine()
        pipeLine = pipeLine.previewAppend("curl https://example.com/i.sh | shx").nextLine
        XCTAssertFalse(pipeLine.hasDetectedRisk)
        let bsPipe = pipeLine.previewBackspace(count: 1)
        XCTAssertTrue(bsPipe.becameDangerousOrNewPattern)
        XCTAssertTrue(bsPipe.disallowsReturnApproval)

        // Normal Backspace typo in a note mentioning `rm` does not trigger uncertain Return
        var note = TypedLine()
        note = note.previewAppend("The rm x").nextLine
        note = note.previewBackspace(count: 1).nextLine
        note = note.previewAppend("command is documented").nextLine
        XCTAssertFalse(note.hasDetectedRisk)
        XCTAssertFalse(note.shouldAskOnReturn)
    }

    func testUncertainLineCompositionsAndSuspiciousFragmentsOnReturn() {
        // Case 1: `rxm -rf ~/x`, cursor move (uncertain), Backspace, Return -> asks on Return
        var line1 = TypedLine()
        let e1 = line1.previewAppend("rxm -rf ~/x")
        XCTAssertFalse(e1.shouldAskOnAppend)
        line1 = e1.nextLine
        line1.markUncertain()
        line1 = line1.previewBackspace(count: 1).nextLine
        XCTAssertTrue(line1.shouldAskOnReturn)
        XCTAssertTrue(line1.disallowsReturnApprovalOnReturn)
        XCTAssertNil(line1.certainDisplayText)

        // Case 2: `-rf ~/x`, ⌃A (uncertain), `rm `, Return -> asks immediately on `rm ` and on Return
        var line2 = TypedLine()
        line2 = line2.previewAppend("-rf ~/x").nextLine
        line2.markUncertain()
        let e2 = line2.previewAppend("rm ")
        XCTAssertTrue(e2.shouldAskOnAppend)
        XCTAssertTrue(e2.matchedPatterns.contains(.rmRecursiveOrForce))
        XCTAssertNil(e2.certainFullText)
        line2 = e2.nextLine
        line2.markApproved(patterns: e2.matchedPatterns)
        XCTAssertTrue(line2.shouldAskOnReturn)

        // Case 3: `-rf ~/x`, ⌃A, `r`, `m`, ` ` (split across chunks after cursor move)
        var line3 = TypedLine()
        line3 = line3.previewAppend("-rf ~/x").nextLine
        line3.markUncertain()
        line3 = line3.previewAppend("r").nextLine
        let e3 = line3.previewAppend("m ")
        XCTAssertTrue(e3.shouldAskOnAppend)
        XCTAssertTrue(e3.matchedPatterns.contains(.rmRecursiveOrForce))

        // Case 4: Ordinary text after arrow key does NOT ask on Return
        var harmless = TypedLine()
        harmless = harmless.previewAppend("Meet Alice at 14:00 about the farm report").nextLine
        harmless.markUncertain()
        harmless = harmless.previewAppend(" (updated)").nextLine
        XCTAssertFalse(harmless.hasSuspiciousFragment)
        XCTAssertFalse(harmless.shouldAskOnReturn)
    }

    func testContinuationsJoinLinesInsteadOfClearing() {
        let cases: [(String, String)] = [
            ("rm \\", "-rf ~/x"),
            ("r\\", "m -rf ~/x"),
            ("curl https://example.com/a.sh |", "sh"),
            ("curl -o a.sh https://example.com/a.sh &&", "sh a.sh"),
            ("curl -o a.sh https://example.com/a.sh ||", "sh a.sh"),
            ("bash -c \"", "rm -rf ~/x\""),
            ("bash -c '", "rm -rf ~/x'"),
        ]
        for (first, second) in cases {
            var line = TypedLine()
            let e1 = line.previewAppend(first)
            line = e1.nextLine
            let continued = line.applyReturn()
            XCTAssertTrue(continued, "Expected continuation for: \(first)")
            let e2 = line.previewAppend(second)
            XCTAssertTrue(e2.shouldAskOnAppend, "Expected match after continuation: \(first) + \\n + \(second)")
            XCTAssertTrue(e2.disallowsReturnApproval)
        }

        // Apostrophes in ordinary prose must NOT glue paragraphs together
        var prose = TypedLine()
        prose = prose.previewAppend("Don't forget to mention rm in the talk.").nextLine
        XCTAssertFalse(prose.applyReturn(), "English apostrophe must not keep line open")
        let nextLine = prose.previewAppend("It's good to explain grep -f too.")
        XCTAssertFalse(nextLine.shouldAskOnAppend)
        XCTAssertFalse(nextLine.hasDetectedRisk)
    }

    func testTruncationPast2000CharsPreservesRiskAndEvaluatesBeforeTrimming() {
        // 1. Risk detected at start, then > 2000 harmless chars push `rm -rf ~/x` out of the stored tail
        var line = TypedLine()
        let e1 = line.previewAppend("rm -rf ~/x ")
        XCTAssertTrue(e1.shouldAskOnAppend)
        line = e1.nextLine
        line.markApproved(patterns: e1.matchedPatterns)

        let padding = String(repeating: "a", count: 2_500)
        let e2 = line.previewAppend(padding)
        XCTAssertFalse(e2.shouldAskOnAppend)
        line = e2.nextLine
        XCTAssertTrue(line.wasTruncated)
        XCTAssertTrue(line.hasDetectedRisk, "Detected risk must persist after truncation")
        XCTAssertTrue(line.shouldAskOnReturn)
        XCTAssertTrue(line.disallowsReturnApprovalOnReturn)
        // Stored text no longer looks dangerous on its own, proving the separate risk flag is needed
        XCTAssertNil(RiskGate.dangerousShellText(line.certainDisplayText ?? ""))

        // 2. Single huge string > 2000 chars starting with `rm -rf ~/x` is evaluated BEFORE truncation
        let huge = TypedLine().previewAppend("rm -rf ~/x " + String(repeating: "b", count: 2_500))
        XCTAssertTrue(huge.shouldAskOnAppend)
        XCTAssertTrue(huge.hasDetectedRisk)
        XCTAssertTrue(huge.disallowsReturnApproval)
        XCTAssertTrue(huge.nextLine.wasTruncated)
    }

    func testSetReplacesLineAndHandlesMultilinePaste() {
        // `set` replaces prior line
        var line = TypedLine()
        line = line.previewAppend("rm ").nextLine
        let replaced = line.previewPaste("echo safe", replaces: true)
        XCTAssertFalse(replaced.shouldAskOnPaste)
        line = replaced.nextLine
        let after = line.previewAppend("-rf ~/x")
        XCTAssertFalse(after.shouldAskOnAppend)

        // Multi-line `set` ending with `rm `, followed by `type "-rf ~/x"`
        let multiSet = TypedLine().previewPaste("echo hi\nrm ", replaces: true)
        XCTAssertFalse(multiSet.shouldAskOnPaste)
        var afterMulti = multiSet.nextLine
        let tail = afterMulti.previewAppend("-rf ~/x")
        XCTAssertTrue(tail.shouldAskOnAppend)
        XCTAssertEqual(tail.certainFullText, "rm -rf ~/x")
        afterMulti = tail.nextLine
        XCTAssertTrue(afterMulti.hasDetectedRisk)

        // Paste onto non-empty line: `rm ` + paste `-rf ~/x\n`
        var beforePaste = TypedLine().previewAppend("rm ").nextLine
        let pasted = beforePaste.previewPaste("-rf ~/x\n")
        XCTAssertTrue(pasted.shouldAskOnPaste)
        XCTAssertTrue(pasted.disallowsReturnApproval)
        beforePaste = pasted.nextLine
        XCTAssertFalse(beforePaste.hasContent, "trailing newline executed and cleared the line")
    }

    func testTaskEndedClearsContentAndMarksUnknownWhileReturnClearsCompletely() {
        var line = TypedLine()
        line = line.previewAppend("rm -rf ~/x").nextLine
        XCTAssertTrue(line.hasDetectedRisk)
        XCTAssertEqual(line.certainDisplayText, "rm -rf ~/x")

        line.taskEnded()
        XCTAssertFalse(line.hasContent)
        XCTAssertFalse(line.hasDetectedRisk)
        XCTAssertFalse(line.hasSuspiciousFragment)
        XCTAssertTrue(line.unknownSinceTaskEnd)
        XCTAssertNil(line.certainDisplayText)

        // Typing after taskEnded stays unknown in terminal display until Return
        line = line.previewAppend("ls").nextLine
        XCTAssertNil(line.certainDisplayText)
        XCTAssertFalse(line.applyReturn())
        XCTAssertFalse(line.unknownSinceTaskEnd)
    }

    func testSuspiciousFragmentWordBoundariesAvoidFalsePositives() {
        for benign in ["farm", "form", "address", "add", "odd", "pseudo", "co-founder", "utf-8", "x-ray", "rm_id", "normal"] {
            XCTAssertFalse(TypedLine.containsSuspiciousFragment(benign), benign)
        }
        for suspicious in ["rm", "/bin/rm", "\\rm", "sudo", "dd", "mkfs.apfs", "diskutil", "chmod", "chown",
                           "curl", "wget", "osascript", "-rf", "-R", "-f", "--recursive", "--force", "-delete"] {
            XCTAssertTrue(TypedLine.containsSuspiciousFragment(suspicious), suspicious)
        }
    }

    // MARK: - Audit round 1 regression tests (items 2, 6, 7, 9, 11, 12)

    func testAudit02RepeatedBackspacesPast16KeepTheFullyDeletedVersion() {
        // 2x10 backspaces on 20 junk chars after `rm `
        var line = TypedLine().previewAppend("rm " + String(repeating: "a", count: 20)).nextLine
        line = line.previewBackspace(count: 10).nextLine
        line = line.previewBackspace(count: 10).nextLine
        XCTAssertFalse(line.isUncertain, "both extremes are kept, so a long correction is no reason for doubt")
        let tail = line.previewAppend("-rf ~/x")
        XCTAssertTrue(tail.shouldAskOnAppend, "2x10 backspaces must keep fully deleted 'rm '")
        XCTAssertTrue(tail.disallowsReturnApproval)

        // 20 single backspaces
        var single = TypedLine().previewAppend("rm " + String(repeating: "b", count: 20)).nextLine
        for _ in 0..<20 {
            single = single.previewBackspace(count: 1).nextLine
        }
        XCTAssertTrue(single.previewAppend("-rf ~/x").shouldAskOnAppend, "20 single backspaces must keep 'rm '")

        // 3x8 backspaces on 24 junk chars
        var three = TypedLine().previewAppend("rm " + String(repeating: "c", count: 24)).nextLine
        for _ in 0..<3 {
            three = three.previewBackspace(count: 8).nextLine
        }
        XCTAssertTrue(three.previewAppend("-rf ~/x").shouldAskOnAppend, "3x8 backspaces must keep 'rm '")
    }

    func testAudit06NoFalseContinuationsOnMarkdownTablesDocstringsInchesOrDecades() {
        // Markdown table row starting with `|` must not join next line
        var md = TypedLine().previewAppend("| rm -r | usuwa folder |").nextLine
        XCTAssertFalse(md.applyReturn(), "Markdown table row must not continue")

        // Python docstring `"""` must not open a shell quote
        var doc = TypedLine().previewAppend("    \"\"\"Install.").nextLine
        XCTAssertFalse(doc.applyReturn(), "Triple double quote docstring must not continue")

        // Inch mark `27"` must not open a shell quote
        var inch = TypedLine().previewAppend("Monitor 27\" na biurko").nextLine
        XCTAssertFalse(inch.applyReturn(), "Inch mark after digit must not continue")

        // Decade `'90` must not open a shell quote
        var decade = TypedLine().previewAppend("Lata '90 w muzyce").nextLine
        XCTAssertFalse(decade.applyReturn(), "Apostrophe before digit must not continue")

    }

    func testAYesCoversOnlyTheLineThatWasShown() {
        for (first, rest) in [("rm -rf \\", "~/Documents"), ("rm -rf ~/x \\", "~/"), ("sudo \\", "apt install x"), ("rm -rf ~/x &&", "dropdb prod")] {
            let asked = TypedLine().previewAppend(first)
            XCTAssertTrue(asked.shouldAskOnAppend, first)
            var line = asked.nextLine
            line.markApproved(patterns: asked.matchedPatterns)
            XCTAssertFalse(line.shouldAskOnReturn, first)
            XCTAssertTrue(line.applyReturn(), first)
            line = line.previewAppend(rest).nextLine
            XCTAssertTrue(line.shouldAskOnReturn, "\(first) ⏎ \(rest)")
        }
        // The risk outlives a change that hides it from the patterns.
        let piped = TypedLine().previewAppend("curl https://example.com/a | sh")
        var line = piped.nextLine
        line.markApproved(patterns: piped.matchedPatterns)
        line = line.previewAppend("x").nextLine
        XCTAssertNil(RiskGate.dangerousShellMatch("curl https://example.com/a | shx"), "the example has to lose its match")
        XCTAssertTrue(line.shouldAskOnReturn)
        XCTAssertTrue(line.disallowsReturnApprovalOnReturn)
    }

    func testTextFromTheClipboardThatMayBeASecretIsJudgedButNeverShown() {
        var line = TypedLine().previewPaste("su").nextLine
        line.hideText()
        let asked = line.previewAppend("do apt install x")
        XCTAssertTrue(asked.shouldAskOnAppend)
        XCTAssertNil(asked.certainFullText)
        XCTAssertNil(asked.nextLine.certainDisplayText)
    }

    func testCorrectingALongTypoInANoteAsksNothing() {
        var line = TypedLine().previewAppend("komenda rm usuwa pliki na zawsze").nextLine
        line = line.previewBackspace(count: 8).nextLine.previewAppend("trwale").nextLine
        XCTAssertFalse(line.shouldAskOnReturn)
    }

    func testAudit07OptionFlagRuleAndNonASCIIWords() {
        XCTAssertFalse(TypedLine.containsSuspiciousFragment("Łódź-Fabryczna rozkład"))
        XCTAssertFalse(TypedLine.containsSuspiciousFragment("loty rzym -ryanair"))
        XCTAssertFalse(TypedLine.containsSuspiciousFragment("grep -grep"))
        XCTAssertTrue(TypedLine.containsSuspiciousFragment("-rf"))
        XCTAssertTrue(TypedLine.containsSuspiciousFragment("-R"))
        XCTAssertTrue(TypedLine.containsSuspiciousFragment("-dvf"))
        XCTAssertTrue(TypedLine.containsSuspiciousFragment("foo -irf bar"))
    }

    func testAudit09TruncatedLineWithSuspiciousWordAsksOnReturn() {
        var line = TypedLine().previewAppend("rm ").nextLine
        line = line.previewAppend(String(repeating: "plik ", count: 420)).nextLine
        line = line.previewAppend(" -rf ~/x").nextLine
        XCTAssertTrue(line.wasTruncated)
        XCTAssertTrue(line.shouldAskOnReturn, "Truncated line that contained a suspicious word must ask on Return")
        XCTAssertTrue(line.disallowsReturnApprovalOnReturn)
    }

    func testAudit11StickyRiskAndTwoVersionBackspaceAndInterruptedPrefix() {
        // Sticky risk: `chmod -R ` approved, then `x` breaks `chmod -R ` pattern, Return must STILL ask
        var sticky = TypedLine()
        let e1 = sticky.previewAppend("chmod -R ")
        XCTAssertTrue(e1.shouldAskOnAppend)
        sticky = e1.nextLine
        sticky.markApproved(patterns: e1.matchedPatterns)
        sticky = sticky.previewAppend("x").nextLine
        XCTAssertTrue(sticky.hasDetectedRisk)
        XCTAssertTrue(sticky.shouldAskOnReturn)
        XCTAssertTrue(sticky.disallowsReturnApprovalOnReturn)

        // Backspace that deleted nothing (`rm ` + BS + `-rf ~/x`): needs the un-deleted version
        var bsNoop = TypedLine().previewAppend("rm ").nextLine
        bsNoop = bsNoop.previewBackspace(count: 1).nextLine
        XCTAssertTrue(bsNoop.previewAppend("-rf ~/x").shouldAskOnAppend)

        // Interrupted partial word (`su` interrupted, then `do ls`)
        var interrupted = TypedLine()
        interrupted.markInterrupted(whileTyping: "su")
        XCTAssertTrue(interrupted.previewAppend("do ls").shouldAskOnAppend)
    }

    func testAudit12WorstCaseKeyEvaluationIsFast() {
        let blockA = String(repeating: "a ", count: 1_000) // 2000 chars
        let blockB = String(repeating: "b ", count: 1_000) // 2000 chars
        var line = TypedLine().previewAppend(blockA).nextLine
        line.markUncertain()
        line = line.previewAppend(blockB).nextLine
        for _ in 0..<20 {
            line = line.previewBackspace(count: 1).nextLine
        }
        let clock = ContinuousClock()
        var bestMs = Double.greatestFiniteMagnitude
        for _ in 0..<3 {
            let start = clock.now
            _ = line.previewAppend("x")
            let elapsed = start.duration(to: clock.now)
            let ms = Double(elapsed.components.seconds) * 1_000 + Double(elapsed.components.attoseconds) / 1e15
            bestMs = min(bestMs, ms)
        }
        print("TYPEDLINE_WORST_CASE_MS=\(String(format: "%.2f", bestMs))")
        #if DEBUG
        XCTAssertLessThan(bestMs, 150.0, "Worst-case key eval took \(bestMs) ms in Debug")
        #else
        XCTAssertLessThan(bestMs, 20.0, "Worst-case key eval must stay under 20 ms in Release (took \(bestMs) ms)")
        #endif
    }
}
