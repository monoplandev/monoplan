// The window's chrome, in AppKit as Xcode's or Sketch's is: a split
// view controller of three panes (the sidebar, the list, the
// item's panel), each one a SwiftUI view, under one toolbar that the
// split view divides. The toolbar has a separator tracking each
// divider, so each section of the bar ends where its pane does. The
// item's own controls (status, star, "…") are not in the bar: they are
// a row of ordinary buttons at the top of the panel (`ItemActionBar`).
// Over the list the bar shows the
// name of what is listed: the bar's own title item, a button, since the
// window's title cannot be clicked; on a user list it opens a popover
// that renames the list.
//
// SwiftUI's own `NavigationSplitView` and `.inspector` were tried
// here first: in a window made by hand their toolbar items do not
// land over the panel.
//

import AppKit
import MonoplanCore
import MonoplanDnd
import MonoplanDndCore
import MonoplanMacKit
import SwiftUI

private extension NSToolbarItem.Identifier {
    /// The separator tracking the panel's edge (the system's own
    /// inspector separator wants an inspector item).
    static let panelSeparator = NSToolbarItem.Identifier("MonoplanPanelSeparator")
    /// The separator tracking the sidebar's edge (the system's own
    /// wants a sidebar item).
    static let sidebarSeparator = NSToolbarItem.Identifier("MonoplanSidebarSeparator")
    /// Over the panel: search at its leading edge, New Item at the
    /// window's trailing edge (`panelItems`).
    static let search = NSToolbarItem.Identifier("MonoplanSearch")
    /// Before search while Done is shown: its filter's popover
    /// (`DoneFilter.swift`).
    static let doneFilter = NSToolbarItem.Identifier("MonoplanDoneFilter")
    /// On a board hiding lanes: a struck eye and how many, opening the
    /// menu that brings them back (the web's hidden-lanes button).
    static let hiddenLanes = NSToolbarItem.Identifier("MonoplanHiddenLanes")
    /// On a list: the current view's glyph, opening a menu of "List"
    /// and "Board" with the current one ticked (`BoardView.swift`; the
    /// web's display menu).
    static let viewMode = NSToolbarItem.Identifier("MonoplanViewMode")
    /// Before "Today" on the Calendar: its filter's popover
    /// (`CalendarFilter.swift`).
    static let agendaFilter = NSToolbarItem.Identifier("MonoplanAgendaFilter")
    /// Before new on the Inbox, while more than one workspace is open:
    /// its filter's popover (`InboxFilter.swift`).
    static let inboxFilter = NSToolbarItem.Identifier("MonoplanInboxFilter")
    /// Before the upload on Files, while more than one workspace is
    /// open: its filter's popover (`FilesFilter.swift`).
    static let filesFilter = NSToolbarItem.Identifier("MonoplanFilesFilter")
    /// The Calendar's "Today": scrolls back to Today's header.
    static let today = NSToolbarItem.Identifier("MonoplanToday")
    /// The Bin's "Empty": deletes everything in it, asked first.
    static let emptyBin = NSToolbarItem.Identifier("MonoplanEmptyBin")
    /// On an archived list (search opens one): bring it back.
    static let unarchive = NSToolbarItem.Identifier("MonoplanUnarchive")
    /// On a list shown as rows, the Inbox and Starred: a new item at
    /// the top (`MainWindowModel.newItemAtTop`).
    static let newItem = NSToolbarItem.Identifier("MonoplanNewItem")
    /// The Files page's upload, into the one workspace there is, or
    /// from a menu of them.
    static let upload = NSToolbarItem.Identifier("MonoplanUpload")
    static let uploadTo = NSToolbarItem.Identifier("MonoplanUploadTo")
    /// Over the sidebar, at its trailing edge, while there
    /// is no account. Nothing takes its place once there is one: the
    /// account lives in Settings and the menus.
    static let signIn = NSToolbarItem.Identifier("MonoplanSignIn")
    /// The list's name, in the window title's place, after the
    /// sidebar's separator. On a user list a click renames it.
    static let title = NSToolbarItem.Identifier("MonoplanTitle")
}

final class MainSplitViewController: NSSplitViewController, NSToolbarDelegate {
    private let model: MainWindowModel
    private let sidebarItem: NSSplitViewItem
    /// The theme shown (`applyTheme`).
    private var theme: ThemePreference
    private var themeObserver: NSObjectProtocol?
    /// Plain ⌫ / ⌦ on the list pane's rows (`deleteKey`).
    private var deleteMonitor: Any?
    /// Hands the keyboard back when the sidebar takes it
    /// (`guardSidebarFocus`).
    private var sidebarFocus: NSKeyValueObservation?
    private let listItem: NSSplitViewItem
    private let panelItem: NSSplitViewItem
    let toolbar = NSToolbar(identifier: "MonoplanMain")
    /// Set while `sync` moves the panel itself, so the resize it
    /// causes is not read as the user folding the panel away.
    /// The rename popover, while it is up.
    private var renamePopover: NSPopover?
    /// The Done filter's popover, while it is up.
    private var doneFilterPopover: NSPopover?
    /// The Calendar filter's popover, while it is up.
    private var calendarFilterPopover: NSPopover?
    /// The Inbox filter's popover, while it is up.
    private var inboxFilterPopover: NSPopover?
    /// The Files filter's popover, while it is up.
    private var filesFilterPopover: NSPopover?
    /// Search's overlay (`SearchPanel.swift`).
    private lazy var searchPanel = SearchPanelController(model: model)
    /// The move panel (`MovePanel.swift`).
    private lazy var movePanel = MovePanelController(model: model)

    static let sidebarWidth = (min: 160.0, initial: 200.0, max: 400.0)
    static let panelWidth = (min: 240.0, max: 520.0)

    /// The toolbar before the first `sync`: the title's section after
    /// the sidebar's separator. `sync` adds the panel's items
    /// (`panelItems`) after, and Sign In over the sidebar while there
    /// is no account; otherwise nothing is over the sidebar (a new
    /// list is begun in the sidebar itself, from its workspace's
    /// heading).
    private static let fixedItems = listItems(lens: nil)

    /// The list's section of the bar: its title, then at its trailing
    /// edge what is the lens's own. On Done its filter; on the Calendar
    /// its filter and "Today", each on a glass of its own (the space
    /// between them: adjacent buttons would share one); on the Inbox
    /// its filter, while there are workspaces to pick from
    /// (`workspaces`); on the Bin "Empty"; on Files its
    /// filter, as the Inbox's, and the upload button (`uploads`: how
    /// many workspaces it can go to); on a list its list / board
    /// switch, after the hidden lanes' button while its board hides any
    /// (`hiddenLanes`), and "Unarchive" first on an archived list
    /// (`archived`). Last of them, "+" where the list takes one
    /// (`newItem`: a list as rows, the Inbox, Starred, Done).
    private static func listItems(
        lens: Lens?, workspaces: Int = 1, hiddenLanes: Int = 0, archived: Bool = false, newItem: Bool = false,
        uploads: Int = 0
    ) -> [NSToolbarItem.Identifier] {
        var own: [NSToolbarItem.Identifier]
        switch lens {
        case .done: own = [.doneFilter]
        case .agenda: own = [.agendaFilter, .space, .today]
        case .inbox where workspaces > 1: own = [.inboxFilter]
        case .bin: own = [.emptyBin]
        case .files:
            own = workspaces > 1 ? [.filesFilter] : []
            if uploads > 0 { own += (own.isEmpty ? [] : [.space]) + [uploads > 1 ? .uploadTo : .upload] }
        // A list of the user's: its rows, or its board.
        case nil: own = hiddenLanes > 0 ? [.hiddenLanes, .space, .viewMode] : [.viewMode]
        default: own = []
        }
        if archived { own = [.unarchive, .space] + own }
        // "+" last, at the section's trailing edge, on a glass of its own.
        if newItem { own += (own.isEmpty ? [] : [.space]) + [.newItem] }
        return [.sidebarSeparator, .title, .flexibleSpace] + own
    }

