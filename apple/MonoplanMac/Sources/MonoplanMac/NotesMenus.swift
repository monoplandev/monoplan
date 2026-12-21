// The notes' `/` menu and link box (spec/notes-plan.md §4), opened by
// `NotesField.swift`.

import AppKit
import MonoplanCore
import MonoplanMacKit
import SwiftUI

/// The `/` menu: a small panel under the `/`, the caret staying in the
/// text (the field takes ↑, ↓, Return, Tab and Escape while it shows).
final class NotesSlashPanel: NSPanel {
    private let pick: (Int) -> Void
    private let host: NSHostingView<NotesSlashList>

    init(pick: @escaping (Int) -> Void) {
        self.pick = pick
        host = NSHostingView(rootView: NotesSlashList(labels: [], entries: [], selected: 0, pick: { _ in }))
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        level = .popUpMenu
        hidesOnDeactivate = true
        contentView = host
    }

    override var canBecomeKey: Bool { false }

    /// `entries` are indices into `labels`. None shows nothing.
    func show(_ labels: [String], entries: [Int], selected: Int, under at: Int, in view: NSTextView) {
        guard !entries.isEmpty, let parent = view.window else {
            orderOut(nil)
            return
        }
        host.rootView = NotesSlashList(labels: labels, entries: entries, selected: selected, pick: pick)
        let size = host.fittingSize
        let glyph = view.firstRect(forCharacterRange: NSRange(location: at, length: 1), actualRange: nil)
        setFrame(NSRect(x: glyph.minX, y: glyph.minY - 4 - size.height, width: size.width, height: size.height),
                 display: true)
        if parent.childWindows?.contains(self) != true { parent.addChildWindow(self, ordered: .above) }
        orderFront(nil)
    }

    override func close() {
        parent?.removeChildWindow(self)
        orderOut(nil)
    }

    static func label(_ kind: NotesLineKind) -> String {
        switch kind {
        case .heading(1): return String(localized: "Heading 1")
        case .heading(2): return String(localized: "Heading 2")
        case .heading: return String(localized: "Heading 3")
        case .bullet: return String(localized: "Bulleted list")
        case .number: return String(localized: "Numbered list")
        case .check: return String(localized: "Checklist")
        case .text: return String(localized: "Text")
        case .file: return String(localized: "File")
        }
    }
}

struct NotesSlashList: View {
    let labels: [String]
    let entries: [Int]
    let selected: Int
    let pick: (Int) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(entries.enumerated()), id: \.element) { position, entry in
                Text(verbatim: labels[entry])
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(position == selected ? Color.surfaceActive : Color.clear))
                    .contentShape(Rectangle())
                    .onTapGesture { pick(entry) }
            }
        }
        .padding(4)
        .frame(width: 180)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}

/// ⌘K's box: a field for the URL in a popover over the link. Return
/// links (an empty field unlinks), Escape gives up.
enum NotesLinkPrompt {
    static func show(url: String, for range: NSRange, in view: NSTextView, done: @escaping (String?) -> Void) {
        guard let layout = view.layoutManager, let container = view.textContainer else { return done(nil) }
        let glyphs = layout.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
        var rect = layout.boundingRect(forGlyphRange: glyphs, in: container)
        rect.origin.x += view.textContainerOrigin.x
        rect.origin.y += view.textContainerOrigin.y
        let popover = NSPopover()
        popover.behavior = .transient
        var answered = false
        var closing: NSObjectProtocol?
        let finish = { [weak popover] (url: String?) in
            guard !answered else { return }
            answered = true
            if let closing { NotificationCenter.default.removeObserver(closing) }
            popover?.close()
            done(url)
        }
        popover.contentViewController = NSHostingController(
            rootView: NotesLinkField(url: url, submit: { finish($0) }, cancel: { finish(nil) }))
        // Closed by a click away: given up.
        closing = NotificationCenter.default.addObserver(
            forName: NSPopover.didCloseNotification, object: popover, queue: .main
        ) { _ in finish(nil) }
        popover.show(relativeTo: rect, of: view, preferredEdge: .maxY)
    }
}

private struct NotesLinkField: View {
    @State var url: String
    let submit: (String) -> Void
    let cancel: () -> Void
    @FocusState private var focused: Bool

    var body: some View {
        TextField("Paste or type a link", text: $url)
            .textFieldStyle(.roundedBorder)
            .frame(width: 280)
            .focused($focused)
            .onSubmit { submit(url) }
            .onExitCommand { cancel() }
            .padding(10)
            .onAppear { focused = true }
    }
}
