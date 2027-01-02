// The window: native SwiftUI over the engine's typed calls
// (spec/swift-bindings-plan.md "The macOS window"), replacing the
// webview. Deliberately a debug screen for now: a sidebar laid out as
// the web nav is (the lenses
// Inbox, Calendar, Starred and Done on top; then one group per open
// workspace, Personal first, each a heading row over its lists: the row
// folds the group, and each has a "…" menu: Export and Import JSON
// (`WorkspaceJSON.swift`), and on a shared workspace Share…
// (`SharingSheet.swift`) and Delete or Leave; a list's row has
// Delete, its open items to the Bin),
// and either the open items of the selected list with a tick and a
// field to add one, or a lens over every workspace: the Inbox (every
// workspace's as one queue, `InboxFilter.swift`), Starred in its
// curated order, the Calendar (the engine's agenda, by day), Done,
// newest first, or the Bin, newest binned first (its sidebar row only
// while something is binned, as on the web and iOS). A row of any of them can be selected, which opens the
// item's panel at the right (`ItemPanel.swift`): the iOS item page,
// read only but for its tick and star. No board, no drag and drop, no
// item editor; those come from sharing views with iOS.
//
// The chrome is the system's (`MainSplit.swift`): a split view of
// sidebar, list and the panel as inspector in a unified toolbar window.
// The bar shows the name of what is listed and, over the panel, the
// item's controls.
//
// It holds no doc and no state of its own beyond the selections: every
// read is a typed call, made again whenever the engine says a doc
// changed and after each of its own writes. Nothing is optimistic.
//
// While the window is open the app is a regular app (Dock icon, main
// menu); closed, it goes back to a bare status item.

import AppKit
import Combine
import SwiftUI
import MonoplanCore
import MonoplanDnd
import MonoplanMacKit
import MonoplanNotes
import Observation

final class MainWindowController: NSWindowController, NSWindowDelegate {
    private let model: MainWindowModel
    private let engine: EngineController
    private let onVisibility: (Bool) -> Void
    /// Whether the profile has an account: asked when the window
    /// shows and when the engine's state moves (a sign-in or sign-out
    /// restarts the engine).
    private let signedIn: () -> Bool
    private var newWorkspacePrompt: NewWorkspacePrompt?
    private let split: MainSplitViewController

    init(
        engine: EngineController, signedIn: @escaping () -> Bool, onSignIn: @escaping () -> Void,
        onVisibility: @escaping (Bool) -> Void
    ) {
        model = MainWindowModel(engine: engine)
        self.engine = engine
        self.signedIn = signedIn
        self.onVisibility = onVisibility
        // A toolbar window, as Finder or Notes: the tall unified bar
        // with the large traffic lights. The content view takes the
        // whole frame so the sidebar runs to the top edge under them.
        // The panes and the toolbar are `MainSplitViewController`'s.
        split = MainSplitViewController(model: model)
        model.signedIn = signedIn()
        model.onSignIn = onSignIn
        let window = NSWindow(contentViewController: split)
        window.title = "Monoplan"
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        window.toolbar = split.toolbar
        window.toolbarStyle = .unified
        // The bar draws the title itself, as a button that renames the
        // list (`MainSplitViewController`'s title item); the window's
        // own title stays set for the Window menu and Mission Control.
        window.titleVisibility = .hidden
        window.isReleasedWhenClosed = false
        // The three panes at their least: sidebar, list, item panel.
        window.minSize = NSSize(width: 660, height: 360)
        window.setContentSize(NSSize(width: 1040, height: 560))
        window.center()
        // After the default frame, so a saved one wins.
        window.setFrameAutosaveName("MonoplanWindow")
        super.init(window: window)
        window.delegate = self
        split.restoreDividers()
        // The window's title is the name of what is shown. It, the
        // bar's title item and the panel's toolbar items follow the
        // model.
        followModel()
    }

