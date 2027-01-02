// What both apps' attachment rows share (spec/attachments.md): where a
// fetched file's decrypted bytes go, and how a file is described.
//
// The bytes are online-only. Opening one has the engine fetch and
// decrypt it (`Engine.fetchFile`) to where the person keeps it: on the
// Mac straight into Downloads (`downloadURL`), on iOS into a temp file
// (`tempURL`) that goes into the photo library when it is a picture or
// a film (`mediaKind`) and otherwise to the place picked in the
// system's save sheet. Nothing decrypted is kept in the profile. Each temp file gets
// a directory of its own under one root in the system's temp directory,
// removed if the save is cancelled, and the root is emptied when the
// app starts.

import Foundation
import UniformTypeIdentifiers

public enum AttachmentFiles {
    /// The engine's cap on one file (`monoplan_engine::files::MAX_FILE_BYTES`).
    public static let maxBytes: UInt64 = 25 * 1024 * 1024

    private static var root: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("monoplan-files", isDirectory: true)
    }

    /// A fresh place for one opened file, named as the attachment is so
    /// the preview's title and "Open with" read right.
    public static func tempURL(name: String) throws -> URL {
        let dir = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent(safeName(name), isDirectory: false)
    }

    /// Where a file of this name is saved in the Downloads folder: the
    /// name as it is when it is free, else "name 2.ext", "name 3.ext".
    public static func downloadURL(name: String) throws -> URL {
        let folder = try FileManager.default.url(
            for: .downloadsDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let safe = safeName(name) as NSString
        let (stem, ext) = (safe.deletingPathExtension, safe.pathExtension)
        for n in 1...999 {
            let leaf = n == 1 ? stem : "\(stem) \(n)"
            let url = folder.appendingPathComponent(ext.isEmpty ? leaf : "\(leaf).\(ext)", isDirectory: false)
            if !FileManager.default.fileExists(atPath: url.path) { return url }
        }
        return folder.appendingPathComponent("\(stem) \(UUID().uuidString).\(ext)", isDirectory: false)
    }

    /// Remove an opened file and the directory made for it.
    public static func discard(_ url: URL) {
        let dir = url.deletingLastPathComponent()
        guard dir.deletingLastPathComponent().standardizedFileURL == root.standardizedFileURL else { return }
        try? FileManager.default.removeItem(at: dir)
    }

    /// Remove every opened file a run left behind.
    public static func discardAll() {
        try? FileManager.default.removeItem(at: root)
    }

    /// An attachment's name as one path component. The name is whatever
    /// a member of the workspace wrote, so it is never trusted as a
    /// path: separators go, and a name that would be hidden or that
    /// names a directory entry is replaced.
    public static func safeName(_ name: String) -> String {
        var out = name
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
            .replacingOccurrences(of: "\\", with: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        while out.hasPrefix(".") { out.removeFirst() }
        return out.isEmpty ? "file" : out
    }

    /// A file's media type as the system knows it from its name; empty
    /// when it does not.
    public static func mime(of url: URL) -> String {
        UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? ""
    }

    /// What the photo library can hold.
    public enum MediaKind {
        case image
        case video
    }

    /// Whether a file of this name is a picture or a film, the two the
    /// photo library takes. The name is whatever a member of the
    /// workspace wrote, so this is a guess at where to save it and no
    /// more: the library checks the bytes itself.
    public static func mediaKind(name: String) -> MediaKind? {
        guard let type = UTType(filenameExtension: (name as NSString).pathExtension) else { return nil }
        if type.conforms(to: .image) { return .image }
        if type.conforms(to: .movie) { return .video }
        return nil
    }

    /// "1.2 MB".
    public static func sizeText(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .file)
    }

    /// A size against the account's storage limit. In 1024s, unlike
    /// `sizeText`: limits are set in them, so 1 GB reads as "1 GB".
    public static func storageText(_ bytes: UInt64) -> String {
        let format = ByteCountFormatter()
        format.countStyle = .memory
        format.allowsNonnumericFormatting = false
        return format.string(fromByteCount: Int64(clamping: bytes))
    }

    /// The SF Symbol for a file of this name: a picture, a film, a
    /// sound, a PDF, or a plain document.
    public static func symbol(name: String) -> String {
        guard let type = UTType(filenameExtension: (name as NSString).pathExtension) else { return "doc" }
        if type.conforms(to: .image) { return "photo" }
        if type.conforms(to: .movie) { return "film" }
        if type.conforms(to: .audio) { return "waveform" }
        if type.conforms(to: .pdf) { return "doc.richtext" }
        if type.conforms(to: .archive) { return "doc.zipper" }
        return "doc"
    }
}

extension ItemFile: Identifiable {}

/// What a device's image cache may be set to hold
/// (spec/attachments.md "Image cache"), in the engine's bytes.
public enum ImageCacheLimit: UInt64, CaseIterable, Identifiable {
    case off = 0
    case small = 104_857_600
    case medium = 524_288_000
    case large = 1_073_741_824

    public var id: UInt64 { rawValue }

    /// The choice that stands for a limit set to anything.
    public static func nearest(_ bytes: UInt64) -> ImageCacheLimit {
        allCases.last { $0.rawValue <= bytes } ?? .off
    }

    /// Keep the cache at `dir` (`ImageCacheInfo.dir`) out of the
    /// device's backups: everything in it can be fetched again. Made
    /// if it is not there, since the mark is the directory's own.
    public static func keepOutOfBackups(_ dir: String) {
        var url = URL(fileURLWithPath: dir, isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }
}
