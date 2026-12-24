// The Calendar page's list, as a UIKit collection view (decided
// 2026-11-17). The page opens on Today with a year of days above it,
// and a SwiftUI `List` cannot be put there reliably: it guesses the
// height of every row it has not built, and `ScrollViewProxy.scrollTo`
// is the only way to move it. A collection view's layout says where
// Today's header is, so the page sets the offset itself and corrects it
// on each layout pass until it has appeared.
//
// The list is plain, as the Mac's Calendar is (`AgendaTable.swift`,
// 2026-11-18): no card behind a day's rows. A day's header is a line of
// text at the body's size over a hairline (secondary for a day gone by,
// red for Today and Overdue, the body's colour for a day to come), its rows sit on the page's own
// ground, and a hairline runs between two rows of a day.
//
// What is overdue (the engine's Overdue group) has a section of its own right above Today, there only while
// something is overdue (`spec/calendar-plan.md` "Overdue"). When it is
// there it is what the page opens on and what "Today" comes back to.
//
// The days come in as the engine shaped them (`Engine.calendar`): every
// day from Today on, or only Today and the days something is on under
// "Hide Empty Days". A day with nothing on it has a line saying so, as
// on the Mac.
//
// The rows are the SwiftUI ones (`AgendaRowView`), hosted in the cells,
// and so are the headers, which keeps the two on the same margin.
//
// A hold lifts a row, as on a list's page, and here the drop is a day
// (`spec/ios-dnd-plan.md` "The Calendar"): the day under the finger is
// filled with the selection's colour, and letting go there moves the
// item's date to it, the clock time and length kept (`AgendaDrop`, the
// Mac's rule). The lift is the dnd package's (`DndTouchLift`); the
// rows have no menu on a hold.

import MonoplanCore
import MonoplanDndTouch
import SwiftUI
import UIKit

struct AgendaCollection: UIViewControllerRepresentable {
    let groups: [AgendaGroup]
    let model: AppModel
    /// The page's count of taps on its "Today" button: a new value
    /// scrolls the list back to Today.
    let todayJumps: Int
    /// The page's `openItem`: the hosted rows do not inherit the
    /// SwiftUI environment, so it is handed to them.
    let openItem: (ItemRef) -> Void
    let refresh: () -> Void
    /// Told the day (`YYYY-MM-DD`) at the top of the page, each time
    /// the scroll crosses into another.
    let topDayChanged: (String) -> Void

    func makeUIViewController(context: Context) -> AgendaCollectionController {
        let controller = AgendaCollectionController(model: model)
        controller.reschedule = { [model] in model.reschedule($0, to: $1) }
        controller.openItem = openItem
        controller.refresh = refresh
        controller.topDayChanged = topDayChanged
        controller.todayJumps = todayJumps
        controller.show(groups)
        return controller
    }

    func updateUIViewController(_ controller: AgendaCollectionController, context: Context) {
        controller.openItem = openItem
        controller.refresh = refresh
        controller.topDayChanged = topDayChanged
        controller.show(groups)
        if controller.todayJumps != todayJumps {
            controller.todayJumps = todayJumps
            controller.scrollToToday()
        }
    }
}

final class AgendaCollectionController: UICollectionViewController, DndTouchLiftDelegate {
    /// A cell: an agenda row, by its day and its key within the day,
    /// or the line a day has when nothing is on it.
    private enum Item: Hashable {
        case row(day: String, key: String)
        case nothing(day: String)
    }

    private typealias Snapshot = NSDiffableDataSourceSnapshot<String, Item>

    private let model: AppModel
    var openItem: (ItemRef) -> Void = { _ in }
    var refresh: () -> Void = {}
    var topDayChanged: (String) -> Void = { _ in }
    /// A row was let go on a day (`YYYY-MM-DD`). False when that
    /// writes nothing.
    var reschedule: (AgendaEntry, String) -> Bool = { _, _ in false }
    /// The day last reported (`YYYY-MM-DD`).
    private var topDay: String?
    /// The last "Today" tap acted on.
    var todayJumps = 0

