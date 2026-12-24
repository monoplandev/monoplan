// The notes' `/` menu, format bar and link box (spec/notes-plan.md §4),
// opened by `NotesField.swift`.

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
        host = NSHostingView(rootView: NotesSlashList(kinds: [], entries: [], selected: 0, pick: { _ in }))
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        level = .popUpMenu
        hidesOnDeactivate = true
        contentView = host
    }

    override var canBecomeKey: Bool { false }

    /// `entries` are indices into `kinds`. None shows nothing.
    func show(_ kinds: [NotesLineKind], entries: [Int], selected: Int, under at: Int, in view: NSTextView) {
        guard !entries.isEmpty, let parent = view.window else {
            orderOut(nil)
            return
        }
        host.rootView = NotesSlashList(kinds: kinds, entries: entries, selected: selected, pick: pick)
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
    let kinds: [NotesLineKind]
    let entries: [Int]
    let selected: Int
    let pick: (Int) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(entries.enumerated()), id: \.element) { position, entry in
                HStack(spacing: 8) {
                    NotesSlashIcon(kind: kinds[entry], lit: position == selected)
                    Text(verbatim: NotesSlashPanel.label(kinds[entry]))
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, 4)
                .padding(.trailing, 8)
                .padding(.vertical, 4)
                // The search and move panels' highlighted row: the
                // `selection` fill under its on-selection inks. A surface
                // is lost on the menu's material.
                .foregroundStyle(Color.ink(.textPrimary, onSelection: position == selected))
                .background(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(position == selected ? Color.selection : Color.clear))
                .contentShape(Rectangle())
                .onTapGesture { pick(entry) }
            }
        }
        .padding(4)
        .frame(width: 180)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}

/// An entry's icon in its rounded square, the web's: a heading wears its
/// level in letters. The square is a tint, to show on the menu's material
/// and on the picked row alike.
private struct NotesSlashIcon: View {
    let kind: NotesLineKind
    /// On the picked row: the on-selection ink.
    var lit = false

    var body: some View {
        let ink = Color.ink(.textSecondary, onSelection: lit)
        glyph
            .foregroundStyle(ink)
            .frame(width: 24, height: 24)
            .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(ink.opacity(lit ? 0.25 : 0.15)))
            .accessibilityHidden(true)
    }

    @ViewBuilder private var glyph: some View {
        switch kind {
        case .heading(let level): Text(verbatim: "H\(level)").font(.system(size: 11, weight: .bold))
        case .bullet: NavIcon(image: NavArt.bulletedList, size: 15)
        case .number: NavIcon(image: NavArt.numberedList, size: 15)
        case .check: NavIcon(image: NavArt.done, size: 15)
        // Text is not in the menu.
        case .file, .text: NavIcon(image: NavArt.file, size: 15)
        }
    }
}

/// The bar over a selection, the web's: bold, italic, strikethrough,
/// highlight, code and link. A pill of glass (`SearchPanel.glass`), each
/// button a circle that shades under the pointer. A panel that never takes
/// the keyboard, so a press on it leaves the caret and the selection in
/// the text.
final class NotesFormatBar: NSPanel {
    static let styles: [(style: NotesInline, keys: String)] = [
        (.bold, "⌘B"), (.italic, "⌘I"), (.strike, "⇧⌘X"), (.highlight, "⇧⌘H"), (.code, "⌘E"),
    ]
    /// Between the bar and the line it is over or under.
    static let gap: CGFloat = 6
    /// A button's circle, and the pill's edge around the row of them.
    static let button: CGFloat = 26
    static let inset: CGFloat = 4

    let toggle: (NotesInline) -> Void
    let link: () -> Void
    private(set) var on: Set<NotesInline> = []
    private let host: Host

    /// A press on a window that is not the key one is a press all the
    /// same.
    private final class Host: NSHostingView<NotesFormatButtons> {
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    }

    init(toggle: @escaping (NotesInline) -> Void, link: @escaping () -> Void) {
        self.toggle = toggle
        self.link = link
        host = Host(rootView: NotesFormatButtons(on: [], linked: false, toggle: toggle, link: link))
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        level = .popUpMenu
        hidesOnDeactivate = true
        contentView = SearchPanel.glass(around: host, radius: Self.button / 2 + Self.inset)
    }

