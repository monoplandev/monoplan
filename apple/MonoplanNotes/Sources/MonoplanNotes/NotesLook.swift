// How the notes' Markdown is drawn (spec/notes-plan.md §4). The text
// view holds the Markdown itself; this lays fonts and colours over it a
// line at a time and hides the marks: they keep their characters and
// lose their width (`NotesLayoutManager`).

import Foundation
import MonoplanCore

#if os(macOS)
import AppKit
public typealias NotesFont = NSFont
public typealias NotesColor = NSColor
#else
import UIKit
public typealias NotesFont = UIFont
public typealias NotesColor = UIColor
#endif

public extension NSAttributedString.Key {
    /// A mark: not shown.
    static let notesConcealed = NSAttributedString.Key("app.monoplan.notesConcealed")
    /// The last character of a file's line, a mark as the rest of it
    /// is: it has the width of the row the file is drawn as.
    static let notesFile = NSAttributedString.Key("app.monoplan.notesFile")
}

public struct NotesLook {
    public struct Colors {
        public var text, muted, marker, link, linkLine, highlight, codeGround: NotesColor

        public init(text: NotesColor, muted: NotesColor, marker: NotesColor, link: NotesColor,
                    linkLine: NotesColor, highlight: NotesColor, codeGround: NotesColor) {
            self.text = text
            self.muted = muted
            self.marker = marker
            self.link = link
            self.linkLine = linkLine
            self.highlight = highlight
            self.codeGround = codeGround
        }
    }

    public let body: NotesFont
    public let colors: Colors
    public let lineSpacing: CGFloat
    /// Above a block; above a heading, twice that.
    public let gap: CGFloat
    /// The bullet's and number's column; the indent of a nested line.
    public let markerWidth: CGFloat
    /// The checkbox's column: the box and a row's gap to the text.
    public let checkWidth: CGFloat
    /// The row a file is drawn as.
    public let fileHeight: CGFloat

    public init(body: NotesFont, colors: Colors, lineSpacing: CGFloat, gap: CGFloat,
                markerWidth: CGFloat, checkWidth: CGFloat, fileHeight: CGFloat) {
        self.body = body
        self.colors = colors
        self.lineSpacing = lineSpacing
        self.gap = gap
        self.markerWidth = markerWidth
        self.checkWidth = checkWidth
        self.fileHeight = fileHeight
    }

    public var size: CGFloat { body.pointSize }

    public func markerX(_ line: NotesLine) -> CGFloat { CGFloat(line.indent) * markerWidth }

    public func columnWidth(_ line: NotesLine) -> CGFloat {
        if case .check = line.kind { return checkWidth }
        return markerWidth
    }

    private func font(_ kind: NotesLineKind) -> NotesFont {
        switch kind {
        case .heading(1): return .systemFont(ofSize: size + 4, weight: .semibold)
        case .heading(2): return .systemFont(ofSize: size + 2, weight: .semibold)
        case .heading: return .systemFont(ofSize: size, weight: .semibold)
        default: return body
        }
    }

    private func adding(_ style: NotesInline, to font: NotesFont) -> NotesFont {
        #if os(macOS)
        let trait: NSFontDescriptor.SymbolicTraits = style == .bold ? .bold : .italic
        let traits = font.fontDescriptor.symbolicTraits.union(trait)
        return NSFont(descriptor: font.fontDescriptor.withSymbolicTraits(traits), size: font.pointSize) ?? font
        #else
        let trait: UIFontDescriptor.SymbolicTraits = style == .bold ? .traitBold : .traitItalic
        let traits = font.fontDescriptor.symbolicTraits.union(trait)
        return font.fontDescriptor.withSymbolicTraits(traits).map { UIFont(descriptor: $0, size: font.pointSize) } ?? font
        #endif
    }

    /// The height of the line of a file that is drawn as something
    /// other than its card (a picture); nil for the card's.
    public typealias FileHeight = (NotesFileRef) -> CGFloat?

