// A system-wide keyboard shortcut, for the quick entry
// (spec/quick-entry.md). The Carbon Event Manager's
// `RegisterEventHotKey`: public, documented, allowed in the sandbox,
// and unlike a global `NSEvent` monitor it needs no Accessibility
// permission and swallows the keystroke, so the app in front never sees
// it. One shortcut per process, which is all the app has.

import Carbon.HIToolbox
import MonoplanMacKit

final class GlobalHotKey {
    static let shared = GlobalHotKey()

    /// Called on the main thread on each press.
    var onPress: (() -> Void)?

    private var hotKey: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private(set) var registered: QuickEntryShortcut?

    private init() {}

    /// Puts `shortcut` in place of whatever was registered; nil leaves
    /// none. False when the system refused it (another app holds it).
    @discardableResult
    func register(_ shortcut: QuickEntryShortcut?) -> Bool {
        unregister()
        guard let shortcut else { return true }
        installHandler()
        let id = EventHotKeyID(signature: OSType(0x4D4F_4E4F) /* "MONO" */, id: 1)
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(
            shortcut.keyCode, shortcut.modifiers, id, GetApplicationEventTarget(), 0, &ref)
        guard status == noErr, let ref else { return false }
        hotKey = ref
        registered = shortcut
        return true
    }

    func unregister() {
        if let hotKey { UnregisterEventHotKey(hotKey) }
        hotKey = nil
        registered = nil
    }

    private func installHandler() {
        guard handler == nil else { return }
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(
            GetApplicationEventTarget(),
            { _, _, _ in
                DispatchQueue.main.async { GlobalHotKey.shared.onPress?() }
                return noErr
            },
            1, &spec, nil, &handler)
    }
}
