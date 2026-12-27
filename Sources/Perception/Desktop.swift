import AppKit
import Foundation
import LimberCore
import LimberOperator

/// 前台应用快照；`pid` 不可得时为 0。
struct FrontApp: Equatable, Sendable {
    let name: String
    let bundleID: String
    let pid: pid_t
}

protocol FrontAppActivationSource: Sendable {
    func observe(_ handler: @escaping @Sendable (FrontApp) -> Void) -> UUID
    func remove(_ id: UUID)
}

/// 前台通知带有触发事件自己的应用，不能延迟后再读当前前台。
final class WorkspaceActivationSource: FrontAppActivationSource, @unchecked Sendable {
    private let lock = NSLock()
    private var tokens: [UUID: NSObjectProtocol] = [:]

    func observe(_ handler: @escaping @Sendable (FrontApp) -> Void) -> UUID {
        let id = UUID()
        let token = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            handler(Self.snapshot(app))
        }
        lock.withLock { tokens[id] = token }
        return id
    }

    func remove(_ id: UUID) {
        let token = lock.withLock { tokens.removeValue(forKey: id) }
        if let token { NSWorkspace.shared.notificationCenter.removeObserver(token) }
    }

    static func snapshot(_ app: NSRunningApplication) -> FrontApp {
        FrontApp(name: app.localizedName ?? "", bundleID: app.bundleIdentifier ?? "", pid: app.processIdentifier)
    }
}

final class FrontAppWatcher: @unchecked Sendable {
    private let lock = NSLock()
    private let source: FrontAppActivationSource
    private var token: UUID?
    private var installing = false
    private var changed: (@Sendable (FrontApp) -> Void)?

    init(source: FrontAppActivationSource) { self.source = source }

    /// 重复注册只换闭包，不重复装系统观察者，也不补发当前前台。
    func watch(_ handler: @escaping @Sendable (FrontApp) -> Void) {
        let install = lock.withLock { () -> Bool in
            changed = handler
            guard token == nil, !installing else { return false }
            installing = true
            return true
        }
        guard install else { return }
        let newToken = source.observe { [weak self] app in self?.deliver(app) }
        let keep = lock.withLock { () -> Bool in
            installing = false
            guard changed != nil else { return false }
            token = newToken
            return true
        }
        if !keep { source.remove(newToken) }
    }

    func unwatch() {
        let oldToken = lock.withLock { () -> UUID? in
            changed = nil
            guard let token else { return nil }
            self.token = nil
            return token
        }
        if let oldToken { source.remove(oldToken) }
    }

    private func deliver(_ app: FrontApp) {
        let handler = lock.withLock { changed }
        handler?(app)
    }

    deinit { unwatch() }
}

/// 桌面入口。这里不读无障碍树、不截屏。
final class Desktop: @unchecked Sendable {
    private let frontProvider: @Sendable () -> FrontApp
    private let windowHit: WindowHit
    private let appFinder: AppFinder
    private let watcher: FrontAppWatcher

    init() {
        frontProvider = {
            guard let app = NSWorkspace.shared.frontmostApplication else { return FrontApp(name: "", bundleID: "", pid: 0) }
            return WorkspaceActivationSource.snapshot(app)
        }
        windowHit = WindowHit()
        appFinder = AppFinder()
        watcher = FrontAppWatcher(source: WorkspaceActivationSource())
    }

    init(front: @escaping @Sendable () -> FrontApp, windowHit: WindowHit, appFinder: AppFinder,
         activationSource: FrontAppActivationSource) {
        frontProvider = front
        self.windowHit = windowHit
        self.appFinder = appFinder
        watcher = FrontAppWatcher(source: activationSource)
    }

    func front() -> FrontApp { frontProvider() }
    func watch(_ changed: @escaping @Sendable (FrontApp) -> Void) { watcher.watch(changed) }
    func unwatch() { watcher.unwatch() }
    func hit(_ point: Vec) async -> FrontApp? { await windowHit.hit(point) }
    func openApp(_ name: String) async -> Result<String, ToolRequest.Problem> { await appFinder.openApp(name) }
}
