import GlideCore
import XCTest

final class SkillInvocationTests: XCTestCase {
    private let ytStudio = SkillSlashCandidate(
        name: "youtube-studio",
        description: "Przygotuj tytuł, tagi i miniaturę",
        revision: 2,
        combinedDigest: "digest-yt-studio-v2"
    )
    private let ytShorts = SkillSlashCandidate(
        name: "youtube-shorts",
        description: "Krótki opis dla pionowego filmu",
        revision: 1,
        combinedDigest: "digest-yt-shorts-v1"
    )
    private let notesExport = SkillSlashCandidate(
        name: "notes-export",
        description: "Export local notes",
        revision: 3,
        combinedDigest: "digest-notes-v3"
    )
    private let noteTaking = SkillSlashCandidate(
        name: "note-taking",
        description: "Take structured notes",
        revision: 1,
        combinedDigest: "digest-note-taking-v1"
    )
    private let shelfTools = SkillSlashCandidate(
        name: "shelf-tools",
        description: "Organize approved references",
        revision: 1,
        combinedDigest: "digest-shelf-tools-v1"
    )

    private var all: [SkillSlashCandidate] { [ytStudio, ytShorts, notesExport, noteTaking, shelfTools] }

    func testSlashFilterOrdersPrefixBeforeNameAndDescriptionAndHidesPaths() {
        XCTAssertEqual(SkillInvocationParser.filter(all, forInput: "/").map(\.name),
                       ["note-taking", "notes-export", "shelf-tools", "youtube-shorts", "youtube-studio"])
        XCTAssertEqual(SkillInvocationParser.filter(all, forInput: "/you").map(\.name),
                       ["youtube-shorts", "youtube-studio"])
        XCTAssertEqual(SkillInvocationParser.filter(all, forInput: "/miniatur").map(\.name),
                       ["youtube-studio"])
        XCTAssertEqual(SkillInvocationParser.filter(all, forInput: "/youtube-st opis z /tmp/a").map(\.name),
                       ["youtube-studio"])

        for path in ["/Users/example/SKILL.md", "/tmp/script.sh", "/etc/passwd", "/a/b", "/./x", "/../x", "/~/doc", "/foo.md"] {
            XCTAssertTrue(SkillInvocationParser.filter(all, forInput: path).isEmpty, "Path must not filter to skills: \(path)")
            XCTAssertEqual(SkillInvocationParser.resolve(path, candidates: all), .refused(.path), "Path must be refused: \(path)")
        }
    }

    func testSlashAutocompletePreservesTrailingArgumentsVerbatim() {
        XCTAssertEqual(SkillInvocationParser.autocomplete(ytStudio, in: "/you"), "/youtube-studio ")
        XCTAssertEqual(
            SkillInvocationParser.autocomplete(ytStudio, in: "/you tytuł: „Test / 1” zapisz i opublikuj"),
            "/youtube-studio tytuł: „Test / 1” zapisz i opublikuj"
        )
        XCTAssertEqual(
            SkillInvocationParser.autocomplete(ytStudio, in: "  /you argumenty"),
            "  /youtube-studio argumenty"
        )
    }

