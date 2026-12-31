// Home: the root page and the app's one navigation stack; there is
// no tab bar. First the pages that are not one list: Inbox (every
// workspace's in one queue, `InboxView`), Calendar,
// Assigned (only while something is assigned), Starred, Map, Done and Bin
// (Inbox, Starred and Assigned with their counts). Then a section per open workspace (Personal first, as
// `Engine.workspaces` orders them; Personal's only while it has a
// list), each with its
// active lists in the doc's order, each led by its icon (`ListGlyph`);
// a list opens its Open items.
// The gear at the top right opens Settings (account and sync, with
// Debug a level under it). With an account, the avatar at the top left
// is the account's menu: its email, New Workspace (named in an
// alert) and Sign Out (confirmed as in Settings); a shared workspace's section header has a "..." menu with
// Share… (the Sharing sheet, `SharingView`: members, invite links),
// Rename… (an alert with the name in a field),
// then Delete Workspace to its owner, which asks for the name typed
// back, as the Mac app's does, or Leave Workspace to anyone else
// (a plain confirm: nothing is destroyed, and an invite undoes it);
// neither until the role is known (`AppModel.ownsWorkspace`), as on
// the web. The folder beside it makes a new list:
// a popover under it takes the name (and, with more than one workspace
// open, which one: Personal unless changed) and the new list's page
// is pushed. While the profile has no account, a Sign In
// button sits at the top left and opens the sign-in sheet.
// A floating bar (`BottomBar`: search, and an
// add button that captures a new item into the list being shown, on
// the Inbox page into the filtered workspace's Inbox, else
// the Personal Inbox) sits under every page but the Map, whose sheet
// has its own search; while its field has
// focus or text, `SearchView` covers the stack. Every page is pushed
// from here, and item rows on any of them tick and push the item's page
// (`ItemView`), over which the bottom bar is hidden.
// A user-created list's page has a "..." menu at the top right: rename
// (an alert), choose its icon (a sheet, `ListIconPicker`), archive (confirmed; the page pops) and
// delete (its open items to the Bin, confirmed; the page pops).
// A list's page draws its rows in a list of our own (`ItemDndList`,
// spec/ios-dnd-plan.md): a hold lifts a row to be moved (no menu), a short
// swipe to the left picks it, and the page is then selecting ("Select
// Items" in the "..." menu starts it with nothing picked): a tap picks
// or drops a row, a hold on a picked row moves them all,
// and the bottom bar gives way to a toolbar that moves the picked rows
// to another list of the workspace, stars them, or bins them, each as
// one undo step. Done at the top right, or any of those, ends it.
// Starred's page has the same list (`StarredView`), and the Inbox's
// (`InboxView`) with its drag off: rows are picked there, never moved.
// Archived lists and the reserved `events` list (calendar-only,
// spec/events-plan.md) are left out.

import MonoplanCore
import MonoplanMacKit
import SwiftUI

/// One list in one workspace: what a Home row opens.
/// `UserDefaults` key of the list-counts preference (`SettingsView`'s
/// toggle, read by Home).
let listCountsKey = "listCounts"

/// `UserDefaults` key of the Inbox order preference (the Inbox page's
/// menu): newest first when set, else the queue's own oldest first
/// (spec/inbox-plan.md). Display only; the same key as the Mac's.
let inboxNewestFirstKey = "inboxNewestFirst"

/// `UserDefaults` key of the Calendar's "Hide Empty Days" (the Calendar
/// page's filter menu): set, only Today and the days something is on
/// have a header; absent, every day from Today on does
/// (`Engine.calendar`'s `hideEmptyDays`). Display only; the same key as the Mac's.
let agendaHideEmptyDaysKey = "agendaHideEmptyDays"

/// `UserDefaults` key of the Calendar's "Hide Past Days" (under "Hide
/// Empty Days" in the page's filter menu): set, the days gone by are
/// left out and the page starts at Overdue / Today
/// (`Engine.calendar`'s `hidePastDays`). Display only; the same key as the Mac's.
let agendaHidePastDaysKey = "agendaHidePastDays"

struct ListRef: Hashable {
    let docId: String
    let listId: String
    let name: String
    /// The list's stored icon (`ListIcon`), when it has one.
    var icon: String? = nil
    /// The `inbox` row under its other name: for an item with a date,
    /// "no list" is the Calendar (spec/inbox-plan.md "Membership").
    var calendar = false
    /// 1 for a list nested under another, for the pickers' indent
    /// (spec/nested-lists-plan.md). How the row is drawn, not which
    /// list it is: left out of equality, so a page opened on a list
    /// stays that list's when it is nested or taken out.
    var depth = 0

    var key: String { "\(docId)/\(listId)" }

    static func == (a: ListRef, b: ListRef) -> Bool {
        a.docId == b.docId && a.listId == b.listId && a.name == b.name && a.icon == b.icon
            && a.calendar == b.calendar
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(docId)
        hasher.combine(listId)
        hasher.combine(name)
        hasher.combine(icon)
        hasher.combine(calendar)
    }
}

/// `UserDefaults` key of the lists whose nested lists are folded away
/// on Home (spec/nested-lists-plan.md): an array of list ids, local to
/// this device.
let foldedListsKey = "foldedLists"

/// One of the web's glyphs from the asset catalog (`Inbox` is
/// `js/web/src/icons/archive.svg`, `Calendar` is `calendar.svg`, `Done` is `check-circled.svg`, `List` is `file.svg`),
/// standing where a symbol would as a label's icon: about a symbol's
/// side beside body text, growing with Dynamic Type. Takes the
/// foreground style around it.
struct CatalogIcon: View {
    let name: String
    @ScaledMetric(relativeTo: .body) private var side: CGFloat = 20

