import AppKit
import Carbon
import LimberCore
import XCTest
@testable import Limber

@MainActor
private final class FakeLoginItem: LoginItemManaging {
    enum Failure: Error { case register, unregister }

    var status: LoginItemStatus
    var registerFailure = false
    var unregisterFailure = false
    private(set) var registerCalls = 0
    private(set) var unregisterCalls = 0

    init(status: LoginItemStatus = .disabled) { self.status = status }

    func register() throws {
        registerCalls += 1
        if registerFailure { throw Failure.register }
        status = .enabled
    }

    func unregister() throws {
        unregisterCalls += 1
        if unregisterFailure { throw Failure.unregister }
        status = .disabled
    }
}

@MainActor
final class MacControlsTests: XCTestCase {
    func testHotKeyMappingsAndStaleEvents() throws {
        XCTAssertEqual(GlobalHotKey.binding(for: .controlOptionS),
                       GlobalHotKey.Binding(keyCode: UInt32(kVK_ANSI_S), modifiers: UInt32(controlKey | optionKey)))
        XCTAssertEqual(GlobalHotKey.binding(for: .controlOptionSpace),
                       GlobalHotKey.Binding(keyCode: UInt32(kVK_Space), modifiers: UInt32(controlKey | optionKey)))
        XCTAssertEqual(GlobalHotKey.binding(for: .optionSpace),
                       GlobalHotKey.Binding(keyCode: UInt32(kVK_Space), modifiers: UInt32(optionKey)))

        var acceptsSpace = false
        var handlers: [UInt32: (GlobalHotKey.Event) -> Void] = [:]
        var removed: [UInt32] = []
        let hotKey = GlobalHotKey(register: { binding, id, handler in
            guard binding != GlobalHotKey.binding(for: .optionSpace) || acceptsSpace else { return false }
            handlers[id] = handler
            return true
        }, unregister: { id in removed.append(id); handlers[id] = nil })
        var toggles = 0
        XCTAssertTrue(hotKey.apply(.controlOptionS) { toggles += 1 })
        let oldID = try XCTUnwrap(hotKey.registrationID)
        let oldHandler = try XCTUnwrap(handlers[oldID])
        oldHandler((signature: GlobalHotKey.signature, id: oldID))
        oldHandler((signature: GlobalHotKey.signature ^ 1, id: oldID))
        XCTAssertEqual(toggles, 1)

        XCTAssertFalse(hotKey.apply(.optionSpace) { toggles += 1 })
        XCTAssertEqual(hotKey.preference, .controlOptionS)
        XCTAssertEqual(hotKey.registrationID, oldID)
        XCTAssertTrue(removed.isEmpty)
        oldHandler((signature: GlobalHotKey.signature, id: oldID))
        XCTAssertEqual(toggles, 2, "失败时旧快捷键仍工作")

        acceptsSpace = true
        XCTAssertTrue(hotKey.apply(.optionSpace) { toggles += 1 })
        let newID = try XCTUnwrap(hotKey.registrationID)
        XCTAssertNotEqual(oldID, newID)
        XCTAssertEqual(removed, [oldID])
        oldHandler((signature: GlobalHotKey.signature, id: oldID))
        handlers[newID]?((signature: GlobalHotKey.signature, id: newID))
        XCTAssertEqual(toggles, 3, "旧事件不应触发，新事件只触发一次")

        hotKey.invalidate()
        XCTAssertEqual(removed, [oldID, newID])
        XCTAssertNil(hotKey.registrationID)
    }

    func testLoginStatusSyncAndApprovalNoticePreservePreferenceObserver() {
        let model = AppModel(), login = FakeLoginItem(status: .requiresApproval)
        var changes: [Preferences] = []
        model.preferencesChanged = { changes.append($0) }
        let controls = makeControls(model: model, login: login)

        controls.install()
        XCTAssertTrue(model.preferences.opensAtLogin)
        XCTAssertEqual(changes.count, 1)
        XCTAssertTrue(model.notice?.contains("批准") == true)

        model.change { $0.showsGhost = false }
        XCTAssertEqual(login.registerCalls, 0, "改其他偏好不应重注册登录项")
        XCTAssertEqual(changes.count, 2, "外部偏好保存回调仍然有效")
        controls.invalidate()
    }

