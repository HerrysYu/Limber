import Foundation
import LimberCore
import XCTest
@testable import LimberPerception

final class AXTreeTests: XCTestCase {
    private let screen = Box(0, 0, 100, 100)

    func testFoldsContainersAndKeepsStableIDsUntilAFullReadSeesRemoval() throws {
        let button = FakeTreeNode("save", role: "AXButton", title: "保存", frame: Box(70, 70, 20, 20), actions: ["AXPress"])
        let group = FakeTreeNode("group", role: "AXGroup", frame: nil, children: [button])
        let root = FakeTreeNode("window", role: "AXWindow", title: "报告", frame: screen, children: [group])
        let reader = UITreeReader()

        let first = reader.read(root: root, appName: "编辑器", bundleID: "test.editor", screen: screen)
        XCTAssertEqual(first.windowTitle, "报告")
        XCTAssertEqual(first.elements.map(\.title), ["保存"])
        XCTAssertEqual(first.elements.first?.role, "button")
        XCTAssertEqual(first.elements.first?.frame, Box(70, 70, 20, 20))
        XCTAssertTrue(first.elements.first?.canPress ?? false)
        let id = try XCTUnwrap(first.elements.first?.id)

        button.data.title = "另存为"
        let changed = reader.read(root: root, appName: "编辑器", bundleID: "test.editor", screen: screen)
        XCTAssertEqual(changed.elements.first?.id, id)
        XCTAssertEqual(changed.elements.first?.title, "另存为")

        root.data.children = []
        _ = reader.read(root: root, appName: "编辑器", bundleID: "test.editor", screen: screen)
        XCTAssertNil(reader.node(for: id))
        root.data.children = [group]
        let returned = reader.read(root: root, appName: "编辑器", bundleID: "test.editor", screen: screen)
        XCTAssertNotEqual(returned.elements.first?.id, id)
    }

    func testSecureAndUnknownFieldsNeverRequestValueOrDescendantText() throws {
        let secretChild = FakeTreeNode("secret-child", role: "AXStaticText", value: "do not read", frame: Box(10, 10, 30, 10))
        let password = FakeTreeNode("password", role: "AXTextField", subrole: "AXSecureTextField", title: "密码",
                                    value: "hunter2", frame: Box(10, 20, 60, 20), children: [secretChild], canSetValue: true)
        let uncertain = FakeTreeNode("uncertain", role: "AXTextField", subroleKnown: false, title: "未知输入",
                                     value: "private", frame: Box(10, 50, 60, 20), canSetValue: true)
        let ordinary = FakeTreeNode("ordinary", role: "AXTextField", title: "用户名", value: "Ada", frame: Box(10, 75, 60, 20))
        let root = FakeTreeNode("window", role: "AXWindow", frame: screen, children: [password, uncertain, ordinary])
        let reader = UITreeReader()

        let result = reader.read(root: root, appName: "应用", bundleID: "test.app", screen: screen)
        XCTAssertTrue(result.elements.contains { $0.isSecure && $0.title == "密码" })
        XCTAssertNil(result.elements.first { $0.title == "密码" }?.value)
        XCTAssertFalse(result.elements.first { $0.title == "密码" }?.canSetValue ?? true)
        XCTAssertEqual(password.detailReads, 0)
        XCTAssertEqual(secretChild.headerReads, 0)
        XCTAssertEqual(secretChild.detailReads, 0)

        let unknownElement: UIElement = try XCTUnwrap(result.elements.first { $0.title == "未知输入" })
        XCTAssertNil(unknownElement.value)
        XCTAssertFalse(unknownElement.canSetValue)
        XCTAssertEqual(uncertain.detailReads, 0)
        XCTAssertEqual(ordinary.detailReads, 1)
        XCTAssertEqual(result.elements.first { $0.title == "用户名" }?.value, "Ada")
        XCTAssertEqual(UITreeReader.role(UITreeHeader(role: "AXTextField", subrole: "AXSearchField")), "searchfield")
    }

    func testDefaultButtonIsReadBeforeChildrenAndExpandedTreeKeepsWindowContext() throws {
        let defaultButton = FakeTreeNode("default", role: "AXButton", title: "发送", frame: Box(80, 80, 10, 10), actions: ["AXPress"])
        let child = FakeTreeNode("row-action", role: "AXButton", title: "打开", frame: Box(25, 25, 20, 10), actions: ["AXPress"])
        let list = FakeTreeNode("list", role: "AXList", title: "结果列表", frame: Box(15, 15, 50, 50), children: [child])
        let window = FakeTreeNode("window", role: "AXWindow", title: "实际窗口", frame: Box(10, 10, 60, 60),
                                  children: [list], defaultButton: defaultButton)
        let clock = FakeTime()
        let reader = UITreeReader(now: { clock.value })

        let initial = reader.read(root: window, appName: "应用", bundleID: "test.app", screen: screen)
        XCTAssertEqual(initial.defaultButton, "发送")
        let listID = try XCTUnwrap(initial.elements.first { $0.title == "结果列表" }?.id)
        let expanded = reader.read(root: list, appName: "应用", bundleID: "test.app", screen: screen,
                                   windowFrame: window.data.frame, pruneMissing: false,
                                   windowTitleOverride: window.data.title, windowIdentity: window.identity,
                                   defaultButton: defaultButton)
        XCTAssertEqual(expanded.windowTitle, "实际窗口")
        XCTAssertEqual(expanded.defaultButton, "发送")
        XCTAssertTrue(expanded.elements.contains { $0.id == listID })
        XCTAssertTrue(expanded.elements.contains { $0.title == "打开" && $0.parent == listID })
        XCTAssertTrue(reader.isInWindow(listID, window.identity))
    }

