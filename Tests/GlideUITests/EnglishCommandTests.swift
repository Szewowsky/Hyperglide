import GlideCore
import XCTest
@testable import Glide

/// The local commands said in English: the same actions as in Polish, and nothing else.
final class EnglishCommandTests: XCTestCase {
    private var entries: [SettingsCommandEntry] { SettingsCommandCatalog.targets }

    /// Nothing happens: the model's task, or only a hint.
    private func runsNothing(_ command: LocalCommand?) -> Bool {
        switch command {
        case nil, .glide(.clarifyNote), .glide(.clarifyShelfTransfer), .glide(.clarifyShelfPaste), .glide(.clarifyPasteSource):
            return true
        default: return false
        }
    }

    private func assertRecognized(_ expected: LocalCommand, _ phrases: [String], line: UInt = #line) {
        for phrase in phrases { XCTAssertEqual(LocalCommand.recognize(phrase), expected, phrase, line: line) }
    }

    func testEveryCatalogPhraseIsTheSameCommandInBothLanguages() {
        for entry in entries {
            for wording in [entry.polish, entry.english] {
                let said = wording.copyText + entry.dictation
                XCTAssertEqual(LocalCommand.recognize(said), entry.expected, said)
                XCTAssertEqual(LocalCommand.recognize(said, strict: true), entry.expected, said)
                XCTAssertEqual(CommandFamily.owner(of: said), entry.family, said)
            }
            let english = entry.english.copyText + entry.dictation
            XCTAssertEqual(EnglishCommand.parse("Hyperglide, please \(english)"), entry.expected, english)
            XCTAssertEqual(EnglishCommand.parse("Hey hyper glide, \(english)"), entry.expected, english)
            if !entry.acceptsText {
                for said in [english.lowercased(), english.uppercased(), "\(english).", " \(english)! ", "Please \(english)",
                             "\(english), please.", "\(english) now"] {
                    XCTAssertEqual(EnglishCommand.parse(said), entry.expected, said)
                }
            }
        }
    }

    /// No phrase means two things, in one language or across both, nor takes one from the instant commands.
    func testNoPhraseCollidesWithAnotherCommandInEitherLanguage() {
        let catalog = entries
        var owners: [String: String] = [:]
        for entry in catalog {
            for wording in [entry.polish, entry.english] {
                let key = GlideVoiceCommand.tokenize(wording.copyText).map(\.normalized).joined(separator: " ")
                XCTAssertNil(owners.updateValue(entry.id, forKey: key), "\(entry.id) and another command: \(key)")
                let said = wording.copyText + entry.dictation
                let recognized = LocalCommand.recognize(said)
                let same = catalog.filter { $0.expected == recognized }.map(\.id)
                XCTAssertEqual(same, [entry.id], said)
                // “Open T3 Code” would also open the app, as “Otwórz T3 Code” does.
                for action in InstantCommands.actions(for: said, frontmostBundleID: "com.apple.Safari",
                                                      lastScroll: (at: Date(), dy: 1)) ?? [] {
                    guard case .open = action else { XCTFail("\(said): \(action)"); continue }
                }
            }
            XCTAssertNil(LocalCommand.recognize(entry.english.copyText + entry.dictation, english: false), entry.english.phrase)
            XCTAssertNil(EnglishCommand.parse(entry.polish.copyText + entry.dictation), entry.polish.phrase)
        }
    }

    func testShelfVariants() {
        assertRecognized(.glide(.note(.paste(2, content: .image, scope: .images))), [
            "Paste image 2", "Paste the 2nd image", "paste image two", "Paste image number 2", "Paste the second screenshot",
            "Paste the second image from the Shelf", "paste the second image here", "Paste the second image without sending it",
        ])
        assertRecognized(.glide(.note(.paste(1, content: .text, scope: .texts))), ["Paste text 1", "Paste the first text", "Paste the last text"])
        assertRecognized(.glide(.note(.paste(3))), ["Paste entry 3", "Paste the third item"])
        assertRecognized(.glide(.note(.draftT3(newThread: false, position: 4, content: .image, scope: .images, activeT3Only: true))), [
            "Paste image 4 to T3", "Paste the fourth image in T3 Code", "Insert screenshot 4 into T3 Code",
            "Paste image 4 into T three code", "Paste image 4 into T3 Code, don't send it.",
            "Paste image 4 into T3 Code but don’t send it", "Paste the fourth image from the Shelf into the current thread in T3",
        ])
        assertRecognized(.glide(.note(.draftT3(newThread: true, position: 2, content: .imageWithCaption, scope: .images))), [
            "Paste the second image with its caption into a new thread in T3 Code",
            "Paste the second image from the Shelf with the caption into a new T3 thread",
            "Paste image 2 and its caption into T3 Code in a new thread",
        ])
        assertRecognized(.glide(.note(.draftT3(newThread: false))), ["Paste from my shelf to T3", "Paste into T3 from the Shelf"])
        assertRecognized(.glide(.note(.copyEntry(2, content: .text, scope: .texts))), ["Copy the second text from the Shelf"])
        assertRecognized(.glide(.note(.copyLatest)), ["Copy the last entry from the Shelf"])
        assertRecognized(.glide(.note(.select(2, content: .image, scope: .images))), ["Show the second image on the Shelf"])
        assertRecognized(.glide(.note(.show)), ["Show me the Shelf", "Open my shelf", "Show the Hyperglide Shelf", "Can you show me the Shelf?"])
        assertRecognized(.glide(.note(.save(.text, "Buy a microphone, don't wait!"))), [
            "Save to the Shelf: Buy a microphone, don't wait!", "Save to the Shelf. Buy a microphone, don't wait!",
            "Save to the shelf Buy a microphone, don't wait!", "Add to the Shelf: Buy a microphone, don't wait!",
            "Save a note to the Shelf: Buy a microphone, don't wait!",
        ])
        assertRecognized(.glide(.note(.save(.screen, "Good “cut”"))), [
            "Save the screen to the Shelf with a caption: Good “cut”", "Save a screenshot to the Shelf with a caption. Good “cut”", "Save the screenshot to my shelf with caption Good “cut”",
            "Save the screen to the Shelf: Good “cut”",
        ])
    }

