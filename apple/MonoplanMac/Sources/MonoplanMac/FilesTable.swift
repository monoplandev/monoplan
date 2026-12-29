// The Files page's table (spec/attachments.md "Files page"; the web's
// `FilesView.tsx`): every attachment of every open workspace as one
// flat table, newest attached first until a column's name is clicked
// (`FileSort`; another click turns it round), under its column names: the
// file's name, its workspace (the column is there only while more than
// one is open), the day it was attached and its size. A row is
// as tall as an item's.
//
// An AppKit table, as the Calendar's is: it has the columns, their
// header and the keys. A click selects a row (one at a time; ↑ / ↓
// move it, a click on blank space drops it, and so does Escape, which
// the window's split view takes), and the side panel then shows the
// file (`FilePanel.swift`). Return saves the file
// into Downloads and shows it in the Finder: it is never opened here
// as what its type claims to be. A right-click selects the row and
// offers Download, Rename and Delete, the last two done by the owner
// (the panel's name field, a confirmation); Delete asks for the last as
// well (the split view's `deleteKey`). The files the toolbar's button is
// uploading (`FileUpload`) head the table until the doc has them; they
// are not selected, and one that failed has a cross. The
// toolbar's filter (`FilesFilter.swift`) is the owner's: the rows come
// narrowed, and are put in order here.
//
// A row can be dragged out to the Finder, or to any app that takes a
// promised file (`FilePromise`): the bytes are not on this Mac, so they
// are fetched once it is let go, to where it was let go. A copy, and
// never a drop inside the app.

import AppKit
import MonoplanCore
import SwiftUI
import UniformTypeIdentifiers

/// A file on its way into a workspace from the Files page, or one that
/// did not make it: a row until the doc has the file, or until it is
/// dismissed.
struct FileUpload: Identifiable, Equatable {
    let id = UUID()
    let url: URL
    let docId: String
    let size: UInt64
    /// Why it failed.
    var error: String?
    /// Its id in the doc, once it is there: the row goes when the
    /// file's own is read.
    var fileId: String?

    var name: String { url.lastPathComponent }
}

struct FilesTable: NSViewRepresentable {
    let rows: [FileEntry]
    /// The page's uploads, above the files.
    var uploads: [FileUpload] = []
    /// The order the files are shown in; the uploads stay on top.
    var sort: FileSort = .newest
    /// The selected file's id, if one is.
    let selected: String?
    /// The files being fetched: their rows spin.
    let saving: Set<String>
    /// Why the last fetch of a file failed, by file id: said in place
    /// of its size.
    let failures: [String: String]
    /// The workspace column: with one workspace it would say nothing.
    let showsWorkspace: Bool
    /// A workspace's name, by its doc.
    let workspaceName: (String?) -> String
    /// A row was picked; nil for a click on no row.
    let select: (FileEntry?) -> Void
    let save: (FileEntry) -> Void
    /// A row was dropped outside the app: fetch its file to this place,
    /// and say how it went.
    var deliver: (FileEntry, URL, @escaping (Error?) -> Void) -> Void = { _, _, done in done(nil) }
    let rename: (FileEntry) -> Void
    let delete: (FileEntry) -> Void
    /// A column's name was clicked: the order it asks for.
    var resort: (FileSort) -> Void = { _ in }
    /// The cross of a failed upload.
    var dismiss: (FileUpload) -> Void = { _ in }

    static let rowHeight: CGFloat = 32
    /// How tall AppKit makes the column names' header: what is laid over
    /// the table's rows starts below it.
    static let headerHeight: CGFloat = NSTableView().headerView?.frame.height ?? 28
    /// The corners of a row's selection, and of a dragged file's.
    static let rowRadius: CGFloat = 6

    enum Column: String, CaseIterable {
        case name, workspace, added, size

        var identifier: NSUserInterfaceItemIdentifier { NSUserInterfaceItemIdentifier("files-\(rawValue)") }

        var title: String {
            switch self {
            case .name: return String(localized: "Name")
            case .workspace: return String(localized: "Workspace")
            case .added: return String(localized: "Added")
            case .size: return String(localized: "Size")
            }
        }

        var sortKey: FileSort.Key {
            switch self {
            case .name: return .name
            case .workspace: return .workspace
            case .added: return .added
            case .size: return .size
            }
        }

