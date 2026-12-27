import AppKit
import ServiceManagement
import LimberCore

enum LoginItemStatus: Equatable {
    case enabled, requiresApproval, disabled, unavailable

    var isRegistered: Bool { self == .enabled || self == .requiresApproval }
}

@MainActor
protocol LoginItemManaging: AnyObject {
    var status: LoginItemStatus { get }
    func register() throws
    func unregister() throws
}

@MainActor
private final class SystemLoginItem: LoginItemManaging {
    var status: LoginItemStatus {
        switch SMAppService.mainApp.status {
        case .enabled: return .enabled
        case .requiresApproval: return .requiresApproval
        case .notRegistered: return .disabled
        case .notFound: return .unavailable
        @unknown default: return .unavailable
        }
    }

    func register() throws { try SMAppService.mainApp.register() }
    func unregister() throws { try SMAppService.mainApp.unregister() }
}

/// 把 AppModel 的服务闭包接到 macOS 系统能力。
@MainActor
final class MacControls {
    private weak var model: AppModel?
    private let hotKey: GlobalHotKey
    private let loginItem: LoginItemManaging
    private let permissionRequests: PermissionRequests
    private let runningAppsProvider: () -> [Preferences.BlockedApp]
    private let selfBundleID: String?
    private var isInstalled = false
    private var isValid = true
    private var hotKeyNotice: String?
    private var loginNotice: String?
    private var lastReportedNotice: String?

    convenience init(model: AppModel) {
        self.init(model: model, hotKey: GlobalHotKey(), loginItem: SystemLoginItem(), permissionRequests: PermissionRequests(),
                  runningAppsProvider: Self.systemRunningApps, selfBundleID: Bundle.main.bundleIdentifier)
    }

    init(model: AppModel, hotKey: GlobalHotKey, loginItem: LoginItemManaging, permissionRequests: PermissionRequests,
         runningAppsProvider: @escaping () -> [Preferences.BlockedApp], selfBundleID: String?) {
        self.model = model
        self.hotKey = hotKey
        self.loginItem = loginItem
        self.permissionRequests = permissionRequests
        self.runningAppsProvider = runningAppsProvider
        self.selfBundleID = selfBundleID
    }

    func install() {
        guard !isInstalled, let model else { return }
        isInstalled = true
        isValid = true
        model.applyPreferences = { [weak self, weak model] proposed in
            guard let model else { return proposed }
            guard let self, self.isValid else { return model.preferences }
            return self.apply(proposed, previous: model.preferences)
        }
        model.requestPermission = { [weak self] permission in self?.request(permission) }
        model.runningApps = { [weak self] in self?.runningApps() ?? [] }
        model.permissions = permissionRequests.snapshot()

        synchronizeLoginPreference()
        let hotKeyInstalled = hotKey.apply(model.preferences.hotkey, action: { [weak model] in model?.toggleSession() })
        model.hotkeyUnavailable = !hotKeyInstalled && hotKey.preference == nil
        if !hotKeyInstalled {
            hotKeyNotice = model.hotkeyUnavailable
                ? "快捷键注册失败，请从菜单开始。"
                : "快捷键注册失败，仍可用原来的快捷键。"
        } else {
            hotKeyNotice = nil
        }
        refreshNotice(model)
    }

    /// 权限页出现时开始刷新；离开页面就撤掉轮询和激活监听。
    func watchPermissions(_ visible: Bool) {
        guard isValid, let model else { return permissionRequests.stopWatching() }
        permissionRequests.watch(visible) { [weak model] permissions in model?.permissions = permissions }
    }

    func invalidate() {
        isValid = false
        isInstalled = false
        permissionRequests.stopWatching()
        hotKey.invalidate()
    }

    private func request(_ permission: AppPermission) {
        guard isValid, let model else { return }
        permissionRequests.request(permission) { [weak model] permissions in model?.permissions = permissions }
    }

    private func synchronizeLoginPreference() {
        guard let model else { return }
        let actual = loginItem.status.isRegistered
        if model.preferences.opensAtLogin != actual {
            var preferences = model.preferences
            preferences.opensAtLogin = actual
            model.preferences = preferences
            model.preferencesChanged(preferences)
        }
        switch loginItem.status {
        case .requiresApproval:
            loginNotice = "登录时启动已登记，还要在系统设置里批准。"
        case .unavailable:
            loginNotice = "系统里找不到登录项设置。"
        case .enabled, .disabled:
            loginNotice = nil
        }
        refreshNotice(model)
    }

    private func apply(_ proposed: Preferences, previous: Preferences) -> Preferences {
        guard let model else { return proposed }
        var applied = proposed

        if proposed.hotkey != previous.hotkey {
            let installed = hotKey.apply(proposed.hotkey, action: { [weak model] in model?.toggleSession() })
            if !installed {
                applied.hotkey = hotKey.preference ?? previous.hotkey
                model.hotkeyUnavailable = hotKey.preference == nil
                hotKeyNotice = model.hotkeyUnavailable
                    ? "快捷键注册失败，请从菜单开始。"
                    : "快捷键注册失败，仍可用原来的快捷键。"
            } else {
                model.hotkeyUnavailable = false
                hotKeyNotice = nil
            }
        }

        if proposed.opensAtLogin != previous.opensAtLogin {
            let actualBefore = loginItem.status.isRegistered
            if proposed.opensAtLogin == actualBefore {
                applied.opensAtLogin = actualBefore
                loginNotice = loginItem.status == .requiresApproval ? "登录时启动已登记，还要在系统设置里批准。" : nil
            } else {
                do {
                    if proposed.opensAtLogin { try loginItem.register() } else { try loginItem.unregister() }
                    let status = loginItem.status
                    if status.isRegistered != proposed.opensAtLogin {
                        applied.opensAtLogin = status.isRegistered
                        loginNotice = "登录时启动没有生效，已恢复原设置。"
                    } else if status == .requiresApproval {
                        applied.opensAtLogin = true
                        loginNotice = "登录时启动已登记，还要在系统设置里批准。"
                    } else {
                        loginNotice = nil
                    }
                } catch {
                    applied.opensAtLogin = loginItem.status.isRegistered
                    loginNotice = "登录时启动没有生效，已恢复原设置。"
                }
            }
        }

        refreshNotice(model)
        return applied
    }

    private func refreshNotice(_ model: AppModel) {
        let message = [hotKeyNotice, loginNotice].compactMap { $0 }.joined(separator: " ")
        if message.isEmpty {
            if model.notice == lastReportedNotice { model.notice = nil }
            lastReportedNotice = nil
        } else {
            model.notice = message
            lastReportedNotice = message
        }
    }

    private func runningApps() -> [Preferences.BlockedApp] {
        guard isValid else { return [] }
        var seen = Set<String>()
        return runningAppsProvider()
            .filter { app in selfBundleID.map { app.bundleID != $0 } ?? true }
            .filter { seen.insert($0.bundleID).inserted }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private static func systemRunningApps() -> [Preferences.BlockedApp] {
        NSWorkspace.shared.runningApplications.compactMap { app in
            guard app.activationPolicy != .prohibited, let bundleID = app.bundleIdentifier else { return nil }
            return Preferences.BlockedApp(bundleID: bundleID, name: app.localizedName ?? bundleID)
        }
    }
}