    func testFailedLoginChangeRollsBackAndUnrelatedChangesDoNotRetry() {
        let model = AppModel(), login = FakeLoginItem()
        login.registerFailure = true
        let controls = makeControls(model: model, login: login)
        controls.install()

        model.change { $0.opensAtLogin = true }
        XCTAssertFalse(model.preferences.opensAtLogin)
        XCTAssertTrue(model.notice?.contains("恢复原设置") == true)
        XCTAssertEqual(login.registerCalls, 1)

        model.change { $0.showsTrail = false }
        XCTAssertEqual(login.registerCalls, 1, "其他设置变化不能重试登录项")
        controls.invalidate()
    }

    func testFailedHotKeyChangeKeepsBoundPreference() {
        let model = AppModel(), login = FakeLoginItem()
        var acceptsSpace = false
        let hotKey = GlobalHotKey(register: { binding, _, _ in
            binding != GlobalHotKey.binding(for: .optionSpace) || acceptsSpace
        }, unregister: { _ in })
        let controls = MacControls(model: model, hotKey: hotKey, loginItem: login,
                                   permissionRequests: emptyPermissionRequests(), runningAppsProvider: { [] }, selfBundleID: nil)
        controls.install()
        let initialID = hotKey.registrationID

        model.change { $0.hotkey = .optionSpace }
        XCTAssertEqual(model.preferences.hotkey, .controlOptionS)
        XCTAssertEqual(hotKey.registrationID, initialID)
        XCTAssertFalse(model.hotkeyUnavailable, "旧快捷键仍已注册")
        XCTAssertTrue(model.notice?.contains("快捷键注册失败") == true)

        acceptsSpace = true
        model.change { $0.hotkey = .optionSpace }
        XCTAssertEqual(model.preferences.hotkey, .optionSpace)
        XCTAssertEqual(hotKey.preference, .optionSpace)
        XCTAssertNil(model.notice)
        controls.invalidate()
    }

    func testInitialHotKeyFailureIsUnavailableUntilRegistrationRecovers() {
        let model = AppModel(), login = FakeLoginItem()
        var acceptsHotKey = false
        let hotKey = GlobalHotKey(register: { _, _, _ in acceptsHotKey }, unregister: { _ in })
        let controls = MacControls(model: model, hotKey: hotKey, loginItem: login,
                                   permissionRequests: emptyPermissionRequests(), runningAppsProvider: { [] }, selfBundleID: nil)

        controls.install()
        XCTAssertTrue(model.hotkeyUnavailable)
        XCTAssertTrue(model.notice?.contains("快捷键注册失败") == true)
        XCTAssertTrue(model.notice?.contains("从菜单开始") == true)
        XCTAssertNil(hotKey.preference)

        acceptsHotKey = true
        model.change { $0.hotkey = .optionSpace }
        XCTAssertFalse(model.hotkeyUnavailable)
        XCTAssertEqual(hotKey.preference, .optionSpace)
        XCTAssertNil(model.notice)
        controls.invalidate()
    }

    func testSuccessfulLoginChangeClearsItsOldNotice() {
        let model = AppModel(), login = FakeLoginItem()
        login.registerFailure = true
        let controls = makeControls(model: model, login: login)
        controls.install()
        model.change { $0.opensAtLogin = true }
        XCTAssertNotNil(model.notice)

        login.registerFailure = false
        model.change { $0.opensAtLogin = true }
        XCTAssertTrue(model.preferences.opensAtLogin)
        XCTAssertNil(model.notice)
        controls.invalidate()
    }

    func testPermissionWatcherOnlyReadsPollsAndStops() {
        let model = AppModel(), login = FakeLoginItem()
        var granted = Set<AppPermission>()
        var requests: [AppPermission] = []
        var poll: PermissionRequests.Tick?
        var activation: PermissionRequests.Tick?
        var pollStops = 0, activationStops = 0
        let permissions = PermissionRequests(
            hasPermission: { granted.contains($0) },
            requestPermission: { permission, completion in requests.append(permission); completion(true) },
            openSettings: { _ in XCTFail("观察状态不能打开系统设置") },
            schedulePoll: { _, tick in poll = tick; return { pollStops += 1 } },
            observeActivation: { tick in activation = tick; return { activationStops += 1 } })
        let controls = makeControls(model: model, login: login, permissions: permissions)
        controls.install()

        controls.watchPermissions(true)
        XCTAssertTrue(model.permissions.isEmpty)
        XCTAssertTrue(requests.isEmpty, "显示权限页不能主动申请")
        granted.insert(.screen)
        poll?()
        XCTAssertEqual(model.permissions, [.screen])
        granted.insert(.control)
        activation?()
        XCTAssertEqual(model.permissions, [.screen, .control])

        controls.watchPermissions(false)
        XCTAssertEqual(pollStops, 1)
        XCTAssertEqual(activationStops, 1)
        granted.insert(.microphone)
        poll?()
        XCTAssertEqual(model.permissions, [.screen, .control], "离开页面后旧轮询不再更新")
        controls.invalidate()
    }