    /// The title and the toolbar, from the model, now and again after
    /// each change to what they read of it (and only that: the model
    /// is `@Observable`, so a change to anything else, a selection
    /// say, does not come here). The notice is before the change,
    /// hence the hop.
    private func followModel() {
        withObservationTracking {
            guard let window else { return }
            let title = model.windowTitle
            if window.title != title { window.title = title }
            split.sync()
        } onChange: { [weak self] in
            DispatchQueue.main.async { self?.followModel() }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// Bring the window forward, on a list when one is given (a tray
    /// row: the item's list in its workspace, nil being Home's), with
    /// the item's panel open when the row names one. The tray's Overdue
    /// and Today rows open over Upcoming instead (`onCalendar`).
    func show(
        list: String? = nil, workspace: String? = nil, item: String? = nil, onCalendar: Bool = false
    ) {
        onVisibility(true)
        model.visible = true
        syncSignedIn()
        if let list {
            if onCalendar {
                model.select(lens: .agenda)
            } else {
                model.select(workspace: workspace, list: list)
            }
            if let item { model.selectItem(workspace: workspace, id: item) }
        } else {
            model.reload()
        }
        NSApp.activate(ignoringOtherApps: true)
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }

    /// The engine's state moved (started, stopped, sync).
    func engineStateChanged(_ state: EngineState) {
        model.engineStateChanged(state)
        syncSignedIn()
    }

    /// Who else has each workspace open changed.
    func presenceChanged(_ present: [String: [PresentPerson]]) {
        model.present = present
    }

    /// The toolbar's Sign In, there while there is no account.
    private func syncSignedIn() {
        let now = signedIn()
        if model.signedIn != now { model.signedIn = now }
        split.sync()
    }

    /// A doc changed: read again what is shown.
    func docChanged() {
        model.reload()
    }

    /// File › New Workspace…: ask for a name on the window, have the
    /// engine create and open the doc, and show it. One prompt at a time.
    func promptNewWorkspace() {
        guard let window, newWorkspacePrompt == nil else { return }
        let prompt = NewWorkspacePrompt()
        newWorkspacePrompt = prompt
        prompt.run(on: window) { [weak self] name in
            guard let self else { return }
            self.newWorkspacePrompt = nil
            guard let name else { return }
            self.model.createWorkspace(name: name) { error in
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = String(localized: "Could not create the workspace")
                alert.informativeText = error
                alert.beginSheetModal(for: window)
            }
        }
    }

    func windowWillClose(_ notification: Notification) {
        model.visible = false
        onVisibility(false)
    }
}

/// One workspace's group in the sidebar: its heading and its lists.
/// Its Inbox has no row here: every workspace's is in the one Inbox
/// lens (`Lens.inbox`).
struct NavSection: Identifiable {
    let workspace: WorkspaceInfo
    /// Every list of the workspace, archived ones included.
    let lists: [ListInfo]

    var id: String { workspace.docId }

    /// What a typed call's `workspace` takes: Home is nil, the
    /// engine's default.
    var target: String? { workspace.home ? nil : workspace.docId }

    /// The lists shown under the heading: active ones, in the
    /// doc's order, without the reserved id (which has no `ListMeta`
    /// row of its own).
    var userLists: [ListInfo] {
        lists.filter { $0.archivedAt == nil && $0.id != MainWindowModel.inbox }
    }

    /// `userLists` in tree order (`spec/nested-lists-plan.md`): each
    /// top-level list, then its children unless `folded` says its group
    /// is folded.
    func tree(folded: (String) -> Bool = { _ in false }) -> [ListTreeRow] {
        ListTree.rows(userLists.map { ListTreeEntry(id: $0.id, parent: $0.parent) }, folded: folded)
    }

    /// The active lists in tree order with their depth, for the list
    /// pickers: its Inbox first.
    var pickerLists: [PanelList] {
        let byId = Dictionary(userLists.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return [PanelList(id: MainWindowModel.inbox, name: String(localized: "Inbox"), icon: nil)]
            + tree().compactMap { row in
                byId[row.id].map { PanelList(id: $0.id, name: $0.name, icon: $0.icon, depth: row.depth) }
            }
    }
}

/// The views over every workspace, on top of the sidebar. The Inbox
/// is one of them: each workspace keeps its own `inbox` bucket, and
/// this is a read over them all (`Engine.inbox`); the reserved list id
/// never shows as a list.
/// Raw values are what `SurfaceStore` keeps; renaming a case drops a
/// saved page back to the Inbox, nothing worse.
enum Lens: String, Hashable {
    case inbox, starred, agenda, assigned, done, bin
    /// Every attachment (`FilesTable.swift`). In the sidebar only when
    /// the device asks for it (`navFilesShownKey`); Search's "Files"
    /// opens it either way.
    case files
}

/// What the list pane shows: a lens, or a list in a workspace.
struct Surface: Equatable {
    var lens: Lens?
    /// The workspace's doc id; nil is Home.
    var workspace: String?
    var list: String
}

/// The last page shown, kept across launches so the window opens back
/// on it. Device-local, like the sidebar's folds. A workspace or list
/// that has gone by the next launch falls back as any selection does
/// (`MainWindowModel.reload`: Home, the Inbox).
enum SurfaceStore {
    private static let key = "MonoplanLastSurface"

    static func load(from defaults: UserDefaults = .standard) -> Surface? {
        guard let stored = defaults.dictionary(forKey: key), let list = stored["list"] as? String else {
            return nil
        }
        let lens = (stored["lens"] as? String).flatMap(Lens.init(rawValue:))
        return Surface(lens: lens, workspace: stored["workspace"] as? String, list: list)
    }

    static func save(_ surface: Surface, to defaults: UserDefaults = .standard) {
        var stored: [String: String] = ["list": surface.list]
        stored["lens"] = surface.lens?.rawValue
        stored["workspace"] = surface.workspace
        defaults.set(stored, forKey: key)
    }
}

/// A Done row: the item, tagged with the workspace it was read from.
/// Which lists this Mac shows as boards (`spec/board.md` "Default
/// view": the local override alone, the synced default is not read
/// yet). A list is named by its workspace's doc id (none: Home) and
/// its own id.
enum ListViewStore {
    private static let key = "MonoplanBoardLists"

    static func key(_ workspace: String?, _ list: String) -> String {
        "\(workspace ?? "")/\(list)"
    }

    static func load(from defaults: UserDefaults = .standard) -> Set<String> {
        Set(defaults.stringArray(forKey: key) ?? [])
    }

    static func save(_ boards: Set<String>, to defaults: UserDefaults = .standard) {
        defaults.set(boards.sorted(), forKey: key)
    }

    // The lanes a board hides (`spec/board.md` "Lane visibility"), by
    // the list's key: this Mac's alone, as the boards are. A list with
    // none hidden has no entry.
    private static let hiddenKey = "MonoplanBoardHiddenLanes"

    static func loadHidden(from defaults: UserDefaults = .standard) -> [String: Set<ItemState>] {
        let stored = defaults.dictionary(forKey: hiddenKey) as? [String: [String]] ?? [:]
        return stored.compactMapValues { names in
            let lanes = Set(names.compactMap(lane(named:)))
            // Never the whole board.
            return lanes.isEmpty || lanes.count >= BoardView.states.count ? nil : lanes
        }
    }

    static func saveHidden(_ hidden: [String: Set<ItemState>], to defaults: UserDefaults = .standard) {
        defaults.set(hidden.mapValues { $0.map(name(of:)).sorted() }, forKey: hiddenKey)
    }

    /// A lane's stored name: the web's.
    private static func name(of lane: ItemState) -> String {
        switch lane {
        case .backlog: return "backlog"
        case .todo: return "todo"
        case .inProgress: return "in_progress"
        case .review: return "review"
        case .done: return "done"
        case .cancelled: return "cancelled"
        }
    }

    private static func lane(named name: String) -> ItemState? {
        BoardView.states.first { Self.name(of: $0) == name }
    }
}

struct DoneRow: Identifiable {
    let item: Item
    /// The workspace's doc id, Home's too: a typed call's `workspace`
    /// takes it.
    let workspace: String?
    /// The workspace's name; nil for Home and an unnamed doc.
    let workspaceName: String?

    var id: String { "\(workspace ?? "")/\(item.id)" }
}

/// One row of the Assigned lens: an open item assigned to this
/// account, and where it lives.
struct AssignedRow: Identifiable {
    let item: Item
    /// The workspace's doc id, Home's too: a typed call's `workspace`
    /// takes it.
    let workspace: String?
    /// The workspace's name; nil for Home and an unnamed doc.
    let workspaceName: String?

    var id: String { "\(workspace ?? "")/\(item.id)" }
}

/// One row of the Inbox lens: an item of a workspace's Inbox, and
/// which workspace.
struct InboxRow: Identifiable {
    let item: Item
    /// The workspace's doc id, Home's too: a typed call's `workspace`
    /// takes it.
    let workspace: String?

    var id: String { "\(workspace ?? "")/\(item.id)" }
}

/// The item whose panel is open. Rows are selected by item id alone
/// (an id is unique across workspaces: a cross-doc move keeps it); the
/// workspace is what the typed calls for it take.
struct ItemSelection: Equatable {
    let workspace: String?
    let id: String
}

/// A new item on the panel before it exists (the web's draft mirror,
/// `js/web/src/TaskDialog.tsx` `NewItemTarget.draft`): while the row
/// after a list's last, or a board lane's draft card, is being typed
/// into, the panel shows the item it will be, and holds the fields
/// picked there until it is made.
struct ItemCapture: Equatable {
    enum Phase {
        /// The list's row has the caret and is the title's editor.
        case row
        /// The row was left with nothing typed, for the panel: its
        /// title is typed there.
        case pane
    }

    var phase = Phase.row
    /// Tells one capture from the next, for the panel's views.
    let key: Int
    /// Where the item will be made: the workspace (nil is Home) and
    /// the list.
    var workspace: String?
    var list: String
    var text = ""
    /// The planned date as an item's is read: wall time on this
    /// device, whether or not it is fixed to a zone.
    var when: String?
    /// The IANA zone a timed `when` is fixed to; nil is floating
    /// (spec/calendar-plan.md "Fixed instants").
    var zone: String?
    var duration: Int?
    var event = false
    var place: Place?
    var placeExact = false
    /// The create is out, and the panel is to follow the item.
    var sent = false
    /// The item the panel showed before, to go back to.
    var returnTo: ItemSelection?
    /// Begun from the toolbar: the panel's title takes the caret.
    var focusTitle = false
    /// A draft's (`DraftSlot`): a board lane's state (nil: Backlog),
    /// and the list's open item its items go straight above, as
    /// `NewItemFields` has it (nil: the end).
    var state: ItemState?
    var before: String?
    /// Starred's draft: the item is starred as it is made, straight
    /// above this starred item (nil: Starred's end), in the same call.
    var star = false
    var starBefore: String?

    var identity: String { "capture-\(key)" }

    /// The register value the capture is made with: its `when`, in
    /// its zone when it has one.
    var storedWhen: String? { when.map { WhenZone.stored($0, zone: zone) } }

    /// A date as `Engine.setWhen` takes one, kept the way the engine
    /// would keep it: `...[Zone]` is that time in that zone, anything
    /// else wall time on this device.
    mutating func setWhen(_ value: String?) {
        guard let value else {
            when = nil
            return
        }
        if let named = WhenZone.split(value).zone {
            when = whenLocalized(stored: value)
            zone = named
        } else {
            when = value
        }
    }

    /// As `Engine.setWhenZone`: fix the time to `zone`, its clock
    /// digits kept, or make it floating at the time this device shows
    /// (nil). Nothing without a time, or for a zone the core does not
    /// know.
    mutating func setZone(_ zone: String?) {
        guard let when, when.count >= 16 else { return }
        guard let zone else {
            self.zone = nil
            return
        }
        guard WhenZone.knows(zone) else { return }
        let digits = WhenZone.wall(when, zone: self.zone)
        self.when = WhenZone.local(digits, zone: zone)
        self.zone = zone
    }
}

/// A sidebar row: a lens, or a list in a workspace (nil being Home).
enum NavTarget: Hashable {
    case lens(Lens)
    case list(workspace: String?, list: String)
}

/// What the window shows. Main queue throughout; the reads run on the
/// engine's call queue and come back here.
@Observable
final class MainWindowModel {
    private(set) var state: EngineState
    /// Whether the profile has an account: without one the bar's
    /// list section ends in Sign In. The window's controller keeps it.
    var signedIn = true
    /// Sign In was clicked.
    @ObservationIgnored var onSignIn: () -> Void = {}
    /// Opens the move panel on these items (`MovePanel.swift`); the
    /// window's split view controller sets it.
    @ObservationIgnored var onMove: ([ItemRef], (workspace: String?, list: String)?) -> Void = { _, _ in }
    /// Gives the keyboard to the list pane's rows, once they show
    /// what was just picked: a sidebar row was clicked, and the
    /// sidebar never keeps the keyboard itself. The window's split
    /// view controller sets it.
    @ObservationIgnored var focusContent: () -> Void = {}
    /// The sidebar: every open workspace with its lists, Home first.
    private(set) var sections: [NavSection] = []
    /// The doc ids of the workspaces whose group is folded. Local to
    /// this Mac, kept across launches.
    private(set) var collapsed: Set<String>
    /// The ids of the lists whose nested lists are folded away in the
    /// sidebar (`spec/nested-lists-plan.md`). Local to this Mac, kept
    /// across launches; list ids are unique across workspaces.
    private(set) var foldedLists: Set<String>
    /// The selected workspace's doc id; nil is Home.
    private(set) var workspace: String?
    /// The selected list's id.
    private(set) var list = MainWindowModel.inbox
    /// What the rows below were read for. The selection above
    /// (`lens`, `workspace`, `list`) moves at the click, for the
    /// sidebar; this follows once the new rows are read, so the pane
    /// keeps the old surface until then rather than blanking.
    private(set) var shown = Surface(lens: .inbox, workspace: nil, list: MainWindowModel.inbox)
    private(set) var items: [Item] = []
    /// The lens shown in place of a list, if any. The list selection
    /// under it is kept, though nothing shows it. The Inbox to begin
    /// with, and whenever the list under it is the reserved `inbox`.
    private(set) var lens: Lens? = .inbox {
        didSet {
            guard lens != .agenda, oldValue == .agenda else { return }
            agendaPicked = nil
            dayToJump = nil
            agendaDayJump = nil
        }
    }
    /// Starred's rows, always read: the sidebar counts them.
    private(set) var starred: [StarredItem] = [] {
        didSet { starredIds = Set(starred.map(\.id)) }
    }
    /// Their ids, for the star on a starred item's row elsewhere.
    private(set) var starredIds: Set<String> = []
    /// The Assigned lens's rows (`Engine.assigned`): the open items
    /// assigned to this account in every workspace. Always read: the
    /// sidebar counts them, and shows the lens only while there are any.
    private(set) var assigned: [AssignedRow] = []
    /// The Inbox lens's rows (`Engine.inbox`): the open workspaces'
    /// Inboxes as one queue, oldest first, narrowed by the filter and
    /// merged by the engine. Always read: the sidebar counts them.
    private(set) var inbox: [InboxRow] = []
    /// The Inbox filter as chosen (`InboxFilter.swift`), kept verbatim:
    /// the doc ids picked, none for every workspace. The engine applies
    /// it; what the popover checks is `inboxPicked`.
    private(set) var inboxFilterChoice = InboxFilterStore.load()
    /// The items closed or reopened from this window lately, for the
    /// rows' linger (`ItemList.closes`).
    private(set) var closes: [ItemListClose] = []
    /// The other lenses' rows, each read only while it is the one shown.
    private(set) var agenda: [AgendaGroup] = []
    /// The Calendar filter's checked workspaces (`Engine.calendarCheckedDocs`,
    /// read off Home's synced hidden set, the web Upcoming filter's),
    /// read with it; none checked is every workspace.
    private(set) var calendarCheckedDocs: [String] = []
    /// Counts the presses of the toolbar's "Today": each one scrolls
    /// the Calendar back to Today's header, or Overdue's above it
    /// (`AgendaTable`).
    private(set) var todayJumps = 0
    /// The day picked on the mini calendar (`YYYY-MM-DD`), until the
    /// Calendar is left: it has a section whatever is on it
    /// (`CalendarOptions.picked`).
    @ObservationIgnored private var agendaPicked: String?
    /// A pick whose section is not read yet, then the last one that
    /// was, for the table to scroll to (`AgendaTable.dayJump`).
    @ObservationIgnored private var dayToJump: String?
    private(set) var agendaDayJump: AgendaDayJump?
    @ObservationIgnored private var dayJumps = 0
    /// The Calendar's first and last day on screen; nil while it is not
    /// shown. Read by the mini calendar alone (`SidebarMiniCal`), so a
    /// scroll does not draw the sidebar again.
    private(set) var agendaDays: ClosedRange<String>?
    /// The days with an event on them (`Engine.eventDays`), read only
    /// while the sidebar shows the mini calendar.
    private(set) var eventDays: Set<CalDay> = []
    private(set) var done: [DoneRow] = [] {
        didSet { buildDoneRows() }
    }
    /// Done's rows as the list draws them, built when `done` changes
    /// and when the day does, not in the view's body: that runs on
    /// every change to this model (a selection, say), and a row's
    /// stamp is a date format, thousands of them in a long Done.
    private(set) var doneRows: [ItemListRow] = []
    /// The day or the time zone changed: the stamps read differently.
    @ObservationIgnored private var stampsStale: AnyCancellable?
    /// The Done lens's filter as chosen (`DoneFilter.swift`), kept
    /// verbatim; what is applied and shown is `doneFilter`.
    private(set) var doneFilterChoice = DoneFilterStore.load()
    /// The Bin's rows, every workspace's, newest binned first. Always
    /// read: the sidebar shows the Bin only while it has any.
    private(set) var binned: [BinEntry] = []
    /// The Files page's rows (`Engine.files`): every open workspace's
    /// attachments, newest first. Read only while it is the one shown.
    private(set) var files: [FileEntry] = []
    /// The Files page's filter as chosen (`FilesFilter.swift`), kept
    /// verbatim: the checked doc ids, none for every workspace. What is
    /// applied and shown is `filesPicked`.
    private(set) var filesFilterChoice = FilesFilterStore.load()
    /// The Files page's order, as its column names were last clicked,
    /// kept per Mac. The table applies it (`FilesTable.swift`).
    private(set) var filesSort = FileSortStore.load()
    /// The Files page's selected file, by its id: the panel shows it.
    private(set) var selectedFile: String?
    /// The files being fetched into Downloads, and what the last fetch
    /// of a file failed with, until the next one.
    private(set) var filesSaving: Set<String> = []
    private(set) var fileFailures: [String: String] = [:]
    /// The page's uploads, the newest pick first (`uploadFiles`).
    private(set) var fileUploads: [FileUpload] = []
    /// The workspaces whose storage is full, which the upload button
    /// then holds back (`refreshStorage`).
    private(set) var fullWorkspaces: Set<String> = []
    /// The files the storage was last asked about; nil off the page.
    @ObservationIgnored private var storageOf: Set<String>?
    @ObservationIgnored private var storageAsk: DispatchWorkItem?
    /// The file just uploaded, to be selected once its row is read.
    @ObservationIgnored private var fileToSelect: String?
    /// The file whose name the panel is asked to put the caret in (a
    /// row's "Rename"), until it has (`fileRenameTaken`).
    private(set) var fileRenameOf: String?
    /// The Calendar row's count: Open items owed or on today, over the
    /// workspaces the Calendar shows (`Engine.calendarCount`, the web's
    /// Upcoming badge). Always read.
    private(set) var calendarCount = 0
    /// The selected row's item, if one is: its panel is open.
    private(set) var selected: ItemSelection?
    /// The panel's item page. On a new selection the old page stays
    /// until the new one is read, so the panel and its toolbar items
    /// swap in one go rather than blanking (as `shown` does for the
    /// rows). An item that cannot be read (hard deleted, its workspace
    /// gone) closes the panel.
    private(set) var detail: ItemInfo?
    /// The selection `detail` was read for: `selected` once it lands.
    private(set) var detailOf: ItemSelection?

    /// The new item the panel shows in place of a selected one, while
    /// one is being captured.
    private(set) var capture: ItemCapture?
    /// How many items typed into a list's last row have landed in the
    /// rows: the row lets go of its text on a change of it.
    private(set) var captureSettled = 0
    /// Creates that have succeeded and are not yet in the rows.
    @ObservationIgnored private var unsettled = 0
    /// The item a sent capture became, until the panel shows it.
    @ObservationIgnored private var following: String?
    /// The item a capture became with the panel on it, and the
    /// capture's identity: the panel's views carry on as they were.
    private var promoted: (id: String, identity: String)?
    @ObservationIgnored private var captureKey = 0
    /// The captures (by identity) whose items are being made with the
    /// panel to follow them, each with the notes writes waiting for
    /// its item (nil: it failed), and the last one made: where a
    /// capture's notes are written (`editCaptureNotes`).
    @ObservationIgnored private var making: [String: [(ItemSelection?) -> Void]] = [:]
    @ObservationIgnored private var made: (identity: String, item: ItemSelection)?
    /// Whether a point of the window is in the item panel (the split
    /// view says).
    @ObservationIgnored var isInPanel: (NSPoint) -> Bool = { _ in false }

    /// The panel has a page: an item's, or one being captured. It is
    /// empty otherwise (it is always shown).
    var panelOpen: Bool { selected != nil || capture != nil }

    /// The rows the list has selected, in its order, and the surface
    /// it was showing: several selected rows are the list's own state
    /// (`ItemList`), with no item in the panel, which says how many.
    private var rowsSelected: (rows: [ItemRef], surface: Surface)?

    /// The rows selected in what is shown; 0 off a list of items.
    var selectedCount: Int { selectedRows.count }

    /// The rows selected in what is shown, in its order; none off an
    /// `ItemList`, a board or the Calendar.
    var selectedRows: [ItemRef] {
        guard let rowsSelected, rowsSelected.surface == shown else { return [] }
        return rowsSelected.rows
    }

    func rowsSelected(_ rows: [ItemListRow], on surface: Surface) {
        rowsSelected(rows.map { ItemRef(workspace: $0.workspace, id: $0.id) }, on: surface)
    }

    func rowsSelected(_ refs: [ItemRef], on surface: Surface) {
        guard rowsSelected?.rows != refs || rowsSelected?.surface != surface else { return }
        rowsSelected = (refs, surface)
    }

    /// What tells the panel's views one page from the next. An item a
    /// capture became keeps the capture's, so the field the click that
    /// made it landed in stays as it is.
    var panelIdentity: String? {
        if let capture { return capture.identity }
        guard let id = detailOf?.id else { return nil }
        return promoted?.id == id ? promoted?.identity : id
    }

    /// The panel's item when it is the selected one, for the panel's
    /// and toolbar's writes: nil in the moment between a click and the
    /// new item's read, when the panel still shows the old item.
    var current: (selection: ItemSelection, item: ItemInfo)? {
        guard let selected, let detail, detailOf == selected else { return nil }
        return (selected, detail)
    }
    /// The last failed read or write, until the next one succeeds.
    private(set) var error: String?
    /// The account's id; nil while the profile has none (local only).
    private(set) var accountId: String?
    /// Whether the account owns each shared workspace, by doc id, from
    /// its member list (`Engine.workspaceMembers`): a workspace row's
    /// "…" menu offers Delete to an owner and Leave to anyone else, and
    /// neither while this is unknown (offline, or still loading), as
    /// on iOS and the web.
    private(set) var ownsWorkspace: [String: Bool] = [:]
    /// How many members each shared workspace has, by doc id, from the
    /// same member list: Delete's confirm on a list says who will see
    /// the items it sends to the Inbox.
    private(set) var memberCounts: [String: Int] = [:]
    /// Each shared workspace's members, by doc id, from the same member
    /// list: who an item there can be assigned to, and the email an
    /// assignee's account id shows as (spec/sharing-plan.md
    /// "Assignment"). Absent while the list is not known.
    private(set) var members: [String: [WorkspaceMember]] = [:]
    /// The other accounts with each workspace open right now, by doc id
    /// (spec/sync-protocol.md "Presence"): the avatars on its row. Kept
    /// by the engine's reports, whether the window is open or not.
    var present: [String: [PresentPerson]] = [:]
    /// Shared workspaces whose role is being asked for now.
    @ObservationIgnored private var rolesLoading: Set<String> = []

    /// Whether the window is open: a closed one reads nothing.
    @ObservationIgnored var visible = false

    private let engine: EngineController
    /// Counts selections, so a read that was in flight when the
    /// selection moved is dropped rather than shown under the new one.
    @ObservationIgnored private var generation = 0
    /// Set by a selection, taken by the read that follows it: unfold
    /// the group the selection is in. Only a selection does this, so a
    /// group folded by hand while on one of its lists stays folded.
    @ObservationIgnored private var reveal = false

    private static let collapsedKey = "MonoplanNavCollapsed"
    private static let foldedListsKey = "MonoplanNavFoldedLists"
    static let inbox = "inbox"
    /// `MONOPLAN_TIMING=1` logs each reload's timings to stderr.
    static let timing = ProcessInfo.processInfo.environment["MONOPLAN_TIMING"] != nil

    init(engine: EngineController) {
        self.engine = engine
        state = engine.state
        collapsed = Set(UserDefaults.standard.stringArray(forKey: Self.collapsedKey) ?? [])
        foldedLists = Set(UserDefaults.standard.stringArray(forKey: Self.foldedListsKey) ?? [])
        // Back on the page shown last time (`SurfaceStore`).
        if let last = SurfaceStore.load() {
            lens = last.lens
            workspace = last.workspace
            list = last.list
            shown = last
            restoring = true
        }
        stampsStale = NotificationCenter.default.publisher(for: .NSCalendarDayChanged)
            .merge(with: NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange))
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.buildDoneRows()
                self?.stampsRead += 1
                // Today is another day: the Calendar's groups, and the
                // next date a repeating event's row shows.
                self?.reload()
            }
    }

    /// Bumped when the day or the time zone changes, so what formats a
    /// stamp as it is read (the board's Done cards) reads again.
    private var stampsRead = 0

    /// After `sections`, whose list names the rows carry: a reload
    /// sets those first.
    private func buildDoneRows() {
        doneRows = DndTiming.measure("Done rows build") {
            let now = Date()
            // Before today a stamp says the day and nothing finer, so
            // each day is formatted once: a long Done is thousands of
            // rows over some hundreds of days, and this is the main
            // thread.
            let zone = Calendar.current.timeZone
            func day(_ date: Date) -> Int {
                Int(((date.timeIntervalSince1970 + Double(zone.secondsFromGMT(for: date))) / 86400).rounded(.down))
            }
            let today = day(now)
            var stamps: [Int: String] = [:]
            return done.map {
                let at = $0.item.lifecycleAt
                let on = day(Date(timeIntervalSince1970: TimeInterval(at) / 1000))
                let stamp: String
                if on >= today {
                    stamp = MainWindowView.stamp(at, now: now)
                } else if let known = stamps[on] {
                    stamp = known
                } else {
                    stamp = MainWindowView.stamp(at, now: now)
                    stamps[on] = stamp
                }
                return ItemListRow(
                    id: $0.item.id, workspace: $0.workspace, text: $0.item.text, state: $0.item.state,
                    note: doneListName($0), stamp: stamp)
            }
        }
    }

    /// The page was restored from the last launch and its first read
    /// has not landed: a lens with nothing in it then, which the
    /// sidebar does not offer (the Bin, Assigned), gives way to the
    /// list under it.
    @ObservationIgnored private var restoring = false

    /// The selected list's name, for the items' heading.
    var listTitle: String {
        let lens = shown.lens, workspace = shown.workspace, list = shown.list
        switch lens {
        case .inbox: return String(localized: "Inbox")
        case .starred: return String(localized: "Starred")
        case .agenda: return String(localized: "Upcoming")
        case .assigned: return String(localized: "Assigned")
        case .done: return String(localized: "Done")
        case .bin: return String(localized: "Bin")
        case .files: return String(localized: "Files")
        case nil: break
        }
        switch list {
        case Self.inbox: return String(localized: "Inbox")
        default:
            let lists = sections.first { $0.target == workspace }?.lists ?? []
            guard let found = lists.first(where: { $0.id == list }) else { return list }
            return found.name
        }
    }

    /// The window's title: the list's name with its Open count, as the
    /// sidebar row has it. Starred, Done and the Bin count their rows;
    /// the Calendar has no count. None for zero.
    var windowTitle: String {
        let count = titleCount
        return count > 0 ? "\(listTitle) (\(count))" : listTitle
    }

    /// The count beside the bar's title, muted after the name.
    var titleCount: Int {
        switch shown.lens {
        case .inbox: return inbox.count
        case .starred: return starred.count
        case .assigned: return assigned.count
        case .bin: return binned.count
        case .done: return done.count
        case .files: return filesShown.count
        case .agenda: return 0
        case nil: return items.count
        }
    }

    func engineStateChanged(_ state: EngineState) {
        let wasRunning: Bool
        if case .connected = self.state { wasRunning = true } else { wasRunning = false }
        self.state = state
        // A new engine (a start, a sign-in or sign-out): everything
        // shown is the old one's. A sync report alone changes no doc.
        if case .connected = state, !wasRunning { reload() }
        if case .connecting = state { clear() }
    }

    func select(workspace: String?) {
        select(workspace: workspace, list: Self.inbox)
    }

    func select(list: String) {
        select(workspace: workspace, list: list)
    }

    /// Show a lens.
    func select(lens: Lens) {
        if lens == self.lens {
            reload()
            return
        }
        self.lens = lens
        clearItem()
        selectedFile = nil
        fileRenameOf = nil
        generation += 1
        reload()
    }

    /// The sidebar's rows top to bottom, as `sidebar` draws them: the
    /// lenses (Assigned, Files and the Bin only while they show), then each
    /// workspace's lists in tree order, a folded group's left out, and
    /// a folded list's nested lists.
    var navOrder: [NavTarget] {
        var order: [NavTarget] = [.lens(.inbox), .lens(.agenda)]
        let defaults = UserDefaults.standard
        if defaults.bool(forKey: navAssignedShownKey), !assigned.isEmpty || shown.lens == .assigned {
            order.append(.lens(.assigned))
        }
        order += [.lens(.starred), .lens(.done)]
        if defaults.bool(forKey: navFilesShownKey) { order.append(.lens(.files)) }
        if !binned.isEmpty { order.append(.lens(.bin)) }
        for section in sections where !collapsed.contains(section.id) {
            order += sidebarRows(section).map { .list(workspace: section.target, list: $0.id) }
        }
        return order
    }

    /// [ / ]: the sidebar row before or after the one shown, wrapping
    /// at both ends, as the web's bracket keys. From a row not in the
    /// order (a list in a folded group, say), ] enters at the top and
    /// [ at the bottom.
    func stepNav(by step: Int) {
        let order = navOrder
        guard !order.isEmpty else { return }
        let here = lens.map(NavTarget.lens) ?? .list(workspace: workspace, list: list)
        let next: Int
        if let index = order.firstIndex(of: here) {
            next = (index + step + order.count) % order.count
        } else {
            next = step > 0 ? 0 : order.count - 1
        }
        switch order[next] {
        case .lens(let lens): select(lens: lens)
        case .list(let workspace, let list): select(workspace: workspace, list: list)
        }
        focusContent()
    }

    /// The toolbar's "Today": the Calendar scrolls back to Today.
    func jumpToToday() {
        todayJumps += 1
    }

    /// A day picked on the mini calendar: the Calendar, scrolled to
    /// that day once its section is read. A day gone by turns "Hide
    /// Past Days" off, as the user would have to, so it shows among the
    /// others and the filter says what is on screen.
    func showDay(_ day: CalDay) {
        let defaults = UserDefaults.standard
        let now = Calendar.current.dateComponents([.year, .month, .day], from: Date())
        let today = CalDay(year: now.year ?? 1970, month: now.month ?? 1, day: now.day ?? 1)
        if day < today, defaults.bool(forKey: agendaHidePastDaysKey) {
            defaults.set(false, forKey: agendaHidePastDaysKey)
        }
        agendaPicked = day.stamp
        dayToJump = day.stamp
        // A read on its way was made without the day.
        generation += 1
        select(lens: .agenda)
        focusContent()
    }

    func agendaShows(_ days: ClosedRange<String>?) {
        guard shown.lens == .agenda, days != agendaDays else { return }
        agendaDays = days
    }

    /// Select a row's item, opening its panel; nil closes it.
    func selectItem(workspace: String?, id: String?) {
        guard let id else { return clearItem() }
        // A row picked ends a capture, whatever it was at.
        if capture != nil {
            capture = nil
            following = nil
        }
        guard id != selected?.id else { return }
        titleEditOf = nil
        promoted = nil
        let picked = ItemSelection(workspace: workspace, id: id)
        selected = picked
        readDetail(picked)
    }

    /// The item whose panel title is to take the caret once its page
    /// is shown (`editTitle`); nil when none is asked for.
    private(set) var titleEditOf: String?

    /// A double-click on a row, or Return on the rows: the item's
    /// title is edited in the panel, not in the row (decided
    /// 2026-12-20). The row is selected first, so the panel is on it,
    /// or will be once its read lands; a new selection drops the ask.
    func editTitle(workspace: String?, id: String) {
        selectItem(workspace: workspace, id: id)
        titleEditOf = id
    }

    /// The panel title took the caret it was asked to.
    func titleEditTaken() {
        titleEditOf = nil
    }

    /// Read just the selected item's page: a click on another row
    /// changes nothing else, so the full `reload` is not needed.
    private func readDetail(_ picked: ItemSelection) {
        guard visible, let calls = engine.calls else { return }
        calls.run({ engine -> ItemInfo? in
            try? engine.item(workspace: picked.workspace, id: picked.id)
        }) { [weak self] result in
            // A newer selection, or the panel shut, since the read
            // went out: its own read (or none) decides.
            guard let self, self.selected == picked else { return }
            switch result {
            case .success(let info?): self.setDetail(info, of: picked)
            case .success(nil): self.clearItem()
            case .failure: break
            }
        }
    }

    private func setDetail(_ info: ItemInfo, of selection: ItemSelection) {
        detail = info
        detailOf = selection
    }

    func closeItem() {
        clearItem()
    }

    private func clearItem() {
        capture = nil
        following = nil
        promoted = nil
        titleEditOf = nil
        selected = nil
        detail = nil
        detailOf = nil
    }

    /// A shared workspace's name, for the panel; nil for Home, which
    /// a tray row names by its id.
    func sharedWorkspaceName(_ workspace: String?) -> String? {
        guard let section = sections.first(where: { $0.workspace.docId == workspace }),
              !section.workspace.home
        else { return nil }
        return section.workspace.name
    }

    func select(workspace: String?, list: String) {
        // A workspace's Inbox is the one Inbox: whatever asks for one
        // (search, the tray, a reminder, a list gone) gets the lens,
        // filtered as it was left unless the filter hides that
        // workspace, when it shows every workspace again.
        if list == Self.inbox {
            let section = sections.first { $0.target == workspace || $0.id == workspace }
            if let section, !inboxShown.contains(where: { $0.id == section.id }) { clearInboxFilter() }
            return select(lens: .inbox)
        }
        reveal = true
        if lens == nil, workspace == self.workspace, list == self.list {
            reload()
            return
        }
        lens = nil
        clearItem()
        selectedFile = nil
        fileRenameOf = nil
        self.workspace = workspace
        self.list = list
        generation += 1
        reload()
    }

    /// Fold or unfold a workspace's group.
    func setCollapsed(_ docId: String, _ folded: Bool) {
        if folded { collapsed.insert(docId) } else { collapsed.remove(docId) }
        UserDefaults.standard.set(collapsed.sorted(), forKey: Self.collapsedKey)
    }

    /// Fold or unfold the nested lists under list `id`.
    func setListFolded(_ id: String, _ folded: Bool) {
        guard foldedLists.contains(id) != folded else { return }
        if folded { foldedLists.insert(id) } else { foldedLists.remove(id) }
        if foldedLists.isEmpty {
            UserDefaults.standard.removeObject(forKey: Self.foldedListsKey)
        } else {
            UserDefaults.standard.set(foldedLists.sorted(), forKey: Self.foldedListsKey)
        }
    }

    /// A workspace's lists as the sidebar shows them: tree order, a
    /// folded group's children left out.
    func sidebarRows(_ section: NavSection) -> [ListTreeRow] {
        section.tree { foldedLists.contains($0) }
    }

    private func clearLenses() {
        starred = []
        assigned = []
        inbox = []
        agenda = []
        done = []
        binned = []
        files = []
        fileUploads = []
        fileToSelect = nil
        selectedFile = nil
        fileRenameOf = nil
        calendarCount = 0
        eventDays = []
    }

    private func clear() {
        sections = []
        ownsWorkspace = [:]
        memberCounts = [:]
        items = []
        clearLenses()
        clearItem()
        generation += 1
    }

    private struct Snapshot {
        var sections: [NavSection]
        var accountId: String?
        var lens: Lens?
        var workspace: String?
        var list: String
        var items: [Item]
        var starred: [StarredItem] = []
        var assigned: [AssignedRow] = []
        var inbox: [InboxRow] = []
        var agenda: [AgendaGroup] = []
        var calendarChecked: [String] = []
        var done: [DoneRow] = []
        var boardDone: [Item] = []
        var binned: [BinEntry] = []
        var files: [FileEntry] = []
        var calendarCount = 0
        var eventDays: Set<CalDay> = []
        /// The selection the read was made for, and its item.
        var selected: ItemSelection?
        var detail: ItemInfo?
    }

    /// Read everything shown, in one turn of the call queue so the
    /// parts agree with each other.
    func reload() {
        guard visible, let calls = engine.calls else { return }
        let workspace = workspace, list = list, generation = generation, lens = lens
        let picked = selected, doneChoice = doneFilterChoice
        let boards = boardKeys
        let calendarOptions = Self.calendarOptions(picked: lens == .agenda ? agendaPicked : nil)
        let marksEvents = UserDefaults.standard.bool(forKey: navMiniCalShownKey)
        let inboxFilter = inboxFilterChoice
        let asked = Date()
        var began = asked, ended = asked
        calls.run({ engine -> Snapshot in
            began = Date()
            defer { ended = Date() }
            let workspaces = try engine.workspaces()
            // A workspace that has gone (deleted, left, another
            // account's) falls back to Home, and a list that has gone
            // to the Inbox, rather than failing the read.
            // Home is the nil selection, whether it was asked for by
            // its id (a tray row carries one) or not at all.
            let found = workspaces.first { $0.docId == workspace }
            let selected = found.map { $0.home ? nil : $0.docId } ?? nil
            let gone = workspace != nil && found == nil
            let sections = try workspaces.map { workspace in
                let target = workspace.home ? nil : workspace.docId
                return NavSection(workspace: workspace, lists: try engine.lists(workspace: target, filter: .all))
            }
            let lists = sections.first { $0.target == selected }?.lists ?? []
            let known = list == Self.inbox || lists.contains { $0.id == list }
            let shown = !gone && known ? list : Self.inbox
            // No list is the Inbox's: the lens over every workspace's.
            let shownLens: Lens? = lens == nil && shown == Self.inbox ? .inbox : lens
            var snapshot = Snapshot(
                sections: sections, lens: shownLens, workspace: selected,
                list: shown, items: [])
            snapshot.accountId = try engine.account()?.accountId
            snapshot.starred = try engine.starred()
            snapshot.binned = try engine.binned()
            snapshot.calendarCount = Int(try engine.calendarCount())
            if marksEvents {
                snapshot.eventDays = Set(try engine.eventDays().compactMap(CalDay.init(stamp:)))
            }
            snapshot.assigned = try engine.assigned().map { entry in
                let section = sections.first { $0.id == entry.docId }
                return AssignedRow(
                    item: entry.item, workspace: entry.docId, workspaceName: section?.workspace.name)
            }
            snapshot.inbox = try engine.inbox(filter: inboxFilter).map {
                InboxRow(item: $0.item, workspace: $0.docId)
            }
            switch shownLens {
            case .inbox, .starred, .assigned, .bin:
                break
            case .files:
                snapshot.files = try engine.files()
            case .agenda:
                snapshot.agenda = try engine.calendar(options: calendarOptions)
                snapshot.calendarChecked = try engine.calendarCheckedDocs()
            case .done:
                // One read over every workspace, merged and filtered
                // in Rust; the filter narrowed to the sections just
                // read, so the two agree. All of them, as the web has
                // it: the list mounts only the rows in sight.
                let filter = Self.effectiveDoneFilter(doneChoice, sections: sections)
                snapshot.done = try engine.doneEverywhere(filter: filter, limit: .max).map {
                    entry in
                    let section = sections.first { $0.id == entry.docId }
                    return DoneRow(
                        item: entry.item, workspace: entry.docId, workspaceName: section?.workspace.name)
                }
            case nil:
                // A board has a Done lane: the list's closed items too.
                let board = boards.contains(ListViewStore.key(selected, shown))
                let all = try engine.items(workspace: selected, list: shown, includeDone: board)
                snapshot.items = all.filter { !Self.isClosed($0) }
                snapshot.boardDone = all.filter(Self.isClosed).sorted(by: Self.newestClosedFirst)
            }
            if let picked {
                snapshot.selected = picked
                // Whatever the reason it cannot be read, there is no
                // page to show: the panel closes.
                snapshot.detail = try? engine.item(workspace: picked.workspace, id: picked.id)
            }
            return snapshot
        }) { [weak self] result in
            guard let self, generation == self.generation else { return }
            if Self.timing, case .success(let snapshot) = result {
                let landed = Date()
                var rows: Int = snapshot.items.count + snapshot.done.count
                for group in snapshot.agenda { rows += group.rows.count }
                if snapshot.lens == .starred { rows += snapshot.starred.count }
                if snapshot.lens == .bin { rows += snapshot.binned.count }
                if snapshot.lens == .inbox { rows += snapshot.inbox.count }
                let workspaces: Int = snapshot.sections.count
                // Two turns of the main queue, so SwiftUI's update for
                // the rows set below has run in between.
                DispatchQueue.main.async {
                    DispatchQueue.main.async {
                        let ms = { (a: Date, b: Date) -> String in
                            String(format: "%.1f", b.timeIntervalSince(a) * 1000)
                        }
                        var line = "reload: queued " + ms(asked, began) + " ms, read " + ms(began, ended)
                        line += " ms, to main " + ms(ended, landed) + " ms, render " + ms(landed, Date())
                        line += " ms, \(rows) rows, \(workspaces) workspaces\n"
                        FileHandle.standardError.write(Data(line.utf8))
                    }
                }
            }
            switch result {
            case .success(let snapshot):
                self.sections = snapshot.sections
                self.accountId = snapshot.accountId
                self.refreshRoles()
                self.workspace = snapshot.workspace
                self.list = snapshot.list
                // A list gone, or the Inbox asked for as a list: the lens.
                if self.lens != snapshot.lens { self.lens = snapshot.lens }
                self.shown = Surface(lens: snapshot.lens, workspace: snapshot.workspace, list: snapshot.list)
                SurfaceStore.save(self.shown)
                self.items = snapshot.items
                self.starred = snapshot.starred
                self.assigned = snapshot.assigned
                self.inbox = snapshot.inbox
                self.agenda = snapshot.agenda
                self.calendarCheckedDocs = snapshot.calendarChecked
                self.done = snapshot.done
                self.boardDone = snapshot.boardDone
                self.binned = snapshot.binned
                self.files = snapshot.files
                // A file that has gone (removed here or elsewhere, its
                // item deleted) is no selection.
                if let id = self.selectedFile, !snapshot.files.contains(where: { $0.file.id == id }) {
                    self.selectedFile = nil
                    self.fileRenameOf = nil
                }
                self.followStorage()
                // An upload's row goes as the file's own comes.
                if !self.fileUploads.isEmpty {
                    self.fileUploads.removeAll { upload in
                        guard let id = upload.fileId else { return false }
                        return snapshot.lens != .files || snapshot.files.contains { $0.file.id == id }
                    }
                }
                if let id = self.fileToSelect, snapshot.files.contains(where: { $0.file.id == id }) {
                    self.selectFile(id)
                }
                self.calendarCount = snapshot.calendarCount
                if self.eventDays != snapshot.eventDays { self.eventDays = snapshot.eventDays }
                if snapshot.lens != .agenda, self.agendaDays != nil { self.agendaDays = nil }
                if snapshot.lens == .agenda, let day = self.dayToJump {
                    self.dayToJump = nil
                    self.dayJumps += 1
                    self.agendaDayJump = AgendaDayJump(serial: self.dayJumps, day: day)
                }
                // An item selected since the read went out keeps the
                // old page until its own read lands.
                if let picked = snapshot.selected, picked == self.selected {
                    if let detail = snapshot.detail {
                        self.setDetail(detail, of: picked)
                        // The item a capture became is read: the panel
                        // goes from the capture to it in this pass.
                        if let capture = self.capture, capture.sent, self.following == picked.id {
                            self.promoted = (picked.id, capture.identity)
                            self.capture = nil
                            self.following = nil
                        }
                    } else {
                        self.clearItem()
                    }
                }
                // With the rows they are now in.
                if self.unsettled > 0 {
                    self.captureSettled += self.unsettled
                    self.unsettled = 0
                }
                self.error = nil
                // The Bin emptied while shown: its sidebar row goes, so
                // the list under it comes back.
                let wasRestoring = self.restoring
                self.restoring = false
                if snapshot.lens == .bin, snapshot.binned.isEmpty, self.lens == .bin {
                    self.select(workspace: snapshot.workspace, list: snapshot.list)
                    return
                }
                if wasRestoring, snapshot.lens == .assigned, snapshot.assigned.isEmpty, self.lens == .assigned {
                    self.select(workspace: snapshot.workspace, list: snapshot.list)
                    return
                }
                if self.reveal {
                    self.reveal = false
                    if let shown = snapshot.sections.first(where: { $0.target == snapshot.workspace }),
                       self.collapsed.contains(shown.id) {
                        self.setCollapsed(shown.id, false)
                    }
                }
            case .failure(EngineError.Stopped):
                // The engine went under the read; its end clears the
                // window and the next one fills it.
                break
            case .failure(let error):
                self.error = engineErrorMessage(error)
            }
        }
    }

    /// A write, then the reread that shows it. The engine's `Changed`
    /// would bring the reread too; this one is ordered after the write.
    private func write(_ body: @escaping (Engine) throws -> Void) {
        guard let calls = engine.calls else {
            error = engineErrorMessage(EngineError.Stopped)
            return
        }
        let asked = Date()
        var began = asked, ended = asked
        calls.run({ engine in
            began = Date()
            defer { ended = Date() }
            try body(engine)
        }) { [weak self] result in
            guard let self else { return }
            if Self.timing {
                let ms = { (a: Date, b: Date) -> String in String(format: "%.1f", b.timeIntervalSince(a) * 1000) }
                let line = "write: queued " + ms(asked, began) + " ms, write " + ms(began, ended)
                    + " ms, to main " + ms(ended, Date()) + " ms\n"
                FileHandle.standardError.write(Data(line.utf8))
            }
            if case .failure(let error) = result {
                self.error = engineErrorMessage(error)
            } else {
                self.reload()
            }
        }
    }

    func tick(_ item: Item) {
        let workspace = shown.workspace
        noteClose(item.id, closed: true)
        write { try $0.setDone(workspace: workspace, id: item.id, done: true) }
    }

    /// A close or reopen for the rows' linger. The last few are enough:
    /// a list takes the new ones at its next update.
    private func noteClose(_ id: String, closed: Bool) {
        let serial = (closes.last?.serial ?? 0) + 1
        closes = Array((closes + [ItemListClose(serial: serial, id: id, closed: closed)]).suffix(16))
    }

    /// Untick a row Starred still shows from its tick: reopened and
    /// starred again directly above `before` (`Engine.reopenIntoStarred`,
    /// one Undo step), so it is back where it was.
    func reopenIntoStarred(workspace: String?, id: String, before: String?) {
        noteClose(id, closed: false)
        write { try $0.reopenIntoStarred(item: ItemRef(workspace: workspace, id: id), before: before) }
    }

    /// Tick or untick a lens's row, in its own workspace.
    func setDone(workspace: String?, id: String, done: Bool) {
        noteClose(id, closed: done)
        write { try $0.setDone(workspace: workspace, id: id, done: done) }
    }

    /// Retitle an item, with what the new title does to its pending
    /// date suggestion (`WhenSuggest.edit`, as on iOS).
    func setText(workspace: String?, item: ItemInfo, text: String) {
        let id = item.item.id
        let suggestion: SuggestionChange
        switch WhenSuggest.edit(
            title: text, was: item.item.text, when: item.item.when, pending: item.item.whenSuggested,
            closed: item.closedAt != nil)
        {
        case .keep: suggestion = .keep
        case .clear: suggestion = .clear
        case .set(let when): suggestion = .set(when: when)
        }
        write { try $0.setText(workspace: workspace, id: id, text: text, suggestion: suggestion) }
    }

    /// The lists an item of `workspace` can be moved to: its Inbox,
    /// then its active lists in the doc's order.
    func moveLists(workspace: String?) -> [PanelList] {
        moveLists(section(workspace))
    }

    /// The section of a workspace named either way a row names one:
    /// as a typed call takes it (nil for Home), or by its doc id, which
    /// the Calendar, Starred and Bin rows and the tray give for Home
    /// too.
    private func section(_ workspace: String?) -> NavSection? {
        sections.first { $0.target == workspace || $0.workspace.docId == workspace }
    }

    private func moveLists(_ section: NavSection?) -> [PanelList] {
        section?.pickerLists ?? [PanelList(id: Self.inbox, name: String(localized: "Inbox"), icon: nil)]
    }

    /// Every other open workspace with the lists an item of
    /// `workspace` can be moved to there, in the sidebar's order.
    func otherMoveLists(workspace: String?) -> [PanelListGroup] {
        let own = section(workspace)?.id
        return sections.filter { $0.id != own }.map {
            PanelListGroup(
                workspace: $0.target, name: workspaceLabel($0.target), shared: !$0.workspace.home,
                lists: moveLists($0))
        }
    }

    /// A workspace's name as the sidebar heads it.
    func workspaceLabel(_ workspace: String?) -> String {
        guard let found = section(workspace)?.workspace, !found.home
        else { return String(localized: "Personal") }
        return found.name ?? found.docId
    }

    /// Move an item to a list of another workspace
    /// (`Engine.moveItemAcross`, spec/sharing-plan.md "Cross-doc
    /// move"): it keeps its id and its star, and one Undo takes it
    /// back. Asks first only when the audience changes, as the web
    /// does: into a workspace with other members, or out of one.
    /// The panel follows the item to its new workspace.
    func moveItemAcross(from source: String?, id: String, to target: String?, list: String, on window: NSWindow?) {
        let exposes = hasOtherMembers(target), removes = hasOtherMembers(source)
        let move = { [weak self] in
            guard let self else { return }
            guard let calls = engine.calls else {
                error = engineErrorMessage(EngineError.Stopped)
                return
            }
            calls.run({
                try $0.moveItemAcross(item: ItemRef(workspace: source, id: id), to: target, list: list)
            }) { [weak self] result in
                guard let self else { return }
                if case .failure(let error) = result {
                    self.error = engineErrorMessage(error)
                    return
                }
                if selected == ItemSelection(workspace: source, id: id) {
                    let moved = ItemSelection(workspace: target, id: id)
                    if detailOf == selected { detailOf = moved }
                    selected = moved
                }
                reload()
            }
        }
        guard exposes || removes else { return move() }
        MoveConfirm.across(
            to: workspaceLabel(target),
            exposes: exposes ? .some(target.flatMap { memberCounts[$0] }) : nil,
            removesFrom: removes ? workspaceLabel(source) : nil,
            on: window, then: move)
    }

    /// Move an item to another list of its own workspace
    /// (`Engine.moveItem`).
    func moveItem(workspace: String?, id: String, list: String) {
        write { try $0.moveItem(workspace: workspace, id: id, list: list) }
    }

    /// Set or clear an item's place (`Engine.setPlace`). `exact` writes
    /// a known place as it is; otherwise the engine may fill a bare
    /// label from a known place of that label (spec/place-plan.md).
    func setPlace(workspace: String?, id: String, place: Place?, exact: Bool = false) {
        write { try $0.setPlace(workspace: workspace, id: id, place: place, exact: exact) }
    }

    /// Set or clear an item's planned date, and its duration in the
    /// same call (`Engine.setWhen`).
    func setWhen(workspace: String?, id: String, when: String?, duration: DurationChange) {
        write { try $0.setWhen(workspace: workspace, id: id, when: when, duration: duration) }
    }

    /// Fix an item's timed date to an IANA zone, its clock digits
    /// kept, or make it floating again (nil) (`Engine.setWhenZone`).
    func setWhenZone(workspace: String?, id: String, zone: String?) {
        write { try $0.setWhenZone(workspace: workspace, id: id, zone: zone) }
    }

    /// Calendar rows let go on `day` (`YYYY-MM-DD`): each item's `when`
    /// moves there with its clock time and length kept (`AgendaDrop`,
    /// the web's `dropOnDay`). One write (`Engine.setWhenMany`), so one
    /// undo step. A closed task stays where it is; a repeating event's
    /// row takes its whole series with it. Returns the rows that move.
    func reschedule(_ rows: [AgendaEntry], to day: String) -> [AgendaEntry] {
        var moving: [AgendaEntry] = []
        var writes: [ItemWhen] = []
        for row in rows {
            let closedTask = row.state.isClosed && !(row.event && row.when != nil)
            guard case .when(let when) = AgendaDrop.write(
                when: row.when, closedTask: closedTask, weekdays: row.repeats?.namesWeekdays ?? false,
                day: day)
            else { continue }
            moving.append(row)
            writes.append(ItemWhen(item: ItemRef(workspace: row.docId, id: row.id), when: when, from: row.when))
        }
        if !writes.isEmpty { write { [writes] in try $0.setWhenMany(items: writes) } }
        return moving
    }

    /// Assign an item to one member of its workspace by account id, or
    /// unassign it (nil) (`Engine.setAssignee`).
    func setAssignee(workspace: String?, id: String, assignee: String?) {
        write { try $0.setAssignee(workspace: workspace, id: id, assignee: assignee) }
    }

    /// One write of the item panel's notes field (`NotesField.swift`,
    /// `Engine.editNotes`): the change from `write.base` to
    /// `write.text`, merged onto the notes as they stand. `done` gets
    /// the notes as it left them, nil when it failed. No reread asked
    /// for: the field already shows what it wrote, and the engine's
    /// `changed` brings the rest. `blocking` is for the write made as
    /// the app quits, which has to land before the engine stops.
    func editNotes(
        workspace: String?, id: String, write: NotesWrite, blocking: Bool, done: @escaping (String?) -> Void
    ) {
        guard let calls = engine.calls else { return done(nil) }
        let call = { (engine: Engine) in
            try engine.editNotes(
                workspace: workspace, id: id, base: write.base, text: write.text, session: write.session)
        }
        if blocking { return done(try? call(calls.engine)) }
        calls.run(call) { [weak self] result in
            switch result {
            case .success(let notes): done(notes)
            case .failure(let error):
                if case EngineError.Stopped = error {} else { self?.error = engineErrorMessage(error) }
                done(nil)
            }
        }
    }

    /// The item panel's attachments (spec/attachments.md). The bytes
    /// are the server's, so attaching and opening are round trips to
    /// it, off the doc calls' queue like the sharing calls.
    ///
    /// Upload one file and attach it to the workspace
    /// (`Engine.attachFile`; a file is the workspace's, the notes name
    /// it): what they name it by, once its entry is in the doc. With
    /// `image`, its size, it is a picture the notes draw.
    func attachFile(
        workspace: String?, url: URL, image: NotesImageSize?,
        done: @escaping (Result<NotesFileRef, Error>) -> Void
    ) {
        sharing({ engine in
            // The picker's grant on a file outside the sandbox.
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let mime = AttachmentFiles.mime(of: url)
            let file = try engine.attachFile(
                workspace: workspace, path: url.path, name: url.lastPathComponent, mime: mime,
                width: image?.width, height: image?.height)
            // The doc may have cleaned the name.
            let name = (try? engine.file(workspace: workspace, fileId: file))?.name ?? url.lastPathComponent
            return NotesFileRef(id: file, name: name, image: image != nil)
        }) { [weak self] result in
            if case .success = result { self?.reload() }
            done(result)
        }
    }

    /// An attach failed whose notes are no longer on screen to say so.
    func attachFailed(_ error: Error) {
        if case EngineError.Stopped = error { return }
        self.error = engineErrorMessage(error)
    }

    /// A file by its id, whichever item of the workspace owns it
    /// (`Engine.file`); nil when there is none.
    func findFile(workspace: String?, id: String, done: @escaping (Result<ItemFile?, Error>) -> Void) {
        guard let calls = engine.calls else {
            DispatchQueue.main.async { done(.failure(EngineError.Stopped)) }
            return
        }
        calls.run({ try $0.file(workspace: workspace, fileId: id) }, completion: done)
    }

    /// Fetch an attachment into the Downloads folder
    /// (`Engine.fetchFile`), under its own name or the next free one;
    /// where it landed.
    func openFile(workspace: String?, file: ItemFile, done: @escaping (Result<URL, Error>) -> Void) {
        sharing({ engine in
            let url = try AttachmentFiles.downloadURL(name: file.name)
            try engine.fetchFile(workspace: workspace, fileId: file.id, dest: url.path)
            return url
        }, done: done)
    }

    /// The bytes of a picture the notes draw (`Engine.fetchImage`):
    /// from the device's image cache, else fetched and kept there. Nil
    /// for a file that is no picture.
    func fetchImage(workspace: String?, file: ItemFile, done: @escaping (Result<Data?, Error>) -> Void) {
        sharing({ try $0.fetchImage(workspace: workspace, fileId: file.id) }, done: done)
    }

    /// Remove an attachment for good (`Engine.removeFile`): no undo
    /// step, so the panel asks first.
    func removeFile(workspace: String?, fileId: String) {
        write { try $0.removeFile(workspace: workspace, fileId: fileId) }
    }

    // MARK: The Files page (spec/attachments.md "Files page")

    /// The selected file's row, while the Files page is what is shown
    /// and its filter lets the file through.
    var currentFile: FileEntry? {
        guard shown.lens == .files, let id = selectedFile else { return nil }
        return filesShown.first { $0.file.id == id }
    }

    /// Select a file of the Files page; nil drops the selection.
    func selectFile(_ id: String?) {
        fileToSelect = nil
        guard id != selectedFile else { return }
        selectedFile = id
        fileRenameOf = nil
    }

    /// The workspaces the toolbar's upload button offers, as the
    /// sidebar heads them; none while signed out.
    var uploadTargets: [(workspace: String?, name: String, full: Bool)] {
        guard accountId?.isEmpty == false else { return [] }
        return sections.map {
            ($0.target, workspaceLabel($0.target), fullWorkspaces.contains($0.workspace.docId))
        }
    }

    /// Keep `fullWorkspaces` in step while the Files page is up: asked
    /// as it is entered, and a moment after its files change (a delete
    /// here reaches the server just after its row goes).
    private func followStorage() {
        guard shown.lens == .files, accountId?.isEmpty == false else {
            storageOf = nil
            return
        }
        let ids = Set(files.map(\.file.id))
        guard ids != storageOf else { return }
        let entered = storageOf == nil
        storageOf = ids
        refreshStorage(after: entered ? 0 : 2)
    }

    /// Ask the server which workspaces have no room. The last answer
    /// stands until the next: before the first, and offline, nothing is
    /// held back that was not, and the server has the last word.
    private func refreshStorage(after delay: TimeInterval) {
        storageAsk?.cancel()
        let ask = DispatchWorkItem { [weak self] in
            self?.sharing({ try $0.storage() }) { [weak self] result in
                guard case .success(let storage) = result else { return }
                self?.fullWorkspaces = Set(storage.docs.filter(\.full).map(\.docId))
            }
        }
        storageAsk = ask
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: ask)
    }

