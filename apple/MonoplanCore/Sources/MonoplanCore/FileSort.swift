// The Files page's order (spec/attachments.md "Files page"), for both
// apps: the rows are read newest first (`Engine.files`) and put in the
// order picked here, in memory. Not in the core: names compare as the
// Finder's do, by the device's language, which is the system's to know.

import Foundation

public struct FileSort: Equatable, Sendable {
    public enum Key: String, CaseIterable, Sendable {
        case name, workspace, added, size

        /// Which way a first pick goes: names from A, the newest and
        /// the largest first.
        public var startsAscending: Bool { self == .name || self == .workspace }
    }

    public var key: Key
    public var ascending: Bool

    public init(_ key: Key, ascending: Bool? = nil) {
        self.key = key
        self.ascending = ascending ?? key.startsAscending
    }

    /// The order the rows are read in.
    public static let newest = FileSort(.added)

    /// The order once `key` is picked: its own way round first, turned
    /// round when it is the order already.
    public func picking(_ key: Key) -> FileSort {
        key == self.key ? FileSort(key, ascending: !ascending) : FileSort(key)
    }

    /// As kept in `UserDefaults`: the key, after a minus when it
    /// descends.
    public var stored: String { (ascending ? "" : "-") + key.rawValue }

    /// Nil for what is no order.
    public init?(stored: String) {
        let descends = stored.hasPrefix("-")
        guard let key = Key(rawValue: descends ? String(stored.dropFirst()) : stored) else { return nil }
        self.init(key, ascending: !descends)
    }

    /// The files in this order. Ones that are equal in it are newest
    /// first whichever way it goes, then by id.
    public func sorted(_ files: [FileEntry], workspaceName: (String?) -> String) -> [FileEntry] {
        var names: [String?: String] = [:]
        if key == .workspace {
            for file in files where names[file.docId] == nil { names[file.docId] = workspaceName(file.docId) }
        }
        return files.sorted { a, b in
            let order: ComparisonResult
            switch key {
            case .name: order = a.file.name.localizedStandardCompare(b.file.name)
            case .workspace: order = (names[a.docId] ?? "").localizedStandardCompare(names[b.docId] ?? "")
            case .added: order = Self.compare(a.file.createdAt, b.file.createdAt)
            case .size: order = Self.compare(a.file.size, b.file.size)
            }
            if order != .orderedSame { return (order == .orderedAscending) == ascending }
            if a.file.createdAt != b.file.createdAt { return a.file.createdAt > b.file.createdAt }
            return a.file.id < b.file.id
        }
    }

    private static func compare<T: Comparable>(_ a: T, _ b: T) -> ComparisonResult {
        a < b ? .orderedAscending : a > b ? .orderedDescending : .orderedSame
    }
}
