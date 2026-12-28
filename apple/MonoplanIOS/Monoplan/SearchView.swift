// Search, drawn over Home's navigation stack while the bottom bar's
// field has focus or text. It works as the web's Find does
// (spec/search.md; `Engine.find`): the built-in
// pages whose names match, then lists, then items, ranked across every
// open workspace, every word matching and the last one as a prefix.
// Unlike the web there is no default menu of pages (Home, behind the
// search, lists them): with nothing typed the page shows the items
// last opened on this device (`AppModel.recentItems`, at most eight,
// device-only), and is blank when there are none. A page or list
// result closes search and pushes it; an item
// result pushes the item's page, and the results are there again when
// it is left.

import MonoplanCore
import MonoplanCore
import SwiftUI

/// What a result that is not an item opens.
enum SearchPick {
    case page(HomePage)
    case list(ListRef)
}

struct SearchView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.openItem) private var openItem
    let query: String
    let pick: (SearchPick) -> Void

    private var trimmed: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// A built-in page: not a doc entity, so the index never has it and
    /// its label is matched here, with the index's own name rule.
    private struct BuiltIn: Identifiable {
        let title: String
        /// The page's symbol; nil is Starred, which has the web's star,
        /// or a page with a `catalog` glyph.
        let systemImage: String?
        let pick: SearchPick
        /// The web's glyph from the asset catalog, for pages that use
        /// one on Home (`CatalogIcon`).
        var catalog: String? = nil
        var id: String { title }
    }

    private var builtIns: [BuiltIn] {
        let all = [
            BuiltIn(title: String(localized: "Inbox"), systemImage: nil, pick: .page(.inbox), catalog: "Inbox"),
            BuiltIn(title: String(localized: "Starred"), systemImage: nil, pick: .page(.starred)),
            BuiltIn(title: String(localized: "Calendar"), systemImage: nil, pick: .page(.agenda), catalog: "Calendar"),
            BuiltIn(title: String(localized: "Map"), systemImage: "map", pick: .page(.map)),
            BuiltIn(title: String(localized: "Done"), systemImage: nil, pick: .page(.done), catalog: "Done"),
            BuiltIn(title: String(localized: "Bin"), systemImage: "trash", pick: .page(.bin)),
            // Search is the only way in, as on the Mac.
            BuiltIn(title: String(localized: "Files"), systemImage: nil, pick: .page(.files), catalog: "ListIcon-file"),
        ]
        return all.filter { matchesName(name: $0.title, query: trimmed) }
    }

    var body: some View {
        ZStack {
            Color(.systemGroupedBackground).ignoresSafeArea()
            if !trimmed.isEmpty {
                results
            } else if !model.recentItems.isEmpty {
                rows(pages: [], hits: model.recentItems) {
                    Text("Recent")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .textCase(nil)
                }
            }
        }
    }

    @ViewBuilder
    private var results: some View {
        let pages = builtIns
        // The hits of the query before this one stay up until this
        // one's arrive, so typing does not flicker; "no results" is
        // only said once the engine has answered for what is typed.
        let hits = model.searchHits
        if pages.isEmpty && hits.isEmpty {
            if let error = model.searchError {
                ContentUnavailableView(
                    "Search unavailable",
                    systemImage: "exclamationmark.triangle",
                    description: Text(error)
                )
            } else if model.searchedQuery == trimmed {
                ContentUnavailableView.search(text: trimmed)
            }
        } else {
            rows(pages: pages, hits: hits) {
                // The count is of the rows shown: pages and hits.
                let count = pages.count + hits.count
                HStack(alignment: .firstTextBaseline) {
                    Text("Search results")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                    Spacer(minLength: 8)
                    Text(count == 1 ? String(localized: "1 result") : String(localized: "\(count) results"))
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                .textCase(nil)
            }
        }
    }

    /// One section of rows under a header: the matching pages, then
    /// the hits (or the recent items, which are drawn as hits).
    private func rows<Header: View>(
        pages: [BuiltIn], hits: [FindHit], @ViewBuilder header: () -> Header
    ) -> some View {
        List {
            Section {
                ForEach(pages) { page in
                    Button { pick(page.pick) } label: {
                        Label {
                            Text(page.title)
                        } icon: {
                            if let catalog = page.catalog {
                                CatalogIcon(name: catalog)
                            } else if let symbol = page.systemImage {
                                Image(systemName: symbol)
                            } else {
                                StarIcon()
                            }
                        }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                }
                ForEach(hits, id: \.key) { hit in
                    Button { open(hit) } label: { SearchHitRow(hit: hit) }
                        .modifier(ItemRowMenu(ref: menuItem(hit), state: hit.state?.itemState ?? .backlog))
                }
            } header: {
                header()
            }
        }
        // Plain, so a row reads as a row rather than a tinted link.
        .buttonStyle(.plain)
        .listStyle(.insetGrouped)
        .scrollDismissesKeyboard(.interactively)
    }

    /// The item a hit's long-press menu acts on: none for a list, and
    /// none for a binned item, which the menu's actions do not fit.
    private func menuItem(_ hit: FindHit) -> ItemRef? {
        guard hit.kind == .item, !hit.isBinned else { return nil }
        return ItemRef(docId: hit.docId, itemId: hit.id, title: hit.title)
    }

    private func open(_ hit: FindHit) {
        switch hit.kind {
        case .item:
            openItem(ItemRef(docId: hit.docId, itemId: hit.id, title: hit.title))
        case .list:
            guard let docId = hit.docId ?? model.session?.primaryDocId else { return }
            pick(.list(ListRef(docId: docId, listId: hit.id, name: hit.title, icon: hit.icon)))
        }
    }
}

/// One result: a list under its icon, or an item under a checkbox that
/// mirrors its state (display only, as in the web's palette; the sheet
/// ticks). Underneath, where the result lives: the item's list, the
/// workspace when it is not Personal, and "Archived" for an archived
/// list or an item in one. A binned item is struck through.
private struct SearchHitRow: View {
    let hit: FindHit

    private var binned: Bool { hit.isBinned }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Group {
                switch hit.kind {
                case .item: ItemCheckbox(state: hit.state?.itemState ?? .backlog)
                case .list: ListGlyph(listId: hit.id, icon: hit.icon)
                }
            }
            .frame(minWidth: 24)
            VStack(alignment: .leading, spacing: ItemRowMetrics.lineGap) {
                // A list always has a name; an item may have no title.
                Group {
                    switch hit.kind {
                    case .item: ItemTitleText(hit.title)
                    case .list: Text(hit.title)
                    }
                }
                .strikethrough(binned)
                .foregroundStyle(binned ? .secondary : .primary)
                .itemTextSlot()
                if !note.isEmpty {
                    Text(note).itemSubline()
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .contentShape(Rectangle())
    }

    private var note: String {
        var parts = [NoList.display(hit.listName, listId: hit.listId), hit.docName].compactMap { $0 }
        if binned { parts.append(String(localized: "Bin")) }
        if hit.archived { parts.append(String(localized: "Archived")) }
        return ItemRowMetrics.subline(parts) ?? ""
    }
}
