// The filter button of a page over every workspace: "All Workspaces",
// then a check per open workspace (Personal first), any number at once;
// the menu stays open while checks change. Tinted while narrowed, as
// the Calendar's is. The Inbox's and the Files page's: each keeps its
// own filter as a device preference, in the form `AppModel.inboxPicked`
// reads. The Files page's menu also has its orders, above the filter
// (`sort`); the filter is there only with more than one workspace open,
// and the tint speaks for it alone, since an order hides nothing.

import MonoplanCore
import SwiftUI

struct WorkspaceFilterMenu: View {
    @EnvironmentObject private var model: AppModel
    /// The filter as stored: doc ids, comma-separated; empty is every
    /// workspace.
    @Binding var stored: String
    /// The Files page's order; nil on a page with one of its own.
    var sort: Binding<FileSort>? = nil

    var body: some View {
        let picked = model.inboxPicked(stored)
        let narrowed = !picked.isEmpty
        let filters = model.doneWorkspaceOptions.count > 1
        Menu {
            if let sort {
                Section("Sort By") {
                    order(.added, Text("Date Added"), in: sort)
                    order(.name, Text("Name"), in: sort)
                    order(.size, Text("Size"), in: sort)
                }
            }
            if filters { filter(picked) }
        } label: {
            Image(systemName: "line.3.horizontal.decrease")
                .fontWeight(narrowed ? .semibold : .regular)
                .foregroundStyle(narrowed ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
        }
        .menuActionDismissBehavior(.disabled)
        .accessibilityLabel(sort == nil ? Text("Filter") : Text("Sort and Filter"))
        .accessibilityValue(
            !filters ? ""
                : narrowed
                ? model.doneWorkspaceOptions.filter { picked.contains($0.docId) }.map(\.name)
                    .formatted(.list(type: .and))
                : String(localized: "All Workspaces"))
    }

    /// One order: checked while in use, when it also says which way it
    /// goes, and picking it again turns it round.
    private func order(_ key: FileSort.Key, _ name: Text, in sort: Binding<FileSort>) -> some View {
        let now = sort.wrappedValue
        return Toggle(isOn: Binding(get: { now.key == key }, set: { _ in sort.wrappedValue = now.picking(key) })) {
            name
            if now.key == key { way(now) }
        }
    }

    private func way(_ sort: FileSort) -> Text {
        switch sort.key {
        case .name, .workspace: sort.ascending ? Text("A to Z") : Text("Z to A")
        case .added: sort.ascending ? Text("Oldest First") : Text("Newest First")
        case .size: sort.ascending ? Text("Smallest First") : Text("Largest First")
        }
    }

    @ViewBuilder
    private func filter(_ picked: [String]) -> some View {
        Section {
            Toggle(isOn: Binding(get: { picked.isEmpty }, set: { _ in stored = "" })) {
                Text("All Workspaces")
            }
        } header: {
            if sort != nil { Text("Workspaces") }
        }
        Section {
            ForEach(model.doneWorkspaceOptions) { workspace in
                Toggle(isOn: Binding(
                    get: { picked.contains(workspace.docId) },
                    set: { _ in stored = model.inboxFilterToggling(workspace.docId, in: stored) }
                )) {
                    Text(verbatim: workspace.name)
                }
            }
        }
    }
}
