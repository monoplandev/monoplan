// The side panel on the Files page (spec/attachments.md "Files page";
// the web's `FilePanel.tsx`): the selected file. A preview when its
// bytes are a picture the notes would draw (the core's rule, by the
// bytes: `Engine.fetchImage`, so it comes from the device's image cache
// when it is there), the file glyph otherwise; its name, which is a
// field but for its suffix (Return or leaving it renames, Escape puts
// the old name back); its size, type, pixel size, when it was attached,
// its workspace when shared and the item it is on, which opens that
// item. The "…" menu downloads, renames and deletes; a delete is
// permanent (the server destroys the bytes, undo does not bring it
// back), so its owner asks first.

import AppKit
import MonoplanCore
import SwiftUI

struct FilePanel: View {
    let entry: FileEntry
    /// A shared workspace's name; nil for the personal one.
    let workspaceName: String?
    /// Why the last fetch of the file failed, if it did.
    let failure: String?
    /// Asked to put the caret in the name (a row's "Rename");
    /// `renameTaken` once it has.
    let rename: Bool
    let renameTaken: () -> Void
    /// The file's bytes when they are a picture; nil when they are not.
    let preview: (@escaping (Result<Data?, Error>) -> Void) -> Void
    let save: () -> Void
    /// The name's stem as typed: the owner cleans it and keeps the
    /// suffix.
    let commitName: (String) -> Void
    let askRename: () -> Void
    let delete: () -> Void
    /// Open one of the items whose notes name the file, by its id.
    let openItem: (String) -> Void

    @State private var image: NSImage?
    /// The item row under the pointer, by its item's id.
    @State private var itemHovered: String?

    private var file: ItemFile { entry.file }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Spacer(minLength: 0)
                    menu
                }
                .frame(height: 20)
                previewBox
                FileNameField(
                    stem: Self.stem(of: entry), suffix: entry.suffix, edit: rename, editTaken: renameTaken,
                    commit: commitName)
                if let failure {
                    Text(verbatim: failure)
                        .font(.footnote)
                        .foregroundStyle(.danger)
                }
                PanelRule()
                details
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding([.horizontal, .bottom], 16)
            .padding(.top, ItemPanel.topPad)
        }
        .onAppear(perform: loadPreview)
    }

    /// The name less its suffix: what the field holds.
    static func stem(of entry: FileEntry) -> String {
        String(entry.file.name.dropLast(entry.suffix.count))
    }

    private func loadPreview() {
        guard entry.previewable else { return }
        preview { result in
            // Offline, or the bytes are gone or no picture: the glyph
            // stays.
            guard case .success(let data?) = result, let made = NSImage(data: data) else { return }
            image = made
        }
    }

    private var menu: some View {
        Menu {
            Button("Download", action: save)
            Button("Rename", action: askRename)
            Button("Delete", action: delete)
        } label: {
            Image(systemName: "ellipsis")
                .foregroundStyle(.textSecondary)
                .frame(width: 20, height: 20)
                .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .hoverCircle()
        .accessibilityLabel(Text("File Actions"))
        .help(Text("File Actions"))
    }

    private var previewBox: some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        return ZStack {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .accessibilityLabel(Text(verbatim: file.name))
            } else {
                NavIcon(image: NavArt.file, size: 40)
                    .foregroundStyle(.textSecondary)
                    .accessibilityHidden(true)
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: 180)
        .background(Color.paneShade, in: shape)
        .clipShape(shape)
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 4) {
            row(String(localized: "Size"), AttachmentFiles.sizeText(file.size))
            if !file.mime.isEmpty { row(String(localized: "Type"), file.mime) }
            if let width = file.width, let height = file.height, width > 0, height > 0 {
                row(String(localized: "Dimensions"), "\(width) × \(height)")
            }
            row(String(localized: "Added"), ItemPanel.stamp(file.createdAt))
            if let workspaceName { row(String(localized: "Workspace"), workspaceName) }
            // The items whose notes name it, one a line; no row for
            // a file none does (spec/attachments.md "Ownerless files").
            if !entry.items.isEmpty {
                row(String(localized: "Item")) {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(entry.items, id: \.id) { item in
                            Button(action: { openItem(item.id) }) {
                                Group {
                                    if item.text.isEmpty {
                                        Text("Untitled").foregroundStyle(.textSecondary)
                                    } else {
                                        ItemTitleText(item.text).foregroundStyle(.textPrimary)
                                    }
                                }
                                .lineLimit(1)
                                .truncationMode(.tail)
                                .underline(itemHovered == item.id)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .onHover { itemHovered = $0 ? item.id : (itemHovered == item.id ? nil : itemHovered) }
                        }
                    }
                }
            }
        }
        .foregroundStyle(.textSecondary)
    }

    private func row(_ label: String, _ value: String) -> some View {
        row(label) {
            Text(verbatim: value)
                .lineLimit(1)
                .truncationMode(.middle)
                .monospacedDigit()
                .textSelection(.enabled)
        }
    }

    private func row(_ label: String, @ViewBuilder value: () -> some View) -> some View {
        HStack(alignment: .center, spacing: 8) {
            Text(verbatim: label)
            Spacer(minLength: 0)
            value()
        }
        .accessibilityElement(children: .combine)
    }
}

