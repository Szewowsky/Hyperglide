import Foundation
import XCTest
@testable import GlideCore

final class SkillDocumentTests: XCTestCase {
    private let validSample = """
    ---
    name: youtube-studio
    description: Przygotowuje tytuł, miniaturę i tagi w YouTube Studio. Użyj, gdy użytkownik chce uzupełnić dane filmu przed publikacją.
    ---

    1. Ustal, o który film i materiały chodzi.
    2. Pokaż wybrane materiały użytkownikowi.
    3. Uzupełnij tytuł, miniaturę i tagi.
    4. Pozostaw zapisanie zmian lub publikację użytkownikowi.
    """

    func testValidStandardSkillParsesCleanly() throws {
        let doc = try SkillDocument.parse(markdown: validSample, expectedFolderName: "youtube-studio")
        XCTAssertEqual(doc.name, "youtube-studio")
        XCTAssertTrue(doc.description.hasPrefix("Przygotowuje tytuł"))
        XCTAssertTrue(doc.body.contains("4. Pozostaw zapisanie"))
        XCTAssertNil(doc.license)
        XCTAssertNil(doc.compatibility)
        XCTAssertTrue(doc.metadata.isEmpty)
        XCTAssertNil(doc.allowedTools)
        XCTAssertFalse(doc.hasHiddenContent)
        XCTAssertEqual(doc.htmlCommentCount, 0)
        XCTAssertEqual(doc.yamlCommentCount, 0)
    }

    func testPreservesOptionalStandardFieldsAndMetadata() throws {
        let sample = """
        ---
        name: release-notes
        description: Drafts release notes from commits.
        license: MIT
        compatibility: macOS 14+
        metadata:
          author: Example Author
          version: "1.2"
        allowed-tools: Read Grep
        ---

        Summarize notable changes clearly.
        """
        let doc = try SkillDocument.parse(markdown: sample, expectedFolderName: "release-notes")
        XCTAssertEqual(doc.license, "MIT")
        XCTAssertEqual(doc.compatibility, "macOS 14+")
        XCTAssertEqual(doc.metadata["author"], "Example Author")
        XCTAssertEqual(doc.metadata["version"], "1.2")
        XCTAssertEqual(doc.authorDisplay, "Example Author")
        XCTAssertEqual(doc.allowedTools, "Read Grep")
    }

    func testSupportsCRLFAndFoldedDescription() throws {
        let sample = "---\r\nname: folded-desc\r\ndescription: >-\r\n  First line\r\n  second line.\r\n---\r\n\r\nDo the work.\r\n"
        let doc = try SkillDocument.parse(markdown: sample)
        XCTAssertEqual(doc.name, "folded-desc")
        XCTAssertEqual(doc.description, "First line second line.")
        XCTAssertEqual(doc.body, "Do the work.")
    }

    func testRejectsInvalidNamesAndFolderMismatch() {
        let invalidNames = [
            "",
            "UpperCase",
            "with_underscore",
            "double--hyphen",
            "-leading",
            "trailing-",
            "has space",
            "has/slash",
            "polskie-ą",
            String(repeating: "a", count: 65),
        ]
        for bad in invalidNames {
            XCTAssertThrowsError(try SkillDocument.validateName(bad), "Expected failure for name '\(bad)'")
        }

        let md = "---\nname: alpha\ndescription: Valid.\n---\nBody."
        XCTAssertThrowsError(try SkillDocument.parse(markdown: md, expectedFolderName: "beta")) { error in
            XCTAssertEqual(error as? SkillDocumentError, .nameFolderMismatch(declared: "alpha", folder: "beta"))
        }

        // Quoted spaces in name must not be silently trimmed into a valid name.
        XCTAssertThrowsError(try SkillDocument.parse(markdown: "---\nname: \" alpha \"\ndescription: Valid.\n---\nBody."))
    }

