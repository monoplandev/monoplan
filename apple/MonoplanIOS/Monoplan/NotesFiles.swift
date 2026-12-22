// Files in the notes (spec/notes-plan.md §5, "iOS"), the app's own
// half: the way in from the page's pickers, the files of a pasteboard,
// and the row a file or an upload is shown as. What is known of them
// and the uploads are shared with the Mac
// (`MonoplanNotes/NotesFiles.swift`).

import MonoplanCore
import MonoplanNotes
import UIKit
import UniformTypeIdentifiers

/// How the page's pickers, which are not the notes' own, reach them.
@MainActor
final class NotesFileDoor {
    weak var view: NotesTextView?
}

enum NotesPasteboard {
    /// Whether a paste is of files, or a picture with no file behind it
    /// (a screenshot). Text copied from a document app comes with a
    /// picture of itself: it is the text that is meant then. Asks
    /// nothing the system would ask the person about.
    static func hasFiles(_ pasteboard: UIPasteboard) -> Bool {
        !pasteboard.hasStrings && pasteboard.types.contains(where: isFile)
    }

    private static func isFile(_ type: String) -> Bool {
        guard let type = UTType(type) else { return false }
        return type.conforms(to: .data) && !type.conforms(to: .text) && !type.conforms(to: .url)
    }

    /// Copy the pasteboard's files into temp files, in order; `done`
    /// comes on the main queue. One that can't be read is left out.
    static func read(_ pasteboard: UIPasteboard, done: @escaping ([URL]) -> Void) {
        let providers = pasteboard.itemProviders
        var read = [URL?](repeating: nil, count: providers.count)
        let group = DispatchGroup()
        for (i, provider) in providers.enumerated() {
            // The picture itself, before what an app says of it.
            let types = provider.registeredTypeIdentifiers.filter(isFile)
            guard let type = types.first(where: { UTType($0)?.conforms(to: .image) == true }) ?? types.first
            else { continue }
            let suggested = provider.suggestedName
            group.enter()
            _ = provider.loadFileRepresentation(forTypeIdentifier: type) { url, _ in
                // The file goes when this returns.
                let copy = url.flatMap { copied($0, name(suggested, as: UTType(type))) }
                DispatchQueue.main.async {
                    read[i] = copy
                    group.leave()
                }
            }
        }
        group.notify(queue: .main) { done(read.compactMap { $0 }) }
    }

    private static func copied(_ url: URL, _ name: String) -> URL? {
        guard let to = try? AttachmentFiles.tempURL(name: name) else { return nil }
        do {
            try FileManager.default.copyItem(at: url, to: to)
            return to
        } catch {
            AttachmentFiles.discard(to)
            return nil
        }
    }

    private static func name(_ suggested: String?, as type: UTType?) -> String {
        let name = suggested ?? (type?.conforms(to: .image) == true ? "image" : "file")
        guard let ext = type?.preferredFilenameExtension,
              UTType(filenameExtension: (name as NSString).pathExtension) != type else { return name }
        return "\(name).\(ext)"
    }
}

/// A file's row, or an upload's: as the rows of `ItemFilesField`. It
/// lies over the text view, which takes the touches: a tap on the name
/// is the view's (`NotesTextView.tapped`), and only the button at the
/// end takes its own.
final class NotesFileRowView: UIView {
    enum End {
        case none
        /// The two ways to save a picture or a film.
        case ways(photos: () -> Void, files: () -> Void)
        case dismiss(() -> Void)
    }

    private let icon = UIImageView()
    private let name = UILabel()
    private let meta = UILabel()
    private let button = UIButton(configuration: .plain())
    private var opens = false
    private var shown: Shown?

    private struct Shown: Equatable {
        let look: NotesRowLook
        let id: String
        let size: UIContentSizeCategory
    }

    private static let iconWidth: CGFloat = 24
    private static let gap: CGFloat = 12
    private static let buttonWidth: CGFloat = 32