    init(model: MainWindowModel) {
        self.model = model
        theme = .load()
        sidebarItem = Self.makeSidebarItem(
            Self.pane(MainWindowView(model: model, pane: .sidebar)))
        listItem = NSSplitViewItem(
            viewController: Self.pane(MainWindowView(model: model, pane: .list)))
        // A plain pane, not an inspector item: an inspector is glass,
        // and the bar's background shows through it.
        panelItem = NSSplitViewItem(
            viewController: Self.pane(ItemPanelPane(model: model)))
        super.init(nibName: nil, bundle: nil)
        // "Move…" in a row's menu: the move panel over this window.
        model.onMove = { [weak self] refs, current in
            guard let self, let window = self.view.window else { return }
            self.movePanel.show(refs, current: current, over: window)
        }
        // A press that takes the keyboard from the new-item row: in
        // the panel, it is after the item being typed (`ItemCapture`).
        model.focusContent = { [weak self] in self?.focusContent() }
        model.isInPanel = { [weak self] point in
            guard let self else { return false }
            let view = self.panelItem.viewController.view
            return view.window != nil && view.bounds.contains(view.convert(point, from: nil))
        }
        // Before the panes go in: the split view with our dividers.
        let split = PaneSplitView()
        split.isVertical = true
        split.dividerStyle = .thin
        // Glass's lines are subviews that are not panes (`PaneSplitView`).
        split.arrangesAllSubviews = false
        splitView = split
        listItem.minimumThickness = 260
        panelItem.minimumThickness = Self.panelWidth.min
        panelItem.maximumThickness = Self.panelWidth.max
        // Always there (2026-11-20): the selected item's page, a new
        // item's while one is typed, and empty otherwise.
        panelItem.canCollapse = false
        // As a sidebar's: the window's resizing goes to the list.
        panelItem.holdingPriority = sidebarItem.holdingPriority
        addSplitViewItem(sidebarItem)
        addSplitViewItem(listItem)
        addSplitViewItem(panelItem)
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        // The General pane's Theme picker writes the default.
        themeObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.applyTheme() }
        }
    }

    deinit {
        if let themeObserver { NotificationCenter.default.removeObserver(themeObserver) }
        if let deleteMonitor { NSEvent.removeMonitor(deleteMonitor) }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        showTheme()
        deleteMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.deleteKey(event) || self.rowKey(event) || self.returnKey(event)
                    || self.bracketKey(event) || self.slashKey(event) else { return event }
            return nil
        }
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        guardSidebarFocus()
    }

    /// The sidebar never has the keyboard (2026-12-20): a click on a
    /// row picks it and the keyboard goes to the list pane's rows
    /// (`focusContent`), and Tab passes over it. Its own lists refuse
    /// the keyboard (`DndListView.takesFocus`) and their picks call
    /// `focusContent` themselves; the SwiftUI `List` around them has
    /// no public switch for it, so when it (or anything else in the
    /// sidebar but a text being typed, a new list's name) becomes
    /// first responder, the keyboard goes to the rows.
    private func guardSidebarFocus() {
        guard sidebarFocus == nil, let window = view.window else { return }
        let sidebar = sidebarItem.viewController.view
        sidebarFocus = window.observe(\.firstResponder, options: [.new]) { [weak self] _, change in
            guard let now = change.newValue as? NSView, now.isDescendant(of: sidebar),
                  !(now is NSText), !(now is NSTextField) else { return }
            DispatchQueue.main.async { self?.focusContent() }
        }
    }

    /// The keyboard to the list pane's rows: a list's, a board lane's
    /// (the one with a selection, else the first shown), the
    /// Calendar's table. After the pane has drawn what was just picked
    /// (a picked list's rows are new views), so on the next turns of
    /// the run loop; a text being typed in the pane keeps it.
    private func focusContent() {
        func attempt(_ tries: Int) {
            DispatchQueue.main.async { [weak self] in
                guard let self, let window = self.view.window else { return }
                let pane = self.listItem.viewController.view
                if let editor = window.firstResponder as? NSView, editor is NSText || editor is NSTextField,
                   editor.isDescendant(of: pane) { return }
                if let rows = Self.rows(in: pane) {
                    if window.firstResponder !== rows { window.makeFirstResponder(rows) }
                } else if tries > 0 {
                    attempt(tries - 1)
                } else if let now = window.firstResponder as? NSView,
                          now.isDescendant(of: self.sidebarItem.viewController.view) {
                    window.makeFirstResponder(nil)
                }
            }
        }
        attempt(3)
    }

    /// The view in `pane` that takes the rows' keys: of the shown
    /// lists and tables that take the keyboard, the first with a
    /// selection, else the first.
    private static func rows(in pane: NSView) -> NSView? {
        var found: [NSView] = []
        func walk(_ view: NSView) {
            guard !view.isHidden else { return }
            if view is DndListView || view is NSTableView {
                if view.acceptsFirstResponder { found.append(view) }
                return
            }
            view.subviews.forEach(walk)
        }
        walk(pane)
        func selected(_ view: NSView) -> Bool {
            if let list = view as? DndListView { return !list.selectedKeys.isEmpty }
            if let table = view as? NSTableView { return !table.selectedRowIndexes.isEmpty }
            return false
        }
        return found.first(where: selected) ?? found.first
    }

    /// Plain Delete (⌫, or ⌦) while the list pane's rows have the
    /// keyboard: a list's, a board lane's, the Calendar's: its selected
    /// rows to the Bin, as Move to Bin. On the Bin it deletes them for
    /// good, as the rows' Delete does, asking first (`BinConfirm`), and
    /// on Files the selected file, asking too (`FileConfirm`). A text being typed in keeps the key, and so does the sidebar.
    /// True: taken.
    private func deleteKey(_ event: NSEvent) -> Bool {
        guard event.keyCode == 51 || event.keyCode == 117,
              event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty,
              let window = view.window, event.window === window,
              let responder = window.firstResponder as? NSView, !(responder is NSText),
              responder.isDescendant(of: listItem.viewController.view) else { return false }
        if let list = responder as? DndListView, list.model.isDragging { return false }
        if model.shown.lens == .bin {
            let rows = model.selectedRows
            let refs = rows.isEmpty ? model.selected.map { [ItemRef(workspace: $0.workspace, id: $0.id)] } ?? [] : rows
            guard !refs.isEmpty else { return false }
            BinConfirm.delete(count: refs.count, on: window) { [model] in model.deleteBinned(refs) }
            return true
        }
        if model.shown.lens == .files {
            guard let file = model.currentFile else { return false }
            model.deleteFile(file, on: window)
            return true
        }
        let refs = binnable
        guard !refs.isEmpty else { return false }
        model.bin(refs)
        return true
    }

    /// Plain M and S while the list pane's rows have the keyboard, as
    /// Delete is taken (`deleteKey`): M opens the move panel on the
    /// selected rows (else the panel's item), S stars them, or unstars
    /// them when every one is starred ("Move…" and "Star" in a row's
    /// menu). Not on the Bin. True: taken.
    private func rowKey(_ event: NSEvent) -> Bool {
        guard event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty,
              let key = event.charactersIgnoringModifiers, key == "m" || key == "s",
              let window = view.window, event.window === window,
              let responder = window.firstResponder as? NSView, !(responder is NSText),
              responder.isDescendant(of: listItem.viewController.view) else { return false }
        if let list = responder as? DndListView, list.model.isDragging { return false }
        let refs = binnable
        guard !refs.isEmpty else { return false }
        if key == "m" { model.onMove(refs, nil) } else { model.toggleStar(refs) }
        return true
    }

    /// Plain Return while the list pane's rows have the keyboard and
    /// one item is in the panel: its title takes the caret there, as a
    /// double-click on its row does (`MainWindowModel.editTitle`).
    /// Return in the title gives the keyboard back to the rows. Not
    /// mid-drag. True: taken.
    private func returnKey(_ event: NSEvent) -> Bool {
        guard event.keyCode == 36 || event.keyCode == 76,
              event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty,
              let window = view.window, event.window === window,
              let responder = window.firstResponder as? NSView, !(responder is NSText),
              responder.isDescendant(of: listItem.viewController.view),
              model.capture == nil, let selected = model.selected else { return false }
        if let list = responder as? DndListView, list.model.isDragging { return false }
        model.editTitle(workspace: selected.workspace, id: selected.id)
        return true
    }

    /// A typed / anywhere in the window but a text being typed (the
    /// notes' own / menu, a slash in a title): Search, as ⌘F and the
    /// web's slash key. By the character produced, so Shift is allowed:
    /// the slash is ⇧7 on the Spanish and German layouts. Not mid-drag.
    /// True: taken.
    private func slashKey(_ event: NSEvent) -> Bool {
        guard event.modifierFlags.intersection([.command, .option, .control]).isEmpty,
              event.characters == "/",
              let window = view.window, event.window === window else { return false }
        if let responder = window.firstResponder {
            if responder is NSText || responder is NSTextField { return false }
            if let list = responder as? DndListView, list.model.isDragging { return false }
        }
        searchPanel.show(over: window)
        return true
    }

    /// Plain [ and ] anywhere in the window but a text being typed:
    /// the sidebar row before or after the one shown
    /// (`MainWindowModel.stepNav`), as the web's bracket keys. Not
    /// mid-drag. True: taken.
    private func bracketKey(_ event: NSEvent) -> Bool {
        guard event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty,
              let key = event.characters, key == "[" || key == "]",
              let window = view.window, event.window === window else { return false }
        if let responder = window.firstResponder {
            if responder is NSText || responder is NSTextField { return false }
            if let list = responder as? DndListView, list.model.isDragging { return false }
        }
        model.stepNav(by: key == "]" ? 1 : -1)
        return true
    }

    /// The sidebar's split item: a plain pane under either theme, not
    /// the system's sidebar item, whose glass is a sheet of its own
    /// floating in the window. Paper: the SwiftUI side fills it in
    /// `NSColor.surface1`, the other panes' ground
    /// (`MainWindowView.sidebar`). Glass: in the see-through material
    /// every pane is (`PaneGround`).
    private static func makeSidebarItem(_ pane: NSViewController) -> NSSplitViewItem {
        let item = NSSplitViewItem(viewController: pane)
        // A sidebar item's own priority: the window's resizing goes to
        // the list.
        item.holdingPriority = NSLayoutConstraint.Priority(260)
        item.minimumThickness = sidebarWidth.min
        item.maximumThickness = sidebarWidth.max
        item.canCollapse = false
        return item
    }

    /// The theme changed.
    private func applyTheme() {
        let next = ThemePreference.load()
        guard next != theme else { return }
        theme = next
        showTheme()
    }

    /// The dividers' colour goes by the theme (`PaneSplitView`); the
    /// panes' grounds follow it themselves (`PaneGround`).
    private func showTheme() {
        (splitView as? PaneSplitView)?.theme = theme
        // What AppKit draws in the theme's colours (rows' boxes and
        // lines) is drawn again.
        func redraw(_ view: NSView) {
            view.needsDisplay = true
            view.subviews.forEach(redraw)
        }
        redraw(view)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// A pane's SwiftUI view, sized by the split view alone. Left to
    /// itself a hosting controller turns its content's smallest and
    /// largest sizes into constraints on the pane, and so on the
    /// window: content with nothing in it for a moment (the panel
    /// between two selections) then folds the window down to its bar,
    /// and content wider than its pane pushes the pane off the
    /// toolbar's sections.
    private static func pane<Content: View>(_ view: Content) -> NSViewController {
        let host = NSHostingController(rootView: view)
        host.sizingOptions = []
        return host
    }

    /// The sidebar at its default width, then whatever the dividers
    /// were last left at (the split view saves them under the name).
    /// Once the window has its size.
    func restoreDividers() {
        splitView.setPosition(Self.sidebarWidth.initial, ofDividerAt: 0)
        splitView.autosaveName = "MonoplanMainSplit"
        // The saved layout can hold a pane collapsed (a build that let
        // one fold wrote it), and nothing here would bring it back.
        for item in [sidebarItem, panelItem] where item.isCollapsed {
            item.isCollapsed = false
        }
        sync()
    }

    // MARK: The model's state, shown

    /// The toolbar's sections. Called on every change of the model.
    func sync() {
        // Over the sidebar, before its separator: Sign In while there
        // is no account, the space before pushing it to the sidebar's
        // trailing edge. Then the list's section and the panel's.
        // Whatever already matches from the front stays; the tail is
        // rebuilt.
        #if DEMO
        // The build the demo videos film: no account, and no asking for one.
        let lead: [NSToolbarItem.Identifier] = []
        #else
        let lead: [NSToolbarItem.Identifier] = model.signedIn ? [] : [.flexibleSpace, .signIn]
        #endif
        let wanted = lead
            + Self.listItems(
                lens: model.shown.lens, workspaces: model.sections.count,
                hiddenLanes: model.hiddenLanes.count, archived: model.archivedList != nil,
                newItem: model.takesNewItemAtTop,
                uploads: model.uploadTargets.count)
            + Self.panelItems
        let have = toolbar.items.map(\.itemIdentifier)
        if have != wanted {
            let kept = zip(have, wanted).prefix { $0 == $1 }.count
            while toolbar.items.count > kept {
                toolbar.removeItem(at: toolbar.items.count - 1)
            }
            for identifier in wanted.dropFirst(kept) {
                toolbar.insertItem(withItemIdentifier: identifier, at: toolbar.items.count)
            }
        }
        for item in toolbar.items { update(item) }
    }

    /// The panel's part of the bar: its separator, and search at the
    /// window's trailing edge (where New Item was till 2026-12-19; it
    /// is the list section's "+" since 2026-12-20, `listItems`). The
    /// item's own controls are in the panel (`ItemActionBar`).
    private static let panelItems: [NSToolbarItem.Identifier] =
        [.panelSeparator, .flexibleSpace, .search]

    private func update(_ toolbarItem: NSToolbarItem) {
        if toolbarItem.itemIdentifier == .title {
            guard let view = toolbarItem.view as? ToolbarTitleView else { return }
            view.title = model.listTitle
            view.count = model.titleCount
            toolbarItem.label = model.windowTitle
            view.renamable = model.renamableList != nil
            return
        }
        if toolbarItem.itemIdentifier == .viewMode {
            // The glyph of the view on screen, and the menu with that
            // view ticked.
            guard let item = toolbarItem as? NSMenuToolbarItem else { return }
            let board = model.showsBoard
            let label = String(localized: "View")
            func glyph(board: Bool, side: CGFloat, label: String? = nil) -> NSImage? {
                board
                    ? NSImage(systemSymbolName: "rectangle.split.3x1", accessibilityDescription: label)
                    : NavArt.sized(NavArt.listView, side, label: label)
            }
            let modes: [(title: String, board: Bool)] = [
                (String(localized: "List"), false),
                (String(localized: "Board"), true),
            ]
            item.image = glyph(board: board, side: 20, label: label)
            item.label = label
            item.toolTip = label
            let menu = NSMenu()
            for mode in modes {
                let row = ClosureMenuItem(.init(title: mode.title, run: { [model] in model.setBoard(mode.board) }))
                row.image = glyph(board: mode.board, side: 16)
                row.state = mode.board == board ? .on : .off
                menu.addItem(row)
            }
            item.menu = menu
            return
        }
        if toolbarItem.itemIdentifier == .hiddenLanes {
            // The count beside the struck eye, and the menu: one row a
            // hidden lane, with how many cards it holds, then "Unhide
            // All" while there is more than one.
            guard let item = toolbarItem as? NSMenuToolbarItem else { return }
            let hidden = model.hiddenLanes
            let label = String(localized: "\(hidden.count) hidden")
            item.image = FilterArt.image(count: hidden.count, label: label, symbol: "eye.slash")
            item.label = label
            item.toolTip = label
            let lanes = model.boardLanes
            let menu = NSMenu()
            for lane in hidden {
                let name = ItemPanel.statusLabel(lane)
                let count = lanes.first { $0.state == lane }?.rows.count ?? 0
                menu.addItem(ClosureMenuItem(.init(
                    title: String(localized: "Unhide \(name) (\(count))"),
                    run: { [model] in model.setLane(lane, hidden: false) })))
            }
            if hidden.count > 1 {
                menu.addItem(.separator())
                menu.addItem(ClosureMenuItem(.init(
                    title: String(localized: "Unhide All"), run: { [model] in model.unhideAllLanes() })))
            }
            item.menu = menu
            return
        }
        if toolbarItem.itemIdentifier == .uploadTo {
            guard let item = toolbarItem as? NSMenuToolbarItem else { return }
            let label = String(localized: "Upload Files")
            item.image = NSImage(systemSymbolName: "square.and.arrow.up", accessibilityDescription: label)
            item.label = label
            item.toolTip = label
            let menu = NSMenu()
            // Enabled as set here: a full workspace's entry is dimmed.
            menu.autoenablesItems = false
            for target in model.uploadTargets {
                let entry = ClosureMenuItem(.init(
                    title: target.full
                        ? String(localized: "Upload to \(target.name) (Storage Full)")
                        : String(localized: "Upload to \(target.name)"),
                    run: { [weak self] in self?.pickFiles(for: target.workspace) }))
                entry.isEnabled = !target.full
                menu.addItem(entry)
            }
            item.menu = menu
            return
        }
        if toolbarItem.itemIdentifier == .upload {
            let full = model.uploadTargets.first?.full ?? false
            toolbarItem.isEnabled = !full
            toolbarItem.toolTip = full ? String(localized: "Storage is full") : String(localized: "Upload Files")
            return
        }
        if toolbarItem.itemIdentifier == .emptyBin {
            // Nothing to empty: the button is there, dimmed.
            toolbarItem.isEnabled = !model.binned.isEmpty
            return
        }
        if toolbarItem.itemIdentifier == .doneFilter {
            // The count beside the glyph while any check is in effect, as
            // the web's trigger; the hint says it too.
            let count = model.doneFilter.count
            let label = count > 0 ? String(localized: "Filter (\(count) active)") : String(localized: "Filter")
            toolbarItem.image = FilterArt.image(count: count, label: label)
            toolbarItem.label = label
            toolbarItem.toolTip = label
            return
        }
        if toolbarItem.itemIdentifier == .inboxFilter {
            // How many workspaces are picked; 0 is All Workspaces.
            let count = model.inboxPicked.count
            let label = count > 0 ? String(localized: "Filter (\(count) active)") : String(localized: "Filter")
            toolbarItem.image = FilterArt.image(count: count, label: label)
            toolbarItem.label = label
            toolbarItem.toolTip = label
            return
        }
        if toolbarItem.itemIdentifier == .filesFilter {
            // How many workspaces are checked; 0 is every one.
            let count = model.filesPicked.count
            let label = count > 0 ? String(localized: "Filter (\(count) active)") : String(localized: "Filter")
            toolbarItem.image = FilterArt.image(count: count, label: label)
            toolbarItem.label = label
            toolbarItem.toolTip = label
            return
        }
        if toolbarItem.itemIdentifier == .agendaFilter {
            // The count of checked workspaces beside the glyph, as Done's.
            // "Hide Empty Days" is a view option, not counted (the web's).
            let count = model.calendarCheckedDocs.count
            let label = count > 0 ? String(localized: "Filter (\(count) active)") : String(localized: "Filter")
            toolbarItem.image = FilterArt.image(count: count, label: label)
            toolbarItem.label = label
            toolbarItem.toolTip = label
            return
        }
    }

    // MARK: Toolbar

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        Self.fixedItems
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        Self.fixedItems + [.hiddenLanes, .viewMode, .doneFilter, .agendaFilter, .inboxFilter, .filesFilter, .today, .emptyBin, .unarchive, .panelSeparator, .signIn, .search, .newItem, .upload, .uploadTo]
    }

    func toolbar(
        _ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        if identifier == .sidebarSeparator {
            return NSTrackingSeparatorToolbarItem(identifier: identifier, splitView: splitView, dividerIndex: 0)
        }
        if identifier == .panelSeparator {
            return NSTrackingSeparatorToolbarItem(identifier: identifier, splitView: splitView, dividerIndex: 1)
        }
        if identifier == .hiddenLanes || identifier == .viewMode || identifier == .uploadTo {
            let item = NSMenuToolbarItem(itemIdentifier: identifier)
            item.showsIndicator = false
            item.isBordered = true
            update(item)
            return item
        }
        let item = NSToolbarItem(itemIdentifier: identifier)
        switch identifier {
        case .title:
            // Text with a caret on hover, not a bordered control: no
            // glass. The click does nothing off a user list.
            let view = ToolbarTitleView()
            view.title = model.listTitle
            view.count = model.titleCount
            view.onClick = { [weak self, weak view] in
                guard let self, let view else { return }
                self.titleClicked(view)
            }
            item.view = view
            item.isBordered = false
        case .signIn:
            let label = String(localized: "Sign In")
            item.title = label
            item.label = label
            item.isBordered = true
            item.target = self
            item.action = #selector(signIn(_:))
        case .search:
            // Search's overlay, as ⌘F (Edit › Find…).
            let label = String(localized: "Search")
            item.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: label)
            item.label = label
            item.toolTip = label
            item.isBordered = true
            item.target = self
            item.action = #selector(openSearch(_:))
        case .doneFilter:
            item.isBordered = true
            item.target = self
            item.action = #selector(filterDone(_:))
        case .agendaFilter:
            item.isBordered = true
            item.target = self
            item.action = #selector(filterCalendar(_:))
        case .inboxFilter:
            item.isBordered = true
            item.target = self
            item.action = #selector(filterInbox(_:))
        case .filesFilter:
            item.isBordered = true
            item.target = self
            item.action = #selector(filterFiles(_:))
        case .today:
            let label = String(localized: "Today")
            item.title = label
            item.label = label
            item.isBordered = true
            item.target = self
            item.action = #selector(jumpToToday(_:))
        case .newItem:
            let label = String(localized: "New Item")
            item.image = NSImage(systemSymbolName: "plus", accessibilityDescription: label)
            item.label = label
            item.toolTip = label
            item.isBordered = true
            item.target = self
            item.action = #selector(newItemAtTop(_:))
        case .upload:
            let label = String(localized: "Upload Files")
            item.image = NSImage(systemSymbolName: "square.and.arrow.up", accessibilityDescription: label)
            item.label = label
            item.isBordered = true
            // Enabled by `update`, not by the responder chain's say.
            item.autovalidates = false
            item.target = self
            item.action = #selector(uploadFiles(_:))
        case .emptyBin:
            let label = String(localized: "Empty")
            item.title = label
            item.label = label
            item.toolTip = String(localized: "Empty Bin")
            item.isBordered = true
            // Enabled by `update`, not by the responder chain's say.
            item.autovalidates = false
            item.target = self
            item.action = #selector(emptyBin(_:))
        case .unarchive:
            let label = String(localized: "Unarchive")
            item.title = label
            item.label = label
            item.toolTip = String(localized: "Unarchive List")
            item.isBordered = true
            item.target = self
            item.action = #selector(unarchive(_:))
        default:
            return nil
        }
        update(item)
        return item
    }

    @objc private func jumpToToday(_ sender: Any?) {
        model.jumpToToday()
    }

    @objc private func uploadFiles(_ sender: Any?) {
        guard let target = model.uploadTargets.first, !target.full else { return }
        pickFiles(for: target.workspace)
    }

    /// The Files page's upload: any number of files, into `workspace`.
    /// The rows then have the keyboard, for the file that ends up
    /// selected.
    private func pickFiles(for workspace: String?) {
        guard let window = view.window else { return }
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.prompt = String(localized: "Upload")
        panel.beginSheetModal(for: window) { [weak self] answer in
            guard let self, answer == .OK else { return }
            self.model.uploadFiles(panel.urls, to: workspace)
            self.focusContent()
        }
    }

    /// Every binned item deleted for good, so it asks first
    /// (`BinConfirm`).
    @objc private func emptyBin(_ sender: Any?) {
        BinConfirm.empty(count: model.binned.count, on: view.window) { [model] in model.emptyBin() }
    }

    /// The archived list on screen back in the sidebar, as it was.
    @objc private func unarchive(_ sender: Any?) {
        guard let target = model.archivedList else { return }
        model.setListArchived(workspace: target.workspace, list: target.list, archived: false)
    }

    @objc private func signIn(_ sender: Any?) {
        model.onSignIn()
    }

    /// The toolbar's magnifying glass and Edit › Find…: Spotlight's bar
    /// over the window (`SearchPanel.swift`). Again shuts it.
    @objc func openSearch(_ sender: Any?) {
        guard let window = view.window else { return }
        searchPanel.toggle(over: window)
    }

    /// Edit › Duplicate (⌘D): the panel's item, copied beside itself.
    @objc func duplicateItem(_ sender: Any?) {
        guard let selected = editable else { return }
        model.duplicate(workspace: selected.workspace, id: selected.id)
    }

    /// Edit › Move… (M): the move panel on the rows selected, else the
    /// panel's item (`binnable`).
    @objc func moveItems(_ sender: Any?) {
        let refs = binnable
        guard !refs.isEmpty else { return }
        model.onMove(refs, nil)
    }

    /// Edit › Star / Unstar (S): the rows selected, else the panel's
    /// item (`MainWindowModel.toggleStar`).
    @objc func starItems(_ sender: Any?) {
        model.toggleStar(binnable)
    }

    /// Edit › Copy (⌘C) when no text has the keys: the rows selected,
    /// else the panel's item, as the item clipboard (`ItemClipboard`).
    @objc func copy(_ sender: Any?) {
        model.copy(model.copyable)
    }

    /// Edit › Paste (⌘V) when no text has the keys: the pasteboard as
    /// items of the list shown, below its last selected row; on a
    /// board, in the state of the lane that has the keyboard.
    @objc func paste(_ sender: Any?) {
        model.paste(lane: BoardView.lane(of: view.window?.firstResponder))
    }

    /// Edit › Move to Bin (⌘⌫, Finder's): the rows selected, else the
    /// panel's item (`binnable`).
    @objc func moveItemToBin(_ sender: Any?) {
        let refs = binnable
        guard !refs.isEmpty else { return }
        model.bin(refs)
    }

    /// What Move to Bin and Delete take: the rows selected, else the
    /// panel's item; nothing on the Bin, whose rows are binned already.
    private var binnable: [ItemRef] {
        guard model.shown.lens != .bin else { return [] }
        let rows = model.selectedRows
        if !rows.isEmpty { return rows }
        return editable.map { [ItemRef(workspace: $0.workspace, id: $0.id)] } ?? []
    }

    /// The panel's item while it can be duplicated or binned: not one
    /// in the Bin already.
    private var editable: ItemSelection? {
        guard let current = model.current, current.item.item.binnedAt == nil else { return nil }
        return current.selection
    }

    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        switch item.action {
        case #selector(newItemAtTop(_:)):
            return model.takesNewItemAtTop
        case #selector(duplicateItem(_:)):
            return editable != nil
        case #selector(moveItems(_:)), #selector(starItems(_:)):
            let refs = binnable
            if item.action == #selector(starItems(_:)), let line = item as? NSMenuItem {
                line.title = model.unstars(refs) ? String(localized: "Unstar") : String(localized: "Star")
            }
            // Their keys carry no modifier: a key press is `rowKey`'s to
            // take (in the list pane only), so a disabled item lets it
            // through to a text field, the sidebar, anywhere else.
            if NSApp.currentEvent?.type == .keyDown { return false }
            return !refs.isEmpty
        case #selector(copy(_:)):
            return !model.copyable.isEmpty
        case #selector(paste(_:)):
            return model.canPaste
        case #selector(moveItemToBin(_:)):
            // ⌘⌫ in a text field is the field's own (delete to the
            // start of the line): a disabled item lets the key through.
            if NSApp.currentEvent?.type == .keyDown, view.window?.firstResponder is NSText { return false }
            return !binnable.isEmpty
        default:
            return super.validateUserInterfaceItem(item)
        }
    }

    /// Done's filter: a popover of checkboxes under the button. Each
    /// check applies at once, so there is nothing to confirm; a click
    /// outside (or the button again) shuts it.
    @objc private func filterDone(_ sender: Any?) {
        if let doneFilterPopover, doneFilterPopover.isShown {
            doneFilterPopover.performClose(nil)
            return
        }
        guard let item = toolbar.items.first(where: { $0.itemIdentifier == .doneFilter }) else { return }
        let popover = NSPopover()
        popover.behavior = .transient
        let host = NSHostingController(rootView: DoneFilterForm(model: model))
        host.sizingOptions = .preferredContentSize
        popover.contentViewController = host
        doneFilterPopover = popover
        popover.show(relativeTo: item)
    }

    /// The Calendar's filter: a popover under the button, as Done's.
    @objc private func filterCalendar(_ sender: Any?) {
        if let calendarFilterPopover, calendarFilterPopover.isShown {
            calendarFilterPopover.performClose(nil)
            return
        }
        guard let item = toolbar.items.first(where: { $0.itemIdentifier == .agendaFilter }) else { return }
        let popover = NSPopover()
        popover.behavior = .transient
        let host = NSHostingController(rootView: CalendarFilterForm(model: model))
        host.sizingOptions = .preferredContentSize
        popover.contentViewController = host
        calendarFilterPopover = popover
        popover.show(relativeTo: item)
    }

    /// The Inbox's filter: a popover under the button, as the
    /// Calendar's. A pick applies at once.
    @objc private func filterInbox(_ sender: Any?) {
        if let inboxFilterPopover, inboxFilterPopover.isShown {
            inboxFilterPopover.performClose(nil)
            return
        }
        guard let item = toolbar.items.first(where: { $0.itemIdentifier == .inboxFilter }) else { return }
        let popover = NSPopover()
        popover.behavior = .transient
        let host = NSHostingController(rootView: InboxFilterForm(model: model))
        host.sizingOptions = .preferredContentSize
        popover.contentViewController = host
        inboxFilterPopover = popover
        popover.show(relativeTo: item)
    }

    /// The Files page's filter: a popover under the button, as the
    /// Inbox's.
    @objc private func filterFiles(_ sender: Any?) {
        if let filesFilterPopover, filesFilterPopover.isShown {
            filesFilterPopover.performClose(nil)
            return
        }
        guard let item = toolbar.items.first(where: { $0.itemIdentifier == .filesFilter }) else { return }
        let popover = NSPopover()
        popover.behavior = .transient
        let host = NSHostingController(rootView: FilesFilterForm(model: model))
        host.sizingOptions = .preferredContentSize
        popover.contentViewController = host
        filesFilterPopover = popover
        popover.show(relativeTo: item)
    }

    /// The title on a user list: a popover under it with the list's
    /// name in a field and nothing else. The name is written when the
    /// popover shuts (Return, a click outside, the title again) unless
    /// it is blank or unchanged; Escape shuts it without writing.
    private func titleClicked(_ sender: NSView) {
        if let renamePopover, renamePopover.isShown {
            renamePopover.performClose(nil)
            return
        }
        guard let target = model.renamableList else { return }
        let popover = NSPopover()
        popover.behavior = .transient
        let draft = RenameDraft(name: target.name)
        draft.close = { [weak popover] in popover?.performClose(nil) }
        draft.commit = { [model] name in
            model.renameList(workspace: target.workspace, list: target.list, name: name)
        }
        popover.delegate = draft
        let host = NSHostingController(rootView: RenameListForm(draft: draft))
        host.sizingOptions = .preferredContentSize
        popover.contentViewController = host
        renamePopover = popover
        popover.show(relativeTo: sender.bounds, of: sender, preferredEdge: sender.isFlipped ? .maxY : .minY)
    }

    @objc func newItemAtTop(_ sender: Any?) {
        model.newItemAtTop()
    }

    /// Escape, when nothing nearer wants it, empties the panel: the
    /// selection, or a capture, is let go.
    override func cancelOperation(_ sender: Any?) {
        if model.panelOpen {
            model.closeItem()
        } else if model.currentFile != nil {
            model.selectFile(nil)
        }
    }

}