    func testRejectsMissingOrOversizedDescriptionAndEmptyBody() {
        XCTAssertThrowsError(try SkillDocument.parse(markdown: "---\nname: alpha\n---\nBody.")) { error in
            XCTAssertEqual(error as? SkillDocumentError, .missingDescription)
        }
        let longDesc = String(repeating: "d", count: 1025)
        XCTAssertThrowsError(try SkillDocument.parse(markdown: "---\nname: alpha\ndescription: \(longDesc)\n---\nBody.")) { error in
            XCTAssertEqual(error as? SkillDocumentError, .descriptionTooLong(length: 1025, limit: 1024))
        }
        XCTAssertThrowsError(try SkillDocument.parse(markdown: "---\nname: alpha\ndescription: OK\n---\n   \n")) { error in
            XCTAssertEqual(error as? SkillDocumentError, .emptyBody)
        }
    }

    func testRejectsMissingUnclosedAndDuplicateFrontmatter() {
        XCTAssertThrowsError(try SkillDocument.parse(markdown: "Just markdown.")) { error in
            XCTAssertEqual(error as? SkillDocumentError, .missingFrontmatter)
        }
        XCTAssertThrowsError(try SkillDocument.parse(markdown: "---\nname: alpha\ndescription: OK\nBody")) { error in
            XCTAssertEqual(error as? SkillDocumentError, .unclosedFrontmatter)
        }
        XCTAssertThrowsError(try SkillDocument.parse(markdown: "---\nname: alpha\nname: beta\ndescription: OK\n---\nBody")) { error in
            XCTAssertEqual(error as? SkillDocumentError, .duplicateFrontmatterKey("name"))
        }
    }

    func testEnforcesInstructionSizeLimit() {
        let oversized = "---\nname: huge\ndescription: OK\n---\n" + String(repeating: "x", count: SkillLimits.maxInstructionBytes)
        XCTAssertThrowsError(try SkillDocument.parse(markdown: oversized)) { error in
            guard case .instructionTooLarge(_, let limit) = error as? SkillDocumentError else {
                return XCTFail("Expected instructionTooLarge, got \(error)")
            }
            XCTAssertEqual(limit, SkillLimits.maxInstructionBytes)
        }
    }

    // MARK: - B5: YAML quoting and strict rejection of unsupported constructs

    func testBuildMarkdownAlwaysQuotesNameDescriptionAndSpecialControlValues() throws {
        let numeric = try SkillDocument.buildMarkdown(
            name: "123",
            description: "true",
            instructions: "Run safely."
        )
        XCTAssertTrue(numeric.contains("name: \"123\""))
        XCTAssertTrue(numeric.contains("description: \"true\""))
        let parsedNumeric = try SkillDocument.parse(markdown: numeric, expectedFolderName: "123")
        XCTAssertEqual(parsedNumeric.name, "123")
        XCTAssertEqual(parsedNumeric.description, "true")

        let trickyDescription = "Handles: \"x\" #tags\tline\u{0007}bell\u{001B}esc\u{200B}zwsp"
        let built = try SkillDocument.buildMarkdown(
            name: "my-skill-1",
            description: trickyDescription,
            instructions: "Step 1: Read.\nStep 2: Stop before saving."
        )
        XCTAssertTrue(built.contains("name: \"my-skill-1\""))
        XCTAssertFalse(built.contains("\u{0007}"))
        XCTAssertFalse(built.contains("\u{001B}"))
        XCTAssertFalse(built.contains("\u{200B}"))
        let parsed = try SkillDocument.parse(markdown: built, expectedFolderName: "my-skill-1")
        XCTAssertEqual(parsed.name, "my-skill-1")
        XCTAssertEqual(parsed.description, trickyDescription)
        XCTAssertEqual(parsed.body, "Step 1: Read.\nStep 2: Stop before saving.")

        // Also quotes false / null / ~ descriptions.
        for literal in ["false", "null", "~", "yes", "no", "123", "0x10"] {
            let md = try SkillDocument.buildMarkdown(name: "lit-test", description: literal, instructions: "Body.")
            XCTAssertTrue(md.contains("description: \"\(literal)\""))
            let doc = try SkillDocument.parse(markdown: md)
            XCTAssertEqual(doc.description, literal)
        }
    }