    func testBudgetReturnsPartialTreeAndCountsUnvisitedSiblings() {
        let clock = FakeTime()
        let first = FakeTreeNode("first", role: "AXButton", title: "有效按钮", frame: Box(1, 1, 10, 10), actions: ["AXPress"],
                                 clock: clock, readCost: 0.1)
        let slow = FakeTreeNode("slow", role: "AXButton", title: "慢按钮", frame: Box(10, 1, 10, 10), actions: ["AXPress"],
                                clock: clock, readCost: 0.4)
        let sibling = FakeTreeNode("sibling", role: "AXButton", title: "后续按钮", frame: Box(20, 1, 10, 10), actions: ["AXPress"],
                                   clock: clock)
        let root = FakeTreeNode("window", role: "AXWindow", title: "窗口", frame: screen,
                                children: [first, slow, sibling], clock: clock, readCost: 0.3)
        let reader = UITreeReader(now: { clock.value })

        let result = reader.read(root: root, appName: "应用", bundleID: "test.app", screen: screen)
        XCTAssertFalse(result.isPoor)
        XCTAssertTrue(result.elements.contains { $0.title == "有效按钮" })
        XCTAssertGreaterThan(result.omitted, 0)
        XCTAssertEqual(sibling.headerReads, 0)
        XCTAssertTrue(root.requestedTimeouts.allSatisfy { $0 > 0 && $0 <= 0.8 })
        XCTAssertTrue(first.requestedTimeouts.allSatisfy { $0 > 0 && $0 <= 0.8 })
        XCTAssertTrue(slow.requestedTimeouts.allSatisfy { $0 > 0 && $0 <= 0.8 })
    }

    func testOneBrokenChildDoesNotStopItsSibling() {
        let broken = FakeTreeNode("broken", role: "AXButton", title: "坏节点", frame: Box(1, 1, 10, 10), failHeader: true)
        let good = FakeTreeNode("good", role: "AXButton", title: "可用", frame: Box(20, 1, 10, 10), actions: ["AXPress"])
        let root = FakeTreeNode("window", role: "AXWindow", frame: screen, children: [broken, good])
        let result = UITreeReader().read(root: root, appName: "应用", bundleID: "test.app", screen: screen)

        XCTAssertTrue(result.elements.contains { $0.title == "可用" })
        XCTAssertGreaterThan(result.omitted, 0)
    }

    func testClippingDropsOffscreenTargetsAndDoesNotReadTheirValues() {
        let outside = FakeTreeNode("outside", role: "AXTextField", title: "屏幕外", value: "not read", frame: Box(110, 10, 20, 20))
        let unknownContainer = FakeTreeNode("unknown-container", role: "AXGroup", frame: nil,
                                            children: [FakeTreeNode("inside", role: "AXButton", title: "在屏内",
                                                                    frame: Box(30, 30, 15, 15), actions: ["AXPress"])])
        let root = FakeTreeNode("window", role: "AXWindow", frame: Box(10, 10, 60, 60), children: [outside, unknownContainer])
        let result = UITreeReader().read(root: root, appName: "应用", bundleID: "test.app", screen: screen)

        XCTAssertEqual(result.elements.map(\.title), ["在屏内"])
        XCTAssertEqual(outside.detailReads, 0)
    }

    func testThreeHundredElementLimitCountsOmittedItemsAndDeduplicatesNodes() {
        let repeated = FakeTreeNode("repeated", role: "AXButton", title: "唯一", frame: Box(1, 1, 10, 10), actions: ["AXPress"])
        let many = (0..<301).map { index in
            FakeTreeNode("many-\(index)", role: "AXButton", title: "按钮\(index)",
                         frame: Box(Double(index % 90), Double(index / 90), 1, 1), actions: ["AXPress"])
        }
        let left = FakeTreeNode("left", role: "AXGroup", frame: nil, children: [repeated])
        let right = FakeTreeNode("right", role: "AXGroup", frame: nil, children: [repeated])
        let root = FakeTreeNode("window", role: "AXWindow", frame: screen, children: [left, right] + many)

        let result = UITreeReader().read(root: root, appName: "应用", bundleID: "test.app", screen: screen)
        XCTAssertEqual(result.elements.count, 300)
        XCTAssertEqual(result.omitted, 2)
        XCTAssertEqual(result.elements.filter { $0.title == "唯一" }.count, 1)
    }