    /// Put files straight into a workspace, named by no item: one after
    /// the other, as they are (a picture's size in pixels goes on its
    /// entry). Each is a row until the doc has it. When all are up the
    /// last one is selected, unless the selection moved or the page was
    /// left meanwhile.
    func uploadFiles(_ urls: [URL], to workspace: String?) {
        guard !urls.isEmpty, let docId = section(workspace)?.workspace.docId else { return }
        let added = urls.map { url in
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
            return FileUpload(url: url, docId: docId, size: UInt64(size))
        }
        // Into a workspace the filter hides: back to every workspace, so
        // the upload can be seen.
        if !FilesFilter.admits(filesPicked, docId) { clearFilesFilter() }
        fileUploads = added + fileUploads
        upload(added[...], to: workspace, before: selectedFile, last: nil)
    }

    private func upload(_ waiting: ArraySlice<FileUpload>, to workspace: String?, before: String?, last: String?) {
        guard let next = waiting.first else {
            refreshStorage(after: 0)
            guard let last, lens == .files, selectedFile == before else { return }
            if files.contains(where: { $0.file.id == last }) { selectFile(last) } else { fileToSelect = last }
            return
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            // The picker's grant on a file outside the sandbox.
            let scoped = next.url.startAccessingSecurityScopedResource()
            let image = NotesImages.prepare(next.url, shrink: false).size
            if scoped { next.url.stopAccessingSecurityScopedResource() }
            DispatchQueue.main.async {
                self?.attachFile(workspace: workspace, url: next.url, image: image) { [weak self] result in
                    guard let self else { return }
                    var last = last
                    let at = self.fileUploads.firstIndex { $0.id == next.id }
                    switch result {
                    case .success(let file):
                        last = file.id
                        if let at { self.fileUploads[at].fileId = file.id }
                    case .failure(let error):
                        if let at { self.fileUploads[at].error = engineErrorMessage(error) }
                    }
                    self.upload(waiting.dropFirst(), to: workspace, before: before, last: last)
                }
            }
        }
    }

    func dismissUpload(_ upload: FileUpload) {
        fileUploads.removeAll { $0.id == upload.id }
    }

    /// The calls' name for a row's workspace: nil for Home, which a
    /// row names by its id like any other.
    private func target(of entry: FileEntry) -> String? {
        sections.first { $0.workspace.docId == entry.docId }?.target
    }

    /// Save a file into the Downloads folder and show it in the Finder
    /// (a row's double-click, Return, "Download"). Its row says so
    /// meanwhile, and why when it fails.
    func saveFile(_ entry: FileEntry) {
        let id = entry.file.id
        guard !filesSaving.contains(id) else { return }
        filesSaving.insert(id)
        fileFailures[id] = nil
        openFile(workspace: target(of: entry), file: entry.file) { [weak self] result in
            guard let self else { return }
            self.filesSaving.remove(id)
            switch result {
            case .success(let url): NSWorkspace.shared.activateFileViewerSelecting([url])
            case .failure(EngineError.Stopped): break
            case .failure(let error): self.fileFailures[id] = engineErrorMessage(error)
            }
        }
    }

    /// Fetch a file to where its row was dropped (`FilePromise`). Its
    /// row says so meanwhile, and why when it fails, as a download's.
    /// By way of a temp file, so nothing half written is seen there and
    /// a file already of that name is never written over.
    func deliverFile(_ entry: FileEntry, to dest: URL, done: @escaping (Error?) -> Void) {
        let id = entry.file.id, workspace = target(of: entry)
        filesSaving.insert(id)
        fileFailures[id] = nil
        sharing({ engine in
            let temp = try AttachmentFiles.tempURL(name: entry.file.name)
            defer { AttachmentFiles.discard(temp) }
            try engine.fetchFile(workspace: workspace, fileId: id, dest: temp.path)
            try FileManager.default.moveItem(at: temp, to: dest)
        }) { [weak self] (result: Result<Void, Error>) in
            self?.filesSaving.remove(id)
            switch result {
            case .success: done(nil)
            case .failure(let error):
                if case EngineError.Stopped = error {} else { self?.fileFailures[id] = engineErrorMessage(error) }
                done(error)
            }
        }
    }

    /// The bytes of a file's preview (`fetchImage`); nil for a file
    /// that is no picture by its bytes.
    func filePreview(_ entry: FileEntry, done: @escaping (Result<Data?, Error>) -> Void) {
        fetchImage(workspace: target(of: entry), file: entry.file, done: done)
    }

    /// Rename a file by its name's stem (`Engine.renameFile`): the
    /// suffix stays. One undo step.
    func renameFile(_ entry: FileEntry, stem: String) {
        let workspace = target(of: entry), id = entry.file.id
        write { try $0.renameFile(workspace: workspace, fileId: id, stem: stem) }
    }

    /// A row's "Rename": the file is selected and the panel's name
    /// field takes the caret.
    func askFileRename(_ id: String) {
        fileToSelect = nil
        selectedFile = id
        fileRenameOf = id
    }

    func fileRenameTaken() {
        fileRenameOf = nil
    }

    /// Delete a file for good, asked first: the server destroys the
    /// bytes and no undo brings it back.
    func deleteFile(_ entry: FileEntry, on window: NSWindow?) {
        FileConfirm.delete(name: entry.file.name, on: window) { [weak self] in
            guard let self else { return }
            if self.selectedFile == entry.file.id { self.selectFile(nil) }
            self.removeFile(workspace: self.target(of: entry), fileId: entry.file.id)
        }
    }

    /// Open item `id`, one whose notes name the file, where it is now:
    /// the Bin, Done, or its list.
    func openItem(_ id: String, of entry: FileEntry) {
        guard let calls = engine.calls else { return }
        let workspace = target(of: entry)
        calls.run({ try $0.item(workspace: workspace, id: id).item }) { [weak self] result in
            guard let self, case .success(let item) = result else { return }
            if item.binnedAt != nil {
                self.select(lens: .bin)
            } else if Self.isClosed(item) {
                self.select(lens: .done)
            } else {
                self.select(workspace: workspace, list: item.listId)
            }
            self.selectItem(workspace: workspace, id: id)
            self.focusContent()
        }
    }

    /// What the item panel's assignee row offers for an item of
    /// `workspace` (spec/sharing-plan.md "Assignment"): nil for Home,
    /// where there is no row; any other workspace has one, a
    /// workspace of one included, with its members when the list is
    /// known.
    func assignment(workspace: String?) -> PanelAssignment? {
        guard let workspace, sharedWorkspaceName(workspace) != nil else { return nil }
        return PanelAssignment(members: members[workspace])
    }

    /// Ask for or stop an alert near an item's place: the account's
    /// own choice, kept in Home (`Engine.setPlaceAlert`).
    func setPlaceAlert(workspace: String?, id: String, on: Bool) {
        write { try $0.setPlaceAlert(workspace: workspace, id: id, on: on) }
    }

    /// Mark a dated item an event, or a task again (`Engine.setEvent`).
    func setEvent(workspace: String?, id: String, event: Bool) {
        write { try $0.setEvent(workspace: workspace, id: id, event: event) }
    }

    /// Set how an event repeats, or stop it (nil) (`Engine.setRepeat`).
    func setRepeat(workspace: String?, id: String, rule: RepeatRule?) {
        write { try $0.setRepeat(workspace: workspace, id: id, rule: rule) }
    }

    /// Set an item's length in whole minutes, or clear it (nil)
    /// (`Engine.setDuration`).
    func setDuration(workspace: String?, id: String, minutes: Int?) {
        write { try $0.setDuration(workspace: workspace, id: id, minutes: minutes.map { UInt32(clamping: $0) }) }
    }

    /// The account's known places matching `query` (all when empty),
    /// most recently used first, as the iOS place editor offers them.
    /// Nothing comes back on failure.
    func knownPlaces(matching query: String, limit: UInt32 = 6, completion: @escaping ([PlaceSuggestion]) -> Void) {
        guard let calls = engine.calls else { return }
        calls.run({ try $0.places(query: query, limit: limit) }) { result in
            if case .success(let rows) = result { completion(rows) }
        }
    }

    /// Search's hits for `query` over every open workspace
    /// (`Engine.find`, spec/search.md), ranked. `completion` gets nil
    /// on failure.
    func find(_ query: String, limit: UInt32, completion: @escaping ([FindHit]?) -> Void) {
        guard let calls = engine.calls else { return completion(nil) }
        calls.run({ try $0.find(query: query, limit: limit) }) { result in
            completion(try? result.get())
        }
    }

