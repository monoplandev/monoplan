// Settings › General's quick entry shortcut (spec/quick-entry.md): a
// button showing the shortcut that, clicked, takes the next keystroke
// with ⌘, ⌃ or ⌥ as the new one. Escape stops without a change;
// Delete, or the cross beside it, leaves no shortcut. While it listens
// the registered shortcut is let go (`QuickEntryRecording`), so
// pressing it again records it rather than opening the bar.

import AppKit
import Carbon.HIToolbox
import MonoplanMacKit
import SwiftUI

struct ShortcutRecorder: View {
    @State private var shortcut = QuickEntryShortcut.load()
    @State private var recording = false
    /// The system refused the last one: another app has it.
    @State private var taken = false
    @State private var monitor: Any?

    var body: some View {
        HStack(spacing: 6) {
            if taken {
                Text("In use by another app").foregroundStyle(.danger)
            }
            Button(action: { recording ? stop() : start() }) {
                Text(label).frame(minWidth: 110)
            }
            if shortcut != nil, !recording {
                Button(action: { set(nil) }) {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.textSecondary)
                }
                .buttonStyle(.plain)
                .help("Remove Shortcut")
                .accessibilityLabel("Remove Shortcut")
            }
        }
        .onDisappear { stop() }
    }

    private var label: String {
        if recording { return String(localized: "Type Shortcut…") }
        return shortcut?.display ?? String(localized: "Record Shortcut")
    }

    private func start() {
        recording = true
        QuickEntryRecording.active = true
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            take(event)
            return nil
        }
    }

    private func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        guard recording else { return }
        recording = false
        QuickEntryRecording.active = false
    }

    private func take(_ event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        var modifiers: UInt32 = 0
        if flags.contains(.command) { modifiers |= QuickEntryShortcut.command }
        if flags.contains(.shift) { modifiers |= QuickEntryShortcut.shift }
        if flags.contains(.option) { modifiers |= QuickEntryShortcut.option }
        if flags.contains(.control) { modifiers |= QuickEntryShortcut.control }
        let code = Int(event.keyCode)
        if modifiers == 0 && code == kVK_Escape { return stop() }
        if modifiers == 0 && (code == kVK_Delete || code == kVK_ForwardDelete) { return set(nil) }
        guard QuickEntryShortcut.acceptable(modifiers: modifiers) else {
            NSSound.beep()
            return
        }
        set(QuickEntryShortcut(keyCode: UInt32(code), modifiers: modifiers, key: Self.keyLabel(event)))
    }

    private func set(_ new: QuickEntryShortcut?) {
        QuickEntryShortcut.save(new)
        shortcut = new
        if recording {
            stop()
        } else {
            GlobalHotKey.shared.register(new)
        }
        taken = new != nil && GlobalHotKey.shared.registered != new
    }

    /// What a menu would print for the key.
    private static func keyLabel(_ event: NSEvent) -> String {
        switch Int(event.keyCode) {
        case kVK_Space: return "Space"
        case kVK_Return: return "↩"
        case kVK_Tab: return "⇥"
        case kVK_Delete: return "⌫"
        case kVK_ForwardDelete: return "⌦"
        case kVK_Escape: return "⎋"
        case kVK_LeftArrow: return "←"
        case kVK_RightArrow: return "→"
        case kVK_UpArrow: return "↑"
        case kVK_DownArrow: return "↓"
        case kVK_F1: return "F1"
        case kVK_F2: return "F2"
        case kVK_F3: return "F3"
        case kVK_F4: return "F4"
        case kVK_F5: return "F5"
        case kVK_F6: return "F6"
        case kVK_F7: return "F7"
        case kVK_F8: return "F8"
        case kVK_F9: return "F9"
        case kVK_F10: return "F10"
        case kVK_F11: return "F11"
        case kVK_F12: return "F12"
        default:
            return (event.charactersIgnoringModifiers ?? "").uppercased()
        }
    }
}
