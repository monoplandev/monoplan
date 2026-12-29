// The Tint preference: a hue laid over the colour tokens
// (`spec/colors.md`, "Tint"). Pure data here: each token's value under
// each tint, worked out from the table's in OKLab, so a token keeps its
// lightness (and so its contrast) and takes another hue. The app's
// `Tokens.swift` turns the values into colours.

import Foundation

public enum TintPreference: String, CaseIterable, Equatable {
    /// The tokens as the table has them, but for dark's surfaces and
    /// lines, a little lighter.
    case lightCool
    /// The same accent on darker grounds: the table's own in dark.
    case dimCool
    /// The same accent on grounds washed with blue.
    case blue
    case green
    case pink

    public static let initial = TintPreference.lightCool

    /// The `UserDefaults` key; absent or unknown reads as `initial`.
    public static let defaultsKey = "tint"

    public static func load(from defaults: UserDefaults = .standard) -> TintPreference {
        defaults.string(forKey: defaultsKey).flatMap(TintPreference.init) ?? initial
    }

    /// The tint's place on the Settings slider, `0xRRGGBB`: what tells
    /// it apart, not its accent (three share one).
    public var swatch: Int {
        switch self {
        case .lightCool: return OKLab(l: 0.86, chroma: 0.012, hue: 275).hex
        case .dimCool: return OKLab(l: 0.55, chroma: 0.018, hue: 275).hex
        case .blue: return OKLab(l: 0.72, chroma: 0.12, hue: 255).hex
        case .green: return OKLab(l: 0.72, chroma: 0.09, hue: 190).hex
        case .pink: return Self.shampoo
        }
    }

    static let shampoo = 0xffcff1

    /// The `selection` fill is a pastel, in light and dark, and what
    /// sits on it is dark in both.
    public var paleSelection: Bool { self == .pink }

    /// The wash over the Glass theme's material, `0xRRGGBB`:
    /// `surface_1` in light, `surface_2` in dark, tinted more than
    /// either is, since the material shows through it.
    public func glassWash(dark: Bool) -> Int {
        let hex = dark ? ColorToken.surface2.dark : ColorToken.surface1.light
        let base = OKLab(hex: hex)
        switch self {
        case .lightCool:
            return hex
        case .pink where dark:
            // Neutral in dark: the pink is in what lies on it.
            return hex
        case .dimCool:
            return dark
                ? OKLab(l: base.l - 0.055, a: base.a, b: base.b).hex
                : OKLab(l: base.l - 0.11, chroma: 0.008, hue: 275).hex
        case .blue, .green, .pink:
            let hue = groundHue
            // White holds no colour: light comes down to make room. Blue
            // is a plain blue, its ground being all that sets it apart.
            let drop, chroma: Double
            if self == .blue {
                (drop, chroma) = dark ? (0, 0.045) : (0.06, 0.04)
            } else {
                (drop, chroma) = dark ? (0, 0.0105) : (0.015, 0.0135)
            }
            let l = base.l - drop
            let wash = OKLab(l: l, chroma: chroma, hue: hue)
            // Dark's ground leans blue already, and Blue adds to it.
            return self == .blue ? OKLab(l: l, a: base.a + wash.a, b: base.b + wash.b).hex : wash.hex
        }
    }

    fileprivate var groundHue: Double {
        switch self {
        case .lightCool, .dimCool: return 275
        case .blue: return 255
        case .green: return 192
        case .pink: return OKLab(hex: Self.shampoo).hue
        }
    }

    /// How far Green's and Pink's opaque grounds (Paper's) go towards
    /// the hue. Blue's are its own (`ColorToken.blued`).
    fileprivate static let ground = 0.2

    /// How much lighter Green is than the table's near
    /// black in dark, where a hue does not show.
    fileprivate static let darkLift = 0.035
    fileprivate static let neutralDarkLift = 0.018
}

extension ColorToken {
    /// What a colour is drawn on: a dark or light appearance, or the
    /// light `selection` fill.
    public enum Setting: CaseIterable {
        case dark, light, onSelection
    }

    /// `0xRRGGBB` under `tint`.
    public func value(_ setting: Setting, tint: TintPreference) -> Int {
        let hex: Int
        switch setting {
        case .dark: hex = dark
        case .light: hex = light
        case .onSelection: hex = onSelection
        }
        switch tint {
        case .lightCool: return setting == .dark ? lifted(hex) : hex
        case .dimCool: return dimmed(hex, setting)
        case .blue: return blued(hex, setting)
        case .green, .pink: return hued(hex, setting, tint)
        }
    }

    private enum Role { case ground, raised, line, grey, body, accent, fixed }