        var width: CGFloat {
            switch self {
            case .name: return 240
            case .workspace: return 140
            case .added: return 110
            case .size: return 90
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let coordinator = context.coordinator
        let table = coordinator.table
        table.style = .inset
        for column in Column.allCases {
            let made = NSTableColumn(identifier: column.identifier)
            made.title = column.title
            made.width = column.width
            made.minWidth = column == .name ? 120 : 60
            made.resizingMask = column == .name ? [.autoresizingMask, .userResizingMask] : .userResizingMask
            made.sortDescriptorPrototype = FileSort(column.sortKey).descriptor
            if column == .size { made.headerCell.alignment = .right }
            table.addTableColumn(made)
        }
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        table.allowsColumnReordering = false
        table.allowsColumnSelection = false
        table.backgroundColor = .clear
        table.usesAutomaticRowHeights = false
        table.rowHeight = Self.rowHeight
        table.intercellSpacing = NSSize(width: table.intercellSpacing.width, height: 0)
        table.allowsEmptySelection = true
        table.allowsMultipleSelection = false
        // A typed letter is no selection: the window's own keys (Search's
        // slash, the brackets) are not letters to jump by either.
        table.allowsTypeSelect = false
        table.dataSource = coordinator
        table.delegate = coordinator
        table.rowMenu = { [weak coordinator] in coordinator?.menu(forRow: $0) }
        table.dragItem = { [weak coordinator] in coordinator?.dragItem(row: $0, pressed: $1) }
        table.returned = { [weak coordinator] in coordinator?.saveSelected() ?? false }
        table.setAccessibilityLabel(String(localized: "Files"))

        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        coordinator.show()
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.show()
    }

    /// A table that asks for the menu of the row under a right-click,
    /// and gives Return to its owner.
    final class Table: NSTableView {
        var rowMenu: ((Int) -> NSMenu?)?
        /// Return was pressed; true when it was taken.
        var returned: (() -> Bool)?
        /// What a drag of this row, pressed at this point of the table,
        /// carries; nil for a row that does not drag.
        var dragItem: ((Int, NSPoint) -> NSDraggingItem?)?
        /// Start the drag; a test listens here instead.
        lazy var beginDrag: (NSDraggingItem, NSEvent) -> Void = { [unowned self] item, event in
            beginDraggingSession(with: [item], event: event, source: outward)
        }
        private let outward = Outward()
        /// How far a press moves before it is a drag.
        private static let slop: CGFloat = 4

        /// A press on a file's row is followed here, not by AppKit's
        /// table, which starts a drag from some parts of a row only: it
        /// picks the row at once, as the Finder's does, and moved, it
        /// drags from anywhere on it.
        override func mouseDown(with event: NSEvent) {
            let start = convert(event.locationInWindow, from: nil)
            let row = row(at: start)
            let plain = event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty
            guard plain, row >= 0, let window, let item = dragItem?(row, start) else {
                super.mouseDown(with: event)
                return
            }
            window.makeFirstResponder(self)
            selectRowIndexes([row], byExtendingSelection: false)
            while let next = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
                if next.type == .leftMouseUp { return }
                let now = convert(next.locationInWindow, from: nil)
                if hypot(now.x - start.x, now.y - start.y) >= Self.slop {
                    beginDrag(item, event)
                    return
                }
            }
        }

        /// A file goes out as a copy, and nowhere inside the app.
        private final class Outward: NSObject, NSDraggingSource {
            func draggingSession(
                _ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext
            ) -> NSDragOperation {
                context == .outsideApplication ? .copy : []
            }
        }

        override func menu(for event: NSEvent) -> NSMenu? {
            let row = row(at: convert(event.locationInWindow, from: nil))
            return row >= 0 ? rowMenu?(row) : nil
        }

        override func keyDown(with event: NSEvent) {
            let plain = event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty
            if plain, event.keyCode == 36 || event.keyCode == 76, returned?() == true { return }
            super.keyDown(with: event)
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        var parent: FilesTable
        let table = Table()
        /// What the table last drew, to tell a change from a redraw.
        private var shown: Shown?
        /// The files as the owner has them, and the order they were
        /// put in for `shown`: sorted again only when either changes.
        private var source: Source?
        private var sorted: [FileEntry] = []
        /// The selection or the order is being set to the owner's: not
        /// a pick.
        private var syncing = false

        private struct Source: Equatable {
            var rows: [FileEntry]
            var names: [String]
            var sort: FileSort
        }

        private struct Shown: Equatable {
            var uploads: [FileUpload]
            var rows: [FileEntry]
            /// Of the uploads, then of the files: by table row.
            var names: [String]
            var showsWorkspace: Bool
            var saving: Set<String>
            var failures: [String: String]
        }

        init(_ parent: FilesTable) {
            self.parent = parent
        }

        /// The rows as the owner has them, and its selection.
        func show() {
            let source = Source(
                rows: parent.rows, names: parent.rows.map { parent.workspaceName($0.docId) }, sort: parent.sort)
            if source != self.source {
                self.source = source
                sorted = source.sort.sorted(source.rows, workspaceName: parent.workspaceName)
            }
            show(parent.sort)
            let rows = sorted
            let next = Shown(
                uploads: parent.uploads, rows: rows,
                names: (parent.uploads.map(\.docId) + rows.map(\.docId)).map(parent.workspaceName),
                showsWorkspace: parent.showsWorkspace, saving: parent.saving, failures: parent.failures)
            if next != shown {
                shown = next
                table.tableColumn(withIdentifier: Column.workspace.identifier)?.isHidden = !next.showsWorkspace
                syncing = true
                table.reloadData()
                syncing = false
                table.sizeLastColumnToFit()
            }
            let wanted = parent.selected.flatMap { id in rows.firstIndex { $0.file.id == id } }
                .map { $0 + parent.uploads.count }
            guard table.selectedRow != (wanted ?? -1) else { return }
            syncing = true
            if let wanted {
                table.selectRowIndexes([wanted], byExtendingSelection: false)
                table.scrollRowToVisible(wanted)
            } else {
                table.deselectAll(nil)
            }
            syncing = false
        }

        /// The header's arrow, on the column of the order in effect.
        private func show(_ sort: FileSort) {
            guard table.sortDescriptors.count != 1 || FileSort(table.sortDescriptors[0]) != sort else { return }
            let was = syncing
            syncing = true
            table.sortDescriptors = [sort.descriptor]
            syncing = was
        }

        /// A column's name was clicked. Another column than the one in
        /// effect starts its own way, whatever it was left at.
        func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
            guard !syncing, let picked = tableView.sortDescriptors.first.flatMap(FileSort.init) else { return }
            let next = picked.key == parent.sort.key ? picked : FileSort(picked.key)
            show(next)
            if next != parent.sort { parent.resort(next) }
        }

        /// The file of a table row; nil for an upload's, or none.
        private func entry(_ row: Int) -> FileEntry? {
            guard let shown else { return nil }
            let at = row - shown.uploads.count
            return shown.rows.indices.contains(at) ? shown.rows[at] : nil
        }

        /// An upload is no file yet: nothing to select.
        func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
            entry(row) != nil
        }

