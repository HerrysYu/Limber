import CoreGraphics
import Foundation
import LimberCore

/// 我们自己发的事件都带着这个记号。听用户的手时跳过它，确认按钮也靠它认出“不是用户点的”。
public enum Mark {
    public static let ours: Int64 = 0x4C49_4D42_4552

    public static func isOurs(_ event: CGEvent) -> Bool {
        event.getIntegerValueField(.eventSourceUserData) == ours
    }
}

/// 把身体的动作变成真的系统事件。
public final class SystemSink: EventSink, @unchecked Sendable {
    private let source: CGEventSource
    private let keyboard: Keyboard
    /// 位移字段只收整数，零头攒到下一帧。
    private var carry = Vec.zero

    public init?(keyboard: Keyboard) {
        guard let s = CGEventSource(stateID: .privateState) else { return nil }
        s.userData = Mark.ours
        // 这三条少一条，用户的鼠标都会发涩：系统默认在程序发事件之后压住真鼠标 0.25 秒。
        s.localEventsSuppressionInterval = 0
        let all: CGEventFilterMask = [.permitLocalMouseEvents, .permitLocalKeyboardEvents, .permitSystemDefinedEvents]
        s.setLocalEventsFilterDuringSuppressionState(all, state: .eventSuppressionStateSuppressionInterval)
        s.setLocalEventsFilterDuringSuppressionState(all, state: .eventSuppressionStateRemoteMouseDrag)
        source = s
        self.keyboard = keyboard
    }

    public var cursor: Vec {
        let p = CGEvent(source: nil)?.location ?? .zero
        return Vec(p.x, p.y)
    }

    public func post(_ event: BodyEvent) { make(event)?.post(tap: .cghidEventTap) }

    /// 只造不发。测试直接看造出来的对不对，不用动真鼠标。
    func make(_ event: BodyEvent) -> CGEvent? {
        switch event {
        case .move(let to, let delta, let held):
            let type: CGEventType = held == nil ? .mouseMoved : held == .left ? .leftMouseDragged : .rightMouseDragged
            let e = mouse(type, held ?? .left, at: to)
            carry = carry + delta
            let dx = carry.x.rounded(), dy = carry.y.rounded()
            carry = carry - Vec(dx, dy)
            e?.setIntegerValueField(.mouseEventDeltaX, value: Int64(dx))
            e?.setIntegerValueField(.mouseEventDeltaY, value: Int64(dy))
            return e

        case .button(let b, let down, let at, let clicks):
            carry = .zero
            let type: CGEventType = b == .left ? (down ? .leftMouseDown : .leftMouseUp) : (down ? .rightMouseDown : .rightMouseUp)
            let e = mouse(type, b, at: at)
            e?.setIntegerValueField(.mouseEventClickState, value: Int64(clicks))
            return e

        case .wheel(let dx, let dy, let phase):
            // `dy` 为正是往下看，系统的符号正好相反。
            let e = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2,
                            wheel1: Int32(-dy), wheel2: Int32(-dx), wheel3: 0)
            e?.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
            let (scroll, momentum) = Self.phases(phase)
            e?.setIntegerValueField(.scrollWheelEventScrollPhase, value: scroll)
            e?.setIntegerValueField(.scrollWheelEventMomentumPhase, value: momentum)
            e?.flags = []
            return e

        case .key(let chord, let down):
            guard let k = keyboard.map.stroke(for: chord) else { return nil }
            return key(k.code, down: down, holding: chord.modifiers.union(k.needs))

        case .glyph(let c, let down):
            let k = keyboard.map.stroke(for: c)
            let e = key(k?.code ?? 0, down: down, holding: k?.needs ?? [])
            // 键码只是陪衬，打出什么字以这里写的为准。
            let units = Array(String(c).utf16)
            e?.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
            return e
        }
    }

    private func mouse(_ type: CGEventType, _ button: MouseButton, at p: Vec) -> CGEvent? {
        let e = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: CGPoint(x: p.x, y: p.y),
                        mouseButton: button == .left ? .left : .right)
        // 不带上用户碰巧按着的修饰键，否则单击会变成 ⌘ 单击。
        e?.flags = []
        return e
    }

    /// 每个键盘事件自己写明按着哪些修饰键，不单独去按它们。这样不管断在哪，都不会有修饰键卡住。
    private func key(_ code: UInt16, down: Bool, holding m: Modifiers) -> CGEvent? {
        let e = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down)
        // 方向键、翻页键自带两个标志，少了它们有的应用不认。
        var f = (e?.flags ?? []).intersection([.maskNumericPad, .maskSecondaryFn])
        if m.contains(.command) { f.insert(.maskCommand) }
        if m.contains(.shift) { f.insert(.maskShift) }
        if m.contains(.option) { f.insert(.maskAlternate) }
        if m.contains(.control) { f.insert(.maskControl) }
        if m.contains(.function) { f.insert(.maskSecondaryFn) }
        e?.flags = f
        return e
    }

    /// 滚动阶段和惯性阶段的编号，见 `CGEventTypes.h`。
    private static func phases(_ p: WheelPhase) -> (Int64, Int64) {
        switch p {
        case .began: return (1, 0)
        case .changed: return (2, 0)
        case .ended: return (4, 0)
        case .momentumBegan: return (0, 1)
        case .momentum: return (0, 2)
        case .momentumEnded: return (0, 3)
        }
    }
}