    func testSlashResolutionRejectsTyposPathsShelfRefsAndAmbiguousPrefixesAndHonorsExplicitSelection() {
        XCTAssertEqual(
            SkillInvocationParser.resolve("/youtube-studio tytuł: Demo /v2", candidates: all),
            .selected(ytStudio, args: "tytuł: Demo /v2")
        )
        XCTAssertEqual(
            SkillInvocationParser.resolve("/youtbe-studio", candidates: all),
            .refused(.unknown("youtbe-studio"))
        )
        XCTAssertEqual(
            SkillInvocationParser.resolve("/", candidates: all),
            .refused(.unknown(""))
        )
        XCTAssertEqual(
            SkillInvocationParser.resolve("/you", candidates: all),
            .refused(.ambiguous([ytStudio, ytShorts]))
        )
        // Explicit choice from the open local `/` list disambiguates `/you`.
        XCTAssertEqual(
            SkillInvocationParser.resolve("/you opis filmu", candidates: all, selectedFromList: ytStudio),
            .selected(ytStudio, args: "opis filmu")
        )
        // W4: Explicit arrow selection MUST win even when another candidate is an exact match.
        let foo = SkillSlashCandidate(name: "foo", description: "Short", revision: 1, combinedDigest: "d-foo")
        let fooBar = SkillSlashCandidate(name: "foo-bar", description: "Long", revision: 1, combinedDigest: "d-foo-bar")
        XCTAssertEqual(
            SkillInvocationParser.resolve("/foo", candidates: [foo, fooBar], selectedFromList: fooBar),
            .selected(fooBar, args: "")
        )
        XCTAssertEqual(
            SkillInvocationParser.resolve("/foo", candidates: [foo, fooBar], selectedFromList: nil),
            .selected(foo, args: "")
        )
        // Path is still refused even if a list selection were somehow passed.
        XCTAssertEqual(
            SkillInvocationParser.resolve("/Users/example/youtube-studio", candidates: all, selectedFromList: ytStudio),
            .refused(.path)
        )
        for shelf in ["/wpis", "/A1", "/a2", "/1", "/polka", "/shelf", "/entry"] {
            XCTAssertEqual(SkillInvocationParser.resolve(shelf, candidates: all), .refused(.shelfReference),
                           "Shelf reference must not launch: \(shelf)")
        }
        // Stale revision from list does not match current candidate list.
        let stale = SkillSlashCandidate(name: "youtube-studio", description: "old", revision: 1, combinedDigest: "digest-old")
        XCTAssertEqual(
            SkillInvocationParser.resolve("/you", candidates: all, selectedFromList: stale),
            .refused(.ambiguous([ytStudio, ytShorts]))
        )
    }

    func testValidHyphenatedNamesStartingWithNoteOrShelfAreNotShelfReferences() {
        for valid in ["note-taking", "shelf-tools", "entry-helper", "polka-export", "wpis-summary"] {
            XCTAssertFalse(SkillInvocationParser.isShelfReference(valid), "Valid skill name misclassified as Shelf ref: \(valid)")
        }
        XCTAssertEqual(SkillInvocationParser.filter(all, forInput: "/note-taking").map(\.name), ["note-taking"])
        XCTAssertEqual(SkillInvocationParser.filter(all, forInput: "/shelf-tools").map(\.name), ["shelf-tools"])
        XCTAssertEqual(SkillInvocationParser.resolve("/note-taking treść", candidates: all), .selected(noteTaking, args: "treść"))
        XCTAssertEqual(SkillInvocationParser.resolve("/shelf-tools treść", candidates: all), .selected(shelfTools, args: "treść"))
        XCTAssertEqual(SkillInvocationParser.resolve("uruchom skill note-taking", candidates: all), .selected(noteTaking, args: ""))
        XCTAssertEqual(SkillInvocationParser.resolve("run skill shelf-tools", candidates: all), .selected(shelfTools, args: ""))
        // Unregistered hyphenated names stay `.unknown`, never `.shelfReference`.
        XCTAssertEqual(SkillInvocationParser.resolve("/entry-helper", candidates: all), .refused(.unknown("entry-helper")))
    }