/// The inspector pane: the selected item's page; without one, how
/// many rows are selected when there are several, and otherwise empty.
struct ItemPanelPane: View {
    let model: MainWindowModel
    @AppStorage(ThemePreference.defaultsKey) private var theme = ThemePreference.initial

    var body: some View {
        Group {
            // The page shown, which on a new selection is the old one
            // until the new one is read: its fields, and its writes,
            // are for the item it shows, in that item's workspace.
            // One `ItemPanel` for an item and for a capture, so the
            // item a capture becomes takes over its views as they are.
            let capture = model.capture
            let shown = model.selected != nil ? model.detailOf : nil
            let workspace = capture.map(\.workspace) ?? shown?.workspace
            if capture == nil, let file = model.currentFile {
                // The Files page's selection: the file's own page.
                FilePanel(
                    entry: file,
                    workspaceName: model.sharedWorkspaceName(file.docId),
                    failure: model.fileFailures[file.file.id],
                    rename: model.fileRenameOf == file.file.id,
                    renameTaken: { model.fileRenameTaken() },
                    preview: { model.filePreview(file, done: $0) },
                    save: { model.saveFile(file) },
                    commitName: { model.renameFile(file, stem: $0) },
                    askRename: { model.askFileRename(file.file.id) },
                    delete: { model.deleteFile(file, on: NSApp.keyWindow) },
                    openItem: { model.openItem($0, of: file) })
                    .id(file.file.id)
            } else if let identity = model.panelIdentity, capture != nil || shown != nil {
                ItemPanel(
                    item: capture.map(model.captureInfo) ?? model.detail, identity: identity,
                    isNew: capture != nil,
                    focusTitle: capture?.focusTitle ?? false,
                    editTitle: capture == nil && model.titleEditOf != nil
                        && model.titleEditOf == model.detail?.item.id,
                    titleEditTaken: { model.titleEditTaken() },
                    titleReturned: capture == nil ? { model.focusContent() } : nil,
                    // Not on a capture, which is not an item yet:
                    // nothing to tick, star or bin.
                    actions: capture == nil
                        ? model.detail.map { AnyView(ItemActionBar(model: model, item: $0)) } : nil,
                    workspaceName: model.sharedWorkspaceName(workspace),
                    lists: model.moveLists(workspace: workspace),
                    otherLists: model.otherMoveLists(workspace: workspace),
                    retitle: { item, text in
                        if capture != nil { return model.captureTitled(text) }
                        model.setText(workspace: workspace, item: item, text: text)
                    },
                    move: { item, list in
                        if capture != nil { return model.editCapture { $0.list = list } }
                        model.moveItem(workspace: workspace, id: item.item.id, list: list)
                    },
                    moveAcross: { item, target, list in
                        if capture != nil {
                            return model.editCapture {
                                $0.workspace = target
                                $0.list = list
                            }
                        }
                        model.moveItemAcross(
                            from: workspace, id: item.item.id, to: target, list: list, on: NSApp.keyWindow)
                    },
                    knownPlaces: { model.knownPlaces(matching: $0, completion: $1) },
                    setPlace: { item, place, exact in
                        if capture != nil {
                            return model.editCapture {
                                $0.place = place
                                $0.placeExact = exact
                            }
                        }
                        model.setPlace(workspace: workspace, id: item.item.id, place: place, exact: exact)
                    },
                    setWhen: { item, when, duration in
                        if capture != nil {
                            return model.editCapture {
                                $0.setWhen(when)
                                switch duration {
                                case .keep: break
                                case .clear: $0.duration = nil
                                case .minutes(let minutes): $0.duration = Int(minutes)
                                }
                            }
                        }
                        model.setWhen(workspace: workspace, id: item.item.id, when: when, duration: duration)
                    },
                    setWhenZone: { item, zone in
                        if capture != nil { return model.editCapture { $0.setZone(zone) } }
                        model.setWhenZone(workspace: workspace, id: item.item.id, zone: zone)
                    },
                    setEvent: { item, event in
                        if capture != nil { return model.editCapture { $0.event = event } }
                        model.setEvent(workspace: workspace, id: item.item.id, event: event)
                    },
                    // A capture is an item by the time it is an event.
                    setRepeat: { item, rule in
                        if capture != nil { return }
                        model.setRepeat(workspace: workspace, id: item.item.id, rule: rule)
                    },
                    setPlaceAlert: capture != nil
                        ? nil
                        : { item, on in
                            model.setPlaceAlert(workspace: workspace, id: item.item.id, on: on)
                        },
                    // Assigned once it is an item.
                    assignment: capture == nil ? model.assignment(workspace: workspace) : nil,
                    setAssignee: { model.setAssignee(workspace: workspace, id: $0.item.id, assignee: $1) },
                    setDuration: { item, minutes in
                        if capture != nil { return model.editCapture { $0.duration = minutes } }
                        model.setDuration(workspace: workspace, id: item.item.id, minutes: minutes)
                    },
                    canAttach: model.accountId?.isEmpty == false,
                    attachFile: {
                        model.attachFile(workspace: workspace, url: $1, image: $2, done: $3)
                    },
                    attachFailed: { model.attachFailed($0) },
                    findFile: { model.findFile(workspace: workspace, id: $0, done: $1) },
                    openFile: { model.openFile(workspace: workspace, file: $0, done: $1) },
                    removeFile: { model.removeFile(workspace: workspace, fileId: $0.id) },
                    fetchImage: { model.fetchImage(workspace: workspace, file: $0, done: $1) },
                    editNotes: {
                        if let capture {
                            return model.editCaptureNotes(capture, write: $1, blocking: $2, done: $3)
                        }
                        model.editNotes(workspace: workspace, id: $0.item.id, write: $1, blocking: $2, done: $3)
                    })
            } else {
                // A scroll view with nothing in it, as the page is one:
                // the bar over a pane takes its ground from the scroll
                // view under it, and without one draws its own, a
                // different colour from the page's.
                ScrollView {}
                    .overlay {
                        if model.selectedCount > 1 {
                            Text("\(model.selectedCount) items selected")
                                .foregroundStyle(.textSecondary)
                        }
                    }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .foregroundStyle(.textPrimary)
        .background(PaneGround(theme: theme))
    }
}

/// The item's controls, the first row of its page and scrolling with
/// it (they were toolbar items over the panel until 2026-12-08), with
/// no fill of their own: the
/// checkbox, which ticks and reopens, and the workflow state, a menu
/// of the states, as the iOS item page's status control, the two in
/// one box that fills under the pointer so they read as a single
/// status control (the web's `.task-dialog-status`); at the far
/// edge the star, a faint circle under the pointer as the sidebar's
/// heading controls. Duplicate and Move to Bin are in the Edit menu
/// and the rows' right-click menu. Each write is for the panel's item while it
/// is the selected one (`MainWindowModel.current`).
struct ItemActionBar: View {
    let model: MainWindowModel
    let item: ItemInfo

    private var binned: Bool { item.item.binnedAt != nil }
    @State private var statusHovered = false
    @State private var checkHovered = false

    var body: some View {
        HStack(spacing: 8) {
            // A binned item just says so: the bin masks its state.
            if binned {
                Text("Binned").foregroundStyle(.textSecondary)
            } else {
                // The fields' hover fill (`PanelBoxModifier`), outset
                // so the box and the label stay where they were.
                let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
                // 5.5 pt from box to label: the box's 20 pt target
                // stands 3 pt out from what is drawn.
                HStack(spacing: 2.5) { status }
                    .padding(.leading, 4)
                    .padding(.trailing, 6)
                    .padding(.vertical, 2)
                    .background(Color.paneShade.opacity(statusHovered ? 1 : 0), in: shape)
                    .contentShape(shape)
                    .onHover { statusHovered = $0 }
                    .padding(.leading, -4)
                    .padding(.trailing, -6)
                    .padding(.vertical, -2)
            }
            Spacer(minLength: 8)
            star
        }
    }

    @ViewBuilder private var status: some View {
        let closed = item.item.state.isClosed
        let hint = closed ? String(localized: "Mark as not done") : String(localized: "Mark as done")
        Button {
            guard let selected = model.current?.selection else { return }
            model.setDone(workspace: selected.workspace, id: selected.id, done: !closed)
        } label: {
            Image(
                nsImage: ItemCheckArt.image(
                    item.item.state, hovered: checkHovered, accessibilityDescription: hint)
            )
            .frame(width: 20, height: 20)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { checkHovered = $0 }
        .help(hint)
        // The states, the current one ticked; a pick moves the item
        // there in one write.
        let picked = item.item.state
        let states = ItemPanel.taskStates
        Menu {
            ForEach(states.indices, id: \.self) { index in
                let state = states[index]
                Toggle(
                    ItemPanel.statusLabel(state),
                    isOn: Binding(
                        get: { state == picked },
                        set: { _ in
                            guard state != picked, let selected = model.current?.selection else { return }
                            model.setState(workspace: selected.workspace, id: selected.id, state: state)
                        }))
            }
        } label: {
            Text(verbatim: ItemPanel.statusLabel(item))
        }
        // A plain button's menu draws the label as given.
        .menuStyle(.button)
        .buttonStyle(.plain)
        .fixedSize()
        .help(Text("Status"))
    }

    private var star: some View {
        let hint = item.starred ? String(localized: "Remove star") : String(localized: "Star")
        return Button {
            guard let (selected, item) = model.current else { return }
            model.setStarred(workspace: selected.workspace, id: selected.id, starred: !item.starred)
        } label: {
            StarGlyph(starred: item.starred, size: 14)
                .frame(width: 20, height: 20)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .hoverCircle()
        .help(hint)
        .accessibilityLabel(hint)
        // Only an Open, unbinned item can be starred (spec/focus.md).
        .disabled(binned || item.closedAt != nil)
    }
}

/// The window's split view, for its dividers' colour: the line
/// between two panes is `border` in dark and `border_subtle` in light,
/// where `border` read stark beside the sidebar.
///
/// Under Glass it is that theme's one line (`PaneColor.glassDivider`),
/// and to look as it does inside a pane it has to lie on the same
/// ground: what a split view draws in a divider sits on the window's
/// opaque backing, where the same tint comes out another colour than
/// on the panes' see-through material. So each divider is covered
/// there by a `GlassDividerView`, a strip of that material with the
/// line on it. The divider keeps its width and is dragged as ever.
private final class PaneSplitView: NSSplitView {
    var theme = ThemePreference.initial {
        didSet {
            guard theme != oldValue else { return }
            needsDisplay = true
            needsLayout = true
        }
    }

    private var lines: [GlassDividerView] = []

    override var dividerColor: NSColor {
        effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? .border : .borderSubtle
    }

    override func drawDivider(in rect: NSRect) {
        if theme != .glass { super.drawDivider(in: rect) }
    }

    override func layout() {
        super.layout()
        let panes = arrangedSubviews
        let wanted = theme == .glass ? max(0, panes.count - 1) : 0
        while lines.count > wanted { lines.removeLast().removeFromSuperview() }
        while lines.count < wanted {
            let line = GlassDividerView()
            addSubview(line)
            lines.append(line)
        }
        for (index, line) in lines.enumerated() {
            let from = panes[index].frame.maxX, to = panes[index + 1].frame.minX
            let frame = NSRect(x: from, y: 0, width: max(0, to - from), height: bounds.height)
            if line.frame != frame { line.frame = frame }
        }
    }
}

/// A divider under Glass: the panes' material (`PaneGround`), with
/// the theme's line over it. Not a pane, and not there to the pointer:
/// a press on it is the split view's, on its divider.
private final class GlassDividerView: NSVisualEffectView {
    /// The panes' wash, then the line on it, as inside a pane.
    private final class Line: NSView {
        override func draw(_ dirtyRect: NSRect) {
            PaneColor.glassWash.setFill()
            bounds.fill(using: .sourceOver)
            PaneColor.glassDivider.setFill()
            bounds.fill(using: .sourceOver)
        }
    }

    init() {
        super.init(frame: .zero)
        material = .sidebar
        blendingMode = .behindWindow
        state = .followsWindowActiveState
        let line = Line(frame: bounds)
        line.autoresizingMask = [.width, .height]
        addSubview(line)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// The rename popover's state, and its delegate: whatever is in the
/// field when it shuts is written, unless Escape discarded it. The
/// model drops a blank or unchanged name.
private final class RenameDraft: NSObject, ObservableObject, NSPopoverDelegate {
    @Published var name: String
    var discarded = false
    var close: () -> Void = {}
    var commit: (String) -> Void = { _ in }

    init(name: String) { self.name = name }

    func popoverDidClose(_ notification: Notification) {
        if !discarded { commit(name) }
    }
}

/// The title's rename popover: the list's name in a field, labelled.
private struct RenameListForm: View {
    @ObservedObject var draft: RenameDraft
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 8) {
            Text("Name")
            TextField("Name", text: $draft.name)
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .frame(width: 240)
                .focused($focused)
                .onSubmit { draft.close() }
                .onExitCommand {
                    draft.discarded = true
                    draft.close()
                }
        }
        .padding(10)
        .onAppear { focused = true }
    }
}

/// The bar's title: the list's name, inset from the sidebar's edge,
/// in the label colour, with no icon before it (the sidebar row
/// carries that, as on the web), with a down caret beside it while the pointer
/// is over a renamable one: the caret a document window's title shows
/// (an `NSDocument` gets that for free; a list is not a document, so
/// this draws its own). The caret's room is always kept, so the title
/// does not shift when it appears.
final class ToolbarTitleView: NSView {
    var title = "" {
        didSet { if label.stringValue != title { label.stringValue = title } }
    }
    /// Shown muted after the name; none for zero.
    var count = 0 {
        didSet {
            let text = count > 0 ? String(count) : ""
            if countLabel.stringValue != text { countLabel.stringValue = text }
            countLabel.isHidden = count == 0
        }
    }
    /// Whether a click renames: the caret, tooltip and click follow it.
    var renamable = false {
        didSet {
            toolTip = renamable ? String(localized: "Rename List") : nil
            setAccessibilityRole(renamable ? .button : .staticText)
            syncCaret()
        }
    }
    var onClick: () -> Void = {}

    private let label = NSTextField(labelWithString: "")
    private let countLabel = NSTextField(labelWithString: "")
    private let caret = NSImageView()
    private var hovering = false {
        didSet { syncCaret() }
    }
    /// From the sidebar's separator to the title.
    static let inset: CGFloat = 10

    init() {
        super.init(frame: .zero)
        label.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .medium)
        label.textColor = .textPrimary
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        countLabel.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        countLabel.textColor = .textSecondary
        countLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        countLabel.isHidden = true
        caret.image = NSImage(systemSymbolName: "chevron.down", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 10, weight: .semibold))
        caret.contentTintColor = .textSecondary
        caret.isHidden = true
        for view in [label, countLabel, caret] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Self.inset),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            countLabel.leadingAnchor.constraint(equalTo: label.trailingAnchor, constant: 6),
            countLabel.firstBaselineAnchor.constraint(equalTo: label.firstBaselineAnchor),
            caret.leadingAnchor.constraint(equalTo: countLabel.trailingAnchor, constant: 4),
            caret.centerYAnchor.constraint(equalTo: label.centerYAnchor, constant: 1),
            caret.trailingAnchor.constraint(equalTo: trailingAnchor),
            heightAnchor.constraint(greaterThanOrEqualTo: label.heightAnchor),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func accessibilityLabel() -> String? { count > 0 ? "\(title), \(count)" : title }

    override func accessibilityPerformPress() -> Bool {
        guard renamable else { return false }
        onClick()
        return true
    }

    private func syncCaret() {
        caret.isHidden = !(renamable && hovering)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(
            rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self))
    }

    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }

