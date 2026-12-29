// The Files page (spec/attachments.md "Files page (iOS)"), pushed from
// Search: every attachment of every open workspace, newest attached
// first (`Engine.files`) or in the order picked (`FileSort`), each row its name over its size, when it was
// attached and, when not Personal's, its workspace. A row opens the
// file's own page (`FileView`): a preview when the bytes are a picture
// the notes would draw, its details, and the items whose notes name it.
// Saving, renaming and deleting are in that page's menu and in a row's
// (a long press; a swipe deletes). The bar's upload button puts files or
// photos straight into a workspace, on no item; those on their way head
// the list (`FileUpload`). The bar's other button is a menu
// (`WorkspaceFilterMenu`) of the orders and, with more than one
// workspace open, a filter that narrows the page to some of them, both
// device preferences (the rows are all read whatever it says). A file is never opened as what its
// type claims to be, only saved (`FileSaver`), and a delete is for good
// (the server destroys the bytes, undo does not bring it back), so it
// asks first.

import MonoplanCore
import MonoplanNotes
import SwiftUI

/// `UserDefaults` key of the Files page's workspace filter, stored as
/// the Inbox's is (`inboxFilterKey`).
let filesFilterKey = "filesFilter"

/// `UserDefaults` key of the Files page's order (`FileSort.stored`).
let filesSortKey = "filesSort"

/// Names a file's page. The doc is part of it: a move between
/// workspaces copies a file under the id it had.
struct FileRef: Hashable {
    let docId: String?
    let fileId: String
}

extension FileEntry {
    var ref: FileRef { FileRef(docId: docId, fileId: file.id) }

    /// The name less its suffix: the part a rename changes.
    var stem: String { String(file.name.dropLast(suffix.count)) }
}

/// A file on its way into a workspace from the Files page, or one that
/// did not make it: a row until the doc has the file, or until it is
/// dismissed.
struct FileUpload: Identifiable, Equatable {
    let id = UUID()
    let url: URL
    let docId: String?
    let size: UInt64
    /// Why it failed.
    var error: String?
    /// Its id in the doc, once it is there.
    var fileId: String?

    var name: String { url.lastPathComponent }
}

/// What a files page has in hand: the file being asked about, and what
/// is happening to those being saved.
@MainActor
final class FileDesk: ObservableObject {
    let saver = FileSaver()
    @Published var renaming: FileEntry?
    @Published var newName = ""
    @Published var deleting: FileEntry?
    @Published private var saving: Set<FileRef> = []
    /// Why a file's last save failed.
    @Published private var failures: [FileRef: String] = [:]
    /// Files that have just gone into the photo library.
    @Published private var inPhotos: Set<FileRef> = []

    func rename(_ entry: FileEntry) {
        newName = entry.stem
        renaming = entry
    }

    func save(_ entry: FileEntry, toFiles: Bool, model: AppModel) {
        let ref = entry.ref
        guard saving.insert(ref).inserted else { return }
        failures[ref] = nil
        inPhotos.remove(ref)
        saver.save(entry.file, toFiles: toFiles, fetch: { model.openFile(inDoc: ref.docId, file: $0, done: $1) }) {
            [weak self] result in
            guard let self else { return }
            saving.remove(ref)
            switch result {
            case .success(true):
                inPhotos.insert(ref)
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.inPhotos.remove(ref) }
            // The save sheet speaks for itself.
            case .success(false): break
            case .failure(let error): failures[ref] = engineErrorMessage(error)
            }
        }
    }

    func failure(_ ref: FileRef) -> String? { failures[ref] }

    /// What is happening to a file, if anything is.
    func progress(_ ref: FileRef) -> String? {
        if saving.contains(ref) { return String(localized: "Downloading…") }
        return inPhotos.contains(ref) ? String(localized: "Saved to Photos") : nil
    }
}

struct FilesView: View {
    @EnvironmentObject private var model: AppModel
    @StateObject private var desk = FileDesk()
    /// The picker that is up, and the workspace it is for.
    @State private var picking: AttachSource?
    @State private var target: String?
    /// The workspace filter as stored.
    @AppStorage(filesFilterKey) private var storedFilter = ""
    /// The order as stored; what is none is newest first.
    @AppStorage(filesSortKey) private var storedSort = ""