    override init(frame: CGRect) {
        super.init(frame: frame)
        icon.contentMode = .center
        icon.tintColor = .secondaryLabel
        icon.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .body)
        name.lineBreakMode = .byTruncatingMiddle
        meta.lineBreakMode = .byTruncatingTail
        meta.textAlignment = .right
        button.configuration?.baseForegroundColor = .secondaryLabel
        button.configuration?.contentInsets = .zero
        button.showsMenuAsPrimaryAction = true
        for each in [icon, name, meta, button] { addSubview(each) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not from a nib") }

    /// `id` is the file's or the upload's. Left alone when it shows
    /// this already: its menu may be open.
    func show(_ look: NotesRowLook, id: String, end: End) {
        let next = Shown(look: look, id: id, size: traitCollection.preferredContentSizeCategory)
        guard next != shown else { return }
        shown = next
        opens = look.opens
        icon.image = UIImage(systemName: AttachmentFiles.symbol(name: look.name))
        name.font = .preferredFont(forTextStyle: .body)
        name.text = look.name
        name.textColor = look.opens ? .label : .secondaryLabel
        let small = UIFont.preferredFont(forTextStyle: .footnote)
        meta.font = .monospacedDigitSystemFont(ofSize: small.pointSize, weight: .regular)
        meta.text = look.meta
        // There is nowhere else to read a reason.
        meta.numberOfLines = look.failed ? 2 : 1
        meta.textColor = look.failed ? .systemRed : .secondaryLabel
        button.removeAction(identifiedBy: Self.dismissal, for: .touchUpInside)
        switch end {
        case .none:
            button.isHidden = true
            button.menu = nil
        case .ways(let photos, let files):
            button.isHidden = false
            button.showsMenuAsPrimaryAction = true
            button.configuration?.image = UIImage(systemName: "ellipsis")
            button.menu = UIMenu(children: [
                UIAction(title: String(localized: "Save to Photos"), image: UIImage(systemName: "photo.on.rectangle")) {
                    _ in photos()
                },
                UIAction(title: String(localized: "Save to Files"), image: UIImage(systemName: "square.and.arrow.down")) {
                    _ in files()
                },
            ])
        case .dismiss(let dismiss):
            button.isHidden = false
            button.showsMenuAsPrimaryAction = false
            button.menu = nil
            button.configuration?.image = UIImage(
                systemName: "xmark", withConfiguration: UIImage.SymbolConfiguration(textStyle: .footnote))
            button.addAction(UIAction(identifier: Self.dismissal) { _ in dismiss() }, for: .touchUpInside)
        }
        setNeedsLayout()
    }

    private static let dismissal = UIAction.Identifier("app.monoplan.dismissUpload")

    override func layoutSubviews() {
        super.layoutSubviews()
        let height = bounds.height
        icon.frame = CGRect(x: 0, y: 0, width: Self.iconWidth, height: height)
        button.frame = CGRect(x: bounds.maxX - Self.buttonWidth, y: 0, width: Self.buttonWidth, height: height)
        let left = Self.iconWidth + Self.gap
        let right = button.isHidden ? bounds.maxX : button.frame.minX - 4
        // The name keeps at least half; a long reason wraps, then is cut.
        let most = max(0, right - left)
        let metaWidth = min(
            ceil(((meta.text ?? "") as NSString).size(withAttributes: [.font: meta.font as Any]).width), most / 2)
        meta.frame = CGRect(x: right - metaWidth, y: 0, width: metaWidth, height: height)
        let room = max(0, most - metaWidth - (metaWidth > 0 ? 8 : 0))
        name.frame = CGRect(x: left, y: 0, width: min(ceil(name.intrinsicContentSize.width), room), height: height)
    }

    /// The glyph and the name, where a tap saves the file.
    func opens(at point: CGPoint) -> Bool {
        layoutIfNeeded()
        return opens && CGRect(x: 0, y: 0, width: name.frame.maxX, height: bounds.height).contains(point)
    }

    func hasButton(at point: CGPoint) -> Bool {
        !button.isHidden && button.frame.contains(point)
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        hasButton(at: point) ? super.hitTest(point, with: event) : nil
    }
}