        /// A file's row drags as a promise of the file; an upload's
        /// does not drag. Its glyph and name follow the pointer, on the
        /// selection's colour: lifted from where they stand when
        /// pressed there, else (another column, or past a short name)
        /// brought to the pointer, which is then over the glyph.
        fileprivate func dragItem(row: Int, pressed: NSPoint) -> NSDraggingItem? {
            guard let entry = entry(row) else { return nil }
            let deliver = parent.deliver
            let item = NSDraggingItem(
                pasteboardWriter: FilePromise(name: entry.file.name) { deliver(entry, $0, $1) }.provider())
            let image = DragChip.image(name: entry.file.name, on: table.effectiveAppearance)
            let column = table.column(withIdentifier: Column.name.identifier)
            // The glyph leads the name's cell.
            var frame = NSRect(
                x: table.frameOfCell(atColumn: column, row: row).minX - DragChip.pad,
                y: table.rect(ofRow: row).midY - image.size.height / 2,
                width: image.size.width, height: image.size.height)
            if pressed.x < frame.minX || pressed.x > frame.maxX {
                frame.origin.x = pressed.x - DragChip.pad - DragChip.glyph / 2
            }
            item.setDraggingFrame(frame, contents: image)
            return item
        }

        func numberOfRows(in tableView: NSTableView) -> Int {
            shown.map { $0.uploads.count + $0.rows.count } ?? 0
        }

