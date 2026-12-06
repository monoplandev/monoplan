// The item page's attachments (spec/attachments.md): the files on the
// item, the last of its field rows, there once the item has a file or
// an upload on its way (the first is added from the page's "Upload
// file" pill, `ItemPillRow`). The Mac panel's field
// (`MonoplanMac/FilesField.swift`) for touch: a column of rows, each a
// file's glyph, name and size, over the uploads still on their way and
// a trailing "Upload file" row that offers the photo library or the
// Files picker. The pickers themselves are the page's (`attachesFiles`),
// so the pill and the row open the same ones.
//
// The bytes are online-only: a tap has the engine fetch and decrypt the
// file into a temp file. A picture or a film (by its name,
// `AttachmentFiles.mediaKind`) is then added to the photo library
// (`PhotoSaver`, add-only access, asked for at the first save) and the
// row shows a tick for a moment; anything else, and a picture the
// library will not take or is not allowed to, goes to the system's save
// sheet, which moves it to the place picked in Files (an app cannot
// write to Downloads on its own). "Save to Files" in a picture's "…"
// goes to the sheet whatever it is. It is never opened from here: the
// name and type are whatever a member of the workspace wrote. The temp
// file goes once the save is done or cancelled.
// Removing a file is permanent, so it asks first, from the "…" at a
// row's end. A binned item's files are shown and saved, and nothing is
// added or removed.

import MonoplanCore
import Photos
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

struct ItemFilesField: View {
    let files: [ItemFile]
    /// Attaches under way or failed, for this item.
    let uploads: [FileUpload]
    /// A binned item's: shown, not edited.
    var locked = false
    /// There is an account to hold the bytes.
    var canAttach = true
    /// Open one of the page's pickers, for more files.
    let pick: (AttachSource) -> Void
    /// Fetch a file into a temp file; the result arrives on the main
    /// queue.
    let open: (ItemFile, @escaping (Result<URL, Error>) -> Void) -> Void
    let remove: (ItemFile) -> Void
    let dismissUpload: (UUID) -> Void

    /// One line's row: a full-height touch target, growing with the
    /// text (Dynamic Type).
    @ScaledMetric(relativeTo: .body) private var rowHeight: CGFloat = 44

    /// The file being fetched, by id.
    @State private var opening: String?
    /// The fetched file waiting to be saved somewhere.
    @State private var fetched: URL?
    /// The file just added to the photo library, by id: its row shows
    /// a tick for a moment.
    @State private var saved: String?
    @State private var removing: ItemFile?
    /// The last open that failed.
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(files) { file in
                fileRow(file)
            }
            ForEach(uploads) { upload in
                uploadRow(upload)
            }
            if !locked, canAttach {
                attachRow
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("Files"))
        .fileMover(
            isPresented: Binding(get: { fetched != nil }, set: { if !$0 { leave() } }),
            file: fetched
        ) { _ in
            leave()
        } onCancellation: {
            leave()
        }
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
        .alert(
            "Could not open the file",
            isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(verbatim: failure ?? "")
        }
    }

    private func fileRow(_ file: ItemFile) -> some View {
        HStack(alignment: .center, spacing: 12) {
            Button {
                show(file)
            } label: {
                HStack(alignment: .center, spacing: 12) {
                    Image(systemName: AttachmentFiles.symbol(name: file.name))
                        .foregroundStyle(.secondary)
                        .frame(width: 24)
                    Text(verbatim: file.name)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .foregroundStyle(.primary)
                    Spacer(minLength: 8)
                    if opening == file.id {
                        ProgressView()
                    } else if saved == file.id {
                        Image(systemName: "checkmark")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .accessibilityLabel(Text("Saved to Photos"))
                            .transition(.opacity)
                    } else {
                        Text(verbatim: AttachmentFiles.sizeText(file.size))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                }
                .frame(minHeight: rowHeight)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if !locked {
                Menu {
                    if AttachmentFiles.mediaKind(name: file.name) != nil {
                        Button("Save to Photos", systemImage: "photo.on.rectangle") { show(file) }
                    }
                    Button("Save to Files", systemImage: "square.and.arrow.down") { show(file, toFiles: true) }
                    Button("Delete…", systemImage: "trash", role: .destructive) { removing = file }
                } label: {
                    Image(systemName: "ellipsis")
                        .foregroundStyle(.secondary)
                        .frame(width: 32, height: rowHeight)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(Text("File actions"))
            }
        }
    }

    private func uploadRow(_ upload: FileUpload) -> some View {
        HStack(alignment: .center, spacing: 12) {
            Group {
                if upload.error == nil {
                    ProgressView()
                } else {
                    Image(systemName: "exclamationmark.triangle").foregroundStyle(.red)
                }
            }
            .frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: upload.name)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(.secondary)
                if let error = upload.error {
                    Text(verbatim: error)
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            if upload.error != nil {
                Button {
                    dismissUpload(upload.id)
                } label: {
                    Image(systemName: "xmark")
                        .foregroundStyle(.secondary)
                        .frame(width: 32, height: rowHeight)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("Dismiss"))
            }
        }
        .frame(minHeight: rowHeight)
    }

    private var attachRow: some View {
        Menu {
            AttachSourceButtons(pick: pick)
        } label: {
            HStack(alignment: .center, spacing: 12) {
                Image("Upload")
                    .resizable()
                    .frame(width: 18, height: 18)
                    .frame(width: 24)
                    .foregroundStyle(.secondary)
                Text("Upload file")
                    .lineLimit(1)
                    .foregroundStyle(.primary)
                Spacer(minLength: 0)
            }
            .frame(minHeight: rowHeight)
            .contentShape(Rectangle())
        }
    }

    /// The save sheet is done with the fetched file: moved, failed or
    /// cancelled. Whatever is still in the temp directory goes.
    private func leave() {
        if let fetched { AttachmentFiles.discard(fetched) }
        fetched = nil
    }

    /// Fetch a file and save it: a picture or a film into the photo
    /// library, anything else (and everything, with `toFiles`) through
    /// the save sheet.
    private func show(_ file: ItemFile, toFiles: Bool = false) {
        guard opening == nil else { return }
        opening = file.id
        let media = toFiles ? nil : AttachmentFiles.mediaKind(name: file.name)
        open(file) { result in
            switch result {
            case .success(let url):
                guard let media else {
                    opening = nil
                    fetched = url
                    return
                }
                Task { @MainActor in
                    let added = await PhotoSaver.save(url, as: media)
                    opening = nil
                    if added {
                        AttachmentFiles.discard(url)
                        flash(file.id)
                    } else {
                        // Not a picture after all, a format the library
                        // does not take, or no access to it: the sheet.
                        fetched = url
                    }
                }
            case .failure(let error):
                opening = nil
                failure = engineErrorMessage(error)
            }
        }
    }

    /// Tick a row for a moment.
    private func flash(_ id: String) {
        withAnimation { saved = id }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(2))
            if saved == id { withAnimation { saved = nil } }
        }
    }
}

