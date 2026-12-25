import Foundation
import GlideCore
import XCTest

final class StandbyCommandRouterTests: XCTestCase {

    // MARK: - State × Event matrix for open questions & late results

    func testStateByEventTableForQuestionRouting() {
        let q1 = StandbyQuestionToken(kind: .actionConfirmation, id: UUID())
        let q2 = StandbyQuestionToken(kind: .actionConfirmation, id: UUID())
        let apple = StandbyQuestionToken(kind: .appleSpeechConsent, id: UUID())
        let limit = StandbyQuestionToken(kind: .limitHandover, id: UUID())

        // 1. No question at start or end -> normal command submission, except stop -> .stopTask.
        XCTAssertEqual(
            StandbyUtteranceRouter.route(command: "otwórz Notatki", questionAtStart: nil, questionAtEnd: nil),
            .submitCommand("otwórz Notatki")
        )
        XCTAssertEqual(
            StandbyUtteranceRouter.route(command: "włącz czuwanie", questionAtStart: nil, questionAtEnd: nil),
            .submitCommand("włącz czuwanie")
        )
        XCTAssertEqual(
            StandbyUtteranceRouter.route(command: "wyłącz czuwanie", questionAtStart: nil, questionAtEnd: nil),
            .submitCommand("wyłącz czuwanie")
        )
        XCTAssertEqual(
            StandbyUtteranceRouter.route(command: "   ", questionAtStart: nil, questionAtEnd: nil),
            .discard
        )

        // 2. "stop" ALWAYS stops the task regardless of question state.
        for stopPhrase in ["stop", "Stop!", "zatrzymaj", "zatrzymaj zadanie", "przerwij", "stop task", "abort"] {
            XCTAssertEqual(
                StandbyUtteranceRouter.route(command: stopPhrase, questionAtStart: nil, questionAtEnd: nil),
                .stopTask, stopPhrase
            )
            XCTAssertEqual(
                StandbyUtteranceRouter.route(command: stopPhrase, questionAtStart: q1, questionAtEnd: q1),
                .stopTask, stopPhrase
            )
            XCTAssertEqual(
                StandbyUtteranceRouter.route(command: stopPhrase, questionAtStart: q1, questionAtEnd: nil),
                .stopTask, stopPhrase
            )
            XCTAssertEqual(
                StandbyUtteranceRouter.route(command: stopPhrase, questionAtStart: nil, questionAtEnd: q1),
                .stopTask, stopPhrase
            )
        }

        // 3. Same question open throughout (action, Apple Speech, limit handover): declines only on refusal words.
        for question in [q1, apple, limit] {
            for decline in ["nie", "Nie.", "anuluj", "odmów", "no", "cancel", "decline", "nope", "ni", "ny", "nye", "ne", "je"] {
                XCTAssertEqual(
                    StandbyUtteranceRouter.route(command: decline, localeIdentifier: "pl-PL",
                                                 questionAtStart: question, questionAtEnd: question),
                    .declineQuestion(question), "\(question.kind): \(decline)"
                )
            }
            // Known Parakeet Polish clipped-"nie" mishearing ("Yeah.") declines ONLY in Polish locale,
            // never approves in any locale, and in English locale shows "Approve with a click".
            XCTAssertEqual(
                StandbyUtteranceRouter.route(command: "Yeah.", localeIdentifier: "pl-PL",
                                             questionAtStart: question, questionAtEnd: question),
                .declineQuestion(question)
            )
            XCTAssertEqual(
                StandbyUtteranceRouter.route(command: "Yeah.", localeIdentifier: "en-US",
                                             questionAtStart: question, questionAtEnd: question),
                .showApproveByClick(question)
            )

            // "tak", "yes", "ok", commands, etc. NEVER approve and NEVER reach the model!
            for nonDecline in ["tak", "Tak!", "yes", "ok", "okej", "zgoda", "potwierdzam", "wyślij", "usuń", "otwórz Notatki", "approve"] {
                XCTAssertEqual(
                    StandbyUtteranceRouter.route(command: nonDecline, localeIdentifier: "pl-PL",
                                                 questionAtStart: question, questionAtEnd: question),
                    .showApproveByClick(question), "\(question.kind): \(nonDecline)"
                )
            }
        }

        // 4. Question disappeared before decode finished -> ALWAYS discarded (never becomes steer or command).
        for phrase in ["otwórz Notatki", "tak", "nie", "anuluj", "zrób to"] {
            XCTAssertEqual(
                StandbyUtteranceRouter.route(command: phrase, questionAtStart: q1, questionAtEnd: nil),
                .discard, "vanished question must drop '\(phrase)'"
            )
        }

        // 5. Question replaced by another question before decode finished -> ALWAYS discarded.
        for phrase in ["nie", "tak", "anuluj", "otwórz Notatki"] {
            XCTAssertEqual(
                StandbyUtteranceRouter.route(command: phrase, questionAtStart: q1, questionAtEnd: q2),
                .discard, "changed question must drop '\(phrase)'"
            )
        }

        // 6. Question appeared AFTER utterance started -> ALWAYS discarded (never touches the new question).
        for phrase in ["nie", "tak", "anuluj", "otwórz Notatki"] {
            XCTAssertEqual(
                StandbyUtteranceRouter.route(command: phrase, questionAtStart: nil, questionAtEnd: q1),
                .discard, "new question after speech start must drop '\(phrase)'"
            )
        }

        // 7. B2: Question appeared AND disappeared mid-utterance (both tokens nil, counter changed) -> ALWAYS discarded,
        // while "stop" still stops the task!
        for phrase in ["nie", "tak", "anuluj", "otwórz Notatki"] {
            XCTAssertEqual(
                StandbyUtteranceRouter.route(
                    command: phrase,
                    questionAtStart: nil,
                    questionAtEnd: nil,
                    questionChangeCountAtStart: 0,
                    questionChangeCountAtEnd: 2
                ),
                .discard, "transient question mid-utterance must drop '\(phrase)' even when both tokens are nil"
            )
        }
        XCTAssertEqual(
            StandbyUtteranceRouter.route(
                command: "stop",
                questionAtStart: nil,
                questionAtEnd: nil,
                questionChangeCountAtStart: 0,
                questionChangeCountAtEnd: 2
            ),
            .stopTask, "stop must still work after transient question"
        )
    }