        func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
            let view = tableView.makeView(withIdentifier: RowView.identifier, owner: nil) as? RowView
            return view ?? RowView()
        }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard let shown, let identifier = tableColumn?.identifier,
                  let column = Column.allCases.first(where: { $0.identifier == identifier }) else { return nil }
            let cell = tableView.makeView(withIdentifier: Cell.identifier(column), owner: nil) as? Cell
                ?? Cell(column)
            cell.dismiss = nil
            if shown.uploads.indices.contains(row) {
                show(shown.uploads[row], workspace: shown.names[row], in: cell, column)
                return cell
            }
            guard let entry = entry(row) else { return nil }
            let id = entry.file.id
            switch column {
            case .name:
                cell.show(entry.file.name, ink: .textPrimary)
                cell.spins = shown.saving.contains(id)
                cell.toolTip = entry.file.name
            case .workspace:
                cell.show(shown.names[row], ink: .textSecondary)
            case .added:
                let date = Date(timeIntervalSince1970: Double(entry.file.createdAt) / 1000)
                cell.show(date.formatted(.dateTime.day().month(.abbreviated).year()), ink: .textSecondary)
            case .size:
                if let failure = shown.failures[id] {
                    cell.show(failure, ink: .danger)
                    cell.toolTip = failure
                } else {
                    cell.show(AttachmentFiles.sizeText(entry.file.size), ink: .textSecondary)
                    cell.toolTip = nil
                }
            }
            return cell
        }

        private func show(_ upload: FileUpload, workspace: String, in cell: Cell, _ column: Column) {
            cell.toolTip = nil
            switch column {
            case .name:
                cell.show(upload.name, ink: .textPrimary)
                cell.spins = upload.error == nil
                cell.toolTip = upload.name
                if upload.error != nil { cell.dismiss = { [weak self] in self?.parent.dismiss(upload) } }
            case .workspace:
                cell.show(workspace, ink: .textSecondary)
            case .added:
                cell.show(upload.error == nil ? String(localized: "Uploading…") : "", ink: .textSecondary)
            case .size:
                cell.show(
                    upload.error ?? AttachmentFiles.sizeText(upload.size),
                    ink: upload.error == nil ? .textSecondary : .danger)
                cell.toolTip = upload.error
            }
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !syncing else { return }
            parent.select(entry(table.selectedRow))
        }

        /// Return: the selected file is saved. False with none.
        func saveSelected() -> Bool {
            guard let entry = entry(table.selectedRow) else { return false }
            parent.save(entry)
            return true
        }

        /// The menu acts on the row it is over, which is then the
        /// selection.
        fileprivate func menu(forRow row: Int) -> NSMenu? {
            guard let entry = entry(row) else { return nil }
            if table.selectedRow != row {
                table.selectRowIndexes([row], byExtendingSelection: false)
            }
            let parent = parent
            let menu = NSMenu()
            menu.autoenablesItems = false
            menu.items = [
                ActionItem(String(localized: "Download")) { parent.save(entry) },
                ActionItem(String(localized: "Rename")) { parent.rename(entry) },
                ActionItem(String(localized: "Delete")) { parent.delete(entry) },
            ]
            return menu
        }
    }

    /// A menu line that runs a closure.
    private final class ActionItem: NSMenuItem {
        private let run: () -> Void

        init(_ title: String, run: @escaping () -> Void) {
            self.run = run
            super.init(title: title, action: #selector(fire(_:)), keyEquivalent: "")
            target = self
        }

        @available(*, unavailable)
        required init(coder: NSCoder) { fatalError("not built from a nib") }

        @objc private func fire(_ sender: Any?) { run() }
    }

    /// One cell: a line of text, after the file glyph (or the spinner
    /// while the file is on its way) in the name's column, where a
    /// failed upload has a cross at the end.
    final class Cell: NSTableCellView {
        static func identifier(_ column: Column) -> NSUserInterfaceItemIdentifier {
            NSUserInterfaceItemIdentifier("files-cell-\(column.rawValue)")
        }

        private let label = NSTextField(labelWithString: "")
        private let glyph = NSImageView()
        private let spinner = NSProgressIndicator()
        private let cross = NSButton()

        /// A failed upload's cross, there while this is set.
        var dismiss: (() -> Void)? {
            didSet { cross.isHidden = dismiss == nil }
        }

        @objc private func crossed(_ sender: Any?) { dismiss?() }

        /// The name's glyph gives way to a spinner.
        var spins = false {
            didSet {
                guard spins != oldValue else { return }
                glyph.isHidden = spins
                spinner.isHidden = !spins
                if spins { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
            }
        }

        var text: String { label.stringValue }

        init(_ column: Column) {
            super.init(frame: .zero)
            identifier = Self.identifier(column)
            label.translatesAutoresizingMaskIntoConstraints = false
            label.lineBreakMode = column == .name ? .byTruncatingMiddle : .byTruncatingTail
            label.alignment = column == .size ? .right : .left
            label.font = column == .name
                ? .systemFont(ofSize: NSFont.systemFontSize)
                : .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            addSubview(label)
            textField = label
            var lead = leadingAnchor, trail = trailingAnchor
            if column == .name {
                glyph.translatesAutoresizingMaskIntoConstraints = false
                glyph.image = NavArt.file
                glyph.contentTintColor = .textSecondary
                glyph.imageScaling = .scaleProportionallyUpOrDown
                spinner.translatesAutoresizingMaskIntoConstraints = false
                spinner.style = .spinning
                spinner.controlSize = .small
                spinner.isDisplayedWhenStopped = false
                spinner.isHidden = true
                addSubview(glyph)
                addSubview(spinner)
                NSLayoutConstraint.activate([
                    glyph.leadingAnchor.constraint(equalTo: leadingAnchor),
                    glyph.centerYAnchor.constraint(equalTo: centerYAnchor),
                    glyph.widthAnchor.constraint(equalToConstant: 16),
                    glyph.heightAnchor.constraint(equalToConstant: 16),
                    spinner.centerXAnchor.constraint(equalTo: glyph.centerXAnchor),
                    spinner.centerYAnchor.constraint(equalTo: glyph.centerYAnchor),
                ])
                lead = glyph.trailingAnchor
                let title = String(localized: "Dismiss")
                cross.translatesAutoresizingMaskIntoConstraints = false
                cross.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: title)
                cross.toolTip = title
                cross.isBordered = false
                cross.contentTintColor = .textSecondary
                cross.target = self
                cross.action = #selector(crossed(_:))
                cross.isHidden = true
                addSubview(cross)
                NSLayoutConstraint.activate([
                    cross.trailingAnchor.constraint(equalTo: trailingAnchor),
                    cross.centerYAnchor.constraint(equalTo: centerYAnchor),
                    cross.widthAnchor.constraint(equalToConstant: 20),
                    cross.heightAnchor.constraint(equalToConstant: 20),
                ])
                trail = cross.leadingAnchor
            }
            NSLayoutConstraint.activate([
                label.leadingAnchor.constraint(equalTo: lead, constant: column == .name ? 8 : 0),
                label.trailingAnchor.constraint(equalTo: trail),
                label.centerYAnchor.constraint(equalTo: centerYAnchor),
            ])
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("not built from a nib") }

        func show(_ text: String, ink: NSColor) {
            label.stringValue = text
            label.textColor = ink
        }
    }

    /// The selected row's ground: the lists' soft fill, not the accent
    /// colour (`AgendaTable.RowView`), a pale blue while the table has
    /// the keys and the dormant one otherwise.
    private final class RowView: NSTableRowView, TintedView {
        static let identifier = NSUserInterfaceItemIdentifier("FilesRowView")
        static let inset: CGFloat = 10
        static let radius = FilesTable.rowRadius

        init() {
            super.init(frame: .zero)
            identifier = Self.identifier
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("not built from a nib") }

        /// What the table says of the row's emphasis: it has the keys.
        private var live = false

        override var isEmphasized: Bool {
            get { false }
            set {
                guard newValue != live else { return }
                live = newValue
                needsDisplay = true
            }
        }

        /// The row's content takes the inks that read on the blue
        /// while the row is selected.
        override var isSelected: Bool {
            didSet { syncAppearance() }
        }

        /// A row made for a selected file is selected before it is in
        /// the table, which is what says light or dark.
        override func viewDidMoveToSuperview() {
            super.viewDidMoveToSuperview()
            syncAppearance()
        }

        func tintChanged() { syncAppearance() }

        private func syncAppearance() {
            let wanted = superview.flatMap {
                isSelected ? NSAppearance.onSelection(dark: $0.effectiveAppearance.isDark) : nil
            }
            if appearance != wanted { appearance = wanted }
        }

        override func drawSelection(in dirtyRect: NSRect) {
            (live ? NSColor.selection : NSColor.selectionDormant).setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: Self.inset, dy: 0), xRadius: Self.radius, yRadius: Self.radius).fill()
        }
    }
}