/// A file's name in its panel: the stem in a field, the suffix after
/// it as text, which is not the user's to change. Return or the caret
/// leaving commits what was typed; Escape puts the name back.
struct FileNameField: View {
    let stem: String
    let suffix: String
    /// Asked to take the caret; `editTaken` once it has.
    var edit = false
    var editTaken: () -> Void = {}
    let commit: (String) -> Void
    @State private var draft: String
    @FocusState private var focused: Bool

    init(
        stem: String, suffix: String, edit: Bool = false, editTaken: @escaping () -> Void = {},
        commit: @escaping (String) -> Void
    ) {
        self.stem = stem
        self.suffix = suffix
        self.edit = edit
        self.editTaken = editTaken
        self.commit = commit
        _draft = State(initialValue: stem)
    }

    var body: some View {
        // Not being edited, the whole name is one text, so the suffix
        // follows the stem's last line; the field under it, in no ink,
        // takes the click. Being edited, the field draws the stem and
        // the suffix stands after it.
        ZStack(alignment: .topLeading) {
            NameLayout(editing: focused) {
                Text(verbatim: draft).hidden().accessibilityHidden(true)
                field.foregroundStyle(focused ? Color.textPrimary : .clear)
                Text(verbatim: suffix).foregroundStyle(.textSecondary)
                    .opacity(focused ? 1 : 0)
                    .accessibilityHidden(!focused)
            }
            Text("\(Text(verbatim: draft))\(Text(verbatim: suffix).foregroundStyle(.textSecondary))")
                .foregroundStyle(.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
                .opacity(focused ? 0 : 1)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .font(.title3.weight(.medium))
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var field: some View {
        TextField("Name", text: $draft, axis: .vertical)
            .textFieldStyle(.plain)
            .focused($focused)
            .onSubmit { focused = false }
            .onExitCommand {
                draft = stem
                focused = false
            }
            .onChange(of: draft) {
                // A name is one line: a break pasted in is a space, and
                // a typed one is Return (`PanelTitle`).
                guard draft.contains(where: \.isNewline) else { return }
                draft = draft.split(whereSeparator: \.isNewline).joined(separator: " ")
                focused = false
            }
            .onChange(of: focused) { if !focused { finish() } }
            // After the appearing pass: the focus set inside it is
            // lost.
            .onAppear { if edit { DispatchQueue.main.async { takeCaret() } } }
            .onChange(of: edit) { if edit { DispatchQueue.main.async { takeCaret() } } }
            // Renamed elsewhere (another device, an undo): shown,
            // unless this one is being typed in.
            .onChange(of: stem) { if !focused { draft = stem } }
    }

    /// The stem, its field and the suffix. The field has the pane's
    /// width, less the suffix's while editing, and wraps in it; the
    /// suffix is on its last line, right after a stem of one line and
    /// at the pane's edge after a longer one.
    private struct NameLayout: Layout {
        let editing: Bool

        private func measure(_ width: CGFloat?, _ subviews: Subviews) -> (field: CGSize, stem: CGFloat, suffix: CGSize) {
            let stem = subviews[0].sizeThatFits(.unspecified).width
            let suffix = subviews[2].sizeThatFits(.unspecified)
            let room = max(0, (width ?? stem + suffix.width) - (editing ? suffix.width : 0))
            let proposal = ProposedViewSize(width: room, height: nil)
            let height = max(
                subviews[0].sizeThatFits(proposal).height, subviews[1].sizeThatFits(proposal).height)
            return (CGSize(width: room, height: height), stem, suffix)
        }

        func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
            let (field, stem, suffix) = measure(proposal.width, subviews)
            return CGSize(width: proposal.width ?? stem + suffix.width, height: field.height)
        }

        func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
            let (field, stem, suffix) = measure(bounds.width, subviews)
            let size = ProposedViewSize(field)
            subviews[0].place(at: bounds.origin, proposal: size)
            subviews[1].place(at: bounds.origin, proposal: size)
            subviews[2].place(
                at: CGPoint(x: bounds.minX + min(stem, field.width), y: bounds.minY + field.height - suffix.height),
                proposal: .unspecified)
        }
    }

    private func takeCaret() {
        focused = true
        editTaken()
    }

    /// The owner cleans the name and drops one that is empty or the
    /// one the file has; the field shows the name as it stands until
    /// the renamed one is read back.
    private func finish() {
        let typed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        if !typed.isEmpty, typed != stem { commit(typed) }
        if typed.isEmpty { draft = stem }
    }
}