    /// A click on an inactive window renames at once, as a toolbar
    /// button would.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        guard renamable else { return super.mouseDown(with: event) }
        onClick()
    }
}

/// A filter button's image: the funnel glyph, and while checks are in
/// effect their count beside it, the web's trigger
/// (`.done-filter-trigger-count`). One template image, so the toolbar
/// tints it and gives the item its own glass as for any other glyph.
enum FilterArt {
    private static let filter = "line.3.horizontal.decrease"

    /// `symbol`: another glyph with a count beside it (a board's hidden
    /// lanes).
    static func image(count: Int, label: String, symbol: String = filter) -> NSImage? {
        let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .regular)
        guard let glyph = NSImage(systemSymbolName: symbol, accessibilityDescription: label)?
            .withSymbolConfiguration(config)
        else { return nil }
        guard count > 0 else { return glyph }
        let text = NSAttributedString(string: "\(count)", attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium),
            .foregroundColor: NSColor.black,
        ])
        let gap: CGFloat = 4
        let textSize = text.size()
        let height = max(glyph.size.height, ceil(textSize.height))
        let size = NSSize(width: ceil(glyph.size.width + gap + textSize.width), height: height)
        let image = NSImage(size: size, flipped: false) { _ in
            glyph.draw(in: NSRect(
                x: 0, y: (height - glyph.size.height) / 2,
                width: glyph.size.width, height: glyph.size.height))
            text.draw(at: NSPoint(x: glyph.size.width + gap, y: (height - textSize.height) / 2))
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = label
        return image
    }
}
