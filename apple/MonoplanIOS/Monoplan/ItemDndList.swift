// A page's item rows as a list of our own (`spec/ios-dnd-plan.md`):
// `MonoplanDndTouch`'s `DndTouchListView`, the Mac's and the web's
// drag-and-drop list under a finger, in place of SwiftUI's `List`. A
// hold lifts a row and the rows part to show where it would land; a
// short swipe to the left picks a row, which is the way into
// selecting. A hold opens no menu here: what the rows' menu did is
// done to picked rows, from the bar selecting brings up.
//
// The rows are the SwiftUI rows the page had (`ItemRowView` in an
// `ItemLink`), one hosted in each row of the list, all one height.

import MonoplanCore
import MonoplanDndTouch
import SwiftUI
import UIKit

struct ItemDndList<Row: View>: UIViewRepresentable {
    /// The rows, in order.
    let ids: [String]
    /// False: rows are picked, and none moves
    /// (the Inbox, which is in arrival order).
    var reorders = true
    /// False: no swipe picks a row (Done, which has no selecting).
    var picks = true
    /// A hold opens the row's menu. Only where the hold is not the
    /// drag's (`reorders` false).
    var menus = false
    /// Whether any row has a line under its text: every row is then
    /// tall enough for one (`ItemDndList.rowHeight`).
    var sublines = false
    /// Rows that head the ones after them, by key, with their words:
    /// the one in force joins the page's bar
    /// (`DndTouchListView.setHeaders`). Their row is `ItemHeaderRow`.
    var headers: [String: String] = [:]
    @Binding var selecting: Bool
    @Binding var selection: Set<String>
    /// A row to scroll into view, and the word back that it is.
    var reveal: String? = nil
    /// Mark that row until the list is next touched ("Show in List").
    var mark = false
    var revealed: () -> Void = {}
    var refresh: () -> Void = {}
    /// Rows were dropped in a new place: `ids`, in list order, as one
    /// run directly above `before` (nil: at the end).
    var move: (_ ids: [String], _ before: String?) -> Void = { _, _ in }
    @ViewBuilder let row: (String) -> Row

    @EnvironmentObject private var model: AppModel
    @Environment(\.openItem) private var openItem
    @Environment(\.duplicatesStarred) private var duplicatesStarred
    /// Read so a change of text size lays the rows out again.
    @Environment(\.dynamicTypeSize) private var typeSize

    /// The one height a page's rows have: `ItemRowMetrics`' insets
    /// round a line of text at the size in use, and round the line
    /// under it too when the page has any, never under its minimum.
    static func rowHeight(sublines: Bool) -> CGFloat {
        var text = UIFont.preferredFont(forTextStyle: .body).lineHeight
        if sublines {
            text += ItemRowMetrics.lineGap + UIFont.preferredFont(forTextStyle: .footnote).lineHeight
        }
        return max(ItemRowMetrics.minHeight, (text + 2 * ItemRowMetrics.inset).rounded(.up))
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> DndTouchListView {
        let list = DndTouchListView()
        list.dataSource = context.coordinator
        list.delegate = context.coordinator
        update(list, context.coordinator)
        return list
    }

    func updateUIView(_ list: DndTouchListView, context: Context) {
        context.coordinator.parent = self
        update(list, context.coordinator)
    }

    private func update(_ list: DndTouchListView, _ coordinator: Coordinator) {
        list.model.config.reorder = reorders
        list.model.config.drag = reorders
        if list.picks != picks { list.picks = picks }
        // Home's bar floats over the list's foot. Selecting puts the
        // system's toolbar there instead, which the safe area counts.
        list.footClearance = selecting ? 0 : BottomBar.clearance
        list.itemHeight = Self.rowHeight(sublines: sublines)
        list.setOrder(ids)
        list.setHeaders(headers, band: ItemHeaderRow.band, foot: ItemHeaderRow.foot, margin: 20)
        list.setSelectedKeys(selection)
        list.setSelecting(selecting)
        // The rows on screen are told again whatever changed: what a
        // row says is SwiftUI's to compare.
        list.reloadContent()
        if let reveal, list.reveal(reveal, mark: mark) {
            DispatchQueue.main.async { coordinator.parent.revealed() }
        }
    }

    /// One row's content, with what a row reads from the page around
    /// it: hosted views do not inherit the page's environment.
    fileprivate func content(_ id: String) -> UIHostingConfiguration<AnyView, EmptyView> {
        UIHostingConfiguration {
            AnyView(
                row(id)
                    .environmentObject(model)
                    .environment(\.openItem, openItem)
                    .environment(\.duplicatesStarred, duplicatesStarred)
                    .environment(\.rowMenuOff, !menus)
            )
        }
        // `itemListRow`'s insets, as the calendar's rows have them.
        .margins(.vertical, headers[id] != nil ? 0 : ItemRowMetrics.inset)
        .margins(.horizontal, 20)
    }

    @MainActor
    final class Coordinator: DndTouchListDataSource, DndTouchListDelegate {
        var parent: ItemDndList

        init(_ parent: ItemDndList) { self.parent = parent }

        func dndTouchListMakeContent(_ list: DndTouchListView) -> UIView {
            UIHostingConfiguration { AnyView(EmptyView()) }.makeContentView()
        }

        func dndTouchList(_ list: DndTouchListView, configure content: UIView, for key: String) {
            (content as? (UIView & UIContentView))?.configuration = parent.content(key)
        }

        func dndTouchList(_ list: DndTouchListView, didMove move: DndMove) {
            parent.move(move.keys, move.before)
        }

        func dndTouchList(_ list: DndTouchListView, didSelect keys: Set<String>) {
            parent.selection = keys
            // The first pick, by a swipe, is the way into selecting.
            if !parent.selecting, !keys.isEmpty {
                withAnimation { parent.selecting = true }
            }
        }

        func dndTouchListDidPullToRefresh(_ list: DndTouchListView) {
            parent.refresh()
        }
    }
}

/// A header among the rows (`ItemDndList.headers`), as the calendar's
/// days have theirs: the body's size over a hairline, at the foot of
/// its row so the rest of the row is the gap to the rows above.
struct ItemHeaderRow: View {
    let title: String

    private static let gap: CGFloat = 5

    /// Under the text: the gap and the hairline.
    static let foot: CGFloat = gap + 0.5

    /// The part of the row that is not gap: the text and what is under
    /// it, and as much air above as a row has.
    static var band: CGFloat {
        (ItemRowMetrics.inset + UIFont.preferredFont(forTextStyle: .body).lineHeight + foot).rounded(.up)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Self.gap) {
            Text(verbatim: title)
                .lineLimit(1)
                .accessibilityAddTraits(.isHeader)
            Divider()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
    }
}
