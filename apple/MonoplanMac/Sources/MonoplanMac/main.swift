// The menubar app's entry point. Top-level code rather than `@main` so the
// activation policy is set before the run loop starts: `.accessory` gives a
// status item with no Dock icon or menu bar of its own, which is what a
// tray-only process should be. Opening the window (`MainWindow.swift`)
// switches to `.regular`, with a Dock icon and the main menu, and
// closing it switches back.
//
// The tray holds no doc. It follows its own in-process engine through
// the typed calls (spec/swift-bindings-plan.md; never the socket) and
// reads the agenda and Starred again when the engine says something
// changed, once a minute (the relative times move), and when the menu
// opens. "Open Monoplan" and the item rows open the window. The same
// read keeps this Mac's reminders scheduled (spec/reminders.md), and a
// click on one opens the window on its item as a row does.

import AppKit
import MonoplanCore
import MonoplanMacKit
import Network

/// `MONOPLAN_MAC_DEBUG=1` logs every menu rebuild (connection state,
/// rows, fetch error) so the tray can be checked from a terminal.
let debug = ProcessInfo.processInfo.environment["MONOPLAN_MAC_DEBUG"] == "1"

final class TrayController: NSObject, NSMenuDelegate {
    private let statusItem: NSStatusItem
    private let menu = NSMenu()
    private let location: ProfileLocation
    private let engineController: EngineController
    private var settingsWindow: SettingsWindowController?
    private var onboardingWindow: OnboardingWindowController?
    /// Edit › Undo / Redo: the editing text's, else the engine's.
    private(set) lazy var editUndo = EditUndo(engine: engineController)
    /// The window: one per process, made on first open.
    private lazy var mainWindow = MainWindowController(
        engine: engineController,
        signedIn: { [location] in location.hasAccount },
        onSignIn: { [weak self] in self?.signIn() },
        onVisibility: { visible in NSApp.setActivationPolicy(visible ? .regular : .accessory) })
    /// Whether the last engine state was running, to tell an engine
    /// coming (back) up from a sync report.
    private var hadEngine = false
    private var lines: [MenuLine] = []
    /// Today's agenda as last read: what the menu bar's event is
    /// picked from, again at each of its boundaries without a read.
    private var today: [AgendaGroup] = []
    private var eventTimer: Timer?
    private var inbox: [MenuLine] = []
    /// Inbox rows past the ones the menu shows.
    private var inboxMore = 0
    private var fetchError: String?
    private var refreshQueued = false
    /// This Mac's reminders: notifications for the items with a time
    /// ahead, by Settings › General's two pickers.
    private let reminders = ReminderScheduler.shared
    private var minuteTimer: Timer?
    /// The network as the system sees it. The engine's own liveness ping
    /// takes up to a minute to notice a dead socket after a Wi-Fi
    /// change or a wake; a path change or a wake tells it to reconnect
    /// now instead (`Request::Reconnect`).
    private var pathMonitor: NWPathMonitor?
    private var lastPath: NWPath?
    private var reconnectQueued = false
    /// The bar the quick entry shortcut opens over any app.
    private var quickEntry: QuickEntryController?

    override init() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        location = ProfileLocation.resolve()
        engineController = EngineController(location: location)
        super.init()

        if let button = statusItem.button {
            button.image = Self.moonIcon()
            button.toolTip = "Monoplan"
        }
        menu.delegate = self
        statusItem.menu = menu
        rebuildMenu()

        reminders.startText = { time, tomorrow in
            tomorrow ? String(localized: "Tomorrow at \(time)") : String(localized: "Today at \(time)")
        }
        reminders.untitledText = ItemTitle.untitled
        reminders.onOpen = { [weak self] tap in
            self?.mainWindow.show(
                list: tap.listId, workspace: tap.docId, item: tap.itemId,
                onCalendar: tap.listId == MainWindowModel.inbox)
        }

