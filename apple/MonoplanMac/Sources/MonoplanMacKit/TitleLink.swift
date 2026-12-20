// The URLs in an item's title, found as the web's `linkify.ts` finds
// them: `http(s)://` up to whitespace or a quote, sentence punctuation
// at the end left off. Shared by the Mac item panel's title
// (`TitleLinks.swift`) and the iOS item page's (`ItemTitleField`).

import Foundation

public struct TitleLink: Equatable {
    public let url: URL
    /// Where the URL is in the title, in UTF-16 (TextKit's and
    /// `NSString`'s coordinates).
    public let range: NSRange

    public init(url: URL, range: NSRange) {
        self.url = url
        self.range = range
    }

    private static let pattern = try! NSRegularExpression(pattern: #"https?://[^\s<>"'`]+"#)
    private static let trailing = CharacterSet(charactersIn: ".,;:!?)]}")

    public static func find(in title: String) -> [TitleLink] {
        guard title.contains("http") else { return [] }
        let text = title as NSString
        return pattern.matches(in: title, range: NSRange(location: 0, length: text.length)).compactMap {
            let raw = text.substring(with: $0.range).trimmingCharacters(in: trailing)
            guard let url = URL(string: raw), url.host?.isEmpty == false else { return nil }
            return TitleLink(url: url, range: NSRange(location: $0.range.location, length: raw.utf16.count))
        }
    }
}