    /// Show what a search hit names. A list opens as a sidebar row
    /// would. An item opens its panel over where its row is: an Open
    /// one in its list, or with no list on the Calendar when it has a
    /// date and in the Inbox when it has none; a closed one in Done, a
    /// binned one in the Bin.
    func open(_ hit: FindHit) {
        // A hit names its doc by id, Home's included; the calls take
        // nil for Home.
        let workspace = sections.first { $0.workspace.docId == hit.docId }?.target
        switch hit.kind {
        case .list:
            select(workspace: workspace, list: hit.id)
        case .item:
            // In no list, or in one that is gone.
            let listless = hit.listId == nil || hit.listId == Self.inbox || hit.listName == nil
            switch hit.state {
            case .binned?: select(lens: .bin)
            case .done?, .cancelled?: select(lens: .done)
            // Its workspace or its day may be hidden from the Calendar
            // (`CalendarFilter.swift`): that stays as it was set, and
            // the panel opens with no row.
            case _ where listless && hit.dated: select(lens: .agenda)
            default: select(workspace: workspace, list: listless ? Self.inbox : hit.listId ?? Self.inbox)
            }
            selectItem(workspace: workspace, id: hit.id)
            reveals += 1
        }
    }

    /// Bumped as a search hit's item is opened: its row is brought into
    /// view even when it was the selected one, scrolled away from.
    private(set) var reveals = 0

    /// The shown list when it can be renamed from the title: a
    /// user-created list (the reserved ones and the lenses cannot).
    var renamableList: (workspace: String?, list: String, name: String)? {
        let workspace = shown.workspace, list = shown.list
        guard shown.lens == nil, list != Self.inbox,
              let found = sections.first(where: { $0.target == workspace })?.lists
                .first(where: { $0.id == list })
        else { return nil }
        return (workspace, list, found.name)
    }

    /// Rename a user-created list (`Engine.renameList`). A blank or
    /// unchanged name writes nothing, so no empty undo step.
    func renameList(workspace: String?, list: String, name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let current = sections.first { $0.target == workspace }?.lists.first { $0.id == list }?.name
        guard !name.isEmpty, name != current else { return }
        write { try $0.renameList(workspace: workspace, list: list, name: name) }
    }

    /// Set a user-created list's icon, or clear it with nil
    /// (`Engine.setListIcon`; the value is `ListIcon.stored`). One undo
    /// step a write: a swatch and then an icon are two.
    func setListIcon(workspace: String?, list: String, icon: String?) {
        write { try $0.setListIcon(workspace: workspace, list: list, icon: icon) }
    }

    /// The shown list, when it is an archived one (search opens one):
    /// the bar has Unarchive for it.
    var archivedList: (workspace: String?, list: String)? {
        let workspace = shown.workspace, list = shown.list
        guard shown.lens == nil,
              let found = sections.first(where: { $0.target == workspace })?.lists
                .first(where: { $0.id == list }),
              found.archivedAt != nil
        else { return nil }
        return (workspace, list)
    }

    /// Archive a user-created list, or bring one back
    /// (`Engine.setListArchived`, `spec/data-model.md` "Archived
    /// lists"): only the list's archived mark is written, its items
    /// stay where they are. One undo step (Edit › Undo). Archiving the
    /// shown list goes to the Inbox, as the web does: it has no row in
    /// the sidebar to be lit any more.
    func setListArchived(workspace: String?, list: String, archived: Bool) {
        if archived, lens == nil, workspace == self.workspace, list == self.list { select(lens: .inbox) }
        write { try $0.setListArchived(workspace: workspace, list: list, archived: archived) }
    }

    /// Delete a user-created list (`Engine.deleteList`): every item it
    /// held goes to the end of its workspace's Inbox queue, and with
    /// `.toBin` to the Bin too. One undo step (Edit › Undo) restores
    /// the list and its items. The caller has asked (`ListConfirm`).
    /// With the list shown, the reread falls back to the Inbox, where
    /// the items went.
    func deleteList(workspace: String?, list: String, mode: DeleteMode) {
        if lens == nil, workspace == self.workspace, list == self.list { clearItem() }
        write { try $0.deleteList(workspace: workspace, list: list, mode: mode) }
    }

    /// Move an item to any workflow state (`Engine.setState`).
    func setState(workspace: String?, id: String, state: ItemState) {
        noteClose(id, closed: state.isClosed)
        write { try $0.setState(workspace: workspace, id: id, state: state) }
    }

    func setStarred(workspace: String?, id: String, starred: Bool) {
        write { try $0.setStarred(workspace: workspace, id: id, starred: starred) }
    }

    /// Whether Star on `refs` unstars: every one is starred already.
    func unstars(_ refs: [ItemRef]) -> Bool {
        !refs.isEmpty && refs.allSatisfy { starredIds.contains($0.id) }
    }

    /// Star (S, "Star" in a row's menu): `refs` on top of Starred in
    /// the order given (`Engine.starItems`, which passes over the
    /// starred and the closed ones), or off Starred when every one is
    /// on it. There is no call to unstar many, so each is unstarred in
    /// turn inside the one write, as on iOS.
    func toggleStar(_ refs: [ItemRef]) {
        guard !refs.isEmpty else { return }
        if unstars(refs) {
            write { engine in
                for ref in refs { try engine.setStarred(workspace: ref.workspace, id: ref.id, starred: false) }
            }
        } else {
            write { try $0.starItems(items: refs) }
        }
    }

    /// Copy an item beside itself in its own list
    /// (`Engine.duplicateItem`). On Starred the copy is starred too,
    /// under the row it came from, as on iOS.
    func duplicate(workspace: String?, id: String) {
        let star = shown.lens == .starred
        write { _ = try $0.duplicateItem(workspace: workspace, id: id, star: star) }
    }

    // MARK: Copy and paste

    /// What Edit › Copy takes: the rows selected, else the panel's item.
    var copyable: [ItemRef] {
        let rows = selectedRows
        if !rows.isEmpty { return rows }
        return selected.map { [ItemRef(workspace: $0.workspace, id: $0.id)] } ?? []
    }

    /// `refs`, in the order given, onto the pasteboard as the web puts
    /// them (`ItemClipboard`): titles for any app, the whole items for a
    /// paste here or on the web. From Done, the text is its log.
    func copy(_ refs: [ItemRef]) {
        guard !refs.isEmpty else { return }
        guard let calls = engine.calls else {
            error = engineErrorMessage(EngineError.Stopped)
            return
        }
        let log = shown.lens == .done
        calls.run({ try $0.copyItems(items: refs, doneLog: log) }) { [weak self] result in
            switch result {
            case .success(let payloads): ItemClipboard.write(payloads)
            case .failure(let error): self?.error = engineErrorMessage(error)
            }
        }
    }

    /// Where a paste lands: a list or board, the Inbox (the workspace a
    /// new row there goes to), Starred. Nowhere on the other lenses,
    /// which own no items, as on the web.
    private enum PasteTarget {
        case list(workspace: String?, list: String)
        case starred
    }

    private var pasteTarget: PasteTarget? {
        switch shown.lens {
        case nil: return .list(workspace: shown.workspace, list: shown.list)
        case .inbox: return .list(workspace: inboxCaptureTarget, list: Self.inbox)
        case .starred: return .starred
        default: return nil
        }
    }

    /// Whether Edit › Paste has somewhere to put what is on the
    /// pasteboard.
    var canPaste: Bool { pasteTarget != nil && ItemClipboard.hasContent() }

    /// The pasteboard as new items, below the last row selected (the
    /// end without one): copies from here or the web as clones with
    /// their details, anything else one item a line. On a board, `lane`
    /// (the one with the keyboard) is every clone's state, as the web's
    /// paste takes the anchor card's lane; below the selected card
    /// there, else at the lane's foot. One undo step.
    func paste(lane: ItemState? = nil) {
        guard let target = pasteTarget else { return }
        let board = ItemClipboard.read()
        guard board.json != nil || board.html != nil || board.text != nil else { return }
        let lane = showsBoard ? lane : nil
        let after: String?
        if let lane {
            // Only a card of that lane anchors the paste.
            let cards = boardLanes.first { $0.state == lane }?.rows ?? []
            after = copyable.last { ref in cards.contains { $0.id == ref.id } }?.id
        } else {
            after = copyable.last?.id
        }
        write { engine in
            switch target {
            case .list(let workspace, let list):
                _ = try engine.pasteItems(
                    workspace: workspace, list: list, after: after, board: board, lane: lane)
            case .starred:
                _ = try engine.pasteStarred(after: after, board: board)
            }
        }
    }

    /// Send an item to the Bin (`Engine.setBinned`); its panel shuts
    /// with it. No confirmation: the Bin restores it.
    func bin(workspace: String?, id: String) {
        unshow([id])
        write { try $0.setBinned(workspace: workspace, id: id, binned: true) }
    }

    /// Send several items to the Bin in one step
    /// (`Engine.setBinnedMany`: one Undo brings them all back).
    func bin(_ refs: [ItemRef]) {
        unshow(Set(refs.map(\.id)))
        write { try $0.setBinnedMany(items: refs, binned: true) }
    }

    /// Items on their way to the Bin, gone from every lens's rows at
    /// once and not after the reread, in the same change as the panel
    /// letting go of them: no beat of the rows unselected.
    private func unshow(_ ids: Set<String>) {
        if let selected, ids.contains(selected.id) { clearItem() }
        items.removeAll { ids.contains($0.id) }
        boardDone.removeAll { ids.contains($0.id) }
        starred.removeAll { ids.contains($0.id) }
        done.removeAll { ids.contains($0.item.id) }
        assigned.removeAll { ids.contains($0.item.id) }
        inbox.removeAll { ids.contains($0.item.id) }
        if agenda.contains(where: { $0.rows.contains { ids.contains($0.id) } }) {
            // Overdue, or a day gone by, left with no rows goes too, as
            // the reread drops it; Today and the days ahead stay empty.
            let today = agenda.first { $0.today && !$0.overdue }?.day
            agenda = agenda.compactMap { group in
                var group = group
                group.rows.removeAll { ids.contains($0.id) }
                let gone = group.overdue || today.map { group.day < $0 } ?? false
                return group.rows.isEmpty && gone ? nil : group
            }
        }
    }

    /// The shown list's rows `ids` moved, as one block in list order,
    /// to directly above `before` (nil: the end): a drag in the list
    /// or ⌘↑ / ⌘↓ (`Engine.reorderItems`, one Undo step). The rows are
    /// put in their new order here first, so the list does not show
    /// the old one again while the write and its reread are out.
    func reorderItems(workspace: String?, ids: [String], before: String?) {
        items = Self.moved(items, ids: ids, before: before, id: \.id)
        write { try $0.reorderItems(workspace: workspace, ids: ids, before: before) }
    }

    // MARK: Board

    /// The lists shown as boards on this Mac (`ListViewStore`).
    private(set) var boardKeys = ListViewStore.load()
    /// The shown list's closed items, newest first: its board's Done
    /// lane. Read only while the list is shown as a board.
    private(set) var boardDone: [Item] = []

    /// The list shown is shown as a board (`BoardView`). Only a user
    /// list has one: the Inbox is a queue.
    var showsBoard: Bool {
        shown.lens == nil && boardKeys.contains(ListViewStore.key(shown.workspace, shown.list))
    }

    /// Show the list as a board, or as a list again.
    func setBoard(_ board: Bool) {
        guard shown.lens == nil, board != showsBoard else { return }
        let key = ListViewStore.key(shown.workspace, shown.list)
        if board { boardKeys.insert(key) } else { boardKeys.remove(key) }
        ListViewStore.save(boardKeys)
        // The Done lane's cards are read with the board.
        if board { reload() } else { boardDone = [] }
    }

    /// The lanes each board hides on this Mac (`ListViewStore`).
    private(set) var hiddenLaneKeys = ListViewStore.loadHidden()

    /// The lanes the shown board hides, left to right. None off a board.
    var hiddenLanes: [ItemState] {
        guard showsBoard else { return [] }
        let hidden = hiddenLaneKeys[ListViewStore.key(shown.workspace, shown.list)] ?? []
        return BoardView.states.filter(hidden.contains)
    }

    /// Hide a lane of the shown board, or show it again. Display only:
    /// no item changes. The last lane showing is not hidden.
    func setLane(_ lane: ItemState, hidden: Bool) {
        guard showsBoard, BoardView.states.contains(lane) else { return }
        let key = ListViewStore.key(shown.workspace, shown.list)
        var lanes = hiddenLaneKeys[key] ?? []
        if hidden {
            guard lanes.count < BoardView.states.count - 1 else { return }
            lanes.insert(lane)
        } else {
            lanes.remove(lane)
        }
        hiddenLaneKeys[key] = lanes.isEmpty ? nil : lanes
        ListViewStore.saveHidden(hiddenLaneKeys)
    }

    /// Every lane of the shown board, showing again.
    func unhideAllLanes() {
        guard showsBoard else { return }
        hiddenLaneKeys[ListViewStore.key(shown.workspace, shown.list)] = nil
        ListViewStore.saveHidden(hiddenLaneKeys)
    }

    private static func isClosed(_ item: Item) -> Bool {
        item.state == .done || item.state == .cancelled
    }

    /// The Done lane's order: by when the state was entered, newest
    /// first, then by id (`spec/board.md` "Lanes").
    private static func newestClosedFirst(_ a: Item, _ b: Item) -> Bool {
        a.lifecycleAt != b.lifecycleAt ? a.lifecycleAt > b.lifecycleAt : a.id < b.id
    }

    /// The board's lanes: the list's open items split by state, in the
    /// list's order, and its closed ones.
    /// A Done card says when it was closed (`stamp`, the Done view's).
    var boardLanes: [BoardLane] {
        let workspace = shown.workspace
        _ = stampsRead
        let now = Date()
        let row = { (item: Item) in
            ItemListRow(
                id: item.id, workspace: workspace, text: item.text, state: item.state,
                starred: self.starredIds.contains(item.id),
                stamp: item.state.isClosed ? MainWindowView.stamp(item.lifecycleAt, now: now) : nil,
                when: item.nextWhen ?? item.when)
        }
        return BoardView.states.map { state in
            let cards = state == .done ? boardDone : items.filter { $0.state == state }
            return BoardLane(state: state, rows: cards.map(row))
        }
    }

    /// Cards of one lane dropped into the lane `state`, above its card
    /// `before` (nil: at its end): `Engine.moveToLane`, one Undo step.
    /// The board takes the move at once, by the engine's own rules
    /// (`monoplan_api::moves::move_to_lane`), and the reread confirms it.
    func moveToLane(workspace: String?, ids: [String], state: ItemState, before: String?) {
        let moving = Set(ids)
        let fromOpen = items.filter { moving.contains($0.id) }
        if state == .done {
            // Done to Done is no move: the lane is by time.
            guard !fromOpen.isEmpty else { return }
            let now = Int64(Date().timeIntervalSince1970 * 1000)
            items.removeAll { moving.contains($0.id) }
            let closed = fromOpen.map { item -> Item in
                var item = item
                item.state = .done
                item.lifecycleAt = now
                return item
            }
            boardDone = (closed + boardDone).sorted(by: Self.newestClosedFirst)
        } else if fromOpen.isEmpty {
            // Out of Done: back at the place the list's order kept,
            // which only the reread knows. At the end until then.
            let back = boardDone.filter { moving.contains($0.id) }.map { item -> Item in
                var item = item
                item.state = state
                return item
            }
            guard !back.isEmpty else { return }
            boardDone.removeAll { moving.contains($0.id) }
            items += back
        } else {
            // The slot in the list's one order: above `before`, or
            // under the lane's last card that stays. An empty lane
            // names no slot, and the cards stay where they are.
            let remaining = items.filter { $0.state == state && !moving.contains($0.id) }.map(\.id)
            var anchor: String?? = nil
            if let before, remaining.contains(before) {
                anchor = .some(before)
            } else if let last = remaining.last, let at = items.firstIndex(where: { $0.id == last }) {
                anchor = .some(items[(at + 1)...].first { !moving.contains($0.id) }?.id)
            }
            items = items.map { item in
                guard moving.contains(item.id) else { return item }
                var item = item
                item.state = state
                return item
            }
            if let anchor { items = Self.moved(items, ids: ids, before: anchor, id: \.id) }
        }
        write { try $0.moveToLane(workspace: workspace, ids: ids, state: state, before: before) }
    }

    /// Place lists in a workspace's sidebar tree (`Engine.placeList`,
    /// `spec/nested-lists-plan.md`): each under its `parent` (nil: top
    /// level), directly above its sibling `before` (nil: the group's
    /// end), as `ListTree.drop` mapped a drag. The sidebar takes the
    /// new tree at once, as `reorderItems` does. False when it changes
    /// nothing, and nothing is written. The sidebar drags one
    /// list at a time (a parent's children ride with it, no call of
    /// their own), so a gesture is one call and one undo step.
    @discardableResult
    func placeLists(workspace: String?, _ placements: [ListTree.Placement]) -> Bool {
        guard let index = sections.firstIndex(where: { $0.target == workspace }) else { return false }
        let section = sections[index]
        var active = section.userLists
        for p in placements { active = Self.placed(active, p) }
        guard active.map(\.id) != section.userLists.map(\.id)
            || active.map(\.parent) != section.userLists.map(\.parent) else { return false }
        let rest = section.lists.filter { $0.archivedAt != nil || $0.id == Self.inbox }
        sections[index] = NavSection(workspace: section.workspace, lists: active + rest)
        write {
            for p in placements { try $0.placeList(workspace: workspace, id: p.id, parent: p.parent, before: p.before) }
        }
        return true
    }

    /// `Doc::place_list` on the sidebar's copy, so the tree is right
    /// before the engine answers: the row leaves, takes its parent,
    /// and lands right before `before`, or right after the group's last
    /// row (after the parent for an empty group, at the end at top
    /// level). The engine's answer replaces it.
    private static func placed(_ lists: [ListInfo], _ p: ListTree.Placement) -> [ListInfo] {
        guard var row = lists.first(where: { $0.id == p.id }) else { return lists }
        var rest = lists.filter { $0.id != p.id }
        row.parent = p.parent
        let at: Int
        if let before = p.before, let i = rest.firstIndex(where: { $0.id == before }) {
            at = i
        } else if let parent = p.parent {
            let group = rest.indices.filter { rest[$0].id == parent || rest[$0].parent == parent }
            at = (group.last ?? rest.count - 1) + 1
        } else {
            at = rest.count
        }
        rest.insert(row, at: min(at, rest.count))
        return rest
    }

    /// The same in Starred (`Engine.reorderStarred`).
    func reorderStarred(ids: [String], before: String?) {
        starred = Self.moved(starred, ids: ids, before: before, id: \.id)
        write { try $0.reorderStarred(ids: ids, before: before) }
    }

    private static func moved<Row>(_ rows: [Row], ids: [String], before: String?, id: (Row) -> String) -> [Row] {
        let moving = Set(ids)
        var rest = rows.filter { !moving.contains(id($0)) }
        let at = before.flatMap { key in rest.firstIndex { id($0) == key } } ?? rest.count
        rest.insert(contentsOf: rows.filter { moving.contains(id($0)) }, at: at)
        return rest
    }

    /// The sidebar rows that take items dragged from the list
    /// (`SidebarDrop.swift`).
    let drops = SidebarDrops()

    /// Rows dragged from the list, the Inbox, Starred, Assigned or Done, in the order shown, let
    /// go on a sidebar row (spec/mac-dnd-plan.md phase 3; the web's
    /// `onDndDragEnd`). One typed call each, so one Undo step:
    ///
    /// - A list: they become its first items
    ///   (`Engine.moveItemsAcross`), binned ones restored and Done ones
    ///   still Done. Rows of another workspace cross over, asked about
    ///   first when that changes who sees them.
    /// - The Inbox: each row goes to its own workspace's Inbox, queued
    ///   at its end (`Engine.moveItems`, one call per workspace, so one
    ///   Undo step per workspace). Nothing crosses workspaces.
    /// - Starred: each Open one not yet starred goes on top
    ///   (`Engine.starItems`); they stay in their lists.
    /// - The Bin: `Engine.setBinnedMany`.
    ///
    /// True when the rows are still where they were dragged from (the
    /// drop was on the list shown), and so stay selected.
    func drop(_ rows: [ItemListRow], on target: SidebarDropTarget, window: NSWindow?) -> Bool {
        let refs = rows.map { ItemRef(workspace: $0.workspace, id: $0.id) }
        guard !refs.isEmpty else { return false }
        let ids = Set(rows.map(\.id))
        switch target {
        case .bin:
            bin(refs)
            return false
        case .starred:
            write { try $0.starItems(items: refs) }
            return false
        case .inbox:
            // Each workspace's rows, workspaces in the order their first
            // row came; a row names Home either way (`section`).
            var groups: [(workspace: String?, ids: [String])] = []
            for row in rows {
                let key = section(row.workspace)?.target ?? row.workspace
                if let at = groups.firstIndex(where: { $0.workspace == key }) {
                    groups[at].ids.append(row.id)
                } else {
                    groups.append((key, [row.id]))
                }
            }
            let here = shown.lens == .inbox
            if !here {
                if let selected, ids.contains(selected.id) { clearItem() }
                // A lens's rows stay: they are starred, assigned or
                // Done wherever they live.
                if shown.lens == nil { items.removeAll { ids.contains($0.id) } }
            }
            write { engine in
                for group in groups {
                    try engine.moveItems(workspace: group.workspace, ids: group.ids, list: Self.inbox, index: 0)
                }
            }
            return here
        case .list(let workspace, let list):
            return move(refs, to: workspace, list: list, window: window)
        }
    }

    /// Items moved to a list of any workspace, as its first items
    /// (`Engine.moveItemsAcross`, one Undo step): a drop on the
    /// sidebar's row for it, or a pick in the move panel
    /// (`MovePanel.swift`). Those of another workspace cross over,
    /// asked about first when that changes who sees them. True when
    /// they stay on the list shown. `advance`: the row after those that
    /// leave is selected in their place (the move panel, for filing one
    /// item after another), where a drop leaves nothing selected.
    @discardableResult
    func move(
        _ refs: [ItemRef], to workspace: String?, list: String, window: NSWindow?, advance: Bool = false
    ) -> Bool {
        guard !refs.isEmpty else { return false }
        let ids = Set(refs.map(\.id))
        let here = shown.lens == nil && shown.workspace == workspace && shown.list == list
        let to = section(workspace)
        // Rows of another workspace: the move changes who sees them
        // when either end has other members.
        let crossing = refs.filter { section($0.workspace)?.id != to?.id }
        let exposes = !crossing.isEmpty && hasOtherMembers(workspace)
        let leaving = crossing.filter { hasOtherMembers(section($0.workspace)?.id) }
        let move = { [weak self] in
            guard let self else { return }
            if here {
                // On top, in the order they had; an Inbox keeps its own.
                if list != Self.inbox {
                    let first = items.first { !ids.contains($0.id) }?.id
                    items = Self.moved(items, ids: Array(ids), before: first, id: \.id)
                }
            } else {
                if advance, let next = rowAfter(ids, movedTo: list) {
                    selectItem(workspace: next.workspace, id: next.id)
                } else if let selected, ids.contains(selected.id) {
                    clearItem()
                }
                // A lens's rows stay: they are starred, assigned or
                // Done wherever they live; the Inbox's leave it, but
                // for another workspace's Inbox, which is the one Inbox
                // too.
                if shown.lens == nil { items.removeAll { ids.contains($0.id) } }
                if shown.lens == .inbox, list != Self.inbox { inbox.removeAll { ids.contains($0.item.id) } }
            }
            write { try $0.moveItemsAcross(items: refs, to: workspace, list: list, index: 0) }
        }
        if exposes || !leaving.isEmpty {
            var sources: [String] = []
            for ref in leaving {
                let name = workspaceLabel(ref.workspace)
                if !sources.contains(name) { sources.append(name) }
            }
            MoveConfirm.across(
                to: workspaceLabel(workspace),
                exposes: exposes ? .some(workspace.flatMap { memberCounts[$0] }) : nil,
                removesFrom: sources.isEmpty ? nil : ListFormatter.localizedString(byJoining: sources),
                count: crossing.count, on: window, then: move)
        } else {
            move()
        }
        return here
    }