    private var sort: Binding<FileSort> {
        Binding(get: { FileSort(stored: storedSort) ?? .newest }, set: { storedSort = $0.stored })
    }

    /// The files the filter lets through, in the order picked. They are
    /// read newest first, and workspace is not an order offered here.
    private var shown: [FileEntry] {
        let files = (model.files ?? []).filter { shows($0.docId) }
        let sort = self.sort.wrappedValue
        return sort == .newest ? files : sort.sorted(files) { _ in "" }
    }

    /// Whether the filter lets a workspace's files through.
    private func shows(_ docId: String?) -> Bool {
        let picked = model.inboxPicked(storedFilter)
        return picked.isEmpty || docId.map(picked.contains) ?? false
    }

    var body: some View {
        let files = shown
        let uploads = model.fileUploads.filter { shows($0.docId) }
        return Group {
            if !files.isEmpty || !uploads.isEmpty {
                List {
                    ForEach(uploads) { upload in
                        UploadRowView(upload: upload, workspace: model.sharedWorkspaceName(upload.docId)) {
                            model.dismissUpload(upload)
                        }
                        .itemListRow()
                    }
                    ForEach(files, id: \.ref) { entry in
                        NavigationLink(value: entry.ref) {
                            FileRowView(
                                entry: entry, workspace: model.sharedWorkspaceName(entry.docId),
                                progress: desk.progress(entry.ref), failure: desk.failure(entry.ref))
                        }
                        // No full swipe: a delete here is for good.
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button("Delete", systemImage: "trash") { desk.deleting = entry }.tint(.red)
                        }
                        .contextMenu { FileMenu(entry: entry, desk: desk) }
                        .itemListRow()
                    }
                }
                .listStyle(.plain)
                .animation(.default, value: files)
            } else {
                emptyState
            }
        }
        .navigationTitle("Files")
        .countedTitle(String(localized: "Files"), count: model.filesError == nil && model.files != nil ? files.count : nil) {
            CatalogIcon(name: "ListIcon-file")
        }
        .toolbar {
            // With one workspace and no files, nothing to sort or filter.
            if model.doneWorkspaceOptions.count > 1 || model.files?.isEmpty == false {
                ToolbarItem(placement: .topBarTrailing) { WorkspaceFilterMenu(stored: $storedFilter, sort: sort) }
            }
            // Not signed out: there is no server to hold the bytes.
            if model.canAttachFiles {
                ToolbarItem(placement: .topBarTrailing) { uploadMenu }
            }
        }
        .attachesFiles($picking) { urls, source in
            // Into a workspace the filter hides: every workspace again,
            // so the upload can be seen.
            if !shows(target) { storedFilter = "" }
            model.uploadFiles(urls, toDoc: target, shrink: source == .photos)
        }
        .modifier(FileDeskHost(desk: desk, saver: desk.saver))
        .refreshable { model.refreshFiles() }
        .onAppear { model.showFiles(true) }
        .onDisappear { model.showFiles(false) }
    }

    /// Where the files come from; with more than one workspace open,
    /// first which one they are for.
    private var uploadMenu: some View {
        let workspaces = model.doneWorkspaceOptions
        return Menu {
            if workspaces.count > 1 {
                ForEach(workspaces) { workspace in
                    Menu("Upload to \(workspace.name)") { sources(for: workspace.docId) }
                }
            } else {
                sources(for: workspaces.first?.docId)
            }
        } label: {
            Label { Text("Upload file") } icon: { CatalogIcon(name: "Upload") }
        }
    }

    /// With no room left in the workspace, a dimmed line saying so.
    @ViewBuilder
    private func sources(for docId: String?) -> some View {
        if let docId, model.fullWorkspaces.contains(docId) {
            Button("Storage is full") {}.disabled(true)
        } else {
            Button("Photo Library", systemImage: "photo.on.rectangle") { pick(.photos, for: docId) }
            Button("Choose File", systemImage: "folder") { pick(.files, for: docId) }
        }
    }

    private func pick(_ source: AttachSource, for docId: String?) {
        target = docId
        picking = source
    }

    private var emptyState: some View {
        ScrollView {
            if let error = model.filesError {
                ContentUnavailableView(
                    "Files unavailable",
                    systemImage: "exclamationmark.triangle",
                    description: Text(error)
                )
            } else if model.sync == nil, case .connecting(let why) = model.engineState {
                ContentUnavailableView("Files", systemImage: "doc", description: Text(why))
            } else if model.files == nil {
                // Not read yet: nothing to say for the moment it takes.
                EmptyView()
            } else if model.files?.isEmpty == false {
                ContentUnavailableView(
                    "No files",
                    systemImage: "doc",
                    description: Text("No files match the filter.")
                )
            } else {
                ContentUnavailableView(
                    "No files",
                    systemImage: "doc",
                    description: Text("Files you upload or add to an item's notes show here.")
                )
            }
        }
    }
}