        engineController.onState = { [weak self] state in
            guard let self else { return }
            if case .connected = state {
                // An engine after none: its rows. A sync report alone
                // only moves the offline notice.
                if self.hadEngine { self.rebuildMenu() } else { self.refresh() }
                self.hadEngine = true
            } else {
                self.hadEngine = false
                self.rebuildMenu()
            }
            self.mainWindow.engineStateChanged(state)
            self.settingsWindow?.refresh()
        }
        engineController.onChanged = { [weak self] in
            self?.scheduleRefresh()
            self?.mainWindow.docChanged()
            self?.settingsWindow?.refresh()
        }
        engineController.onPresence = { [weak self] in self?.mainWindow.presenceChanged($0) }
        engineController.start()
        quickEntry = QuickEntryController(engine: engineController)

        // Settings › General "Open window at launch". The window shows
        // the engine's state itself, so it need not wait for the start.
        if LaunchPreference.openWindow() { mainWindow.show() }

        minuteTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            self?.refresh()
        }
        minuteTimer?.tolerance = 5

        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            DispatchQueue.main.async { self?.pathChanged(path) }
        }
        monitor.start(queue: DispatchQueue(label: "app.monoplan.mac.path"))
        pathMonitor = monitor
        // Settings › General "Show the current event in the menu bar".
        NotificationCenter.default.addObserver(
            self, selector: #selector(updateStatusTitle), name: UserDefaults.didChangeNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(didWake), name: NSWorkspace.didWakeNotification, object: nil)
    }

    // MARK: Network

    /// The first callback describes the path as it is; only a change
    /// after that is news. A change is any difference (status, the
    /// interfaces in use), since a healthy-looking socket over a gone
    /// interface is exactly the case the ping is slow to catch.
    private func pathChanged(_ path: NWPath) {
        defer { lastPath = path }
        guard let previous = lastPath, previous != path else { return }
        scheduleReconnect()
    }

    @objc private func didWake() {
        scheduleReconnect()
    }

    /// Coalesce the burst a wake produces (several path updates and the
    /// wake itself) into one reconnect. Nothing to do without an engine.
    private func scheduleReconnect() {
        if reconnectQueued { return }
        reconnectQueued = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self else { return }
            self.reconnectQueued = false
            self.engineController.calls?.run({ try $0.reconnect() }) { _ in }
        }
    }

    // MARK: Data

    /// Coalesce a burst of `Changed` events into one fetch.
    private func scheduleRefresh() {
        if refreshQueued { return }
        refreshQueued = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            self?.refreshQueued = false
            self?.refresh()
        }
    }

    private func refresh() {
        guard let calls = engineController.calls else { return }
        calls.run({ engine in
            // Today is the headline; a failed Inbox read just leaves
            // the section out rather than replacing it. A failed
            // reminders read leaves what is scheduled as it is. The
            // Inbox is the window's: its workspace filter.
            (
                try engine.agenda(days: 0, pastDays: 0),
                (try? engine.inbox(filter: InboxFilterStore.load())) ?? [],
                try? engine.reminders()
            )
        }) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success((let groups, let inbox, let reminders)):
                self.lines = TodayMenu.lines(from: groups, now: Date())
                self.today = groups
                self.inbox = InboxMenu.lines(from: inbox)
                self.inboxMore = inbox.count - self.inbox.count
                self.fetchError = nil
                if let reminders {
                    self.reminders.update(reminders.map {
                        ReminderSource(
                            docId: $0.docId, itemId: $0.id, listId: $0.listId, title: $0.text,
                            when: $0.when)
                    })
                }
            case .failure(EngineError.Stopped):
                // An engine that has just stopped: the state line says
                // so and the next engine's refresh fills the rows.
                break
            case .failure(let error):
                self.fetchError = engineErrorMessage(error)
            }
            self.rebuildMenu()
        }
    }

    /// The menu bar's event, its pill in the moon's place (`NowEvent`): set from the
    /// last read, and again by a timer at the moment it next changes,
    /// so an event shows as it starts rather than at the next minute's
    /// read. Nothing without an engine, or with the setting off.
    @objc private func updateStatusTitle() {
        eventTimer?.invalidate()
        eventTimer = nil
        var title = ""
        if NowEvent.isOn(), case .connected = engineController.state, fetchError == nil {
            let now = Date()
            let shown = NowEvent.shown(from: today, now: now)
            title = shown.title
            if let next = shown.next {
                // A touch late rather than early: the boundary has passed.
                let timer = Timer(
                    fire: next.addingTimeInterval(0.5), interval: 0, repeats: false
                ) { [weak self] _ in self?.updateStatusTitle() }
                RunLoop.main.add(timer, forMode: .common)
                eventTimer = timer
            }
        }
        guard let button = statusItem.button, button.title != title else { return }
        button.title = title
        // An event takes the moon's place: its pill leads the title.
        button.image = title.isEmpty ? Self.moonIcon() : Self.statusPill()
        button.imagePosition = title.isEmpty ? .imageOnly : .imageLeading
        statusItem.length = title.isEmpty ? NSStatusItem.squareLength : NSStatusItem.variableLength
    }

    // MARK: Menu

    func menuWillOpen(_ menu: NSMenu) {
        // Relative times ("in 12m") should be right when looked at.
        refresh()
    }

    private func rebuildMenu() {
        if debug {
            NSLog("MonoplanMac: state=%@ lines=%@ inbox=%@ error=%@",
                  String(describing: engineController.state),
                  lines.map { "\($0.title)\($0.note.map { " [\($0)]" } ?? "")" }.joined(separator: " | "),
                  inbox.map(\.title).joined(separator: " | "),
                  fetchError ?? "-")
        }
        updateStatusTitle()
        menu.removeAllItems()

        let todayHeader = String(localized: "Today · \(Self.headerFormatter.string(from: Date()))")

        switch engineController.state {
        case .connecting(let reason):
            addDisabled(todayHeader)
            addDisabled(String(localized: "Not running · \(reason)"))
        case .connected:
            let noteTab = Self.noteTabLocation(for: lines + inbox)
            // Overdue is its own section above Today, there only while
            // something is overdue.
            let overdue = fetchError == nil ? lines.filter(\.overdue) : []
            let today = lines.filter { !$0.overdue }
            if !overdue.isEmpty {
                addDisabled(String(localized: "Overdue"))
                for line in overdue { menu.addItem(rowItem(line, noteTab: noteTab)) }
                menu.addItem(.separator())
            }
            addDisabled(todayHeader)
            if let fetchError {
                addDisabled(fetchError)
            } else if today.isEmpty {
                addDisabled(String(localized: "Nothing today"))
            } else {
                for line in today { menu.addItem(rowItem(line, noteTab: noteTab)) }
            }
            // The Inbox is there only while something is in it.
            if !inbox.isEmpty {
                menu.addItem(.separator())
                addDisabled(String(localized: "Inbox"))
                for line in inbox { menu.addItem(rowItem(line, noteTab: noteTab)) }
                if inboxMore > 0 {
                    addAction(String(localized: "\(inboxMore) more…"), #selector(openInbox))
                }
            }
        }

        if case .connected(let sync) = engineController.state, let notice = sync.offlineNotice() {
            menu.addItem(.separator())
            addDisabled(notice)
        }

        menu.addItem(.separator())
        // No key equivalents and no images: a status menu is not where
        // shortcuts live, and a key equivalent anywhere (even the
        // customary ⌘, on Settings) makes AppKit reserve a trailing
        // column on every row, which shows as dead space after the
        // right-aligned notes. An image would likewise open an icon
        // column that the other rows do not use.
        // No account item here: signing in and out are the app menu's
        // and Settings'.
        addAction(String(localized: "Quick Entry"), #selector(openQuickEntry))
        addAction(String(localized: "Settings…"), #selector(openSettings))
        addAction(String(localized: "Open Monoplan"), #selector(openWindow))
        menu.addItem(.separator())
        addAction(String(localized: "Quit Monoplan"), #selector(quit))
    }

    /// A plain command row. From macOS 27 AppKit supplies its own
    /// symbol for recognisable items (a gear beside "Settings…") even
    /// when none is set, so the item opts out explicitly.
    private func addAction(_ title: String, _ action: Selector) {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        if #available(macOS 27, *) {
            item.preferredImageVisibility = .hidden
        }
        menu.addItem(item)
    }

    private func addDisabled(_ title: String) {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        menu.addItem(item)
    }

    private static let titleFont = NSFont.menuFont(ofSize: 0)
    private static let noteFont = NSFont.menuFont(ofSize: NSFont.smallSystemFontSize)
    /// Gap between the longest title and the start of the note column.
    private static let noteGap: CGFloat = 20

    private static func displayTitle(_ line: MenuLine) -> String {
        line.done ? "✓ \(line.title)" : line.title
    }

    /// One right-aligned tab stop shared by every row: the widest title
    /// (with its pill or box), a gap and the widest note. Notes then end on a
    /// common right edge across the sections, and the menu is exactly as
    /// wide as its widest title-plus-note, no wider.
    private static func noteTabLocation(for lines: [MenuLine]) -> CGFloat {
        let titles = lines.map {
            NSAttributedString(string: displayTitle($0), attributes: [.font: titleFont]).size().width
                + ($0.event ? leadWidth : boxLeadWidth)
        }
        let notes = lines.compactMap { $0.note }.map { NSAttributedString(string: $0, attributes: [.font: noteFont]).size().width }
        return ceil((titles.max() ?? 0) + noteGap + (notes.max() ?? 0))
    }

    /// The event pill's width and the gap after it. An event's row
    /// has it; a task's leads with the box instead.
    private static let pillWidth: CGFloat = 3
    private static let leadWidth: CGFloat = pillWidth + 6

    /// What an event's row leads with: the event pill (the short upright
    /// bar of the Calendar's `EventPill`, grey, about as tall as the
    /// capitals). An attachment
    /// in the title rather than `NSMenuItem.image`, which would open an
    /// icon column on every row of the menu.
    private static func eventPill() -> NSAttributedString {
        let height = ceil(titleFont.capHeight) + 2
        let size = NSSize(width: leadWidth, height: height)
        let attachment = NSTextAttachment()
        attachment.image = NSImage(size: size, flipped: false) { _ in
            let bar = NSRect(x: 0, y: 0, width: pillWidth, height: height)
            NSColor.tertiaryLabelColor.setFill()
            NSBezierPath(roundedRect: bar, xRadius: pillWidth / 2, yRadius: pillWidth / 2).fill()
            return true
        }
        // Centred on the capitals: the baseline is y = 0.
        attachment.bounds = NSRect(
            x: 0, y: (titleFont.capHeight - height) / 2, width: size.width, height: size.height)
        return NSAttributedString(attachment: attachment)
    }

    /// The event pill for the menu bar, shown instead of the moon while
    /// an event is: the same upright bar as a menu row's, as a template
    /// image so the bar colours it like the title beside it.
    private static func statusPill() -> NSImage {
        let height = ceil(NSFont.menuBarFont(ofSize: 0).capHeight) + 2
        // Wider than the bar: the rest is added room before the title.
        let size = NSSize(width: pillWidth + 3, height: height)
        let image = NSImage(size: size, flipped: false) { _ in
            let bar = NSRect(x: 0, y: 0, width: pillWidth, height: height)
            NSColor.black.setFill()
            NSBezierPath(roundedRect: bar, xRadius: pillWidth / 2, yRadius: pillWidth / 2).fill()
            return true
        }
        image.isTemplate = true
        return image
    }

    /// The task box's side and the gap after it.
    private static let boxSide: CGFloat = ceil(titleFont.capHeight) + 1
    private static let boxLeadWidth: CGFloat = boxSide + 6

    /// What a task's row leads with: a small outlined squircle,
    /// the checkbox of its row in the window (`CheckMetrics.radius`). It marks the row as a task
    /// and is not a control: the click still opens the item.
    private static func taskBox() -> NSAttributedString {
        let side = boxSide
        let attachment = NSTextAttachment()
        attachment.image = NSImage(size: NSSize(width: boxLeadWidth, height: side), flipped: false) { _ in
            let box = NSRect(x: 0.5, y: 0.5, width: side - 1, height: side - 1)
            // The ring's centre line, half its width inside the box.
            let path = NSBezierPath(
                cgPath: Squircle.path(in: box, radius: side * CheckMetrics.radius - 0.5))
            path.lineWidth = 1
            NSColor.secondaryLabelColor.setStroke()
            path.stroke()
            return true
        }
        // Centred on the capitals: the baseline is y = 0.
        attachment.bounds = NSRect(
            x: 0, y: (titleFont.capHeight - side) / 2, width: boxLeadWidth, height: side)
        return NSAttributedString(attachment: attachment)
    }

    /// A click opens the window on the item: in Upcoming for an Overdue or
    /// Today row, in the Inbox for an Inbox row (`openItem`).
    private func rowItem(_ line: MenuLine, noteTab: CGFloat) -> NSMenuItem {
        let item = NSMenuItem(title: "", action: #selector(openItem(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = RowTarget(
            itemId: line.id, listId: line.listId, docId: line.docId, onCalendar: line.onCalendar)
        var titleAttributes: [NSAttributedString.Key: Any] = [.font: Self.titleFont]
        if line.done { titleAttributes[.foregroundColor] = NSColor.secondaryLabelColor }
        let title = NSMutableAttributedString()
        title.append(line.event ? Self.eventPill() : Self.taskBox())
        title.append(NSAttributedString(string: Self.displayTitle(line), attributes: titleAttributes))
        if let note = line.note {
            title.append(NSAttributedString(
                string: "\t\(note)",
                attributes: [
                    .foregroundColor: NSColor.secondaryLabelColor,
                    .font: Self.noteFont,
                ]
            ))
            let paragraph = NSMutableParagraphStyle()
            paragraph.tabStops = [NSTextTab(textAlignment: .right, location: noteTab, options: [:])]
            paragraph.lineBreakMode = .byClipping
            title.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: title.length))
        }
        item.attributedTitle = title
        return item
    }

    /// The Monoplan moon as a menu bar glyph: a disc with a crescent
    /// shade on the bottom-right. Drawn, not shipped as a PNG, so it is
    /// resolution-independent and the shade is two numbers to tune.
    ///
    /// It is a *template* image: the menu bar ignores colour and reads
    /// only alpha, painting the shape in its own ink (black on a light
    /// bar, white on a dark one, dimmed when inactive). So the disc is
    /// full alpha and the crescent is partial alpha; the app icon's blue
    /// tile and cream fill cannot survive here, and on a light bar the
    /// crescent reads as a highlight rather than a shadow, which is the
    /// price of one-ink glyphs.
    static func moonIcon() -> NSImage {
        let side: CGFloat = 18
        let radius: CGFloat = 7.5
        /// How far the shading circle is pushed up-left, as a fraction
        /// of the radius: the crescent's thickness at the bottom-right.
        let shadeOffset: CGFloat = 0.16
        /// The crescent's ink, as a fraction of the disc's.
        let shadeAlpha: CGFloat = 0.45

        let image = NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
            let centre = NSPoint(x: rect.midX, y: rect.midY)
            let disc = NSBezierPath(ovalIn: NSRect(
                x: centre.x - radius, y: centre.y - radius, width: 2 * radius, height: 2 * radius))
            NSColor.black.setFill()
            disc.fill()

            // Inside the disc, replace (not blend) the region outside the
            // up-left-shifted circle with lighter ink: that is the crescent.
            disc.addClip()
            let shift = radius * shadeOffset
            let lit = NSBezierPath(ovalIn: NSRect(
                x: centre.x - radius - shift, y: centre.y - radius + shift,
                width: 2 * radius, height: 2 * radius))
            let crescent = NSBezierPath(rect: rect)
            crescent.append(lit)
            crescent.windingRule = .evenOdd
            crescent.addClip()
            NSColor(white: 0, alpha: shadeAlpha).setFill()
            NSGraphicsContext.current?.compositingOperation = .copy
            rect.fill()
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "Monoplan"
        return image
    }

    private static let headerFormatter: DateFormatter = {
        let f = DateFormatter()
        f.setLocalizedDateFormatFromTemplate("EEE d MMM")
        return f
    }()

    // MARK: Actions

    /// The window; also the Dock icon's reopen.
    @objc func openWindow() {
        mainWindow.show()
    }

    /// The quick entry's bar, from the File menu or the status menu.
    /// Shown, never toggled: a click on its name asks for it.
    @objc func openQuickEntry() {
        quickEntry?.show()
    }

    /// File › New Workspace…: the name is asked for on the window
    /// and the engine creates and opens the doc (`Engine.createWorkspace`).
    /// Needs a running engine with an account (one workspace per
    /// accountless install, `spec/auth.md`), which `validateMenuItem`
    /// checks.
    @objc func newWorkspace(_ sender: Any?) {
        mainWindow.show()
        mainWindow.promptNewWorkspace()
    }

    /// New Workspace… needs an engine that is serving a signed-in
    /// profile; every other item of ours is always available.
    @objc func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(newWorkspace(_:)):
            guard location.hasAccount, case .connected = engineController.state else { return false }
            return true
        default: return true
        }
    }

    /// One window controller for the process; reopening brings the
    /// same window forward rather than stacking a second.
    @objc func openSettings() {
        settings().show()
    }

    @objc private func signIn() {
        onboarding().show()
    }

    /// The account window: one for the process, as with Settings.
    private func onboarding() -> OnboardingWindowController {
        if let onboardingWindow { return onboardingWindow }
        let w = OnboardingWindowController(
            location: location,
            signIn: { [weak self] creds, done in self?.engineController.signIn(creds, completion: done) },
            signUp: { [weak self] creds, done in self?.engineController.signUp(creds, completion: done) },
            openApp: { [weak self] in self?.openWindow() })
        onboardingWindow = w
        return w
    }

    private func settings() -> SettingsWindowController {
        if let settingsWindow { return settingsWindow }
        let w = SettingsWindowController(
            location: location, engine: engineController,
            onSignIn: { [weak self] in self?.signIn() },
            signOut: { [weak self] done in self?.engineController.signOut(completion: done) },
            deleteAccount: { [weak self] password, done in
                self?.engineController.deleteAccount(password: password, completion: done)
            },
            // The Devices pane's server access: who the engine is signed
            // in as and its device token. `account()` blocks briefly;
            // the pane asks off the main thread.
            credential: { [weak self] in
                guard let engine = self?.engineController.runningEngine, let token = engine.deviceToken(),
                      let account = try? engine.account()
                else { return nil }
                return APICredential(serverURL: account.serverUrl, token: token, deviceId: account.deviceId)
            })
        settingsWindow = w
        return w
    }

    /// A row of the menu: the window on Upcoming (an Overdue or Today
    /// row) or on the Inbox, with the item's panel open.
    @objc private func openItem(_ sender: NSMenuItem) {
        guard let target = sender.representedObject as? RowTarget else { return }
        mainWindow.show(
            list: target.listId, workspace: target.docId, item: target.itemId,
            onCalendar: target.onCalendar)
    }

    /// The Inbox's "more" row: the window on the Inbox.
    @objc private func openInbox() {
        mainWindow.show(list: MainWindowModel.inbox)
    }

    /// Quitting ends the engine too (`applicationShouldTerminate`), which
    /// is how to stop syncing on a Mac; the CLI starts a headless
    /// daemon on its next command if it needs one.
    @objc private func quit() {
        NSApp.terminate(nil)
    }

    /// Before the process goes: the engine persists, folds and releases
    /// the profile. Blocks.
    func shutdown() {
        engineController.stop()
    }
}

