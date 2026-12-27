import CoreGraphics
import LimberCore
import SwiftUI
import XCTest
@testable import Limber

final class SettingsTests: XCTestCase {
    func testSectionsAndDefaultContentSizeFollowDesign() {
        XCTAssertEqual(SettingsSection.allCases.map(\.title), [
            "通用", "声音", "手感", "先问再做", "不看名单", "模型和费用"
        ])
        XCTAssertEqual(SettingsValues.contentSize, CGSize(width: 880, height: 600))
    }

    func testAvailableAppsAreValidUniqueAndExcludeBlockedApps() {
        let running = [
            Preferences.BlockedApp(bundleID: "com.example.mail", name: "邮件"),
            Preferences.BlockedApp(bundleID: "com.example.browser", name: "浏览器"),
            Preferences.BlockedApp(bundleID: "com.example.browser", name: "重复浏览器"),
            Preferences.BlockedApp(bundleID: "  ", name: "无编号"),
            Preferences.BlockedApp(bundleID: "com.example.empty", name: "  ")
        ]
        let blocked = [Preferences.BlockedApp(bundleID: "com.example.mail", name: "邮件")]

        XCTAssertEqual(SettingsValues.availableApps(running, excluding: blocked), [running[1]])
    }

    func testCustomRiskWordsRoundTripAndCanBeDisabled() {
        XCTAssertEqual(
            SettingsValues.riskWords(from: "提交、 发布,提交\nlaunch"),
            ["提交", "发布", "launch"]
        )
        XCTAssertEqual(SettingsValues.riskWordsText(["提交", "发布"]), "提交、发布")

        var policy = RiskPolicy()
        SettingsValues.setRisk(.custom, enabled: false, in: &policy)
        XCTAssertNil(policy.assess(title: "批准"))
        SettingsValues.setRisk(.custom, enabled: true, in: &policy)
        policy.customWords = ["批准"]
        XCTAssertEqual(policy.assess(title: "批准"), .custom)
    }

    func testMotionPreviewUsesPreferenceValuesAndNeverOverflows() {
        var tuning = MotionTuning()
        XCTAssertEqual(SettingsValues.motionMilliseconds(tuning), 294)

        tuning.speed = 2
        XCTAssertLessThan(SettingsValues.motionMilliseconds(tuning), 294)
        tuning.base = .infinity
        tuning.perBit = .nan
        tuning.shortest = 100_000_000
        tuning.longest = .infinity
        XCTAssertLessThanOrEqual(SettingsValues.motionMilliseconds(tuning), 6_000)
        XCTAssertGreaterThan(SettingsValues.motionMilliseconds(tuning), 0)
    }

    @MainActor
    func testSettingsRowKeepsLongRightControlOnOneLine() throws {
        var measured = CGSize.zero
        let badge = Text("连按两次 Esc")
            .font(.system(size: 22))
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .background {
                GeometryReader { proxy in
                    let _ = (measured = proxy.size)
                    Color.clear
                }
            }

        let controlRenderer = ImageRenderer(content: badge
            .environment(\.dynamicTypeSize, .accessibility3)
            .environment(\.colorScheme, .light))
        controlRenderer.scale = 1
        let requiredWidth = CGFloat(try XCTUnwrap(controlRenderer.cgImage).width)
        measured = .zero

        let row = SettingsRow(title: "立刻停手", detail: "这段较长的说明用来检查放大字号时文字会不会互相挤压") {
            badge
        }
        .frame(width: 360, height: 240, alignment: .center)
        .environment(\.dynamicTypeSize, .accessibility3)
        .environment(\.colorScheme, .light)

        let rowRenderer = ImageRenderer(content: row)
        rowRenderer.scale = 1
        _ = try XCTUnwrap(rowRenderer.cgImage)
        XCTAssertGreaterThan(measured.width, 0, "设置行应完成布局")
        XCTAssertEqual(measured.width, requiredWidth, accuracy: 1, "右侧控件要保留完整文字宽度，不应折行")
    }
}