    func testOtherVariants() {
        assertRecognized(.glide(.selectModel("opus")), ["Change the model to Opus", "Use Opus", "Switch to Claude Opus"])
        assertRecognized(.glide(.selectModel("codex/gpt-6.2-sol")), ["Switch to GPT-6.2 Sol"].map { $0.replacingOccurrences(of: "-", with: " ") })
        assertRecognized(.glide(.effort("xhigh")), ["Set the effort to extra high", "Reasoning effort extra high", "Set thinking level to x high"])
        assertRecognized(.glide(.effort("low")), ["Lower the reasoning effort to low", "Use low effort"])
        assertRecognized(.glide(.openT3), ["Open T3", "Switch to T3 Code", "Launch T three code"])
        assertRecognized(.glide(.draftT3("Fix the tests")), [
            "Type in T3 Code: Fix the tests", "Type into T3 Code Fix the tests", "Write a prompt in T3 Code: Fix the tests",
            "Open T3 Code and type: Fix the tests", "Type in T3 Code without sending: Fix the tests", "Type in T3: Fix the tests",
        ])
        assertRecognized(.screenStudio(.start), ["Start screen recording", "Start recording the screen", "Start recording in Screen Studio"])
        assertRecognized(.screenStudio(.finish), ["Finish recording", "End the recording", "Stop the recording now"])
        assertRecognized(.screenStudio(.resume), ["Continue recording"])
        assertRecognized(.screenStudio(.marker), ["Add marker", "Place a marker here"])
        assertRecognized(.screenStudio(.status), ["What's the recording status?", "What is the recording status", "Recording status", "Am I recording?", "Am I still recording?"])
        assertRecognized(.screenStudio(.openControls), ["Show the Screen Studio panel", "Show the recording controls"])
        assertRecognized(.glide(.newConversation), ["Start a new thread", "New conversation", "Start a new conversation"])
        assertRecognized(.glide(.conversation(true)), ["Start conversation", "Start a conversation with Hyperglide", "Start conversation mode"])
        assertRecognized(.glide(.conversation(false)), ["End conversation", "Stop the conversation", "End conversation mode"])
        assertRecognized(.settings, ["Hyperglide settings", "Open the Glide settings"])
        assertRecognized(.help, ["Show voice commands", "Show me the commands", "What can I say?", "What are the voice commands?"])
    }

    func testNegatedQuotedAskedAndLongerSentencesRunNothing() {
        for entry in entries {
            let said = entry.english.copyText + entry.dictation
            let inner = said.prefix(1).lowercased() + said.dropFirst()
            var sentences = ["Don't \(inner)", "Don’t \(inner)", "Dont \(inner)", "Do not \(inner)", "Never \(inner)", "Not now, \(inner)",
                             "“\(said)”", "\"\(said)\"", "'\(said)'", "Say \(inner)", "Say “\(said)”", "How do I \(inner)",
                             "How do I \(inner)?", "What happens if I \(inner)?", "I want to know how to \(inner)", "No, don't \(inner)"]
            if !entry.acceptsText {
                sentences += ["\(said) and then email Anna", "\(said) when the build is done", "\(said) in the README",
                              "\(said) is what he said"]
                if entry.expected != .screenStudio(.status) { sentences.append("\(said)?") }
            }
            for sentence in sentences {
                XCTAssertTrue(runsNothing(LocalCommand.recognize(sentence)),
                              "\(sentence): \(String(describing: LocalCommand.recognize(sentence)))")
            }
        }
    }

