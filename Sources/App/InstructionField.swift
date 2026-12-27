import AppKit
import SwiftUI

enum InstructionReturnPolicy {
    static func shouldSubmit(
        keyCode: UInt16,
        modifiers: NSEvent.ModifierFlags,
        hasMarkedText: Bool,
        isRepeat: Bool
    ) -> Bool {
        let isReturn = keyCode == 36 || keyCode == 76
        let shortcutModifiers: NSEvent.ModifierFlags = [.command, .control, .option, .shift, .function]
        return isReturn
            && modifiers.intersection(shortcutModifiers).isEmpty
            && !hasMarkedText
            && !isRepeat
    }
}

/// 菜单栏里的单行指令框。只有未组合的真实回车会提交。
@MainActor
struct InstructionField: NSViewRepresentable {
    @Binding var text: String
    var placeholder: String
    var fontSize: Double = 14
    let onSubmit: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField()
        field.placeholderString = placeholder
        field.stringValue = text
        field.delegate = context.coordinator
        field.font = .systemFont(ofSize: fontSize)
        field.isBezeled = false
        field.isBordered = false
        field.drawsBackground = false
        field.identifier = NSUserInterfaceItemIdentifier("limber.instruction")
        field.setAccessibilityLabel("不方便说话就打字")
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.parent = self
        field.placeholderString = placeholder
        field.font = .systemFont(ofSize: fontSize)
        let editor = field.currentEditor() as? NSTextView
        if editor?.hasMarkedText() != true, field.stringValue != text {
            field.stringValue = text
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: InstructionField
        private var isSubmitting = false

        init(_ parent: InstructionField) { self.parent = parent }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            parent.text = field.stringValue
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            guard commandSelector == #selector(NSResponder.insertNewline(_:)),
                  let event = NSApp.currentEvent,
                  event.type == .keyDown,
                  InstructionReturnPolicy.shouldSubmit(
                    keyCode: event.keyCode,
                    modifiers: event.modifierFlags,
                    hasMarkedText: textView.hasMarkedText(),
                    isRepeat: event.isARepeat
                  ) else { return false }
            guard !isSubmitting else { return true }

            let value = control.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty else { return true }
            isSubmitting = true
            parent.onSubmit(value)
            parent.text = ""
            control.stringValue = ""
            isSubmitting = false
            return true
        }
    }
}