    /// The row to select once `ids` leave the rows shown for `list`:
    /// the next of the list, of the board's lane, or of the Inbox
    /// (`RowAdvance`). Nil where a moved row stays (the other lenses,
    /// or the Inbox when it goes to another workspace's Inbox).
    private func rowAfter(_ ids: Set<String>, movedTo list: String) -> ItemRef? {
        if shown.lens == .inbox, list != Self.inbox {
            guard let next = RowAdvance.next(in: inbox.map(\.item.id), leaving: ids) else { return nil }
            return inbox.first { $0.item.id == next }.map { ItemRef(workspace: $0.workspace, id: next) }
        }
        guard shown.lens == nil else { return nil }
        let order = showsBoard
            ? boardLanes.last { $0.rows.contains { ids.contains($0.id) } }?.rows.map(\.id) ?? []
            : items.map(\.id)
        return RowAdvance.next(in: order, leaving: ids).map { ItemRef(workspace: shown.workspace, id: $0) }
    }

    /// Where the move panel can send `refs` (`MovePanel.swift`; the
    /// web's `moveListOptions`): the lists of their workspace (the
    /// first one's, when they are of several), its Inbox first, then
    /// every other workspace's the same way. A shared workspace's are
    /// tagged with its name. The list they all live in already is
    /// marked: `current` when the caller knows it, else read off the
    /// rows on screen; none when they are of several lists.
    func moveOptions(for refs: [ItemRef], current: (workspace: String?, list: String)? = nil) -> [MoveOption] {
        guard let first = refs.first else { return [] }
        let home = current.map { (section: section($0.workspace)?.id, list: $0.list) } ?? housing(refs)
        let own = section(first.workspace)
        let groups = [PanelListGroup(
            workspace: own?.target ?? first.workspace, name: workspaceLabel(first.workspace),
            shared: !(own?.workspace.home ?? true), lists: moveLists(own))]
            + otherMoveLists(workspace: first.workspace)
        return groups.flatMap { group in
            let id = section(group.workspace)?.id
            return group.lists.map { list in
                MoveOption(
                    workspace: group.workspace, list: list, workspaceName: group.shared ? group.name : nil,
                    current: home.map { $0.section == id && $0.list == list.id } ?? false)
            }
        }
    }

    /// The list every one of `refs` lives in, by its workspace's
    /// section; nil when they are of several, or one is not among the
    /// rows read.
    private func housing(_ refs: [ItemRef]) -> (section: String?, list: String)? {
        var lists: [String: String] = [:]
        for item in items + inbox.map(\.item) + done.map(\.item) + assigned.map(\.item) { lists[item.id] = item.listId }
        for item in starred { lists[item.id] = item.listId }
        var found: (section: String?, list: String)?
        for ref in refs {
            guard let list = lists[ref.id] else { return nil }
            let at = (section: section(ref.workspace)?.id, list: list)
            if let found, found != at { return nil }
            found = at
        }
        return found
    }

    /// Take an item out of the Bin, back to its list and state.
    func restore(workspace: String?, id: String) {
        write { try $0.setBinned(workspace: workspace, id: id, binned: false) }
    }

    /// Take several items out of the Bin in one step
    /// (`Engine.setBinnedMany`).
    func restore(_ refs: [ItemRef]) {
        write { try $0.setBinnedMany(items: refs, binned: false) }
    }

    /// Hard-delete several binned items. The caller has asked
    /// (`BinConfirm`).
    func deleteBinned(_ refs: [ItemRef]) {
        if let selected, refs.contains(where: { $0.id == selected.id }) { clearItem() }
        write { engine in
            for ref in refs { try engine.deleteBinned(workspace: ref.workspace, id: ref.id) }
        }
    }

    /// Hard-delete a binned item (`Engine.deleteBinned`); its panel
    /// shuts first. The caller has asked (`BinConfirm`).
    func deleteBinned(workspace: String?, id: String) {
        if selected?.id == id { clearItem() }
        write { try $0.deleteBinned(workspace: workspace, id: id) }
    }

    /// Hard-delete everything in the Bin, a workspace at a time
    /// (`Engine.emptyBin`): only those with something binned. The
    /// caller has asked (`BinConfirm`).
    func emptyBin() {
        if let selected, binned.contains(where: { $0.id == selected.id }) { clearItem() }
        for docId in Set(binned.map(\.docId)) {
            write { _ = try $0.emptyBin(workspace: docId) }
        }
    }

    /// What an item with no list is filed under, by whether it has a
    /// date: Inbox holds only undated items, a dated one lives on the
    /// Calendar (spec/inbox-plan.md "Membership"). A label only: the
    /// list id is `inbox` either way.
    static func noListLabel(dated: Bool) -> String {
        dated ? String(localized: "Calendar") : String(localized: "Inbox")
    }

    /// The name of the list a binned item would go back to, for its
    /// row, without its icon; nil when that list is not known.
    func binnedListName(_ entry: BinEntry) -> String? {
        if entry.listId == Self.inbox { return Self.noListLabel(dated: entry.when != nil) }
        let section = sections.first { $0.workspace.docId == entry.docId }
        guard let list = section?.lists.first(where: { $0.id == entry.listId }) else { return nil }
        return list.name
    }

    /// The name of the list a Done item is on, for its row: the list,
    /// without its icon, then the workspace when it is not Personal's. An item whose
    /// list row has gone reads as the Inbox's, where it shows.
    func doneListName(_ row: DoneRow) -> String {
        listName(of: row.item, workspace: row.workspace, workspaceName: row.workspaceName)
    }

    /// The same for an Assigned row: where it lives and nothing else
    /// (its date is on the item's panel).
    func assignedNote(_ row: AssignedRow) -> String {
        listName(of: row.item, workspace: row.workspace, workspaceName: row.workspaceName)
    }

    private func listName(of item: Item, workspace: String?, workspaceName: String?) -> String {
        let listId = item.listId
        let name: String
        if listId != Self.inbox,
            let list = section(workspace)?.lists.first(where: { $0.id == listId })
        {
            name = list.name
        } else {
            name = Self.noListLabel(dated: item.when != nil)
        }
        return [name, workspaceName].compactMap { $0 }.joined(separator: " · ")
    }

    // MARK: The Done filter

    /// The Done filter in effect: the choice narrowed to the workspaces
    /// that are open and the lists on offer, as the web's
    /// `effectiveDoneFilter` and iOS's `AppModel.doneFilter` have it (a
    /// list of an unchecked workspace does not empty the page from
    /// behind a popover that no longer shows it). Before any workspace
    /// is read the choice stands.
    var doneFilter: DoneFilter {
        Self.effectiveDoneFilter(doneFilterChoice, sections: sections)
    }

    static func effectiveDoneFilter(_ choice: DoneFilter, sections: [NavSection]) -> DoneFilter {
        guard !sections.isEmpty else { return choice }
        let docs = choice.docs.filter { doc in sections.contains { $0.id == doc } }
        let lists = choice.lists.filter { key in
            guard let section = sections.first(where: { key.hasPrefix($0.id + "/") }),
                  docs.isEmpty || docs.contains(section.id)
            else { return false }
            let listId = key.dropFirst(section.id.count + 1)
            return listId == inbox || section.lists.contains { $0.id == listId }
        }
        return DoneFilter(docs: docs, lists: lists)
    }

    /// The workspaces the Done filter offers: every open one, Personal
    /// first.
    var doneWorkspaceOptions: [DoneWorkspaceOption] {
        sections.map {
            DoneWorkspaceOption(docId: $0.id, name: workspaceLabel($0.id), shared: !$0.workspace.home)
        }
    }

    /// The lists the Done filter offers: those of the checked
    /// workspaces, or of every one when none is checked; each
    /// workspace's Inbox, then its lists in their order, archived ones
    /// included (their finished items are still on the page).
    var doneListOptions: [DoneListOption] {
        let docs = doneFilter.docs
        return sections
            .filter { docs.isEmpty || docs.contains($0.id) }
            .flatMap { section -> [DoneListOption] in
                let workspace = section.workspace.home ? nil : workspaceLabel(section.id)
                let inbox = DoneListOption(
                    docId: section.id, listId: Self.inbox, name: String(localized: "Inbox"),
                    icon: nil, workspace: workspace, archived: false)
                return [inbox] + section.lists.filter { $0.id != Self.inbox }.map {
                    DoneListOption(
                        docId: section.id, listId: $0.id, name: $0.name,
                        icon: $0.icon, workspace: workspace, archived: $0.archivedAt != nil)
                }
            }
    }

    // MARK: The Inbox filter (`InboxFilter.swift`)

    /// The open workspaces the filter picks; none is All Workspaces.
    /// Before any workspace is read the choice stands.
    var inboxPicked: [String] {
        guard !sections.isEmpty else { return inboxFilterChoice }
        return inboxFilterChoice.filter { id in sections.contains { $0.id == id } }
    }

    /// The workspaces the Inbox shows, in the sidebar's order: the
    /// picked ones, or every one (the engine's rule,
    /// `monoplan_core::inbox::scope`).
    var inboxShown: [NavSection] {
        let picked = inboxPicked
        return picked.isEmpty ? sections : sections.filter { picked.contains($0.id) }
    }

    /// Where an item made in the Inbox goes, as a typed call takes it:
    /// Home's Inbox (nil) while Personal is shown, else the first shown
    /// workspace's, so the new row is seen.
    var inboxCaptureTarget: String? {
        let shown = inboxShown
        if shown.isEmpty || shown.contains(where: { $0.target == nil }) { return nil }
        return shown[0].target
    }

    /// The name at an Inbox row's far edge: its workspace's when that
    /// is a shared one, nothing on a Personal row.
    func inboxNote(_ row: InboxRow) -> String? {
        guard let found = section(row.workspace)?.workspace, !found.home else { return nil }
        return workspaceLabel(row.workspace)
    }

    /// Every workspace (no picks): All Workspaces.
    func clearInboxFilter() {
        setInboxFilter([])
    }

    /// Check or uncheck one workspace. A pick of a closed workspace is
    /// kept, so it is filtered again when it comes back; picking every
    /// open one is All Workspaces.
    func toggleInboxWorkspace(_ docId: String) {
        var next = inboxFilterChoice
        next.toggle(docId)
        let open = sections.map(\.id)
        setInboxFilter(!open.isEmpty && open.allSatisfy(next.contains) ? [] : next)
    }

    /// Device-local; the engine narrows the rows, so they are read again.
    private func setInboxFilter(_ docIds: [String]) {
        guard docIds != inboxFilterChoice else { return }
        inboxFilterChoice = docIds
        InboxFilterStore.save(docIds)
        reload()
    }

    // MARK: The Files filter (`FilesFilter.swift`)

    /// The open workspaces the filter checks; none is every workspace.
    var filesPicked: [String] {
        FilesFilter.picked(filesFilterChoice, open: sections.map(\.id))
    }

    /// The Files page's rows the filter lets through.
    var filesShown: [FileEntry] {
        let picked = filesPicked
        return picked.isEmpty ? files : files.filter { FilesFilter.admits(picked, $0.docId) }
    }

    /// The uploads' rows, narrowed as the files are.
    var fileUploadsShown: [FileUpload] {
        let picked = filesPicked
        return fileUploads.filter { FilesFilter.admits(picked, $0.docId) }
    }

    /// Check or uncheck a workspace, from the checks in effect, so a
    /// closed workspace's id goes with the edit (as Done's).
    func toggleFilesWorkspace(_ docId: String) {
        var next = filesPicked
        next.toggle(docId)
        setFilesFilter(next)
    }

    func clearFilesFilter() {
        setFilesFilter([])
    }

    /// Device-local, over rows already read: nothing to reload.
    private func setFilesFilter(_ docIds: [String]) {
        filesFilterChoice = docIds
        FilesFilterStore.save(docIds)
    }

    func sortFiles(_ sort: FileSort) {
        filesSort = sort
        FileSortStore.save(sort)
    }

    // MARK: Calendar filter (`CalendarFilter.swift`)

    /// The Calendar's device preferences, for `Engine.calendar`: the
    /// filter's "Hide Empty Days" and "Hide Past Days", with the day
    /// picked on the mini calendar.
    static func calendarOptions(picked: String?) -> CalendarOptions {
        let defaults = UserDefaults.standard
        return CalendarOptions(
            hideEmptyDays: defaults.bool(forKey: agendaHideEmptyDaysKey),
            hidePastDays: defaults.bool(forKey: agendaHidePastDaysKey),
            picked: picked)
    }

    /// Check or uncheck a workspace in the Calendar filter.
    func toggleCalendarWorkspace(_ docId: String) {
        var checked = calendarCheckedDocs
        checked.toggle(docId)
        setCalendarCheckedDocs(checked)
    }

    func clearCalendarFilter() {
        setCalendarCheckedDocs([])
    }

    /// Make `checked` the filter's checked workspaces
    /// (`Engine.setCalendarCheckedDocs`, which works out the hidden set),
    /// shown at once; the reload after the write confirms it.
    private func setCalendarCheckedDocs(_ checked: [String]) {
        guard checked != calendarCheckedDocs else { return }
        calendarCheckedDocs = checked
        write { engine in try engine.setCalendarCheckedDocs(checked: checked) }
    }

    /// Check or uncheck a workspace in the Done filter.
    func toggleDoneWorkspace(_ docId: String) {
        editDoneFilter { $0.docs.toggle(docId) }
    }

    /// Check or uncheck a list (`DoneListOption.key`) in the Done filter.
    func toggleDoneList(_ key: String) {
        editDoneFilter { $0.lists.toggle(key) }
    }

    func clearDoneFilter() {
        editDoneFilter { $0 = DoneFilter(docs: [], lists: []) }
    }

    /// An edit starts from the filter in effect, so a toggle also drops
    /// the stale ids (a closed workspace, a deleted list) the choice
    /// was carrying.
    private func editDoneFilter(_ edit: (inout DoneFilter) -> Void) {
        var next = doneFilter
        edit(&next)
        doneFilterChoice = next
        DoneFilterStore.save(next)
        reload()
    }

    /// Where a Calendar row's item lives, for the line under its text:
    /// the list, without its icon, then the workspace when it is not
    /// Personal's. An item with no list and a date lives on the
    /// Calendar itself, so that says nothing.
    func agendaListName(_ row: AgendaEntry) -> String? {
        var name: String?
        if row.listId != Self.inbox {
            name = sections.first { $0.workspace.docId == row.docId }?
                .lists.first { $0.id == row.listId }?.name
        }
        let parts = [name, row.docName].compactMap { $0 }.filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    // MARK: Capture

    /// The row after a list's last took the keyboard: the panel is the
    /// new item's page (`ItemCapture`) in place of the selected item's,
    /// which it goes back to if the capture is dropped. `when`: the
    /// row is a Calendar day's (`AgendaTable`), and the item is an event
    /// on that day, all day.
    func rowBegan(workspace: String?, list: String, when: String? = nil) {
        if var capture {
            // Back from the panel: what was picked there is kept.
            guard !capture.sent, capture.phase == .pane else { return }
            capture.phase = .row
            capture.text = ""
            // A day's row is that day's, whatever the panel held.
            if let when {
                capture.workspace = workspace
                capture.list = list
                capture.when = when
                capture.zone = nil
                capture.event = true
            }
            self.capture = capture
            return
        }
        let back = selected
        selected = nil
        detail = nil
        detailOf = nil
        promoted = nil
        var next = freshCapture(workspace: workspace, list: list, returnTo: back)
        next.when = when
        next.event = when != nil
        capture = next
    }

    /// The toolbar's New Item: the panel is a new item's page with the
    /// caret in its title, for the list shown, or an Inbox when a
    /// lens is (`inboxCaptureTarget`'s on the Inbox, else Home's). Typing the title makes it (`captureTitled`); what is
    /// picked on the panel before that lands with it. Pressed again,
    /// it starts over.
    func newItem() {
        let back = capture?.returnTo ?? selected
        selected = nil
        detail = nil
        detailOf = nil
        promoted = nil
        following = nil
        let onList = shown.lens == nil
        // The Inbox's goes to the filtered workspace's, the other
        // lenses' to Home's.
        let workspace = onList ? shown.workspace : shown.lens == .inbox ? inboxCaptureTarget : nil
        var next = freshCapture(workspace: workspace, list: onList ? shown.list : Self.inbox, returnTo: back)
        next.phase = .pane
        next.focusTitle = true
        capture = next
    }

    /// Bumped by the toolbar's "+" (`newItemAtTop`): the list shown
    /// opens a draft over its first row (`ItemList.openTop`).
    private(set) var openTop = 0

    /// The toolbar's "+": a new item at the top of the list shown, in
    /// its draft (an Inbox's at its end, where it lands).
    func newItemAtTop() {
        openTop += 1
    }

    /// Whether the list shown has the toolbar's "+": a list shown as
    /// rows (a board's lanes have their own), the Inbox, Starred and
    /// Done (its log row, `ItemList.logs`).
    var takesNewItemAtTop: Bool {
        switch shown.lens {
        case nil: return !showsBoard
        case .inbox, .starred, .done: return true
        default: return false
        }
    }

    /// A draft opened in a list or a board lane (`DraftSlot`): the
    /// panel is the new item's page, in the lane's state (`state`; nil
    /// is a list's, Backlog), as for a Calendar day's row (`rowBegan`);
    /// its items go straight above the list's open item `before` (nil:
    /// the end). Its title is typed in the draft (`rowTyped`); it ends
    /// by `draftSubmitted` or `rowEnded`.
    /// `star`: Starred's draft, `before` a starred item, not one of the
    /// list's (`ItemCapture.starBefore`).
    func draftBegan(workspace: String?, list: String, state: ItemState?, star: Bool = false, before: String?) {
        let back = capture?.returnTo ?? selected
        selected = nil
        detail = nil
        detailOf = nil
        promoted = nil
        following = nil
        var next = freshCapture(workspace: workspace, list: list, returnTo: back)
        next.state = state
        if star {
            next.star = true
            next.starBefore = before
        } else {
            next.before = before
        }
        capture = next
    }

    /// A draft's title is an item, made above `before` with what the
    /// panel holds. By Return the draft carries on: the panel waits on
    /// an empty capture for the next title, rather than going onto the
    /// item. By Escape the panel goes onto the item, as for a press in
    /// the panel; a press elsewhere says what is selected itself; the
    /// keyboard going elsewhere with no press takes the panel back to
    /// what it showed, and the draft going away (another list) leaves
    /// it as it is. With no capture of the draft's left (one already
    /// ended), the item is made where the draft was all the same.
    func draftSubmitted(
        _ text: String, workspace: String?, list: String, state: ItemState?, star: Bool = false, before: String?,
        end: DraftEnd
    ) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        guard var capture, capture.phase == .row, !capture.sent else {
            var fields = Self.fields(nil)
            fields.state = state
            if star {
                fields.star = true
                fields.starBefore = before
            } else {
                fields.before = before
            }
            sendCapture(workspace: workspace, list: list, text: text, fields: fields, follow: nil)
            return
        }
        let fields = Self.fields(capture)
        let follows: Bool
        switch end {
        case .returned:
            sendCapture(workspace: capture.workspace, list: capture.list, text: text, fields: fields, follow: nil)
            var next = freshCapture(workspace: capture.workspace, list: capture.list, returnTo: capture.returnTo)
            next.state = capture.state
            next.before = capture.before
            next.star = capture.star
            next.starBefore = capture.starBefore
            self.capture = next
            return
        case .escaped: follows = true
        case .left(let click): follows = click.map(isInPanel) ?? false
        case .away: follows = false
        }
        if follows {
            capture.text = text
            capture.sent = true
            self.capture = capture
            sendCapture(workspace: capture.workspace, list: capture.list, text: text, fields: fields, follow: capture.identity)
            return
        }
        sendCapture(workspace: capture.workspace, list: capture.list, text: text, fields: fields, follow: nil)
        var goesBack = false
        if case .left(nil) = end { goesBack = true }
        endCapture(back: goesBack)
    }

    private func freshCapture(workspace: String?, list: String, returnTo: ItemSelection?) -> ItemCapture {
        captureKey += 1
        return ItemCapture(key: captureKey, workspace: workspace, list: list, returnTo: returnTo)
    }

    /// The row's text as it is typed: the panel's title follows.
    func rowTyped(_ text: String) {
        guard capture?.phase == .row, capture?.sent == false else { return }
        capture?.text = text
    }

