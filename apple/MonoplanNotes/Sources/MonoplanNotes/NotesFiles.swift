// Files in the notes (spec/notes-plan.md §5), for both apps' editors:
// what the field asks of the app about them, what is known of the files
// its lines name, what a file's row says, and the uploads on their way
// to a line. Drawing the rows is the app's.
//
// A file's line is written only once the upload is done and the doc has
// the file. Until then its row is the field's own, under the line it was
// asked for on, and is no part of the text.
//
// The strings are looked up in the app's own catalog.

import Foundation
import MonoplanCore

#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// The files side of the notes field.
public struct NotesFiles {
    /// Save one; what comes back is a word for its row to say for a
    /// moment, if there is one.
    public typealias Save = (ItemFile, @escaping (Result<String?, Error>) -> Void) -> Void

    /// The files the item's notes name that the workspace still has
    /// (`ItemInfo.files`): a file is the workspace's, not an item's.
    public let own: [ItemFile]
    /// There is an account to hold a file.
    public let canAttach: Bool
    /// A file by its id, whichever item of the workspace owns it.
    public let find: (String, @escaping (Result<ItemFile?, Error>) -> Void) -> Void
    /// Upload one and attach it to the item: what a line names it by.
    /// With a size it is a picture that is drawn, and its line an
    /// image's.
    public let attach: (URL, NotesImageSize?, @escaping (Result<NotesFileRef, Error>) -> Void) -> Void
    /// An upload failed, and the field it was put in is gone.
    public let attachFailed: (Error) -> Void
    /// Save one where its kind goes.
    public let open: Save
    /// Save one to a place that is picked, where that is another way.
    public let saveAs: Save?
    /// The bytes of a picture to be drawn (`Engine.fetchImage`); nil
    /// for a file that is not one. With none, no picture is drawn.
    public let image: ((ItemFile, @escaping (Result<Data?, Error>) -> Void) -> Void)?
    /// Delete one for good (`Engine.removeFile`): the bytes go and no
    /// undo brings them back, so the field asks first. With none, the
    /// field offers no delete.
    public let remove: ((ItemFile) -> Void)?
    /// An error as the person is told of it.
    public let says: (Error) -> String

    public init(
        own: [ItemFile], canAttach: Bool,
        find: @escaping (String, @escaping (Result<ItemFile?, Error>) -> Void) -> Void,
        attach: @escaping (URL, NotesImageSize?, @escaping (Result<NotesFileRef, Error>) -> Void) -> Void,
        attachFailed: @escaping (Error) -> Void,
        open: @escaping Save, saveAs: Save? = nil,
        image: ((ItemFile, @escaping (Result<Data?, Error>) -> Void) -> Void)? = nil,
        remove: ((ItemFile) -> Void)? = nil,
        says: @escaping (Error) -> String
    ) {
        self.own = own
        self.canAttach = canAttach
        self.find = find
        self.attach = attach
        self.attachFailed = attachFailed
        self.open = open
        self.saveAs = saveAs
        self.image = image
        self.remove = remove
        self.says = says
    }
}

/// What a file's row says: its name, and at the trailing edge its size,
/// or what is happening to it or the matter with it.
public struct NotesRowLook: Equatable {
    public let name: String
    public let meta: String
    public var failed = false
    /// The doc has the file: it can be saved (by a tap on iOS, from the
    /// card's "…" menu on the Mac).
    public var opens = false
    /// A cross at the trailing edge.
    public var dismisses = false

    public init(name: String, meta: String, failed: Bool = false, opens: Bool = false, dismisses: Bool = false) {
        self.name = name
        self.meta = meta
        self.failed = failed
        self.opens = opens
        self.dismisses = dismisses
    }

    public init(_ upload: NotesUpload) {
        self.init(name: upload.url.lastPathComponent, meta: upload.error ?? String(localized: "Uploading…"),
                  failed: upload.error != nil, dismisses: upload.error != nil)
    }
}

/// What is known of the files the notes name.
public final class NotesFileBook {
    public var host: NotesFiles {
        didSet { if host.own != oldValue.own { askAgain() } }
    }
    /// A row is to be drawn again.
    public var changed: () -> Void = {}
    /// A file is drawn as a picture now, or as a card after all, or
    /// its picture has another size: its line has another height.
    public var relaid: () -> Void = {}

    /// Files owned by other items, as last looked up; nil for none.
    private var others: [String: ItemFile?] = [:]
    private var asked: Set<String> = []
    private var round = 0
    private var fetching: Set<String> = []
    private var refused: [String: String] = [:]
    private var told: [String: String] = [:]
    /// Pictures being fetched, and the files that are drawn as cards
    /// after all: bytes that are no picture, or none to be had.
    private var drawing: Set<String> = []
    private var undrawn: Set<String> = []

    public init(host: NotesFiles) { self.host = host }

    /// The item's files or the notes changed: another item's file may
    /// have too. What was known is shown meanwhile.
    public func askAgain() {
        round += 1
        asked = []
        changed()
    }