    var body: some View {
        Image(name)
            .resizable()
            .scaledToFit()
            .frame(width: side, height: side)
            .accessibilityHidden(true)
    }
}

/// The web's shared glyph (`js/web/src/icons/users.svg`, in the asset
/// catalog as `Users`: two people, one behind the other), sized to sit
/// beside footnote text: a little over its cap height, and growing
/// with it under Dynamic Type. Takes the foreground style around it.
struct SharedIcon: View {
    @ScaledMetric(relativeTo: .footnote) private var side: CGFloat = 15

    var body: some View {
        Image("Users")
            .resizable()
            .scaledToFit()
            .frame(width: side, height: side)
            .accessibilityHidden(true)
    }
}

/// The web's place pin (`js/web/src/icons/map-pin.svg`, in the asset
/// catalog as `MapPin`), wherever an item's place is named: `size` is
/// its side beside body text (a field's icon) and grows with Dynamic
/// Type; rows that name the place in caption text pass a smaller one.
/// Takes the foreground style around it.
struct PinIcon: View {
    @ScaledMetric private var side: CGFloat

    init(size: CGFloat = 18) {
        _side = ScaledMetric(wrappedValue: size, relativeTo: .body)
    }

    var body: some View {
        Image("MapPin")
            .resizable()
            .scaledToFit()
            .frame(width: side, height: side)
            .accessibilityHidden(true)
    }
}

/// What marks a list as a shared workspace's wherever it is named away
/// from Home's sections (the item page's list field, the list editor's
/// rows): the shared glyph and the workspace's name, muted, after the list's own name. Draws nothing for
/// the Personal workspace (`AppModel.sharedWorkspaceName` is nil). It
/// is the first thing to truncate when the row is short of room.
struct SharedWorkspaceBadge: View {
    let name: String?

    var body: some View {
        if let name {
            HStack(spacing: 4) {
                SharedIcon()
                Text(name).lineLimit(1)
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
            .layoutPriority(-1)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Shared workspace \(name)")
        }
    }
}

/// The pages Home pushes that are not one list.
enum HomePage: Hashable {
    case inbox
    case starred
    case agenda
    case assigned
    case map
    case done
    case bin
    case files
    case settings
}

/// The web's star (`js/web/src/icons/star.svg`, in the asset catalog as
/// `Star`), sized to sit where a symbol would as a label's icon.
struct StarIcon: View {
    var size: CGFloat = 22

    var body: some View {
        Image("Star")
            .resizable()
            .scaledToFit()
            .frame(width: size, height: size)
    }
}

struct HomeView: View {
    @EnvironmentObject private var model: AppModel
    @State private var path = NavigationPath()
    /// The bottom bar's search: what is typed, and whether the field
    /// has focus.
    @State private var query = ""
    @FocusState private var searching: Bool
    /// The list page on screen, if one is: where the add button
    /// captures to.
    @State private var shownList: ListRef?
    /// How many item pages are on the stack (one, but for a tapped
    /// reminder's pushed over another): while any is, the bottom bar
    /// and the search results are out of the way.
    @State private var itemsShown = 0
    /// The list page the item page was pushed over, if it was one:
    /// "Show in List" for that list just goes back.
    @State private var itemUnder: ListRef?
    /// The reveal `showInList` has already moved the stack for.
    @State private var handledReveal: AppModel.Captured?
    @State private var showSignIn = false
    /// The Inbox page is up: the add button captures into its
    /// filtered workspace's Inbox (`inboxFilterKey`).
    @State private var inboxShown = false
    /// The day the Calendar page is on, which a capture from it starts
    /// with. Not observed here: the bar asks at the tap.
    @State private var agendaTop = AgendaTop()
    @AppStorage(inboxFilterKey) private var inboxFilter = ""
    /// The lists whose nested lists are folded away (`foldedListsKey`).
    @State private var foldedLists = Set(UserDefaults.standard.stringArray(forKey: foldedListsKey) ?? [])
    /// The Map page is up: its sheet stands where the bottom bar does.
    @State private var mapShown = false
    /// The list page, or Starred, is selecting rows: its toolbar
    /// stands where the bottom bar does.
    @State private var selectingItems = false
    /// The new-list popover is up.
    @State private var showNewList = false
    /// An action of Home's that failed; shown in an alert.
    @State private var failure: Failure?
    /// The New Workspace alert is up, over what is typed in it.
    @State private var namingWorkspace = false
    @State private var workspaceName = ""
    /// The workspace Delete is asking about, and what has been typed
    /// back of its name.
    @State private var deleting: Deleting?
    @State private var deleteTyped = ""
    /// The workspace whose Sharing sheet is up.
    @State private var sharing: SharingTarget?
    /// The workspace Leave is asking about.
    @State private var leaving: Deleting?
    /// The workspace the Rename alert is up for, over what is typed
    /// in it.
    @State private var renaming: Deleting?
    @State private var renameText = ""
    /// Home's Bin row was long-pressed and "Empty Bin…" picked.
    @State private var confirmingEmptyBin = false
    /// The account menu's Sign Out was picked.
    @State private var confirmSignOut = false

    struct Failure {
        let title: String
        let message: String
    }

    struct Deleting {
        let docId: String
        let name: String
    }

    /// The device's list-counts preference (Settings), off by default:
    /// count each list's Open items on its row. The Inbox and Starred
    /// rows are counted either way.
    @AppStorage(listCountsKey) private var showListCounts = false

    private var searchActive: Bool { searching || !query.isEmpty }

    private var emptyBinTitle: String {
        let count = model.binned.count
        return count == 1 ? String(localized: "Delete 1 item for good?") : String(localized: "Delete all \(count) items for good?")
    }

