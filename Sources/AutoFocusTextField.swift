import SwiftUI
import AppKit

/// A text field that takes keyboard focus as soon as it appears and selects its text.
/// SwiftUI's FocusState is unreliable for fields inside the window toolbar, so this goes
/// through AppKit's first responder directly.
/// Return or losing focus ends editing (`onEnd`); Escape cancels (`onCancel`).
struct AutoFocusTextField: NSViewRepresentable {
    @Binding var text: String
    var placeholder = ""
    var font: NSFont = .boldSystemFont(ofSize: NSFont.systemFontSize)
    var onEnd: () -> Void
    var onCancel: () -> Void

    func makeNSView(context: Context) -> FocusingField {
        let field = FocusingField()
        field.stringValue = text
        field.placeholderString = placeholder
        field.font = font
        field.bezelStyle = .roundedBezel
        field.lineBreakMode = .byTruncatingTail
        field.delegate = context.coordinator
        return field
    }

    func updateNSView(_ field: FocusingField, context: Context) {
        context.coordinator.parent = self
        if field.currentEditor() == nil, field.stringValue != text { field.stringValue = text }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class FocusingField: NSTextField {
        private var clickMonitor: Any?

        /// A click on a button or segmented control does not take keyboard focus in AppKit, so
        /// the field would keep editing. End editing on any click outside the field instead.
        /// On mouse-up and a tick later, so a Cancel button's action (which runs on mouse-up)
        /// lands first: otherwise clicking Cancel would save the name.
        private func watchOutsideClicks() {
            guard clickMonitor == nil else { return }
            clickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseUp, .rightMouseUp]) { [weak self] event in
                guard let self, let window = self.window, event.window === window,
                      self.currentEditor() != nil else { return event }
                let point = self.convert(event.locationInWindow, from: nil)
                if !self.bounds.contains(point) {
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.currentEditor() != nil, self.window === window else { return }
                        window.makeFirstResponder(nil)
                    }
                }
                return event
            }
        }

        private func stopWatching() {
            if let clickMonitor { NSEvent.removeMonitor(clickMonitor) }
            clickMonitor = nil
        }

        override func textDidEndEditing(_ notification: Notification) {
            stopWatching()
            super.textDidEndEditing(notification)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { stopWatching(); return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.window === window else { return }
                window.makeFirstResponder(self)
                self.currentEditor()?.selectAll(nil)
                self.watchOutsideClicks()
            }
        }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: AutoFocusTextField
        private var cancelled = false
        init(_ parent: AutoFocusTextField) { self.parent = parent }

        func controlTextDidChange(_ note: Notification) {
            if let field = note.object as? NSTextField { parent.text = field.stringValue }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            guard selector == #selector(NSResponder.cancelOperation(_:)) else { return false }
            cancelled = true
            parent.onCancel()
            return true
        }

        /// Fires on Return and when focus moves away.
        func controlTextDidEndEditing(_ note: Notification) {
            if cancelled { return }
            if let field = note.object as? NSTextField { parent.text = field.stringValue }
            parent.onEnd()
        }
    }
}
