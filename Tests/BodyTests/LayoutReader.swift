import Carbon.HIToolbox
import Foundation
@testable import LimberBody

/// 按名字读一张系统自带的键盘布局。只能在主线程调，所以一次读好存着。
enum LayoutReader {
    private static let cache: [String: KeyLayout] = {
        func read() -> [String: KeyLayout] {
            var out: [String: KeyLayout] = [:]
            let want = [kTISPropertyInputSourceType as String: kTISTypeKeyboardLayout as String] as CFDictionary
            let list = TISCreateInputSourceList(want, true)?.takeRetainedValue() as? [TISInputSource] ?? []
            for s in list {
                guard let id = TISGetInputSourceProperty(s, kTISPropertyInputSourceID),
                      let data = TISGetInputSourceProperty(s, kTISPropertyUnicodeKeyLayoutData) else { continue }
                let name = Unmanaged<CFString>.fromOpaque(id).takeUnretainedValue() as String
                guard ["US", "French", "German", "Dvorak", "DVORAK-QWERTYCMD"].contains(where: { name == "com.apple.keylayout.\($0)" }) else { continue }
                out[name] = KeyLayout(layout: Unmanaged<CFData>.fromOpaque(data).takeUnretainedValue() as Data,
                                   keyboardType: UInt32(LMGetKbdType()))
            }
            return out
        }
        return Thread.isMainThread ? read() : DispatchQueue.main.sync(execute: read)
    }()

    static func map(_ id: String) -> KeyLayout? { cache[id] }
}