    func testPauseReasonHelpersCoverAllCasesAndPrioritizeCorrectly() {
        for reason in StandbyPauseReason.allCases {
            XCTAssertFalse(reason.localizationKey.isEmpty)
            XCTAssertTrue(reason.localizationKey.hasPrefix("standby.reason."))
        }
        XCTAssertEqual(StandbyPauseReason.modelLoading.localizationKey, "standby.reason.loading_model")
        XCTAssertEqual(StandbyPauseReason.modelNotReady.localizationKey, "standby.reason.no_model")

        XCTAssertTrue(StandbyPauseReason.isBriefOnly([.replySpeaking]))
        XCTAssertTrue(StandbyPauseReason.isBriefOnly([.otherOwner]))
        XCTAssertTrue(StandbyPauseReason.isBriefOnly([.replySpeaking, .otherOwner]))
        XCTAssertFalse(StandbyPauseReason.isBriefOnly([]))
        XCTAssertFalse(StandbyPauseReason.isBriefOnly([.replySpeaking, .screenLocked]))
        XCTAssertFalse(StandbyPauseReason.isBriefOnly([.noInputDevice]))

        XCTAssertEqual(StandbyPauseReason.primary(in: [.replySpeaking, .screenLocked]), .screenLocked)
        XCTAssertEqual(StandbyPauseReason.primary(in: [.otherOwner, .noInputDevice]), .noInputDevice)
        XCTAssertEqual(StandbyPauseReason.primary(in: [.replySpeaking, .otherOwner]), .replySpeaking)
        XCTAssertNil(StandbyPauseReason.primary(in: []))
    }
}
