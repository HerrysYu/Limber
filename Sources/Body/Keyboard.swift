import Carbon.HIToolbox
import Foundation
import LimberCore
import os

/// 一个字符在当前布局上怎么按。
struct KeyStroke: Equatable, Sendable {
    var code: UInt16
    /// 打出它本来就要按着的修饰键，例如 `?` 要按 Shift。
    var needs: Modifiers = []
}

/// 当前键盘布局的反查表。不写死美式布局。
struct KeyLayout: Equatable, Sendable {
    /// 平时的，和按着 ⌘ 时的。有的布局按住 ⌘ 会临时换成另一张，例如 Dvorak – QWERTY ⌘。
    private var plain: [String: KeyStroke] = [:]
    private var withCommand: [String: KeyStroke] = [:]

    /// 这些键的位置和布局无关。
    static let named: [String: UInt16] = [
        "return": 36, "tab": 48, "space": 49, "delete": 51, "escape": 53, "forwarddelete": 117,
        "home": 115, "end": 119, "pageup": 116, "pagedown": 121, "left": 123, "right": 124, "down": 125, "up": 126,
        "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97, "f7": 98, "f8": 100, "f9": 101, "f10": 109,
        "f11": 103, "f12": 111
    ]

    init() {}

    /// 从布局数据里把每个键打出来的字读一遍。
    init(layout: Data, keyboardType: UInt32) {
        plain = Self.table(layout, keyboardType, command: false)
        withCommand = Self.table(layout, keyboardType, command: true)
    }

    private static func table(_ layout: Data, _ type: UInt32, command: Bool) -> [String: KeyStroke] {
        var out: [String: KeyStroke] = [:]
        // 先不带修饰，再带 Shift，再带 Option。同一个字先到先得，这样按得最少。
        let none = Modifiers()
        let tries: [(Modifiers, Int)] = command
            ? [(none, cmdKey), (.shift, cmdKey | shiftKey)]
            : [(none, 0), (.shift, shiftKey), (.option, optionKey), (Modifiers([.option, .shift]), optionKey | shiftKey)]
        layout.withUnsafeBytes { raw in
            guard let head = raw.bindMemory(to: UCKeyboardLayout.self).baseAddress else { return }
            for (needs, carbon) in tries {
                for code in UInt16(0)..<127 {
                    // 小键盘的数字留给大键盘。
                    guard !(65...92).contains(code) else { continue }
                    var dead: UInt32 = 0, length = 0, chars = [UniChar](repeating: 0, count: 4)
                    let ok = UCKeyTranslate(head, code, UInt16(kUCKeyActionDown), UInt32(carbon >> 8) & 0xFF, type,
                                            OptionBits(kUCKeyTranslateNoDeadKeysMask), &dead, chars.count, &length, &chars)
                    guard ok == noErr, length > 0 else { continue }
                    let s = String(utf16CodeUnits: chars, count: length)
                    guard let c = s.unicodeScalars.first, c.value > 32, c.value != 127, out[s] == nil else { continue }
                    out[s] = KeyStroke(code: code, needs: needs)
                }
            }
        }
        return out
    }

    /// 组合键里的那个键怎么按。布局上没有就返回 nil，绝不拿别的键顶替。
    func stroke(for chord: KeyChord) -> KeyStroke? {
        if let code = Self.named[chord.key] { return KeyStroke(code: code) }
        let isCommand = chord.modifiers.contains(.command)
        return (isCommand ? withCommand[chord.key] : nil) ?? plain[chord.key]
    }

    /// 直接打这个字按哪个键。找不到也能打，只是带不上真的键码。
    func stroke(for character: Character) -> KeyStroke? {
        character == " " ? KeyStroke(code: 49) : plain[String(character)]
    }
}

/// 现在用的是哪个布局，是不是输入法。
///
/// 查这个的系统接口（TIS）只能在主线程调，在别的线程会崩。所以主线程查好存下来，别处只读存的。
public final class Keyboard: @unchecked Sendable {
    struct State: Sendable {
        var map = KeyLayout()
        /// 中文、日文这类要组字的输入法。这时直接打字会被它吃掉。
        var isComposing = false
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private var watcher: NSObjectProtocol?

    /// 测试用：直接给定。
    init(map: KeyLayout, isComposing: Bool) {
        state.withLock { $0 = State(map: map, isComposing: isComposing) }
    }

    @MainActor public init() {
        refresh()
        watcher = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String), object: nil, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.refresh() } }
    }

    deinit { if let watcher { DistributedNotificationCenter.default().removeObserver(watcher) } }

    @MainActor func refresh() {
        guard let now = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue() else { return }
        let kind = Self.property(now, kTISPropertyInputSourceType) as? String
        var map = KeyLayout()
        for source in [TISCopyCurrentKeyboardLayoutInputSource(), TISCopyCurrentASCIICapableKeyboardLayoutInputSource()] {
            guard let s = source?.takeRetainedValue(), let data = Self.property(s, kTISPropertyUnicodeKeyLayoutData) as? Data else { continue }
            map = KeyLayout(layout: data, keyboardType: UInt32(LMGetKbdType()))
            break
        }
        let fresh = State(map: map, isComposing: kind != (kTISTypeKeyboardLayout as String))
        state.withLock { $0 = fresh }
    }

    private static func property(_ s: TISInputSource, _ key: CFString) -> Any? {
        TISGetInputSourceProperty(s, key).map { Unmanaged<AnyObject>.fromOpaque($0).takeUnretainedValue() }
    }

    var map: KeyLayout { state.withLock { $0.map } }
    var isComposing: Bool { state.withLock { $0.isComposing } }
}