    /// The row's text is an item: by Return (`chained`: the row keeps
    /// the keyboard for the next) or by the keyboard leaving it, `click`
    /// being the press that took it, if one did. It is made at the end
    /// of the row's list, with whatever the panel's capture holds. A
    /// press in the panel takes the panel onto the item; otherwise the
    /// panel goes back to what it showed (not after a press elsewhere:
    /// `rowEnded`), or on to the next capture.
    /// `when`: the day of a Calendar day's row, as `rowBegan`'s.
    /// `escaped`: Escape sent it, and the panel goes onto the item, as
    /// for a press in the panel (a board's draft card does the same).
    func rowSubmitted(
        _ text: String, workspace: String?, list: String, chained: Bool, click: NSPoint?, when: String? = nil,
        escaped: Bool = false
    ) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        guard var capture, capture.phase == .row, !capture.sent else {
            var fields = Self.fields(nil)
            fields.when = when
            fields.event = when != nil
            sendCapture(workspace: workspace, list: list, text: text, fields: fields, follow: nil)
            return
        }
        let fields = Self.fields(capture)
        if !chained, escaped || click.map(isInPanel) == true {
            capture.text = text
            capture.sent = true
            self.capture = capture
            sendCapture(workspace: capture.workspace, list: capture.list, text: text, fields: fields, follow: capture.identity)
            return
        }
        sendCapture(workspace: capture.workspace, list: capture.list, text: text, fields: fields, follow: nil)
        if chained {
            var next = freshCapture(workspace: workspace, list: list, returnTo: capture.returnTo)
            next.when = when
            next.event = when != nil
            self.capture = next
        } else {
            endCapture(back: click == nil)
        }
    }

    /// The row was left with nothing typed: by Escape (`cancelled`), or
    /// the keyboard going elsewhere. Into the panel, the capture stays
    /// there with its title to be typed; anywhere else it is dropped,
    /// and the panel goes back to the item it showed, unless a press
    /// took the keyboard: what is selected then is that press's to say
    /// (a row, or none on blank space), and going back first would show
    /// the old item selected until the button came up.
    func rowEnded(cancelled: Bool, click: NSPoint?) {
        guard var capture, capture.phase == .row, !capture.sent else { return }
        if !cancelled, let click, isInPanel(click) {
            capture.phase = .pane
            capture.text = ""
            self.capture = capture
        } else {
            endCapture(back: click == nil)
        }
    }

    private func endCapture(back goesBack: Bool = true) {
        let back = capture?.returnTo
        capture = nil
        following = nil
        if goesBack, let back { selectItem(workspace: back.workspace, id: back.id) }
    }

    /// The capture's title was typed in the panel: the item is made,
    /// and the panel is its page.
    func captureTitled(_ text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var capture, !capture.sent, !text.isEmpty else { return }
        capture.text = text
        capture.sent = true
        self.capture = capture
        sendCapture(
            workspace: capture.workspace, list: capture.list, text: text, fields: Self.fields(capture), follow: capture.identity)
    }

    /// A field picked on the panel for the item not yet made. Where
    /// it is going (its list) is held for it; anything on it (a date, a
    /// place) makes it there and then, untitled if no title is typed,
    /// as the web's capture does (`spec/notes-plan.md` "Web UI"):
    /// nothing picked waits for a title, to be dropped with a capture
    /// that never gets one.
    func editCapture(_ edit: (inout ItemCapture) -> Void) {
        guard var capture, !capture.sent else { return }
        edit(&capture)
        // No date, nothing that needs one.
        if capture.when == nil {
            capture.duration = nil
            capture.event = false
        }
        // No time, no zone: an all-day date drops it.
        if (capture.when?.count ?? 0) < 16 { capture.zone = nil }
        guard capture.when != nil || capture.place != nil else {
            self.capture = capture
            return
        }
        capture.sent = true
        self.capture = capture
        sendCapture(
            workspace: capture.workspace, list: capture.list,
            text: capture.text.trimmingCharacters(in: .whitespacesAndNewlines), fields: Self.fields(capture), follow: capture.identity)
    }

    /// A write of the notes typed on a capture's page: like a date or a
    /// place, it makes the item there and then (`editCapture`), and the
    /// notes are written to it once there is one. `shown` is the
    /// capture as the page last had it, which may have been let go of
    /// since (Escape, another row): what was typed is kept all the same.
    func editCaptureNotes(
        _ shown: ItemCapture, write: NotesWrite, blocking: Bool, done: @escaping (String?) -> Void
    ) {
        let identity = shown.identity
        // Made, and the page not yet handed to the item.
        if let made, made.identity == identity {
            return editNotes(
                workspace: made.item.workspace, id: made.item.id, write: write, blocking: blocking, done: done)
        }
        let isMaking = making[identity] != nil
        let held = capture?.identity == identity
        var capture = held ? self.capture ?? shown : shown
        let text = capture.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if blocking {
            // The app is quitting: no answer would be heard, so an item
            // already on its way cannot be written to.
            guard !isMaking, let calls = engine.calls else { return done(nil) }
            let id = try? calls.engine.captureItem(
                workspace: capture.workspace, list: capture.list, text: text, top: false,
                fields: Self.fields(capture))
            guard let id else { return done(nil) }
            made = (identity, ItemSelection(workspace: capture.workspace, id: id))
            return editNotes(workspace: capture.workspace, id: id, write: write, blocking: true, done: done)
        }
        making[identity, default: []].append { [weak self] item in
            guard let self, let item else { return done(nil) }
            self.editNotes(workspace: item.workspace, id: item.id, write: write, blocking: false, done: done)
        }
        guard !isMaking else { return }
        capture.sent = true
        if held { self.capture = capture }
        sendCapture(
            workspace: capture.workspace, list: capture.list, text: text, fields: Self.fields(capture),
            follow: identity)
    }

    private func settleMaking(_ identity: String, item: ItemSelection?) {
        let waiters = making.removeValue(forKey: identity) ?? []
        if let item { made = (identity, item) }
        waiters.forEach { $0(item) }
    }

    private static func fields(_ capture: ItemCapture?) -> NewItemFields {
        NewItemFields(
            when: capture?.storedWhen, duration: capture?.duration.map(UInt32.init), event: capture?.event ?? false,
            place: capture?.place, placeExact: capture?.placeExact ?? false, whenSuggested: nil,
            state: capture?.state, before: capture?.before, star: capture?.star ?? false,
            starBefore: capture?.starBefore)
    }

    /// One call, so one undo step for the item and its fields
    /// (`Engine.captureItem`), then the reread that shows it. `follow`:
    /// the capture (its identity) whose panel goes onto the item, in
    /// the pass that reads it, if it is still the one shown. At the
    /// list's end, or above `fields.before`.
    private func sendCapture(workspace: String?, list: String, text: String, fields: NewItemFields, follow: String?) {
        if let follow, making[follow] == nil { making[follow] = [] }
        guard let calls = engine.calls else {
            error = engineErrorMessage(EngineError.Stopped)
            if let follow {
                if capture?.identity == follow { capture?.sent = false }
                settleMaking(follow, item: nil)
            }
            return
        }
        calls.run({ try $0.captureItem(workspace: workspace, list: list, text: text, top: false, fields: fields) }) {
            [weak self] result in
            guard let self else { return }
            switch result {
            case .failure(let error):
                self.error = engineErrorMessage(error)
                // Still a capture: its title can be sent again.
                if let follow {
                    if self.capture?.identity == follow { self.capture?.sent = false }
                    self.settleMaking(follow, item: nil)
                }
            case .success(let id):
                self.unsettled += 1
                if let follow {
                    let item = ItemSelection(workspace: workspace, id: id)
                    if self.capture?.identity == follow {
                        self.selected = item
                        self.following = id
                    }
                    // Before the reread, so it reads the notes too.
                    self.settleMaking(follow, item: item)
                }
                self.reload()
            }
        }
    }

    /// The capture as the panel's page: the item it will be.
    func captureInfo(_ capture: ItemCapture) -> ItemInfo {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let list = moveLists(workspace: capture.workspace).first { $0.id == capture.list }
        let item = Item(
            id: capture.identity, text: capture.text, listId: capture.list, state: capture.state ?? .backlog, lifecycleAt: now,
            createdAt: now, createdBy: nil, assignee: nil, startedAt: nil, doneAt: nil, binnedAt: nil,
            when: capture.when, whenZone: capture.zone, whenSuggested: nil, event: capture.event,
            duration: capture.duration.map(UInt32.init), place: capture.place)
        return ItemInfo(
            item: item, notes: "", files: [],
            listName: capture.list == Self.inbox ? nil : list?.name, listIcon: list?.icon, starred: capture.star)
    }

    /// Create a list at the end of a workspace's lists
    /// (`Engine.addList`) and show it; `failed` gets the reason when
    /// the engine refuses.
    func addList(workspace: String?, name: String, failed: @escaping (String) -> Void) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        guard let calls = engine.calls else {
            return failed(engineErrorMessage(EngineError.Stopped))
        }
        calls.run({ try $0.addList(workspace: workspace, name: name) }) { [weak self] result in
            switch result {
            case .success(let id): self?.select(workspace: workspace, list: id)
            case .failure(let error): failed(engineErrorMessage(error))
            }
        }
    }

    /// Delete a workspace the account owns (`Engine.deleteWorkspace`):
    /// gone from every device and every member. `failed` gets why not.
    func deleteWorkspace(_ docId: String, failed: @escaping (String) -> Void) {
        guard let calls = engine.calls else {
            return failed(engineErrorMessage(EngineError.Stopped))
        }
        calls.run({ try $0.deleteWorkspace(docId: docId) }) { [weak self] result in
            switch result {
            case .success:
                self?.ownsWorkspace[docId] = nil
                self?.reload()
            case .failure(let error): failed(engineErrorMessage(error))
            }
        }
    }

    /// Rename a shared workspace (`Engine.renameWorkspace`), for every
    /// member. A blank or unchanged name writes nothing. `failed` gets
    /// why not.
    func renameWorkspace(_ docId: String, name: String, failed: @escaping (String) -> Void) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let current = sections.first { $0.id == docId }?.workspace.name
        guard !name.isEmpty, name != current else { return }
        guard let calls = engine.calls else {
            return failed(engineErrorMessage(EngineError.Stopped))
        }
        calls.run({ try $0.renameWorkspace(workspace: docId, name: name) }) { [weak self] result in
            switch result {
            case .success: self?.reload()
            case .failure(let error): failed(engineErrorMessage(error))
            }
        }
    }

    /// A workspace as JSON (`Engine.exportJson`), for Export JSON….
    /// `done` gets it, or why not, on the main queue.
    func exportJson(workspace: String?, done: @escaping (Result<String, Error>) -> Void) {
        guard let calls = engine.calls else { return done(.failure(EngineError.Stopped)) }
        calls.run({ try $0.exportJson(workspace: workspace) }, completion: done)
    }

    /// Add an export's lists and items to a workspace
    /// (`Engine.importJson`), for Import JSON…. `done` gets the counts,
    /// or why not, on the main queue.
    func importJson(
        workspace: String?, json: String, done: @escaping (Result<ImportCounts, Error>) -> Void
    ) {
        guard let calls = engine.calls else { return done(.failure(EngineError.Stopped)) }
        calls.run({ try $0.importJson(workspace: workspace, json: json) }) { [weak self] result in
            if case .success = result { self?.reload() }
            done(result)
        }
    }

    /// Leave a shared workspace the account does not own
    /// (`Engine.leaveWorkspace`). The engine forgets it once the
    /// server's `DocClosed` lands, and the `Changed` that follows
    /// rereads; the reread here only makes it sooner.
    func leaveWorkspace(_ docId: String, failed: @escaping (String) -> Void) {
        sharing({ try $0.leaveWorkspace(docId: docId) }) { [weak self] result in
            switch result {
            case .success:
                self?.ownsWorkspace[docId] = nil
                self?.reload()
            case .failure(let error): failed(engineErrorMessage(error))
            }
        }
    }

    /// One of the engine's sharing calls (`Engine.workspaceMembers`,
    /// `createInvite`, ...). Each is a round trip to the server, so it
    /// runs on a queue of its own rather than the doc calls' serial
    /// one: an unreachable server must not hold up a tick. `done` gets
    /// the result on the main queue.
    func sharing<T>(
        _ body: @escaping (Engine) throws -> T,
        done: @escaping (Result<T, Error>) -> Void
    ) {
        guard let engine = engine.calls?.engine else {
            DispatchQueue.main.async { done(.failure(EngineError.Stopped)) }
            return
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { try body(engine) }
            DispatchQueue.main.async { done(result) }
        }
    }

    /// What a member list says of the account's role on a workspace:
    /// the Sharing sheet reports each list it loads, so the menu
    /// follows a change it shows.
    func noteMembers(_ members: [WorkspaceMember], of docId: String) {
        guard let me = accountId, !me.isEmpty else { return }
        ownsWorkspace[docId] = members.first(where: { $0.accountId == me })?.owner ?? false
        memberCounts[docId] = members.count
        self.members[docId] = members.sorted { $0.email < $1.email }
    }

    /// Whether a workspace has members besides the account: false for
    /// Home; a shared one whose member list is not known yet (offline,
    /// still loading) counts as having some, so Delete's note errs on
    /// saying who will see.
    func hasOtherMembers(_ workspace: String?) -> Bool {
        guard let workspace,
              sections.contains(where: { $0.workspace.docId == workspace && !$0.workspace.home })
        else { return false }
        return (memberCounts[workspace] ?? 2) > 1
    }

    /// Ask for the role on every shared workspace not yet known, and
    /// forget the ones that have closed. Once per workspace per run of
    /// the window's model, not per reload: roles only change by
    /// transfer, which is not built.
    private func refreshRoles() {
        guard accountId != nil else {
            ownsWorkspace = [:]
            memberCounts = [:]
            members = [:]
            return
        }
        let shared = Set(sections.filter { !$0.workspace.home }.map(\.id))
        for gone in ownsWorkspace.keys where !shared.contains(gone) { ownsWorkspace[gone] = nil }
        for gone in memberCounts.keys where !shared.contains(gone) { memberCounts[gone] = nil }
        for gone in members.keys where !shared.contains(gone) { members[gone] = nil }
        for docId in shared where ownsWorkspace[docId] == nil && !rolesLoading.contains(docId) {
            rolesLoading.insert(docId)
            sharing({ try $0.workspaceMembers(docId: docId) }) { [weak self] result in
                guard let self else { return }
                rolesLoading.remove(docId)
                // A failure leaves it unknown; the next reload asks again.
                if case .success(let members) = result { noteMembers(members, of: docId) }
            }
        }
    }

    /// Create a workspace and show it; `failed` gets the reason when
    /// the engine or the server refuses.
    func createWorkspace(name: String, failed: @escaping (String) -> Void) {
        guard let calls = engine.calls else {
            return failed(engineErrorMessage(EngineError.Stopped))
        }
        calls.run({ try $0.createWorkspace(name: name) }) { [weak self] result in
            switch result {
            case .success(let docId): self?.select(workspace: docId)
            case .failure(let error): failed(engineErrorMessage(error))
            }
        }
    }
}

/// `UserDefaults` key of the list-counts preference (Settings ›
/// Appearance › Sidebar), the same key as iOS.
let listCountsKey = "listCounts"

/// `UserDefaults` keys of the sidebar's optional entries (Settings ›
/// Appearance › Sidebar), the web's `navEntries.ts`: Assigned (even
/// then only while something is assigned) and the Files page. Both off
/// by default: Search reaches each either way.
let navAssignedShownKey = "navAssignedShown"
let navFilesShownKey = "navFilesShown"

/// `UserDefaults` key of the sidebar's mini calendar (the same
/// section), the web's `monoplan.nav.miniCalendarShown`. Off by default.
let navMiniCalShownKey = "navMiniCalShown"

/// `UserDefaults` key of the Calendar's "Hide Empty Days" (the toolbar's
/// filter button on the Calendar): set, only Today and the days
/// something is on have a header; absent, every day from Today on does
/// (`Engine.calendar`'s `hideEmptyDays`). Display only, the web's
/// `monoplan.agenda.hideEmptyDays`.
let agendaHideEmptyDaysKey = "agendaHideEmptyDays"

/// `UserDefaults` key of the Calendar's "Hide Past Days" (under "Hide
/// Empty Days" in the filter): set, the days gone by are left out and
/// the Calendar starts at Overdue / Today (`Engine.calendar`'s
/// `hidePastDays`). Display only, the web's `monoplan.agenda.hidePastDays`.
let agendaHidePastDaysKey = "agendaHidePastDays"

struct MainWindowView: View {
    let model: MainWindowModel
    /// The device's list-counts preference (Settings), off by default:
    /// whether a list's row carries its Open count, as the web's "Show
    /// list counts in nav".
    @AppStorage(listCountsKey) private var showListCounts = false
    /// The sidebar's optional entries (Settings), off by default.
    @AppStorage(navAssignedShownKey) private var navAssignedShown = false
    @AppStorage(navFilesShownKey) private var navFilesShown = false
    @AppStorage(navMiniCalShownKey) private var navMiniCalShown = false
    /// Settings › General. The panes' ground goes by it (`PaneGround`).
    @AppStorage(ThemePreference.defaultsKey) private var theme = ThemePreference.initial
    /// The workspace whose Sharing sheet is up.
    @State private var sharing: SharingTarget?
    /// The workspace row under the pointer: its "…" and chevron show.
    @State private var hoveredWorkspace: String?
    /// The lens row under the pointer: it takes the hover fill. (The
    /// lists' rows keep their own: `SidebarLists`.)
    @State private var hoveredNav: NavTarget?
    /// The workspace (its section's id) whose new-list row is up.
    @State private var addingList: String?
    /// The name being typed in the new-list row. Here and not in the
    /// row: the sidebar's `List` hands a row that comes back the state
    /// of the one that went, so a row's own "ended" mark would outlive
    /// it and the next row would never end.
    @State private var newListName = ""
    /// Workspaces whose lists are see-through: faded out ahead of a
    /// fold, or just unfolded and fading in (`fold`).
    @State private var fading: Set<String> = []
    /// Whether the window is key: the nav's labels dim when it is not
    /// (`PaneColor.navTextInactive`).
    @Environment(\.controlActiveState) private var activeState
    private var windowActive: Bool { activeState != .inactive }
    /// Which of the window's panes this is (`MainSplitViewController`
    /// hosts each apart).
    enum Pane { case sidebar, list }
    let pane: Pane

    var body: some View {
        switch pane {
        // The mini calendar is pinned over the rows, which scroll
        // under its line and not behind it.
        case .sidebar:
            Group {
                if navMiniCalShown {
                    VStack(spacing: 0) {
                        SidebarMiniCal(model: model)
                        sidebar
                    }
                } else {
                    sidebar
                }
            }
            .background(PaneGround(theme: theme))
        // The lists draw no background of their own
        // (`scrollContentBackground`): the pane's shows through.
        case .list:
            items.frame(maxWidth: .infinity, maxHeight: .infinity)
                .foregroundStyle(.textPrimary)
                .background(PaneGround(theme: theme))
        }
    }

    /// A nav row's content is 20 pt in a 28 pt row: its selection
    /// reaches this far above and below it.
    private static let navRowPad: CGFloat = (SidebarLists.rowHeight - 20) / 2

    /// The gap over each workspace's heading, between it and the group
    /// before: half the 13 pt the sidebar style puts between sections.
    private static let groupGap: CGFloat = 6

