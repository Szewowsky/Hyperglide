import GlideCore
import XCTest
@testable import Glide

@MainActor
final class SystemPromptCommandsTests: XCTestCase {
    private func commandEntries() throws -> [(entry: SettingsCommandEntry, expected: LocalCommand)] {
        let show = try XCTUnwrap(SettingsCommandCatalog.basicEntry(id: "show"))
        let help = try XCTUnwrap(SettingsCommandCatalog.basicEntry(id: "help"))
        return [(show, .glide(.note(.show))), (help, .help)]
    }

    func testBuiltinCommandHintPhrasesMatchCatalogAndLocalCommands() throws {
        let entries = try commandEntries()
        let lines = SystemPrompt.base.components(separatedBy: "\n")
        var matchingLines: Set<Int> = []

        for (entry, expected) in entries {
            XCTAssertEqual(entry.expected, expected, entry.id)
            for phrase in [entry.polish.copyText, entry.english.copyText] {
                let quoted = "\"\(phrase)\""
                let indices = lines.indices.filter { lines[$0].contains(quoted) }
                XCTAssertEqual(indices.count, 1, "Expected \(quoted) exactly once in SystemPrompt.base")
                matchingLines.formUnion(indices)

                XCTAssertEqual(LocalCommand.recognize(phrase), expected, phrase)
                XCTAssertEqual(LocalCommand.recognize(phrase, strict: true), expected, phrase)
            }
            XCTAssertEqual(LocalCommand.recognize(entry.polish.copyText, english: false), expected, entry.polish.copyText)
            XCTAssertEqual(EnglishCommand.parse(entry.english.copyText), expected, entry.english.copyText)
        }

        XCTAssertEqual(matchingLines.count, 1, "All four phrases should live in one short sentence")
        let hintLine = lines[try XCTUnwrap(matchingLines.first)]
        XCTAssertTrue(hintLine.hasPrefix("- "), hintLine)
        XCTAssertTrue(hintLine.contains("Hyperglide"), hintLine)
        XCTAssertTrue(hintLine.contains("Shelf"), hintLine)
        XCTAssertTrue(hintLine.contains("Półka"), hintLine)
        XCTAssertTrue(hintLine.hasSuffix("."), hintLine)
        let body = hintLine.dropFirst(2).dropLast()
        XCTAssertFalse(body.contains(". ") || body.contains("! ") || body.contains("? "), "Expected one sentence: \(hintLine)")
    }

    func testEveryComputerControlProviderReceivesCommandHint() throws {
        let entries = try commandEntries()
        let phrases = entries.flatMap { [$0.entry.polish.copyText, $0.entry.english.copyText] }
        let hintLine = try XCTUnwrap(SystemPrompt.base.components(separatedBy: "\n").first { line in
            phrases.allSatisfy { line.contains("\"\($0)\"") }
        })

        XCTAssertTrue(SystemPrompt.build().contains(hintLine))
        XCTAssertTrue(SystemPrompt.build(customInstructions: "Be concise").contains(hintLine))

        XCTAssertFalse(ModelPreset.all.isEmpty)
        for preset in ModelPreset.all {
            let config = preset.agentConfig(model: "test-model", apiKey: "", customInstructions: "")
            XCTAssertTrue(config.systemPrompt.contains(hintLine), "Missing command hint for preset \(preset.id)")
        }

        let openCodePrompt = OpenCodeCLI.agentPrompt(
            systemPrompt: SystemPrompt.build(),
            exampleUser: SystemPrompt.exampleUser,
            exampleReply: SystemPrompt.exampleReply
        )
        XCTAssertTrue(openCodePrompt.contains(hintLine))

        XCTAssertFalse(ClaudeShelfLaunchConfig.defaultSystemPrompt.contains(hintLine))
    }
}