/// The picture of a file being dragged: its glyph and name, in the inks
/// of a selected row, on the selection's colour.
private enum DragChip {
    static let pad: CGFloat = 8
    static let glyph: CGFloat = 16
    private static let gap: CGFloat = 8
    private static let height: CGFloat = 28
    private static let maxText: CGFloat = 260

    static func image(name: String, on ground: NSAppearance) -> NSImage {
        let appearance = NSAppearance.onSelection(dark: ground.isDark) ?? ground
        let line = NSMutableParagraphStyle()
        line.lineBreakMode = .byTruncatingMiddle
        let font = NSFont.systemFont(ofSize: NSFont.systemFontSize)
        let measured = (name as NSString).size(withAttributes: [.font: font])
        let text = NSSize(width: min(ceil(measured.width) + 1, maxText), height: ceil(measured.height))
        let lead = pad + glyph + gap
        let size = NSSize(width: lead + text.width + pad, height: height)
        return NSImage(size: size, flipped: false) { rect in
            appearance.performAsCurrentDrawingAppearance {
                NSColor.selection.setFill()
                NSBezierPath(roundedRect: rect, xRadius: FilesTable.rowRadius, yRadius: FilesTable.rowRadius).fill()
                tinted.draw(in: NSRect(x: pad, y: (height - glyph) / 2, width: glyph, height: glyph))
                (name as NSString).draw(
                    in: NSRect(x: lead, y: (height - text.height) / 2, width: text.width, height: text.height),
                    withAttributes: [.font: font, .foregroundColor: NSColor.textPrimary, .paragraphStyle: line])
            }
            return true
        }
    }

