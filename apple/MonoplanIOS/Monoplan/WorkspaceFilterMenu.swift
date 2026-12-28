// The filter button of a page over every workspace: "All Workspaces",
// then a check per open workspace (Personal first), any number at once;
// the menu stays open while checks change. Tinted while narrowed, as
// the Calendar's is. The Inbox's and the Files page's: each keeps its
// own filter as a device preference, in the form `AppModel.inboxPicked`
// reads, and shows the button only with more than one workspace open.

import SwiftUI

struct WorkspaceFilterMenu: View {
    @EnvironmentObject private var model: AppModel
    /// The filter as stored: doc ids, comma-separated; empty is every
    /// workspace.
    @Binding var stored: String

    var body: some View {
        let picked = model.inboxPicked(stored)
        let narrowed = !picked.isEmpty
        Menu {
            Toggle(isOn: Binding(get: { !narrowed }, set: { _ in stored = "" })) {
                Text("All Workspaces")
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
        } label: {
            Image(systemName: "line.3.horizontal.decrease")
                .fontWeight(narrowed ? .semibold : .regular)
                .foregroundStyle(narrowed ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
        }
        .menuActionDismissBehavior(.disabled)
        .accessibilityLabel("Filter")
        .accessibilityValue(
            narrowed
                ? model.doneWorkspaceOptions.filter { picked.contains($0.docId) }.map(\.name)
                    .formatted(.list(type: .and))
                : String(localized: "All Workspaces"))
    }
}
