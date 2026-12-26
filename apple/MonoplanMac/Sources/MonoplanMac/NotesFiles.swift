// Files in the notes (spec/notes-plan.md §5), the Mac's own half: the
// files of a pasteboard, and the row a file or an upload is drawn as.
// What is known of them and the uploads are shared with iOS
// (`MonoplanNotes/NotesFiles.swift`).

import AppKit
import MonoplanCore
import MonoplanNotes

extension NotesFiles {
    /// The files a paste or a drop is of: files, or a picture with no
    /// file behind it (a screenshot), which is put in a temp file.
    /// Text copied from a document app comes with a picture of itself:
    /// it is the text that is meant then.
    static func has(_ pasteboard: NSPasteboard) -> Bool {
        pasteboard.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
            || pasteboard.availableType(from: [.string]) == nil && pasteboard.availableType(from: [.png, .tiff]) != nil
    }

    static func read(_ pasteboard: NSPasteboard) -> [URL] {
        let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
        if let urls, !urls.isEmpty { return urls }
        guard has(pasteboard) else { return [] }
        let png = pasteboard.data(forType: .png) ?? pasteboard.data(forType: .tiff)
            .flatMap(NSBitmapImageRep.init(data:))?.representation(using: .png, properties: [:])
        guard let png, let url = try? AttachmentFiles.tempURL(name: "image.png"),
              (try? png.write(to: url)) != nil else { return [] }
        return [url]
    }
}

/// The row as it is drawn: a shaded card the width of the line and two
/// lines of text high: the glyph, then the name over the rest (the size,
/// or what is happening to the file). Outlined when it is selected.
extension NotesRowLook {
    /// The line a file's row takes in the notes.
    static let rowHeight: CGFloat = 56
    private static let icon: CGFloat = 28
    private static let glyph: CGFloat = 22
    private static let gap: CGFloat = 8
    private static let cross: CGFloat = 16
    /// The card is a little short of the row, so that cards one after
    /// another stay apart; its corners are a board card's.
    private static let cardGap: CGFloat = 2
    private static let cardLead: CGFloat = 8
    private static let cardTrail: CGFloat = 12
    private static let nameFont = NotesLook.mac.body
    private static let metaFont = NSFont.monospacedDigitSystemFont(
        ofSize: NSFont.preferredFont(forTextStyle: .footnote).pointSize, weight: .regular)

    private func attributes(_ font: NSFont, _ color: NSColor, _ cut: NSLineBreakMode) -> [NSAttributedString.Key: Any] {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = cut
        return [.font: font, .foregroundColor: color, .paragraphStyle: style]
    }

    /// The shaded card within the line's `row`.
    func cardRect(in row: NSRect) -> NSRect {
        row.insetBy(dx: 0, dy: Self.cardGap)
    }

    /// Where the card's contents go.
    private func content(in row: NSRect) -> NSRect {
        let card = cardRect(in: row)
        return NSRect(x: card.minX + Self.cardLead, y: card.minY,
                      width: max(0, card.width - Self.cardLead - Self.cardTrail), height: card.height)
    }

    func crossRect(in row: NSRect) -> NSRect {
        let row = content(in: row)
        return NSRect(x: row.maxX - Self.cross, y: row.midY - Self.cross / 2, width: Self.cross, height: Self.cross)
    }

    /// The "…" button of a file the doc has, at the card's end.
    func menuRect(in row: NSRect) -> NSRect {
        let row = content(in: row)
        return NSRect(x: row.maxX - NotesFileMenu.side, y: row.midY - NotesFileMenu.side / 2,
                      width: NotesFileMenu.side, height: NotesFileMenu.side)
    }

    /// The name over the rest, both from the glyph to the cross or to
    /// the "…", whose room is kept whether it shows or not.
    private func layout(in row: NSRect) -> (name: NSRect, meta: NSRect) {
        let right = dismisses ? crossRect(in: row).minX - Self.gap
            : opens ? menuRect(in: row).minX - Self.gap : content(in: row).maxX
        let row = content(in: row)
        let left = row.minX + Self.icon + Self.gap
        let width = max(0, right - left)
        let nameHeight = ceil(Self.nameFont.ascender - Self.nameFont.descender)
        let metaHeight = ceil(Self.metaFont.ascender - Self.metaFont.descender)
        let top = row.midY - (nameHeight + 2 + metaHeight) / 2
        return (NSRect(x: left, y: top, width: width, height: nameHeight),
                NSRect(x: left, y: top + nameHeight + 2, width: width, height: metaHeight))
    }