    private var dataSource: UICollectionViewDiffableDataSource<String, Item>!
    /// What is shown, as it was handed over.
    private var shown: [AgendaGroup]?
    private var entries: [Item: AgendaEntry] = [:]
    /// Each shown day's header.
    private var titles: [String: String] = [:]
    /// Today's section and the ones of the days after it: their headers
    /// are not in the secondary colour of a day gone by (Overdue's is red, as Today's).
    private var today: String?
    private var upcoming: Set<String> = []
    /// The rows with a line under them: every row of a day but its
    /// last.
    private var divided: Set<Item> = []
    /// The section the page opens on and "Today" comes back to:
    /// Overdue's when it is there (it sits right above Today's), else
    /// Today's.
    private var anchor: String?

    /// The Overdue section's identifier, where a day's date is for the
    /// others.
    private static let overdue = "overdue"

    /// The margin a header and a row keep from the sides of the page.
    private static let margin: CGFloat = 20

    /// The page is still to be put on Today: set by the first rows,
    /// cleared once the page has appeared or a finger is on it. While
    /// it is set every layout pass puts Today's header back at the
    /// top, which is what absorbs the bar insets settling during the
    /// push.
    private var anchoring = false

    /// The hold that lifts a row to be let go on another day.
    private var lift: DndTouchLift?
    /// The row in the air.
    private var lifted: (item: Item, row: AgendaEntry)?
    /// The day the lifted row would go to: the one under the finger.
    private var dropDay: String?
    /// The fill on that day, a wash over its header and rows.
    private let dayFill = UIView()
    /// The row drawn faint where it was: the lifted one, and after a
    /// drop that moved it, until the days come back without it there.
    private var faint: Item?
    private let tick = UISelectionFeedbackGenerator()
    /// A lifted row's look where it was.
    private static let faintAlpha: CGFloat = 0.3

