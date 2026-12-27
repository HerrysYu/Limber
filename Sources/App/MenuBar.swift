import AppKit
import Combine
import LimberOperator
import SwiftUI

enum MenuIcon: CaseIterable {
    case off
    case running
    case listening
    case acting
    case yielded

    var image: NSImage { Paint.menuIcon(for: self) }

    var title: String {
        switch self {
        case .off: return "没开"
        case .running: return "开着"
        case .listening: return "在听"
        case .acting: return "在做"
        case .yielded: return "让给你了"
        }
    }

    static func resolve(isRunning: Bool, isConnected: Bool, mood: Status.Mood) -> MenuIcon {
        guard isRunning else { return .off }
        guard isConnected else { return .running }
        switch mood {
        case .listening: return .listening
        case .acting: return .acting
        case .yielded: return .yielded
        case .idle, .thinking, .asking, .stopped, .done, .offline, .unable: return .running
        }
    }
}

enum MenuSessionPresentation {
    static func shouldCancelInstruction(isRunning: Bool, mood: Status.Mood) -> Bool {
        !isRunning || mood == .stopped
    }

    static func statusLabel(isRunning: Bool, isConnected: Bool, mood: Status.Mood) -> String {
        guard isRunning else { return MenuIcon.off.title }
        if mood == .offline { return "连接断了" }
        if !isConnected { return "正在连接" }
        return MenuIcon.resolve(isRunning: isRunning, isConnected: isConnected, mood: mood).title
    }

    static func connectionNotice(isRunning: Bool, isConnected: Bool, mood: Status.Mood) -> String? {
        guard isRunning else { return nil }
        if mood == .offline { return "连接断了，仍可收工。" }
        if !isConnected { return "正在连接" }
        return nil
    }
}

/// 菜单栏入口和键盘可用的弹出面板。
@MainActor
final class MenuBar: NSObject, NSPopoverDelegate {
    private let model: AppModel
    private let popover = NSPopover()
    private var hostingController: NSHostingController<MenuPanel>?
    private var statusItem: NSStatusItem?
    private var observations = Set<AnyCancellable>()
    private var isInvalidated = false
    private var refreshScheduled = false
    private let workspaceNotifications = NSWorkspace.shared.notificationCenter
    private var lastExternalApplication: NSRunningApplication?
    private var openingApplication: NSRunningApplication?
    private var pendingOrigin: NSRunningApplication?
    private var handoff = InstructionHandoff()
    private var restorationTimeout: Task<Void, Never>?

    init(model: AppModel) {
        self.model = model
        super.init()

        let host = NSHostingController(rootView: MenuPanel(
            model: model,
            onSubmitInstruction: { [weak self] text in self?.submitInstruction(text) },
            onStartSession: { [weak self] in self?.toggleSessionFromMenu() },
            onFinishSession: { [weak self] in self?.toggleSessionFromMenu() }
        ))
        host.sizingOptions = [.preferredContentSize]
        host.preferredContentSize = NSSize(width: 360, height: 310)
        hostingController = host

        popover.contentViewController = host
        popover.contentSize = NSSize(width: 360, height: 310)
        popover.behavior = .transient
        popover.delegate = self
        lastExternalApplication = externalApplication(NSWorkspace.shared.frontmostApplication)
        workspaceNotifications.addObserver(self, selector: #selector(applicationDidActivate(_:)),
                                           name: NSWorkspace.didActivateApplicationNotification, object: nil)
        workspaceNotifications.addObserver(self, selector: #selector(applicationDidTerminate(_:)),
                                           name: NSWorkspace.didTerminateApplicationNotification, object: nil)

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem = item
        item.button?.target = self
        item.button?.action = #selector(togglePopover(_:))
        item.button?.imagePosition = .imageOnly
        item.button?.toolTip = "顺手"

        Publishers.CombineLatest(model.$isRunning, model.$status)
            .sink { [weak self] isRunning, status in
                guard MenuSessionPresentation.shouldCancelInstruction(isRunning: isRunning, mood: status.mood) else { return }
                MainActor.assumeIsolated { self?.cancelInstruction() }
            }
            .store(in: &observations)
        model.$isRunning
            .combineLatest(model.$isConnected, model.$status)
            .sink { [weak self] _, _, _ in
                Task { @MainActor [weak self] in
                    self?.scheduleRefresh()
                }
            }
            .store(in: &observations)
        model.$note.sink { [weak self] _ in
            Task { @MainActor [weak self] in self?.scheduleRefresh() }
        }
        .store(in: &observations)
        model.$notice.sink { [weak self] _ in
            Task { @MainActor [weak self] in self?.scheduleRefresh() }
        }
        .store(in: &observations)
        model.$today.sink { [weak self] _ in
            Task { @MainActor [weak self] in self?.scheduleRefresh() }
        }
        .store(in: &observations)
        updateIcon()
    }