    /// In a flipped view. `selected`: the caret is on the card's line,
    /// or a selection takes it in. `menu`: its "…" shows (the pointer
    /// is on the card, or its menu is open).
    func draw(in row: NSRect, selected: Bool = false, menu: Bool = false) {
        let (nameRect, metaRect) = layout(in: row)
        let card = cardRect(in: row)
        // The fill of the panel's list box (`PanelBox`).
        PaneColor.shade(.load()).setFill()
        NSBezierPath(roundedRect: card, xRadius: BoardView.cardRadius, yRadius: BoardView.cardRadius).fill()
        if selected {
            let ring = NSBezierPath(roundedRect: card.insetBy(dx: 0.75, dy: 0.75),
                                    xRadius: BoardView.cardRadius, yRadius: BoardView.cardRadius)
            ring.lineWidth = 1.5
            NSColor.accent.setStroke()
            ring.stroke()
        }
        let inner = content(in: row)
        drawGlyph(in: NSRect(x: inner.minX, y: inner.minY, width: Self.icon, height: inner.height))
        draw(name, attributes(Self.nameFont, opens ? .textPrimary : .textSecondary, .byTruncatingMiddle), in: nameRect)
        draw(meta, attributes(Self.metaFont, failed ? .danger : .textSecondary, .byTruncatingTail), in: metaRect)
        if dismisses {
            draw(symbol: "xmark", size: Self.metaFont.pointSize, weight: .semibold, in: crossRect(in: row))
        }
        if opens, menu { NotesFileMenu.draw(in: menuRect(in: row), boxed: false) }
    }

    private func draw(_ text: String, _ attributes: [NSAttributedString.Key: Any], in rect: NSRect) {
        let height = ceil((text as NSString).size(withAttributes: attributes).height)
        (text as NSString).draw(
            with: NSRect(x: rect.minX, y: rect.midY - height / 2, width: rect.width, height: height),
            options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: attributes)
    }

    /// The one glyph for a file whatever its kind, a picture included:
    /// the lists' file (`NavArt.list`), a template inked here.
    private func drawGlyph(in rect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let side = Self.glyph
        let box = NSRect(x: rect.midX - side / 2, y: rect.midY - side / 2, width: side, height: side)
        context.saveGState()
        context.beginTransparencyLayer(auxiliaryInfo: nil)
        NavArt.list.draw(in: box, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        NSColor.textSecondary.set()
        box.fill(using: .sourceIn)
        context.endTransparencyLayer()
        context.restoreGState()
    }

    private func draw(symbol: String, size: CGFloat, weight: NSFont.Weight, in rect: NSRect) {
        let look = NSImage.SymbolConfiguration(pointSize: size, weight: weight)
            .applying(.init(paletteColors: [.textSecondary]))
        guard let image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(look) else { return }
        image.draw(
            in: NSRect(x: rect.midX - image.size.width / 2, y: rect.midY - image.size.height / 2,
                       width: image.size.width, height: image.size.height),
            from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    }
}

/// A picture as it is drawn in place of its line: at its own size, the
/// line's width at most, its corners a card's. Shaded until its bytes
/// are here. Outlined when it is selected.
extension NotesPicture {
    /// Its "…" button, over its top right corner.
    func menuRect(in row: NSRect) -> NSRect {
        let rect = NotesImages.rect(self, in: row)
        return NSRect(x: rect.maxX - NotesFileMenu.inset - NotesFileMenu.side, y: rect.minY + NotesFileMenu.inset,
                      width: NotesFileMenu.side, height: NotesFileMenu.side)
    }

    /// In a flipped view, within the line's `row`. `menu`: its "…"
    /// shows (the pointer is on the picture, or its menu is open).
    func draw(in row: NSRect, selected: Bool = false, menu: Bool = false) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let rect = NotesImages.rect(self, in: row)
        let shape = NSBezierPath(roundedRect: rect, xRadius: BoardView.cardRadius, yRadius: BoardView.cardRadius)
        context.saveGState()
        shape.addClip()
        PaneColor.shade(.load()).setFill()
        rect.fill()
        if let image {
            // Core Graphics draws y-up; this view is flipped.
            context.translateBy(x: 0, y: rect.maxY)
            context.scaleBy(x: 1, y: -1)
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: rect.minX, y: 0, width: rect.width, height: rect.height))
        }
        context.restoreGState()
        if selected {
            let ring = NSBezierPath(roundedRect: rect.insetBy(dx: 0.75, dy: 0.75),
                                    xRadius: BoardView.cardRadius, yRadius: BoardView.cardRadius)
            ring.lineWidth = 1.5
            NSColor.accent.setStroke()
            ring.stroke()
        }
        if menu { NotesFileMenu.draw(in: menuRect(in: row), boxed: true) }
    }
}

/// The "…" button of a file's card or picture, which opens its menu
/// (Download, Delete): shown while the pointer is on the file or the
/// menu is open, as the web's is.
enum NotesFileMenu {
    static let side: CGFloat = 24
    /// From a picture's top and trailing edges.
    static let inset: CGFloat = 6
    private static let radius: CGFloat = 6

    /// In a flipped view. `boxed`: over a picture, on a ground of its
    /// own to be seen on whatever the picture is.
    static func draw(in rect: NSRect, boxed: Bool) {
        if boxed {
            let box = NSBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), xRadius: radius, yRadius: radius)
            NSColor.surface1.setFill()
            box.fill()
            box.lineWidth = 1
            NSColor.border.setStroke()
            box.stroke()
        }
        let look = NSImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
            .applying(.init(paletteColors: [.textSecondary]))
        guard let image = NSImage(systemSymbolName: "ellipsis", accessibilityDescription: nil)?
            .withSymbolConfiguration(look) else { return }
        image.draw(
            in: NSRect(x: rect.midX - image.size.width / 2, y: rect.midY - image.size.height / 2,
                       width: image.size.width, height: image.size.height),
            from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    }
}
