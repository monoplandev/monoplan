import AppKit
import MonoplanCore
import SwiftUI
import XCTest
@testable import MonoplanMac

/// The Files page's table (`FilesTable.swift`) and its panel's name
/// (`FilePanel.swift`), driven in an off-screen window.
@MainActor
final class FilesTableTests: XCTestCase {
    private func entry(_ id: String, name: String, suffix: String, doc: String? = nil) -> FileEntry {
        FileEntry(
            file: ItemFile(
                id: id, name: name, mime: "", size: 2048, createdAt: 1_798_000_000_000, width: nil, height: nil),
            suffix: suffix, previewable: false, items: [FileUse(id: "item-\(id)", text: "On \(id)")], docId: doc)
    }

    private final class Rig {
        var heard: [String] = []
        let window: NSWindow
        let table: FilesTable.Table

        init(
            rows: [FileEntry], uploads: [FileUpload] = [], sort: FileSort = .newest,
            selected: String? = nil, failures: [String: String] = [:],
            showsWorkspace: Bool = true
        ) {
            _ = NSApplication.shared
            window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 700, height: 400), styleMask: [.titled],
                backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: .aqua)
            var rig: Rig?
            let view = FilesTable(
                rows: rows, uploads: uploads, sort: sort, selected: selected, saving: [], failures: failures,
                showsWorkspace: showsWorkspace, workspaceName: { $0 == "shared" ? "Team" : "Personal" },
                select: { rig?.heard.append("select \($0?.file.id ?? "none")") },
                save: { rig?.heard.append("save \($0.file.id)") },
                deliver: { rig?.heard.append("deliver \($0.file.id) \($1.lastPathComponent)"); $2(nil) },
                rename: { rig?.heard.append("rename \($0.file.id)") },
                delete: { rig?.heard.append("delete \($0.file.id)") },
                resort: { rig?.heard.append("sort \($0.stored)") },
                dismiss: { rig?.heard.append("dismiss \($0.name)") })
            let host = NSHostingView(rootView: view)
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            table = Rig.find(FilesTable.Table.self, in: host)!
            table.layoutSubtreeIfNeeded()
            rig = self
        }

        static func find<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
            if let view = view as? T { return view }
            for sub in view.subviews {
                if let found = find(type, in: sub) { return found }
            }
            return nil
        }

        func text(_ column: FilesTable.Column, row: Int) -> String? {
            let index = table.column(withIdentifier: column.identifier)
            return (table.view(atColumn: index, row: row, makeIfNecessary: true) as? FilesTable.Cell)?.text
        }

        func hidden(_ column: FilesTable.Column) -> Bool {
            table.tableColumn(withIdentifier: column.identifier)?.isHidden ?? true
        }
    }

    func testRowsUnderTheirColumns() {
        let rig = Rig(
            rows: [entry("a", name: "one.pdf", suffix: ".pdf"), entry("b", name: "two", suffix: "")],
            failures: ["b": "Offline"], showsWorkspace: false)
        XCTAssertEqual(rig.table.numberOfRows, 2)
        XCTAssertEqual(rig.text(.name, row: 0), "one.pdf")
        XCTAssertEqual(rig.text(.size, row: 0), AttachmentFiles.sizeText(2048))
        // A failed fetch is said in place of the size.
        XCTAssertEqual(rig.text(.size, row: 1), "Offline")
        // One workspace: no column for it.
        XCTAssertTrue(rig.hidden(.workspace))
    }

    func testWorkspaceColumnNamesEveryRow() {
        let rig = Rig(rows: [entry("a", name: "one", suffix: ""), entry("b", name: "two", suffix: "", doc: "shared")])
        XCTAssertFalse(rig.hidden(.workspace))
        XCTAssertEqual(rig.text(.workspace, row: 0), "Personal")
        XCTAssertEqual(rig.text(.workspace, row: 1), "Team")
    }

    func testSelectionFollowsTheOwnerAndTellsIt() {
        let rig = Rig(rows: [entry("a", name: "one", suffix: ""), entry("b", name: "two", suffix: "")], selected: "b")
        // The owner's selection is shown without being told back.
        XCTAssertEqual(rig.table.selectedRow, 1)
        XCTAssertEqual(rig.heard, [])
        rig.table.selectRowIndexes([0], byExtendingSelection: false)
        rig.table.deselectAll(nil)
        XCTAssertEqual(rig.heard, ["select a", "select none"])
    }

    func testReturnSavesTheSelectedFile() {
        let rig = Rig(rows: [entry("a", name: "one", suffix: "")])
        XCTAssertEqual(rig.table.returned?(), false)
        rig.table.selectRowIndexes([0], byExtendingSelection: false)
        XCTAssertEqual(rig.table.returned?(), true)
        XCTAssertEqual(rig.heard, ["select a", "save a"])
    }

    func testMenuSelectsItsRowAndActsOnIt() {
        let rig = Rig(rows: [entry("a", name: "one", suffix: ""), entry("b", name: "two", suffix: "")])
        let menu = rig.table.rowMenu?(1)
        XCTAssertEqual(rig.table.selectedRow, 1)
        XCTAssertEqual(menu?.items.count, 3)
        for item in menu?.items ?? [] {
            _ = item.target?.perform(item.action, with: item)
        }
        XCTAssertEqual(rig.heard, ["select b", "save b", "rename b", "delete b"])
    }

    func testUploadsHeadTheTableAndAreNotSelected() {
        var failed = FileUpload(url: URL(fileURLWithPath: "/tmp/b.txt"), docId: "shared", size: 1)
        failed.error = "Offline"
        let rig = Rig(
            rows: [entry("a", name: "one", suffix: "")],
            uploads: [FileUpload(url: URL(fileURLWithPath: "/tmp/a.txt"), docId: "home", size: 2048), failed],
            selected: "a")
        XCTAssertEqual(rig.table.numberOfRows, 3)
        XCTAssertEqual(rig.table.selectedRow, 2)
        XCTAssertEqual(rig.text(.name, row: 0), "a.txt")
        XCTAssertEqual(rig.text(.size, row: 0), AttachmentFiles.sizeText(2048))
        XCTAssertEqual(rig.text(.workspace, row: 1), "Team")
        XCTAssertEqual(rig.text(.size, row: 1), "Offline")
        XCTAssertEqual(rig.text(.name, row: 2), "one")
        XCTAssertNil(rig.table.rowMenu?(0))
        XCTAssertEqual(rig.table.delegate?.tableView?(rig.table, shouldSelectRow: 0), false)
        let name = rig.table.column(withIdentifier: FilesTable.Column.name.identifier)
        func cell(_ row: Int) -> FilesTable.Cell? {
            rig.table.view(atColumn: name, row: row, makeIfNecessary: true) as? FilesTable.Cell
        }
        XCTAssertNil(cell(0)?.dismiss)
        cell(1)?.dismiss?()
        XCTAssertEqual(rig.heard, ["dismiss b.txt"])
    }

    func testRowsInTheOrderPickedUnderTheUploads() {
        let rig = Rig(
            rows: [entry("a", name: "scan 10", suffix: ""), entry("b", name: "scan 2", suffix: "")],
            uploads: [FileUpload(url: URL(fileURLWithPath: "/tmp/z.txt"), docId: "home", size: 1)],
            sort: FileSort(.name), selected: "a")
        XCTAssertEqual((0..<3).map { rig.text(.name, row: $0) }, ["z.txt", "scan 2", "scan 10"])
        // The selection is the file's, wherever it landed.
        XCTAssertEqual(rig.table.selectedRow, 2)
        XCTAssertEqual(rig.table.sortDescriptors, [FileSort(.name).descriptor])
        XCTAssertEqual(rig.heard, [])
    }

    func testARowDragsOutAsAPromiseOfItsFile() throws {
        let rig = Rig(
            rows: [entry("a", name: "../one.pdf", suffix: ".pdf")],
            uploads: [FileUpload(url: URL(fileURLWithPath: "/tmp/z.txt"), docId: "home", size: 1)])
        XCTAssertNil(rig.table.dragItem?(0, .zero))
        let item = try XCTUnwrap(rig.table.dragItem?(1, .zero))
        let provider = try XCTUnwrap(item.item as? NSFilePromiseProvider)
        XCTAssertEqual(provider.fileType, "com.adobe.pdf")
        // Held by the provider alone, and still there.
        let promise = try XCTUnwrap(provider.delegate)
        // A name is never a path.
        let name = promise.filePromiseProvider(provider, fileNameForType: provider.fileType)
        XCTAssertEqual(name, AttachmentFiles.safeName("../one.pdf"))
        XCTAssertFalse(name.contains("/"))
        var finished = false
        promise.filePromiseProvider(provider, writePromiseTo: URL(fileURLWithPath: "/tmp/one.pdf")) {
            XCTAssertNil($0)
            finished = true
        }
        XCTAssertTrue(finished)
        XCTAssertEqual(rig.heard, ["deliver a one.pdf"])
        // Types a provider would raise on are plain data.
        for odd in ["x.app", "x.nosuchkind", "x"] {
            XCTAssertTrue(FilePromise.type(name: odd).conforms(to: .data))
            _ = FilePromise(name: odd) { _, _ in }.provider()
        }
    }

    func testTheNameFollowsThePointer() throws {
        let long = "Quarterly report on the workshop renovation final draft with every comment from March.pdf"
        let rig = Rig(rows: [entry("a", name: "one.pdf", suffix: ".pdf"), entry("b", name: long, suffix: ".pdf")])
        func part(_ row: Int, pressedAt x: CGFloat) throws -> (NSRect, NSImage) {
            let item = try XCTUnwrap(rig.table.dragItem?(row, NSPoint(x: x, y: rig.table.rect(ofRow: row).midY)))
            let image = try XCTUnwrap(item.imageComponents?.first?.contents as? NSImage)
            return (item.draggingFrame, image)
        }
        let (still, image) = try part(0, pressedAt: 60)
        XCTAssertTrue((still.minX...still.maxX).contains(60))
        XCTAssertEqual(try part(0, pressedAt: 50).0, still)
        // Pressed on another column: it comes to the pointer.
        let moved = try part(0, pressedAt: 600).0
        XCTAssertEqual(moved.minX, 600 - 16)
        XCTAssertEqual(moved.size, still.size)
        let (wide, wideImage) = try part(1, pressedAt: 60)
        XCTAssertLessThanOrEqual(wide.width, 300)
        if let dir = ProcessInfo.processInfo.environment["DRAG_IMAGE_DIR"] {
            for (n, image) in [image, wideImage].enumerated() {
                try image.tiffRepresentation?.write(to: URL(fileURLWithPath: "\(dir)/row\(n).tiff"))
            }
        }
    }

    /// A press at a point of a row, followed by the events given.
    private func press(_ rig: Rig, row: Int, x: CGFloat, then: [(NSEvent.EventType, CGFloat)]) throws {
        let at = NSPoint(x: x, y: rig.table.rect(ofRow: row).midY)
        func event(_ type: NSEvent.EventType, _ dx: CGFloat) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: rig.table.convert(NSPoint(x: at.x + dx, y: at.y), to: nil), modifierFlags: [],
                timestamp: 0, windowNumber: rig.window.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                pressure: 1))
        }
        for (type, dx) in then { rig.window.postEvent(try event(type, dx), atStart: false) }
        rig.table.mouseDown(with: try event(.leftMouseDown, 0))
    }

    func testAPressPicksItsRowAndDragsFromAnywhereOnIt() throws {
        let rig = Rig(rows: [entry("a", name: "one", suffix: ""), entry("b", name: "two", suffix: "")])
        var drags = 0
        rig.table.beginDrag = { _, _ in drags += 1 }
        // Every column, and the gaps between their texts.
        let places = Array(stride(from: CGFloat(15), to: rig.table.bounds.width - 15, by: 20))
        XCTAssertGreaterThan(places.count, 20)
        for x in places { try press(rig, row: 1, x: x, then: [(.leftMouseDragged, 2), (.leftMouseDragged, 6)]) }
        XCTAssertEqual(drags, places.count)
        // Picked by the first press, and still.
        XCTAssertEqual(rig.heard, ["select b"])
        // Let go near where it was pressed: a click.
        try press(rig, row: 0, x: 500, then: [(.leftMouseDragged, 2), (.leftMouseUp, 2)])
        XCTAssertEqual(drags, places.count)
        XCTAssertEqual(rig.heard, ["select b", "select a"])
    }

    func testASelectedRowIsMadeInItsInks() throws {
        let rig = Rig(rows: [entry("a", name: "one", suffix: ""), entry("b", name: "two", suffix: "")], selected: "b")
        XCTAssertNil(rig.table.rowView(atRow: 0, makeIfNecessary: true)?.appearance)
        XCTAssertEqual(rig.table.rowView(atRow: 1, makeIfNecessary: true)?.appearance, NSAppearance.onSelection)
    }

    func testAColumnsNameAsksForItsOrder() {
        let rig = Rig(rows: [entry("a", name: "one", suffix: "")], sort: FileSort(.name))
        rig.table.sortDescriptors = [FileSort(.name, ascending: false).descriptor]
        // Another column starts its own way, whatever the header says.
        rig.table.sortDescriptors = [FileSort(.size, ascending: true).descriptor]
        XCTAssertEqual(rig.heard, ["sort -name", "sort -size"])
        XCTAssertEqual(rig.table.sortDescriptors, [FileSort(.size).descriptor])
        for column in FilesTable.Column.allCases {
            XCTAssertNotNil(rig.table.tableColumn(withIdentifier: column.identifier)?.sortDescriptorPrototype)
        }
    }

    func testFilterChecksOpenWorkspacesAndNoneIsAll() {
        XCTAssertTrue(FilesFilter.admits([], "home"))
        XCTAssertTrue(FilesFilter.admits(["shared"], "shared"))
        XCTAssertFalse(FilesFilter.admits(["shared"], "home"))
        // A checked workspace that is not open filters nothing.
        XCTAssertEqual(FilesFilter.picked(["gone"], open: ["home", "shared"]), [])
        XCTAssertEqual(FilesFilter.picked(["gone", "shared"], open: ["home", "shared"]), ["shared"])
        XCTAssertEqual(FilesFilter.picked(["shared"], open: []), ["shared"])
    }

    func testALongNameWrapsInItsPanel() throws {
        _ = NSApplication.shared
        let long = "Quarterly report on the workshop renovation final draft with every comment from March"
        func height(_ stem: String, edit: Bool) throws -> CGFloat {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 240, height: 200), styleMask: [.titled],
                backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let host = NSHostingView(
                rootView: FileNameField(stem: stem, suffix: ".pdf", edit: edit, commit: { _ in })
                    .frame(width: 240).background(Color.white).environment(\.colorScheme, .light))
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.2))
            host.layoutSubtreeIfNeeded()
            if edit { XCTAssertNotNil(window.firstResponder as? NSTextView) }
            return host.fittingSize.height
        }
        for edit in [false, true] {
            let one = try height("Report", edit: edit), wrapped = try height(long, edit: edit)
            // Edited, it wraps short of the suffix: a line more, and
            // room for it.
            XCTAssertGreaterThan(wrapped, one * (edit ? 3.5 : 2.5))
            // One word with nowhere to break wraps as well.
            XCTAssertGreaterThan(try height(String(repeating: "scan_0042_", count: 9), edit: edit), one * 2.5)
        }
    }

    func testStemIsTheNameLessItsSuffix() {
        XCTAssertEqual(FilePanel.stem(of: entry("a", name: "report.final.pdf", suffix: ".pdf")), "report.final")
        XCTAssertEqual(FilePanel.stem(of: entry("a", name: ".profile", suffix: "")), ".profile")
    }
}