    /// The glyph in the name's ink; it is a template.
    private static var tinted: NSImage {
        NSImage(size: NSSize(width: glyph, height: glyph), flipped: false) { rect in
            NavArt.file.draw(in: rect)
            NSColor.textPrimary.setFill()
            rect.fill(using: .sourceIn)
            return true
        }
    }
}

/// A file promised to wherever its row is dropped. The provider holds
/// its delegate weakly, so it carries this as its `userInfo` too: the
/// page may be gone by the time the file is asked for.
final class FilePromise: NSObject, NSFilePromiseProviderDelegate {
    private let name: String
    private let write: (URL, @escaping (Error?) -> Void) -> Void

    init(name: String, write: @escaping (URL, @escaping (Error?) -> Void) -> Void) {
        self.name = AttachmentFiles.safeName(name)
        self.write = write
    }

    func provider() -> NSFilePromiseProvider {
        let provider = NSFilePromiseProvider(fileType: Self.type(name: name).identifier, delegate: self)
        provider.userInfo = self
        return provider
    }

    /// A provider raises on a type that is not data: a name ending as a
    /// bundle's ("x.app"), or in something unknown, is plain data.
    static func type(name: String) -> UTType {
        guard let type = UTType(filenameExtension: (name as NSString).pathExtension), type.conforms(to: .data)
        else { return .data }
        return type
    }

    func filePromiseProvider(_ provider: NSFilePromiseProvider, fileNameForType fileType: String) -> String { name }

    /// On the main queue, the default; the fetch itself is not.
    func filePromiseProvider(
        _ provider: NSFilePromiseProvider, writePromiseTo url: URL, completionHandler: @escaping (Error?) -> Void
    ) {
        write(url, completionHandler)
    }
}

/// The order as a table header has it.
extension FileSort {
    var descriptor: NSSortDescriptor { NSSortDescriptor(key: key.rawValue, ascending: ascending) }

    init?(_ descriptor: NSSortDescriptor) {
        guard let key = descriptor.key.flatMap(Key.init) else { return nil }
        self.init(key, ascending: descriptor.ascending)
    }
}

/// The order's place in `UserDefaults`.
enum FileSortStore {
    private static let key = "MonoplanFilesSort"

    static func load(from defaults: UserDefaults = .standard) -> FileSort {
        defaults.string(forKey: key).flatMap(FileSort.init(stored:)) ?? .newest
    }

    static func save(_ sort: FileSort, to defaults: UserDefaults = .standard) {
        defaults.set(sort.stored, forKey: key)
    }
}
