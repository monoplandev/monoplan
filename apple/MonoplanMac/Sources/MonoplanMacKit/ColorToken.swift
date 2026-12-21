// The colour tokens of `spec/colors.md`: every colour the Apple apps
// paint is one of these (or a tint: a token at less than full alpha).
// Pure data here, checked against the spec's table by
// `ColorTokenTests`; the app target turns them into `NSColor` /
// `Color` (`Tokens.swift`).

import Foundation

public enum ColorToken: String, CaseIterable {
    case textPrimary = "text_primary"
    case textSecondary = "text_secondary"
    case textMuted = "text_muted"
    case surface1 = "surface_1"
    case surfaceNav = "surface_nav"
    case surfaceWeekend = "surface_weekend"
    case surfaceLane = "surface_lane"
    case surfaceCard = "surface_card"
    case surfaceCardGlass = "surface_card_glass"
    case surface2 = "surface_2"
    case surfaceActive = "surface_active"
    case surface3 = "surface_3"
    case border
    case borderSubtle = "border_subtle"
    case checkbox
    case checkboxHover = "checkbox_hover"
    case selection
    case selectionDormant = "selection_dormant"
    case selectionBorder = "selection_border"
    case selectionControl = "selection_control"
    case accent
    case danger
    case warning
    case today
    case star
    case starBorder = "star_border"
    case highlight
    case listMarker = "list_marker"
    case listRed = "list_red"
    case listOrange = "list_orange"
    case listYellow = "list_yellow"
    case listGreen = "list_green"
    case listBlue = "list_blue"
    case listPurple = "list_purple"
    case scrim

    /// `0xRRGGBB` under a dark appearance.
    public var dark: Int {
        switch self {
        case .textPrimary: return 0xe1dddd
        case .textSecondary: return 0x97999e
        case .textMuted: return 0x64666b
        case .surface1: return 0x121216
        case .surfaceNav: return 0x131316
        case .surfaceWeekend: return 0x151519
        case .surfaceLane: return 0x141418
        case .surfaceCard: return 0x1a1a1e
        case .surfaceCardGlass: return 0x2a2a30
        case .surface2: return 0x212026
        case .surfaceActive: return 0x2a2932
        case .surface3: return 0x3a3a3f
        case .border: return 0x1b1c1e
        case .borderSubtle: return 0x1c1c1c
        case .checkbox: return 0x56565a
        case .checkboxHover: return 0x707075
        case .selection: return 0x153699
        case .selectionDormant: return 0x273f88
        case .selectionBorder: return 0x33466e
        case .selectionControl: return 0x52627f
        case .accent: return 0x60a5fa
        case .danger: return 0xf87171
        case .warning: return 0xffa04d
        case .today: return 0xff7380
        case .star: return 0xffe785
        case .starBorder: return 0x4e4e4e
        case .highlight: return 0x4d4318
        case .listMarker: return 0x7c7e83
        case .listRed: return 0xf87171
        case .listOrange: return 0xfb923c
        case .listYellow: return 0xfacc15
        case .listGreen: return 0x4ade80
        case .listBlue: return 0x60a5fa
        case .listPurple: return 0xc084fc
        case .scrim: return 0x000000
        }
    }

    /// `0xRRGGBB` under a light appearance.
    public var light: Int {
        switch self {
        case .textPrimary: return 0x1a1a1a
        case .textSecondary: return 0x75777c
        case .textMuted: return 0x97999e
        case .surface1: return 0xffffff
        case .surfaceNav: return 0xfafafc
        case .surfaceWeekend: return 0xfbfbfb
        case .surfaceLane: return 0xfafafc
        case .surfaceCard: return 0xffffff
        case .surfaceCardGlass: return 0xffffff
        case .surface2: return 0xefeff6
        case .surfaceActive: return 0xe5e7eb
        case .surface3: return 0xffffff
        case .border: return 0xe5e5e5
        case .borderSubtle: return 0xf2f2f2
        case .checkbox: return 0xc2c2c2
        case .checkboxHover: return 0x999999
        case .selection: return 0x3e77ff
        case .selectionDormant: return 0x688de6
        case .selectionBorder: return 0x3e77ff
        case .selectionControl: return 0xb4c1dc
        case .accent: return 0x2563eb
        case .danger: return 0x991b1b
        case .warning: return 0xff8a1f
        case .today: return 0xff5c6c
        case .listRed: return 0xe5484d
        case .listOrange: return 0xf76b15
        case .listYellow: return 0xd9a400
        case .listGreen: return 0x30a46c
        case .listBlue: return 0x0b84f3
        case .listPurple: return 0x8e4ec6
        case .highlight: return 0xfff0a8
        case .listMarker: return 0x8a8c91
        case .star, .starBorder, .scrim: return dark
        }
    }

    /// `0xRRGGBB` for what sits on the light `selection` fill
    /// (`spec/colors.md`, "On the selection"): the fill itself, white
    /// and pale inks on it, and the dark values for the rest.
    public var onSelection: Int {
        switch self {
        // `surface_1` is the ink on a coloured fill (a done box's
        // tick): on a white box, the selection's blue.
        case .selection, .selectionBorder, .surface1: return ColorToken.selection.light
        // The fill itself, under its own inks.
        case .selectionDormant: return ColorToken.selectionDormant.light
        case .textPrimary, .accent: return 0xffffff
        case .textSecondary: return 0xe3eaff
        case .textMuted, .selectionControl, .checkbox, .checkboxHover: return 0xcdd8ff
        case .danger: return 0xffe0e0
        case .warning: return 0xffe6cc
        default: return dark
        }
    }

    /// 1 for every token but the scrim (`#00000066`).
    public var alpha: Double {
        self == .scrim ? Double(0x66) / 255 : 1
    }
}

/// The `shadow` token: one shadow in two layers, the same in both
/// appearances (`0 12px 60px #00000026, 0 12px 32px -16px #0009321f`).
public struct ShadowToken: Equatable {
    /// Down the screen, in points.
    public let y: Double
    /// The CSS blur radius; a Core Animation or SwiftUI shadow radius
    /// is half of it.
    public let blur: Double
    /// Grows (or, negative, shrinks) the casting shape on every side.
    public let spread: Double
    /// `0xRRGGBB`.
    public let rgb: Int
    public let alpha: Double

    /// Under a board card on Glass, in the outline's place: close and
    /// soft, so the card sits just off its lane. In dark, where a
    /// shadow this light is lost, it is cast at `cardDarkAlpha`.
    public static let card = ShadowToken(y: 1, blur: 4, spread: 0, rgb: 0x000000, alpha: 0.08)
    public static let cardDarkAlpha = 0.25

    public static let layers: [ShadowToken] = [
        ShadowToken(y: 12, blur: 60, spread: 0, rgb: 0x000000, alpha: Double(0x26) / 255),
        ShadowToken(y: 12, blur: 32, spread: -16, rgb: 0x000932, alpha: Double(0x1f) / 255),
    ]
}