    /// The web nav's shape: the lenses over every workspace on top
    /// (Inbox, Calendar, Starred, Done), then one group per open workspace, stacked, Home
    /// ("Personal") first: a heading that folds the group, then its
    /// lists. A list row carries its workspace, so picking
    /// one in another group moves both at once.
    private var sidebar: some View {
        let current = model.lens.map(NavTarget.lens) ?? .list(workspace: model.workspace, list: model.list)
        // The rows draw their own selection, as the lists' block
        // (`SidebarLists`) does: the web nav's grey, focused or not
        // (`PaneColor.navSelected`; a lighter one under the pointer), the
        // label unchanged on it. The `List` has no selection of its own,
        // so it draws no accent highlight, and none of the bold a
        // sidebar `List` gives the row selected on its first render
        // (macOS 26, probed 2026-11-15).
        func row<V: View>(_ target: NavTarget, _ content: V) -> some View {
            let selected = target == current
            let ink = Color(
                nsColor: !windowActive
                    ? PaneColor.navTextInactive(theme) : selected ? .textPrimary : PaneColor.navText(theme))
            return content.navRow()
                // The nav's ink (the selected row's a step stronger),
                // dimmer while the window is not key.
                .foregroundStyle(ink)
                .listItemTint(ink)
                // Its glyph quieter than the label, as the lists' rows.
                .environment(
                    \.navIconInk,
                    Color(nsColor: PaneColor.navIcon(theme, active: windowActive, selected: selected)))
                .frame(maxWidth: .infinity, alignment: .leading)
                // Out to the selection's bounds: the row's height, and
                // `bleed` past the cell each side, as the lists' rows.
                .padding(.vertical, Self.navRowPad)
                .padding(.horizontal, SidebarLists.bleed)
                .background {
                    if selected || hoveredNav == target {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color(nsColor: selected ? PaneColor.navSelected(theme) : PaneColor.navHover(theme)))
                    }
                    // Items dragged from the list drop on the Inbox,
                    // Starred and the Bin (`SidebarDrop.swift`).
                    if let drop = dropTarget(target) {
                        SidebarDropMarker(drops: model.drops, target: drop)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture { select(target) }
                .onHover { inside in
                    if inside {
                        hoveredNav = target
                    } else if hoveredNav == target {
                        hoveredNav = nil
                    }
                }
                .padding(.vertical, -Self.navRowPad)
                .padding(.horizontal, -SidebarLists.bleed)
                .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
                .accessibilityAction { select(target) }
        }
        func dropTarget(_ target: NavTarget) -> SidebarDropTarget? {
            switch target {
            case .lens(.inbox): return .inbox
            case .lens(.starred): return .starred
            case .lens(.bin): return .bin
            case .lens: return nil
            case .list(let workspace, let list): return .list(workspace: workspace, list: list)
            }
        }
        func select(_ target: NavTarget) {
            switch target {
            case .lens(let lens): model.select(lens: lens)
            case .list(let workspace, let list): model.select(workspace: workspace, list: list)
            }
            model.focusContent()
        }
        // One run of rows, no `Section`s: the sidebar style sets 13 pt
        // between sections and offers no way to change it on macOS
        // (`listSectionSpacing` is iOS's), and a spacer row cannot be
        // under the small row size's 24 pt. The gap between groups is
        // padding over each workspace's heading instead (`groupGap`).
        return List {
            Group {
                // Every workspace's Inbox as one queue; counted over
                // them all, whatever the filter.
                row(.lens(.inbox), HStack {
                    Label { Text("Inbox") } icon: { NavIcon(image: NavArt.inbox) }
                    Spacer()
                    count(model.inbox.count)
                })
                // What is owed or on today, as the web's Upcoming.
                row(.lens(.agenda), HStack {
                    Label { Text("Upcoming") } icon: { NavIcon(image: NavArt.calendar) }
                    Spacer()
                    count(model.calendarCount)
                })
                // Off by default, and then only while something is
                // assigned to this account (or while it is the lens
                // shown, so ticking the last row does not pull it
                // away), as the web's nav; counted.
                if navAssignedShown, !model.assigned.isEmpty || model.shown.lens == .assigned {
                    row(.lens(.assigned), HStack {
                        Label { Text("Assigned") } icon: { NavIcon(image: NavArt.person) }
                        Spacer()
                        count(model.assigned.count)
                    })
                }
                // Starred, the Calendar and the Inbox are counted
                // whatever the preference says, as on iOS.
                row(.lens(.starred), HStack {
                    Label { Text("Starred") } icon: { StarOutline() }
                    Spacer()
                    count(model.starred.count)
                })
                row(.lens(.done), Label { Text("Done") } icon: { NavIcon(image: NavArt.done) })
                // Off by default; no count, as the web's.
                if navFilesShown {
                    row(.lens(.files), Label { Text("Files") } icon: { NavIcon(image: NavArt.file) })
                }
                // Only while something is binned, as the web's and iOS's
                // nav; counted, as the web's.
                if !model.binned.isEmpty {
                    row(.lens(.bin), HStack {
                        Label { Text("Bin") } icon: { NavIcon(image: NavArt.bin) }
                        Spacer()
                        count(model.binned.count)
                    }
                    .contextMenu { emptyBinButton })
                }
            }
            ForEach(model.sections) { section in
                Group {
                    workspaceRow(section)
                        .padding(.top, Self.groupGap)
                    if !model.collapsed.contains(section.id) {
                        // The lists drag to reorder: AppKit rows of
                        // their own (`SidebarLists`), one block per
                        // workspace under its heading.
                        let lists = section.userLists
                        let rows = model.sidebarRows(section)
                        if !lists.isEmpty {
                            SidebarLists(
                                workspace: section.target,
                                lists: lists,
                                rows: rows,
                                folded: model.foldedLists,
                                selected: model.lens == nil && model.workspace == section.target ? model.list : nil,
                                counts: showListCounts,
                                active: windowActive,
                                theme: theme,
                                select: {
                                    model.select(workspace: section.target, list: $0)
                                    model.focusContent()
                                },
                                place: { model.placeLists(workspace: section.target, $0) },
                                setFolded: { model.setListFolded($0, $1) },
                                archive: { list in
                                    ListConfirm.archive(name: list.name, open: Int(list.open), on: NSApp.keyWindow) {
                                        model.setListArchived(workspace: section.target, list: list.id, archived: true)
                                    }
                                },
                                delete: { confirmDelete(section, $0) },
                                setIcon: { model.setListIcon(workspace: section.target, list: $0.id, icon: $1) },
                                drops: model.drops)
                            .frame(height: SidebarLists.height(rows.count))
                            .padding(.horizontal, -SidebarLists.bleed)
                            .opacity(fading.contains(section.id) ? 0 : 1)
                            .listRowInsets(EdgeInsets())
                            .selectionDisabled()
                        }
                        // A new list is named in place, as on the web
                        // (`NewListForm` in `nav.tsx`): a row after the
                        // group's last, begun from the "+" in its
                        // heading. An empty workspace says how to
                        // start, the "+" showing on hover only.
                        if addingList == section.id {
                            NewListRow(name: $newListName) { name in
                                // Ends once: Escape, then the caret
                                // leaving as the row goes.
                                guard addingList == section.id else { return }
                                addingList = nil
                                newListName = ""
                                guard let name else { return }
                                model.addList(workspace: section.target, name: name) { error in
                                    guard let window = NSApp.keyWindow else { return }
                                    let alert = NSAlert()
                                    alert.alertStyle = .warning
                                    alert.messageText = String(localized: "Could not create the list")
                                    alert.informativeText = error
                                    alert.beginSheetModal(for: window)
                                }
                            }
                            .selectionDisabled()
                        } else if lists.isEmpty {
                            Label { Text("Create List…") } icon: { Image(systemName: "plus") }
                                .navRow()
                                .foregroundStyle(.textSecondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .opacity(fading.contains(section.id) ? 0 : 1)
                                .contentShape(Rectangle())
                                .onTapGesture { addingList = section.id }
                                .selectionDisabled()
                                .accessibilityAddTraits(.isButton)
                                .accessibilityAction { addingList = section.id }
                        }
                    }
                }
            }
        }
        .listStyle(.sidebar)
        // The pane's ground, to the window's top, under the bar.
        // (`body` draws it, under the mini calendar too.)
        .scrollContentBackground(.hidden)
        // Rows of 28 pt, between the system's small (24) and medium
        // (32), which has no such step: the small size, with each row
        // (`navRow`) at the medium's type and 4 pt taller.
        .environment(\.sidebarRowSize, .small)
        .sheet(item: $sharing) { target in
            SharingSheet(target: target, model: model)
        }
    }

    /// A workspace's heading, a row of its own the size of a list's
    /// (not the sidebar's section header, whose small type and hover
    /// chevron are the system's and take no menu): the name dims with
    /// the window, then at the trailing edge the "…" menu, the "+" that
    /// begins a new list and the fold
    /// chevron, all muted and shown only while the pointer is over
    /// the row, as the system header's chevron. A click anywhere on it
    /// folds the group. The "…" menu is the web's workspace menu:
    /// Share… and Rename… (a name field in an alert) on a shared
    /// workspace, Export JSON… and Import JSON… on
    /// every one (Personal included), then on a shared workspace
    /// Delete Workspace… to its owner or Leave Workspace… to anyone
    /// else, neither until the role is known
    /// (`MainWindowModel.ownsWorkspace`). Right-click opens the same
    /// menu. Not selectable.
    /// Fold or unfold a workspace's lists, fading them as they go. The
    /// sidebar's `List` moves its rows its own way and takes no
    /// transition, so the fade is on the rows' content: out first, then
    /// the roll up; on the way down the rows come in clear and fade in
    /// as they roll.
    private func fold(_ id: String, _ folding: Bool) {
        let beat = 0.15
        if folding {
            withAnimation(.easeOut(duration: beat * 0.6)) { _ = fading.insert(id) }
            DispatchQueue.main.asyncAfter(deadline: .now() + beat * 0.6) {
                // Unfolded again while fading: it stays open.
                guard fading.contains(id) else { return }
                withAnimation(.easeInOut(duration: beat)) { model.setCollapsed(id, true) }
                // Clear only once the rows have rolled away.
                DispatchQueue.main.asyncAfter(deadline: .now() + beat) {
                    if model.collapsed.contains(id) { fading.remove(id) }
                }
            }
        } else {
            fading.insert(id)
            withAnimation(.easeInOut(duration: beat)) { model.setCollapsed(id, false) }
            DispatchQueue.main.async {
                withAnimation(.easeIn(duration: beat)) { _ = fading.remove(id) }
            }
        }
    }

    private func workspaceRow(_ section: NavSection) -> some View {
        let folded = model.collapsed.contains(section.id)
        let name = section.workspace.home
            ? String(localized: "Personal")
            : section.workspace.name ?? section.workspace.docId
        // Hidden by opacity, not removed, so the row's layout holds
        // and an open menu keeps its anchor when the pointer leaves.
        let controls = hoveredWorkspace == section.id ? 1.0 : 0.0
        // One colour for both controls, as a solid system colour: a
        // borderless menu draws its label in its own tint and ignores
        // a hierarchical style, so the "…" and the chevron drifted.
        let muted = Color.textMuted
        return HStack(spacing: 2) {
            // Smaller than the rows and semibold: a heading over its
            // lists, not one more row.
            Text(verbatim: name)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(windowActive ? Color.textSecondary : .textMuted)
                .lineLimit(1)
            if let people = model.present[section.id] {
                PresenceAvatars(people: people)
                    .padding(.leading, 4)
            }
            Spacer(minLength: 0)
            Menu {
                workspaceMenu(section, name: name)
            } label: {
                Image(systemName: "ellipsis")
                    .foregroundStyle(muted)
                    .frame(width: 20, height: 20)
                    .contentShape(Rectangle())
            }
            // A plain button's menu draws the label as given.
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
            .hoverCircle()
            .opacity(controls)
            .accessibilityLabel(Text("Workspace Actions"))
            .help(Text("Workspace Actions"))
            // New list, as the web's `.nav-section-add`: opens the
            // group if it is folded, the row being inside it.
            Button {
                if folded { model.setCollapsed(section.id, false) }
                addingList = section.id
            } label: {
                Image(systemName: "plus")
                    .foregroundStyle(muted)
                    .frame(width: 20, height: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .hoverCircle()
            .opacity(controls)
            .accessibilityLabel(Text("New List"))
            .help(Text("New List"))
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(muted)
                .rotationEffect(.degrees(folded ? 0 : 90))
                .frame(width: 20, height: 20)
                .hoverCircle()
                .opacity(controls)
                .accessibilityHidden(true)
        }
        .font(.body)
        .imageScale(.medium)
        .frame(minHeight: 20)
        .contentShape(Rectangle())
        .onTapGesture { fold(section.id, !folded) }
        .onHover { inside in
            if inside {
                hoveredWorkspace = section.id
            } else if hoveredWorkspace == section.id {
                hoveredWorkspace = nil
            }
        }
        .contextMenu { workspaceMenu(section, name: name) }
        .selectionDisabled()
        .accessibilityAddTraits(.isHeader)
        .accessibilityAction(named: folded ? Text("Expand") : Text("Collapse")) {
            model.setCollapsed(section.id, !folded)
        }
    }

    @ViewBuilder
    private func workspaceMenu(_ section: NavSection, name: String) -> some View {
        let docId = section.id
        let target = section.target
        if !section.workspace.home {
            Button("Share…") { sharing = SharingTarget(docId: docId, name: name) }
            Button("Rename…") {
                // An unnamed workspace shows its id; the field starts empty.
                let window = NSApp.keyWindow
                WorkspaceConfirm.rename(name: section.workspace.name ?? "", on: window) { renamed in
                    model.renameWorkspace(docId, name: renamed) { error in
                        WorkspaceConfirm.failed(
                            String(localized: "Could not rename the workspace"), error, on: window)
                    }
                }
            }
            Divider()
        }
        Button("Export JSON…") {
            WorkspaceJSON.save(workspace: target, name: name, model: model, on: NSApp.keyWindow)
        }
        Button("Import JSON…") {
            WorkspaceJSON.load(workspace: target, model: model, on: NSApp.keyWindow)
        }
        switch section.workspace.home ? nil : model.ownsWorkspace[docId] {
        case true?:
            Divider()
            Button("Delete Workspace…") {
                WorkspaceConfirm.delete(name: name, on: NSApp.keyWindow) {
                    model.deleteWorkspace(docId) { error in
                        WorkspaceConfirm.failed(
                            String(localized: "Could not delete the workspace"), error, on: NSApp.keyWindow)
                    }
                }
            }
        case false?:
            Divider()
            Button("Leave Workspace…") {
                WorkspaceConfirm.leave(name: name, on: NSApp.keyWindow) {
                    model.leaveWorkspace(docId) { error in
                        WorkspaceConfirm.failed(
                            String(localized: "Could not leave the workspace"), error, on: NSApp.keyWindow)
                    }
                }
            }
        case nil:
            EmptyView()
        }
    }

    /// A user list's Delete (its right-click menu): confirms, then bins
    /// its open items (`ListConfirm`).
    private func confirmDelete(_ section: NavSection, _ list: ListInfo) {
        let target = section.target
        let shared = model.hasOtherMembers(section.id)
            ? section.workspace.name ?? section.workspace.docId : nil
        ListConfirm.delete(name: list.name, sharedWith: shared, on: NSApp.keyWindow) {
            model.deleteList(workspace: target, list: list.id, mode: .toBin)
        }
    }

    /// A starred item's mark on its row, in every list but Starred
    /// itself. Not a control: the item's panel stars and unstars.
    private var starMark: some View {
        StarGlyph(starred: true, size: 13)
            .accessibilityLabel(Text("Starred"))
    }

    /// A sidebar row's count; nothing is drawn for none.
    @ViewBuilder
    private func count(_ count: Int) -> some View {
        if count > 0 {
            Text(verbatim: "\(count)")
                .font(.system(size: SidebarLists.countSize))
                .foregroundStyle(.textMuted)
                .monospacedDigit()
        }
    }

    private var items: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let error = model.error {
                Text(verbatim: error)
                    .font(.footnote)
                    .foregroundStyle(.danger)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 6)
            }
            switch model.shown.lens {
            case .inbox: inbox
            case .starred: starred
            case .agenda: agenda
            case .assigned: assigned
            case .done: done
            case .bin: bin
            case .files: files
            case nil:
                if model.showsBoard { board } else { list }
            }
        }
    }

    /// A list's rows on the drag-and-drop list (`ItemList`): several
    /// can be selected, and dragged or ⌘-moved to reorder.
    private var list: some View {
        let workspace = model.shown.workspace
        let listId = model.shown.list
        return ItemList(
            surface: model.shown,
            rows: model.items.map {
                ItemListRow(
                    id: $0.id, workspace: workspace, text: $0.text, state: $0.state,
                    starred: model.starredIds.contains($0.id), when: $0.when)
            },
            // A capture has the panel: no row is its item.
            selected: model.capture == nil ? model.selected?.id : nil,
            reorder: true,
            select: { model.selectItem(workspace: $0?.workspace, id: $0?.id) },
            editTitle: { model.editTitle(workspace: $0.workspace, id: $0.id) },
            selectedCount: { [surface = model.shown] in model.rowsSelected($0, on: surface) },
            toggle: { row, done in model.setDone(workspace: row.workspace, id: row.id, done: done) },
            move: { ids, before in model.reorderItems(workspace: workspace, ids: ids, before: before) },
            menu: itemListMenu,
            draft: draftCapture(workspace: workspace, list: listId, state: nil),
            openTop: model.openTop,
            reveals: model.reveals,
            drop: sidebarDrop,
            lingers: true,
            closes: model.closes)
            // Under the toolbar, as a list is: the scroll view insets
            // its own content for it.
            // An empty list is its resting draft row: no note.
            .ignoresSafeArea()
    }

    /// A list's or a board lane's draft (`DraftSlot`), told to the model
    /// as it goes: the panel is the new item's page.
    /// `star`: Starred's draft, its items starred where it is.
    private func draftCapture(
        workspace: String?, list: String, state: ItemState?, star: Bool = false
    ) -> DraftCapture {
        DraftCapture(
            began: { model.draftBegan(workspace: workspace, list: list, state: state, star: star, before: $0) },
            typed: { model.rowTyped($0) },
            submitted: { text, before, end in
                model.draftSubmitted(
                    text, workspace: workspace, list: list, state: state, star: star, before: before, end: end)
            },
            ended: { model.rowEnded(cancelled: $0, click: $1) })
    }

    /// A list as a board (`BoardView`): its lanes by state, a card
    /// dragged between them taking the lane's. Below the toolbar, not
    /// under it: the lanes are boxes of their own.
    private var board: some View {
        let workspace = model.shown.workspace
        let listId = model.shown.list
        return BoardView(
            surface: model.shown,
            lanes: model.boardLanes,
            hidden: model.hiddenLanes,
            selected: model.capture == nil ? model.selected?.id : nil,
            current: { model.boardLanes },
            select: { model.selectItem(workspace: $0?.workspace, id: $0?.id) },
            editTitle: { model.editTitle(workspace: $0.workspace, id: $0.id) },
            selectedCount: { [surface = model.shown] in model.rowsSelected($0, on: surface) },
            toggle: { row, done in model.setDone(workspace: row.workspace, id: row.id, done: done) },
            move: { ids, state, before in
                model.moveToLane(workspace: workspace, ids: ids, state: state, before: before)
            },
            open: model.items.map(\.id),
            capture: { draftCapture(workspace: workspace, list: listId, state: $0) },
            hide: { model.setLane($0, hidden: true) },
            menu: itemListMenu,
            drop: sidebarDrop,
            reveals: model.reveals)
    }

    /// The Inbox: every open workspace's Inbox as one queue
    /// (`Engine.inbox`), narrowed by the filter (`InboxFilter.swift`).
    /// A queue in arrival order, oldest first, never reordered by hand
    /// (its rows only drag out, to the sidebar). A shared workspace's row names it at its far edge;
    /// each row's tick, panel and menu act in its own workspace. The row after the last makes an item in the
    /// filtered workspace's Inbox, Home's unfiltered.
    private var inbox: some View {
        let rows = model.inbox
        let workspace = model.inboxCaptureTarget
        let listId = MainWindowModel.inbox
        return ItemList(
            // One Inbox whatever the filter: a workspace checked or
            // unchecked adds or drops rows of this list.
            surface: Surface(lens: .inbox, workspace: nil, list: listId),
            rows: rows.map {
                ItemListRow(
                    id: $0.item.id, workspace: $0.workspace, text: $0.item.text, state: $0.item.state,
                    starred: model.starredIds.contains($0.item.id), note: model.inboxNote($0),
                    when: $0.item.nextWhen ?? $0.item.when)
            },
            // A capture has the panel: no row is its item.
            selected: model.capture == nil ? model.selected?.id : nil,
            reorder: false,
            select: { model.selectItem(workspace: $0?.workspace, id: $0?.id) },
            editTitle: { model.editTitle(workspace: $0.workspace, id: $0.id) },
            selectedCount: { [surface = model.shown] in model.rowsSelected($0, on: surface) },
            toggle: { row, done in model.setDone(workspace: row.workspace, id: row.id, done: done) },
            move: { _, _ in },
            menu: itemListMenu,
            draft: draftCapture(workspace: workspace, list: listId, state: nil),
            queue: true,
            openTop: model.openTop,
            reveals: model.reveals,
            drop: sidebarDrop,
            lingers: true,
            closes: model.closes)
            // An empty Inbox is its resting draft row: no note.
            .ignoresSafeArea()
    }

    /// Rows dragged out of a list, the Inbox, Starred, Assigned or Done onto the sidebar: the row
    /// under the drag is lit, and takes them when they are let go.
    private var sidebarDrop: ItemListDrop {
        ItemListDrop(
            moved: { model.drops.hover(at: $0, in: $1) },
            dropped: { rows, point, window in
                guard let target = model.drops.target(at: point, in: window) else { return .ignored }
                return .taken(keepsSelection: model.drop(rows, on: target, window: window))
            },
            ended: { model.drops.clear() })
    }

    /// What an empty list says, where its first row would be.
    private func emptyNote(_ text: Text) -> some View {
        text.foregroundStyle(.textSecondary)
            .padding(.horizontal, 20)
            .frame(height: 32)
            .allowsHitTesting(false)
    }

    /// The right-click menu of `ItemList`'s selected rows: Copy (the
    /// web's item clipboard, `ItemClipboard`), "Move…" to open the move
    /// panel on them (`MovePanel.swift`), then the Bin; one row alone
    /// can be duplicated too.
    private func itemListMenu(_ rows: [ItemListRow]) -> [AgendaTable.RowAction?] {
        guard let first = rows.first else { return [] }
        let refs = rows.map { ItemRef(workspace: $0.workspace, id: $0.id) }
        let move = AgendaTable.RowAction(title: String(localized: "Move…"), key: "m") { model.onMove(refs, nil) }
        let bin = AgendaTable.RowAction(title: String(localized: "Move to Bin")) { model.bin(refs) }
        let copy = AgendaTable.RowAction(title: String(localized: "Copy")) { model.copy(refs) }
        // Star while one of them is open (a closed one cannot be);
        // Unstar when every one is starred, a done one in Starred too.
        // (nil in the menu is a separator: no Star is left out.)
        let unstar = rows.allSatisfy(\.starred)
        let star = unstar || rows.contains { !$0.state.isClosed } ? [starAction(refs, unstar: unstar)] : []
        guard rows.count == 1 else { return [copy, move] + star + [nil, bin] }
        let duplicate = AgendaTable.RowAction(title: String(localized: "Duplicate")) {
            model.duplicate(workspace: first.workspace, id: first.id)
        }
        return [copy, duplicate, move] + star + [nil, bin]
    }

    /// A row menu's Star or Unstar (S), `MainWindowModel.toggleStar`.
    private func starAction(_ refs: [ItemRef], unstar: Bool) -> AgendaTable.RowAction {
        .init(title: unstar ? String(localized: "Unstar") : String(localized: "Star"), key: "s") {
            model.toggleStar(refs)
        }
    }

    /// The Calendar: the engine's agenda as it groups it. The days
    /// gone by that have rows (the events that happened on them; a
    /// task done today is at the end of Today, muted, and one done
    /// earlier is not here), then Overdue while something is,
    /// then Today, always there, then every day ahead, empty
    /// ones too, for two weeks and on to the last day with rows
    /// (only the days with rows under "Hide Empty Days"). It opens on
    /// Today's header (Overdue's, when it is there), the past above
    /// it, and the toolbar's "Today" comes back
    /// there: an AppKit table (`AgendaTable.swift`), which can be put
    /// on a row exactly. A row has its tick, its text with its star right after it,
    /// under that where it lives (the list, the workspace when it is
    /// not Personal's) and its place, then at the far edge the tone's
    /// note and its clock time when timed ("All day" for an event
    /// with none). A row with that second line
    /// is taller.
    private var agenda: some View {
        // A day's "+" makes a task on that day in Home's Inbox, as the
        // web's does (spec/calendar-plan.md "A day's Add").
        let listId = MainWindowModel.inbox
        // Read here, so a change of it draws the rows again.
        let selection = model.selectedRows
        return AgendaTable(
            groups: model.agenda,
            // A capture has the panel: no row is its item.
            selected: model.capture == nil ? model.selected?.id : nil,
            todayJumps: model.todayJumps,
            heading: Self.heading(for:),
            rowHeight: { agendaRowDetailed($0) || agendaRowEnd($0) != nil ? 42 : 24 },
            row: { row in AnyView(agendaRow(row, selection: selection)) },
            select: { row in model.selectItem(workspace: row?.docId, id: row?.id) },
            selectedCount: { [surface = model.shown] rows in
                model.rowsSelected(rows.map { ItemRef(workspace: $0.docId, id: $0.id) }, on: surface)
            },
            editTitle: { model.editTitle(workspace: $0.docId, id: $0.id) },
            // The other lists' menu (`itemListMenu`), one row's and
            // several rows'.
            menu: { rows in
                guard let row = rows.first else { return [] }
                guard rows.count == 1 else {
                    let refs = rows.map { ItemRef(workspace: $0.docId, id: $0.id) }
                    let unstar = model.unstars(refs)
                    let star = unstar || rows.contains { !$0.state.isClosed } ? [starAction(refs, unstar: unstar)] : []
                    let head: [AgendaTable.RowAction?] = [
                        .init(title: String(localized: "Copy")) { model.copy(refs) },
                        .init(title: String(localized: "Move…"), key: "m") { model.onMove(refs, nil) },
                    ]
                    return head + star + [
                        nil, .init(title: String(localized: "Move to Bin")) { model.bin(refs) },
                    ]
                }
                let ref = ItemRef(workspace: row.docId, id: row.id)
                let starred = model.starredIds.contains(row.id)
                let star = starred || !row.state.isClosed ? [starAction([ref], unstar: starred)] : []
                let head: [AgendaTable.RowAction?] = [
                    .init(title: String(localized: "Copy")) { model.copy([ref]) },
                    .init(title: String(localized: "Duplicate")) {
                        model.duplicate(workspace: row.docId, id: row.id)
                    },
                    .init(title: String(localized: "Move…"), key: "m") {
                        model.onMove([ref], (workspace: row.docId, list: row.listId))
                    },
                ]
                return head + star + [
                    nil,
                    .init(title: String(localized: "Move to Bin")) {
                        model.bin(workspace: row.docId, id: row.id)
                    },
                ]
            },
            reschedule: { rows, day in model.reschedule(rows, to: day) },
            capture: { day in
                ItemListCapture(
                    began: { model.rowBegan(workspace: nil, list: listId, when: day) },
                    typed: { model.rowTyped($0) },
                    submitted: {
                        model.rowSubmitted(
                            $0, workspace: nil, list: listId, chained: $1, click: $2, when: day, escaped: $3)
                    },
                    ended: { model.rowEnded(cancelled: $0, click: $1) },
                    settled: model.captureSettled)
            },
            captureSettled: model.captureSettled,
            reveals: model.reveals,
            dayJump: model.agendaDayJump,
            visibleDays: { model.agendaShows($0) })
            // Under the toolbar, as a list is: the scroll view insets
            // its own content for it.
            .ignoresSafeArea()
    }

    /// Whether a Calendar row has its second line (who it is assigned
    /// to, how it repeats, where it lives, its place): such a row is
    /// taller.
    private func agendaRowDetailed(_ row: AgendaEntry) -> Bool {
        agendaAssignee(row) != nil || row.spanLabel != nil || agendaRepeat(row) != nil
            || model.agendaListName(row) != nil || !(row.place?.label ?? "").isEmpty
    }

    /// How a Calendar row's event repeats, in the item panel's words;
    /// nil on one that does not.
    private func agendaRepeat(_ row: AgendaEntry) -> String? {
        guard let rule = row.repeats, let when = row.when else { return nil }
        return RepeatField.label(rule, when: when)
    }

    /// The clock a Calendar row stops at, drawn under its start: a
    /// timed row that starts and stops on the one day
    /// (`AgendaLane.start`). Such a row is taller too.
    private func agendaRowEnd(_ row: AgendaEntry) -> String? {
        if case .start(_, let end) = row.lane { return end }
        return nil
    }

    /// Who a Calendar row's item is assigned to, drawn as a small disc
    /// at the head of its second line (spec/sharing-plan.md
    /// "Assignment"): open items of a shared workspace only, as the
    /// web's rows. Nil while the workspace's member list is not known,
    /// which is always so for Personal; a nil email is a former member.
    private func agendaAssignee(_ row: AgendaEntry) -> (id: String, email: String?)? {
        guard !row.state.isClosed, let docId = row.docId, let id = row.assignee,
              let people = model.members[docId]
        else { return nil }
        return (id, people.first { $0.accountId == id }?.email)
    }

    private func agendaRow(_ row: AgendaEntry, selection: [ItemRef]) -> some View {
        // Muted: a done row, and every row of a day gone by, done or
        // not.
        let done = row.state == .done || row.past
        // An event's row has the event pill instead, open or done
        // (`AgendaEntry.showsCheck`). A cancelled event's has the box,
        // crossed, and it does nothing: the item's panel reopens it.
        let check = row.showsCheck
        let readOnly = row.event && row.state == .cancelled
        let listName = model.agendaListName(row)
        let place = row.place?.label ?? ""
        let detailed = agendaRowDetailed(row)
        let end = agendaRowEnd(row)
        // A selected event's pill is blue on every row it has, so a
        // span's rows on its other days show which are the same event
        // (the web's `data-picked`).
        let picked = model.selected.map { $0.id == row.id && $0.workspace == row.docId } ?? false
            || selection.contains(ItemRef(workspace: row.docId, id: row.id))
        // The date and time sit on the text's line too, not the middle
        // of a two-line row.
        return HStack(alignment: .rowTitle, spacing: 8) {
            // The tick sits on the text's line, not the row's middle.
            HStack(alignment: .rowTitle, spacing: 8) {
                // The event pill is drawn over the row below.
                if check, readOnly {
                    ItemCheckbox(state: row.state)
                        .accessibilityElement()
                        .accessibilityLabel(Text("Cancelled"))
                } else if check {
                    ItemCheckButton(state: row.state) { model.setDone(workspace: row.docId, id: row.id, done: $0) }
                } else {
                    EventSlot()
                }
                VStack(alignment: .leading, spacing: 4) {
                    // The star follows the text, not the row's far edge.
                    HStack(alignment: .center, spacing: 6) {
                        ItemTitleText(row.text)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .foregroundStyle(done ? AnyShapeStyle(.textSecondary) : AnyShapeStyle(Color.textPrimary))
                        if model.starredIds.contains(row.id) { starMark }
                    }
                    .alignmentGuide(.rowTitle) { $0[VerticalAlignment.center] }
                    if detailed {
                        HStack(alignment: .center, spacing: 8) {
                            if let assignee = agendaAssignee(row) {
                                let label = Text("Assigned to \(assignee.email ?? String(localized: "A former member"))")
                                MemberAvatar(accountId: assignee.id, email: assignee.email, side: 14)
                                    .accessibilityElement()
                                    .accessibilityLabel(label)
                                    .help(label)
                                    // Closer to what follows than
                                    // the line's own gap.
                                    .padding(.trailing, -3)
                            }
                            if let day = row.spanLabel {
                                // Which day of a multi-day span the row is.
                                Text("Day \(Int(day))").lineLimit(1).fixedSize()
                            }
                            if let repeats = agendaRepeat(row) {
                                HStack(alignment: .center, spacing: 2) {
                                    NavIcon(image: NavArt.repeats, size: 12).accessibilityHidden(true)
                                    Text(verbatim: repeats).lineLimit(1)
                                }
                                .help(Text(verbatim: repeats))
                            }
                            if let listName {
                                // The list's icon before its name, as
                                // the place's pin before the place.
                                HStack(alignment: .center, spacing: 2) {
                                    ListGlyph(icon: row.listIcon, size: 12).accessibilityHidden(true)
                                    Text(verbatim: listName).lineLimit(1)
                                }
                            }
                            if !place.isEmpty {
                                HStack(alignment: .center, spacing: 2) {
                                    NavIcon(image: NavArt.pin, size: 12).accessibilityHidden(true)
                                    Text(verbatim: place).lineLimit(1)
                                }
                            }
                        }
                        // As the end's clock on the same line.
                        .foregroundStyle(.textSecondary)
                    }
                }
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 4) {
                // What the day holds of the row (`AgendaEntry.lane`),
                // in the text's own colour and on its line.
                Group {
                    switch row.lane {
                    case .empty: EmptyView()
                    case .allDay: Text("All day").fixedSize()
                    case .start(let clock, _):
                        Text(verbatim: clock).monospacedDigit().fixedSize()
                    case .until(let clock):
                        Text("until \(clock)").monospacedDigit().fixedSize()
                    case .planned:
                        // The day it was scheduled for, as the other stamps are
                        // set; the Overdue header already says it is late.
                        if let day = Self.overdueDay(row) {
                            Text(verbatim: day).monospacedDigit().fixedSize()
                        }
                    }
                }
                .foregroundStyle(done ? AnyShapeStyle(.textSecondary) : AnyShapeStyle(Color.textPrimary))
                .alignmentGuide(.rowTitle) { $0[VerticalAlignment.center] }
                // The end's clock straight under the start's, muted,
                // on the second line's level.
                if let end {
                    Text(verbatim: end).foregroundStyle(.textSecondary).monospacedDigit().fixedSize()
                }
            }
        }
        // The pill runs the height of the row, so it spans the second
        // line too.
        .overlay(alignment: .leading) {
            if !check { EventPill(picked: picked) }
        }
        .itemRow(height: detailed || end != nil ? 42 : 24)
    }

    /// Starred: Home's curated order over every workspace. A row has
    /// its tick, its text and where it lives (the list, and the
    /// workspace when it is not Personal's). No star on a row: every
    /// one here has it. The item's panel takes it off.
    private var starred: some View {
        ItemList(
            surface: model.shown,
            rows: model.starred.map {
                ItemListRow(
                    id: $0.id, workspace: $0.docId, text: $0.text, state: $0.state,
                    note: [$0.listName, $0.docName].compactMap { $0 }.joined(separator: " · "),
                    muted: $0.state == .done)
            },
            // A capture has the panel: no row is its item.
            selected: model.capture == nil ? model.selected?.id : nil,
            reorder: true,
            select: { model.selectItem(workspace: $0?.workspace, id: $0?.id) },
            editTitle: { model.editTitle(workspace: $0.workspace, id: $0.id) },
            selectedCount: { [surface = model.shown] in model.rowsSelected($0, on: surface) },
            toggle: { row, done in model.setDone(workspace: row.workspace, id: row.id, done: done) },
            move: { ids, before in model.reorderStarred(ids: ids, before: before) },
            menu: itemListMenu,
            // Made in Home's Inbox and starred where the draft is, in one
            // call (the web's `captureToFocus`).
            draft: draftCapture(workspace: nil, list: MainWindowModel.inbox, state: nil, star: true),
            openTop: model.openTop,
            reveals: model.reveals,
            drop: sidebarDrop,
            lingers: true,
            closes: model.closes,
            reopenLingering: { row, before in
                model.reopenIntoStarred(workspace: row.workspace, id: row.id, before: before)
            })
            // Empty, Starred is its resting draft row: no note.
            .ignoresSafeArea()
    }

    /// Assigned: the open items assigned to this account in every
    /// workspace (spec/sharing-plan.md "Assignment"), dated ones first
    /// by their earliest date, then the rest newest first. A row has
    /// its tick, its text with its star, and at the far edge its list
    /// and, when not Personal's, its workspace. The tick drops
    /// the row. On `ItemList`, so rows drag onto the sidebar as a
    /// list's do; they stay assigned wherever they go.
    private var assigned: some View {
        ItemList(
            surface: model.shown,
            rows: model.assigned.map {
                ItemListRow(
                    id: $0.item.id, workspace: $0.workspace, text: $0.item.text, state: $0.item.state,
                    starred: model.starredIds.contains($0.item.id), note: model.assignedNote($0),
                    when: $0.item.nextWhen ?? $0.item.when)
            },
            selected: model.selected?.id,
            // By date, never by hand: its rows only drag out, to the
            // sidebar.
            reorder: false,
            select: { model.selectItem(workspace: $0?.workspace, id: $0?.id) },
            editTitle: { model.editTitle(workspace: $0.workspace, id: $0.id) },
            selectedCount: { [surface = model.shown] in model.rowsSelected($0, on: surface) },
            toggle: { row, done in model.setDone(workspace: row.workspace, id: row.id, done: done) },
            move: { _, _ in },
            menu: itemListMenu,
            drop: sidebarDrop,
            lingers: true,
            closes: model.closes)
            .ignoresSafeArea()
            .overlay(alignment: .topLeading) {
                if model.assigned.isEmpty { emptyNote(Text("Nothing assigned")) }
            }
    }

    /// Done: every workspace's newest Done items that the filter
    /// (`DoneFilter.swift`) admits, newest first. The tick puts a row
    /// back. As the web's Done rows: the tick, when it
    /// entered Done, the text, and the list it is on at the far edge.
    /// On `ItemList`, so rows drag onto the sidebar as a list's do: a
    /// list or an Inbox moves them there, still Done.
    private var done: some View {
        ItemList(
            surface: model.shown,
            rows: model.doneRows,
            // A capture has the panel: no row is its item.
            selected: model.capture == nil ? model.selected?.id : nil,
            // Newest first, never by hand: its rows only drag out, to
            // the sidebar.
            reorder: false,
            select: { model.selectItem(workspace: $0?.workspace, id: $0?.id) },
            editTitle: { model.editTitle(workspace: $0.workspace, id: $0.id) },
            selectedCount: { [surface = model.shown] in model.rowsSelected($0, on: surface) },
            toggle: { row, done in model.setDone(workspace: row.workspace, id: row.id, done: done) },
            move: { _, _ in },
            menu: itemListMenu,
            // Logged: made in Home's Inbox, done as it is made (the
            // web's Done log row).
            draft: draftCapture(workspace: nil, list: MainWindowModel.inbox, state: .done),
            logs: true,
            openTop: model.openTop,
            reveals: model.reveals,
            drop: sidebarDrop)
            .ignoresSafeArea()
            .overlay(alignment: .topLeading) {
                // The draft's row is where the note would be.
                if model.done.isEmpty, model.capture == nil {
                    emptyNote(
                        model.doneFilter.isEmpty
                            ? Text("Nothing here") : Text("No finished items match the filter."))
                }
            }
    }

    /// Empty, asked first: the sidebar row's menu. The Bin's own is in
    /// the toolbar (`MainSplit.swift`, `.emptyBin`).
    private var emptyBinButton: some View {
        Button("Empty") {
            BinConfirm.empty(count: model.binned.count, on: NSApp.keyWindow) { model.emptyBin() }
        }
        .disabled(model.binned.isEmpty)
    }

    /// The Bin: every workspace's binned items, newest binned first.
    /// As Done's rows, less the time: the checkbox, which ticks and
    /// unticks the item under the bin mask as the web's does (it stays
    /// in the Bin, and comes back done or not), the text, and
    /// at the far edge the list it would go back to (and the workspace
    /// when not Personal's). The rows' menu restores or deletes them;
    /// the toolbar's "Empty" empties the lot. Both deletes are for
    /// good, so both ask. On `ItemList`, so rows drag onto the sidebar
    /// as a list's do: a list or an Inbox takes them, restored.
    private var bin: some View {
        ItemList(
            surface: model.shown,
            rows: model.binned.map { row in
                let place = [model.binnedListName(row), model.sharedWorkspaceName(row.docId)]
                    .compactMap { $0 }.joined(separator: " · ")
                return ItemListRow(
                    id: row.id, workspace: row.docId, text: row.text, state: row.state,
                    note: place.isEmpty ? nil : place)
            },
            selected: model.selected?.id,
            // Newest first, never by hand: its rows only drag out, to
            // the sidebar.
            reorder: false,
            select: { model.selectItem(workspace: $0?.workspace, id: $0?.id) },
            editTitle: { model.editTitle(workspace: $0.workspace, id: $0.id) },
            selectedCount: { [surface = model.shown] in model.rowsSelected($0, on: surface) },
            toggle: { row, done in model.setDone(workspace: row.workspace, id: row.id, done: done) },
            move: { _, _ in },
            menu: binnedMenu,
            reveals: model.reveals,
            drop: sidebarDrop)
            .ignoresSafeArea()
            .overlay(alignment: .topLeading) {
                if model.binned.isEmpty { emptyNote(Text("Nothing here")) }
            }
    }

    /// The Files page: every attachment of the workspaces its filter
    /// checks (`FilesFilter.swift`), every open one by default, newest
    /// attached first until a column's name is clicked
    /// (`FilesTable.swift`). A click selects a file, which the panel then shows (`FilePanel.swift`);
    /// Return saves it.
    private var files: some View {
        let rows = model.filesShown, uploads = model.fileUploadsShown
        return FilesTable(
            rows: rows,
            uploads: uploads,
            sort: model.filesSort,
            selected: model.selectedFile,
            saving: model.filesSaving,
            failures: model.fileFailures,
            showsWorkspace: model.sections.count > 1,
            workspaceName: { model.workspaceLabel($0) },
            select: { model.selectFile($0?.file.id) },
            save: { model.saveFile($0) },
            deliver: { model.deliverFile($0, to: $1, done: $2) },
            rename: { model.askFileRename($0.file.id) },
            delete: { model.deleteFile($0, on: NSApp.keyWindow) },
            resort: { model.sortFiles($0) },
            dismiss: { model.dismissUpload($0) })
            .ignoresSafeArea()
            .overlay(alignment: .topLeading) {
                // Where the first row would be: below the column names.
                if rows.isEmpty, uploads.isEmpty {
                    emptyNote(Text("Nothing here")).padding(.top, FilesTable.headerHeight)
                }
            }
    }

    /// The right-click menu of the Bin's selected rows: the only place
    /// a binned item is restored or deleted from.
    private func binnedMenu(_ rows: [ItemListRow]) -> [AgendaTable.RowAction?] {
        guard !rows.isEmpty else { return [] }
        let refs = rows.map { ItemRef(workspace: $0.workspace, id: $0.id) }
        return [
            .init(title: String(localized: "Restore")) { model.restore(refs) },
            nil,
            .init(title: String(localized: "Delete")) {
                BinConfirm.delete(count: refs.count, on: NSApp.keyWindow) { model.deleteBinned(refs) }
            },
        ]
    }

    /// An overdue Calendar row's scheduled day, with its year once that
    /// differs. Nil for one scheduled earlier today: its time alone
    /// says when.
    static func overdueDay(_ row: AgendaEntry, now: Date = Date(), calendar: Calendar = .current) -> String? {
        guard let scheduled = row.when,
              let date = Agenda.start(of: scheduled, calendar: calendar),
              !calendar.isDate(date, inSameDayAs: now)
        else { return nil }
        if calendar.isDate(date, equalTo: now, toGranularity: .year) {
            return date.formatted(.dateTime.day().month(.abbreviated))
        }
        return date.formatted(.dateTime.day().month(.abbreviated).year())
    }

    /// A Done row's moment (unix ms): the time of day for today, the
    /// day of the week for the six days before it (further back a
    /// weekday would name the wrong week), then the date, with its year
    /// once that differs.
    static func stamp(_ millis: Int64, now: Date = Date(), calendar: Calendar = .current) -> String {
        let date = Date(timeIntervalSince1970: TimeInterval(millis) / 1000)
        let days = calendar.dateComponents(
            [.day], from: calendar.startOfDay(for: date), to: calendar.startOfDay(for: now)
        ).day ?? 0
        if days <= 0 { return date.formatted(date: .omitted, time: .shortened) }
        if days < 7 { return date.formatted(.dateTime.weekday(.abbreviated)) }
        if calendar.isDate(date, equalTo: now, toGranularity: .year) {
            return date.formatted(.dateTime.day().month(.abbreviated))
        }
        return date.formatted(.dateTime.day().month(.abbreviated).year())
    }

    /// "Today – 14 Nov" or the day spelled out ("Friday 20 Nov").
    static func heading(for group: AgendaGroup) -> String {
        if group.today {
            let date = Agenda.start(of: group.day) ?? Date()
            return String(localized: "Today – \(date.formatted(.dateTime.day().month(.abbreviated)))")
        }
        guard let date = Agenda.start(of: group.day) else { return group.day }
        return date.formatted(.dateTime.weekday(.wide).day().month(.abbreviated))
    }
}

private extension VerticalAlignment {
    /// The middle of a two-line row's first line: what sits beside the
    /// text (the tick) lines up with it, not with both lines.
    enum RowTitle: AlignmentID {
        static func defaultValue(in context: ViewDimensions) -> CGFloat { context[VerticalAlignment.center] }
    }