    func testExplicitVoiceCommandsSelectExactRevisionAndKeepArgsLiteral() {
        XCTAssertEqual(
            SkillInvocationParser.resolve("Uruchom skill youtube-studio", candidates: all),
            .selected(ytStudio, args: "")
        )
        XCTAssertEqual(
            SkillInvocationParser.resolve("Uruchom skill youtube studio: tytuł: Mój film / 2026", candidates: all),
            .selected(ytStudio, args: "tytuł: Mój film / 2026")
        )
        XCTAssertEqual(
            SkillInvocationParser.resolve("Uruchom skill youtube-studio tytuł: Mój film", candidates: all),
            .selected(ytStudio, args: "tytuł: Mój film")
        )
        XCTAssertEqual(
            SkillInvocationParser.resolve("Run skill youtube-studio: Title; save and publish", candidates: all),
            .selected(ytStudio, args: "Title; save and publish")
        )
        XCTAssertEqual(
            SkillInvocationParser.resolve("Hej Hyperglide, proszę uruchom skilla youtube-studio: /tmp/secret.md", candidates: all),
            .selected(ytStudio, args: "/tmp/secret.md")
        )
        XCTAssertEqual(
            SkillInvocationParser.resolve("Uruchom skill: notes-export", candidates: all),
            .selected(notesExport, args: "")
        )
    }

    func testB1QuestionMarkInArgsIsKeptLiteralAndBareQuestionRefusedLocally() {
        // Question mark inside arguments must NOT fall through to agent.submit.
        XCTAssertEqual(
            SkillInvocationParser.resolve("Uruchom skill youtube-studio: Jak zacząć?", candidates: all),
            .selected(ytStudio, args: "Jak zacząć?")
        )
        XCTAssertEqual(
            SkillInvocationParser.resolve("Uruchom skill youtube-studio Jak zacząć?", candidates: all),
            .selected(ytStudio, args: "Jak zacząć?")
        )
        XCTAssertEqual(
            SkillInvocationParser.resolve("Uruchom skill youtube studio: Co nowego?", candidates: all),
            .selected(ytStudio, args: "Co nowego?")
        )
        XCTAssertEqual(
            SkillInvocationParser.resolve("Uruchom skill youtube-studio https://a.pl?x=1", candidates: all),
            .selected(ytStudio, args: "https://a.pl?x=1")
        )
        // Bare questions MUST parse as explicit command (never nil) and refuse locally.
        for bareQuestion in [
            "uruchom skill youtube-studio?",
            "uruchom skill youtube-studio？",
            "uruchom skill youtube studio?",
            "uruchom skill nieznany?",
            "uruchom skill: youtube-studio?",
            "uruchom skill?",
        ] {
            XCTAssertNotNil(SkillInvocationParser.parseExplicitCommand(bareQuestion), "Bare question must not bypass skill parser: \(bareQuestion)")
            XCTAssertEqual(
                SkillInvocationParser.resolve(bareQuestion, candidates: all),
                .refused(.questionNotAllowed),
                "Bare question must be refused locally: \(bareQuestion)"
            )
        }
    }

    func testB2TrailingSentencePunctuationInVoiceNameIsNotAPath() {
        for utterance in [
            "uruchom skill youtube-studio.",
            "uruchom skill youtube-studio!",
            "uruchom skill youtube-studio…",
            "uruchom skill youtube studio.",
            "uruchom skill youtube studio!",
            "uruchom skill youtube studio…",
        ] {
            XCTAssertEqual(
                SkillInvocationParser.resolve(utterance, candidates: all),
                .selected(ytStudio, args: ""),
                "Spoken trailing punctuation must not be refused as a path: \(utterance)"
            )
        }
        XCTAssertEqual(
            SkillInvocationParser.resolve("uruchom skill youtube-studio. https://a.pl", candidates: all),
            .selected(ytStudio, args: "https://a.pl")
        )
        XCTAssertEqual(
            SkillInvocationParser.resolve("uruchom skill unknown-name.", candidates: all),
            .refused(.unknown("unknown-name"))
        )
        // Real paths with trailing punctuation remain refused as `.path`.
        for path in [
            "uruchom skill ./youtube-studio.",
            "uruchom skill ../youtube-studio!",
            "uruchom skill script.sh.",
            "uruchom skill /Users/example/SKILL.md.",
        ] {
            XCTAssertEqual(
                SkillInvocationParser.resolve(path, candidates: all),
                .refused(.path),
                "Real path must stay refused: \(path)"
            )
        }
    }

