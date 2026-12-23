// A list's icon on the Mac (`spec/data-model.md`, ListMeta `icon`): the
// curated art (`ListIconArt`, generated from the web's set) rasterised by
// AppKit as templates, as `NavArt` is, drawn in the list's colour or the
// row's ink. The web's `ListIcon.tsx`.

import AppKit
import MonoplanMacKit
import SwiftUI

enum ListIconArtImages {
    /// One template image per icon, by name.
    static let images: [String: NSImage] = Dictionary(
        ListIconArt.all.map { entry in
            let image = NSImage(data: Data(entry.svg.utf8)) ?? NSImage()
            image.isTemplate = true
            return (entry.name, image)
        },
        uniquingKeysWith: { first, _ in first })
}

extension ListIcon {
    /// The icon's template image (the default's for an unknown name).
    var image: NSImage {
        ListIconArtImages.images[name] ?? ListIconArtImages.images[ListIcon.defaultName] ?? NavArt.list
    }

    /// The list's colour; nil draws in the ink of wherever it sits.
    var tint: NSColor? { color?.token.nsColor }
}

extension ListColor {
    var nsColor: NSColor { token.nsColor }
    var swiftUIColor: Color { Color(nsColor: token.nsColor) }

    /// The colour's name, for the picker's swatches.
    var label: String {
        switch self {
        case .red: return String(localized: "Red")
        case .orange: return String(localized: "Orange")
        case .yellow: return String(localized: "Yellow")
        case .green: return String(localized: "Green")
        case .blue: return String(localized: "Blue")
        case .purple: return String(localized: "Purple")
        }
    }
}

/// A user list's glyph at a label's size: its icon in its colour, or in
/// the row's ink without one (`NavIcon`). On a row lit with the
/// `selection` fill (the search and move panels' highlighted row) the
/// colour gives way to the row's ink, so the icon is drawn as its name
/// is (`spec/colors.md`, "On the selection").
struct ListGlyph: View {
    /// The stored value (`ListInfo.icon`).
    let icon: String?
    var size: CGFloat = 16
    @Environment(\.onSelection) private var onSelection

    var body: some View {
        let parsed = ListIcon(stored: icon)
        NavIcon(image: parsed.image, size: size, tint: onSelection ? nil : parsed.color?.swiftUIColor)
    }
}
