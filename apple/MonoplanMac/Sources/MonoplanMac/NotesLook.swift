// How the notes' Markdown is drawn (spec/notes-plan.md §4). The text
// view holds the Markdown itself; this lays fonts and colours over it a
// line at a time and hides the marks: they keep their characters and
// lose their width (`NotesLayoutManager`).

import AppKit
import MonoplanCore
import MonoplanMacKit

extension NSAttributedString.Key {
    /// A mark: not shown.
    static let notesConcealed = NSAttributedString.Key("app.monoplan.notesConcealed")
}

enum NotesLook {
    static let size = NSFont.systemFontSize
    static let body = NSFont.systemFont(ofSize: size)
    static let lineSpacing: CGFloat = 3
    /// Above a block; above a heading, twice that.
    static let gap: CGFloat = 5
    /// The bullet's and number's column; the indent of a nested line.
    static let markerWidth: CGFloat = 20
    /// The checkbox's column: the box and a row's gap to the text.
    static let checkWidth: CGFloat = 22

    static var lineHeight: CGFloat { ceil(NSLayoutManager().defaultLineHeight(for: body)) }

    static func markerX(_ line: NotesLine) -> CGFloat { CGFloat(line.indent) * markerWidth }

    static func columnWidth(_ line: NotesLine) -> CGFloat {
        if case .check = line.kind { return checkWidth }
        return markerWidth
    }

    private static func font(_ kind: NotesLineKind) -> NSFont {
        switch kind {
        case .heading(1): return .systemFont(ofSize: size + 4, weight: .semibold)
        case .heading(2): return .systemFont(ofSize: size + 2, weight: .semibold)
        case .heading: return .systemFont(ofSize: size, weight: .semibold)
        default: return body
        }
    }

    private static func adding(_ trait: NSFontDescriptor.SymbolicTraits, to font: NSFont) -> NSFont {
        let traits = font.fontDescriptor.symbolicTraits.union(trait)
        return NSFont(descriptor: font.fontDescriptor.withSymbolicTraits(traits), size: font.pointSize) ?? font
    }

    /// What a whole line takes, and typing at its end.
    static func base(_ line: NotesLine, after previous: NotesLineKind?) -> [NSAttributedString.Key: Any] {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = lineSpacing
        if line.kind.isList {
            style.firstLineHeadIndent = markerX(line) + columnWidth(line)
            style.headIndent = style.firstLineHeadIndent
        }
        if let previous {
            if case .heading = line.kind {
                style.paragraphSpacingBefore = gap * 2
            } else {
                style.paragraphSpacingBefore = line.kind.isList && previous.isList ? 0 : gap
            }
        }
        var look: [NSAttributedString.Key: Any] = [
            .font: font(line.kind), .foregroundColor: NSColor.textPrimary, .paragraphStyle: style,
        ]
        // A ticked line is greyed and struck through.
        if line.kind == .check(true) {
            look[.foregroundColor] = NSColor.textMuted
            look[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
        }
        return look
    }

    /// The line's look over `storage`. A list line's marks give their
    /// place to the bullet, number or box drawn beside the text.
    static func apply(_ line: NotesLine, after previous: NotesLineKind?, to storage: NSTextStorage) {
        // With its line break. Not `lineRange(for:)`, which would end the
        // line at a `\r` or a Unicode separator inside it.
        let end = min(NSMaxRange(line.range) + 1, storage.length)
        let paragraph = NSRange(location: line.range.location, length: end - line.range.location)
        guard paragraph.length > 0 else { return }
        storage.setAttributes(base(line, after: previous), range: paragraph)
        for span in line.spans {
            switch span.style {
            case .bold, .italic:
                let trait: NSFontDescriptor.SymbolicTraits = span.style == .bold ? .bold : .italic
                storage.enumerateAttribute(.font, in: span.content) { value, range, _ in
                    guard let font = value as? NSFont else { return }
                    storage.addAttribute(.font, value: adding(trait, to: font), range: range)
                }
            case .strike:
                storage.addAttribute(.strikethroughStyle, value: NSUnderlineStyle.single.rawValue, range: span.content)
            case .highlight:
                storage.addAttribute(.backgroundColor, value: NSColor.highlight, range: span.content)
            case .code:
                storage.addAttributes([
                    .font: NSFont.monospacedSystemFont(ofSize: size - 1, weight: .regular),
                    .backgroundColor: NSColor.surface2,
                ], range: span.content)
            case .link:
                storage.addAttributes([
                    .foregroundColor: NSColor.accent, .underlineStyle: NSUnderlineStyle.single.rawValue,
                    .underlineColor: ColorToken.accent.tint(0.4),
                ], range: span.content)
            }
        }
        for mark in [line.prefix] + line.spans.flatMap({ [$0.open, $0.close] }) where mark.length > 0 {
            storage.addAttribute(.notesConcealed, value: true, range: mark)
        }
    }
}

/// Gives the marks no width.
final class NotesLayoutManager: NSLayoutManager, NSLayoutManagerDelegate {
    override init() {
        super.init()
        delegate = self
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not from a nib") }

    private func concealed(_ at: Int) -> Bool {
        guard let textStorage, at < textStorage.length else { return false }
        return textStorage.attribute(.notesConcealed, at: at, effectiveRange: nil) != nil
    }

    func layoutManager(
        _ layoutManager: NSLayoutManager, shouldGenerateGlyphs glyphs: UnsafePointer<CGGlyph>,
        properties: UnsafePointer<NSLayoutManager.GlyphProperty>, characterIndexes: UnsafePointer<Int>,
        font: NSFont, forGlyphRange glyphRange: NSRange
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

    func layoutManager(
        _ layoutManager: NSLayoutManager, shouldUse action: NSLayoutManager.ControlCharacterAction,
        forControlCharacterAt at: Int
    ) -> NSLayoutManager.ControlCharacterAction {
        concealed(at) ? .zeroAdvancement : action
    }
}
