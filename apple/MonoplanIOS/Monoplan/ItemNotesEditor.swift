// The notes editor, in place of the item's page for as long as it is
// open (spec/notes-plan.md "Native clients"): the item's notes as
// plain text with the keyboard up. The tick keeps what was typed and
// the cross drops it, as in the other editors; unlike theirs, what was
// typed is also kept when the sheet is dragged away or the app leaves
// the screen, since a paragraph is more to lose than a title.
//
// A write is the text here beside the notes as they were when the
// editor opened (`Engine.editNotes`), which the engine merges onto the
// notes as they stand: notes changed on another device meanwhile keep
// both edits, and the page shows the merge once the editor shuts.

import MonoplanCore
import SwiftUI

struct ItemNotesEditor: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.scenePhase) private var scenePhase
    let ref: ItemRef
    let itemTitle: String
    let done: () -> Void
    @State private var text: String
    /// The notes as the engine last had them from here.
    @State private var base: String
    /// One editor open is one stretch of editing to the engine.
    @State private var session = UInt64.random(in: .min ... .max)
    @State private var dropped = false
    @FocusState private var focused: Bool

    init(ref: ItemRef, item: ItemInfo, done: @escaping () -> Void) {
        self.ref = ref
        itemTitle = item.text
        self.done = done
        _text = State(initialValue: item.notes)
        _base = State(initialValue: item.notes)
    }

    /// Write what was typed since the last write, if anything was.
    private func write() {
        guard !dropped, text != base else { return }
        model.editNotes(ref, base: base, text: text, session: session)
        base = text
    }

    var body: some View {
        TextEditor(text: $text)
            .focused($focused)
            .scrollContentBackground(.hidden)
            // The text view's own inset is about 5 pt a side: in line
            // with the page's 16.
            .padding(.horizontal, 11)
            .overlay(alignment: .topLeading) {
                if text.isEmpty {
                    Text("Notes")
                        .foregroundStyle(.tertiary)
                        .padding(.horizontal, 16)
                        .padding(.top, 8)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .accessibilityLabel("Notes")
            .editorHeader(
                title: String(localized: "Notes"), itemTitle: itemTitle,
                cancel: {
                    dropped = true
                    done()
                },
                done: {
                    write()
                    done()
                })
            .onAppear { focused = true }
            // The app may not come back from the background.
            .onChange(of: scenePhase) { if scenePhase != .active { write() } }
            // The sheet dragged away.
            .onDisappear(perform: write)
    }
}
