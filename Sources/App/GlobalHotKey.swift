import AppKit
import Carbon
import LimberCore

/// Carbon 热键注册器。注册新键成功前旧键一直有效。
@MainActor
final class GlobalHotKey {
    struct Binding: Equatable {
        let keyCode: UInt32
        let modifiers: UInt32
    }

    typealias Event = (signature: UInt32, id: UInt32)
    typealias Register = (Binding, UInt32, @escaping (Event) -> Void) -> Bool
    typealias Unregister = (UInt32) -> Void

    nonisolated static let signature: UInt32 = 0x4C49_4D42 // LIMB

    private let register: Register
    private let unregister: Unregister
    private var nextID: UInt32 = 0
    private var action: (() -> Void)?
    private(set) var preference: Preferences.Hotkey?
    private(set) var registrationID: UInt32?

    init() {
        let center = CarbonHotKeyCenter.shared
        register = { center.register($0, id: $1, event: $2) }
        unregister = { center.unregister(id: $0) }
    }

    init(register: @escaping Register, unregister: @escaping Unregister) {
        self.register = register
        self.unregister = unregister
    }

    static func binding(for preference: Preferences.Hotkey) -> Binding {
        switch preference {
        case .controlOptionS:
            return Binding(keyCode: UInt32(kVK_ANSI_S), modifiers: UInt32(controlKey | optionKey))
        case .controlOptionSpace:
            return Binding(keyCode: UInt32(kVK_Space), modifiers: UInt32(controlKey | optionKey))
        case .optionSpace:
            return Binding(keyCode: UInt32(kVK_Space), modifiers: UInt32(optionKey))
        }
    }

    /// 失败时不撤旧键，也不改保存的偏好。
    @discardableResult
    func apply(_ preference: Preferences.Hotkey, action: @escaping () -> Void) -> Bool {
        if self.preference == preference, registrationID != nil {
            self.action = action
            return true
        }
        nextID &+= 1
        if nextID == 0 { nextID = 1 }
        let id = nextID
        guard register(Self.binding(for: preference), id, { [weak self] event in
            self?.receive(event)
        }) else { return false }

        let oldID = registrationID
        registrationID = id
        self.preference = preference
        self.action = action
        if let oldID { unregister(oldID) }
        return true
    }

    func invalidate() {
        if let registrationID { unregister(registrationID) }
        registrationID = nil
        preference = nil
        action = nil
    }

    private func receive(_ event: Event) {
        guard event.signature == Self.signature, event.id == registrationID else { return }
        action?()
    }
}

/// 进程内只装一个 Carbon 事件处理器，事件按签名和注册号分发。
@MainActor
private final class CarbonHotKeyCenter {
    static let shared = CarbonHotKeyCenter()

    private var handler: EventHandlerRef?
    private var handles: [UInt32: EventHotKeyRef] = [:]
    private var events: [UInt32: (GlobalHotKey.Event) -> Void] = [:]

    private init() {}

    private func installHandlerIfNeeded() -> Bool {
        if handler != nil { return true }
        var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        var installed: EventHandlerRef?
        let status = InstallEventHandler(GetApplicationEventTarget(), carbonHotKeyEvent, 1, &type,
                                         Unmanaged.passUnretained(self).toOpaque(), &installed)
        if status == noErr { handler = installed }
        return status == noErr
    }

    func register(_ binding: GlobalHotKey.Binding, id: UInt32, event: @escaping (GlobalHotKey.Event) -> Void) -> Bool {
        guard installHandlerIfNeeded() else { return false }
        var hotKey: EventHotKeyRef?
        let hotKeyID = EventHotKeyID(signature: GlobalHotKey.signature, id: id)
        let status = RegisterEventHotKey(binding.keyCode, binding.modifiers, hotKeyID,
                                         GetApplicationEventTarget(), OptionBits(kEventHotKeyExclusive), &hotKey)
        guard status == noErr, let hotKey else { uninstallHandlerIfIdle(); return false }
        handles[hotKeyID.id] = hotKey
        events[hotKeyID.id] = event
        return true
    }

    func unregister(id: UInt32) {
        if let hotKey = handles.removeValue(forKey: id) { UnregisterEventHotKey(hotKey) }
        events[id] = nil
        uninstallHandlerIfIdle()
    }

    func deliver(_ event: GlobalHotKey.Event) {
        guard event.signature == GlobalHotKey.signature else { return }
        events[event.id]?(event)
    }

    private func uninstallHandlerIfIdle() {
        guard events.isEmpty, let handler else { return }
        RemoveEventHandler(handler)
        self.handler = nil
    }
}

private let carbonHotKeyEvent: EventHandlerProcPtr = { _, event, userData in
    guard let event, let userData else { return noErr }
    var id = EventHotKeyID()
    let result = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                   nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
    guard result == noErr else { return result }
    guard id.signature == GlobalHotKey.signature else { return OSStatus(eventNotHandledErr) }
    let center = Unmanaged<CarbonHotKeyCenter>.fromOpaque(userData).takeUnretainedValue()
    let received = GlobalHotKey.Event(signature: id.signature, id: id.id)
    Task { @MainActor in center.deliver(received) }
    return noErr
}
