import AppKit
import SwiftUI

struct TitleLink: Equatable {
    let url: URL
    let range: NSRange

    // Match web's linkify.ts. Keep the ranges in TextKit's UTF-16 coordinates.
    private static let pattern = try! NSRegularExpression(pattern: #"https?://[^\s<>"'`]+"#)
    private static let trailing = CharacterSet(charactersIn: ".,;:!?)]}")

    static func styled(_ title: String, links: [TitleLink]) -> AttributedString {
        var result = AttributedString(title)
        for link in links {
            guard let range = Range(link.range, in: result) else { continue }
            result[range].foregroundColor = Color.accent
            result[range].underlineStyle = .init(pattern: .solid, color: Color.accent.opacity(0.55))
        }
        return result
    }

    static func find(in title: String) -> [TitleLink] {
        guard title.contains("http") else { return [] }
        let text = title as NSString
        return pattern.matches(in: title, range: NSRange(location: 0, length: text.length)).compactMap {
            let raw = text.substring(with: $0.range).trimmingCharacters(in: trailing)
            guard let url = URL(string: raw), url.host?.isEmpty == false else { return nil }
            return TitleLink(url: url, range: NSRange(location: $0.range.location, length: raw.utf16.count))
        }
    }
}

struct TitleLinks: NSViewRepresentable {
    let text: String
    let links: [TitleLink]
    let focused: Bool

    func makeNSView(context: Context) -> TitleLinkLayer { TitleLinkLayer() }

    func updateNSView(_ view: TitleLinkLayer, context: Context) {
        view.configure(text, links: links)
        view.focused = focused
    }
}

// Only modifier clicks go to the link buttons. Plain clicks place the caret.
final class TitleLinkLayer: NSView {
    override var isFlipped: Bool { true }
    var focused = false {
        didSet {
            guard focused != oldValue else { return }
            if focused {
                NotificationCenter.default.addObserver(self, selector: #selector(refreshEditor),
                    name: NSTextView.didChangeSelectionNotification, object: nil)
                refreshEditor()
            } else {
                stopObserving()
            }
        }
    }
    private var title = ""
    private var links: [TitleLink] = []
    private var laidOutSize: NSSize?

    func configure(_ text: String, links: [TitleLink]) {
        guard title != text else { return }
        title = text
        self.links = links
        if focused { refreshEditor() }
        laidOutSize = nil
        needsLayout = true
    }

    private var anchor: FloatingListAnchor?
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil { stopObserving() }
        super.viewWillMove(toWindow: newWindow)
    }

    private func stopObserving() {
        NotificationCenter.default.removeObserver(self, name: NSTextView.didChangeSelectionNotification, object: nil)
        dismiss()
    }

    private func dismiss() {
        anchor?.close()
        anchor?.removeFromSuperview()
        anchor = nil
    }

    // Wait for the native field to finish handling the click/key. Never set
    // its selection, including when a click first gives the title focus.
    @objc private func refreshEditor() {
        DispatchQueue.main.async { [weak self] in self?.updateEditor() }
    }

    private func updateEditor() {
        guard focused, let editor = window?.firstResponder as? NSTextView,
              editor.string == title, !editor.hasMarkedText() else { return dismiss() }
        let selection = editor.selectedRange()
        guard selection.length == 0,
              let link = links.first(where: { NSLocationInRange(selection.location, $0.range) }),
              let window else { return dismiss() }
        // Stay over the URL as the caret moves through it.
        let firstLine = editor.firstRect(forCharacterRange: link.range, actualRange: nil)
        let rect = convert(window.convertFromScreen(firstLine), from: nil)
        let anchor = self.anchor ?? FloatingListAnchor()
        anchor.prefersAbove = true
        // The preview is its own width, centred over the URL.
        anchor.sizesToContent = true
        anchor.frame = NSRect(x: rect.minX, y: rect.minY, width: max(1, rect.width), height: rect.height)
        if self.anchor == nil {
            self.anchor = anchor
            addSubview(anchor)
        }
        anchor.show(AnyView(TitleLinkPreview(url: link.url)))
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let flags = NSApp.currentEvent?.modifierFlags ?? []
        guard flags.intersection([.shift, .control]).isEmpty,
              !flags.intersection([.command, .option]).isEmpty else { return nil }
        return super.hitTest(point) as? LinkButton
    }

    override func layout() {
        super.layout()
        guard bounds.size != laidOutSize else { return }
        laidOutSize = bounds.size
        subviews.compactMap { $0 as? LinkButton }.forEach { $0.removeFromSuperview() }
        guard !links.isEmpty, !bounds.isEmpty else { return }
        let font = NSFont.systemFont(ofSize: NSFont.preferredFont(forTextStyle: .title2).pointSize, weight: .medium)
        let storage = NSTextStorage(string: title, attributes: [.font: font])
        let manager = NSLayoutManager()
        storage.addLayoutManager(manager)
        let container = NSTextContainer(size: bounds.size)
        container.lineFragmentPadding = 0
        container.lineBreakMode = .byWordWrapping
        manager.addTextContainer(container)
        let visible = manager.glyphRange(for: container)
        for link in links {
            let glyphs = manager.glyphRange(forCharacterRange: link.range, actualCharacterRange: nil)
            let range = NSIntersectionRange(visible, glyphs)
            guard range.length > 0 else { continue }
            manager.enumerateLineFragments(forGlyphRange: range) { _, _, _, line, _ in
                let part = NSIntersectionRange(range, line)
                guard part.length > 0 else { return }
                let box = manager.boundingRect(forGlyphRange: part, in: container)
                    .intersection(self.bounds)
                guard !box.isEmpty else { return }
                let button = LinkButton(frame: box)
                button.url = link.url
                button.setAccessibilityElement(false)
                button.title = ""
                button.isBordered = false
                button.target = button
                button.action = #selector(LinkButton.activate)
                self.addSubview(button)
            }
        }
    }
}

private final class LinkButton: NSButton {
    var url: URL?

    override func draw(_ dirtyRect: NSRect) {
        // The underlying attributed text draws the link.
    }

    @objc func activate() {
        if let url { NSWorkspace.shared.open(url) }
    }
}

private struct TitleLinkPreview: View {
    let url: URL

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "link")
                .foregroundStyle(Color.accent)
                .accessibilityHidden(true)
            Text(verbatim: url.absoluteString)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: 360, alignment: .leading)
                .help(url.absoluteString)
            Spacer(minLength: 0)
            Button("Open") {
                NSWorkspace.shared.open(url)
            }
            .buttonStyle(.borderedProminent)
            .tint(Color.accent)
            .controlSize(.small)
            .fixedSize()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        // As wide as the URL needs, never narrower than this.
        .frame(minWidth: 280)
    }
}
