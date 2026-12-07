// What the item page's views share: the small round button a field
// row ends with, the row of pills that add the fields an item does not
// have yet, the navigation bar of an editor's sheet (cross, title over
// the item's name; a tick too if the editor asks for one) and of one
// that is a search (`searchHeader`: the text box and a cross), and the
// page bar's status control and plain status label. The page and each
// editor sit in a `NavigationStack`, so all of these are toolbar items
// and the system draws them as Liquid Glass.

import MonoplanCore
import SwiftUI

/// The round pencil at the trailing edge of a field row that has a
/// value: the one way to change it, the row itself display only. A row
/// with no value has no button and is the target itself (`addsOnTap`).
struct EditBubble: View {
    /// What it edits, for VoiceOver: "date", "location".
    let what: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "pencil")
                .font(.footnote.weight(.semibold))
                .frame(width: 18, height: 18)
        }
        .buttonStyle(.bordered)
        .buttonBorderShape(.circle)
        .accessibilityLabel("Change \(what)")
    }
}

extension View {
    /// A field row with no value is all one target, with no button of
    /// its own: a tap anywhere on it opens the editor, and VoiceOver
    /// reads the row as the button ("Add date"). Once it has a value
    /// only the pencil edits, so a set value is not changed by a stray
    /// tap.
    @ViewBuilder
    func addsOnTap(_ empty: Bool, what: String, action: @escaping () -> Void) -> some View {
        if empty {
            contentShape(Rectangle())
                .onTapGesture(perform: action)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Add \(what)")
                .accessibilityAddTraits(.isButton)
        } else {
            self
        }
    }

    /// An editor's navigation bar: a cross on the left, the field's
    /// name over the item's title (nil where the editor shows the
    /// title itself), a tick on the right, off while there is nothing
    /// valid to keep. An editor where every choice is written as it is
    /// picked has no tick (`done` nil): the cross just closes it.
    func editorHeader(
        title: String, itemTitle: String? = nil, canFinish: Bool = true,
        cancel: @escaping () -> Void, done: (() -> Void)? = nil
    ) -> some View {
        navigationTitle(title)
            .navigationSubtitle(itemTitle ?? "")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", systemImage: "xmark", role: .cancel, action: cancel)
                }
                if let done {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done", systemImage: "checkmark", role: .confirm, action: done)
                            .disabled(!canFinish)
                    }
                }
            }
    }

    /// The bar of a sheet that is a search: no title, the text box as a
    /// glass bubble from the sheet's leading edge across all the width
    /// there is, and a round glass cross after it. There is no tick: a
    /// pick in the sheet is written and closes it; the cross (or a drag
    /// down) keeps nothing.
    ///
    /// Drawn here, over the top of the content, with the navigation
    /// bar hidden: a bar's title slot centres what it holds and gives
    /// it no glass, and its other slots size an item to its content.
    func searchHeader<Box: View>(cancel: @escaping () -> Void, @ViewBuilder box: () -> Box) -> some View {
        toolbar(.hidden, for: .navigationBar)
            .safeAreaInset(edge: .top, spacing: 0) {
                GlassEffectContainer(spacing: 8) {
                    HStack(spacing: 8) {
                        box()
                            .padding(.horizontal, 14)
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            .glassEffect(.regular.interactive(), in: .capsule)
                        Button(action: cancel) {
                            Image(systemName: "xmark")
                                .font(.body.weight(.medium))
                                .frame(width: 44, height: 44)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .glassEffect(.regular.interactive(), in: .circle)
                        .accessibilityLabel("Cancel")
                    }
                }
                .padding(.horizontal)
                // Clear of the sheet's grabber.
                .padding(.top, 18)
                .padding(.bottom, 8)
            }
    }
}

/// The page's margin: the pill row reaches through it to the page's
/// edges.
let itemPageMargin: CGFloat = 16

/// The fields an item does not have yet, as a row of pills under the
/// ones it has: date, location, a subtask, assignment, a file. A tap adds the field, which
/// then has a row of its own above and its pill goes; with nothing
/// left to add the row goes too. Each pill is there when its action
/// is: no "Assign" outside a shared workspace, no "Upload file" without
/// an account to hold the bytes. Pills that do not fit are reached by
/// swiping the row sideways, which runs out to the page's edges. A
/// divider over the row sets it off from the fields above; it goes
/// with the row.
struct ItemPillRow: View {
    var date: (() -> Void)?
    var place: (() -> Void)?
    var subtask: (() -> Void)?
    var assign: (() -> Void)?
    var attach: ((AttachSource) -> Void)?

