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

/// A file's row, or an upload's, in the notes: a shaded card the width
/// of the line, the glyph and then the name over the rest (the size, or
/// what is happening to the file), outlined when it is selected. It
/// lies over the text view. The card of a file the doc has takes its
/// own touches: a tap selects it (`tapped`), and a press held on it
/// lifts it and opens its menu, which saves it (a picture or a film to
/// Photos or to Files) and deletes it. No "…" stands for the menu. Any
/// other card lets its touches through to the text, but for the cross
/// of a failed upload.
///
/// A file drawn as a picture (spec/notes-plan.md §5 "Images") is the
/// same view with the picture in place of the card: at its own size,
/// the line's width at most, shaded until its bytes are here.
final class NotesFileRowView: UIView, UIContextMenuInteractionDelegate {
    enum End {
        case none
        /// The menu of a file the doc has, made when it is held.
        case menu(() -> UIMenu)
        case dismiss(() -> Void)
    }

    private let card = UIView()
    /// The picture, in the card: the card's outline is drawn over it.
    private let drawn = UIImageView()
    private var picture: NotesPicture?
    private let icon = UIImageView()
    private let name = UILabel()
    private let meta = UILabel()
    private let button = UIButton(configuration: .plain())
    private var shown: Shown?
    private var menu: (() -> UIMenu)?
    /// The card was tapped: it is to be selected.
    var tapped: () -> Void = {}

    /// The caret is on the card's line, or a selection takes it in.
    var isSelected = false {
        didSet {
            guard isSelected != oldValue else { return }
            card.layer.borderWidth = isSelected ? 1.5 : 0
        }
    }

    private struct Shown: Equatable {
        let look: NotesRowLook
        let id: String
        let size: UIContentSizeCategory
        /// The picture's size, and whether its bytes are here.
        var pixels: CGSize?
        var isDrawn = false
    }

    private static let iconWidth: CGFloat = 28
    private static let gap: CGFloat = 10
    private static let buttonWidth: CGFloat = 32
    private static let radius: CGFloat = 10
    /// The card is a little short of the row, so that cards one after
    /// another stay apart.
    private static let cardGap: CGFloat = 2
    private static let lead: CGFloat = 10
    private static let trail: CGFloat = 8

    override init(frame: CGRect) {
        super.init(frame: frame)
        card.backgroundColor = .tertiarySystemFill
        card.layer.cornerRadius = Self.radius
        card.layer.cornerCurve = .continuous
        card.layer.borderColor = tintColor.cgColor
        card.isUserInteractionEnabled = false
        card.clipsToBounds = true
        drawn.contentMode = .scaleToFill
        drawn.isHidden = true
        card.addSubview(drawn)
        // One glyph whatever the file's kind: the lists' file.
        icon.image = UIImage(named: "ListIcon-file")?.withRenderingMode(.alwaysTemplate)
        icon.contentMode = .scaleAspectFit
        icon.tintColor = .secondaryLabel
        name.lineBreakMode = .byTruncatingMiddle
        meta.lineBreakMode = .byTruncatingTail
        button.configuration?.baseForegroundColor = .secondaryLabel
        button.configuration?.contentInsets = .zero
        for each in [card, icon, name, meta, button] { addSubview(each) }
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(wasTapped)))
        addInteraction(UIContextMenuInteraction(delegate: self))
    }

    @objc private func wasTapped() { tapped() }

    override func tintColorDidChange() {
        super.tintColorDidChange()
        card.layer.borderColor = tintColor.cgColor
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not from a nib") }

    /// `id` is the file's or the upload's. Left alone when it shows
    /// this already.
    func show(_ look: NotesRowLook, id: String, end: End, picture: NotesPicture? = nil) {
        if case .menu(let make) = end { menu = make } else { menu = nil }
        let next = Shown(look: look, id: id, size: traitCollection.preferredContentSizeCategory,
                         pixels: picture?.pixels, isDrawn: picture?.image != nil)
        guard next != shown else { return }
        shown = next
        self.picture = picture
        drawn.image = picture?.image.map { UIImage(cgImage: $0) }
        drawn.isHidden = picture == nil
        for each in [icon, name, meta] { each.isHidden = picture != nil }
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
        case .none, .menu:
            button.isHidden = true
        case .dismiss(let dismiss):
            button.isHidden = false
            button.configuration?.image = UIImage(
                systemName: "xmark", withConfiguration: UIImage.SymbolConfiguration(textStyle: .footnote))
            button.addAction(UIAction(identifier: Self.dismissal) { _ in dismiss() }, for: .touchUpInside)
        }
        setNeedsLayout()
    }

    private static let dismissal = UIAction.Identifier("app.monoplan.dismissUpload")

    override func layoutSubviews() {
        super.layoutSubviews()
        if let picture {
            card.frame = NotesImages.rect(picture, in: bounds)
            drawn.frame = card.bounds
            return
        }
        let box = bounds.insetBy(dx: 0, dy: Self.cardGap)
        card.frame = box
        let side: CGFloat = 22
        icon.frame = CGRect(x: box.minX + Self.lead + (Self.iconWidth - side) / 2, y: box.midY - side / 2,
                            width: side, height: side)
        button.frame = CGRect(x: box.maxX - Self.trail - Self.buttonWidth, y: box.minY,
                              width: Self.buttonWidth, height: box.height)
        let left = box.minX + Self.lead + Self.iconWidth + Self.gap
        let right = button.isHidden ? box.maxX - Self.trail - 4 : button.frame.minX - 4
        let width = max(0, right - left)
        // The name over the rest; a long reason wraps, then is cut.
        let nameHeight = ceil(name.font.lineHeight)
        let metaHeight = min(ceil(meta.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height),
                             max(0, box.height - nameHeight - 6))
        let top = box.midY - (nameHeight + 2 + metaHeight) / 2
        name.frame = CGRect(x: left, y: top, width: width, height: nameHeight)
        meta.frame = CGRect(x: left, y: top + nameHeight + 2, width: width, height: metaHeight)
    }

    func hasButton(at point: CGPoint) -> Bool {
        !button.isHidden && button.frame.contains(point)
    }

    /// The card of a file the doc has is at `point`: a tap there
    /// selects it and a hold opens its menu, and neither is the text's.
    func hasMenu(at point: CGPoint) -> Bool {
        guard menu != nil else { return false }
        layoutIfNeeded()
        return card.frame.contains(point)
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        if hasButton(at: point) { return super.hitTest(point, with: event) }
        return hasMenu(at: point) ? self : nil
    }

    // MARK: The menu

    func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction, configurationForMenuAtLocation location: CGPoint
    ) -> UIContextMenuConfiguration? {
        guard hasMenu(at: location), let menu else { return nil }
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { _ in menu() }
    }

    /// What lifts is the card or the picture, not the row's margins.
    private func lifted() -> UITargetedPreview {
        let shape = UIPreviewParameters()
        shape.visiblePath = UIBezierPath(roundedRect: card.frame, cornerRadius: Self.radius)
        return UITargetedPreview(view: self, parameters: shape)
    }

    func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction, previewForHighlightingMenuWithConfiguration configuration: UIContextMenuConfiguration
    ) -> UITargetedPreview? { lifted() }

    func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction, previewForDismissingMenuWithConfiguration configuration: UIContextMenuConfiguration
    ) -> UITargetedPreview? { window == nil ? nil : lifted() }
}