    func testInstallReadsPermissionSnapshotWithoutRequestingOrWatching() {
        let model = AppModel(), login = FakeLoginItem()
        var reads: [AppPermission] = []
        var requestCount = 0
        var pollCount = 0
        var activationCount = 0
        let permissions = PermissionRequests(
            hasPermission: { permission in
                reads.append(permission)
                return permission == .screen
            },
            requestPermission: { _, completion in requestCount += 1; completion(false) },
            openSettings: { _ in XCTFail("安装时不能打开系统设置") },
            schedulePoll: { _, _ in pollCount += 1; return {} },
            observeActivation: { _ in activationCount += 1; return {} })
        let controls = makeControls(model: model, login: login, permissions: permissions)

        controls.install()
        XCTAssertEqual(reads.count, AppPermission.allCases.count)
        XCTAssertEqual(Set(reads), Set(AppPermission.allCases))
        XCTAssertEqual(model.permissions, [.screen])
        XCTAssertEqual(requestCount, 0)
        XCTAssertEqual(pollCount, 0)
        XCTAssertEqual(activationCount, 0)
        controls.invalidate()
    }

    func testStaleMicrophoneDenialAfterCloseAndReopenDoesNotOpenSettings() {
        let model = AppModel(), login = FakeLoginItem()
        var pending: [PermissionRequests.Result] = []
        var opened: [AppPermission] = []
        let permissions = PermissionRequests(
            hasPermission: { _ in false },
            requestPermission: { _, completion in pending.append(completion) },
            openSettings: { opened.append($0) },
            schedulePoll: { _, _ in {} },
            observeActivation: { _ in {} })
        let controls = makeControls(model: model, login: login, permissions: permissions)
        controls.install()
        controls.watchPermissions(true)
        model.requestPermission(.microphone)
        controls.watchPermissions(false)
        controls.watchPermissions(true)
        pending[0](false)
        XCTAssertTrue(opened.isEmpty, "旧授权结果不能在重开后跳系统设置")

        model.requestPermission(.screen)
        pending[1](false)
        XCTAssertEqual(opened, [.screen])
        controls.invalidate()
    }

    func testRunningAppsOmitsSelfAndDuplicates() {
        let model = AppModel()
        let controls = makeControls(model: model, login: FakeLoginItem(), apps: [
            .init(bundleID: "app.me", name: "顺手"),
            .init(bundleID: "org.example.z", name: "Zebra"),
            .init(bundleID: "org.example.a", name: "Apple"),
            .init(bundleID: "org.example.a", name: "Apple Duplicate")
        ], selfBundleID: "app.me")
        controls.install()

        XCTAssertEqual(model.runningApps().map(\.bundleID), ["org.example.a", "org.example.z"])
        controls.invalidate()
        XCTAssertTrue(model.runningApps().isEmpty)
    }

    private func makeControls(model: AppModel, login: FakeLoginItem,
                              permissions: PermissionRequests? = nil,
                              apps: [Preferences.BlockedApp] = [], selfBundleID: String? = nil) -> MacControls {
        let hotKey = GlobalHotKey(register: { _, _, _ in true }, unregister: { _ in })
        return MacControls(model: model, hotKey: hotKey, loginItem: login, permissionRequests: permissions ?? emptyPermissionRequests(),
                           runningAppsProvider: { apps }, selfBundleID: selfBundleID)
    }

    private func emptyPermissionRequests() -> PermissionRequests {
        PermissionRequests(hasPermission: { _ in false }, requestPermission: { _, completion in completion(false) },
                           openSettings: { _ in }, schedulePoll: { _, _ in {} }, observeActivation: { _ in {} })
    }
}