/// What a menu row opens: `NSMenuItem.representedObject` wants an object.
private final class RowTarget: NSObject {
    let itemId: String
    let listId: String
    let docId: String?
    let onCalendar: Bool

    init(itemId: String, listId: String, docId: String?, onCalendar: Bool) {
        self.itemId = itemId
        self.listId = listId
        self.docId = docId
        self.onCalendar = onCalendar
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var tray: TrayController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Attachments opened by a run that did not close their previews.
        AttachmentFiles.discardAll()
        let tray = TrayController()
        self.tray = tray
        NSApp.mainMenu = MainMenu.build(
            newWorkspace: #selector(TrayController.newWorkspace(_:)),
            quickEntry: #selector(TrayController.openQuickEntry),
            settings: #selector(TrayController.openSettings),
            target: tray,
            undo: tray.editUndo)
    }

    /// The Dock icon (while the window is open) or a second launch.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        tray?.openWindow()
        return false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Notes typed in the last moment (`NotesField.swift`), while
        // there is an engine to take them.
        NotificationCenter.default.post(name: .writeUnsentEdits, object: nil)
        tray?.shutdown()
        return .terminateNow
    }
}

let app = NSApplication.shared
// Before any window or menu exists, so nothing flashes the system
// appearance first (Settings › General › Appearance).
AppearancePreference.applySaved()
// One window, no tabs: without this AppKit adds View › Show Tab Bar /
// Show All Tabs to the main menu.
NSWindow.allowsAutomaticWindowTabbing = false
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