/// Adds a fetched file to the photo library. Add-only access: the
/// system asks once, at the first save, and the app never reads the
/// library through it.
enum PhotoSaver {
    /// Whether the file went in. False when access is refused or the
    /// library will not take the file.
    static func save(_ url: URL, as kind: AttachmentFiles.MediaKind) async -> Bool {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else { return false }
        do {
            try await PHPhotoLibrary.shared().performChanges {
                let request = PHAssetCreationRequest.forAsset()
                request.addResource(with: kind == .image ? .photo : .video, fileURL: url, options: nil)
            }
            return true
        } catch {
            return false
        }
    }
}

/// Where a new attachment is picked from.
enum AttachSource {
    case photos
    case files
}

/// The two ways to pick one, as the items of a menu.
struct AttachSourceButtons: View {
    let pick: (AttachSource) -> Void

    var body: some View {
        Button("Photo Library", systemImage: "photo.on.rectangle") { pick(.photos) }
        Button("Choose File", systemImage: "folder") { pick(.files) }
    }
}

extension View {
    /// Hosts the attachment pickers: the photo library or the Files
    /// picker comes up while `source` names it, and what was picked
    /// goes to `attach`. A URL under `AttachmentFiles.tempURL` (a
    /// photo copied out of the library) is the model's to discard once
    /// it is sent.
    func attachesFiles(_ source: Binding<AttachSource?>, attach: @escaping ([URL]) -> Void) -> some View {
        modifier(FileAttacher(source: source, attach: attach))
    }
}

private struct FileAttacher: ViewModifier {
    @Binding var source: AttachSource?
    let attach: ([URL]) -> Void
    @State private var photos: [PhotosPickerItem] = []
    /// The last read of a picked photo that failed.
    @State private var failure: String?

    private func showing(_ which: AttachSource) -> Binding<Bool> {
        Binding(get: { source == which }, set: { if !$0, source == which { source = nil } })
    }

    func body(content: Content) -> some View {
        content
            .fileImporter(isPresented: showing(.files), allowedContentTypes: [.item], allowsMultipleSelection: true) {
                if case .success(let urls) = $0, !urls.isEmpty { attach(urls) }
            }
            .photosPicker(isPresented: showing(.photos), selection: $photos, matching: .images)
            .onChange(of: photos) { _, picked in
                guard !picked.isEmpty else { return }
                photos = []
                Task { await attachPhotos(picked) }
            }
            .alert(
                "Could not open the file",
                isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })
            ) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(verbatim: failure ?? "")
            }
    }

    /// Copy each picked photo out of the library into a temp file and
    /// attach it. The library hands over data, not a file, and no name:
    /// it is named for the moment it was picked.
    private func attachPhotos(_ picked: [PhotosPickerItem]) async {
        let stamp = Date().formatted(.iso8601.year().month().day().time(includingFractionalSeconds: false))
            .replacingOccurrences(of: ":", with: "")
        var urls: [URL] = []
        for (index, item) in picked.enumerated() {
            let ext = item.supportedContentTypes.first?.preferredFilenameExtension ?? "jpg"
            let suffix = picked.count > 1 ? "-\(index + 1)" : ""
            do {
                guard let data = try await item.loadTransferable(type: Data.self) else { continue }
                let url = try AttachmentFiles.tempURL(name: "IMG-\(stamp)\(suffix).\(ext)")
                try data.write(to: url)
                urls.append(url)
            } catch {
                failure = error.localizedDescription
            }
        }
        if !urls.isEmpty { attach(urls) }
    }
}
