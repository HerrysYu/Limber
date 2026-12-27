import AppKit
import SwiftUI

enum UIInk {
    static let deep = adaptive(light: Paint.deep, dark: Paint.color(0x0B2730))
    static let red = Color(nsColor: Paint.red)
    static let yellow = Color(nsColor: Paint.yellow)
    static let tag = adaptive(light: Paint.tag, dark: Paint.color(0xFFB7C3))
    static let ink = adaptive(light: Paint.ink, dark: Paint.color(0xF0F5F6))
    static let quiet = adaptive(light: Paint.quiet, dark: Paint.color(0xB5C5C9))
    static let line = adaptive(light: Paint.line, dark: Paint.color(0x34464C))
    static let field = adaptive(light: Paint.field, dark: Paint.color(0x202F34))
    static let edge = adaptive(light: Paint.edge, dark: Paint.color(0x60747A))
    static let card = adaptive(light: Paint.color(0xFFFFFF), dark: Paint.color(0x1A272C))
    static let page = adaptive(light: Paint.color(0xF4F7F8), dark: Paint.color(0x111B1F))
    static let secondary = adaptive(light: Paint.color(0x41545B), dark: Paint.color(0xB7C7CC))
    static let accent = adaptive(light: Paint.deep, dark: Paint.color(0x8DE9F5))
    static let onAccent = adaptive(light: .white, dark: Paint.color(0x0B2730))
    static let bad = adaptive(light: Paint.bad, dark: Paint.color(0xFF8EA1))

    private static func adaptive(light: NSColor, dark: NSColor) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            return isDark ? dark : light
        })
    }
}

extension View {
    func choiceCard(selected: Bool) -> some View {
        background(UIInk.card, in: RoundedRectangle(cornerRadius: 14))
            .overlay {
                RoundedRectangle(cornerRadius: 14)
                    .stroke(selected ? UIInk.accent : UIInk.line, lineWidth: selected ? 2 : 1)
            }
            .contentShape(RoundedRectangle(cornerRadius: 14))
    }
}
