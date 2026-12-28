// The Files page's workspace filter (spec/attachments.md "Files page";
// the web's `filesFilter.ts`): a popover under the toolbar's filter
// button, there while Files is shown and more than one workspace is
// open (`MainSplitViewController`), laid out as Done's
// (`DoneFilter.swift`) with the workspaces alone. Any number checked at
// once; none is every workspace.
//
// Device-local, kept in `UserDefaults` as the checked doc ids. The rows
// are all read whatever it says (`Engine.files`) and narrowed in
// `MainWindowModel` (`filesShown`), which has the state; this is the
// surface.

import SwiftUI

/// The filter's place in `UserDefaults`.
enum FilesFilterStore {
    private static let key = "MonoplanFilesFilter"

    static func load(from defaults: UserDefaults = .standard) -> [String] {
        defaults.stringArray(forKey: key) ?? []
    }

    static func save(_ docIds: [String], to defaults: UserDefaults = .standard) {
        if docIds.isEmpty {
            defaults.removeObject(forKey: key)
        } else {
            defaults.set(docIds, forKey: key)
        }
    }
}

/// The filter's rule, apart from the model.
enum FilesFilter {
    /// The checked workspaces that are open. Before any workspace is
    /// read the choice stands.
    static func picked(_ choice: [String], open: [String]) -> [String] {
        open.isEmpty ? choice : choice.filter(open.contains)
    }

    /// Whether a workspace's files show, for the checks in effect.
    static func admits(_ picked: [String], _ docId: String?) -> Bool {
        picked.isEmpty || docId.map(picked.contains) ?? false
    }
}

struct FilesFilterForm: View {
    let model: MainWindowModel

    var body: some View {
        let picked = model.filesPicked
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Workspaces")
                    .font(.footnote).fontWeight(.semibold).foregroundStyle(.textSecondary)
                ForEach(model.doneWorkspaceOptions) { workspace in
                    Toggle(isOn: Binding(
                        get: { picked.contains(workspace.docId) },
                        set: { _ in model.toggleFilesWorkspace(workspace.docId) }
                    )) {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text(verbatim: workspace.name).lineLimit(1)
                            if workspace.shared {
                                PanelGlyph(image: NavArt.shared, size: 13).accessibilityHidden(true)
                            }
                        }
                    }
                    .toggleStyle(.checkbox)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            Divider()
            HStack {
                Spacer()
                Button("Clear") { model.clearFilesFilter() }
                    .disabled(picked.isEmpty)
            }
            .padding(10)
        }
        .frame(width: 240)
    }
}