    func testTasksForTheModelAreNotTaken() {
        for task in [
            "Paste the second screenshot into the email to Anna", "Paste the first text into the search field",
            "Paste the last image into the Keynote slide", "Paste the text into the document", "Paste the image", "Paste text",
            "Copy the second paragraph", "Copy the last entry from the table", "Insert the second image", "Attach image 2 to the email",
            "Paste image 2.png", "Paste image-2", "Paste image_2 into T3", "Paste the second screenshot to Slack",
            "Save the document", "Save the screenshot to the desktop", "Save the selection as a file", "Save this", "Save a note in Apple Notes: buy milk",
            "Take a note", "Open Notes", "Show my notes", "Add a shelf to the drawing", "Add to the shelf component a loading state",
            "Put on the shelf label a price", "Save to the shelf and open Safari", "Show the shelf life of milk",
            "Start recording a voice memo", "Stop recording my screen in QuickTime", "Stop", "Start", "Pause", "Resume", "Record",
            "Add a marker to the map", "Open Screen Studio", "Hide the sidebar", "Clear the annotations in Preview", "Clear the history",
            "Switch to dark mode", "Switch to Safari", "Use Sonnet for this email", "Switch to the next tab", "Set the volume to high",
            "Set the timer to low", "Open settings", "Open System Settings", "New chat", "New note", "New thread in Slack",
            "Start a conversation with Anna", "Turn on dark mode", "End the call", "Write in T3 Code a summary of this page", "Type in T3 Code and press Enter",
            "Type in T3 Code, or should I use Notes?", "Save to the Shelf, or should I put it in Notes?", "Save to the Shelf, then open Safari",
            "Save to the Shelf. And open Safari.", "Save a screenshot to the Shelf, then open Safari",
            "Type in T3 Chat hello", "Type hello", "Open T3 Chat", "Show the commands of this app", "Help",
        ] {
            XCTAssertNil(LocalCommand.recognize(task), task)
        }
    }

    /// A paste that names the Shelf or T3 Code without saying what: the model can't read the Shelf, so it gets nothing.
    func testUnclearShelfRequestsEndInAHint() {
        for phrase in ["Paste image 2 into T3 and send it", "Paste the second image from the Shelf into Slack", "Paste from the Shelf",
                       "Paste image 0", "Paste image -2", "Paste image 2.5", "Paste the second image 3", "Paste the image into T3",
                       "Copy the second image from the Shelf and paste it into Slack", "Paste the first text with its caption into T3"] {
            XCTAssertEqual(LocalCommand.recognize(phrase), .glide(.clarifyShelfTransfer), phrase)
            XCTAssertNil(LocalCommand.recognize(phrase, strict: true), phrase)
        }
        XCTAssertEqual(LocalCommand.recognize("Paste the text into T3"), .glide(.clarifyPasteSource))
        XCTAssertEqual(LocalCommand.recognize("Paste the second one"), .glide(.clarifyShelfPaste(scope: nil, position: 2)))
        XCTAssertEqual(LocalCommand.recognize("Paste the first into a new T3 thread"),
                       .glide(.clarifyShelfPaste(scope: nil, position: 1, newThread: true)))
        assertRecognized(.glide(.clarifyNote), ["Save to the Shelf", "Please save to the Shelf, please."])
        XCTAssertEqual(CommandFamily.owner(of: "Save to the Shelf"), .note)
        XCTAssertEqual(CommandFamily.owner(of: "Type in T3 Code"), .draftT3)
    }

    func testInstantCommandsKeepTheirMeaning() {
        for phrase in ["new tab", "copy", "copy that", "paste", "paste it", "save", "save it", "undo", "find", "new window", "select all",
                       "close tab", "reload", "go back", "scroll down", "again", "more", "open Safari", "open Notes", "launch Slack",
                       "switch to Slack", "start Music", "go to github.com", "open Screen Studio"] {
            XCTAssertNil(LocalCommand.recognize(phrase), phrase)
            XCTAssertNotNil(InstantCommands.actions(for: phrase, frontmostBundleID: "com.apple.Safari", lastScroll: (at: Date(), dy: 1)), phrase)
        }
    }

    func testSpeechHintsAreInTheRecognizedLanguage() {
        let polish = LegacySpeechEngine.contextualStrings(for: Locale(identifier: "pl-PL"))
        let english = LegacySpeechEngine.contextualStrings(for: Locale(identifier: "en-US"))
        XCTAssertTrue(polish.contains("Pokaż półkę") && polish.contains("T3 Code") && !polish.contains("Show the Shelf"))
        XCTAssertTrue(english.contains("Show the Shelf") && english.contains("T3 Code") && !english.contains("Pokaż półkę"))
    }
}
