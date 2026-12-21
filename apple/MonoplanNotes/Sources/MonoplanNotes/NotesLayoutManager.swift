// Gives the notes' marks no width, and says where a list line's bullet,
// number or box goes. Drawing them is the app's: the Mac draws in its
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

open class NotesLayoutManager: NSLayoutManager, NSLayoutManagerDelegate {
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
        concealed(at) ? .zeroAdvancement : action
    }
}