    required init?(coder: NSCoder) { nil }

    func close() {
        cancelInstruction()
        closePopover()
        openingApplication = nil
    }

    func cancelInstruction() {
        restorationTimeout?.cancel()
        restorationTimeout = nil
        handoff.cancel()
        pendingOrigin = nil
    }

    func popoverDidClose(_ notification: Notification) {
        guard let ticket = handoff.ticket, handoff.popoverDidClose(ticket.id) else { return }
        guard let origin = pendingOrigin, origin.processIdentifier == ticket.originPID, !origin.isTerminated else {
            failInstruction(ticket.id, notice: "刚才的应用已经关了，指令没有发送。")
            return
        }
        guard handoff.requestRestore(ticket.id) else {
            failInstruction(ticket.id, notice: "没能切回刚才的应用，指令没有发送。")
            return
        }
        if NSWorkspace.shared.frontmostApplication?.processIdentifier == ticket.originPID {
            finishInstruction(handoff.applicationDidActivate(ticket.originPID))
            return
        }
        let requested = origin.activate(options: [])
        if NSWorkspace.shared.frontmostApplication?.processIdentifier == ticket.originPID {
            finishInstruction(handoff.applicationDidActivate(ticket.originPID))
            return
        }
        guard requested else {
            failInstruction(ticket.id, notice: "没能切回刚才的应用，指令没有发送。")
            return
        }
        restorationTimeout?.cancel()
        restorationTimeout = Task { @MainActor [weak self] in
            do { try await Task.sleep(nanoseconds: 1_500_000_000) } catch { return }
            guard let self, self.handoff.ticket?.id == ticket.id else { return }
            self.failInstruction(ticket.id, notice: "没能确认刚才的应用已回到前台，指令没有发送。")
        }
    }

    private func closePopover() {
        guard popover.isShown else { return }
        popover.performClose(nil)
    }

    func invalidate() {
        guard !isInvalidated else { return }
        isInvalidated = true
        cancelInstruction()
        closePopover()
        openingApplication = nil
        workspaceNotifications.removeObserver(self)
        observations.removeAll()
        popover.delegate = nil
        popover.contentViewController = nil
        hostingController = nil
        if let statusItem {
            statusItem.button?.target = nil
            statusItem.button?.action = nil
            NSStatusBar.system.removeStatusItem(statusItem)
            self.statusItem = nil
        }
    }

