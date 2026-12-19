// An item's title as a row shows it. A title may be empty (the web
// makes an item from a date or notes alone): nothing stored says
// "Untitled", each place that draws a title says it for itself.

import SwiftUI

enum ItemTitle {
    /// What stands for an empty title.
    static var untitled: String { String(localized: "Untitled") }

    /// The title as plain words, where there is no ink to mute (a
    /// menu's line, the menu bar).
    static func shown(_ title: String) -> String {
        title.isEmpty ? untitled : title
    }
}

/// An item's title where a row or a page draws it: the title, or
/// "Untitled" in secondary ink whatever the row's own ink is.
struct ItemTitleText: View {
    let title: String
    @Environment(\.onSelection) private var onSelection

    init(_ title: String) {
        self.title = title
    }

    var body: some View {
        if title.isEmpty {
            Text(verbatim: ItemTitle.untitled).foregroundStyle(Color.ink(.textSecondary, onSelection: onSelection))
        } else {
            Text(verbatim: title)
        }
    }
}