    func testHitAndPartialExpandLeaveRoomForWindowIDs() throws {
        let buttons = (0..<300).map { index in
            FakeTreeNode("b\(index)", role: "AXButton", title: "按钮\(index)",
                         frame: Box(Double(index % 90), Double(index / 90), 1, 1), actions: ["AXPress"])
        }
        let root = FakeTreeNode("window", role: "AXWindow", frame: screen, children: buttons)
        let reader = UITreeReader()
        let full = reader.read(root: root, appName: "应用", bundleID: "test.app", screen: screen)
        XCTAssertEqual(full.elements.count, 300)
        let preserved = try XCTUnwrap(full.elements.first?.id)

        let hit = FakeTreeNode("hit", role: "AXButton", title: "命中", frame: Box(90, 90, 5, 5), actions: ["AXPress"])
        XCTAssertNotNil(reader.element(hit, screen: screen, window: nil))
        XCTAssertEqual(reader.count, 301)
        XCTAssertNotNil(reader.node(for: preserved))
        XCTAssertTrue(reader.isInWindow(preserved, root.identity))

        let expanded = reader.read(root: buttons[0], appName: "应用", bundleID: "test.app", screen: screen,
                                   windowFrame: screen, pruneMissing: false, windowTitleOverride: "主窗口",
                                   windowIdentity: root.identity)
        XCTAssertEqual(expanded.windowTitle, "主窗口")
        XCTAssertTrue(reader.isInWindow(preserved, root.identity))
    }

    func testIdentifierTableIsBoundedAndEvictsOnlyWhenCapacityRequiresIt() {
        let reader = UITreeReader()
        var firstID: Int?
        for index in 0...UITreeReader.maxEntries {
            let node = FakeTreeNode("target-\(index)", role: "AXButton", title: "按钮", frame: Box(1, 1, 10, 10), actions: ["AXPress"])
            let result = reader.element(node, screen: screen, window: nil)
            if index == 0 { firstID = result?.id }
            if index == UITreeReader.maxEntries { XCTAssertNotNil(result) }
        }
        XCTAssertEqual(reader.count, UITreeReader.maxEntries)
        if let firstID { XCTAssertNil(reader.node(for: firstID)) }
    }
}

private final class FakeTime {
    var value: TimeInterval = 0
    func advance(_ delta: TimeInterval) { value += delta }
}

private final class FakeTreeNode: UITreeNode {
    let identity: AnyHashable
    let scope: AnyHashable
    var data: UITreeHeader
    var storedValue: String?
    var canSetValue: Bool
    var headerReads = 0
    var detailReads = 0
    var settableReads = 0
    var requestedTimeouts: [TimeInterval] = []
    var failHeader: Bool
    var readCost: TimeInterval
    var clock: FakeTime?

    init(_ id: String, scope: AnyHashable = AnyHashable("test.app"), role: String? = nil,
         roleKnown: Bool = true, subrole: String? = nil, subroleKnown: Bool = true,
         title: String? = nil, value: String? = nil, frame: Box? = nil, isFocused: Bool = false,
         isEnabled: Bool = true, isHidden: Bool = false, actions: Set<String> = [],
         children: [any UITreeNode] = [], defaultButton: (any UITreeNode)? = nil,
         canSetValue: Bool = false, failHeader: Bool = false, clock: FakeTime? = nil,
         readCost: TimeInterval = 0) {
        identity = AnyHashable(id)
        self.scope = scope
        data = UITreeHeader(role: role, roleKnown: roleKnown, subrole: subrole, subroleKnown: subroleKnown,
                            title: title, frame: frame, isFocused: isFocused, isEnabled: isEnabled,
                            isHidden: isHidden, actions: actions, children: children, defaultButton: defaultButton)
        storedValue = value
        self.canSetValue = canSetValue
        self.failHeader = failHeader
        self.clock = clock
        self.readCost = readCost
    }

    func header(timeout: () -> TimeInterval, allowed: () -> Bool) -> UITreeHeader? {
        headerReads += 1
        let limit = timeout()
        requestedTimeouts.append(limit)
        if let clock, readCost > 0 {
            clock.advance(min(readCost, max(0, limit)))
            if readCost > limit { return nil }
        }
        guard allowed(), !failHeader else { return nil }
        return data
    }

    func details(timeout: () -> TimeInterval, allowed: () -> Bool) -> UITreeDetails {
        detailReads += 1
        let limit = timeout()
        requestedTimeouts.append(limit)
        guard allowed(), limit > 0 else { return UITreeDetails() }
        return UITreeDetails(value: storedValue, canSetValue: canSetValue)
    }

    func valueIsSettable(timeout: () -> TimeInterval, allowed: () -> Bool) -> Bool {
        settableReads += 1
        requestedTimeouts.append(timeout())
        return allowed() && canSetValue
    }
}