    func testRejectsUnsupportedYAMLWithoutTruncating() {
        let unsupportedCases: [(String, String)] = [
            ("multiline plain", "---\nname: alpha\ndescription: first line\n  second line\n---\nBody."),
            ("folded keep >+", "---\nname: alpha\ndescription: >+\n  line\n---\nBody."),
            ("literal keep |+", "---\nname: alpha\ndescription: |+\n  line\n---\nBody."),
            ("indent indicator |2", "---\nname: alpha\ndescription: |2\n  line\n---\nBody."),
            ("indent + strip >2-", "---\nname: alpha\ndescription: >2-\n  line\n---\nBody."),
            ("trailing text after >-", "---\nname: alpha\ndescription: >- extra\n  line\n---\nBody."),
            ("flow array", "---\nname: alpha\ndescription: [a, b]\n---\nBody."),
            ("flow map", "---\nname: alpha\ndescription: {a: 1}\n---\nBody."),
            ("anchor", "---\nname: alpha\ndescription: &a text\n---\nBody."),
            ("alias", "---\nname: alpha\ndescription: *a\n---\nBody."),
            ("tag", "---\nname: alpha\ndescription: !!str hello\n---\nBody."),
            ("list item", "---\nname: alpha\n- item\ndescription: ok\n---\nBody."),
            ("complex key", "---\nname: alpha\n? key\ndescription: ok\n---\nBody."),
            ("merge key", "---\nname: alpha\n<<: *a\ndescription: ok\n---\nBody."),
            ("tab indent", "---\nname: alpha\ndescription: >-\n\tline\n---\nBody."),
            ("unclosed double quote", "---\nname: alpha\ndescription: \"unclosed\n---\nBody."),
            ("unclosed single quote", "---\nname: alpha\ndescription: 'unclosed\n---\nBody."),
            ("trailing junk after quote", "---\nname: alpha\ndescription: \"ok\" junk\n---\nBody."),
            ("invalid escape", "---\nname: alpha\ndescription: \"bad\\q\"\n---\nBody."),
            ("nested map under name", "---\nname:\n  sub: alpha\ndescription: ok\n---\nBody."),
            ("nested map under description", "---\nname: alpha\ndescription:\n  sub: value\n---\nBody."),
            ("duplicate metadata key", "---\nname: alpha\ndescription: ok\nmetadata:\n  a: one\n  a: two\n---\nBody."),
            ("unquoted numeric name", "---\nname: 123\ndescription: ok\n---\nBody."),
            ("unquoted boolean description", "---\nname: alpha\ndescription: true\n---\nBody."),
            ("unquoted null description", "---\nname: alpha\ndescription: null\n---\nBody."),
            ("unquoted tilde description", "---\nname: alpha\ndescription: ~\n---\nBody."),
            ("unquoted numeric description", "---\nname: alpha\ndescription: 123\n---\nBody."),
            ("unquoted mapping colon in description", "---\nname: alpha\ndescription: key: value\n---\nBody."),
        ]

        for (label, markdown) in unsupportedCases {
            XCTAssertThrowsError(try SkillDocument.parse(markdown: markdown), "Expected rejection for \(label)")
        }
    }

    func testPlainQuotesAndCombiningMarksCannotConcealYAMLComments() throws {
        for value in ["Don't save", "Ekran 5\" x", "'Don''t save'"] {
            let doc = try SkillDocument.parse(markdown: "---\nname: test\ndescription: \(value) #\u{301} note\n---\nBody")
            XCTAssertFalse(doc.description.contains("note"))
            XCTAssertEqual(doc.yamlCommentCount, 1)
            XCTAssertTrue(doc.reviewMarkdown.contains("[YAML-COMMENT #\u{301} note]"))
        }
        let folded = try SkillDocument.parse(markdown: "---\nname: test\ndescription: >-\n  first\n\n  second\n---\nBody")
        XCTAssertEqual(folded.description, "first\nsecond")
        let generated = try SkillDocument.buildMarkdown(name: "test", description: "x\u{200B}y", instructions: "Body")
        XCTAssertTrue(try SkillDocument.parse(markdown: generated).hasHiddenContent)
        XCTAssertTrue(SkillLocalAssignments(apps: ["a\u{00a0}b"]).hasHiddenContent)
        XCTAssertEqual(SkillLocalAssignments.parseList("first\r\nsecond"), ["first", "second"])
    }