    private var role: Role {
        switch self {
        case .surface1, .surfaceNav, .surfaceWeekend, .surfaceLane, .surface2, .surfaceActive: return .ground
        // Lighter than the page, so nearly untinted.
        case .surfaceCard, .surfaceCardGlass, .surface3: return .raised
        case .border, .borderSubtle: return .line
        case .textSecondary, .textMuted, .checkbox, .checkboxHover, .listMarker: return .grey
        case .textPrimary: return .body
        case .selection, .selectionDormant, .selectionBorder, .selectionControl, .accent: return .accent
        // What means something by its colour: danger, warning, today,
        // the star, a highlight, a list's own colour.
        case .danger, .warning, .today, .star, .starBorder, .highlight, .scrim,
             .listRed, .listOrange, .listYellow, .listGreen, .listBlue, .listPurple:
            return .fixed
        }
    }

    private func lifted(_ hex: Int) -> Int {
        let base = OKLab(hex: hex)
        switch role {
        case .raised where self == .surfaceCardGlass: return hex
        case .ground, .raised, .line:
            return OKLab(l: base.l + TintPreference.neutralDarkLift, a: base.a, b: base.b).hex
        default: return hex
        }
    }

    private func dimmed(_ hex: Int, _ setting: Setting) -> Int {
        guard setting == .light else { return hex }
        let base = OKLab(hex: hex)
        switch role {
        case .ground, .line:
            return OKLab(l: base.l - 0.045, chroma: max(base.chroma, 0.005), hue: 275).hex
        case .grey:
            // Down with the page, to read as well on it.
            return OKLab(l: base.l - 0.06, a: base.a, b: base.b).hex
        default:
            return hex
        }
    }

    private func blued(_ hex: Int, _ setting: Setting) -> Int {
        guard setting != .onSelection else { return hex }
        let tint = TintPreference.blue, dark = setting == .dark, base = OKLab(hex: hex)
        let lift, chroma: Double
        switch role {
        // Seen as blue at a glance: the grounds are all the tint has.
        // Light comes well down from white, which holds no colour.
        case .ground: (lift, chroma) = dark ? (0.045, 0.028) : (-0.035, 0.018)
        case .line: (lift, chroma) = dark ? (0.055, 0.028) : (-0.05, 0.018)
        case .raised where self == .surfaceCardGlass: (lift, chroma) = (0, dark ? 0.02 : 0)
        case .raised: (lift, chroma) = dark ? (0.05, 0.028) : (0, 0)
        default: return hex
        }
        let add = OKLab(l: 0, chroma: chroma, hue: tint.groundHue)
        return OKLab(l: base.l + lift, a: base.a + add.a, b: base.b + add.b).hex
    }

    /// On the pastel selection: dark inks of its own hue, whatever the
    /// appearance.
    private func onPastel(_ tint: TintPreference) -> Int {
        func ink(_ l: Double, _ chroma: Double) -> Int { OKLab(l: l, chroma: chroma, hue: tint.groundHue).hex }
        switch self {
        case .selection, .selectionBorder: return TintPreference.shampoo
        // The tick on a done box, which is `accent`: the fill's colour.
        case .surface1: return TintPreference.shampoo
        case .selectionDormant: return ink(0.86, 0.04)
        case .textPrimary: return ink(0.24, 0.03)
        case .textSecondary: return ink(0.45, 0.05)
        case .textMuted, .checkbox, .checkboxHover, .selectionControl, .listMarker: return ink(0.55, 0.06)
        case .accent: return value(.light, tint: tint)
        case .danger, .warning, .today, .listRed, .listOrange, .listYellow, .listGreen, .listBlue, .listPurple:
            let base = OKLab(hex: light)
            return OKLab(l: min(base.l, 0.52), a: base.a, b: base.b).hex
        case .star, .starBorder, .scrim: return dark
        default: return value(.light, tint: tint)
        }
    }

    /// With the page in dark. Glass's card is not on Paper's page.
    private var raisedLift: Double { self == .surfaceCardGlass ? 0 : TintPreference.darkLift }