/// One file: its glyph, its name, and underneath its size, when it was
/// attached and its workspace, or what is happening to it.
private struct FileRowView: View {
    let entry: FileEntry
    let workspace: String?
    let progress: String?
    let failure: String?

    var body: some View {
        HStack(spacing: 12) {
            CatalogIcon(name: "ListIcon-file")
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: ItemRowMetrics.lineGap) {
                Text(verbatim: entry.file.name)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if progress == nil, let failure {
                    Text(verbatim: failure).foregroundStyle(.red).itemSubline()
                } else if let note {
                    Text(verbatim: note).itemSubline()
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var note: String? {
        progress ?? ItemRowMetrics.subline([
            AttachmentFiles.sizeText(entry.file.size), ItemView.stamp(entry.file.createdAt), workspace,
        ])
    }
}

/// A file on its way up, or one that did not make it, with the reason
/// and a cross.
private struct UploadRowView: View {
    let upload: FileUpload
    let workspace: String?
    let dismiss: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            CatalogIcon(name: "ListIcon-file")
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: ItemRowMetrics.lineGap) {
                Text(verbatim: upload.name)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let error = upload.error {
                    Text(verbatim: error).foregroundStyle(.red).itemSubline()
                } else if let note = ItemRowMetrics.subline([
                    String(localized: "Uploading…"), AttachmentFiles.sizeText(upload.size), workspace,
                ]) {
                    Text(verbatim: note).itemSubline()
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if upload.error == nil {
                ProgressView()
            } else {
                Button(action: dismiss) {
                    Image(systemName: "xmark")
                        .foregroundStyle(.secondary)
                        .frame(width: 32, height: 32)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("Dismiss \(upload.name)"))
            }
        }
    }
}

/// What can be done with a file: the page's menu and a row's.
private struct FileMenu: View {
    @EnvironmentObject private var model: AppModel
    let entry: FileEntry
    let desk: FileDesk

    var body: some View {
        if AttachmentFiles.mediaKind(name: entry.file.name) != nil {
            Button("Save to Photos", systemImage: "photo.on.rectangle") {
                desk.save(entry, toFiles: false, model: model)
            }
        }
        Button("Save to Files", systemImage: "square.and.arrow.down") {
            desk.save(entry, toFiles: true, model: model)
        }
        Button("Rename", systemImage: "pencil") { desk.rename(entry) }
        Button("Delete", systemImage: "trash", role: .destructive) { desk.deleting = entry }
    }
}

/// Hosts what a files page asks: the new name, whether to delete, and
/// where to save.
private struct FileDeskHost: ViewModifier {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var desk: FileDesk
    @ObservedObject var saver: FileSaver

    func body(content: Content) -> some View {
        content
            .savesFiles(saver)
            .alert(
                "Rename File",
                isPresented: Binding(get: { desk.renaming != nil }, set: { if !$0 { desk.renaming = nil } }),
                presenting: desk.renaming
            ) { entry in
                TextField("Name", text: $desk.newName)
                Button("Cancel", role: .cancel) {}
                // The engine cleans the name, keeps the suffix, and
                // leaves the file alone when nothing is left of it.
                Button("Rename") { model.renameFile(entry.ref, stem: desk.newName) }
            }
            .confirmationDialog(
                "Delete this file for good?",
                isPresented: Binding(get: { desk.deleting != nil }, set: { if !$0 { desk.deleting = nil } }),
                titleVisibility: .visible,
                presenting: desk.deleting
            ) { entry in
                Button("Delete", role: .destructive) { model.deleteFile(entry.ref) }
            } message: { _ in
                Text("It is removed from every device and cannot be restored.")
            }
    }
}

/// One file's page.
struct FileView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openItem) private var openItem
    let ref: FileRef
    @StateObject private var desk = FileDesk()
    @State private var image: CGImage?

