// Saving a file of an item's notes (spec/attachments.md; the rows are
// `NotesFiles.swift`'s). The bytes are online-only: a tap has the engine
// fetch and decrypt the file into a temp file (`FileSaver`). A picture
// or a film (by its name, `AttachmentFiles.mediaKind`) is then added to
// the photo library (`PhotoSaver`, add-only access, asked for at the
// first save); anything else, and a picture the library will not take
// or is not allowed to, goes to the system's save sheet, which moves it
// to the place picked in Files (an app cannot write to Downloads on its
// own). It is never opened from here: the name and type are whatever a
// member of the workspace wrote. The temp file goes once the save is
// done or cancelled.

import MonoplanCore
import Photos
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// Saves the files of a page's notes: a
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
    /// it is sent. `attach` is told where they came from: a photo goes
    /// up smaller than it was taken, a file as it is.
    func attachesFiles(
        _ source: Binding<AttachSource?>, attach: @escaping ([URL], AttachSource) -> Void
    ) -> some View {
        modifier(FileAttacher(source: source, attach: attach))
    }
}

private struct FileAttacher: ViewModifier {
    @Binding var source: AttachSource?
    let attach: ([URL], AttachSource) -> Void
    @State private var photos: [PhotosPickerItem] = []
    /// The last read of a picked photo that failed.
    @State private var failure: String?

    private func showing(_ which: AttachSource) -> Binding<Bool> {
        Binding(get: { source == which }, set: { if !$0, source == which { source = nil } })
    }

    func body(content: Content) -> some View {
        content
            .fileImporter(isPresented: showing(.files), allowedContentTypes: [.item], allowsMultipleSelection: true) {
                if case .success(let urls) = $0, !urls.isEmpty { attach(urls, .files) }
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
        if !urls.isEmpty { attach(urls, .photos) }
    }
}
