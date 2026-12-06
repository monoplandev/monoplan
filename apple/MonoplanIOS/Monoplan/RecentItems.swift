// Which items were last opened on this device, for the search page's
// "Recent" rows (spec/search.md, "iOS"). A device's own record of where
// its person has been: `UserDefaults`, never a doc, nothing synced, and
// gone at sign-out. Only ids are kept; what a row says is read from the
// docs when it is shown (`AppModel.recentItems`).

import Foundation

enum RecentItemsStore {
    struct Entry: Equatable {
        let docId: String
        let itemId: String
    }

    private static let key = "recentItems"
    /// More than are shown, so binned or deleted ones leave a full
    /// list behind them.
    private static let kept = 20

    /// Newest first.
    static func load() -> [Entry] {
        let stored = UserDefaults.standard.array(forKey: key) as? [[String]] ?? []
        return stored.compactMap { $0.count == 2 ? Entry(docId: $0[0], itemId: $0[1]) : nil }
    }

    /// An item was opened: it goes first, once.
    static func note(docId: String, itemId: String) {
        let entry = Entry(docId: docId, itemId: itemId)
        var all = load()
        guard all.first != entry else { return }
        all.removeAll { $0 == entry }
        all.insert(entry, at: 0)
        UserDefaults.standard.set(all.prefix(kept).map { [$0.docId, $0.itemId] }, forKey: key)
    }

    static func clear() {
        UserDefaults.standard.removeObject(forKey: key)
    }
}
