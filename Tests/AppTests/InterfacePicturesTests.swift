import AppKit
import LimberCore
import LimberOperator
import SwiftUI
import XCTest
@testable import Limber

@MainActor
final class InterfacePicturesTests: XCTestCase {
    func testConfirmationPictures() throws {
        let examples: [(RiskKind, String, String, String)] = [
            (.send, "发送", "“发送”，在信笺的“新邮件”窗口", "发给王老师，抄送李老师，带 1 个附件"),
            (.pay, "付款", "“购买”，在测试商店的结账窗口", "购买 1 件测试商品，共 12 元"),
            (.delete, "删除", "“删除”，在旧草稿窗口", "旧草稿将被移到废纸篓。"),
            (.overwrite, "覆盖", "“替换”，在存储文件窗口", "报告.pdf 已存在，用刚准备的版本替换。"),
            (.custom, "自定义", "“提交”，在自定义风险窗口", "按钮上有“提交”字样。")
        ]

        for (index, example) in examples.enumerated() {
            let question = Question(id: index + 1, kind: example.0, action: example.2, summary: example.3)
            let view = FloatView()
            view.show(Status(.asking, question.kind.question))
            view.presentConfirmation(question)
            view.setFrameSize(NSSize(width: 462, height: view.desiredHeight))
            view.step(dt: 10)
            _ = try LooksTests.paint(view, on: Paint.color(0xB9CDD2), name: "确认-\(example.1)")
        }
    }

    func testMenuPictures() throws {
        let idle = AppModel()
        try paintMenu(idle, name: "菜单-没开")
        try paintMenu(idle, name: "菜单-暗色-没开-开始", colorScheme: .dark)

        let disconnected = AppModel()
        disconnected.isRunning = true
        disconnected.isConnected = false
        disconnected.status = Status(.offline, "连不上 OpenAI，正在重连")
        disconnected.note.goal = "把下载里最新的 PDF 发给王老师"
        disconnected.note.next = "重新连接后继续"
        try paintMenu(disconnected, name: "菜单-断线")

        let recent = AppModel()
        recent.isRunning = true
        recent.isConnected = true
        recent.status = Status(.acting, "填抄送")
        var note = TaskNote()
        note.goal = "把下载里最新的 PDF 发给王老师"
        note.now = "填抄送"
        note.next = "停下来让你确认，再发送"
        note.wish("再抄送一份给李老师")
        note.record("选中“期末报告-终稿.pdf”", .done, milliseconds: 300)
        note.record("拖进邮件当附件", .done, milliseconds: 600)
        note.record("填收件人“王老师”", .done, milliseconds: 200)
        note.record("点“发送”", .cancelled, milliseconds: 0, remark: "你改主意了")
        recent.note = note
        try paintMenu(recent, name: "菜单-最近步骤")
    }

    func testMenuIconPictures() throws {
        for icon in MenuIcon.allCases {
            let host = pictureHost(MenuIconPicture(icon: icon), size: NSSize(width: 120, height: 82))
            _ = try LooksTests.paint(host, on: Paint.color(0xB9CDD2), name: "菜单图标-\(icon.title)")
        }
    }

    func testFiveOnboardingPictures() throws {
        for step in 0...4 {
            let model = AppModel()
            if step == 1 {
                model.permissions = [.control]
            } else if step >= 2 {
                model.permissions = Set(AppPermission.allCases)
            }
            if step >= 3 { model.hasKey = true }
            let host = pictureHost(OnboardingView(model: model, step: step), size: NSSize(width: 720, height: 560))
            _ = try LooksTests.paint(host, on: Paint.color(0xB9CDD2), name: "引导-第\(step + 1)步")
            if step == 1 {
                let darkHost = pictureHost(OnboardingView(model: model, step: step), size: NSSize(width: 720, height: 560), colorScheme: .dark)
                _ = try LooksTests.paint(darkHost, on: Paint.color(0x111B1F), name: "引导-暗色-第2步")
            }
        }
    }