    @objc private func togglePopover(_ sender: NSStatusBarButton) {
        guard !isInvalidated else { return }
        if popover.isShown {
            cancelInstruction()
            closePopover()
            openingApplication = nil
            return
        }
        let current = externalApplication(NSWorkspace.shared.frontmostApplication)
        if let current { lastExternalApplication = current }
        openingApplication = current ?? validLastExternalApplication()
        updatePanelSize(force: true)
        popover.animates = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        NSApp.activate()
        popover.show(relativeTo: sender.bounds, of: sender, preferredEdge: .minY)
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.isInvalidated,
                  let window = self.hostingController?.view.window else { return }
            window.makeKey()
            if let field = self.instructionField(in: window.contentView) {
                _ = window.makeFirstResponder(field)
            }
        }
    }

    private func updateIcon() {
        guard !isInvalidated else { return }
        let icon = MenuIcon.resolve(
            isRunning: model.isRunning,
            isConnected: model.isConnected,
            mood: model.status.mood
        )
        statusItem?.button?.image = icon.image
        let title = MenuSessionPresentation.statusLabel(
            isRunning: model.isRunning,
            isConnected: model.isConnected,
            mood: model.status.mood
        )
        statusItem?.button?.setAccessibilityLabel("顺手，\(title)")
        statusItem?.button?.toolTip = "顺手，\(title)"
    }

    private func scheduleRefresh() {
        guard !isInvalidated, !refreshScheduled else { return }
        refreshScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.refreshScheduled = false
            self.updateIcon()
            if self.popover.isShown { self.updatePanelSize() }
        }
    }

    private func updatePanelSize(force: Bool = false) {
        guard !isInvalidated, let host = hostingController, force || popover.isShown else { return }
        let baseline = model.isRunning ? 437.0 : 310.0
        host.view.setFrameSize(NSSize(width: 360, height: baseline))
        host.view.layoutSubtreeIfNeeded()
        let measured = host.view.fittingSize.height
        let height = measured.isFinite && measured > 0 ? min(680, max(baseline, measured)) : baseline
        let size = NSSize(width: 360, height: height)
        host.preferredContentSize = size
        popover.contentSize = size
    }

    private func submitInstruction(_ text: String) {
        cancelInstruction()
        guard let origin = applicationToReturnTo() else {
            model.notice = "找不到刚才的应用，指令没有发送。"
            return
        }
        pendingOrigin = origin
        _ = handoff.begin(text, originPID: origin.processIdentifier)
        if popover.isShown { closePopover() }
        else if let ticket = handoff.ticket { failInstruction(ticket.id, notice: "菜单已经关闭，指令没有发送。") }
    }

    private func toggleSessionFromMenu() {
        cancelInstruction()
        let origin = applicationToReturnTo()
        closePopover()
        if let origin, !origin.isTerminated { _ = origin.activate(options: []) }
        openingApplication = nil
        model.toggleSession()
    }

    private func applicationToReturnTo() -> NSRunningApplication? {
        guard let openingApplication else { return nil }
        return externalApplication(openingApplication)
    }

    private func validLastExternalApplication() -> NSRunningApplication? {
        guard let lastExternalApplication, !lastExternalApplication.isTerminated else { return nil }
        return lastExternalApplication
    }

    private func externalApplication(_ app: NSRunningApplication?) -> NSRunningApplication? {
        guard let app, app.processIdentifier != ProcessInfo.processInfo.processIdentifier, !app.isTerminated else { return nil }
        return app
    }

    @objc private func applicationDidActivate(_ notification: Notification) {
        guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
        if let external = externalApplication(app) { lastExternalApplication = external }
        guard let ticket = handoff.ticket, handoff.isRestoreRequested else { return }
        if app.processIdentifier == ticket.originPID {
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == ticket.originPID else { return }
            finishInstruction(handoff.applicationDidActivate(app.processIdentifier))
        } else if app.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            failInstruction(ticket.id, notice: "切回了别的应用，指令没有发送。")
        }
    }

    @objc private func applicationDidTerminate(_ notification: Notification) {
        guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              let ticket = handoff.ticket, app.processIdentifier == ticket.originPID else { return }
        failInstruction(ticket.id, notice: "刚才的应用已经关了，指令没有发送。")
    }

    private func finishInstruction(_ text: String?) {
        guard let text else { return }
        restorationTimeout?.cancel()
        restorationTimeout = nil
        pendingOrigin = nil
        openingApplication = nil
        model.instruct(text)
    }

    private func failInstruction(_ id: UInt64, notice: String) {
        guard handoff.fail(id) else { return }
        restorationTimeout?.cancel()
        restorationTimeout = nil
        pendingOrigin = nil
        openingApplication = nil
        model.notice = notice
    }

    private func instructionField(in view: NSView?) -> NSTextField? {
        guard let view else { return nil }
        if let field = view as? NSTextField, field.identifier?.rawValue == "limber.instruction" {
            return field
        }
        for child in view.subviews {
            if let field = instructionField(in: child) { return field }
        }
        return nil
    }
}
