// The app's star: the web's glyph (`js/web/src/icons/star-filled.svg`
// and its outline), the same three drawings the iOS asset catalog has
// as `Star`, `StarFill` and `StarStroke`. This target is a bare SwiftPM
// executable with no asset catalog of its own, so the SVGs are here as
// source and AppKit rasterises them; all three are templates, coloured
// by the foreground style.

import AppKit
import SwiftUI

enum StarArt {
    /// The outline alone, for a label (the sidebar's Starred row).
    static let outline = template(#"""
        <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24"><!-- Icon from Mage Icons by MageIcons - https://github.com/Mage-Icons/mage-icons/blob/main/License.txt --><path fill="none" stroke="currentColor" stroke-linecap="round" stroke-linejoin="round" stroke-width="2" d="m12.495 18.587l4.092 2.15a1.044 1.044 0 0 0 1.514-1.106l-.783-4.552a1.05 1.05 0 0 1 .303-.929l3.31-3.226a1.043 1.043 0 0 0-.575-1.785l-4.572-.657A1.04 1.04 0 0 1 15 7.907l-2.088-4.175a1.044 1.044 0 0 0-1.88 0L8.947 7.907a1.04 1.04 0 0 1-.783.575l-4.51.657a1.044 1.044 0 0 0-.584 1.785l3.309 3.226a1.04 1.04 0 0 1 .303.93l-.783 4.55a1.044 1.044 0 0 0 1.513 1.107l4.093-2.15a1.04 1.04 0 0 1 .991 0"/></svg>
        """#)
    /// The solid star, to be tinted.
    static let fill = template(#"""
        <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="currentColor"><!-- Icon from Mage Icons by MageIcons - https://github.com/Mage-Icons/mage-icons/blob/main/License.txt --><path d="M21.95 10.605a1.75 1.75 0 0 1-.5.86l-3.3 3.22a.4.4 0 0 0-.08.12a.3.3 0 0 0 0 .14l.78 4.56c.065.336.03.684-.1 1a1.65 1.65 0 0 1-.61.77a1.83 1.83 0 0 1-.92.35h-.13a1.8 1.8 0 0 1-.84-.21l-4.1-2.14a.28.28 0 0 0-.28 0l-4.1 2.15a1.9 1.9 0 0 1-1 .21a1.83 1.83 0 0 1-.93-.35a1.75 1.75 0 0 1-.61-.78a1.8 1.8 0 0 1-.1-1l.78-4.55a.23.23 0 0 0 0-.14a.4.4 0 0 0-.07-.12l-3.3-3.24a1.8 1.8 0 0 1-.49-.85a1.75 1.75 0 0 1 0-1a1.81 1.81 0 0 1 1.49-1.21l4.5-.66a.18.18 0 0 0 .12-.05a.3.3 0 0 0 .09-.11l2.1-4.18c.143-.3.369-.553.65-.73a1.79 1.79 0 0 1 2.57.74l2.08 4.16a.4.4 0 0 0 .1.12a.2.2 0 0 0 .13.05l4.57.66c.332.05.644.192.9.41c.251.217.441.496.55.81c.106.32.124.662.05.99"/></svg>
        """#)
    /// A thin outline to lay over the fill.
    static let stroke = template(#"""
        <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="#000" stroke-width="0.6"><!-- Icon from Mage Icons by MageIcons - https://github.com/Mage-Icons/mage-icons/blob/main/License.txt --><path d="M21.95 10.605a1.75 1.75 0 0 1-.5.86l-3.3 3.22a.4.4 0 0 0-.08.12a.3.3 0 0 0 0 .14l.78 4.56c.065.336.03.684-.1 1a1.65 1.65 0 0 1-.61.77a1.83 1.83 0 0 1-.92.35h-.13a1.8 1.8 0 0 1-.84-.21l-4.1-2.14a.28.28 0 0 0-.28 0l-4.1 2.15a1.9 1.9 0 0 1-1 .21a1.83 1.83 0 0 1-.93-.35a1.75 1.75 0 0 1-.61-.78a1.8 1.8 0 0 1-.1-1l.78-4.55a.23.23 0 0 0 0-.14a.4.4 0 0 0-.07-.12l-3.3-3.24a1.8 1.8 0 0 1-.49-.85a1.75 1.75 0 0 1 0-1a1.81 1.81 0 0 1 1.49-1.21l4.5-.66a.18.18 0 0 0 .12-.05a.3.3 0 0 0 .09-.11l2.1-4.18c.143-.3.369-.553.65-.73a1.79 1.79 0 0 1 2.57.74l2.08 4.16a.4.4 0 0 0 .1.12a.2.2 0 0 0 .13.05l4.57.66c.332.05.644.192.9.41c.251.217.441.496.55.81c.106.32.124.662.05.99"/></svg>
        """#)

    /// The starred star at a row's size (`StarGlyph(starred: true)` as
    /// an image, for rows that are AppKit).
    static let row = starredImage(size: NSSize(width: 13, height: 13))

    private static func starredImage(size: NSSize) -> NSImage {
        // `star` and `star_border` are the same in both appearances.
        let yellow = tinted(fill, .star, size: size)
        let outline = tinted(stroke, .starBorder, size: size)
        return NSImage(size: size, flipped: false) { rect in
            yellow.draw(in: rect)
            outline.draw(in: rect)
            return true
        }
    }

    /// `image`'s shape in one colour, as a bitmap.
    private static func tinted(_ image: NSImage, _ color: NSColor, size: NSSize) -> NSImage {
        let scale = 3
        let out = NSImage(size: size)
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(size.width) * scale, pixelsHigh: Int(size.height) * scale,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
        else { return out }
        // Before the context is made: it takes its points-to-pixels
        // scale from the rep's size then, and a later change leaves it
        // drawing 1:1 into the bottom-left corner.
        rep.size = size
        guard let context = NSGraphicsContext(bitmapImageRep: rep) else { return out }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        let rect = NSRect(origin: .zero, size: size)
        image.draw(in: rect)
        color.set()
        rect.fill(using: .sourceIn)
        NSGraphicsContext.restoreGraphicsState()
        out.addRepresentation(rep)
        return out
    }

    private static func template(_ svg: String) -> NSImage {
        let image = NSImage(data: Data(svg.utf8)) ?? NSImage()
        image.isTemplate = true
        return image
    }
}

/// The outline star at a label's size.
struct StarOutline: View {
    var size: CGFloat = 16
    @Environment(\.navIconInk) private var ink

    var body: some View {
        Image(nsImage: StarArt.outline)
            .resizable()
            .frame(width: size, height: size)
            .navIconInk(ink)
    }
}

/// An item's star, as on its iOS page (`StarButton` in `ItemView.swift`)
/// and the web dialog: a thin outline that fills yellow when starred.
struct StarGlyph: View {
    let starred: Bool
    var size: CGFloat = 16

    var body: some View {
        ZStack {
            Image(nsImage: StarArt.fill)
                .resizable()
                .foregroundStyle(starred ? Color.star : .clear)
            Image(nsImage: StarArt.stroke)
                .resizable()
                .foregroundStyle(.starBorder)
        }
        .frame(width: size, height: size)
    }
}
