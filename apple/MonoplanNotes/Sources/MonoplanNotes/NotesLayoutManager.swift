// Gives the notes' marks no width, and says where a list line's bullet,
// number or box goes, and a file's row. Drawing them is the app's: the Mac draws in its
// text view, iOS from `drawBackground`, its text view drawing its text
// in a view of its own.

import MonoplanCore

#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Where a list line's marker goes, in the text container.
public struct NotesMarker {
    public let line: NotesLine
    public let column: CGRect
    /// Of the line's first row.
    public let baseline: CGFloat

    /// A box of `side`, its middle at the middle of the capitals.
    public func box(side: CGFloat, beside body: NotesFont) -> CGRect {
        CGRect(x: column.minX, y: baseline - body.capHeight / 2 - side / 2, width: side, height: side)
    }

    /// Draw a bullet's or number's text in the middle of the column.
    public func draw(_ look: NotesLook, at origin: CGPoint) {
        let text: String, font: NotesFont
        switch line.kind {
        case .bullet: (text, font) = ("\u{2022}", look.body)
        case .number(let n): (text, font) = ("\(n).", .monospacedDigitSystemFont(ofSize: look.size, weight: .regular))
        case .check, .text, .heading, .file: return
        }
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: look.colors.marker]
        let width = (text as NSString).size(withAttributes: attrs).width
        (text as NSString).draw(
            at: CGPoint(x: origin.x + column.midX - width / 2, y: origin.y + baseline - font.ascender),
            withAttributes: attrs)
    }
}

/// Where a file's row goes, in the text container.
public struct NotesFileRow {
    public let line: NotesLine
    public let file: NotesFileRef
    public let rect: CGRect
}

open class NotesLayoutManager: NSLayoutManager, NSLayoutManagerDelegate {
    /// The most a file's row takes of its line, where the app draws
    /// the row narrower than the line (the Mac's chip): the caret after
    /// the file then stands at the row's end, not the line's. Nil for
    /// the whole line.
    public var fileRowWidth: CGFloat? {
        didSet {
            guard fileRowWidth != oldValue, let textStorage else { return }
            invalidateLayout(forCharacterRange: NSRange(location: 0, length: textStorage.length), actualCharacterRange: nil)
        }
    }

    public override init() {
        super.init()
        delegate = self
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) { fatalError("not from a nib") }

    /// The list markers of the lines in `glyphs`.
    public func markers(_ look: NotesLook, forGlyphRange glyphs: NSRange) -> [NotesMarker] {
        guard let textStorage, textStorage.length > 0 else { return [] }
        let characters = characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
        return NotesRules.lines(textStorage.string as NSString, in: characters).compactMap { line in
            guard line.kind.isList else { return nil }
            let glyph = glyphIndexForCharacter(at: line.range.location)
            let used = lineFragmentUsedRect(forGlyphAt: glyph, effectiveRange: nil)
            let row = lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
            return NotesMarker(
                line: line,
                column: CGRect(x: look.markerX(line), y: used.minY,
                               width: look.columnWidth(line), height: used.height),
                baseline: row.minY + location(forGlyphAt: glyph).y)
        }
    }

    /// The rows of the files whose lines are in `glyphs`.
    public func files(_ look: NotesLook, forGlyphRange glyphs: NSRange) -> [NotesFileRow] {
        guard let textStorage, textStorage.length > 0 else { return [] }
        let height = look.fileHeight
        let characters = characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
        return NotesRules.lines(textStorage.string as NSString, in: characters).compactMap { line in
            guard let file = line.file else { return nil }
            let glyph = glyphIndexForCharacter(at: line.range.location)
            let row = lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
            // The height is put over the text, whose foot stays the row's.
            let foot = row.minY + location(forGlyphAt: glyph).y - look.body.descender
            return NotesFileRow(line: line, file: file, rect: CGRect(
                x: row.minX, y: foot - height, width: row.width, height: height))
        }
    }

    /// Where the text of `line` ends, down the container; `least` for an
    /// empty text.
    public func foot(of line: NSRange, least: CGFloat) -> CGFloat {
        guard let textStorage, let container = textContainers.first else { return least }
        ensureLayout(for: container)
        if NSMaxRange(line) == textStorage.length { return max(least, ceil(usedRect(for: container).height)) }
        return lineFragmentUsedRect(forGlyphAt: glyphIndexForCharacter(at: NSMaxRange(line)), effectiveRange: nil).maxY
    }

    private func isFile(_ at: Int) -> Bool {
        guard let textStorage, at < textStorage.length else { return false }
        return textStorage.attribute(.notesFile, at: at, effectiveRange: nil) != nil
    }

    private func concealed(_ at: Int) -> Bool {
        guard let textStorage, at < textStorage.length else { return false }
        return textStorage.attribute(.notesConcealed, at: at, effectiveRange: nil) != nil
    }

    public func layoutManager(
        _ layoutManager: NSLayoutManager, shouldGenerateGlyphs glyphs: UnsafePointer<CGGlyph>,
        properties: UnsafePointer<NSLayoutManager.GlyphProperty>, characterIndexes: UnsafePointer<Int>,
        font: NotesFont, forGlyphRange glyphRange: NSRange
    ) -> Int {
        var changed = Array(UnsafeBufferPointer(start: properties, count: glyphRange.length))
        var any = false
        for i in 0..<glyphRange.length where concealed(characterIndexes[i]) {
            changed[i] = .controlCharacter
            any = true
        }
        guard any else { return 0 }
        layoutManager.setGlyphs(glyphs, properties: changed, characterIndexes: characterIndexes,
                                font: font, forGlyphRange: glyphRange)
        return glyphRange.length
    }

    public func layoutManager(
        _ layoutManager: NSLayoutManager, shouldUse action: NSLayoutManager.ControlCharacterAction,
        forControlCharacterAt at: Int
    ) -> NSLayoutManager.ControlCharacterAction {
        if isFile(at) { return .whitespace }
        return concealed(at) ? .zeroAdvancement : action
    }

    /// The row's width (`fileRowWidth` at most), with room left for the
    /// caret after it.
    public func layoutManager(
        _ layoutManager: NSLayoutManager, boundingBoxForControlGlyphAt glyph: Int, for container: NSTextContainer,
        proposedLineFragment proposed: CGRect, glyphPosition: CGPoint, characterIndex at: Int
    ) -> CGRect {
        guard isFile(at) else { return CGRect(x: glyphPosition.x, y: glyphPosition.y, width: 0, height: 0) }
        let room = max(0, proposed.width - glyphPosition.x - 2)
        return CGRect(x: glyphPosition.x, y: glyphPosition.y,
                      width: min(room, fileRowWidth ?? room), height: 0)
    }
}
