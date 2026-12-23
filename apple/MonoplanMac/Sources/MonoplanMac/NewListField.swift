import AppKit
import SwiftUI

/// The name field of the sidebar's new-list row. An AppKit field, not
/// a SwiftUI `TextField`: inside the sidebar's `List` that one is the
/// table's own cell editor, which paints the text background behind
/// the name while it is typed and keeps Escape and the end of editing
/// to itself. This one draws no ground, takes the caret as it joins a
/// window, and calls `ended` when Return or Escape is pressed or the
/// caret leaves (more than once for one row: the caller keeps count).
struct NewListField: NSViewRepresentable {
    let placeholder: String
    @Binding var text: String
    let ended: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> Field {
        let field = Field()
        field.placeholderString = placeholder
        field.font = .systemFont(ofSize: NSFont.systemFontSize)
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.usesSingleLineMode = true
        field.lineBreakMode = .byTruncatingTail
        field.cell?.isScrollable = true
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.delegate = context.coordinator
        return field
    }

    func updateNSView(_ field: Field, context: Context) {
        context.coordinator.parent = self
        if field.stringValue != text { field.stringValue = text }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: NewListField

        init(_ parent: NewListField) { self.parent = parent }

        func controlTextDidChange(_ note: Notification) {
            guard let field = note.object as? NSTextField else { return }
            parent.text = field.stringValue
        }

        /// Return, Tab, or the caret taken elsewhere.
        func controlTextDidEndEditing(_ note: Notification) {
            parent.ended()
        }

        /// Escape, which would otherwise only put the text back.
        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            guard selector == #selector(NSResponder.cancelOperation(_:)) else { return false }
            parent.ended()
            return true
        }
    }

    final class Field: NSTextField {
        /// No ground behind the text while it is typed either: the
        /// sidebar's table has the field editor paint one, after the
        /// cell has set the editor up.
        override func becomeFirstResponder() -> Bool {
            let took = super.becomeFirstResponder()
            if took { currentEditor()?.drawsBackground = false }
            return took
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            // Each time, not once: the sidebar's `List` keeps a row's
            // views when the row goes and brings them back for the
            // next. After the pass that puts the row in place.
            guard window != nil else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, let window = self.window else { return }
                window.makeFirstResponder(self)
            }
        }
    }
}
