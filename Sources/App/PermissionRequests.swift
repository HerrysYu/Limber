import AVFoundation
import AppKit
import LimberBody

/// 三项系统权限的申请、状态读取和设置页跳转。
@MainActor
final class PermissionRequests {
    typealias Update = @MainActor (Set<AppPermission>) -> Void
    typealias Result = @MainActor (Bool) -> Void
    typealias Tick = @MainActor () -> Void
    typealias Request = @MainActor (AppPermission, @escaping Result) -> Void
    typealias Poll = @MainActor (TimeInterval, @escaping Tick) -> Tick
    typealias ObserveActivation = @MainActor (@escaping Tick) -> Tick

    private let hasPermission: @MainActor (AppPermission) -> Bool
    private let requestPermission: Request
    private let openSettings: @MainActor (AppPermission) -> Void
    private let schedulePoll: Poll
    private let observeActivation: ObserveActivation
    private var onChange: Update?
    private var stopPolling: Tick?
    private var stopActivation: Tick?
    private var watchGeneration: UInt64 = 0

    convenience init() {
        self.init(hasPermission: Self.systemHasPermission, requestPermission: Self.systemRequest,
                  openSettings: Self.systemOpenSettings, schedulePoll: Self.systemPoll,
                  observeActivation: Self.systemObserveActivation)
    }

    init(hasPermission: @escaping @MainActor (AppPermission) -> Bool, requestPermission: @escaping Request,
         openSettings: @escaping @MainActor (AppPermission) -> Void, schedulePoll: @escaping Poll,
         observeActivation: @escaping ObserveActivation) {
        self.hasPermission = hasPermission
        self.requestPermission = requestPermission
        self.openSettings = openSettings
        self.schedulePoll = schedulePoll
        self.observeActivation = observeActivation
    }

    func snapshot() -> Set<AppPermission> {
        Set(AppPermission.allCases.filter(hasPermission))
    }

    /// 用户点某一项时才会调用系统请求；之后刷新状态并通知界面。
    func request(_ permission: AppPermission, didUpdate: @escaping Update) {
        let requestGeneration = watchGeneration
        let wasVisible = onChange != nil
        requestPermission(permission) { [weak self] granted in
            guard let self else { return }
            let permissions = self.snapshot()
            didUpdate(permissions)
            if !granted, wasVisible, self.onChange != nil, self.watchGeneration == requestGeneration {
                self.openSettings(permission)
            }
        }
        didUpdate(snapshot())
    }

    /// 只在引导可见时观察。轮询和回到应用都会重读状态。
    func watch(_ visible: Bool, didUpdate: @escaping Update) {
        guard visible else { return stopWatching() }
        if onChange == nil { watchGeneration &+= 1 }
        onChange = didUpdate
        refresh()
        if stopPolling == nil {
            stopPolling = schedulePoll(1) { [weak self] in self?.refresh() }
        }
        if stopActivation == nil {
            stopActivation = observeActivation { [weak self] in self?.refresh() }
        }
    }

    func stopWatching() {
        watchGeneration &+= 1
        onChange = nil
        stopPolling?()
        stopActivation?()
        stopPolling = nil
        stopActivation = nil
    }

    private func refresh() { onChange?(snapshot()) }

    private static func systemHasPermission(_ permission: AppPermission) -> Bool {
        switch permission {
        case .control: return Permissions.canControl
        case .screen: return Permissions.canSeeScreen
        case .microphone: return AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        }
    }

    private static func systemRequest(_ permission: AppPermission, completion: @escaping Result) {
        switch permission {
        case .control:
            let granted = Permissions.askForControl()
            completion(granted)
        case .screen:
            let granted = Permissions.askForScreen()
            completion(granted)
        case .microphone:
            switch AVCaptureDevice.authorizationStatus(for: .audio) {
            case .authorized:
                completion(true)
            case .notDetermined:
                AVCaptureDevice.requestAccess(for: .audio) { granted in
                    Task { @MainActor in
                        completion(granted)
                    }
                }
            case .denied, .restricted:
                completion(false)
            @unknown default:
                completion(false)
            }
        }
    }

    private static func systemOpenSettings(_ permission: AppPermission) {
        let pane: String
        switch permission {
        case .control: pane = "Privacy_Accessibility"
        case .screen: pane = "Privacy_ScreenCapture"
        case .microphone: pane = "Privacy_Microphone"
        }
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") else { return }
        NSWorkspace.shared.open(url)
    }

    private static func systemPoll(_ interval: TimeInterval, tick: @escaping Tick) -> Tick {
        let timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { _ in
            Task { @MainActor in tick() }
        }
        return { timer.invalidate() }
    }

    private static func systemObserveActivation(_ tick: @escaping Tick) -> Tick {
        let center = NotificationCenter.default
        let token = center.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in tick() }
        }
        return { center.removeObserver(token) }
    }
}