    override var canBecomeKey: Bool { false }

    /// Where a bar of `size` goes, all on the screen (y up): over
    /// `first`, the selection's first line, from where the selection
    /// starts, or under `last`, its last line, when it would pass
    /// `roof`; never past `sides`.
    static func origin(
        size: NSSize, first: NSRect, last: NSRect, sides: ClosedRange<CGFloat>, roof: CGFloat
    ) -> NSPoint {
        var y = first.maxY + gap
        if y + size.height > roof { y = last.minY - gap - size.height }
        return NSPoint(x: max(sides.lowerBound, min(first.minX, sides.upperBound - size.width)), y: y)
    }

    func show(
        on: Set<NotesInline>, linked: Bool, first: NSRect, last: NSRect, sides: ClosedRange<CGFloat>,
        roof: CGFloat, in parent: NSWindow
    ) {
        self.on = on
        host.rootView = NotesFormatButtons(on: on, linked: linked, toggle: toggle, link: link)
        let size = host.fittingSize
        setFrame(NSRect(origin: Self.origin(size: size, first: first, last: last, sides: sides, roof: roof), size: size),
                 display: true)
        if parent.childWindows?.contains(self) != true { parent.addChildWindow(self, ordered: .above) }
        orderFront(nil)
    }

    override func close() {
        parent?.removeChildWindow(self)
        orderOut(nil)
    }

    static func label(_ style: NotesInline) -> String {
        switch style {
        case .bold: return String(localized: "Bold")
        case .italic: return String(localized: "Italic")
        case .strike: return String(localized: "Strikethrough")
        case .highlight: return String(localized: "Highlight")
        case .code: return String(localized: "Code")
        case .link: return String(localized: "Link")
        }
    }
}

struct NotesFormatButtons: View {
    let on: Set<NotesInline>
    let linked: Bool
    let toggle: (NotesInline) -> Void
    let link: () -> Void

    var body: some View {
        HStack(spacing: 2) {
            ForEach(NotesFormatBar.styles, id: \.style) { entry in
                NotesFormatButton(
                    label: NotesFormatBar.label(entry.style), keys: entry.keys, pressed: on.contains(entry.style),
                    action: { toggle(entry.style) }
                ) { glyph(entry.style) }
            }
            NotesFormatButton(label: String(localized: "Link"), keys: "⌘K", pressed: linked, action: link) {
                NavIcon(image: NavArt.link, size: 13)
            }
        }
        .padding(NotesFormatBar.inset)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(String(localized: "Formatting"))
    }

    /// Each style's letter, in the style.
    @ViewBuilder private func glyph(_ style: NotesInline) -> some View {
        switch style {
        case .bold: Text(verbatim: "B").font(.system(size: 12, weight: .bold))
        case .italic: Text(verbatim: "I").font(.system(size: 12).italic())
        case .strike: Text(verbatim: "S").font(.system(size: 12)).strikethrough()
        case .highlight:
            Text(verbatim: "H").font(.system(size: 12))
                .background(alignment: .bottom) {
                    Rectangle().fill(Color(nsColor: .highlight)).frame(height: 4).padding(.horizontal, -1)
                }
        default: Text(verbatim: "<>").font(.system(size: 10, design: .monospaced))
        }
    }
}

private struct NotesFormatButton<Glyph: View>: View {
    let label: String
    let keys: String
    let pressed: Bool
    let action: () -> Void
    @ViewBuilder let glyph: Glyph
    @State private var hovered = false

    var body: some View {
        glyph
            .foregroundStyle(pressed ? Color.textPrimary : Color.textSecondary)
            .frame(width: NotesFormatBar.button, height: NotesFormatBar.button)
            .background(
                Circle().fill(pressed ? Color.surfaceActive : hovered ? Color.textSecondary.opacity(0.15) : Color.clear))
            .contentShape(Circle())
            .onHover { hovered = $0 }
            .onTapGesture(perform: action)
            .help(Text(verbatim: "\(label) (\(keys))"))
            .accessibilityElement()
            .accessibilityLabel(Text(verbatim: label))
            .accessibilityAddTraits(pressed ? [.isButton, .isSelected] : .isButton)
            .accessibilityAction(.default, action)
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
