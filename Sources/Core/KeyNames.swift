import Foundation

extension KeyChord {
    /// 能认的特殊键名。左边是模型可能写的，右边是规范名。
    static let aliases: [String: String] = [
        "return": "return", "enter": "return", "回车": "return",
        "tab": "tab", "space": "space", "空格": "space",
        "delete": "delete", "backspace": "delete", "forwarddelete": "forwarddelete", "del": "forwarddelete",
        "escape": "escape", "esc": "escape",
        "left": "left", "right": "right", "up": "up", "down": "down",
        "arrowleft": "left", "arrowright": "right", "arrowup": "up", "arrowdown": "down",
        "home": "home", "end": "end", "pageup": "pageup", "pagedown": "pagedown",
        "f1": "f1", "f2": "f2", "f3": "f3", "f4": "f4", "f5": "f5", "f6": "f6",
        "f7": "f7", "f8": "f8", "f9": "f9", "f10": "f10", "f11": "f11", "f12": "f12"
    ]

    static let modifierNames: [String: Modifiers] = [
        "cmd": .command, "command": .command, "⌘": .command, "meta": .command, "super": .command,
        "shift": .shift, "⇧": .shift,
        "opt": .option, "option": .option, "alt": .option, "⌥": .option,
        "ctrl": .control, "control": .control, "⌃": .control,
        "fn": .function
    ]

    /// 把 `cmd+shift+s` 这样的写法读成组合键。读不懂就返回 nil，不猜。
    public static func parse(_ text: String) -> KeyChord? {
        var parts = text.trimmingCharacters(in: .whitespaces)
            .split(separator: "+", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        // `cmd++` 是放大：末尾两个空段代表加号本身。
        if parts.count >= 2, parts[parts.count - 1].isEmpty, parts[parts.count - 2].isEmpty {
            parts.removeLast(2)
            parts.append("+")
        }
        guard let last = parts.popLast(), !last.isEmpty else { return nil }
        var mods: Modifiers = []
        for p in parts {
            guard let m = modifierNames[p.lowercased()] else { return nil }
            mods.insert(m)
        }
        if let named = aliases[last.lowercased()] { return KeyChord(key: named, modifiers: mods) }
        guard last.count == 1, let ch = last.lowercased().first else { return nil }
        // 单个大写字母当作按着 Shift。
        if mods.isEmpty, last != last.lowercased() { mods.insert(.shift) }
        return KeyChord(key: String(ch), modifiers: mods)
    }

    /// 给人看的写法，例如 `⌘S`。
    public var display: String {
        var s = ""
        if modifiers.contains(.control) { s += "⌃" }
        if modifiers.contains(.option) { s += "⌥" }
        if modifiers.contains(.shift) { s += "⇧" }
        if modifiers.contains(.command) { s += "⌘" }
        let names = ["return": "回车", "space": "空格", "delete": "⌫", "escape": "Esc", "tab": "Tab",
                     "left": "←", "right": "→", "up": "↑", "down": "↓"]
        return s + (names[key] ?? key.uppercased())
    }

    /// 用户按下时会产生危险后果的判断要用到。
    public var isReturn: Bool { key == "return" }
    public var isDelete: Bool { key == "delete" || key == "forwarddelete" }
}