    func testSixSettingsPictures() throws {
        for section in SettingsSection.allCases {
            let model = AppModel()
            model.hasKey = true
            if section == .blockedApps {
                model.change {
                    $0.blockedApps.append(.init(bundleID: "com.example.bank", name: "测试银行"))
                }
            }
            let host = pictureHost(SettingsView(model: model, section: section), size: SettingsView.defaultContentSize)
            let rep = try LooksTests.paint(host, on: Paint.color(0xB9CDD2), name: "设置-\(section.title)")
            if section == .general {
                LooksTests.near(rep, 870, 300, Paint.color(0xFFFFFF), "浅色设置底色")
                let darkHost = pictureHost(SettingsView(model: model, section: section), size: SettingsView.defaultContentSize, colorScheme: .dark)
                let dark = try LooksTests.paint(darkHost, on: Paint.color(0x111B1F), name: "设置-暗色-通用")
                LooksTests.near(dark, 870, 300, Paint.color(0x1A272C), "暗色设置底色")
            } else if section == .modelsAndCosts {
                let darkHost = pictureHost(SettingsView(model: model, section: section), size: SettingsView.defaultContentSize, colorScheme: .dark)
                _ = try LooksTests.paint(darkHost, on: Paint.color(0x111B1F), name: "设置-暗色-模型和费用")
            }
        }
    }

    func testDarkLargeAndLongPictures() throws {
        let large = SettingsView(model: AppModel(), section: .askFirst)
            .environment(\.dynamicTypeSize, .accessibility3)
        let largeHost = pictureHost(large, size: SettingsView.defaultContentSize)
        _ = try LooksTests.paint(largeHost, on: Paint.color(0xB9CDD2), name: "设置-大字号")

        let longModel = AppModel()
        longModel.isRunning = true
        longModel.isConnected = true
        longModel.status = Status(.acting, "处理中")
        var note = TaskNote()
        note.goal = String(repeating: "把最新报告整理好并发给项目组成员；", count: 10)
        note.now = String(repeating: "正在检查附件名称和收件人；", count: 10)
        note.next = String(repeating: "全部核对完成后再停下来确认；", count: 8)
        for index in 1...8 {
            note.record(String(repeating: "第\(index)步：检查下载文件和邮件内容；", count: 4), .done, milliseconds: index * 250)
        }
        note.record(String(repeating: "准备发送消息；", count: 12), .cancelled, milliseconds: 0, remark: "你改主意了")
        longModel.note = note
        try paintMenu(longModel, name: "菜单-长文滚动")
    }

    private func paintMenu(_ model: AppModel, name: String, colorScheme: ColorScheme = .light) throws {
        let host = pictureHost(MenuPanel(model: model), size: NSSize(width: 360, height: 680), colorScheme: colorScheme)
        let fitted = host.fittingSize
        let height = fitted.height.isFinite && fitted.height > 0 ? min(680, fitted.height) : 680
        host.setFrameSize(NSSize(width: 360, height: height))
        host.layoutSubtreeIfNeeded()
        let back = colorScheme == .dark ? Paint.color(0x111B1F) : Paint.color(0xB9CDD2)
        _ = try LooksTests.paint(host, on: back, name: name)
    }

    private func pictureHost<Content: View>(_ content: Content, size: NSSize, colorScheme: ColorScheme = .light) -> NSView {
        let view = content.environment(\.colorScheme, colorScheme)
        let host = NSHostingView(rootView: view)
        host.appearance = NSAppearance(named: colorScheme == .dark ? .darkAqua : .aqua)
        host.setFrameSize(size)
        host.layoutSubtreeIfNeeded()
        return host
    }
}

@MainActor
private struct MenuIconPicture: View {
    let icon: MenuIcon

    var body: some View {
        VStack(spacing: 8) {
            Image(nsImage: icon.image)
                .resizable()
                .renderingMode(.template)
                .frame(width: 26, height: 18)
            Text(icon.title)
                .font(.footnote)
        }
        .frame(width: 120, height: 82)
        .background(UIInk.page)
        .foregroundStyle(UIInk.ink)
    }
}