    func testUnsupportedKeysAndScalarsAreRejectedBeforeReview() {
        for extra in ["&x name: evil", "!!str name: evil", "!!str description: hidden", "metadata:\n  !tag author: other"] {
            XCTAssertThrowsError(try SkillDocument.parse(markdown: "---\nname: safe\ndescription: Test\n\(extra)\n---\nBody"))
        }
        for name in ["2026-12-26", "\u{00a0}safe", "|\n  safe"] {
            XCTAssertThrowsError(try SkillDocument.parse(markdown: "---\nname: \(name)\ndescription: Test\n---\nBody"))
        }
        for line in ["description:\ttext", "description: -\ttext", "description: ]text"] {
            XCTAssertThrowsError(try SkillDocument.parse(markdown: "---\nname: safe\n\(line)\n---\nBody"))
        }
    }

    func testUnicodeLineBreaksCannotIntroduceAnotherYAMLKey() throws {
        for separator in ["\u{85}", "\u{2028}", "\u{2029}"] {
            for header in ["description: Test\n# note", "description: |\n  Test"] {
                let source = "---\nname: good\n\(header)\(separator)name: evil\n---\nBody"
                XCTAssertThrowsError(try SkillDocument.parse(markdown: source)) { error in
                    XCTAssertEqual(error as? SkillDocumentError, .unsupportedYAML(lineNumber: 4))
                }
            }
            let source = "---\nname: good\ndescription: Test\n---\nBody\(separator)more"
            let document = try SkillDocument.parse(markdown: source)
            XCTAssertTrue(document.hasHiddenContent)
            XCTAssertEqual(document.rawMarkdown, source)
        }
    }

    func testYAMLIndicatorsAreScalarsAndEscapedKeysTriggerReview() throws {
        let start = "---\nname: test\ndescription: "
        let end = "\n---\nBody"
        for indicator in ["&", "*", "!"] {
            XCTAssertThrowsError(try SkillDocument.parse(markdown: start + indicator + "\u{301}x" + end))
        }
        let quoted = try SkillDocument.parse(markdown: start + "\"\u{301}x\\u200By\"" + end)
        XCTAssertEqual(quoted.description, "\u{301}x\u{200B}y")
        XCTAssertTrue(quoted.hasHiddenContent)
        let key = try SkillDocument.parse(markdown: start + "Test\n\"x\\u200By\": z" + end)
        XCTAssertTrue(key.hasHiddenContent)
    }

    func testHandlesInlineYAMLCommentsOutsideQuotesOnly() throws {
        let md = """
        ---
        # header comment
        name: comment-test
        description: "Keep #not-a-comment" # real inline comment
        ---

        # Markdown Heading Is Not A YAML Comment
        Body text.
        """
        let doc = try SkillDocument.parse(markdown: md)
        XCTAssertEqual(doc.description, "Keep #not-a-comment")
        XCTAssertEqual(doc.yamlCommentCount, 2)
        XCTAssertEqual(doc.htmlCommentCount, 0)
        XCTAssertTrue(doc.hasHiddenContent)
        XCTAssertTrue(doc.reviewMarkdown.contains("[YAML-COMMENT # header comment]"))
        XCTAssertTrue(doc.reviewMarkdown.contains("[YAML-COMMENT # real inline comment]"))
        XCTAssertFalse(doc.reviewMarkdown.contains("[YAML-COMMENT #not-a-comment"))
        XCTAssertFalse(doc.reviewMarkdown.contains("[YAML-COMMENT # Markdown Heading"))
    }