    /// The picture a line written as an image is drawn as; nil for one
    /// drawn as a card: its file is not known or not the doc's, its
    /// bytes are no picture or are not to be had (offline, and not in
    /// the device's cache), or they are on their way and the entry has
    /// no size to hold its room by.
    public func picture(_ ref: NotesFileRef) -> NotesPicture? {
        guard ref.image, let load = host.image, case .some(.some(let file)) = known(ref.id) else { return nil }
        if let image = NotesImages.held(ref.id) {
            return NotesPicture(pixels: CGSize(width: image.width, height: image.height), image: image)
        }
        guard !undrawn.contains(ref.id) else { return nil }
        if drawing.insert(ref.id).inserted {
            let id = ref.id
            load(file) { [weak self] result in
                // Decoded off the main thread: a large one takes a while.
                DispatchQueue.global(qos: .userInitiated).async {
                    let image = (try? result.get()).flatMap { $0 }.flatMap(NotesImages.decode)
                    DispatchQueue.main.async {
                        if let image { NotesImages.hold(image, as: id) }
                        guard let self else { return }
                        self.drawing.remove(id)
                        if image == nil { self.undrawn.insert(id) }
                        self.relaid()
                    }
                }
            }
        }
        guard let width = file.width, let height = file.height, width > 0, height > 0 else { return nil }
        return NotesPicture(pixels: CGSize(width: Int(width), height: Int(height)), image: nil)
    }

    /// Whether the file is drawn as a picture.
    public func isPicture(_ ref: NotesFileRef) -> Bool { picture(ref) != nil }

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
                self.relaid()
            }
        }
        return others[id]
    }

    public func row(_ ref: NotesFileRef) -> NotesRowLook {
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
        return NotesRowLook(name: file.name, meta: told[ref.id] ?? AttachmentFiles.sizeText(file.size), opens: true)
    }

    /// The file a line names, when the doc is known to have it.
    public func file(_ id: String) -> ItemFile? {
        guard case .some(.some(let file)) = known(id) else { return nil }
        return file
    }

    /// Save it; `asking` where to, if there are two ways.
    public func open(_ id: String, asking: Bool = false) {
        guard case .some(.some(let file)) = known(id), fetching.insert(id).inserted else { return }
        refused[id] = nil
        told[id] = nil
        changed()
        let save = asking ? host.saveAs ?? host.open : host.open
        let says = host.says
        save(file) { [weak self] result in
            guard let self else { return }
            self.fetching.remove(id)
            switch result {
            case .success(let word):
                self.told[id] = word
                if word != nil {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                        self?.told[id] = nil
                        self?.changed()
                    }
                }
            case .failure(let error): self.refused[id] = says(error)
            }
            self.changed()
        }
    }
}

/// An upload on its way to a line, or one that failed.
public struct NotesUpload: Identifiable {
    public let id = UUID()
    /// Files put in together, which land in order, one under the other.
    let batch: UUID
    public let url: URL
    /// Where the caret was; the row is under this place's line.
    public fileprivate(set) var at: Int
    /// Why it failed; the row then stays until dismissed.
    public fileprivate(set) var error: String?
}

/// The field the uploads are put in.
public protocol NotesUploadsField: AnyObject {
    /// Nil once the view is gone.
    var uploadsText: NSString? { get }
    var uploadsSelection: NSRange { get }
    /// Text is being composed: nothing may be put in under it.
    var isComposing: Bool { get }
    /// Rows came or went: the space for them is another.
    func uploadsChanged()
    /// Put in the line of a file that is done; with no `selecting` the
    /// caret goes on after it.
    func land(_ edit: NotesEdit, selecting: NSRange?)
    /// It is in, and is to be written now.
    func landed()
}

public final class NotesUploads {
    public private(set) var all: [NotesUpload] = []
    public weak var field: NotesUploadsField?
    /// Files done while an input method was composing: put in after.
    private var landings: [() -> Void] = []

    public init() {}

    /// Upload `urls`, one after the other, so that they land in the
    /// order they came in, under the line `place` is on. `shrink`:
    /// pasted, dropped or picked from the photo library, so a large
    /// picture goes up smaller (`NotesImages.prepare`).
    public func add(_ urls: [URL], at place: Int, shrink: Bool, to host: NotesFiles) {
        guard !urls.isEmpty else { return }
        let batch = UUID()
        let added = urls.map { NotesUpload(batch: batch, url: $0, at: place) }
        all += added
        field?.uploadsChanged()
        // The item's own, whichever is shown by the time it is done.
        upload(added[...], shrink: shrink, to: host)
    }

