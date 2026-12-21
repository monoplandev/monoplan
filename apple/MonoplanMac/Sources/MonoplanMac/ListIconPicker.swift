// A list's icon picker (`spec/data-model.md`, ListMeta `icon`): the web's
// `IconPicker.tsx`. A row of seven swatches (plain, then the six colours)
// over a seven-column grid of the curated icons; only the chosen icon
// takes the chosen colour. A swatch applies at once and leaves the
// picker open; an icon applies and closes it. Keys: arrows move the
// cursor, Return picks, 1–7 pick the swatch in that place. Escape
// closes the popover it sits in (`SidebarLists`, "Change Icon…").

import AppKit
import MonoplanMacKit
import SwiftUI

struct ListIconPicker: View {
    /// Up / down arrows step by this.
    static let columns = 7
    private static let cell: CGFloat = 32
    private static let gap: CGFloat = 2
    /// Plain (no colour) first, then the colours: one over each column.
    private static let swatches: [ListColor?] = [nil] + ListColor.allCases

    /// What the list has now; the picker keeps its own copy as it
    /// writes, so a swatch shows at once.
    @State private var icon: ListIcon
    @State private var cursor: Int
    @FocusState private var focused: Bool
    /// The new icon, and whether to close.
    let apply: (ListIcon, Bool) -> Void

    init(icon: ListIcon, apply: @escaping (ListIcon, Bool) -> Void) {
        _icon = State(initialValue: icon)
        _cursor = State(initialValue: max(0, ListIconArt.all.firstIndex { $0.name == icon.name } ?? 0))
        self.apply = apply
    }

    private var grid: [GridItem] {
        Array(repeating: GridItem(.fixed(Self.cell), spacing: Self.gap), count: Self.columns)
    }

    var body: some View {
        VStack(spacing: 8) {
            LazyVGrid(columns: grid, spacing: Self.gap) {
                ForEach(Array(Self.swatches.enumerated()), id: \.offset) { _, color in
                    swatch(color)
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel(Text("Colour"))
            Rectangle().fill(.borderSubtle).frame(height: 1)
            LazyVGrid(columns: grid, spacing: Self.gap) {
                ForEach(Array(ListIconArt.all.enumerated()), id: \.offset) { index, entry in
                    cell(index: index, name: entry.name)
                }
            }
        }
        .padding(8)
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onAppear { focused = true }
        .onKeyPress(.leftArrow) { move(-1) }
        .onKeyPress(.rightArrow) { move(1) }
        .onKeyPress(.upArrow) { move(-Self.columns) }
        .onKeyPress(.downArrow) { move(Self.columns) }
        .onKeyPress(.return) {
            pick(cursor)
            return .handled
        }
        .onKeyPress(characters: .decimalDigits) { press in
            guard let n = Int(press.characters), n >= 1, n <= Self.swatches.count else { return .ignored }
            setColor(Self.swatches[n - 1])
            return .handled
        }
    }

    private func swatch(_ color: ListColor?) -> some View {
        let chosen = icon.color == color
        let fill = color?.swiftUIColor ?? Color.textSecondary
        let label = color?.label ?? String(localized: "No Colour")
        return Circle()
            .fill(fill)
            .frame(width: 18, height: 18)
            // The chosen swatch: a ring in its own colour, set off from
            // the dot by the panel's ground.
            .overlay(Circle().stroke(chosen ? fill : .clear, lineWidth: 1.5).padding(-3.5))
            .frame(width: Self.cell, height: 24)
            .contentShape(Rectangle())
            .onTapGesture { setColor(color) }
            .help(label)
            .accessibilityElement()
            .accessibilityLabel(label)
            .accessibilityAddTraits(chosen ? [.isButton, .isSelected] : .isButton)
    }

    private func cell(index: Int, name: String) -> some View {
        let chosen = icon.name == name
        let image = ListIconArtImages.images[name] ?? NavArt.list
        let title = Self.title(name)
        return Image(nsImage: image)
            .resizable()
            .frame(width: 18, height: 18)
            .foregroundStyle(chosen ? icon.color?.swiftUIColor ?? .textSecondary : .textSecondary)
            .frame(width: Self.cell, height: Self.cell)
            .background(RoundedRectangle(cornerRadius: 6).fill(cursor == index ? Color.surface2 : .clear))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(chosen ? Color.border : .clear))
            .contentShape(Rectangle())
            .onHover { if $0 { cursor = index } }
            .onTapGesture { pick(index) }
            .help(title)
            .accessibilityElement()
            .accessibilityLabel(title)
            .accessibilityAddTraits(chosen ? [.isButton, .isSelected] : .isButton)
    }

    /// "birthday-2" → "Birthday": English only, as on the web.
    private static func title(_ name: String) -> String {
        let words = name.split(separator: "-").filter { Int($0) == nil }.joined(separator: " ")
        return words.prefix(1).uppercased() + words.dropFirst()
    }

    private func move(_ delta: Int) -> KeyPress.Result {
        cursor = min(max(0, cursor + delta), ListIconArt.all.count - 1)
        return .handled
    }

    private func setColor(_ color: ListColor?) {
        icon.color = color
        apply(icon, false)
    }

    private func pick(_ index: Int) {
        guard ListIconArt.all.indices.contains(index) else { return }
        icon.name = ListIconArt.all[index].name
        apply(icon, true)
    }
}
