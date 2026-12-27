import AppKit
import SwiftUI

@MainActor
enum ApplicationMenuBuilder {
    static func make() -> NSMenu {
        let main = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu(title: "顺手")
        appMenu.addItem(item("退出顺手", action: "terminate:", key: "q"))
        appItem.submenu = appMenu
        main.addItem(appItem)

        let editItem = NSMenuItem(title: "编辑", action: nil, keyEquivalent: "")
        let editMenu = NSMenu(title: "编辑")
        editMenu.addItem(item("撤销", action: "undo:", key: "z"))
        let redo = item("重做", action: "redo:", key: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(redo)
        editMenu.addItem(.separator())
        editMenu.addItem(item("剪切", action: "cut:", key: "x"))
        editMenu.addItem(item("复制", action: "copy:", key: "c"))
        editMenu.addItem(item("粘贴", action: "paste:", key: "v"))
        editMenu.addItem(item("全选", action: "selectAll:", key: "a"))
        editItem.submenu = editMenu
        main.addItem(editItem)

        let windowItem = NSMenuItem(title: "窗口", action: nil, keyEquivalent: "")
        let windowMenu = NSMenu(title: "窗口")
        windowMenu.addItem(item("关闭窗口", action: "performClose:", key: "w"))
        windowItem.submenu = windowMenu
        main.addItem(windowItem)
        return main
    }

    private static func item(_ title: String, action: String, key: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: NSSelectorFromString(action), keyEquivalent: key)
        // nil target 让当前文本框或窗口响应，不合成键鼠事件。
        item.target = nil
        return item
    }
}

@MainActor
final class AppWindows: NSObject, NSWindowDelegate {
    private let model: AppModel
    private var settingsWindow: NSWindow?
    private var onboardingWindow: NSWindow?

    var onOnboardingVisibilityChanged: (Bool) -> Void = { _ in }

    init(model: AppModel) {
        self.model = model
    }

    func showSettings() {
        if let settingsWindow {
            settingsWindow.makeKeyAndOrderFront(nil)
            NSApp.activate()
            return
        }
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: NSSize(width: 880, height: 600)),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = "设置"
        window.contentViewController = NSHostingController(rootView: SettingsView(model: model))
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
        settingsWindow = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    func showOnboarding(step: Int? = nil) {
        if let onboardingWindow {
            onboardingWindow.makeKeyAndOrderFront(nil)
            NSApp.activate()
            return
        }
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: NSSize(width: 720, height: 560)),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = "第一次打开"
        window.contentViewController = NSHostingController(rootView: OnboardingView(
            model: model,
            step: step,
            progressStore: UserDefaultsOnboardingProgressStore(defaults: .standard)
        ))
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
        onboardingWindow = window
        onOnboardingVisibilityChanged(true)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    func closeOnboarding() { onboardingWindow?.close() }

    func closeAll() {
        settingsWindow?.close()
        onboardingWindow?.close()
    }

    func windowWillClose(_ notification: Notification) {
        guard let closing = notification.object as? NSWindow else { return }
        if let settingsWindow, closing === settingsWindow {
            settingsWindow.delegate = nil
            settingsWindow.contentViewController = nil
            self.settingsWindow = nil
        }
        if let onboardingWindow, closing === onboardingWindow {
            onOnboardingVisibilityChanged(false)
            onboardingWindow.delegate = nil
            onboardingWindow.contentViewController = nil
            self.onboardingWindow = nil
        }
    }
}
