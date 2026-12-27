import XCTest
@testable import Limber

final class ConfirmationTests: XCTestCase {
    private let ownMark: Int64 = 91
    private var hardware: ConfirmationSession.MouseInput {
        ConfirmationSession.MouseInput(hasCGEvent: true, isHardwareMouse: true, userData: 0)
    }

    func testSameQuestionAndButtonMouseClickAnswersOnce() throws {
        let session = ConfirmationSession()
        var answers: [Bool] = []
        session.ask(12) { answers.append($0) }

        let press = try XCTUnwrap(session.begin(questionID: 12, choice: .allow, input: hardware, ownMark: ownMark))
        XCTAssertTrue(session.end(press, over: .allow, insideButton: true, input: hardware, ownMark: ownMark))
        XCTAssertFalse(session.end(press, over: .allow, insideButton: true, input: hardware, ownMark: ownMark))
        XCTAssertEqual(answers, [true])
        XCTAssertNil(session.questionID)
    }

    func testMissingEventsOursAndProgrammaticEventsCannotAnswer() throws {
        let session = ConfirmationSession()
        var answers: [Bool] = []
        session.ask(3) { answers.append($0) }

        let missing = ConfirmationSession.MouseInput(hasCGEvent: false, isHardwareMouse: false, userData: 0)
        let programmatic = ConfirmationSession.MouseInput(hasCGEvent: true, isHardwareMouse: false, userData: 0)
        let ours = ConfirmationSession.MouseInput(hasCGEvent: true, isHardwareMouse: true, userData: ownMark)
        XCTAssertNil(session.begin(questionID: 3, choice: .allow, input: missing, ownMark: ownMark))
        XCTAssertNil(session.begin(questionID: 3, choice: .allow, input: programmatic, ownMark: ownMark))
        XCTAssertNil(session.begin(questionID: 3, choice: .allow, input: ours, ownMark: ownMark))

        for badInput in [missing, programmatic, ours] {
            let press = try XCTUnwrap(session.begin(questionID: 3, choice: .deny, input: hardware, ownMark: ownMark))
            XCTAssertFalse(session.end(press, over: .deny, insideButton: true, input: badInput, ownMark: ownMark))
        }
        XCTAssertTrue(answers.isEmpty)
        XCTAssertEqual(session.questionID, 3)
    }

    func testReleaseMustStayInsideSameButton() throws {
        let session = ConfirmationSession()
        var answers: [Bool] = []
        session.ask(4) { answers.append($0) }

        let press = try XCTUnwrap(session.begin(questionID: 4, choice: .allow, input: hardware, ownMark: ownMark))
        XCTAssertFalse(session.end(press, over: .deny, insideButton: true, input: hardware, ownMark: ownMark))
        XCTAssertTrue(answers.isEmpty)

        let outside = try XCTUnwrap(session.begin(questionID: 4, choice: .deny, input: hardware, ownMark: ownMark))
        XCTAssertFalse(session.end(outside, over: .deny, insideButton: false, input: hardware, ownMark: ownMark))
        XCTAssertTrue(answers.isEmpty)
    }

    func testWithdrawAndReopenRejectStalePress() throws {
        let session = ConfirmationSession()
        var answers: [Bool] = []
        session.ask(6) { answers.append($0) }
        let old = try XCTUnwrap(session.begin(questionID: 6, choice: .allow, input: hardware, ownMark: ownMark))

        XCTAssertFalse(session.withdraw(questionID: 5))
        XCTAssertTrue(session.withdraw(questionID: 6))
        XCTAssertTrue(answers.isEmpty)
        session.ask(6) { answers.append($0) }
        let current = try XCTUnwrap(session.begin(questionID: 6, choice: .deny, input: hardware, ownMark: ownMark))
        XCTAssertFalse(session.end(old, over: .allow, insideButton: true, input: hardware, ownMark: ownMark))
        XCTAssertTrue(session.end(current, over: .deny, insideButton: true, input: hardware, ownMark: ownMark))
        XCTAssertEqual(answers, [false])
    }

    func testLostReleaseCanBeReplacedByNextDown() throws {
        let session = ConfirmationSession()
        var answers: [Bool] = []
        session.ask(8) { answers.append($0) }
        let lost = try XCTUnwrap(session.begin(questionID: 8, choice: .allow, input: hardware, ownMark: ownMark))
        session.cancelPress()

        let next = try XCTUnwrap(session.begin(questionID: 8, choice: .allow, input: hardware, ownMark: ownMark))
        XCTAssertFalse(session.end(lost, over: .allow, insideButton: true, input: hardware, ownMark: ownMark))
        XCTAssertTrue(session.end(next, over: .allow, insideButton: true, input: hardware, ownMark: ownMark))
        XCTAssertEqual(answers, [true])
    }

    func testAnswerCanReenterAndOpenAnotherQuestion() throws {
        let session = ConfirmationSession()
        var answers: [Bool] = []
        session.ask(10) { yes in
            answers.append(yes)
            session.ask(11) { answers.append($0) }
        }
        let first = try XCTUnwrap(session.begin(questionID: 10, choice: .allow, input: hardware, ownMark: ownMark))
        XCTAssertTrue(session.end(first, over: .allow, insideButton: true, input: hardware, ownMark: ownMark))
        XCTAssertEqual(session.questionID, 11)
        XCTAssertFalse(session.end(first, over: .allow, insideButton: true, input: hardware, ownMark: ownMark))

        let second = try XCTUnwrap(session.begin(questionID: 11, choice: .deny, input: hardware, ownMark: ownMark))
        XCTAssertTrue(session.end(second, over: .deny, insideButton: true, input: hardware, ownMark: ownMark))
        XCTAssertEqual(answers, [true, false])
    }
}
