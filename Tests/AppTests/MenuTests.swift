import AppKit
import LimberCore
import LimberOperator
import XCTest
@testable import Limber

final class MenuTests: XCTestCase {
    func testFiveMenuIconsAreDistinctTemplateImages() {
        XCTAssertEqual(MenuIcon.allCases.map(\.title), ["没开", "开着", "在听", "在做", "让给你了"])
        for icon in MenuIcon.allCases {
            XCTAssertTrue(icon.image.isTemplate, "\(icon.title) 必须跟随菜单栏深浅色")
            XCTAssertEqual(icon.image.size, NSSize(width: 26, height: 18))
        }
    }

    func testMenuIconFollowsSessionConnectionAndStatus() {
        XCTAssertEqual(MenuIcon.resolve(isRunning: false, isConnected: false, mood: .acting), .off)
        XCTAssertEqual(MenuIcon.resolve(isRunning: true, isConnected: false, mood: .listening), .running)
        XCTAssertEqual(MenuIcon.resolve(isRunning: true, isConnected: true, mood: .listening), .listening)
        XCTAssertEqual(MenuIcon.resolve(isRunning: true, isConnected: true, mood: .acting), .acting)
        XCTAssertEqual(MenuIcon.resolve(isRunning: true, isConnected: true, mood: .yielded), .yielded)
    }

    func testMenuSessionDistinguishesConnectingFromOfflineAndStopsHandoff() {
        XCTAssertEqual(MenuSessionPresentation.statusLabel(isRunning: true, isConnected: false, mood: .thinking), "正在连接")
        XCTAssertEqual(MenuSessionPresentation.statusLabel(isRunning: true, isConnected: false, mood: .offline), "连接断了")
        XCTAssertEqual(MenuPanelValues.connectionNotice(isRunning: true, isConnected: false, mood: .thinking), "正在连接")
        XCTAssertEqual(MenuPanelValues.connectionNotice(isRunning: true, isConnected: false, mood: .offline), "连接断了，仍可收工。")
        XCTAssertNil(MenuPanelValues.connectionNotice(isRunning: false, isConnected: false, mood: .offline))

        XCTAssertFalse(MenuSessionPresentation.shouldCancelInstruction(isRunning: true, mood: .thinking))
        XCTAssertTrue(MenuSessionPresentation.shouldCancelInstruction(isRunning: true, mood: .stopped))
        XCTAssertTrue(MenuSessionPresentation.shouldCancelInstruction(isRunning: false, mood: .thinking))
    }

    func testRecentStepsAreBoundedAndKeepCancellationMeaning() {
        var note = TaskNote()
        for index in 1...8 { note.record("第\(index)项", .done, milliseconds: index * 100) }
        note.record("点发送", .cancelled, milliseconds: 0)

        let recent = MenuPanelValues.recentSteps(note)
        XCTAssertEqual(recent.count, 5)
        XCTAssertEqual(recent.first?.id, 5)
        XCTAssertEqual(recent.last?.id, 9)
        XCTAssertEqual(MenuPanelValues.stepEnding(recent.last!), "你改主意了")
    }

    func testUsageDisplayHandlesInvalidAndLargeMeterValues() {
        var meter = Meter()
        meter.dollars = 1.239
        meter.seconds = 125
        XCTAssertEqual(MenuPanelValues.usageText(meter), "$1.24，2 分钟")

        meter.dollars = .infinity
        meter.seconds = .infinity
        XCTAssertEqual(MenuPanelValues.usageText(meter), "$0.00，0 分钟")
        meter.seconds = 60_000_000
        XCTAssertEqual(MenuPanelValues.usageText(meter), "$0.00，1000000 分钟")
    }

    func testInstructionReturnOnlySubmitsAPlainUnmarkedNonrepeatKey() {
        XCTAssertTrue(InstructionReturnPolicy.shouldSubmit(keyCode: 36, modifiers: [], hasMarkedText: false, isRepeat: false))
        XCTAssertTrue(InstructionReturnPolicy.shouldSubmit(keyCode: 76, modifiers: [.numericPad], hasMarkedText: false, isRepeat: false))
        XCTAssertFalse(InstructionReturnPolicy.shouldSubmit(keyCode: 36, modifiers: [.shift], hasMarkedText: false, isRepeat: false))
        XCTAssertFalse(InstructionReturnPolicy.shouldSubmit(keyCode: 36, modifiers: [.command], hasMarkedText: false, isRepeat: false))
        XCTAssertFalse(InstructionReturnPolicy.shouldSubmit(keyCode: 36, modifiers: [], hasMarkedText: true, isRepeat: false))
        XCTAssertFalse(InstructionReturnPolicy.shouldSubmit(keyCode: 36, modifiers: [], hasMarkedText: false, isRepeat: true))
        XCTAssertFalse(InstructionReturnPolicy.shouldSubmit(keyCode: 48, modifiers: [], hasMarkedText: false, isRepeat: false))
    }

    func testMenuInstructionWaitsForPanelCloseAndOriginalAppActivation() {
        var handoff = InstructionHandoff()
        var fakePanelIsOpen = true
        var fakeFrontmostPID: Int32 = 20
        let originalPID: Int32 = 10
        let ticket = handoff.begin("把标题改短", originPID: originalPID)

        XCTAssertNil(handoff.applicationDidActivate(originalPID), "面板还没关")
        fakePanelIsOpen = false
        XCTAssertFalse(fakePanelIsOpen)
        XCTAssertTrue(handoff.popoverDidClose(ticket.id))
        XCTAssertTrue(handoff.requestRestore(ticket.id))
        XCTAssertNil(handoff.applicationDidActivate(fakeFrontmostPID), "还没回到原应用")

        fakeFrontmostPID = originalPID
        XCTAssertEqual(handoff.applicationDidActivate(fakeFrontmostPID), ticket.text)
        XCTAssertNil(handoff.ticket)
    }

    func testMenuInstructionCancellationRejectsLatePopoverAndActivationEvents() {
        var handoff = InstructionHandoff()
        let old = handoff.begin("旧指令", originPID: 10)
        handoff.cancel()
        XCTAssertFalse(handoff.popoverDidClose(old.id))

        let current = handoff.begin("新指令", originPID: 10)
        XCTAssertFalse(handoff.popoverDidClose(old.id))
        XCTAssertTrue(handoff.popoverDidClose(current.id))
        XCTAssertTrue(handoff.requestRestore(current.id))
        XCTAssertTrue(handoff.fail(current.id))
        XCTAssertNil(handoff.applicationDidActivate(10))
    }
}