    private var entry: FileEntry? { model.files?.first { $0.ref == ref } }

    var body: some View {
        List {
            if let entry { sections(entry) }
        }
        .navigationTitle(entry?.file.name ?? "")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if let entry {
                    Menu {
                        FileMenu(entry: entry, desk: desk)
                    } label: {
                        Label("File Actions", systemImage: "ellipsis")
                    }
                }
            }
        }
        .modifier(FileDeskHost(desk: desk, saver: desk.saver))
        .onAppear {
            model.showFiles(true)
            loadPreview()
        }
        .onDisappear { model.showFiles(false) }
        // Deleted, here or on another device: there is no page to show.
        .onChange(of: entry == nil) { _, gone in if gone { dismiss() } }
    }

    @ViewBuilder
    private func sections(_ entry: FileEntry) -> some View {
        let file = entry.file
        Section {
            preview(file)
                .frame(maxWidth: .infinity)
                .listRowInsets(EdgeInsets())
        }
        Section {
            // Whole here: the bar cuts a long one.
            Text(verbatim: file.name)
                .font(.headline)
                .textSelection(.enabled)
            if let progress = desk.progress(ref) {
                Text(verbatim: progress).foregroundStyle(.secondary)
            } else if let failure = desk.failure(ref) {
                Text(verbatim: failure).foregroundStyle(.red)
            }
            LabeledContent("Size", value: AttachmentFiles.sizeText(file.size))
            if !file.mime.isEmpty { LabeledContent("Type", value: file.mime) }
            if let width = file.width, let height = file.height, width > 0, height > 0 {
                LabeledContent("Dimensions", value: "\(width) × \(height)")
            }
            LabeledContent("Added", value: ItemView.stamp(file.createdAt))
            if let workspace = model.sharedWorkspaceName(entry.docId) {
                LabeledContent("Workspace", value: workspace)
            }
        }
        // Nothing for a file no notes name: it is kept all the same.
        if !entry.items.isEmpty {
            Section("In the notes of") {
                ForEach(entry.items, id: \.id) { item in
                    Button {
                        openItem(ItemRef(docId: entry.docId, itemId: item.id, title: item.text))
                    } label: {
                        Group {
                            if item.text.isEmpty {
                                Text("Untitled").foregroundStyle(.secondary)
                            } else {
                                ItemTitleText(item.text)
                            }
                        }
                        .itemTextSlot()
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    @ViewBuilder
    private func preview(_ file: ItemFile) -> some View {
        if let image {
            Image(decorative: image, scale: 1)
                .resizable()
                .scaledToFit()
                .frame(maxHeight: 360)
                .accessibilityLabel(Text(verbatim: file.name))
        } else {
            Image("ListIcon-file")
                .resizable()
                .scaledToFit()
                .frame(width: 48, height: 48)
                .foregroundStyle(.secondary)
                .frame(height: 180)
                .accessibilityHidden(true)
        }
    }

    /// The picture, from the notes' own store when it is held there.
    /// Offline, or for bytes that are gone or no picture, the glyph
    /// stays.
    private func loadPreview() {
        guard image == nil, let entry, entry.previewable else { return }
        let id = ref.fileId
        if let held = NotesImages.held(id) {
            image = held
            return
        }
        model.fetchImage(inDoc: ref.docId, file: entry.file) { result in
            guard case .success(let data?) = result else { return }
            // Decoded off the main thread: a large one takes a while.
            DispatchQueue.global(qos: .userInitiated).async {
                let made = NotesImages.decode(data)
                DispatchQueue.main.async {
                    guard let made else { return }
                    NotesImages.hold(made, as: id)
                    image = made
                }
            }
        }
    }
}
