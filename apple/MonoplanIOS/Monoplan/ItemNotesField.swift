// The item page's notes, edited where they are shown
// (spec/notes-plan.md "Native clients"): plain text in a field that
// grows with it, no editor of its own. A tap puts the caret in; a drag
// on the page puts the keyboard down (no tick). There is nothing to
// cancel: what was typed is written when the caret leaves, when the
// page is left, and when the app leaves the screen.
//
// A write is the text here beside the notes as they were when the
// caret went in (`Engine.editNotes`), which the engine merges onto the
// notes as they stand: notes changed on another device meanwhile keep
// both edits, and the field shows the merge once the caret is out.

import MonoplanCore
import SwiftUI

struct ItemNotesField: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.scenePhase) private var scenePhase
    let ref: ItemRef
    /// The notes as the engine has them.
    let notes: String
    /// The caret is in the field. The page sets it to start typing (a
    /// capture's way in).
    @Binding var editing: Bool
    @State private var text: String
    /// The notes as the engine last had them from here.
    @State private var base: String
    /// One stay of the caret is one stretch of editing to the engine.
    @State private var session = UInt64.random(in: .min ... .max)
    @FocusState private var focused: Bool

    init(ref: ItemRef, notes: String, editing: Binding<Bool>) {
        self.ref = ref
        self.notes = notes
        _editing = editing
        _text = State(initialValue: notes)
        _base = State(initialValue: notes)
    }

    /// Write what was typed since the last write, if anything was.
    private func write() {
        guard text != base else { return }
        model.editNotes(ref, base: base, text: text, session: session)
        base = text
    }

    var body: some View {
        TextField("Notes", text: $text, axis: .vertical)
            .focused($focused)
            // At least a row's height to aim at, all the way across.
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .topLeading)
            .contentShape(Rectangle())
            .onTapGesture { focused = true }
            .accessibilityLabel("Notes")
            .onAppear { if editing { focused = true } }
            .onChange(of: editing) { if focused != editing { focused = editing } }
            .onChange(of: focused) {
                if focused {
                    session = UInt64.random(in: .min ... .max)
                } else {
                    write()
                }
                if editing != focused { editing = focused }
            }
            // Notes changed elsewhere (or merged by the engine) show
            // once nothing is being typed over them.
            .onChange(of: notes) {
                guard !focused else { return }
                text = notes
                base = notes
            }
            // The app may not come back from the background.
            .onChange(of: scenePhase) { if scenePhase != .active { write() } }
            // The page left with the caret still in.
            .onDisappear(perform: write)
    }
}