    private func upload(_ waiting: ArraySlice<NotesUpload>, shrink: Bool, to host: NotesFiles) {
        guard let next = waiting.first else { return }
        // Held until done: the rest go up though the item is left.
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            // The picker's grant on a file outside the sandbox.
            let scoped = next.url.startAccessingSecurityScopedResource()
            let sent = NotesImages.prepare(next.url, shrink: shrink)
            if scoped { next.url.stopAccessingSecurityScopedResource() }
            DispatchQueue.main.async { [self] in
                host.attach(sent.url, sent.size) { [self] result in
                    AttachmentFiles.discard(next.url)
                    if sent.made { AttachmentFiles.discard(sent.url) }
                    done(next, result, host)
                    upload(waiting.dropFirst(), shrink: shrink, to: host)
                }
            }
        }
    }

    private func done(_ next: NotesUpload, _ result: Result<NotesFileRef, Error>, _ host: NotesFiles) {
        switch result {
        case .success(let file):
            if field?.isComposing == true {
                landings.append { [weak self] in self?.land(next.id, file) }
            } else {
                land(next.id, file)
            }
        case .failure(let error):
            if field?.uploadsText != nil, let i = all.firstIndex(where: { $0.id == next.id }) {
                all[i].error = host.says(error)
                field?.uploadsChanged()
            } else {
                host.attachFailed(error)
            }
        }
    }

    /// The line of an upload that is done, under the one it was asked
    /// for on, which may have been typed on since and is never split. A
    /// caret still where it was then goes on after the file. With the
    /// field gone by now, the file is among those under the notes of the
    /// item it was for.
    private func land(_ id: UUID, _ file: NotesFileRef) {
        guard let field, let text = field.uploadsText, let i = all.firstIndex(where: { $0.id == id }) else { return }
        let upload = all.remove(at: i)
        let end = NSMaxRange(NotesRules.lineRange(text, at: upload.at))
        if let edit = NotesRules.run(.file(file: file), text, NSRange(location: end, length: 0)) {
            let selection = field.uploadsSelection, length = (edit.text as NSString).length
            let start = Self.moved(selection.location, from: edit.range, to: length)
            let stop = Self.moved(NSMaxRange(selection), from: edit.range, to: length)
            let follows = selection == NSRange(location: upload.at, length: 0)
            field.land(edit, selecting: follows ? nil : NSRange(location: start, length: stop - start))
            for j in all.indices where all[j].batch == upload.batch { all[j].at = edit.selection.location }
        }
        field.uploadsChanged()
        field.landed()
    }

    /// Nothing may be being composed any more.
    public func landWaiting() {
        guard !landings.isEmpty else { return }
        // Not inside the change that brought us here.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.field?.isComposing != true else { return }
            let waiting = self.landings
            self.landings = []
            waiting.forEach { $0() }
        }
    }

    public func dismiss(_ id: UUID) {
        all.removeAll { $0.id == id }
        field?.uploadsChanged()
    }

    // MARK: Where they are

    /// The text's `range` was `delta` shorter before an edit.
    public func edited(_ range: NSRange, changeInLength delta: Int) {
        let old = NSRange(location: range.location, length: range.length - delta)
        for i in all.indices { all[i].at = Self.moved(all[i].at, from: old, to: range.length) }
    }

    /// Put another text in with `change`, each place carried by `place`.
    public func carry(_ place: (Int) -> Int, over change: () -> Void) {
        let places = all.map { place($0.at) }
        change()
        for (i, at) in places.enumerated() { all[i].at = at }
    }

    /// Where a place is after `range` became `length` characters; one at
    /// its start stays.
    public static func moved(_ at: Int, from range: NSRange, to length: Int) -> Int {
        if at <= range.location { return at }
        return at >= NSMaxRange(range) ? at + length - range.length : range.location
    }

    /// How many are under the last line, for which the field is made
    /// taller; under any other the line has the space after it.
    public func countAtEnd(of text: NSString) -> Int {
        all.filter { NSMaxRange(NotesRules.lineRange(text, at: $0.at)) == text.length }.count
    }

    /// The uploads, by the line they are under.
    public func rows(in text: NSString) -> [(line: NSRange, uploads: [NotesUpload])] {
        guard !all.isEmpty else { return [] }
        let lines = Dictionary(grouping: all) { NotesRules.lineRange(text, at: $0.at) }
        return lines.sorted { $0.key.location < $1.key.location }.map { ($0.key, $0.value) }
    }

    /// Leave space for the rows under their lines, the look laid.
    public func makeRoom(in storage: NSTextStorage, rowHeight: CGFloat) {
        for (line, uploads) in rows(in: storage.string as NSString) where NSMaxRange(line) < storage.length {
            let paragraph = NSRange(location: line.location, length: line.length + 1)
            let now = storage.attribute(.paragraphStyle, at: line.location, effectiveRange: nil) as? NSParagraphStyle
            let style = (now?.mutableCopy() as? NSMutableParagraphStyle) ?? NSMutableParagraphStyle()
            style.paragraphSpacing = CGFloat(uploads.count) * rowHeight
            storage.addAttribute(.paragraphStyle, value: style, range: paragraph)
        }
    }
}
