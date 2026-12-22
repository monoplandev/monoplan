// The item page's attachments (spec/attachments.md): the files on the
// item that its notes do not name, under the notes, there only when
// there are any. Files are added in the notes and shown there
// (`NotesFiles.swift`). The Mac panel's field
// (`MonoplanMac/FilesField.swift`) for touch: a column of rows, each a
// file's glyph, name and size.
//
// The bytes are online-only: a tap has the engine fetch and decrypt the
// file into a temp file (`FileSaver`). A picture or a film (by its name,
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
// row's end. A binned item's files are shown and saved, and none is
// removed.

import MonoplanCore
import Photos
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

struct ItemFilesField: View {
    let files: [ItemFile]
    /// A binned item's: shown, not edited.
    var locked = false
    /// Fetch and save a file, to a place that is picked with the flag;
    /// the completion says whether it is in the photo library.
    let save: (ItemFile, Bool, @escaping (Result<Bool, Error>) -> Void) -> Void
    let remove: (ItemFile) -> Void

    /// One line's row: a full-height touch target, growing with the
    /// text (Dynamic Type).
    @ScaledMetric(relativeTo: .body) private var rowHeight: CGFloat = 44

    /// The file being fetched, by id.
    @State private var opening: String?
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

    private func show(_ file: ItemFile, toFiles: Bool = false) {
        guard opening == nil else { return }
        opening = file.id
        save(file, toFiles) { result in
            opening = nil
            switch result {
            case .success(let inPhotos): if inPhotos { flash(file.id) }
            case .failure(let error): failure = engineErrorMessage(error)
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

/// Saves the files of a page, its notes' and its files field's: a
/// picture or a film into the photo library, anything else through the
/// save sheet, which the page hosts (`savesFiles`).
@MainActor
final class FileSaver: ObservableObject {
    /// The fetched file the save sheet is up for.
    @Published private(set) var fetched: URL?
    /// Fetched meanwhile.
    private var waiting: [URL] = []

    /// `toFiles`: to the sheet whatever it is. `done` says whether the
    /// file is in the photo library; the sheet speaks for itself.
    func save(
        _ file: ItemFile, toFiles: Bool, fetch: (ItemFile, @escaping (Result<URL, Error>) -> Void) -> Void,
        done: @escaping (Result<Bool, Error>) -> Void
    ) {
        let media = toFiles ? nil : AttachmentFiles.mediaKind(name: file.name)
        fetch(file) { [self] result in
            switch result {
            case .failure(let error): done(.failure(error))
            case .success(let url):
                Task { @MainActor in
                    if let media, await PhotoSaver.save(url, as: media) {
                        AttachmentFiles.discard(url)
                        done(.success(true))
                    } else {
                        // Not a picture, or not after all, a format the
                        // library does not take, or no access to it.
                        if fetched == nil { fetched = url } else { waiting.append(url) }
                        done(.success(false))
                    }
                }
            }
        }
    }

    /// The save sheet is done with the fetched file: moved, failed or
    /// cancelled. Whatever is still in the temp directory goes.
    func leave() {
        guard let url = fetched else { return }
        AttachmentFiles.discard(url)
        fetched = nil
        guard !waiting.isEmpty else { return }
        // Once this sheet has gone.
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(0.7))
            if fetched == nil, !waiting.isEmpty { fetched = waiting.removeFirst() }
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

extension View {
    /// Hosts the save sheet of `saver`.
    func savesFiles(_ saver: FileSaver) -> some View {
        fileMover(
            isPresented: Binding(get: { saver.fetched != nil }, set: { if !$0 { saver.leave() } }),
            file: saver.fetched
        ) { _ in
            saver.leave()
        } onCancellation: {
            saver.leave()
        }
    }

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