    var body: some View {
        if date != nil || place != nil || subtask != nil || assign != nil || attach != nil {
            VStack(alignment: .leading, spacing: 14) {
                Divider()
                ScrollView(.horizontal) {
                    HStack(spacing: 8) {
                        if let date {
                            let what = String(localized: "date")
                            Button(action: date) {
                                FieldPill(text: String(localized: "Date")) { Image(systemName: "calendar") }
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Add \(what)")
                        }
                        if let place {
                            let what = String(localized: "location")
                            Button(action: place) {
                                FieldPill(text: String(localized: "Location")) { PinIcon(size: 15) }
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Add \(what)")
                        }
                        if let subtask {
                            Button(action: subtask) {
                                FieldPill(text: String(localized: "Subtask")) { Image(systemName: "checklist") }
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Add subtask")
                        }
                        if let assign {
                            Button(action: assign) {
                                FieldPill(text: String(localized: "Assign")) { Image(systemName: "person") }
                            }
                            .buttonStyle(.plain)
                            .accessibilityHint("Assigns the item to a member")
                        }
                        if let attach {
                            Menu {
                                AttachSourceButtons(pick: attach)
                            } label: {
                                FieldPill(text: String(localized: "Upload file")) {
                                    Image("Upload").resizable().frame(width: 15, height: 15)
                                }
                            }
                        }
                    }
                }
                .scrollIndicators(.hidden)
                .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
                .contentMargins(.horizontal, itemPageMargin, for: .scrollContent)
                .padding(.horizontal, -itemPageMargin)
            }
        }
    }
}

/// One pill: an icon and a word on a faint capsule, a little shorter
/// than a field.
private struct FieldPill<Icon: View>: View {
    let text: String
    @ViewBuilder let icon: Icon

    var body: some View {
        HStack(spacing: 6) {
            icon.foregroundStyle(.secondary)
            Text(text)
                .lineLimit(1)
                .foregroundStyle(.primary)
        }
        .font(.subheadline)
        .padding(.horizontal, 12)
        .frame(minHeight: 36)
        .background(.quaternary.opacity(0.5), in: Capsule())
        .contentShape(Capsule())
    }
}

/// An item's status control, at the bar's leading edge (beside the
/// back button on a pushed page): the checkbox and
/// the workflow state beside it as one glass control with two halves
/// and a hairline between them, as the Mac's segmented status control
/// has (UIKit has no segmented control whose segments are a button and
/// a menu, so the line is drawn here). The item's page puts a checkbox
/// that ticks in the first half; a capture, with nothing to tick yet,
/// the drawing alone.
struct SheetStatusControl<Check: View, StateMenu: View>: ToolbarContent {
    @ViewBuilder let check: Check
    @ViewBuilder let menu: StateMenu

    /// The space each side of the hairline, less on the label's side
    /// because the bar puts a few points of its own around the menu.
    private let checkGap: CGFloat = 9
    private let stateGap: CGFloat = 6
    /// The hairline's height: about the label's line.
    private let dividerHeight: CGFloat = 18

    var body: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            HStack(spacing: 0) {
                check
                Divider()
                    .frame(height: dividerHeight)
                    .padding(.leading, checkGap)
                    .padding(.trailing, stateGap)
                    .accessibilityHidden(true)
                menu
            }
            .padding(.horizontal, 6)
            .fixedSize()
        }
    }
}

/// A workflow state as a pull-down menu: the picked state ticked, its
/// name as the label (the web dialog's status badge).
struct ItemStateMenu: View {
    let states: [ItemState]
    let picked: ItemState
    /// What the label says: the picked state's name, unless the caller
    /// shows the item's own state under a stand-in pick (an event).
    let label: String
    var name: (ItemState) -> String = { $0.label }
    let pick: (ItemState) -> Void

    var body: some View {
        Menu {
            Picker("Status", selection: Binding(
                get: { picked },
                set: { if $0 != picked { pick($0) } }
            )) {
                ForEach(states, id: \.self) { state in
                    Text(name(state)).tag(state)
                }
            }
        } label: {
            // No chevrons after the label: the bar is busy enough.
            Text(label)
                .font(.subheadline.weight(.medium))
                // The bar's full height, for the tap.
                .frame(minHeight: 36)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .sensoryFeedback(.selection, trigger: label)
        .accessibilityLabel("Status")
        .accessibilityValue(label)
    }
}

/// A checkbox that does nothing and a word beside it, where an item's status control goes: "Binned" on a binned
/// item, nothing on one that has not loaded. No glass behind it: it is
/// not a button.
struct SheetStatusLabel: ToolbarContent {
    let state: ItemState
    let text: String

    var body: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            HStack(spacing: 10) {
                ItemCheckbox(state: state)
                Text(text)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)
            }
            .fixedSize()
        }
        .sharedBackgroundVisibility(.hidden)
    }
}