    static let rowTitle = VerticalAlignment(RowTitle.self)
}

/// The sidebar's new-list row, the web's (`NewListForm` in `nav.tsx`,
/// less its icon picker): the list glyph and a name field
/// (`NewListField`), which takes the caret as the row appears. Return,
/// Escape, the caret leaving, a press anywhere off the row or the
/// window losing the keyboard ends it: `done` gets the trimmed name, or
/// nil when there is none, and the row goes either way. It may be
/// called again as the row goes; the row keeps no state of its own
/// (see `newListName`).
private struct NewListRow: View {
    @Binding var name: String
    let done: (String?) -> Void

    var body: some View {
        Label {
            NewListField(placeholder: String(localized: "New List"), text: $name, ended: finish)
        } icon: {
            NavIcon(image: NavArt.list)
        }
        .navRow()
        // Most of the window takes a click without taking the keyboard
        // (a sidebar row, the bar, blank space), so the caret alone
        // does not say the row was left.
        .background(PressOutside(perform: finish))
        // Under a long sidebar the row can come up below the fold.
        .background(ScrollIntoView())
    }

    private func finish() {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        done(trimmed.isEmpty ? nil : trimmed)
    }
}

/// Scrolls the view it backs into sight once, as it joins a window:
/// whatever scroll view holds it moves by the least that shows it, with
/// a little room above and below. Nothing happens when it already is.
private struct ScrollIntoView: NSViewRepresentable {
    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ probe: Probe, context: Context) {}

    final class Probe: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window != nil else { return }
            // After the pass that lays the new row out.
            DispatchQueue.main.async { [weak self] in
                guard let self, self.window != nil else { return }
                self.scrollToVisible(self.bounds.insetBy(dx: 0, dy: -12))
            }
        }
    }
}

/// Calls `perform` on a mouse press outside the view it backs (in its
/// own window or another of the app's), and when its window stops
/// being key. The press goes on to whatever it was for.
private struct PressOutside: NSViewRepresentable {
    let perform: () -> Void

    func makeNSView(context: Context) -> Probe { Probe() }

    func updateNSView(_ probe: Probe, context: Context) {
        probe.perform = perform
    }

    static func dismantleNSView(_ probe: Probe, coordinator: ()) {
        probe.stop()
    }

    final class Probe: NSView {
        var perform: () -> Void = {}
        private var monitor: Any?
        private var resigned: NSObjectProtocol?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard let window else { return }
            monitor = NSEvent.addLocalMonitorForEvents(
                matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
            ) { [weak self] event in
                if let self, !self.holds(event) { self.perform() }
                return event
            }
            resigned = NotificationCenter.default.addObserver(
                forName: NSWindow.didResignKeyNotification, object: window, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.perform() }
            }
        }

        private func holds(_ event: NSEvent) -> Bool {
            event.window === window && convert(bounds, to: nil).contains(event.locationInWindow)
        }

        func stop() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            if let resigned { NotificationCenter.default.removeObserver(resigned) }
            monitor = nil
            resigned = nil
        }
    }
}

private extension View {
    /// A sidebar row's size: see the sidebar's `sidebarRowSize`.
    func navRow() -> some View {
        font(.body).fontWeight(.regular)
            .imageScale(.medium).frame(minHeight: 20)
    }

    /// An item row's size, fixed: 32 pt, the web's row height
    /// (`ROW_HEIGHT` in `js/web/src/Workspace.tsx`). The list adds 4 pt
    /// above and below the content. The line between two rows is the
    /// web's too. A row with a second line (the Calendar's) passes its
    /// own height.
    func itemRow(height: CGFloat = 24) -> some View {
        frame(height: height)
            .listRowSeparatorTint(Color(nsColor: PaneColor.rule(.load())))
    }

    /// An item row's right-click menu: the Edit menu's two item
    /// commands (`MainMenu.swift`).
    func itemMenu(_ model: MainWindowModel, workspace: String?, id: String) -> some View {
        contextMenu {
            Button("Duplicate") { model.duplicate(workspace: workspace, id: id) }
            Divider()
            Button("Move to Bin") { model.bin(workspace: workspace, id: id) }
        }
    }
}

/// The Bin's two deletes are for good: each asks first, as a sheet on
/// the window (a bare alert without one).
enum BinConfirm {
    static func delete(count: Int = 1, on window: NSWindow?, then confirmed: @escaping () -> Void) {
        ask(
            count == 1
                ? String(localized: "Delete this item permanently?")
                : String(localized: "Delete \(count) items permanently?"),
            count == 1
                ? String(localized: "It is removed from every device and cannot be restored.")
                : String(localized: "They are removed from every device and cannot be restored."),
            button: String(localized: "Delete"), on: window, then: confirmed)
    }

    static func empty(count: Int, on window: NSWindow?, then confirmed: @escaping () -> Void) {
        guard count > 0 else { return }
        ask(
            count == 1
                ? String(localized: "Delete 1 item permanently?")
                : String(localized: "Delete all \(count) items permanently?"),
            String(localized: "They are removed from every device and cannot be restored."),
            button: String(localized: "Empty Bin"), on: window, then: confirmed)
    }

    private static func ask(
        _ message: String, _ info: String, button: String, on window: NSWindow?,
        then confirmed: @escaping () -> Void
    ) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = message
        alert.informativeText = info
        alert.addButton(withTitle: button).hasDestructiveAction = true
        alert.addButton(withTitle: String(localized: "Cancel"))
        if let window {
            alert.beginSheetModal(for: window) { if $0 == .alertFirstButtonReturn { confirmed() } }
        } else if alert.runModal() == .alertFirstButtonReturn {
            confirmed()
        }
    }
}

/// Asked before a file is deleted from the Files page: the bytes do
/// not come back.
enum FileConfirm {
    static func delete(name: String, on window: NSWindow?, then confirmed: @escaping () -> Void) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "Delete this file permanently?")
        let info = String(localized: "“\(name)” is removed from every device and cannot be restored.")
        alert.informativeText = info
        alert.addButton(withTitle: String(localized: "Delete")).hasDestructiveAction = true
        alert.addButton(withTitle: String(localized: "Cancel"))
        if let window {
            alert.beginSheetModal(for: window) { if $0 == .alertFirstButtonReturn { confirmed() } }
        } else if alert.runModal() == .alertFirstButtonReturn {
            confirmed()
        }
    }
}

/// One list the move panel offers (`MovePanel.swift`).
struct MoveOption: Identifiable {
    /// What a typed call's `workspace` takes: nil is Home.
    let workspace: String?
    let list: PanelList
    /// The workspace's name when it is a shared one: the row's tag.
    let workspaceName: String?
    /// The items all live in this list already.
    let current: Bool

    var id: String { "\(workspace ?? "")/\(list.id)" }
}

/// A move across workspaces that changes who can see the item asks
/// first, as the web's dialog: into a workspace with other members it
/// says who will see it, out of one that it goes for everyone there.
enum MoveConfirm {
    /// `exposes` is set when the target has other members: how many
    /// members in all, nil inside when the count is not known.
    /// `removesFrom` names a source that has other members.
    /// `count` is how many items cross (several: a drop on the sidebar).
    static func across(
        to target: String, exposes: Int??, removesFrom source: String?, count: Int = 1, on window: NSWindow?,
        then confirmed: @escaping () -> Void
    ) {
        var lines: [String] = []
        if let exposes, count > 1 {
            lines.append(
                exposes.map { String(localized: "These \(count) items will be visible to all \($0) members of \(target).") }
                    ?? String(localized: "These \(count) items will be visible to everyone in \(target)."))
        } else if let exposes {
            lines.append(
                exposes.map { String(localized: "This item will be visible to all \($0) members of \(target).") }
                    ?? String(localized: "This item will be visible to everyone in \(target)."))
        }
        if let source {
            lines.append(
                count > 1
                    ? String(localized: "They will be removed from \(source) for everyone there.")
                    : String(localized: "It will be removed from \(source) for everyone there."))
        }
        let alert = NSAlert()
        alert.messageText = String(localized: "Move to \(target)?")
        alert.informativeText = lines.joined(separator: " ")
        alert.addButton(withTitle: String(localized: "Move"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        let finish = { (response: NSApplication.ModalResponse) in
            if response == .alertFirstButtonReturn { confirmed() }
        }
        if let window {
            alert.beginSheetModal(for: window, completionHandler: finish)
        } else {
            finish(alert.runModal())
        }
    }
}

/// Delete on a user list confirms, saying its open items go to the Bin, as
/// the web's dialog. On a workspace with other members it says they
/// will all see the result.
enum ListConfirm {
    /// Archive keeps a list's items in it, out of the sidebar: with
    /// open items among them it asks first, so live work is never
    /// shelved unseen; with none it archives at once (the web's
    /// `createArchiveListFlow`; it is one undo step either way).
    static func archive(
        name: String, open: Int, on window: NSWindow?, then confirmed: @escaping () -> Void
    ) {
        guard open > 0 else { return confirmed() }
        let alert = NSAlert()
        alert.messageText = String(localized: "Archive “\(name)”?")
        alert.informativeText = open == 1
            ? String(localized: "Its open item stays in it. Search finds the list to unarchive it.")
            : String(localized: "Its \(open) open items stay in it. Search finds the list to unarchive it.")
        alert.addButton(withTitle: String(localized: "Archive"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        let finish = { (response: NSApplication.ModalResponse) in
            if response == .alertFirstButtonReturn { confirmed() }
        }
        if let window {
            alert.beginSheetModal(for: window, completionHandler: finish)
        } else {
            finish(alert.runModal())
        }
    }

    static func delete(
        name: String, sharedWith workspace: String?, on window: NSWindow?,
        then confirmed: @escaping () -> Void
    ) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "Delete “\(name)”?")
        alert.informativeText = workspace.map {
            String(localized: "Its open items go to the Bin. Everyone in \($0) will see them.")
        } ?? String(localized: "Its open items go to the Bin.")
        alert.addButton(withTitle: String(localized: "Delete")).hasDestructiveAction = true
        alert.addButton(withTitle: String(localized: "Cancel"))
        let finish = { (response: NSApplication.ModalResponse) in
            if response == .alertFirstButtonReturn { confirmed() }
        }
        if let window {
            alert.beginSheetModal(for: window, completionHandler: finish)
        } else {
            finish(alert.runModal())
        }
    }
}

/// The New Workspace sheet: a standard alert with a name field, Create
/// enabled once the name has a non-blank character. Return in the field
/// is Create (the alert's default button), Escape is Cancel.
final class NewWorkspacePrompt: NSObject, NSTextFieldDelegate {
    private let alert = NSAlert()
    private let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))

    override init() {
        super.init()
        alert.messageText = String(localized: "New Workspace")
        alert.informativeText = String(localized: "Create a shareable workspace")
        field.placeholderString = String(localized: "Name")
        field.delegate = self
        alert.accessoryView = field
        alert.addButton(withTitle: String(localized: "Create"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.buttons[0].isEnabled = false
    }

    /// `completion` gets the trimmed name, or nil on Cancel.
    func run(on window: NSWindow, completion: @escaping (String?) -> Void) {
        alert.window.initialFirstResponder = field
        alert.beginSheetModal(for: window) { [field] response in
            let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            completion(response == .alertFirstButtonReturn && !name.isEmpty ? name : nil)
        }
    }

    func controlTextDidChange(_ obj: Notification) {
        alert.buttons[0].isEnabled = !field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

/// A disc behind a small control while the pointer is over it, as a
/// toolbar button's hover: the workspace row's "…" and chevron, and
/// the item panel fields' clear "x". A tint of `text_primary`, since
/// it sits on the sidebar and on a hovered field's `surface_2` alike.
private struct HoverCircle: ViewModifier {
    @State private var hovered = false

    func body(content: Content) -> some View {
        content
            .background(Circle().fill(Color.textPrimary.opacity(hovered ? 0.1 : 0)))
            .onHover { hovered = $0 }
            .animation(.easeOut(duration: 0.1), value: hovered)
    }
}

extension View {
    func hoverCircle() -> some View { modifier(HoverCircle()) }
}