    // MARK: - B4: Invisible Unicode characters, HTML comments, YAML comments

    func testDetectsAndMarksInvisibleUnicodeRangesAndComments() throws {
        let scalars: [(String, Unicode.Scalar)] = [
            ("NUL (Cc)", "\u{0000}"),
            ("BEL (Cc)", "\u{0007}"),
            ("ESC (Cc)", "\u{001B}"),
            ("DEL (Cc)", "\u{007F}"),
            ("NEL (Cc)", "\u{0085}"),
            ("SHY (Cf/DefaultIgnorable)", "\u{00AD}"),
            ("CGJ (DefaultIgnorable)", "\u{034F}"),
            ("ALM (Cf)", "\u{061C}"),
            ("Hangul filler", "\u{3164}"),
            ("Halfwidth filler", "\u{FFA0}"),
            ("MVS", "\u{180E}"),
            ("ZWSP (Cf)", "\u{200B}"),
            ("RLO (Cf)", "\u{202E}"),
            ("LRI (Cf)", "\u{2066}"),
            ("Line separator (Zl)", "\u{2028}"),
            ("Paragraph separator (Zp)", "\u{2029}"),
            ("Braille blank", "\u{2800}"),
            ("BOM (Cf)", "\u{FEFF}"),
            ("Variation selector", "\u{FE0F}"),
            ("Variation selector supp", "\u{E0100}"),
            ("Tag char", "\u{E0061}"),
        ]

        for (label, scalar) in scalars {
            XCTAssertTrue(SkillDocument.isInvisibleOrControl(scalar), "Expected invisible/control detection for \(label)")
            let marked = SkillDocument.markInvisibleCharacters(in: "a\(scalar)b")
            let expectedMarker = String(format: "[U+%04X]", scalar.value)
            XCTAssertEqual(marked, "a\(expectedMarker)b", "Unexpected marker for \(label)")
        }

        // Tab, LF, CR remain permitted and unmarked.
        XCTAssertFalse(SkillDocument.isInvisibleOrControl("\t"))
        XCTAssertFalse(SkillDocument.isInvisibleOrControl("\n"))
        XCTAssertFalse(SkillDocument.isInvisibleOrControl("\r"))

        let hidden = """
        ---
        # stealth yaml
        name: "hidden-check"
        description: "Safe\u{200B}desc\u{2800}here"
        metadata:
          author: "Bad\u{202E}Author"
        ---
        Line\u{200B}one\u{2028}two\u{E0061}three
        <!-- hidden prompt -->
        <!-- unclosed
        """
        let doc = try SkillDocument.parse(markdown: hidden)
        XCTAssertTrue(doc.hasHiddenContent)
        XCTAssertEqual(doc.htmlCommentCount, 2)
        XCTAssertEqual(doc.yamlCommentCount, 1)
        XCTAssertEqual(doc.commentCount, 3)
        XCTAssertTrue(doc.reviewMarkdown.contains("[U+200B]"))
        XCTAssertTrue(doc.reviewMarkdown.contains("[U+2800]"))
        XCTAssertTrue(doc.reviewMarkdown.contains("[U+202E]"))
        XCTAssertTrue(doc.reviewMarkdown.contains("[U+2028]"))
        XCTAssertTrue(doc.reviewMarkdown.contains("[U+E0061]"))
        XCTAssertTrue(doc.reviewMarkdown.contains("[HTML-COMMENT <!-- hidden prompt -->]"))
        XCTAssertTrue(doc.reviewMarkdown.contains("[HTML-COMMENT <!-- unclosed"))
        XCTAssertTrue(doc.reviewMarkdown.contains("[YAML-COMMENT # stealth yaml]"))

        // Original raw bytes and parsed fields remain preserved untouched.
        XCTAssertTrue(doc.rawMarkdown.contains("\u{200B}"))
        XCTAssertTrue(doc.description.contains("\u{200B}"))
        XCTAssertEqual(SkillDocument.markInvisibleCharacters(in: doc.description), "Safe[U+200B]desc[U+2800]here")
        XCTAssertEqual(SkillDocument.markInvisibleCharacters(in: doc.authorDisplay ?? ""), "Bad[U+202E]Author")
    }

