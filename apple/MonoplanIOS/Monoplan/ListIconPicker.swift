// A list's icon (`spec/data-model.md`, ListMeta `icon`) on iOS: its glyph
// wherever a list is shown, and the picker its page's "..." menu opens.
// The icons are the web's set, as template image sets in the asset
// catalog (`Assets.xcassets/ListIcons`, written by
// `bun run gen:list-icons`); the stored form and the order are the Kit's
// `ListIcon` / `ListIconArt`. The web's `ListIcon.tsx` and
// `IconPicker.tsx`, the Mac's `ListIconViews.swift` and
// `ListIconPicker.swift`.

import MonoplanMacKit
import SwiftUI
import UIKit

extension ListColor {
    /// The colour token, light or dark as the screen is.
    var swiftUIColor: Color {
        let token = token
        return Color(UIColor { traits in
            let hex = traits.userInterfaceStyle == .dark ? token.dark : token.light
            return UIColor(
                red: CGFloat((hex >> 16) & 0xff) / 255,
                green: CGFloat((hex >> 8) & 0xff) / 255,
                blue: CGFloat(hex & 0xff) / 255,
                alpha: 1)
        })
    }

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

extension MonoplanMacKit.ListIcon {
    /// The icon's image set in the asset catalog.
    var assetName: String { "ListIcon-\(name)" }
}

/// A list's glyph: the Inbox's tray (the calendar when it stands for a
/// dated item's Calendar), else the list's icon in its colour, or in the
/// foreground style around it without one.
struct ListGlyph: View {
    let listId: String
    /// The stored value (`ListInfo.icon`).
    let icon: String?
    /// Inbox standing for the Calendar (a dated item with no list).
    var calendar = false

    var body: some View {
        if listId == "inbox" {
            CatalogIcon(name: calendar ? "Calendar" : "Inbox")
        } else {
            let parsed = MonoplanMacKit.ListIcon(stored: icon)
            if let color = parsed.color {
                CatalogIcon(name: parsed.assetName).foregroundStyle(color.swiftUIColor)
            } else {
                CatalogIcon(name: parsed.assetName)
            }
        }
    }
}

/// The picker, in a sheet: a row of seven swatches (plain, then the six
/// colours) over a seven-column grid of the icons; only the chosen icon
/// takes the chosen colour. A swatch writes at once and leaves the sheet
/// up; an icon writes and closes it.
struct ListIconPicker: View {
    private static let columns = 7
    /// Plain (no colour) first, then the colours: one over each column.
    private static let swatches: [ListColor?] = [nil] + ListColor.allCases

    @Environment(\.dismiss) private var dismiss
    /// What the list has now; the sheet keeps its own copy as it writes,
    /// so a swatch shows at once.
    @State private var icon: MonoplanMacKit.ListIcon
    let apply: (MonoplanMacKit.ListIcon) -> Void

    init(icon: MonoplanMacKit.ListIcon, apply: @escaping (MonoplanMacKit.ListIcon) -> Void) {
        _icon = State(initialValue: icon)
        self.apply = apply
    }

    private var grid: [GridItem] {
        Array(repeating: GridItem(.flexible(), spacing: 4), count: Self.columns)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 12) {
                    LazyVGrid(columns: grid, spacing: 4) {
                        ForEach(Array(Self.swatches.enumerated()), id: \.offset) { _, color in
                            swatch(color)
                        }
                    }
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel(Text("Colour"))
                    Divider()
                    LazyVGrid(columns: grid, spacing: 4) {
                        ForEach(ListIconArt.all, id: \.name) { entry in
                            cell(entry.name)
                        }
                    }
                }
                .padding()
            }
            .navigationTitle("List Icon")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func swatch(_ color: ListColor?) -> some View {
        let chosen = icon.color == color
        let fill = color?.swiftUIColor ?? Color.secondary
        let label = color?.label ?? String(localized: "No Colour")
        return Button {
            icon.color = color
            apply(icon)
        } label: {
            Circle()
                .fill(fill)
                .frame(width: 26, height: 26)
                // The chosen swatch: a ring in its own colour, set off
                // from the dot by the sheet's ground.
                .overlay(Circle().stroke(chosen ? fill : .clear, lineWidth: 2).padding(-5))
                .frame(maxWidth: .infinity, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityAddTraits(chosen ? .isSelected : [])
    }

    private func cell(_ name: String) -> some View {
        let chosen = icon.name == name
        return Button {
            icon.name = name
            apply(icon)
            dismiss()
        } label: {
            Image("ListIcon-\(name)")
                .resizable()
                .scaledToFit()
                .frame(width: 24, height: 24)
                .foregroundStyle(chosen ? icon.color?.swiftUIColor ?? Color.secondary : Color.secondary)
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(
                    RoundedRectangle(cornerRadius: 10)
                        .fill(chosen ? Color(uiColor: .tertiarySystemFill) : .clear))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Self.title(name))
        .accessibilityAddTraits(chosen ? .isSelected : [])
    }

    /// "birthday-2" → "Birthday": English only, as on the web and the Mac.
    private static func title(_ name: String) -> String {
        let words = name.split(separator: "-").filter { Int($0) == nil }.joined(separator: " ")
        return words.prefix(1).uppercased() + words.dropFirst()
    }
}
