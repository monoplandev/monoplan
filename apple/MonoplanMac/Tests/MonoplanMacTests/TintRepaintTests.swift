import AppKit
import MonoplanDnd
import MonoplanMacKit
import SwiftUI
import XCTest
@testable import MonoplanMac

/// A tint picked in Settings reaches what is already on screen, in a
/// window that is never shown.
@MainActor
final class TintRepaintTests: XCTestCase {
    /// Whatever accent the Mac running this has.
    private var systemAccent: Int?

    override func setUp() async throws {
        systemAccent = TintStore.shared.accent
        TintStore.shared.set(accent: nil)
    }

    override func tearDown() async throws { TintStore.shared.set(accent: systemAccent) }

    private struct Leaf: View, Equatable {
        var body: some View { Rectangle().fill(.selection as Color).frame(width: 40, height: 40) }
    }

    private struct Root: View {
        var body: some View { VStack(spacing: 0) { Leaf().equatable() } }
    }

    private final class Painted: NSView {
        /// Kept, as the lists keep theirs.
        let color: NSColor

        init(frame: NSRect, color: NSColor) {
            self.color = color
            super.init(frame: frame)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("not built from a nib") }

        override func draw(_ dirtyRect: NSRect) {
            color.setFill()
            bounds.fill()
        }
    }

    private func pixel(_ view: NSView) throws -> Int {
        view.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        let c = try XCTUnwrap(rep.colorAt(x: rep.pixelsWide / 2, y: rep.pixelsHigh / 2)?.usingColorSpace(.sRGB))
        return [c.redComponent, c.greenComponent, c.blueComponent].reduce(0) { $0 << 8 | Int(($1 * 255).rounded()) }
    }

    func testAPickRepaintsSwiftUIAndAppKit() throws {
        let was = TintStore.shared.tint
        let saved = UserDefaults.standard.string(forKey: TintPreference.defaultsKey)
        defer {
            TintStore.shared.set(was)
            UserDefaults.standard.set(saved, forKey: TintPreference.defaultsKey)
        }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 80, height: 40), styleMask: [.titled], backing: .buffered,
            defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .aqua)
        let hosted = NSHostingView(rootView: Root())
        hosted.frame = NSRect(x: 0, y: 0, width: 40, height: 40)
        let painted = Painted(frame: NSRect(x: 40, y: 0, width: 40, height: 40), color: .selection)
        window.contentView?.addSubview(hosted)
        window.contentView?.addSubview(painted)
        for tint in [TintPreference.green, .pink, .lightCool] {
            TintStore.shared.set(tint)
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
            // Through the same bitmap, which is in the display's colours.
            let hex = ColorToken.selection.value(.light, tint: tint)
            let reference = Painted(frame: painted.frame, color: ColorToken.srgb(hex, alpha: 1))
            window.contentView?.addSubview(reference)
            let want = try pixel(reference)
            reference.removeFromSuperview()
            for view in [hosted, painted] {
                let got = try pixel(view)
                for shift in [16, 8, 0] {
                    XCTAssertEqual(Double((got >> shift) & 255), Double((want >> shift) & 255), accuracy: 3,
                                   "\(tint) in \(type(of: view)): \(String(got, radix: 16))")
                }
            }
        }
    }

    /// A row's checkbox keeps its colours in shape layers, which a
    /// redraw of the view alone does not reach.
    func testAPickRecoloursTheRowsCheckboxes() throws {
        let was = TintStore.shared.tint
        let saved = UserDefaults.standard.string(forKey: TintPreference.defaultsKey)
        defer {
            TintStore.shared.set(was)
            UserDefaults.standard.set(saved, forKey: TintPreference.defaultsKey)
        }
        TintStore.shared.set(.lightCool)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 40, height: 40), styleMask: [.titled], backing: .buffered,
            defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .aqua)
        let check = RowCheck(frame: NSRect(x: 0, y: 0, width: 40, height: 40))
        check.state = .done
        window.contentView?.addSubview(check)
        let box = try XCTUnwrap(check.subviews.first as? RowCheckBox)
        box.displayIfNeeded()
        for tint in [TintPreference.green, .pink, .lightCool] {
            TintStore.shared.set(tint)
            window.displayIfNeeded()
            let want = ColorToken.srgb(ColorToken.accent.value(.light, tint: tint), alpha: 1).cgColor
            let fills = (box.layer?.sublayers ?? []).compactMap { ($0 as? CAShapeLayer)?.fillColor }
            XCTAssertEqual(fills, [want], "\(tint)")
        }
        // The system's accent, on a neutral tint and not on a colour.
        let purple = 0x953d96
        for (tint, taken) in [(TintPreference.lightCool, true), (.blue, false)] {
            TintStore.shared.set(tint)
            for accent in [purple, nil] {
                TintStore.shared.set(accent: accent)
                let want = ColorToken.accent.value(.light, tint: .lightCool, accent: taken ? accent : nil)
                let fills = (box.layer?.sublayers ?? []).compactMap { ($0 as? CAShapeLayer)?.fillColor }
                XCTAssertEqual(fills, [ColorToken.srgb(want, alpha: 1).cgColor], "\(tint) \(accent ?? 0)")
            }
        }
    }

    /// Shampoo's selected row is pale in a dark app too, and what is on
    /// it dark: AppKit's rows by their appearance, SwiftUI's by asking.
    func testAPastelSelectionTakesDarkInksInADarkApp() throws {
        let was = TintStore.shared.tint, appearance = NSApplication.shared.appearance
        let saved = UserDefaults.standard.string(forKey: TintPreference.defaultsKey)
        defer {
            TintStore.shared.set(was)
            UserDefaults.standard.set(saved, forKey: TintPreference.defaultsKey)
            NSApp.appearance = appearance
        }
        NSApp.appearance = NSAppearance(named: .darkAqua)
        let list = DndListView()
        list.applyTokens(ground: .surface1)
        XCTAssertNil(list.darkSelectionAppearance)
        TintStore.shared.set(.pink)
        list.applyTokens(ground: .surface1)
        let marker = try XCTUnwrap(list.darkSelectionAppearance)

        func hex(_ color: NSColor, under appearance: NSAppearance) throws -> Int {
            var out: NSColor?
            appearance.performAsCurrentDrawingAppearance { out = NSColor(cgColor: color.cgColor) }
            let c = try XCTUnwrap(out?.usingColorSpace(.sRGB))
            return [c.redComponent, c.greenComponent, c.blueComponent].reduce(0) { $0 << 8 | Int(($1 * 255).rounded()) }
        }
        let ink = ColorToken.textPrimary.value(.onSelection, tint: .pink)
        let dark = try XCTUnwrap(NSAppearance(named: .darkAqua))
        XCTAssertEqual(try hex(.textPrimary, under: marker), ink)
        XCTAssertEqual(try hex(.selection, under: marker), 0xffcff1)
        XCTAssertEqual(try hex(NSColor.textPrimary.selectionInk, under: dark), ink)
        XCTAssertEqual(
            try hex(.textPrimary, under: dark), ColorToken.textPrimary.value(.dark, tint: .pink))
    }
}
