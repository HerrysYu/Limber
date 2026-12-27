import XCTest
import AppKit
import LimberOperator
@testable import Limber

@MainActor
final class InterfaceHostTests: XCTestCase {
    func testFloatVisibilityFollowsSessionState() {
        XCTAssertFalse(InterfaceHostRouting.shouldShowFloat(isRunning: false))
        XCTAssertTrue(InterfaceHostRouting.shouldShowFloat(isRunning: true))
        XCTAssertFalse(InterfaceHostRouting.shouldShowFloat(isRunning: false, status: Status(.offline, "断线"), dismissedUnable: false))
        XCTAssertTrue(InterfaceHostRouting.shouldShowFloat(isRunning: false, status: Status(.unable, "出错"), dismissedUnable: false))
        XCTAssertFalse(InterfaceHostRouting.shouldShowFloat(isRunning: false, status: Status(.unable, "出错"), dismissedUnable: true))
    }

    func testReopeningFinishedOnboardingStartsAtTheMissingRequirement() {
        XCTAssertNil(InterfaceHostRouting.onboardingStep(isFinished: false, hasKey: false, permissions: []))
        XCTAssertEqual(InterfaceHostRouting.onboardingStep(isFinished: true, hasKey: false, permissions: Set(AppPermission.allCases)), 2)
        XCTAssertEqual(InterfaceHostRouting.onboardingStep(isFinished: true, hasKey: false, permissions: []), 1)
        XCTAssertEqual(InterfaceHostRouting.onboardingStep(isFinished: true, hasKey: true, permissions: []), 1)
        XCTAssertNil(InterfaceHostRouting.onboardingStep(isFinished: true, hasKey: true, permissions: Set(AppPermission.allCases)))
    }

    func testOnlyWithdrawsTheQuestionThatWasReplacedOrClearedAcrossSessions() {
        XCTAssertEqual(InterfaceHostRouting.staleQuestionID(previous: 7, next: nil), 7)
        XCTAssertEqual(InterfaceHostRouting.staleQuestionID(previous: 7, next: 9), 7)
        XCTAssertNil(InterfaceHostRouting.staleQuestionID(previous: 7, next: 7))
        // 清空旧会话的问题后，新会话可能重用编号；没有旧 ID 可撤销新题。
        XCTAssertNil(InterfaceHostRouting.staleQuestionID(previous: nil, next: 9))
        XCTAssertNil(InterfaceHostRouting.staleQuestionID(previous: nil, next: nil))
    }

    func testApplicationEditCommandsUseTheResponderChain() {
        let main = ApplicationMenuBuilder.make()
        let edit = main.item(withTitle: "编辑")?.submenu
        let paste = edit?.item(withTitle: "粘贴")
        let close = main.item(withTitle: "窗口")?.submenu?.item(withTitle: "关闭窗口")

        XCTAssertEqual(paste?.keyEquivalent, "v")
        XCTAssertNil(paste?.target)
        XCTAssertEqual(close?.keyEquivalent, "w")
        XCTAssertNil(close?.target)
    }
}