    init(model: AppModel) {
        self.model = model
        // The grouped appearance, not the plain one: plain pins a
        // day's header under the bar, and a pinned header's frame
        // moves with the scroll, which `todayOffset` reads. The cells
        // clear the grouped ground, so the list looks plain.
        var list = UICollectionLayoutListConfiguration(appearance: .grouped)
        list.headerMode = .supplementary
        list.headerTopPadding = 0
        list.backgroundColor = .systemBackground
        // The line between two rows of a day is the cell's own
        // (`divided`): the system's would also rule a day off above
        // and below.
        list.showsSeparators = false
        super.init(collectionViewLayout: UICollectionViewCompositionalLayout.list(using: list))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not built from a nib") }

    override func viewDidLoad() {
        super.viewDidLoad()
        collectionView.allowsSelection = false
        // The bottom bar sits over every page; the last row scrolls
        // clear of it (`HomeView`'s content margin, which does not
        // reach a UIKit scroll view).
        collectionView.contentInset.bottom = BottomBar.clearance
        collectionView.verticalScrollIndicatorInsets.bottom = BottomBar.clearance

        let pull = UIRefreshControl()
        pull.addAction(UIAction { [weak self, weak pull] _ in
            self?.refresh()
            // The read has no completion to wait on; it is a local
            // one, done well inside this.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { pull?.endRefreshing() }
        }, for: .valueChanged)
        collectionView.refreshControl = pull

        dayFill.isUserInteractionEnabled = false
        dayFill.isHidden = true
        dayFill.layer.cornerRadius = DndTouchLift.targetCorner
        dayFill.layer.cornerCurve = .continuous
        // Over the headers and the rows, as a wash: behind them it is
        // covered by the list's own ground for a section.
        dayFill.layer.zPosition = 100
        collectionView.addSubview(dayFill)
        let lift = DndTouchLift(scrollView: collectionView)
        lift.delegate = self
        self.lift = lift

        let cell = UICollectionView.CellRegistration<UICollectionViewListCell, Item> { [unowned self] cell, _, item in
            cell.backgroundConfiguration = .clear()
            cell.contentView.alpha = item == faint ? Self.faintAlpha : 1
            guard let row = entries[item] else {
                // The Mac's empty line: italic, in the tertiary colour.
                cell.contentConfiguration = UIHostingConfiguration {
                    Text("Nothing scheduled")
                        .italic()
                        .foregroundStyle(.tertiary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .margins(.horizontal, Self.margin)
                .margins(.vertical, 4)
                .minSize(height: 32)
                return
            }
            let divided = divided.contains(item)
            // The insets and the minimum height `itemListRow` gives a
            // row in a SwiftUI list (the row's own minimum is under
            // these margins).
            cell.contentConfiguration = UIHostingConfiguration {
                AgendaRowView(row: row)
                    .environmentObject(model)
                    .environment(\.openItem) { [weak self] in self?.openItem($0) }
                    // A hold is the row's lift.
                    .environment(\.rowMenuOff, true)
            }
            .margins(.vertical, ItemRowMetrics.inset)
            .margins(.horizontal, Self.margin)
            .minSize(height: ItemRowMetrics.minHeight)
            .background {
                if divided {
                    Divider()
                        .padding(.horizontal, Self.margin)
                        .frame(maxHeight: .infinity, alignment: .bottom)
                }
            }
        }
        let header = UICollectionView.SupplementaryRegistration<UICollectionViewListCell>(
            elementKind: UICollectionView.elementKindSectionHeader
        ) { [unowned self] header, _, indexPath in
            setTitle(of: header, section: indexPath.section)
        }
        dataSource = UICollectionViewDiffableDataSource(collectionView: collectionView) { view, indexPath, item in
            view.dequeueConfiguredReusableCell(using: cell, for: indexPath, item: item)
        }
        dataSource.supplementaryViewProvider = { view, _, indexPath in
            view.dequeueConfiguredReusableSupplementary(using: header, for: indexPath)
        }
        if let shown {
            self.shown = nil
            show(shown)
        }
    }

    /// Show these days, each as it comes: the page has already left
    /// out the ones it does not show.
    func show(_ groups: [AgendaGroup]) {
        guard groups != shown else { return }
        shown = groups
        // Before the view has loaded there is nothing to fill;
        // `viewDidLoad` comes back here.
        guard isViewLoaded else { return }

        var snapshot = Snapshot()
        var entries: [Item: AgendaEntry] = [:]
        var titles: [String: String] = [:]
        var anchor: String?
        // `YYYY-MM-DD` sorts as the days do.
        let today = groups.first { $0.today && !$0.overdue }?.day
        var upcoming: Set<String> = []
        func append(_ rows: [AgendaEntry], to section: String) {
            for row in rows {
                let item = Item.row(day: section, key: row.key)
                guard entries[item] == nil else { continue }
                entries[item] = row
                snapshot.appendItems([item], toSection: section)
            }
        }
        for day in groups {
            if day.overdue {
                // The engine's Overdue group, right above Today's.
                guard !day.rows.isEmpty, titles[Self.overdue] == nil else { continue }
                titles[Self.overdue] = String(localized: "Overdue")
                anchor = Self.overdue
                snapshot.appendSections([Self.overdue])
                append(day.rows, to: Self.overdue)
                continue
            }
            // A diffable snapshot traps on a repeated identifier.
            guard titles[day.day] == nil else { continue }
            if day.today, anchor == nil { anchor = day.day }
            titles[day.day] = AgendaView.title(for: day)
            if let today, day.day > today { upcoming.insert(day.day) }
            snapshot.appendSections([day.day])
            if day.rows.isEmpty {
                snapshot.appendItems([.nothing(day: day.day)], toSection: day.day)
            }
            append(day.rows, to: day.day)
        }
        var divided: Set<Item> = []
        for section in snapshot.sectionIdentifiers {
            divided.formUnion(snapshot.itemIdentifiers(inSection: section).dropLast())
        }
        // Same row, new content or a line gained or lost: the cell is
        // told to redraw.
        snapshot.reconfigureItems(snapshot.itemIdentifiers.filter { item in
            guard let old = self.entries[item] else { return false }
            return old != entries[item] || self.divided.contains(item) != divided.contains(item)
        })

        let first = self.entries.isEmpty && self.titles.isEmpty
        // Where the page is, to put it back there if the days above
        // change under it (a filter ticked): the day under the bar and
        // how far into it, or the opening place if it has not left it.
        let old = dataSource.snapshot()
        let place = first || anchoring || view.window == nil ? nil : topPlace()
        let rested = todayOffset().map { abs(collectionView.contentOffset.y - $0) <= 1 } ?? true
        let moved = place.map { place in
            old.sectionIdentifiers != snapshot.sectionIdentifiers
                || Self.items(above: place.id, in: old) != Self.items(above: place.id, in: snapshot)
        } ?? false
        self.today = today
        self.upcoming = upcoming
        self.entries = entries
        self.divided = divided
        self.titles = titles
        self.anchor = anchor
        // Not animated when the page is to be put back: the rows would
        // slide one way and the offset jump the other.
        // A dropped row has left where it was, or the days say it
        // stays: it is drawn in full again.
        if lift?.isLifting != true { setFaint(nil) }
        dataSource.apply(snapshot, animatingDifferences: !first && view.window != nil && !moved)
        if moved, let place { restore(place, rested: rested, in: snapshot) }
        // A header that stayed keeps its view; its words may have
        // changed (midnight moves "Today").
        let kind = UICollectionView.elementKindSectionHeader
        for indexPath in collectionView.indexPathsForVisibleSupplementaryElements(ofKind: kind) {
            if let header = collectionView.supplementaryView(forElementKind: kind, at: indexPath) as? UICollectionViewListCell {
                setTitle(of: header, section: indexPath.section)
            }
        }
        if first, anchor != nil {
            anchoring = true
            view.setNeedsLayout()
        }
    }

    /// The rows in the sections above this one.
    private static func items(above id: String, in snapshot: Snapshot) -> Int? {
        guard let index = snapshot.indexOfSection(id) else { return nil }
        return snapshot.sectionIdentifiers[..<index].reduce(0) { $0 + snapshot.numberOfItems(inSection: $1) }
    }

    /// The section under the bar and how far the bar's edge is into
    /// it, from the top of its header.
    private func topPlace() -> (id: String, delta: CGFloat)? {
        guard let section = topSection(), let id = dataSource.sectionIdentifier(for: section),
              let header = collectionView.collectionViewLayout.layoutAttributesForSupplementaryView(
                  ofKind: UICollectionView.elementKindSectionHeader, at: IndexPath(item: 0, section: section)
              )
        else { return nil }
        let top = collectionView.contentOffset.y + collectionView.adjustedContentInset.top
        return (id, max(0, top - header.frame.minY))
    }

    /// After the days changed (a filter ticked): the page back where
    /// it was, the web's rule (`spec/calendar-plan.md` "Hide Past
    /// Days"). A page that had not left its opening place stays on it.
    /// Otherwise the day that was under the bar is again, as far in as
    /// it was; when that day is gone, the next day left, at its
    /// header (Overdue's when that day is Today and Overdue is above
    /// it), or the last day when none follows. Rows measured as the
    /// offset moves can shift the header, so it is put there until it
    /// holds.
    private func restore(_ place: (id: String, delta: CGFloat), rested: Bool, in snapshot: Snapshot) {
        var target = place
        if rested || place.id == Self.overdue && snapshot.indexOfSection(place.id) == nil {
            guard let anchor else { return }
            target = (anchor, 0)
        } else if snapshot.indexOfSection(place.id) == nil {
            let days = snapshot.sectionIdentifiers.filter { $0 != Self.overdue }
            guard let next = days.first(where: { $0 > place.id }) ?? days.last else { return }
            target = (next == today ? anchor ?? next : next, 0)
        }
        for _ in 0..<4 {
            collectionView.layoutIfNeeded()
            guard let y = offset(of: target.id, delta: target.delta),
                  abs(collectionView.contentOffset.y - y) > 0.5
            else { break }
            collectionView.contentOffset.y = y
        }
    }

    private func setTitle(of header: UICollectionViewListCell, section: Int) {
        let id = dataSource.sectionIdentifier(for: section)
        let title = id.flatMap { titles[$0] } ?? ""
        // Today's and Overdue's in red, a day to come in the body's
        // colour, a day gone by in the secondary.
        let color: Color =
            if let id, id == today || id == Self.overdue { .red }
            else if let id, upcoming.contains(id) { .primary } else { .secondary }
        header.backgroundConfiguration = .clear()
        // The Mac's header: the body's size, with a line under it, the rows' own hairline, 5 pt below the
        // text.
        header.contentConfiguration = UIHostingConfiguration {
            VStack(alignment: .leading, spacing: 5) {
                Text(verbatim: title)
                    .foregroundStyle(color)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityAddTraits(.isHeader)
                Divider()
            }
        }
        .margins(.horizontal, Self.margin)
        .margins(.top, 16)
        .margins(.bottom, 0)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        if anchoring { putTodayAtTop() }
        reportTopDay()
        placeDayFill()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        lift?.cancel()
    }

    // MARK: A row let go on another day

    /// What a hold lifts: a row a drop would move (`AgendaDrop`), so
    /// not a closed task; and a span by its first day's row alone,
    /// since a move is of its start.
    private func lifts(_ row: AgendaEntry) -> Bool {
        if let span = row.span, span.day > 1 { return false }
        guard let when = row.when, when.count >= 10 else { return false }
        return !(row.state.isClosed && !row.event)
    }

    func dndTouchLift(_ lift: DndTouchLift, viewToLiftAt point: CGPoint) -> UIView? {
        guard let indexPath = collectionView.indexPathForItem(at: point),
              let item = dataSource.itemIdentifier(for: indexPath), let row = entries[item], lifts(row),
              let cell = collectionView.cellForItem(at: indexPath)
        else { return nil }
        anchoring = false
        lifted = (item, row)
        tick.prepare()
        return cell
    }

    func dndTouchLift(_ lift: DndTouchLift, movedTo point: CGPoint) {
        guard let lifted else { return }
        // After the card has its picture of the row.
        if faint != lifted.item { setFaint(lifted.item) }
        let day = day(at: point)
        guard day != dropDay else { return }
        // Not for the first day found, which is the row's own.
        if dropDay != nil || day == nil { tick.selectionChanged() }
        dropDay = day
        placeDayFill()
    }

    func dndTouchLift(_ lift: DndTouchLift, endedAt point: CGPoint, cancelled: Bool) -> CGRect? {
        guard let lifted else { return nil }
        let day = cancelled ? nil : dropDay
        self.lifted = nil
        dropDay = nil
        placeDayFill()
        if let day, reschedule(lifted.row, day) {
            // The card is set down where it is, and the row stays
            // faint until the days come back with it on its new one
            // (`show`), or for a moment if they never do.
            let item = lifted.item
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                guard let self, faint == item, self.lifted == nil else { return }
                setFaint(nil)
            }
            return nil
        }
        // Nothing moves: the card goes back to its row.
        setFaint(nil)
        return dataSource.indexPath(for: lifted.item)
            .flatMap { collectionView.layoutAttributesForItem(at: $0)?.frame }
    }

    private func setFaint(_ item: Item?) {
        guard item != faint else { return }
        let old = faint
        faint = item
        for changed in [old, item].compactMap({ $0 }) {
            guard let indexPath = dataSource.indexPath(for: changed) else { continue }
            collectionView.cellForItem(at: indexPath)?.contentView.alpha = changed == item ? Self.faintAlpha : 1
        }
    }

    /// The day whose section is at `point`; nil over Overdue, which is
    /// no day to move to, and off the days.
    private func day(at point: CGPoint) -> String? {
        let line = CGRect(x: 0, y: point.y, width: collectionView.bounds.width, height: 1)
        guard let section = collectionView.collectionViewLayout.layoutAttributesForElements(in: line)?
            .map(\.indexPath.section).min(),
            let id = dataSource.sectionIdentifier(for: section), id != Self.overdue
        else { return nil }
        return id
    }

    /// Put the fill behind the day a drop would go to: its header's
    /// text and its rows (or its empty line), in from the page's sides
    /// as a picked row's fill is.
    private func placeDayFill() {
        guard let dropDay, let section = dataSource?.snapshot().indexOfSection(dropDay) else {
            dayFill.isHidden = true
            return
        }
        let layout = collectionView.collectionViewLayout
        guard let header = layout.layoutAttributesForSupplementaryView(
            ofKind: UICollectionView.elementKindSectionHeader, at: IndexPath(item: 0, section: section))
        else {
            dayFill.isHidden = true
            return
        }
        var frame = header.frame
        let count = collectionView.numberOfItems(inSection: section)
        if count > 0, let last = layout.layoutAttributesForItem(at: IndexPath(item: count - 1, section: section)) {
            frame = frame.union(last.frame)
        }
        // The header's room above its text is the gap to the day
        // before: most of it stays clear.
        let gap: CGFloat = 10
        frame.origin.y += gap
        frame.size.height -= gap
        dayFill.backgroundColor = DndTouchLift.targetFill(tint: collectionView.tintColor)
        // Outlined too, as the web's and the Mac's target day.
        dayFill.layer.borderWidth = 1.5
        dayFill.layer.borderColor = collectionView.tintColor.resolvedColor(with: traitCollection).cgColor
        dayFill.frame = frame.insetBy(dx: 8, dy: 0)
        dayFill.isHidden = false
        collectionView.bringSubviewToFront(dayFill)
    }

    /// The day right under the bar, for the page's title and a
    /// capture's date: the section of whatever is laid out there,
    /// Today for Overdue. Read a little under the bar's edge, so a
    /// header resting exactly on it (Today's, as the page opens) is
    /// the one found and not the row above it. A scroll lays the view
    /// out, so this runs as it moves; the page hears only of a change,
    /// and after the pass, since it sets SwiftUI state.
    private func reportTopDay() {
        guard let section = topSection(),
            let id = dataSource?.sectionIdentifier(for: section),
            let day = id == Self.overdue ? today : id
        else { return }
        guard day != topDay else { return }
        topDay = day
        DispatchQueue.main.async { [weak self] in self?.topDayChanged(day) }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        // The bars have settled: once more, then the scroll is the
        // user's.
        DispatchQueue.main.async { [weak self] in
            guard let self, anchoring else { return }
            putTodayAtTop()
            anchoring = false
        }
    }

    override func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        anchoring = false
    }

    /// The section laid out right under the bar.
    private func topSection() -> Int? {
        let top = collectionView.contentOffset.y + collectionView.adjustedContentInset.top
        let line = CGRect(x: 0, y: top + 2, width: collectionView.bounds.width, height: 1)
        return collectionView.collectionViewLayout.layoutAttributesForElements(in: line)?
            .map(\.indexPath.section).min()
    }

    /// The "Today" button: scroll back to Today's header (Overdue's,
    /// when it is there), animated.
    func scrollToToday() {
        guard isViewLoaded, let y = todayOffset() else { return }
        anchoring = false
        guard abs(collectionView.contentOffset.y - y) > 0.5 else { return }
        collectionView.setContentOffset(CGPoint(x: collectionView.contentOffset.x, y: y), animated: true)
    }

    /// The scroll to Today has come to rest. Rows measured on the way
    /// can have moved the header from where it was aimed at, so it is
    /// put in place once more.
    override func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
        putTodayAtTop()
    }

