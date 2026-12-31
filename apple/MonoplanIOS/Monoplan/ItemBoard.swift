// A list as a board (`spec/board.md` "Client (iOS)",
// `spec/ios-dnd-plan.md` "The board"): `MonoplanDndTouch`'s
// `DndTouchBoardView`, five lanes of cards, one in view at a time with
// the edges of its neighbours showing. A swipe sideways goes from lane
// to lane. A hold lifts a card, as a list's row: let go in its lane it
// is a reorder, in another it takes that lane's state, and held at the
// screen's edge the board goes on to the next lane. No selecting, and
// no menu on a hold.
//
// A card is the SwiftUI `BoardCardView`, hosted as a list's rows are
// (`ItemDndList`).

import MonoplanCore
import MonoplanDndTouch
import SwiftUI
import UIKit

/// The board's lanes, left to right. Done is the last, and is not a
/// state a card is cancelled into: a cancelled card sits there too.
enum BoardLanes {
    static let states: [ItemState] = [.backlog, .todo, .inProgress, .review, .done]

    /// A lane's id on the board: the web's name for it.
    static func id(_ state: ItemState) -> String {
        switch state {
        case .backlog: return "backlog"
        case .todo: return "todo"
        case .inProgress: return "in_progress"
        case .review: return "review"
        case .done, .cancelled: return "done"
        }
    }

    static func state(_ id: String) -> ItemState? {
        states.first { Self.id($0) == id }
    }

    /// The list's open items split by state, in the list's order, and
    /// its closed ones (newest first, as read).
    static func lanes(open: [Item], closed: [Item]) -> [DndTouchLane] {
        states.map { state in
            let cards = state == .done ? closed : open.filter { $0.state == state }
            return DndTouchLane(id: id(state), title: state.label, keys: cards.map(\.id), slots: state != .done)
        }
    }
}

struct ItemBoard<Card: View>: UIViewRepresentable {
    let lanes: [DndTouchLane]
    /// A card to bring into view, and the word back that it is.
    var reveal: String? = nil
    /// Mark that card until the board is next touched ("Show in List").
    var mark = false
    var revealed: () -> Void = {}
    var refresh: () -> Void = {}
    /// Cards were dropped in the lane `lane`, directly above its card
    /// `before` (nil: at its end).
    var move: (_ ids: [String], _ lane: ItemState, _ before: String?) -> Void = { _, _, _ in }
    /// The lane in view, told when the board goes up and whenever it
    /// comes to rest on another.
    var shown: (ItemState) -> Void = { _ in }
    @ViewBuilder let card: (String) -> Card

    @EnvironmentObject private var model: AppModel
    @Environment(\.openItem) private var openItem
    @Environment(\.duplicatesStarred) private var duplicatesStarred
    /// Read so a change of text size lays the cards out again.
    @Environment(\.dynamicTypeSize) private var typeSize

    /// A card's padding round its content, inside the card: less
    /// above and below than at its sides.
    static var padding: CGFloat { 12 }
    static var verticalPadding: CGFloat { 7 }
    /// The one height a board's cards have: two lines of the title.
    /// SwiftUI sets a line a little taller than the font's own line
    /// height (its leading, and rounding per line), and a card a point
    /// short shows one line: each line is rounded up, with a point
    /// over.
    static var cardHeight: CGFloat {
        let font = UIFont.preferredFont(forTextStyle: .body)
        let line = (font.lineHeight + max(font.leading, 0)).rounded(.up) + 1
        return 2 * line + 2 * verticalPadding
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> DndTouchBoardView {
        let board = DndTouchBoardView()
        board.dataSource = context.coordinator
        board.delegate = context.coordinator
        // Home's bar floats over the board's foot.
        board.footClearance = BottomBar.clearance
        update(board, context.coordinator)
        if let state = board.shownLaneId.flatMap(BoardLanes.state) { shown(state) }
        return board
    }

    func updateUIView(_ board: DndTouchBoardView, context: Context) {
        context.coordinator.parent = self
        update(board, context.coordinator)
    }

    private func update(_ board: DndTouchBoardView, _ coordinator: Coordinator) {
        board.cardHeight = Self.cardHeight
        board.setLanes(lanes)
        // The cards on screen are told again whatever changed: what a
        // card says is SwiftUI's to compare.
        board.reloadContent()
        if let reveal, board.reveal(reveal, mark: mark) {
            DispatchQueue.main.async { coordinator.parent.revealed() }
        }
    }

    /// One card's content, with what it reads from the page around
    /// it: hosted views do not inherit the page's environment.
    fileprivate func content(_ id: String) -> UIHostingConfiguration<AnyView, EmptyView> {
        UIHostingConfiguration {
            AnyView(
                card(id)
                    .environmentObject(model)
                    .environment(\.openItem, openItem)
                    .environment(\.duplicatesStarred, duplicatesStarred)
                    .environment(\.rowMenuOff, true)
            )
        }
        .margins(.vertical, Self.verticalPadding)
        // The card stands in from the lane's sides by the list's fill
        // inset (8 pt): its content, by the padding more.
        .margins(.horizontal, 8 + Self.padding)
    }

    @MainActor
    final class Coordinator: DndTouchBoardDataSource, DndTouchBoardDelegate {
        var parent: ItemBoard

        init(_ parent: ItemBoard) { self.parent = parent }

        func dndTouchBoardMakeContent(_ board: DndTouchBoardView) -> UIView {
            UIHostingConfiguration { AnyView(EmptyView()) }.makeContentView()
        }

        func dndTouchBoard(_ board: DndTouchBoardView, configure content: UIView, for key: String) {
            (content as? (UIView & UIContentView))?.configuration = parent.content(key)
        }

        func dndTouchBoard(_ board: DndTouchBoardView, didMove keys: [String], to lane: String, before: String?) {
            guard let state = BoardLanes.state(lane) else { return }
            parent.move(keys, state, before)
        }

        func dndTouchBoardDidPullToRefresh(_ board: DndTouchBoardView) {
            parent.refresh()
        }

        func dndTouchBoard(_ board: DndTouchBoardView, didShow lane: String) {
            guard let state = BoardLanes.state(lane) else { return }
            parent.shown(state)
        }
    }
}

/// One card: the checkbox, the title on two lines at most, and the
/// star. A tap on the box ticks, anywhere else opens the item's page.
/// A closed card's box does nothing: it is too easily hit by accident,
/// and a drag to another lane or the item's page reopens the item.
struct BoardCardView: View {
    let item: Item

    var body: some View {
        CheckboxRow(state: item.state, readOnly: item.state.isClosed) {
            ItemTitleText(item.text)
                .lineLimit(2)
                .truncationMode(.tail)
                .multilineTextAlignment(.leading)
                // Both lines, whatever height the row is offered.
                .fixedSize(horizontal: false, vertical: true)
                .foregroundStyle(item.state.isClosed ? .secondary : .primary)
        }
    }
}
