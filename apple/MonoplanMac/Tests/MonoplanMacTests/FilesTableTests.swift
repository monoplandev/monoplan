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
            var rig: Rig?
            let view = FilesTable(
                rows: rows, uploads: uploads, sort: sort, selected: selected, saving: [], failures: failures,
                showsWorkspace: showsWorkspace, workspaceName: { $0 == "shared" ? "Team" : "Personal" },
                select: { rig?.heard.append("select \($0?.file.id ?? "none")") },
                save: { rig?.heard.append("save \($0.file.id)") },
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
