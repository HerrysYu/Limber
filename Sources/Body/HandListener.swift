import Carbon.HIToolbox
import CoreGraphics
import Foundation
import LimberCore
import os

/// 听用户的手。测试里换成假的，由测试自己往 `HandSense` 里喂。
public protocol Ear: AnyObject, Sendable {
    func start(feeding sense: HandSense) -> Bool
    func stop()
    /// 现在听不听得到。听不到就不许碰键鼠，不然用户伸手也抢不回来。控制线程也会问，不能慢。
    var isListening: Bool { get }
    /// 每 100 毫秒查一次：断了就重新接上，漏听的松开也补上。
    func checkUp()
}

/// 真的监听。只听不改：我们一卡，用户的键鼠也不会跟着卡。
public final class HandListener: Ear, @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock(uncheckedState: State())
    private struct State {
        var tap: CFMachPort?
        var runLoop: CFRunLoop?
        var isListening = false
    }
    private var sense: HandSense?

    public init() {}

    private static let mask: CGEventMask = [
        CGEventType.mouseMoved, .leftMouseDown, .leftMouseUp, .leftMouseDragged, .rightMouseDown, .rightMouseUp,
        .rightMouseDragged, .otherMouseDown, .otherMouseUp, .otherMouseDragged, .scrollWheel, .keyDown, .keyUp, .flagsChanged
    ].reduce(0) { $0 | 1 << CGEventMask($1.rawValue) }

    /// 没有辅助功能权限就返回 false。
    public func start(feeding sense: HandSense) -> Bool {
        guard lock.withLockUnchecked({ $0.tap == nil }) else { return isListening }
        self.sense = sense
        let me = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
                                          eventsOfInterest: Self.mask, callback: { _, type, event, me in
            if let me { Unmanaged<HandListener>.fromOpaque(me).takeUnretainedValue().heard(type, event) }
            return Unmanaged.passUnretained(event)
        }, userInfo: me) else { return false }

        lock.withLockUnchecked { $0.tap = tap; $0.isListening = true }
        // 单独一根线程，主线程卡了也照样听得见。
        let t = Thread { [weak self] in
            guard let source = CFMachPortCreateRunLoopSource(nil, tap, 0) else { return }
            CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .commonModes)
            self?.lock.withLockUnchecked { $0.runLoop = CFRunLoopGetCurrent() }
            CFRunLoopRun()
        }
        t.name = "limber.ear"
        t.qualityOfService = .userInteractive
        t.start()
        return true
    }

    public func stop() {
        let (tap, loop) = lock.withLockUnchecked { s -> (CFMachPort?, CFRunLoop?) in
            defer { s = State() }
            return (s.tap, s.runLoop)
        }
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        if let loop { CFRunLoopStop(loop) }
    }

    public var isListening: Bool { lock.withLockUnchecked { $0.isListening } }

    private func heard(_ type: CGEventType, _ event: CGEvent) {
        let now = HostClock.now()
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput { return reopen(now) }
        guard !Mark.isOurs(event), let e = Self.read(type, event) else { return }
        sense?.take(e, at: HostClock.seconds(ofEvent: event.timestamp, now: now))
    }

    /// 监听被系统关了。先当用户伸手，让身体停住，再接回来。
    private func reopen(_ now: Double) {
        sense?.take(.lostTrack, at: now)
        lock.withLockUnchecked { s in
            guard let tap = s.tap else { return }
            CGEvent.tapEnable(tap: tap, enable: true)
            s.isListening = CGEvent.tapIsEnabled(tap: tap)
        }
    }

    public func checkUp() {
        let tap = lock.withLockUnchecked { $0.tap }
        if let tap, !CGEvent.tapIsEnabled(tap: tap) { reopen(HostClock.now()) }
        sense?.reconcile(isDown: Self.isDown)
    }

    // MARK: 认事件

    static func read(_ type: CGEventType, _ e: CGEvent) -> HandEvent? {
        switch type {
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            // 用位移，不用位置：位置里混着我们自己挪的那一段。
            let d = Vec(Double(e.getIntegerValueField(.mouseEventDeltaX)), Double(e.getIntegerValueField(.mouseEventDeltaY)))
            return .moved(distance: d.length)
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            return .pressed("b\(e.getIntegerValueField(.mouseEventButtonNumber))")
        case .leftMouseUp, .rightMouseUp, .otherMouseUp:
            return .released("b\(e.getIntegerValueField(.mouseEventButtonNumber))")
        case .scrollWheel:
            return .scrolled
        case .keyDown:
            let code = Int(e.getIntegerValueField(.keyboardEventKeycode))
            let isRepeat = e.getIntegerValueField(.keyboardEventAutorepeat) != 0
            return code == kVK_Escape && !isRepeat ? .esc : .pressed("k\(code)")
        case .keyUp:
            return .released("k\(e.getIntegerValueField(.keyboardEventKeycode))")
        case .flagsChanged:
            let code = Int(e.getIntegerValueField(.keyboardEventKeycode))
            // 大写锁定按一下就松，系统不会再说一声松开了。
            guard let bit = sideBits[code] else { return .scrolled }
            return e.flags.rawValue & bit != 0 ? .pressed("k\(code)") : .released("k\(code)")
        default:
            return nil
        }
    }

    /// 左右两边的修饰键各有一个位，分得清还按着哪一个。
    private static let sideBits: [Int: UInt64] = [
        kVK_Control: 0x1, kVK_Shift: 0x2, kVK_RightShift: 0x4, kVK_Command: 0x8, kVK_RightCommand: 0x10,
        kVK_Option: 0x20, kVK_RightOption: 0x40, kVK_RightControl: 0x2000, kVK_Function: 0x80_0000
    ]

    /// 系统眼里这个键还按没按着。
    private static func isDown(_ name: String) -> Bool {
        guard let n = UInt32(name.dropFirst()) else { return false }
        if name.hasPrefix("b") {
            return CGMouseButton(rawValue: n).map { CGEventSource.buttonState(.hidSystemState, button: $0) } ?? false
        }
        return CGEventSource.keyState(.hidSystemState, key: CGKeyCode(n))
    }
}

/// 系统正在等用户输密码。这时听不到用户按键，也就没法让开。
enum SecureInput {
    static var isOn: Bool { IsSecureEventInputEnabled() }
}
