// The item panel's attachments that its notes do not name
// (spec/attachments.md), under the notes: a column of rows, each a
// file's glyph, name and size. A file is added in the notes
// (`NotesFiles.swift`). The web's `FilesField.tsx`.
//
// The bytes are online-only: a click has the engine fetch and decrypt
// the file into the Downloads folder, as the web downloads it, and
// Finder shows it there. It is never opened from here: the name and
// type are whatever a member of the workspace wrote. Removing a file
// is permanent, so it asks first; the cross under the pointer and the
// row's menu both offer it. A binned item's files are shown and saved,
// and none is removed.

import AppKit
import MonoplanCore
import SwiftUI

struct FilesField: View {
    let files: [ItemFile]
    /// A binned item's: shown, not edited.
    var locked = false
    /// Fetch a file into Downloads; where it landed arrives on the
    /// main queue.
    let open: (ItemFile, @escaping (Result<URL, Error>) -> Void) -> Void
    let remove: (ItemFile) -> Void

    /// One line's row.
    static let rowHeight: CGFloat = 28

    /// The file being fetched, by id.
    @State private var opening: String?
    @State private var removing: ItemFile?
    /// The last open that failed: the file's id and why.
    @State private var failure: (id: String, message: String)?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(files) { file in
                FileRow(
                    file: file, locked: locked,
                    opening: opening == file.id,
                    failure: failure?.id == file.id ? failure?.message : nil,
                    open: { show(file) },
                    remove: { removing = file }
                )
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("Files"))
        .confirmationDialog(
            "Delete this file for good?",
            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
            titleVisibility: .visible,
            presenting: removing
        ) { file in
            Button("Delete", role: .destructive) { remove(file) }
        } message: { file in
            Text("“\(file.name)” is removed from every device and cannot be restored.")
        }
    }

    private func show(_ file: ItemFile) {
        guard opening == nil else { return }
        opening = file.id
        failure = nil
        open(file) { result in
            opening = nil
            switch result {
            case .success(let url): NSWorkspace.shared.activateFileViewerSelecting([url])
            case .failure(let error): failure = (file.id, engineErrorMessage(error))
            }
        }
    }
}

/// One attachment: its glyph, its name, and its size at the trailing
/// edge, where the fetch's spinner or its failure stands in for it. The
/// cross that removes it shows under the pointer.
private struct FileRow: View {
    let file: ItemFile
    let locked: Bool
    let opening: Bool
    let failure: String?
    let open: () -> Void
    let remove: () -> Void
    @State private var hovered = false

    var body: some View {
        HStack(alignment: .center, spacing: 5) {
            // One glyph whatever the file's kind: the lists' file.
            NavIcon(image: NavArt.list, size: 15)
                .foregroundStyle(.textSecondary)
                .frame(width: 20)
            Text(verbatim: file.name)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 8)
            if opening {
                ProgressView().controlSize(.small)
            } else if let failure {
                Text(verbatim: failure)
                    .font(.footnote)
                    .foregroundStyle(.danger)
                    .lineLimit(1)
            } else {
                Text(verbatim: AttachmentFiles.sizeText(file.size))
                    .font(.footnote)
                    .foregroundStyle(.textSecondary)
                    .monospacedDigit()
            }
            if hovered, !locked {
                Button(action: remove) {
                    Image(systemName: "xmark")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.textSecondary)
                        .frame(width: 16, height: 16)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Delete file")
                .accessibilityLabel(Text("Delete file"))
            }
        }
        .frame(minHeight: FilesField.rowHeight)
        .contentShape(Rectangle())
        .onTapGesture(perform: open)
        .onHover { hovered = $0 }
        .contextMenu {
            Button("Save to Downloads", action: open)
            if !locked {
                Button("Delete…", role: .destructive, action: remove)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
    }
}