    /// What a whole line takes, and typing at its end.
    public func base(
        _ line: NotesLine, after previous: NotesLineKind?, fileHeight heights: FileHeight? = nil
    ) -> [NSAttributedString.Key: Any] {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = lineSpacing
        if line.kind.isList {
            style.firstLineHeadIndent = markerX(line) + columnWidth(line)
            style.headIndent = style.firstLineHeadIndent
        }
        let isRow = line.kind == .file
        if isRow {
            let height = line.file.flatMap { heights?($0) } ?? fileHeight
            style.lineSpacing = 0
            style.minimumLineHeight = height
            style.maximumLineHeight = height
        }
        if let previous {
            if case .heading = line.kind {
                style.paragraphSpacingBefore = gap * 2
            } else {
                style.paragraphSpacingBefore = line.kind.isList && previous.isList || isRow && previous == .file ? 0 : gap
            }
        }
        var look: [NSAttributedString.Key: Any] = [
            .font: font(line.kind), .foregroundColor: colors.text, .paragraphStyle: style,
        ]
        // A ticked line is greyed and struck through.
        if line.kind == .check(true) {
            look[.foregroundColor] = colors.muted
            look[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
        }
        return look
    }

    /// The same for the line `at` is on.
    public func base(_ text: NSString, at: Int, fileHeight heights: FileHeight? = nil) -> [NSAttributedString.Key: Any] {
        let line = NotesRules.line(text, at: at)
        return base(line, after: Self.kind(text, before: line), fileHeight: heights)
    }

    private static func kind(_ text: NSString, before line: NotesLine) -> NotesLineKind? {
        guard line.range.location > 0 else { return nil }
        return NotesRules.line(text, at: line.range.location - 1).kind
    }

    /// Lay the look on the lines in `range`, and the one after, whose
    /// space above depends on the kind of the last.
    public func lay(over range: NSRange, of storage: NSTextStorage, fileHeight heights: FileHeight? = nil) {
        let text = storage.string as NSString
        var lines = NotesRules.lines(text, in: range)
        if let last = lines.last, NSMaxRange(last.range) + 1 < text.length {
            lines.append(NotesRules.line(text, at: NSMaxRange(last.range) + 1))
        }
        var previous = lines.first.flatMap { Self.kind(text, before: $0) }
        storage.beginEditing()
        for line in lines {
            apply(line, after: previous, to: storage, fileHeight: heights)
            previous = line.kind
        }
        storage.endEditing()
    }

    /// The line's look over `storage`. A list line's marks give their
    /// place to the bullet, number or box drawn beside the text.
    private func apply(
        _ line: NotesLine, after previous: NotesLineKind?, to storage: NSTextStorage, fileHeight heights: FileHeight?
    ) {
        // With its line break. Not `lineRange(for:)`, which would end the
        // line at a `\r` or a Unicode separator inside it.
        let end = min(NSMaxRange(line.range) + 1, storage.length)
        let paragraph = NSRange(location: line.range.location, length: end - line.range.location)
        guard paragraph.length > 0 else { return }
        storage.setAttributes(base(line, after: previous, fileHeight: heights), range: paragraph)
        for span in line.spans {
            switch span.style {
            case .bold, .italic:
                storage.enumerateAttribute(.font, in: span.content) { value, range, _ in
                    guard let font = value as? NotesFont else { return }
                    storage.addAttribute(.font, value: adding(span.style, to: font), range: range)
                }
            case .strike:
                storage.addAttribute(.strikethroughStyle, value: NSUnderlineStyle.single.rawValue, range: span.content)
            case .highlight:
                storage.addAttribute(.backgroundColor, value: colors.highlight, range: span.content)
            case .code:
                storage.addAttributes([
                    .font: NotesFont.monospacedSystemFont(ofSize: size - 1, weight: .regular),
                    .backgroundColor: colors.codeGround,
                ], range: span.content)
            case .link:
                storage.addAttributes([
                    .foregroundColor: colors.link, .underlineStyle: NSUnderlineStyle.single.rawValue,
                    .underlineColor: colors.linkLine,
                ], range: span.content)
            }
        }
        if line.kind == .file {
            storage.addAttribute(.notesFile, value: true, range: NSRange(location: NSMaxRange(line.range) - 1, length: 1))
        }
        for mark in [line.prefix] + line.spans.flatMap({ [$0.open, $0.close] }) where mark.length > 0 {
            storage.addAttribute(.notesConcealed, value: true, range: mark)
        }
    }
}

public extension NotesRules {
    /// The selection to have for one asked for: the caret, and a
    /// selection's start, never stand where only marks are between them
    /// and where they are seen to be.
    static func selection(_ text: NSString, for asked: NSRange) -> NSRange {
        if asked.length == 0 {
            return NSRange(location: caretPlace(text, at: asked.location), length: 0)
        }
        // A line's own marks are selected only with all of the line.
        let line = line(text, at: asked.location)
        // A file is selected whole.
        if line.kind == .file, asked.location < NSMaxRange(line.range) {
            let end = max(NSMaxRange(asked), NSMaxRange(line.range))
            return NSRange(location: line.range.location, length: end - line.range.location)
        }
        guard asked.location < line.content.location, NSMaxRange(asked) <= NSMaxRange(line.range),
              asked.length < text.length else { return asked }
        let end = max(NSMaxRange(asked), line.content.location)
        return NSRange(location: line.content.location, length: end - line.content.location)
    }

    /// Whether any of `markdown` is formatted.
    static func isFormatted(_ markdown: String) -> Bool {
        let text = markdown as NSString
        return lines(text, in: NSRange(location: 0, length: text.length))
            .contains { $0.kind != .text || !$0.spans.isEmpty }
    }
}