    private func hued(_ hex: Int, _ setting: Setting, _ tint: TintPreference) -> Int {
        let green = tint == .green
        let accentHue = green ? 190 : tint.groundHue
        let accentChroma = green ? 0.55 : 0.75
        let dark = setting == .dark, base = OKLab(hex: hex)
        if tint.paleSelection {
            if self == .selection { return TintPreference.shampoo }
            if setting == .onSelection { return onPastel(tint) }
            // One value on either ground, as `selection`: a selected
            // row does not say which it is on.
            if self == .selectionDormant { return onPastel(tint) }
        }
        if setting == .onSelection {
            // The fills themselves, and the inks, all kin to the accent.
            if role == .fixed { return hex }
            if hex == ColorToken.selection.light { return ColorToken.selection.value(.light, tint: tint) }
            if self == .selectionDormant { return value(.light, tint: tint) }
            return OKLab(l: base.l, chroma: base.chroma * accentChroma, hue: accentHue).hex
        }
        switch role {
        case .ground, .raised, .line:
            // Pink's are neutral in dark, Light cool's: the pink is in
            // what lies on them.
            if dark, !green { return lifted(hex) }
        default: break
        }
        switch role {
        case .ground:
            return OKLab(
                l: base.l + (dark ? TintPreference.darkLift : -0.016 * TintPreference.ground),
                chroma: dark ? 0.008 : 0.011 * TintPreference.ground,
                hue: tint.groundHue).hex
        case .raised:
            return OKLab(
                l: base.l + (dark ? raisedLift : 0), chroma: dark ? 0.008 : 0.004 * TintPreference.ground,
                hue: tint.groundHue).hex
        case .line:
            return OKLab(l: base.l + (dark ? TintPreference.darkLift : -0.018), chroma: 0.012, hue: tint.groundHue).hex
        case .grey:
            return OKLab(l: base.l, chroma: 0.019, hue: tint.groundHue).hex
        case .body:
            return OKLab(l: base.l, chroma: 0.0075, hue: tint.groundHue).hex
        case .accent:
            // Dark's accent is light enough to be the pink itself.
            if !green, dark, self == .accent { return TintPreference.shampoo }
            // Green has less colour to lose, so its dormant row in dark
            // gives up more of it to be told from the selected one.
            let faded = green && dark && self == .selectionDormant ? 0.5 : 1
            return OKLab(
                l: base.l - (green && !dark ? 0.058 : 0), chroma: base.chroma * accentChroma * faded,
                hue: accentHue).hex
        case .fixed:
            return hex
        }
    }
}

/// A colour in OKLab, where equal `l` reads as equally light whatever
/// the hue.
struct OKLab {
    var l, a, b: Double

    init(l: Double, a: Double, b: Double) {
        self.l = l
        self.a = a
        self.b = b
    }

    /// `hue` in degrees.
    init(l: Double, chroma: Double, hue: Double) {
        self.init(l: l, a: chroma * cos(hue * .pi / 180), b: chroma * sin(hue * .pi / 180))
    }

    /// From sRGB `0xRRGGBB`.
    init(hex: Int) {
        func linear(_ byte: Int) -> Double {
            let c = Double(byte & 0xff) / 255
            return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        let r = linear(hex >> 16), g = linear(hex >> 8), b = linear(hex)
        let x = cbrt(0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b)
        let y = cbrt(0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b)
        let z = cbrt(0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b)
        self.init(
            l: 0.2104542553 * x + 0.7936177850 * y - 0.0040720468 * z,
            a: 1.9779984951 * x - 2.4285922050 * y + 0.4505937099 * z,
            b: 0.0259040371 * x + 0.7827717662 * y - 0.8086757660 * z)
    }

    var chroma: Double { (a * a + b * b).squareRoot() }
    var hue: Double { atan2(b, a) * 180 / .pi }

    private var linear: [Double] {
        let x = pow(l + 0.3963377774 * a + 0.2158037573 * b, 3)
        let y = pow(l - 0.1055613458 * a - 0.0638541728 * b, 3)
        let z = pow(l - 0.0894841775 * a - 1.2914855480 * b, 3)
        return [
            4.0767416621 * x - 3.3077115913 * y + 0.2309699292 * z,
            -1.2684380046 * x + 2.6097574011 * y - 0.3413193965 * z,
            -0.0041960863 * x - 0.7034186147 * y + 1.7076147010 * z,
        ]
    }

    /// As sRGB. A colour sRGB lacks gives up chroma until it has it,
    /// never lightness or hue.
    var hex: Int {
        func fits(_ c: OKLab) -> Bool { c.linear.allSatisfy { $0 > -0.0005 && $0 < 1.0005 } }
        var fitted = self
        if !fits(self) {
            var low = 0.0, high = 1.0
            for _ in 0..<12 {
                let mid = (low + high) / 2
                if fits(OKLab(l: l, a: a * mid, b: b * mid)) { low = mid } else { high = mid }
            }
            fitted = OKLab(l: l, a: a * low, b: b * low)
        }
        return fitted.linear.reduce(0) { hex, channel in
            let c = min(max(channel, 0), 1)
            let s = c <= 0.0031308 ? c * 12.92 : 1.055 * pow(c, 1 / 2.4) - 0.055
            return hex << 8 | Int((s * 255).rounded())
        }
    }
}