    /// How many of today's rows Home shows before "Show all" (which
    /// pushes the Calendar page), so a backlog of overdue rows cannot
    /// push the lists off the screen.
    private static let todayLimit = 5

    /// What wants attention today, for the section under Home's menu:
    /// the agenda's Today group (tasks whose planned day has passed
    /// folded in, as on the Calendar page) less
    /// what is ticked, so the section shrinks as it is cleared and is
    /// not drawn on a clear day.
    private var today: [AgendaEntry] {
        (model.agenda.first(where: { $0.today })?.rows ?? []).filter { !$0.isDone }
    }

    var body: some View {
        NavigationStack(path: $path) {
            List {
                Section {
                    // One Inbox for every workspace, counted; nothing
                    // is drawn for an empty one.
                    NavigationLink(value: HomePage.inbox) {
                        Label { Text("Inbox") } icon: { CatalogIcon(name: "Inbox") }
                            .counted(model.inbox.count)
                    }
                    NavigationLink(value: HomePage.agenda) {
                        // What is owed or on today, as the web's Upcoming.
                        Label { Text("Calendar") } icon: { CatalogIcon(name: "Calendar") }
                            .counted(model.calendarCount)
                    }
                    // Only while something is assigned to this
                    // account, as the Bin shows only while it holds
                    // a row.
                    if !model.assigned.isEmpty {
                        NavigationLink(value: HomePage.assigned) {
                            Label("Assigned", systemImage: "person")
                                .counted(model.assigned.count)
                        }
                    }
                    NavigationLink(value: HomePage.starred) {
                        // How many are starred; nothing is drawn for none.
                        Label { Text("Starred") } icon: { StarIcon() }
                            .counted(model.starred.count)
                    }
                    NavigationLink(value: HomePage.map) {
                        Label("Map", systemImage: "map")
                    }
                    NavigationLink(value: HomePage.done) {
                        Label { Text("Done") } icon: { CatalogIcon(name: "Done") }
                    }
                    // Only while something is binned; search still
                    // reaches the empty page.
                    if !model.binned.isEmpty {
                        NavigationLink(value: HomePage.bin) {
                            Label { Text("Bin") } icon: { CatalogIcon(name: "Trash") }
                        }
                        // Long press: empty it without opening the page,
                        // confirmed as the page's own Empty is.
                        .contextMenu {
                            Button("Empty Bin…", systemImage: "trash", role: .destructive) {
                                confirmingEmptyBin = true
                            }
                        }
                        .confirmationDialog(
                            emptyBinTitle, isPresented: $confirmingEmptyBin, titleVisibility: .visible
                        ) {
                            Button("Empty Bin", role: .destructive) { model.emptyBin() }
                        } message: {
                            Text("They are removed from every device and cannot be restored.")
                        }
                    }
                }
                if !today.isEmpty {
                    Section("Today") {
                        ForEach(today.prefix(Self.todayLimit), id: \.key) { row in
                            AgendaRowView(row: row)
                        }
                        if today.count > Self.todayLimit {
                            NavigationLink(value: HomePage.agenda) {
                                Text("Show all \(today.count)")
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                // Personal's section only while it has a list to show
                // (its Inbox is the top group's); a shared one's always,
                // for the actions in its header.
                ForEach((model.session?.docs ?? []).filter { doc in
                    !(model.listsByDoc[doc.docId] ?? []).userLists.isEmpty
                        || model.sharedWorkspaceName(doc.docId) != nil
                }, id: \.docId) { doc in
                    Section {
                        // Tree order: a list's nested lists under it,
                        // indented, unless it is folded.
                        ForEach((model.listsByDoc[doc.docId] ?? []).tree { foldedLists.contains($0) }) { node in
                            let list = node.list
                            // Counted only when Settings says so
                            // (the web's "Show list counts in nav").
                            row(
                                ListRef(
                                    docId: doc.docId, listId: list.id, name: list.name, icon: list.icon,
                                    depth: node.depth),
                                count: showListCounts ? Int(list.open) : 0,
                                parent: node.childCount > 0)
                        }
                    } header: {
                        // A shared workspace's title is led by the
                        // shared glyph, as its lists' badges are.
                        if let shared = model.sharedWorkspaceName(doc.docId) {
                            HStack {
                                HStack(spacing: 4) {
                                    SharedIcon()
                                    Text(shared)
                                }
                                .accessibilityElement(children: .ignore)
                                .accessibilityLabel("\(shared), shared workspace")
                                Spacer()
                                // The workspace's own actions.
                                Menu {
                                    Button("Share…", systemImage: "person.crop.circle.badge.plus") {
                                        sharing = SharingTarget(docId: doc.docId, name: shared)
                                    }
                                    Button("Rename…", systemImage: "pencil") {
                                        // An unnamed one reads "Shared"; its field starts empty.
                                        renameText = doc.name ?? ""
                                        renaming = Deleting(docId: doc.docId, name: doc.name ?? "")
                                    }
                                    switch model.ownsWorkspace[doc.docId] {
                                    case true?:
                                        Divider()
                                        Button("Delete Workspace…", systemImage: "trash", role: .destructive) {
                                            deleteTyped = ""
                                            deleting = Deleting(docId: doc.docId, name: shared)
                                        }
                                    case false?:
                                        Divider()
                                        Button(
                                            "Leave Workspace…", systemImage: "rectangle.portrait.and.arrow.right",
                                            role: .destructive
                                        ) {
                                            leaving = Deleting(docId: doc.docId, name: shared)
                                        }
                                    case nil:
                                        EmptyView()
                                    }
                                } label: {
                                    Image(systemName: "ellipsis")
                                        .font(.body)
                                        .frame(width: 44, height: 28, alignment: .trailing)
                                        .contentShape(Rectangle())
                                        .accessibilityLabel("\(shared) options")
                                }
                            }
                        } else {
                            Text(doc.name ?? String(localized: "Personal"))
                        }
                    }
                }
                if model.session == nil, case .connecting(let why) = model.engineState {
                    Section { Text(why).foregroundStyle(.secondary) }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Home")
            .toolbar {
                // Signed out (no account, a local-only workspace
                // included): sign in from here, as from Settings.
                if !model.hasAccount {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("Sign In") { showSignIn = true }
                            .disabled(model.busy != nil)
                    }
                } else if let session = model.session {
                    // Signed in: the account's menu stands there.
                    ToolbarItem(placement: .topBarLeading) {
                        Menu {
                            Section(session.email) {
                                Button("New Workspace…", systemImage: "plus") {
                                    workspaceName = ""
                                    namingWorkspace = true
                                }
                            }
                            // Apart at the bottom, as in Settings, and
                            // confirmed the same way.
                            Section {
                                Button("Sign Out", systemImage: "rectangle.portrait.and.arrow.right", role: .destructive) {
                                    confirmSignOut = true
                                }
                                .disabled(model.busy != nil)
                            }
                        } label: {
                            // The account's own avatar, coloured as the
                            // sharing sheet and the web draw it.
                            MemberAvatar(accountId: session.accountId, email: session.email)
                        }
                        // The avatar is hidden from VoiceOver; the menu
                        // is named instead.
                        .accessibilityLabel("Account")
                    }
                }
                if let session = model.session, !session.docs.isEmpty {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button { showNewList = true } label: {
                            Label("New List", systemImage: "folder.badge.plus")
                        }
                        // A popover on the phone too, not the sheet a
                        // compact width would make of it.
                        .popover(isPresented: $showNewList) {
                            NewListPopover { name, docId in
                                showNewList = false
                                createList(name: name, in: docId)
                            }
                            .environmentObject(model)
                            .presentationCompactAdaptation(.popover)
                        }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    NavigationLink(value: HomePage.settings) {
                        Label("Settings", systemImage: "gearshape")
                    }
                }
            }
            .navigationDestination(for: ListRef.self) { list in
                // A workspace's Inbox is a row of the one Inbox page.
                if list.listId == "inbox" {
                    inboxPage
                } else {
                    ListItemsView(list: list, selecting: $selectingItems)
                        .onAppear { shownList = list }
                        .onDisappear { if shownList == list { shownList = nil } }
                }
            }
            .navigationDestination(for: ItemRef.self) { ref in
                ItemView(ref: ref)
                    .environment(\.showInList) { showInList($0, $1) }
                    .onAppear { itemsShown += 1 }
                    .onDisappear { itemsShown -= 1 }
            }
            .navigationDestination(for: FileRef.self) { FileView(ref: $0) }
            .navigationDestination(for: HomePage.self) { page in
                switch page {
                case .inbox: inboxPage
                case .starred: StarredView(selecting: $selectingItems)
                case .agenda: AgendaView(top: agendaTop)
                case .assigned: AssignedView()
                case .map:
                    PlacesMapView(homePath: $path)
                        .onAppear { mapShown = true }
                        .onDisappear { mapShown = false }
                case .done: DoneView()
                case .bin: BinView()
                case .files: FilesView()
                case .settings: SettingsView()
                }
            }
            .refreshable {
                model.loadSession()
                model.refreshAgenda()
            }
            .onAppear {
                model.loadSession()
                model.refreshAgenda()
            }
            .animation(.default, value: today)
        }
        .sheet(isPresented: $showSignIn) {
            SignInView()
                .environmentObject(model)
        }
        .signOutConfirmation(isPresented: $confirmSignOut)
        .alert(
            failure?.title ?? "",
            isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(failure?.message ?? "")
        }
        .alert("New Workspace", isPresented: $namingWorkspace) {
            TextField("Name", text: $workspaceName)
            Button("Cancel", role: .cancel) {}
            Button("Create") {
                let name = workspaceName.trimmingCharacters(in: .whitespacesAndNewlines)
                model.createWorkspace(name: name) { error in
                    if let error { failure = Failure(title: String(localized: "Could not create workspace"), message: error) }
                }
            }
            .disabled(workspaceName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        // Cross-device and final, so a tap through is not enough: the
        // name is typed back first.
        .alert(
            "Delete “\(deleting?.name ?? "")”?",
            isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
            presenting: deleting
        ) { target in
            TextField("Type “\(target.name)” to confirm", text: $deleteTyped)
                .autocorrectionDisabled()
            Button("Cancel", role: .cancel) {}
            Button("Delete", role: .destructive) {
                model.deleteWorkspace(target.docId) { error in
                    if let error { failure = Failure(title: String(localized: "Could not delete workspace"), message: error) }
                }
            }
            .disabled(deleteTyped.trimmingCharacters(in: .whitespacesAndNewlines) != target.name)
        } message: { _ in
            Text("Its lists and items are removed from every device, and anyone it is shared with loses access. This cannot be undone.")
        }
        .alert(
            "Rename Workspace",
            isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } }),
            presenting: renaming
        ) { target in
            TextField("Name", text: $renameText)
            Button("Cancel", role: .cancel) {}
            Button("Rename") {
                let name = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
                guard name != target.name else { return }
                model.renameWorkspace(target.docId, to: name) { error in
                    if let error { failure = Failure(title: String(localized: "Could not rename workspace"), message: error) }
                }
            }
            .disabled(renameText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .sheet(item: $sharing) { target in
            SharingView(target: target)
                .environmentObject(model)
        }
        .alert(
            "Leave “\(leaving?.name ?? "")”?",
            isPresented: Binding(get: { leaving != nil }, set: { if !$0 { leaving = nil } }),
            presenting: leaving
        ) { target in
            Button("Cancel", role: .cancel) {}
            Button("Leave", role: .destructive) {
                model.leaveWorkspace(target.docId) { error in
                    if let error { failure = Failure(title: String(localized: "Could not leave workspace"), message: error) }
                }
            }
        } message: { _ in
            Text("It is removed from your devices and you lose access. The other members keep it; you will need a new invite link to rejoin.")
        }
        // Search covers the stack, navigation bar included, and sits
        // under the bar. A page or list result closes it and is pushed
        // onto whatever page search was started from. An item result
        // is pushed too, but search stays as it was underneath: the
        // results are back when the item's page is left.
        .overlay {
            if searchActive && itemsShown == 0 {
                SearchView(query: query) { pick in
                    query = ""
                    searching = false
                    switch pick {
                    case .page(let page): path.append(page)
                    case .list(let list): path.append(list)
                    }
                }
                .transition(.opacity)
            }
        }
        .animation(.default, value: searchActive && itemsShown == 0)
        .onChange(of: query) { model.search(query) }
        // A capture's item is shown where it landed: its list is pushed
        // (the Inbox page for any workspace's Inbox) unless that is the
        // page already up (under the sheet, when the capture stays open
        // as the item's page), and the page scrolls to it.
        .onChange(of: model.captured) {
            // `showInList` has put the list's page up already.
            let handled = handledReveal
            handledReveal = nil
            guard let captured = model.captured, captured != handled else { return }
            if captured.list.listId == "inbox" {
                guard !inboxShown else { return }
            } else {
                guard shownList?.key != captured.list.key else { return }
            }
            query = ""
            searching = false
            if captured.list.listId == "inbox" {
                path.append(HomePage.inbox)
            } else {
                path.append(captured.list)
            }
        }
        // A tapped place alert for several tasks has no one item to
        // open: the Map page, where they are listed nearest first.
        .onChange(of: model.tappedPlaces, initial: true) {
            guard model.tappedPlaces else { return }
            model.showedPlaces()
            if !mapShown { path.append(HomePage.map) }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if !mapShown && !selectingItems && itemsShown == 0 {
                BottomBar(
                    query: $query, searching: $searching,
                    captureList: shownList ?? (inboxShown ? model.inboxCaptureList(inboxFilter) : nil),
                    captureDay: { agendaTop.captureDay },
                    captureState: { model.captureState(shownList) })
            }
        }
        // The inset on the stack does not reach the scroll views inside
        // it, so every page's content gets the bar's height as a bottom
        // margin: the last row scrolls clear of the bar, and the scroll
        // indicator stops above it. UIKit scroll views (`ItemDndList`,
        // `ItemBoard`, the Calendar) are not reached and set their own.
        .contentMargins(.bottom, BottomBar.clearance)
        .environment(\.openItem) { pushItem($0) }
        // An item's date page covers the item's own, which then counts
        // as gone: counted in its place, so the bar stays away.
        .environment(\.itemSubpage) { itemsShown += $0 ? 1 : -1 }
        // A tapped reminder opens its item, over whatever page is up.
        .onChange(of: model.tappedReminder, initial: true) {
            guard let ref = model.tappedReminder else { return }
            model.showedReminder()
            pushItem(ref)
        }
        .capturesItems()
    }

    /// Push an item's page, the keyboard down.
    private func pushItem(_ ref: ItemRef) {
        searching = false
        itemUnder = itemsShown == 0 ? shownList : nil
        path.append(ref)
    }

    /// An item page's "Show in List": the page gives way to the list's,
    /// which scrolls to the item (`AppModel.reveal`). Opened from that
    /// very list, it just goes back to it.
    private func showInList(_ itemId: String, _ list: ListRef) {
        var next = path
        if !next.isEmpty { next.removeLast() }
        if itemUnder?.key != list.key { next.append(list) }
        path = next
        handledReveal = AppModel.Captured(list: list, itemId: itemId, mark: true)
        model.reveal(itemId, in: list)
    }

    /// The Inbox page, from its Home row or from a workspace's Inbox
    /// named anywhere else.
    private var inboxPage: some View {
        InboxView(selecting: $selectingItems)
            .onAppear { inboxShown = true }
            .onDisappear { inboxShown = false }
    }

    /// Make the list and push its page; a failure is said in an alert.
    private func createList(name: String, in docId: String) {
        model.addList(name: name, inDoc: docId) { list, error in
            if let list {
                path.append(list)
            } else {
                failure = Failure(title: String(localized: "Could not create list"), message: error ?? "")
            }
        }
    }

    /// A list's row. One nested under another is indented; one with
    /// nested lists (`parent`) has a disclosure control after its name,
    /// always shown since there is no hover here
    /// (spec/nested-lists-plan.md "Other surfaces"): a tap on it folds
    /// or unfolds the group, a tap anywhere else opens the list.
    private func row(_ ref: ListRef, count: Int = 0, parent: Bool = false) -> some View {
        let folded = foldedLists.contains(ref.listId)
        return NavigationLink(value: ref) {
            HStack(spacing: 0) {
                Label {
                    Text(ref.name)
                } icon: {
                    ListGlyph(listId: ref.listId, icon: ref.icon)
                }
                if parent {
                    Button {
                        withAnimation { setFolded(ref.listId, !folded) }
                    } label: {
                        Image(systemName: "chevron.down")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .rotationEffect(.degrees(folded ? -90 : 0))
                            .frame(width: 44, height: 32)
                            .contentShape(Rectangle())
                    }
                    // Its own tap target inside the row's link.
                    .buttonStyle(.borderless)
                    .accessibilityLabel(folded ? Text("Expand \(ref.name)") : Text("Collapse \(ref.name)"))
                }
            }
            .counted(count)
            .padding(.leading, ref.depth > 0 ? Self.nestIndent : 0)
        }
    }

    /// How far a nested list's row stands in from its parent's.
    private static let nestIndent: CGFloat = 28

    /// Fold or unfold the nested lists under list `id`, kept on this
    /// device (list ids are unique across workspaces).
    private func setFolded(_ id: String, _ folded: Bool) {
        if folded { foldedLists.insert(id) } else { foldedLists.remove(id) }
        if foldedLists.isEmpty {
            UserDefaults.standard.removeObject(forKey: foldedListsKey)
        } else {
            UserDefaults.standard.set(foldedLists.sorted(), forKey: foldedListsKey)
        }
    }
}

/// The new-list popover: the name, focused as it opens, under it a
/// row for the workspace the list goes in (Personal unless changed; not
/// drawn while only one is open; a shared one led by the shared glyph),
/// and Create at the bottom. Return creates too. `create`
/// gets the trimmed name and the workspace's doc id.
private struct NewListPopover: View {
    @EnvironmentObject private var model: AppModel
    let create: (String, String) -> Void

    @State private var name = ""
    /// The workspace picked; nil until one is, which reads as Personal.
    @State private var picked: String?
    @FocusState private var focused: Bool

    /// The shared glyph for a menu entry. A menu draws an asset image
    /// at its natural size (the SVG's, far too big), so it is drawn
    /// down to a symbol's size here, as a template the menu tints.
    private static let menuSharedIcon: UIImage = {
        let size = CGSize(width: 20, height: 20)
        guard let source = UIImage(named: "Users") else { return UIImage() }
        return UIGraphicsImageRenderer(size: size).image { _ in
            source.draw(in: CGRect(origin: .zero, size: size))
        }.withRenderingMode(.alwaysTemplate)
    }()

    private var docs: [(id: String, name: String, shared: Bool)] {
        (model.session?.docs ?? []).map {
            let shared = model.sharedWorkspaceName($0.docId)
            return ($0.docId, shared ?? $0.name ?? String(localized: "Personal"), shared != nil)
        }
    }

    private var docId: String? {
        picked ?? model.session?.primaryDocId ?? docs.first?.id
    }

    private var trimmed: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            TextField("New list", text: $name)
                .font(.title3)
                .focused($focused)
                .submitLabel(.done)
                .onSubmit(submit)
            Divider()
            if docs.count > 1, let current = docs.first(where: { $0.id == docId }) {
                Menu {
                    Picker("Workspace", selection: Binding(get: { docId ?? "" }, set: { picked = $0 })) {
                        ForEach(docs, id: \.id) { doc in
                            if doc.shared {
                                Label { Text(doc.name) } icon: { Image(uiImage: Self.menuSharedIcon) }
                                    .tag(doc.id)
                            } else {
                                Text(doc.name).tag(doc.id)
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 6) {
                        if current.shared { SharedIcon() }
                        Text(current.name).lineLimit(1)
                        Spacer()
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .tint(.primary)
                .accessibilityLabel("Workspace, \(current.name)")
                Divider()
            }
            Button(action: submit) {
                Text("Create").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .disabled(trimmed.isEmpty)
        }
        .padding(16)
        .frame(width: 300)
        .onAppear { focused = true }
    }

    private func submit() {
        guard !trimmed.isEmpty, let docId else { return }
        create(trimmed, docId)
    }
}

private extension View {
    /// A Home row's label with a count at its trailing edge, inside the
    /// link so it sits before the chevron (`badge` draws after it).
    /// Nothing is drawn for zero.
    func counted(_ count: Int) -> some View {
        HStack {
            self
            if count > 0 {
                Spacer()
                Text("\(count)")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
        }
    }
}

extension View {
    /// The small navigation title drawn by hand, for a count beside it
    /// in a regular weight: nothing for none, or while `count` is
    /// nil (not loaded). Goes with `navigationTitle`, which still names the
    /// page for the back button. `icon` goes before the title: the
    /// page's icon from the Home menu, in the menu's tint. `workspace`
    /// goes between the icon and the title for a list of a shared
    /// workspace, as the web's header has it ("Household > Groceries"):
    /// the workspace's name, muted so the list's leads, then a chevron.
    /// It is the first thing to truncate when the bar is short of room.
    func countedTitle(_ title: String, count: Int?) -> some View {
        countedTitle(title, count: count) { EmptyView() }
    }

    func countedTitle<Icon: View>(
        _ title: String, count: Int?, workspace: String? = nil,
        @ViewBuilder icon: () -> Icon
    ) -> some View {
        let icon = icon()
        return navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    HStack(spacing: 6) {
                        icon
                            .font(.headline)
                            .foregroundStyle(.tint)
                            .accessibilityHidden(true)
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            if let workspace {
                                HStack(alignment: .firstTextBaseline, spacing: 4) {
                                    Text(workspace)
                                        .font(.headline)
                                        .lineLimit(1)
                                    Image(systemName: "chevron.right")
                                        .font(.caption.weight(.semibold))
                                        .accessibilityHidden(true)
                                }
                                .foregroundStyle(.secondary)
                                .layoutPriority(-1)
                            }
                            Text(title)
                                .font(.headline)
                                .lineLimit(1)
                            if let count, count > 0 {
                                Text("\(count)")
                                    .font(.body.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                    .layoutPriority(1)
                            }
                        }
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityAddTraits(.isHeader)
                }
            }
    }
}

/// One list's Open items, in list order, for any user-created list in
/// any workspace (an Inbox is `InboxView`'s). Refetched on every doc
/// change while shown.
struct ListItemsView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let list: ListRef
    /// The page is selecting rows (the list's edit mode). Home's, so
    /// its bottom bar can make way for the selection's toolbar.
    @Binding var selecting: Bool

    /// The ids of the rows picked while selecting.
    @State private var selection: Set<String> = []
    /// The list picker is up, for where the picked rows move to.
    @State private var pickingList = false
    /// The rename alert is up, over what is typed in it.
    @State private var renaming = false
    @State private var renameText = ""
    /// The icon picker is up.
    @State private var pickingIcon = false
    @State private var confirmArchive = false
    @State private var archiveError: String?
    @State private var confirmDelete = false
    @State private var deleteError: String?

    /// The list as it is now: the page was pushed with the name and
    /// icon of that moment, and either can be changed from here (or
    /// from another device) while it is up.
    private var current: ListRef {
        guard let row = model.listsByDoc[list.docId]?.first(where: { $0.id == list.listId }) else { return list }
        return ListRef(docId: list.docId, listId: list.listId, name: row.name, icon: row.icon)
    }

    /// A capture into this list, once the reread has its item: the
    /// row to scroll into view.
    private func captured(in items: [Item]) -> String? {
        guard let captured = model.captured, captured.list.key == list.key,
              items.contains(where: { $0.id == captured.itemId })
        else { return nil }
        return captured.itemId
    }

    /// The picked rows, in the order shown.
    private var picked: [ItemRef] {
        (model.listItems[list.key] ?? []).filter { selection.contains($0.id) }
            .map { ItemRef(docId: list.docId, itemId: $0.id, title: $0.text) }
    }

    /// The list is shown as a board on this phone.
    private var board: Bool { model.isBoard(list) }

    /// Start selecting with nothing picked yet (the "..." menu's way
    /// in; a swipe on a row picks it and starts selecting itself).
    private func startSelecting() {
        withAnimation { selecting = true }
    }

    private func endSelecting() {
        withAnimation { selecting = false }
    }

    var body: some View {
        Group {
            if board, let items = model.listItems[list.key] {
                // The list as a board (`spec/board.md` "Client
                // (iOS)"): a lane in view at a time, the cards lifted
                // by a hold as the rows are. Shown with no card on it
                // too: its lanes are what there is to see.
                let closed = model.listClosed[list.key] ?? []
                ItemBoard(
                    lanes: BoardLanes.lanes(open: items, closed: closed),
                    reveal: captured(in: items), mark: model.captured?.mark ?? false,
                    revealed: { model.showedCaptured() },
                    refresh: { model.refreshList(list) },
                    move: { model.moveToLane(in: list, ids: $0, state: $1, before: $2) },
                    shown: { model.boardLaneShown[list.key] = $0 }
                ) { id in
                    if let item = items.first(where: { $0.id == id }) ?? closed.first(where: { $0.id == id }) {
                        ItemLink(ItemRef(docId: list.docId, itemId: item.id, title: item.text)) {
                            BoardCardView(item: item)
                        }
                    }
                }
                .ignoresSafeArea(edges: .bottom)
            } else if let items = model.listItems[list.key], !items.isEmpty {
                // The rows in a list of our own (`spec/ios-dnd-plan.md`):
                // a hold lifts a row, or every picked row, and the rows
                // part to show where it will land; a swipe to the left
                // picks one. No menu on a hold.
                ItemDndList(
                    ids: items.map(\.id),
                    sublines: items.contains { $0.state != .backlog && $0.state != .todo },
                    selecting: $selecting, selection: $selection,
                    reveal: captured(in: items), mark: model.captured?.mark ?? false,
                    revealed: { model.showedCaptured() },
                    refresh: { model.refreshList(list) },
                    move: { model.reorderItems(in: list, ids: $0, before: $1) }
                ) { id in
                    if let item = items.first(where: { $0.id == id }) {
                        ItemLink(ItemRef(docId: list.docId, itemId: item.id, title: item.text)) {
                            ItemRowView(item: item)
                        }
                    }
                }
                .ignoresSafeArea()
            } else {
                emptyState
            }
        }
        .navigationTitle(title)
        // The list's icon as Home shows it, its name, and how many Open items it
        // has, once they have loaded; a shared workspace's list has the
        // workspace's name before its own.
        .countedTitle(
            current.name, count: model.listItems[list.key]?.count,
            workspace: model.sharedWorkspaceName(list.docId)
        ) {
            ListGlyph(listId: list.listId, icon: current.icon)
        }
        .navigationBarBackButtonHidden(selecting)
        .toolbar {
            if selecting {
                selectionToolbar
            } else {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        // List or board, as the Mac's toolbar has
                        // it: this phone's own choice for the list.
                        // In the menu, the current one ticked.
                        Picker("View", selection: Binding(get: { board }, set: { model.setBoard(list, $0) })) {
                            Label("List", systemImage: "list.bullet").tag(false)
                            Label("Board", systemImage: "rectangle.split.3x1").tag(true)
                        }
                        .pickerStyle(.inline)
                        // A board has no selecting.
                        if !board {
                            selectItemsButton
                            Divider()
                        }
                        Button {
                            renameText = current.name
                            renaming = true
                        } label: {
                            Label("Rename", systemImage: "pencil")
                        }
                        Button {
                            pickingIcon = true
                        } label: {
                            Label("Choose Icon", systemImage: "square.grid.3x3")
                        }
                        Divider()
                        Button { confirmArchive = true } label: {
                            Label("Archive", systemImage: "archivebox")
                        }
                        Button(role: .destructive) { confirmDelete = true } label: {
                            Label("Delete", systemImage: "trash")
                        }
                    } label: {
                        Label("List options", systemImage: "ellipsis")
                    }
                }
            }
        }
        // A swatch or an icon is written at once.
        .sheet(isPresented: $pickingIcon) {
            ListIconPicker(icon: ListIcon(stored: current.icon)) { icon in
                model.setListIcon(list, icon: icon.stored)
            }
        }
        .alert("Rename List", isPresented: $renaming) {
            TextField("Name", text: $renameText)
            Button("Cancel", role: .cancel) {}
            Button("Rename") {
                let name = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
                if name != current.name { model.renameList(list, to: name) }
            }
            .disabled(renameText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .confirmationDialog(
            "Archive \(current.name)?", isPresented: $confirmArchive, titleVisibility: .visible
        ) {
            Button("Archive") {
                model.archiveList(list) { error in
                    if let error { archiveError = error } else { dismiss() }
                }
            }
        } message: {
            Text("The list leaves Home. Its items are kept.")
        }
        // Its open items go to the Bin, closed ones to the Inbox; a shared workspace's
        // members all see the result.
        .confirmationDialog(
            "Delete \(current.name)?", isPresented: $confirmDelete, titleVisibility: .visible
        ) {
            Button("Delete List", role: .destructive) { deleteList() }
        } message: {
            if model.hasOtherMembers(list.docId), let name = model.sharedWorkspaceName(list.docId) {
                Text("Its open items go to the Bin. Everyone in \(name) will see them.")
            } else {
                Text("Its open items go to the Bin.")
            }
        }
        .alert(
            "Could not delete list",
            isPresented: Binding(get: { deleteError != nil }, set: { if !$0 { deleteError = nil } })
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(deleteError ?? "")
        }
        .alert(
            "Could not archive list",
            isPresented: Binding(get: { archiveError != nil }, set: { if !$0 { archiveError = nil } })
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(archiveError ?? "")
        }
        // Where the picked rows go: the item page's list editor, over
        // this workspace's lists.
        .sheet(isPresented: $pickingList) {
            NavigationStack {
                ItemListEditor(
                    itemTitle: nil, lists: model.lists(inDoc: list.docId), current: list.listId,
                    workspace: model.sharedWorkspaceName(list.docId),
                    pick: { target in
                        guard target.listId != list.listId else { return }
                        model.moveItems(picked.map(\.itemId), inDoc: list.docId, toList: target.listId)
                        endSelecting()
                    },
                    done: { pickingList = false })
            }
            .environmentObject(model)
        }
        .onAppear { model.refreshList(list) }
        .onChange(of: model.changeCount) { model.refreshList(list) }
        // Nothing stays picked once selecting is over, and a page that
        // goes away gives Home its bottom bar back.
        .onChange(of: selecting) { if !selecting { selection = [] } }
        .onDisappear { selecting = false }
    }

    /// The "..." menus' way into selecting, for anyone who does not
    /// find the swipe.
    private var selectItemsButton: some View {
        Button {
            startSelecting()
        } label: {
            Label("Select Items", systemImage: "checkmark.circle")
        }
        .disabled(model.listItems[list.key]?.isEmpty ?? true)
    }

    /// The bars while selecting: pick every row (or none) and a cross to stop at
    /// the top, and at the foot what is done to the picked rows.
    @ToolbarContentBuilder
    private var selectionToolbar: some ToolbarContent {
        let all = Set((model.listItems[list.key] ?? []).map(\.id))
        let allPicked = !all.isEmpty && selection.isSuperset(of: all)
        let starredIds = Set(model.starred.map(\.id))
        let allStarred = !selection.isEmpty && selection.isSubset(of: starredIds)
        ToolbarItem(placement: .topBarLeading) {
            Button(allPicked ? String(localized: "Deselect All") : String(localized: "Select All")) {
                selection = allPicked ? [] : all
            }
        }
        ToolbarItem(placement: .topBarTrailing) {
            Button("Cancel", systemImage: "xmark", role: .cancel) { endSelecting() }
        }
        // One group in the middle of the bar: the three share a
        // surface rather than standing apart.
        ToolbarSpacer(.flexible, placement: .bottomBar)
        ToolbarItemGroup(placement: .bottomBar) {
            Button {
                pickingList = true
            } label: {
                Label { Text("Move") } icon: { CatalogIcon(name: "ListIcon-folder") }
            }
            .disabled(selection.isEmpty)
            // Works both ways: when every picked row is starred
            // already, it unstars them; otherwise it stars those
            // that are not.
            Button {
                if allStarred { model.unstarItems(picked) } else { model.starItems(picked) }
                endSelecting()
            } label: {
                if allStarred {
                    Label { Text("Unstar") } icon: { CatalogIcon(name: "StarFill") }
                } else {
                    Label { Text("Star") } icon: { CatalogIcon(name: "Star") }
                }
            }
            .disabled(selection.isEmpty)
            Button(role: .destructive) {
                model.binItems(picked)
                endSelecting()
            } label: {
                Label { Text("Move to Bin") } icon: { CatalogIcon(name: "Trash") }
            }
            .disabled(selection.isEmpty)
        }
        ToolbarSpacer(.flexible, placement: .bottomBar)
    }

    private func deleteList() {
        model.deleteList(list) { error in
            if let error { deleteError = error } else { dismiss() }
        }
    }

    /// The page's name for the back button.
    private var title: String { current.name }

    private var emptyState: some View {
        ScrollView {
            if let error = model.listErrors[list.key] {
                ContentUnavailableView(
                    "\(current.name) unavailable",
                    systemImage: "exclamationmark.triangle",
                    description: Text(error)
                )
            } else if model.listItems[list.key] == nil {
                ProgressView().padding(.top, 80)
            } else {
                ContentUnavailableView(
                    "Nothing open",
                    image: "List",
                    description: Text("Open items in \(current.name) show here.")
                )
            }
        }
    }
}
