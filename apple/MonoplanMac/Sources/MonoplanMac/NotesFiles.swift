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

/// The row as it is drawn: a shaded chip of a width and a half of a board card at most,
/// and in it the glyph, the name, and at the trailing edge the rest.
extension NotesRowLook {
    /// The line a file's row takes in the notes.
    static let rowHeight: CGFloat = 28
    private static let icon: CGFloat = 20
    private static let glyph: CGFloat = 15
    private static let gap: CGFloat = 5
    private static let cross: CGFloat = 16
    /// The chip: one and a half board cards wide at most, with a
    /// card's corners, a little short of the row so that rows one after
    /// another stay apart.
    static let chipWidth = BoardView.cardWidth * 1.5
    private static let chipGap: CGFloat = 2
    private static let chipLead: CGFloat = 4
    private static let chipTrail: CGFloat = 8
    private static let nameFont = NotesLook.mac.body
    private static let metaFont = NSFont.monospacedDigitSystemFont(
        ofSize: NSFont.preferredFont(forTextStyle: .footnote).pointSize, weight: .regular)

    private func attributes(_ font: NSFont, _ color: NSColor, _ cut: NSLineBreakMode) -> [NSAttributedString.Key: Any] {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = cut
        return [.font: font, .foregroundColor: color, .paragraphStyle: style]
    }

    private var metaWidth: CGFloat {
        ceil((meta as NSString).size(withAttributes: [.font: Self.metaFont]).width)
    }

    /// The shaded chip within the line's `row`.
    func chipRect(in row: NSRect) -> NSRect {
        NSRect(x: row.minX, y: row.minY + Self.chipGap,
               width: min(row.width, Self.chipWidth), height: row.height - Self.chipGap * 2)
    }

    /// Where the chip's contents go.
    private func content(in row: NSRect) -> NSRect {
        let chip = chipRect(in: row)
        return NSRect(x: chip.minX + Self.chipLead, y: chip.minY,
                      width: max(0, chip.width - Self.chipLead - Self.chipTrail), height: chip.height)
    }

    func crossRect(in row: NSRect) -> NSRect {
        let row = content(in: row)
        return NSRect(x: row.maxX - Self.cross, y: row.midY - Self.cross / 2, width: Self.cross, height: Self.cross)
    }

    private func layout(in row: NSRect) -> (name: NSRect, meta: NSRect) {
        let right = dismisses ? crossRect(in: row).minX - Self.gap : content(in: row).maxX
        let row = content(in: row)
        let left = row.minX + Self.icon + Self.gap
        // The name keeps at least half; a long reason is cut short.
        let width = min(metaWidth, max(0, right - left) / 2)
        let meta = NSRect(x: right - width, y: row.minY, width: width, height: row.height)
        let room = max(0, meta.minX - (width > 0 ? 8 : 0) - left)
        let needs = ceil((name as NSString).size(withAttributes: [.font: Self.nameFont]).width)
        return (NSRect(x: left, y: row.minY, width: min(needs, room), height: row.height), meta)
    }

    /// Where a click saves the file: the whole chip.
    func openRect(in row: NSRect) -> NSRect {
        chipRect(in: row)
    }

    /// In a flipped view.
    func draw(in row: NSRect) {
        let (nameRect, metaRect) = layout(in: row)
        // The fill of the panel's list box (`PanelBox`).
        PaneColor.shade(.load()).setFill()
        NSBezierPath(roundedRect: chipRect(in: row), xRadius: BoardView.cardRadius, yRadius: BoardView.cardRadius).fill()
        let inner = content(in: row)
        drawGlyph(in: NSRect(x: inner.minX, y: inner.minY, width: Self.icon, height: inner.height))
        draw(name, attributes(Self.nameFont, opens ? .textPrimary : .textSecondary, .byTruncatingMiddle), in: nameRect)
        draw(meta, attributes(Self.metaFont, failed ? .danger : .textSecondary, .byTruncatingTail), in: metaRect)
        if dismisses {
            draw(symbol: "xmark", size: Self.metaFont.pointSize, weight: .semibold, in: crossRect(in: row))
        }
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
