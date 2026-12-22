// The sidebar's glyphs for Inbox, Calendar, Done and Bin: the web nav's
// (`js/web/src/icons/archive.svg`, `calendar.svg`, `check-circled.svg`,
// `trash.svg`), and the place pin (`map-pin.svg`, iOS's `MapPin`) the
// item panel uses beside them, and the notes' `/` menu's. As with
// the star (`StarIcon.swift`), this target has no asset catalog, so the
// SVGs are here as source and AppKit rasterises them as templates,
// coloured by the foreground style.

import AppKit
import MonoplanMacKit
import SwiftUI

enum NavArt {
    static let inbox = template(#"""
        <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24"><!-- Icon from Mage Icons by MageIcons - https://github.com/Mage-Icons/mage-icons/blob/main/License.txt --><g fill="none" stroke="currentColor" stroke-width="2"><path stroke-linecap="round" stroke-linejoin="round" d="M2.75 12H6a2 2 0 0 1 2 2a2 2 0 0 0 2 2h4a2 2 0 0 0 2-2a2 2 0 0 1 2-2h3.25"/><path d="M15.25 2.75h-6.5a6 6 0 0 0-6 6v6.5a6 6 0 0 0 6 6h6.5a6 6 0 0 0 6-6v-6.5a6 6 0 0 0-6-6Z"/></g></svg>
        """#)
    static let calendar = template(#"""
        <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24"><!-- Icon from Mage Icons by MageIcons - https://github.com/Mage-Icons/mage-icons/blob/main/License.txt --><path fill="none" stroke="currentColor" stroke-linecap="round" stroke-linejoin="round" stroke-width="2" d="M17 4.625H7a4 4 0 0 0-4 4v8.75a4 4 0 0 0 4 4h10a4 4 0 0 0 4-4v-8.75a4 4 0 0 0-4-4m-14 6h18m-4-8v4m-10-4v4"/></svg>
        """#)
    static let done = template(#"""
        <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24"><!-- Icon from Mage Icons by MageIcons - https://github.com/Mage-Icons/mage-icons/blob/main/License.txt --><g fill="none" stroke="currentColor" stroke-linecap="round" stroke-linejoin="round" stroke-width="2"><path d="m6.9 12.087l2.664 2.663a1.01 1.01 0 0 0 1.433 0l5.367-5.368"/><path d="M12 21.5a9.5 9.5 0 1 0 0-19a9.5 9.5 0 0 0 0 19"/></g></svg>
        """#)
    static let bin = template(#"""
        <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24"><!-- Icon from Mage Icons by MageIcons - https://github.com/Mage-Icons/mage-icons/blob/main/License.txt --><g fill="none" stroke="currentColor" stroke-linecap="round" stroke-linejoin="round" stroke-width="2"><path d="M5.47 6.015v12.514a2.72 2.72 0 0 0 2.721 2.721h7.618a2.72 2.72 0 0 0 2.72-2.72V6.014m-15.235.001h17.412"/><path d="M8.735 6.015V4.382a1.63 1.63 0 0 1 1.633-1.632h3.264a1.63 1.63 0 0 1 1.633 1.632v1.633M9.824 16.992v-5.439m4.353 5.439v-5.439"/></g></svg>
        """#)

    /// A list with no icon of its own: the default of the curated set
    /// (`ListIconArt`'s `file`, the web's `icons/list/file.svg`).
    static let list = ListIconArtImages.images[ListIcon.defaultName] ?? NSImage()

    /// The web's `person.svg`: the Assigned lens.
    static let person = template(#"""
        <svg width="15" height="15" viewBox="0 0 15 15" fill="none" xmlns="http://www.w3.org/2000/svg"><circle cx="7.5" cy="4.5" r="2.75" stroke="currentColor"/><path d="M2 13.5C2 10.6 4.46 8.75 7.5 8.75C10.54 8.75 13 10.6 13 13.5" stroke="currentColor" stroke-linecap="round"/></svg>
        """#)

    static let pin = template(#"""
        <svg width="15" height="15" viewBox="0 0 15 15" fill="none" xmlns="http://www.w3.org/2000/svg"><path d="M7.5 0.875C4.73858 0.875 2.5 3.11358 2.5 5.875C2.5 7.6287 3.44486 9.3395 4.52533 10.7146C5.60872 12.0934 6.85183 13.1738 7.44627 13.6632C7.47955 13.6906 7.52045 13.6906 7.55373 13.6632C8.14817 13.1738 9.39128 12.0934 10.4747 10.7146C11.5551 9.3395 12.5 7.6287 12.5 5.875C12.5 3.11358 10.2614 0.875 7.5 0.875ZM1.5 5.875C1.5 2.5613 4.1863 -0.125 7.5 -0.125C10.8137 -0.125 13.5 2.5613 13.5 5.875C13.5 7.9507 12.3892 9.8856 11.2611 11.3324C10.1296 12.7813 8.83152 13.9079 8.18927 14.4365C7.78559 14.7688 7.21441 14.7688 6.81073 14.4365C6.16848 13.9079 4.87039 12.7813 3.73889 11.3324C2.61076 9.8856 1.5 7.9507 1.5 5.875ZM7.5 4.125C6.53350 4.125 5.75 4.9085 5.75 5.875C5.75 6.8415 6.53350 7.625 7.5 7.625C8.4665 7.625 9.25 6.8415 9.25 5.875C9.25 4.9085 8.4665 4.125 7.5 4.125ZM4.75 5.875C4.75 4.35622 5.98122 3.125 7.5 3.125C9.01878 3.125 10.25 4.35622 10.25 5.875C10.25 7.39378 9.01878 8.625 7.5 8.625C5.98122 8.625 4.75 7.39378 4.75 5.875Z" fill="currentColor" fill-rule="evenodd" clip-rule="evenodd"/></svg>
        """#)

    /// The shared glyph (`users.svg`, iOS's `Users`): two people, one
    /// behind the other, beside a shared workspace's name.
    static let shared = template(#"""
        <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="currentColor"><!-- Icon from MingCute Icon by MingCute Design - https://github.com/Richard9394/MingCute/blob/main/LICENSE --><path d="M14.974 16.676c-.16-.984-1.005-1.637-1.974-1.676H6a2.1 2.1 0 0 0-.919.223C3.595 15.992 4.079 17.632 4 19a1 1 0 0 1-.102.44c-.402.824-1.663.684-1.872-.211L2 19v-2c.065-2.266 1.734-3.935 4-4h7c.766.022 1.493.209 2.144.623c1.171.744 1.817 2.008 1.856 3.377v2a1 1 0 0 1-.102.44c-.473.967-1.838.599-1.898-.44v-2ZM17 15v-2h2l.407.027C20.931 13.233 21.95 14.498 22 16v2a1.04 1.04 0 0 1-.22.625c-.45.562-1.362.462-1.678-.185A1 1 0 0 1 20 18v-2a1.04 1.04 0 0 0-.22-.625c-.197-.246-.473-.357-.78-.375Zm3.893-5.202a3 3 0 0 1-1.06 1.577c-2.262 1.748-5.482-.419-4.726-3.173a3 3 0 0 1 1.06-1.577c2.262-1.748 5.482.419 4.726 3.173m-3.791-.358c.575 1.176 2.374.301 1.796-.88c-.575-1.176-2.374-.301-1.796.88m-3.206-.975a4.5 4.5 0 0 1-1.381 2.376a4.5 4.5 0 0 1-2.525 1.133c-3.045.329-5.54-2.444-4.886-5.439a4.5 4.5 0 0 1 1.381-2.376A4.5 4.5 0 0 1 9.01 3.026c3.045-.329 5.54 2.444 4.886 5.439m-6.79-.243c.135.45.4.857.754 1.165c1.875 1.631 4.749-.231 4.034-2.609c-.135-.45-.4-.857-.754-1.165c-1.875-1.631-4.749.231-4.034 2.609"/></svg>
        """#)

    /// The notes' `/` menu (`list-dots.svg`, `list-number.svg`,
    /// `file.svg`).
    static let bulletedList = template(#"""
        <svg xmlns="http://www.w3.org/2000/svg" width="32" height="32" viewBox="0 0 24 24"><!-- Icon from MingCute Icon by MingCute Design - https://github.com/Richard9394/MingCute/blob/main/LICENSE --><path fill="currentColor" d="m4.975 17.564l.418.216c.985.72.742 2.274-.418 2.656l-.475.077l-.475-.077l-.418-.216c-.985-.72-.742-2.274.418-2.656l.475-.077Zm15.284.47c1.098.294.945 1.887-.259 1.966H9c-.543-.036-1-.428-1-1s.457-.964 1-1h11Zm-15.284-7.47l.418.216c.985.72.742 2.274-.418 2.656l-.475.077l-.475-.077l-.418-.216c-.985-.72-.742-2.274.418-2.656l.475-.077Zm15.284.47c1.098.294.945 1.887-.259 1.966H9c-.543-.036-1-.428-1-1s.457-.964 1-1h11ZM4.975 3.564l.418.216c.985.72.742 2.274-.418 2.656l-.475.077l-.475-.077l-.418-.216c-.985-.72-.742-2.274.418-2.656l.475-.077Zm15.284.47c1.098.294.945 1.887-.259 1.966H9c-.543-.036-1-.428-1-1s.457-.964 1-1h11Z"/></svg>
        """#)
    static let numberedList = template(#"""
        <svg xmlns="http://www.w3.org/2000/svg" width="32" height="32" viewBox="0 0 24 24"><!-- Icon from MingCute Icon by MingCute Design - https://github.com/Richard9394/MingCute/blob/main/LICENSE --><path fill="currentColor" d="m4.253 15.836l-.002-.001c-.115.185-.128.244-.314.378a1.01 1.01 0 0 1-1.519-.46c-.267-.71.426-1.512.98-1.862c1.596-1.007 3.717.104 3.718 2.012c0 1.164-.826 1.813-1.582 2.597c.51 0 1.124-.111 1.527.292c.535.535.282 1.478-.448 1.674l-.259.034H3.362c-.268-.018-.504-.095-.7-.286c-.432-.421-.408-1.157-.024-1.593l2.335-2.42c.43-.51-.282-1.049-.72-.365m6.488 4.13C9.643 19.672 9.796 18.079 11 18h9c.543.036 1 .428 1 1s-.457.964-1 1h-9Zm0-7C9.643 12.672 9.796 11.079 11 11h9c.543.036 1 .428 1 1s-.457.964-1 1h-9ZM4 6.359c-.662.326-1.447-.005-1.498-.795a1 1 0 0 1 .443-.896l1.5-1c.323-.185.688-.231 1.027-.05c.339.182.503.511.528.882V10c-.029.451-.287.844-.741.966c-.656.176-1.217-.327-1.259-.966Zm6.741-.393C9.643 5.672 9.796 4.079 11 4h9c.543.036 1 .428 1 1s-.457.964-1 1h-9Z"/></svg>
        """#)
    static let file = template(#"""
        <svg xmlns="http://www.w3.org/2000/svg" width="32" height="32" viewBox="0 0 24 24"><!-- Icon from Mage Icons by MageIcons - https://github.com/Mage-Icons/mage-icons/blob/main/License.txt --><g fill="none" stroke="currentColor" stroke-linecap="round" stroke-linejoin="round" stroke-width="2"><path d="M14.186 2.753v3.596c0 .487.194.955.54 1.3a1.85 1.85 0 0 0 1.306.539h4.125"/><path d="M20.25 8.568v8.568a4.25 4.25 0 0 1-1.362 2.97a4.28 4.28 0 0 1-3.072 1.14h-7.59a4.3 4.3 0 0 1-3.1-1.124a4.26 4.26 0 0 1-1.376-2.986V6.862a4.25 4.25 0 0 1 1.362-2.97a4.28 4.28 0 0 1 3.072-1.14h5.714a3.5 3.5 0 0 1 2.361.905l2.96 2.722a2.97 2.97 0 0 1 1.031 2.189"/></g></svg>
        """#)

    private static func template(_ svg: String) -> NSImage {
        let image = NSImage(data: Data(svg.utf8)) ?? NSImage()
        image.isTemplate = true
        return image
    }
}

/// One of `NavArt`'s glyphs at a label's size: 16 pt, the web's
/// `.nav-item-icon svg`.
struct NavIcon: View {
    let image: NSImage
    var size: CGFloat = 16
    /// A colour of its own (a list's, `ListGlyph`): over the row's ink.
    var tint: Color? = nil
    @Environment(\.navIconInk) private var ink

    var body: some View {
        Image(nsImage: image)
            .resizable()
            .frame(width: size, height: size)
            .navIconInk(tint ?? ink)
    }
}

extension EnvironmentValues {
    /// The ink a sidebar row gives its glyph outright. A sidebar `List`
    /// draws a `Label`'s icon in its own dimmer style whatever the
    /// row's foreground style says; only a style set on the image
    /// itself gets past it. The row shown sets this to its label's ink
    /// (the web's `.nav-item[data-active] .nav-item-icon`); nil leaves
    /// the glyph as the list draws it.
    @Entry var navIconInk: Color?
}

extension View {
    /// The glyph in `ink` when a row gave one (`navIconInk`).
    @ViewBuilder
    func navIconInk(_ ink: Color?) -> some View {
        if let ink { foregroundStyle(ink) } else { self }
    }
}