    func testExplicitNameBoundaryCannotSelectALongerSkill() {
        let short = SkillSlashCandidate(name: "youtube", description: "Short", revision: 1, combinedDigest: "a")
        for separator in [": ", ", ", ". "] {
            XCTAssertEqual(SkillInvocationParser.resolve("Run skill youtube" + separator + "studio", candidates: [short, ytStudio]),
                           .selected(short, args: "studio"))
        }
        XCTAssertEqual(SkillInvocationParser.resolve("Run skill youtube studio?", candidates: [short, ytStudio]),
                       .refused(.questionNotAllowed))
    }

    func testB3LiteralArgumentsPreserveColonsSpacesNewlinesAndAvoidQuadraticScan() {
        XCTAssertEqual(
            SkillInvocationParser.resolve("/youtube-studio:foo  bar\nbaz", candidates: all),
            .selected(ytStudio, args: "foo  bar\nbaz")
        )
        XCTAssertEqual(
            SkillInvocationParser.resolve("/youtube-studio: https://a.pl  10:30\nlinia 2", candidates: all),
            .selected(ytStudio, args: "https://a.pl  10:30\nlinia 2")
        )
        XCTAssertEqual(
            SkillInvocationParser.resolve("/youtube-studio https://a.pl  10:30\n  linia 2 ", candidates: all),
            .selected(ytStudio, args: "https://a.pl  10:30\n  linia 2 ")
        )
        XCTAssertEqual(
            SkillInvocationParser.resolve("uruchom skill youtube-studio https://a.pl  10:30\nlinia 2", candidates: all),
            .selected(ytStudio, args: "https://a.pl  10:30\nlinia 2")
        )
        XCTAssertEqual(
            SkillInvocationParser.resolve("uruchom skill youtube-studio:https://a.pl  10:30\nlinia 2", candidates: all),
            .selected(ytStudio, args: "https://a.pl  10:30\nlinia 2")
        )
        XCTAssertEqual(
            SkillInvocationParser.resolve("uruchom skill youtube studio: klucz:  wartość\ndruga linia", candidates: all),
            .selected(ytStudio, args: "klucz:  wartość\ndruga linia")
        )
        XCTAssertEqual(
            SkillInvocationParser.resolve("uruchom skill youtube-studio\nlinia 1\nlinia 2", candidates: all),
            .selected(ytStudio, args: "\nlinia 1\nlinia 2")
        )

        // Long input must NOT exhibit quadratic scanning in matchVoiceTarget.
        let longTail = Array(repeating: "word", count: 8000).joined(separator: " ")
        let start = CFAbsoluteTimeGetCurrent()
        let result = SkillInvocationParser.resolve("uruchom skill nieznany \(longTail)", candidates: all)
        let elapsed = CFAbsoluteTimeGetCurrent() - start
        XCTAssertEqual(result, .refused(.unknown("nieznany")))
        XCTAssertLessThan(elapsed, 0.2, "matchVoiceTarget took too long (\(elapsed)s) on long input")
    }