    /// The offset that has the top of Today's header (Overdue's, when
    /// it is there) at the top of the page, under the bar, so nothing
    /// of the day before shows.
    private func todayOffset() -> CGFloat? {
        anchor.flatMap { offset(of: $0, delta: 0) }
    }

    /// The offset that has this section under the bar, `delta` in
    /// from the top of its header.
    private func offset(of id: String, delta: CGFloat) -> CGFloat? {
        guard let section = dataSource.snapshot().indexOfSection(id),
              let header = collectionView.collectionViewLayout.layoutAttributesForSupplementaryView(
                  ofKind: UICollectionView.elementKindSectionHeader, at: IndexPath(item: 0, section: section)
              )
        else { return nil }
        let inset = collectionView.adjustedContentInset
        // Not past the end: a page shorter than the screen from Today
        // on rests on its last row.
        let end = collectionView.contentSize.height + inset.bottom - collectionView.bounds.height
        return max(-inset.top, min(header.frame.minY - inset.top + delta, end))
    }

    /// Put Today's header at the top of the page. Moving the offset
    /// lays the view out again, which comes back here (while
    /// `anchoring`) until it holds.
    private func putTodayAtTop() {
        guard let y = todayOffset() else { return }
        if abs(collectionView.contentOffset.y - y) > 0.5 {
            collectionView.contentOffset.y = y
        }
    }
}
