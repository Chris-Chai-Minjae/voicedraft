import AppKit
import SwiftUI

struct PlainTextEditor: NSViewRepresentable {
    @Binding var text: String
    var editable = true
    let label: String
    var fontSize: CGFloat = 17

    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        guard let view = scroll.documentView as? NSTextView else { return scroll }
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakStrategy = .hangulWordPriority
        paragraph.lineBreakMode = .byWordWrapping
        view.defaultParagraphStyle = paragraph
        view.typingAttributes[.paragraphStyle] = paragraph
        view.font = .systemFont(ofSize: fontSize)
        view.textColor = .labelColor
        view.drawsBackground = false
        view.isRichText = false
        view.allowsUndo = true
        view.isHorizontallyResizable = false
        view.textContainer?.widthTracksTextView = true
        view.textContainerInset = NSSize(width: 8, height: 12)
        view.delegate = context.coordinator
        view.setAccessibilityLabel(label)
        scroll.drawsBackground = false
        scroll.hasHorizontalScroller = false
        return scroll
    }
    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? NSTextView else { return }
        context.coordinator.owner = self
        if view.string != text { view.string = text }
        view.isEditable = editable
    }
    final class Coordinator: NSObject, NSTextViewDelegate {
        var owner: PlainTextEditor
        init(_ owner: PlainTextEditor) { self.owner = owner }
        func textDidChange(_ notification: Notification) {
            guard let view = notification.object as? NSTextView else { return }
            owner.text = view.string
        }
    }
}