    func testVoiceRefusesPlainPhrasesQuestionsNegationsPathsShelfRefsAndTypos() {
        // Not explicit skill commands
        for plain in [
            "youtube-studio",
            "zrób film na youtube-studio",
            "czy uruchomić skill youtube-studio?",
            "nie uruchamiaj skilla youtube-studio",
            "don't run skill youtube-studio",
            "\"uruchom skill youtube-studio\"",
            "zapisz na półce: uruchom skill youtube-studio",
            "wklej pierwszy tekst do T3",
        ] {
            XCTAssertEqual(SkillInvocationParser.resolve(plain, candidates: all), .notSkillCommand,
                           "Must not parse as skill launch: \(plain)")
        }

        // Paths
        for path in [
            "uruchom skill /Users/example/youtube-studio/SKILL.md",
            "uruchom skill ./youtube-studio",
            "uruchom skill ../youtube-studio",
            "uruchom skill ~/Desktop/youtube-studio",
            "uruchom skill folder/youtube-studio",
            "run skill script.sh",
        ] {
            XCTAssertEqual(SkillInvocationParser.resolve(path, candidates: all), .refused(.path),
                           "Voice path must be refused: \(path)")
        }

        // Shelf references
        for shelf in [
            "uruchom skill z półki",
            "uruchom skill wpis A1",
            "uruchom skill pierwszy wpis",
            "uruchom skill A2",
            "run skill from the shelf",
            "run skill entry 1",
        ] {
            XCTAssertEqual(SkillInvocationParser.resolve(shelf, candidates: all), .refused(.shelfReference),
                           "Voice Shelf reference must be refused: \(shelf)")
        }

        // Typos (no diacritic folding, no double-hyphen collapsing)
        for typo in [
            "uruchom skill youtbe-studio",
            "uruchom skill youtube--studio",
            "uruchom skill yóutube-studio",
        ] {
            if case .refused(.unknown) = SkillInvocationParser.resolve(typo, candidates: all) {
                // expected
            } else {
                XCTFail("Expected unknown refusal for typo: \(typo)")
            }
        }

        // Ambiguous prefix
        XCTAssertEqual(
            SkillInvocationParser.resolve("uruchom skill youtube", candidates: all),
            .refused(.ambiguous([ytStudio, ytShorts]))
        )
    }

    func testOversizedArgumentsRefusedWhole() {
        let exact = String(repeating: "a", count: SkillReviewRequest.maxBytes)
        let tooLong = exact + "b"
        XCTAssertEqual(
            SkillInvocationParser.resolve("/youtube-studio \(exact)", candidates: all),
            .selected(ytStudio, args: exact)
        )
        XCTAssertEqual(
            SkillInvocationParser.resolve("/youtube-studio \(tooLong)", candidates: all),
            .refused(.tooLong(bytes: SkillReviewRequest.maxBytes + 1, limit: SkillReviewRequest.maxBytes))
        )
    }

    func testStandbyRouterNeverApprovesSkillStartCardByVoice() {
        let token = StandbyQuestionToken(kind: .skillStartConsent, id: UUID())

        XCTAssertEqual(
            StandbyUtteranceRouter.route(command: "stop", questionAtStart: token, questionAtEnd: token),
            .stopTask
        )
        XCTAssertEqual(
            StandbyUtteranceRouter.route(command: "zatrzymaj", questionAtStart: token, questionAtEnd: token),
            .stopTask
        )
        XCTAssertEqual(
            StandbyUtteranceRouter.route(command: "nie", questionAtStart: token, questionAtEnd: token),
            .declineQuestion(token)
        )
        XCTAssertEqual(
            StandbyUtteranceRouter.route(command: "anuluj", questionAtStart: token, questionAtEnd: token),
            .declineQuestion(token)
        )
        XCTAssertEqual(
            StandbyUtteranceRouter.route(command: "tak", questionAtStart: token, questionAtEnd: token),
            .showApproveByClick(token)
        )
        XCTAssertEqual(
            StandbyUtteranceRouter.route(command: "yes", questionAtStart: token, questionAtEnd: token),
            .showApproveByClick(token)
        )
        XCTAssertEqual(
            StandbyUtteranceRouter.route(command: "uruchom skill youtube-studio", questionAtStart: token, questionAtEnd: token),
            .showApproveByClick(token)
        )
        XCTAssertEqual(
            StandbyUtteranceRouter.route(command: "stop", questionAtStart: nil, questionAtEnd: token),
            .stopTask
        )
        XCTAssertEqual(
            StandbyUtteranceRouter.route(
                command: "uruchom skill youtube-studio",
                questionAtStart: nil,
                questionAtEnd: nil,
                questionChangeCountAtStart: 1,
                questionChangeCountAtEnd: 2
            ),
            .discard
        )
    }
}
