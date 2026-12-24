// The notes' look (`NotesLook` in apple/MonoplanNotes, shared with iOS)
// in the Mac's fonts and tokens.

import AppKit
import MonoplanMacKit
import MonoplanNotes

extension NotesLook {
    static let mac = NotesLook(
        body: .systemFont(ofSize: NSFont.systemFontSize),
        colors: Colors(
            text: .textPrimary, muted: .textMuted, marker: .listMarker, link: .accent,
            linkLine: ColorToken.accent.tint(0.4), highlight: .highlight, codeGround: .surface2),
        lineSpacing: 3, gap: 5, markerWidth: 20, checkWidth: 22, fileHeight: NotesRowLook.rowHeight)

    static let lineHeight = ceil(NSLayoutManager().defaultLineHeight(for: mac.body))
}
