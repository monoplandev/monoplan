// Files in the notes (spec/notes-plan.md §5): what the notes field asks
// of the window about them, what is known of the files its lines name,
// the uploads on their way to a line, and the row both are drawn as.
//
// A file's line is written only once the upload is done and the doc has
// the file. Until then its row is the field's own, under the line it was
// asked for on, and is no part of the text.

import AppKit
import MonoplanCore
import MonoplanNotes

/// The files side of the notes field.
struct NotesFiles {
    /// The item's own files.
    let own: [ItemFile]
    /// There is an account to hold a file.
    let canAttach: Bool
    /// A file by its id, whichever item of the workspace owns it.
    let find: (String, @escaping (Result<ItemFile?, Error>) -> Void) -> Void
    /// Upload one and attach it to the item: what a line names it by.
    let attach: (URL, @escaping (Result<NotesFileRef, Error>) -> Void) -> Void
    /// An upload failed, and the field it was put in is gone.
    let attachFailed: (Error) -> Void
    /// Fetch one into Downloads.
    let open: (ItemFile, @escaping (Result<URL, Error>) -> Void) -> Void

    /// Whether a file of this type is written as an image: only the
    /// types that are ever to be drawn.
    static func isImage(_ mime: String) -> Bool {
        ["image/png", "image/jpeg", "image/gif", "image/webp"].contains(mime)
    }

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

/// An upload on its way to a line, or one that failed.
struct NotesUpload: Identifiable {
    let id = UUID()
    /// Files put in together, which land in order, one under the other.
    let batch: UUID
    let url: URL
    /// Where the caret was; the row is under this place's line.
    var at: Int
    /// Why it failed; the row then stays until dismissed.
    var error: String?
}

/// What is known of the files the notes name.
final class NotesFileBook {
    var host: NotesFiles {
        didSet { if host.own != oldValue.own { askAgain() } }
    }
    /// A row is to be drawn again.
    var changed: () -> Void = {}

    /// Files owned by other items, as last looked up; nil for none.
    private var others: [String: ItemFile?] = [:]
    private var asked: Set<String> = []
    private var round = 0
    private var fetching: Set<String> = []
    private var refused: [String: String] = [:]

    init(host: NotesFiles) { self.host = host }

    /// The item's files or the notes changed: another item's file may
    /// have too. What was known is shown meanwhile.
    func askAgain() {
        round += 1
        asked = []
        changed()
    }

    /// The file, nil when the doc has none, and `.none` while that is
    /// not known.
    private func known(_ id: String) -> ItemFile?? {
        if let own = host.own.first(where: { $0.id == id }) { return .some(own) }
        if asked.insert(id).inserted {
            let round = round
            host.find(id) { [weak self] result in
                guard let self, self.round == round, case .success(let file) = result else { return }
                self.others[id] = .some(file)
                self.changed()
            }
        }
        return others[id]
    }

    func row(_ ref: NotesFileRef) -> NotesRowLook {
        let written = ref.name.isEmpty ? String(localized: "File") : ref.name
        guard let known = known(ref.id) else { return NotesRowLook(name: written, meta: "") }
        guard let file = known else {
            return NotesRowLook(name: written, meta: String(localized: "No longer available"), failed: true)
        }
        if fetching.contains(ref.id) {
            return NotesRowLook(name: file.name, meta: String(localized: "Downloading…"), opens: true)
        }
        if let refused = refused[ref.id] {
            return NotesRowLook(name: file.name, meta: refused, failed: true, opens: true)
        }
        return NotesRowLook(name: file.name, meta: AttachmentFiles.sizeText(file.size), opens: true)
    }

    /// Save it into Downloads and show it there.
    func open(_ id: String) {
        guard case .some(.some(let file)) = known(id), fetching.insert(id).inserted else { return }
        refused[id] = nil
        changed()
        host.open(file) { [weak self] result in
            if case .success(let url) = result { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            guard let self else { return }
            self.fetching.remove(id)
            if case .failure(let error) = result { self.refused[id] = engineErrorMessage(error) }
            self.changed()
        }
    }
}

/// A file's row as it is drawn: the glyph, the name, and at the trailing
/// edge its size, or what is happening to it or the matter with it. As
/// the rows of `FilesField`.
struct NotesRowLook: Equatable {
    let name: String
    let meta: String
    var failed = false
    /// A click on the name saves the file.
    var opens = false
    /// A cross at the trailing edge.
    var dismisses = false

    init(name: String, meta: String, failed: Bool = false, opens: Bool = false, dismisses: Bool = false) {
        self.name = name
        self.meta = meta
        self.failed = failed
        self.opens = opens
        self.dismisses = dismisses
    }

    init(_ upload: NotesUpload) {
        self.init(name: upload.url.lastPathComponent, meta: upload.error ?? String(localized: "Uploading…"),
                  failed: upload.error != nil, dismisses: upload.error != nil)
    }

    private static let icon: CGFloat = 20
    private static let gap: CGFloat = 5
    private static let cross: CGFloat = 16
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

    func crossRect(in row: NSRect) -> NSRect {
        NSRect(x: row.maxX - Self.cross, y: row.midY - Self.cross / 2, width: Self.cross, height: Self.cross)
    }

    private func layout(in row: NSRect) -> (name: NSRect, meta: NSRect) {
        let right = dismisses ? crossRect(in: row).minX - Self.gap : row.maxX
        let left = row.minX + Self.icon + Self.gap
        // The name keeps at least half; a long reason is cut short.
        let width = min(metaWidth, max(0, right - left) / 2)
        let meta = NSRect(x: right - width, y: row.minY, width: width, height: row.height)
        let room = max(0, meta.minX - (width > 0 ? 8 : 0) - left)
        let needs = ceil((name as NSString).size(withAttributes: [.font: Self.nameFont]).width)
        return (NSRect(x: left, y: row.minY, width: min(needs, room), height: row.height), meta)
    }

    /// Where a click saves the file: the glyph and the name.
    func openRect(in row: NSRect) -> NSRect {
        let name = layout(in: row).name
        return NSRect(x: row.minX, y: row.minY, width: name.maxX - row.minX, height: row.height)
    }

    /// In a flipped view.
    func draw(in row: NSRect) {
        let (nameRect, metaRect) = layout(in: row)
        draw(symbol: AttachmentFiles.symbol(name: name), size: Self.nameFont.pointSize, weight: .regular,
             in: NSRect(x: row.minX, y: row.minY, width: Self.icon, height: row.height))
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