    // MARK: - Paths, Manifest & Revision Integrity (incl. author & approvedAt)

    func testPathValidatorBlocksTraversalAbsoluteAndCollisions() throws {
        XCTAssertEqual(try SkillPathValidator.validateRelativePath("references/guide.md"), "references/guide.md")
        for bad in ["/\u{301}file", "../\u{301}file", "a/../\u{301}file", "a\\\u{301}file"] {
            XCTAssertThrowsError(try SkillPathValidator.validateRelativePath(bad))
        }
        for bad in ["", "/etc/passwd", "../escape", "a/../b", "a/./b", "a\\b", "a//b", "bad\0name", "tab\tname", "line\nbreak"] {
            XCTAssertThrowsError(try SkillPathValidator.validateRelativePath(bad), "Expected failure for '\(bad)'")
        }
        XCTAssertThrowsError(try SkillPathValidator.validateUniquePaths(["SKILL.md", "skill.md"])) { error in
            guard case .pathCollision = error as? SkillDocumentError else {
                return XCTFail("Expected pathCollision, got \(error)")
            }
        }
    }

    func testManifestAndRevisionDigestBindFolderAssignmentsAuthorAndDate() throws {
        let dataV1 = Data(validSample.utf8)
        let manifest = try SkillFolderManifest.compute(files: [("SKILL.md", dataV1)])
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        let rev1 = SkillRevisionRecord(
            skillName: "youtube-studio",
            revision: 1,
            manifest: manifest,
            assignments: .empty,
            approvedAt: baseDate
        )
        XCTAssertEqual(rev1.author, SkillRevisionRecord.localAuthor)
        XCTAssertTrue(rev1.hasConsistentInternalDigests)

        let changedAssignments = SkillLocalAssignments(requiredData: ["title"], apps: ["Safari"])
        let revWithAssignments = SkillRevisionRecord(
            skillName: "youtube-studio",
            revision: 1,
            manifest: manifest,
            assignments: changedAssignments,
            approvedAt: baseDate
        )
        XCTAssertEqual(rev1.folderDigest, revWithAssignments.folderDigest)
        XCTAssertNotEqual(rev1.assignmentsDigest, revWithAssignments.assignmentsDigest)
        XCTAssertNotEqual(rev1.combinedDigest, revWithAssignments.combinedDigest)

        let revDifferentAuthor = SkillRevisionRecord(
            skillName: "youtube-studio",
            revision: 1,
            manifest: manifest,
            assignments: .empty,
            approvedAt: baseDate,
            author: "someone-else"
        )
        XCTAssertNotEqual(rev1.combinedDigest, revDifferentAuthor.combinedDigest)

        let revDifferentDate = SkillRevisionRecord(
            skillName: "youtube-studio",
            revision: 1,
            manifest: manifest,
            assignments: .empty,
            approvedAt: Date(timeIntervalSince1970: 1_700_000_060)
        )
        XCTAssertNotEqual(rev1.combinedDigest, revDifferentDate.combinedDigest)

        // Parse list trims, splits commas/newlines, removes empties and duplicates preserving order.
        XCTAssertEqual(
            SkillLocalAssignments.parseList(" title, tags\n\n title, thumbnail , "),
            ["title", "tags", "thumbnail"]
        )
    }

    func testManifestEnforcesFileCountAndTotalByteLimits() {
        let files = (0...SkillLimits.maxFiles).map { ("file-\($0).txt", Data([1])) }
        XCTAssertThrowsError(try SkillFolderManifest.compute(files: files)) { error in
            guard case .tooManyFiles = error as? SkillDocumentError else {
                return XCTFail("Expected tooManyFiles, got \(error)")
            }
        }
    }
}
