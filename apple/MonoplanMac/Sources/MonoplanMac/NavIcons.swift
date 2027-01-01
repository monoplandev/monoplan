// The sidebar's glyphs for Inbox, Calendar, Done and Bin: the web nav's
// (`js/web/src/icons/archive.svg`, `calendar.svg`, `check-circled.svg`,
// `trash.svg`), and the place pin (`map-pin.svg`, iOS's `MapPin`) the
// item panel uses beside them, the notes' `/` menu's, and the Settings
// toolbar's. As with the star (`StarIcon.swift`), this target has no
// asset catalog, so the SVGs are here as source and AppKit rasterises
// them as templates, coloured by the foreground style.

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
        <svg xmlns="http://www.w3.org/2000/svg" width="32" height="32" viewBox="0 0 24 24"><!-- Icon from MingCute Icon by MingCute Design - https://github.com/Richard9394/MingCute/blob/main/LICENSE --><path fill="currentColor" d="M12.541 7.034a4 4 0 0 1 3.318 2.903c.757 2.757-1.57 5.411-4.4 5.029a4 4 0 0 1-3.318-2.903c-.757-2.757 1.57-5.411 4.4-5.029m-.814 1.987c-.43.058-.833.26-1.14.566c-1.345 1.345-.195 3.647 1.686 3.392c.43-.058.833-.26 1.14-.566c1.345-1.345.195-3.647-1.686-3.392m1.01-6.992c5.217.423 9.079 5.345 8.12 10.522c-.478 2.581-2.106 4.784-4.003 6.525a21.6 21.6 0 0 1-3.374 2.52c-.312.191-.641.421-1 .516l-.48.063l-.48-.063c-.359-.095-.688-.325-1-.516c-1.2-.73-2.339-1.57-3.374-2.52c-2.084-1.913-3.84-4.398-4.11-7.289c-.518-5.546 4.175-10.206 9.701-9.758M12 20.147c2.646-1.522 5.509-3.895 6.578-6.833C20.224 8.792 16.782 4.001 12 4.001s-8.224 4.791-6.578 9.313c1.069 2.938 3.932 5.311 6.578 6.833"/></svg>
        """#)

    /// How an event repeats, on a Calendar row: the web's
    /// `repeat-mark.svg`, the symbol its week grid draws.
    static let repeats = template(#"""
        <svg xmlns="http://www.w3.org/2000/svg" width="32" height="32" viewBox="0 0 24 24"><!-- Icon from Material Symbols by Google - https://github.com/google/material-design-icons/blob/master/LICENSE --><path fill="currentColor" d="m7 22l-4-4l4-4l1.4 1.45L6.85 17H17v-4h2v6H6.85l1.55 1.55zM5 11V5h12.15L15.6 3.45L17 2l4 4l-4 4l-1.4-1.45L17.15 7H7v4z"/></svg>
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
    /// The view menu's List (`list-check.svg`).
    static let listView = template(#"""
        <svg xmlns="http://www.w3.org/2000/svg" width="32" height="32" viewBox="0 0 24 24"><!-- Icon from MingCute Icon by MingCute Design - https://github.com/Richard9394/MingCute/blob/main/LICENSE --><path fill="currentColor" d="M3.741 18.966c-.978-.262-.978-1.67 0-1.932L4 17h6c.451.03.844.288.966.741c.176.656-.327 1.217-.966 1.259H4Zm12.371-4.13l3.182-3.182c.482-.422 1.234-.381 1.573.207c.235.407.139.868-.159 1.207l-3.889 3.889l-.207.159c-.406.235-.867.139-1.207-.159l-2.121-2.121c-.238-.271-.355-.607-.259-.966c.092-.342.365-.615.707-.707c.359-.096.695.021.966.259Zm-12.371-1.87c-.978-.262-.978-1.67 0-1.932L4 11h6c.451.03.844.288.966.741c.176.656-.327 1.217-.966 1.259H4Zm0-6C2.643 6.672 2.796 5.079 4 5h16c.543.036 1 .428 1 1s-.457.964-1 1H4Z"/></svg>
        """#)
    static let numberedList = template(#"""
        <svg xmlns="http://www.w3.org/2000/svg" width="32" height="32" viewBox="0 0 24 24"><!-- Icon from MingCute Icon by MingCute Design - https://github.com/Richard9394/MingCute/blob/main/LICENSE --><path fill="currentColor" d="m4.253 15.836l-.002-.001c-.115.185-.128.244-.314.378a1.01 1.01 0 0 1-1.519-.46c-.267-.71.426-1.512.98-1.862c1.596-1.007 3.717.104 3.718 2.012c0 1.164-.826 1.813-1.582 2.597c.51 0 1.124-.111 1.527.292c.535.535.282 1.478-.448 1.674l-.259.034H3.362c-.268-.018-.504-.095-.7-.286c-.432-.421-.408-1.157-.024-1.593l2.335-2.42c.43-.51-.282-1.049-.72-.365m6.488 4.13C9.643 19.672 9.796 18.079 11 18h9c.543.036 1 .428 1 1s-.457.964-1 1h-9Zm0-7C9.643 12.672 9.796 11.079 11 11h9c.543.036 1 .428 1 1s-.457.964-1 1h-9ZM4 6.359c-.662.326-1.447-.005-1.498-.795a1 1 0 0 1 .443-.896l1.5-1c.323-.185.688-.231 1.027-.05c.339.182.503.511.528.882V10c-.029.451-.287.844-.741.966c-.656.176-1.217-.327-1.259-.966Zm6.741-.393C9.643 5.672 9.796 4.079 11 4h9c.543.036 1 .428 1 1s-.457.964-1 1h-9Z"/></svg>
        """#)
    static let file = template(#"""
        <svg xmlns="http://www.w3.org/2000/svg" width="32" height="32" viewBox="0 0 24 24"><!-- Icon from Mage Icons by MageIcons - https://github.com/Mage-Icons/mage-icons/blob/main/License.txt --><g fill="none" stroke="currentColor" stroke-linecap="round" stroke-linejoin="round" stroke-width="2"><path d="M14.186 2.753v3.596c0 .487.194.955.54 1.3a1.85 1.85 0 0 0 1.306.539h4.125"/><path d="M20.25 8.568v8.568a4.25 4.25 0 0 1-1.362 2.97a4.28 4.28 0 0 1-3.072 1.14h-7.59a4.3 4.3 0 0 1-3.1-1.124a4.26 4.26 0 0 1-1.376-2.986V6.862a4.25 4.25 0 0 1 1.362-2.97a4.28 4.28 0 0 1 3.072-1.14h5.714a3.5 3.5 0 0 1 2.361.905l2.96 2.722a2.97 2.97 0 0 1 1.031 2.189"/></g></svg>
        """#)

    /// The notes' format bar (`link-2.svg`).
    static let link = template(#"""
        <svg width="15" height="15" viewBox="0 0 15 15" fill="none" xmlns="http://www.w3.org/2000/svg"><path d="M3.6893 6.37529C3.88335 6.24731 4.14742 6.26897 4.31821 6.43975C4.51323 6.63496 4.51323 6.95156 4.31821 7.14678L3.69907 7.76592C3.37878 8.08621 3.20737 8.25925 3.09751 8.39092L3.00473 8.51201C2.54529 9.18833 2.53677 10.0437 2.95395 10.679L3.03891 10.7933C3.14049 10.9167 3.30254 11.0803 3.61118 11.389C4.02302 11.8008 4.17689 11.9514 4.32114 12.0462L4.44223 12.1194C5.06223 12.4608 5.85391 12.4263 6.48813 11.9954L6.60923 11.9026C6.74094 11.7927 6.91473 11.6216 7.2352 11.3011L7.85337 10.6819C8.04855 10.4869 8.36517 10.487 8.5604 10.6819C8.7556 10.8771 8.75548 11.1937 8.5604 11.389L7.94223 12.0081C7.64648 12.3039 7.43399 12.5174 7.24008 12.678L7.04965 12.8226C6.11777 13.4555 4.9223 13.5259 3.96079 12.9964L3.77231 12.8821C3.52088 12.717 3.28054 12.4734 2.90415 12.097C2.62181 11.8146 2.41357 11.6085 2.25766 11.4173L2.11801 11.2278C1.468 10.2379 1.50252 8.94437 2.17758 7.95049L2.32212 7.76006C2.48279 7.56615 2.69629 7.35366 2.99204 7.05791L3.61118 6.43975L3.6893 6.37529ZM8.91391 5.37822C9.109 5.18318 9.42565 5.18352 9.62094 5.37822C9.81619 5.57347 9.81616 5.88999 9.62094 6.08525L6.08579 9.62041C5.89053 9.81567 5.57402 9.81567 5.37876 9.62041C5.18404 9.4251 5.18368 9.10846 5.37876 8.91338L8.91391 5.37822ZM8.1395 2.05889C9.1042 1.50111 10.2992 1.50903 11.2274 2.11846L11.4168 2.25811C11.6081 2.41402 11.8142 2.62226 12.0965 2.90459C12.4729 3.28097 12.7166 3.52133 12.8817 3.77275L12.9959 3.96123C13.4902 4.85869 13.4619 5.96014 12.9413 6.86064L12.8221 7.0501C12.7365 7.17616 12.6315 7.3007 12.4989 7.44268L12.0077 7.94268L11.3885 8.56084C11.1932 8.75595 10.8767 8.75605 10.6815 8.56084C10.4866 8.3656 10.4865 8.04899 10.6815 7.85381L11.3006 7.23564L11.7684 6.75908C11.8753 6.64519 11.9426 6.56569 11.995 6.48857L12.076 6.35967C12.4289 5.74954 12.4376 5.02132 12.119 4.44268L12.0457 4.32158C11.951 4.17733 11.8004 4.02345 11.3885 3.61162C11.0799 3.30299 10.9163 3.14093 10.7928 3.03936L10.6786 2.95439C10.083 2.56329 9.29401 2.54612 8.64048 2.92412L8.51157 3.00518C8.43446 3.05757 8.35494 3.12484 8.24106 3.23174L7.76548 3.69951L7.14633 4.31865C6.95112 4.5137 6.63453 4.51368 6.4393 4.31865C6.24411 4.12344 6.2442 3.80689 6.4393 3.61162L7.05747 2.99248L7.55747 2.50225C7.69965 2.36939 7.82384 2.26376 7.95005 2.17803L8.1395 2.05889Z" fill="currentColor"/></svg>
        """#)

    /// The Settings window's toolbar, a pane each (`SettingsPane.image`).
    static let settingsGeneral = template(#"""
        <svg xmlns="http://www.w3.org/2000/svg" width="32" height="32" viewBox="0 0 24 24"><!-- Icon from MingCute Icon by MingCute Design - https://github.com/Richard9394/MingCute/blob/main/LICENSE --><path fill="currentColor" d="m7.975 15.064l.418.216c.985.72.742 2.274-.418 2.656l-.475.077l-.475-.077l-.418-.216c-.985-.72-.742-2.274.418-2.656l.475-.077Zm9.088-3.031a4.5 4.5 0 0 1 2.009.772c2.558 1.783 2.558 5.607 0 7.39c-.756.527-1.625.777-2.541.805H7.469c-1.667-.052-3.149-.894-3.943-2.383a4.5 4.5 0 0 1-.528-2.117c0-2.528 1.989-4.423 4.471-4.5h9.062ZM7.531 14c-1.393.043-2.529 1.063-2.529 2.5a2.5 2.5 0 0 0 1.324 2.206c.378.202.78.281 1.205.294h8.938c1.161-.036 2.161-.728 2.453-1.884c.362-1.432-.638-2.911-2.107-3.095L16.469 14Zm9.444-8.936l.418.216c.985.72.742 2.274-.418 2.656l-.475.077l-.475-.077l-.418-.216c-.985-.72-.742-2.274.418-2.656l.475-.077Zm.088-3.031a4.5 4.5 0 0 1 2.009.772c2.558 1.783 2.558 5.607 0 7.39c-.756.527-1.625.777-2.541.805H7.469c-1.667-.052-3.149-.894-3.943-2.383A4.5 4.5 0 0 1 2.998 6.5c0-2.528 1.989-4.423 4.471-4.5h9.062ZM7.531 4c-1.393.043-2.529 1.063-2.529 2.5a2.5 2.5 0 0 0 1.324 2.206c.378.202.78.281 1.205.294h8.938c1.161-.036 2.161-.728 2.453-1.884c.362-1.432-.638-2.911-2.107-3.095L16.469 4Z"/></svg>
        """#)
    static let settingsAppearance = template(#"""
        <svg xmlns="http://www.w3.org/2000/svg" width="32" height="32" viewBox="0 0 24 24"><!-- Icon from MingCute Icon by MingCute Design - https://github.com/Richard9394/MingCute/blob/main/LICENSE --><path fill="currentColor" d="M11.996 20.468a5.9 5.9 0 0 1-2.212 1.263c-.965.3-2.003.351-2.992.148c-4.665-.953-6.402-6.756-3.035-10.122a5.9 5.9 0 0 1 2.669-1.542c-.335-.917-.495-1.849-.396-2.827c.099-.98.443-1.928.994-2.744c2.368-3.506 7.584-3.506 9.952 0c.551.816.895 1.764.994 2.744a5.96 5.96 0 0 1-.4 2.826a5.92 5.92 0 0 1 3.06 1.969a6 6 0 0 1 1.34 3.205c.409 4.039-3.269 7.334-7.24 6.478c-1.038-.223-1.926-.723-2.734-1.398m-4.437-8.441c-.517.079-1 .204-1.465.456c-1.784.969-2.571 3.2-1.779 5.073c.351.831.987 1.53 1.779 1.961a4.03 4.03 0 0 0 2.316.461c2.204-.223 3.806-2.227 3.564-4.423c-.063-.573-.261-1.077-.528-1.582c-1.506-.173-2.861-.818-3.887-1.946m5.69 1.078c1.013 1.911.99 3.883.004 5.795a3.986 3.986 0 0 0 5.833-.357c2.269-2.749.017-6.895-3.518-6.518a3.98 3.98 0 0 0-2.319 1.08m-1.695-1.132c1.07-1.12 2.34-1.789 3.891-1.944c.268-.506.466-1.01.529-1.584c.242-2.196-1.36-4.2-3.564-4.423a4.03 4.03 0 0 0-2.316.461a4.04 4.04 0 0 0-1.779 1.961c-.792 1.873-.005 4.104 1.779 5.073c.463.251.944.377 1.46.456"/></svg>
        """#)
    static let settingsAccount = template(#"""
        <svg xmlns="http://www.w3.org/2000/svg" width="32" height="32" viewBox="0 0 24 24"><!-- Icon from MingCute Icon by MingCute Design - https://github.com/Richard9394/MingCute/blob/main/LICENSE --><path fill="currentColor" d="M12.75 13.022c2.566.154 5.641 1.2 7.328 3.241c.893 1.081 1.347 2.552.391 3.761c-.914 1.154-2.707 1.521-4.081 1.719c-1.451.209-2.924.257-4.388.257c-1.675 0-3.373-.054-5.023-.361c-1.215-.225-2.64-.597-3.446-1.615c-1.094-1.384-.345-3.044.741-4.146c2.097-2.129 5.57-3.031 8.478-2.856m-1.38 1.998a10.4 10.4 0 0 0-2.88.588a8.7 8.7 0 0 0-1.823.896c-.584.382-1.193.87-1.519 1.504c-.088.17-.18.394-.131.591c.159.634 1.816.979 2.325 1.073c1.284.239 2.601.301 3.904.322c1.418.023 2.845-.001 4.256-.156c.715-.078 3.092-.383 3.451-1.156c.286-.615-.857-1.624-1.254-1.922c-1.773-1.333-4.142-1.872-6.329-1.74m1.212-12.988a5.03 5.03 0 0 1 2.955 1.431a5.03 5.03 0 0 1 1.333 2.391c.787 3.362-2.024 6.511-5.452 6.114a5.03 5.03 0 0 1-2.955-1.431A5.03 5.03 0 0 1 7.13 8.146c-.787-3.362 2.024-6.511 5.452-6.114m-.933 1.99a3 3 0 0 0-1.524.638c-2.339 1.876-.751 5.663 2.226 5.318a3 3 0 0 0 1.524-.638c2.339-1.876.751-5.663-2.226-5.318"/></svg>
        """#)
    static let settingsDevices = template(#"""
        <svg xmlns="http://www.w3.org/2000/svg" width="32" height="32" viewBox="0 0 24 24"><!-- Icon from MingCute Icon by MingCute Design - https://github.com/Richard9394/MingCute/blob/main/LICENSE --><path fill="currentColor" d="M14.273 20H3.943c-1.1-.063-1.88-.843-1.943-1.943V5.943c.026-.445.153-.846.435-1.198c.377-.47.915-.711 1.508-.745h13.114c.445.026.846.153 1.198.435c.47.377.711.915.745 1.508V8c.196 0 1.087-.04 1.458.046c.9.21 1.49.995 1.542 1.897v9.114c-.026.445-.153.846-.435 1.198c-.377.47-.915.711-1.508.745h-4.114c-.754-.043-1.27-.37-1.67-1m1.733-9.994v8.988h3.988v-8.988ZM17 8l-.006-1.994H4.006v11.988L14 18V9.943c.052-.902.642-1.687 1.542-1.897C15.913 7.96 16.804 8 17 8"/></svg>
        """#)
    static let settingsAdvanced = template(#"""
        <svg xmlns="http://www.w3.org/2000/svg" width="32" height="32" viewBox="0 0 24 24"><!-- Icon from MingCute Icon by MingCute Design - https://github.com/Richard9394/MingCute/blob/main/LICENSE --><path fill="currentColor" d="M8.771 15.974c-.797-.186-1.033-1.244-.396-1.754A1.04 1.04 0 0 1 9 14h3c.46.026.865.305.974.771c.15.645-.344 1.193-.974 1.229H9Zm3-4c-.797-.186-1.033-1.244-.396-1.754A1.04 1.04 0 0 1 12 10h3c.46.026.865.305.974.771c.15.645-.344 1.193-.974 1.229h-3Zm-6 0c-.797-.186-1.033-1.244-.396-1.754A1.04 1.04 0 0 1 6 10h3c.46.026.865.305.974.771c.15.645-.344 1.193-.974 1.229H6ZM21.649 9.39a9.94 9.94 0 0 1-.072 5.498a10 10 0 0 1-2.03 3.673c-4.357 5.008-12.318 4.447-15.936-1.116a10 10 0 0 1-1.503-3.967C1.169 7.129 6.368 1.544 12.766 2.029a9.9 9.9 0 0 1 5.057 1.848l.418-.528l.757.649l-.757-.649c.494-.464 1.024-.464 1.518 0L19 4l.759-.651c.621.747 1.185 1.557 1.617 2.427c.595 1.197.876 2.368.273 3.614M19 5.674c-.462.702-1.552 2.329-.64 3.095a1 1 0 0 0 1.431-.159c.624-.815-.35-2.265-.791-2.936m.915 5.183C17.989 11.454 15.992 10.039 16 8c.004-.863.338-1.691.739-2.44c-.661-.468-1.352-.856-2.121-1.122c-3.741-1.294-7.906.374-9.725 3.886a8.006 8.006 0 0 0 3.993 11.047a8.05 8.05 0 0 0 4.412.524c3.344-.545 6.052-3.253 6.597-6.597c.133-.818.117-1.622.02-2.441"/></svg>
        """#)

    /// Settings › Devices, by kind (`web.svg`, `laptop.svg`, `mobile.svg`).
    static let deviceWeb = template(#"""
        <svg xmlns="http://www.w3.org/2000/svg" width="32" height="32" viewBox="0 0 24 24"><!-- Icon from MingCute Icon by MingCute Design - https://github.com/Richard9394/MingCute/blob/main/LICENSE --><path fill="currentColor" d="M12.741 8.966a1 1 0 0 1-.607-.466c-.442-.765.297-1.691 1.135-1.466c.254.068.475.238.607.466c.442.765-.297 1.691-1.135 1.466m-3 0a1 1 0 0 1-.607-.466c-.442-.765.297-1.691 1.135-1.466c.254.068.475.238.607.466c.442.765-.297 1.691-1.135 1.466m-3 0a1 1 0 0 1-.607-.466c-.442-.765.297-1.691 1.135-1.466c.254.068.475.238.607.466c.442.765-.297 1.691-1.135 1.466M21 18.057c-.063 1.1-.843 1.88-1.943 1.943H4.943c-.445-.026-.846-.153-1.198-.435c-.47-.377-.711-.915-.745-1.508V5.943c.026-.445.153-.846.435-1.198c.377-.47.915-.711 1.508-.745h14.114c1.1.063 1.88.843 1.943 1.943ZM5 12l.006 5.994h13.988L19 12Zm.006-5.994L5 10h14l-.006-3.994Z"/></svg>
        """#)
    static let deviceLaptop = template(#"""
        <svg xmlns="http://www.w3.org/2000/svg" width="32" height="32" viewBox="0 0 24 24"><!-- Icon from MingCute Icon by MingCute Design - https://github.com/Richard9394/MingCute/blob/main/LICENSE --><path fill="currentColor" d="M2.741 20.966C1.643 20.672 1.796 19.079 3 19h18c.543.036 1 .428 1 1s-.457.964-1 1H3ZM21 16.057c-.063 1.1-.843 1.88-1.943 1.943H4.943c-.326-.019-.524-.051-.825-.198c-.683-.334-1.075-1-1.118-1.745V5.943c.019-.326.051-.524.198-.825c.334-.683 1-1.075 1.745-1.118h14.114c1.1.063 1.88.843 1.943 1.943ZM5.006 6.006v9.988h13.988V6.006Z"/></svg>
        """#)
    static let deviceCellphone = template(#"""
        <svg xmlns="http://www.w3.org/2000/svg" width="32" height="32" viewBox="0 0 24 24"><!-- Icon from MingCute Icon by MingCute Design - https://github.com/Richard9394/MingCute/blob/main/LICENSE --><path fill="currentColor" d="M11.741 17.966a1 1 0 0 1-.607-.466c-.442-.765.297-1.691 1.135-1.466c.254.068.475.238.607.466c.442.765-.297 1.691-1.135 1.466M19 20.057c-.063 1.1-.843 1.88-1.943 1.943H6.943c-.593-.034-1.131-.275-1.508-.745c-.282-.352-.409-.753-.435-1.198V3.943c.034-.593.275-1.131.745-1.508c.352-.282.753-.409 1.198-.435h10.114c1.1.063 1.88.843 1.943 1.943ZM7.006 4.006v15.988h9.988V4.006Z"/></svg>
        """#)

    /// A glyph at a size of its own, for AppKit's menus and toolbar
    /// items, which draw an image as large as it says it is.
    static func sized(_ image: NSImage, _ side: CGFloat, label: String? = nil) -> NSImage {
        guard let copy = image.copy() as? NSImage else { return image }
        copy.size = NSSize(width: side, height: side)
        copy.accessibilityDescription = label
        return copy
    }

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
    /// itself gets past it. Each row sets this (`PaneColor.navIcon`);
    /// nil leaves the glyph as the list draws it.
    @Entry var navIconInk: Color?
}

extension View {
    /// The glyph in `ink` when a row gave one (`navIconInk`).
    @ViewBuilder
    func navIconInk(_ ink: Color?) -> some View {
        if let ink { foregroundStyle(ink) } else { self }
    }
}
