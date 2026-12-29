// The main menu, shown while the window is open (the app is `.regular`
// then; as a bare status item it has no menu bar). Standard items wired
// to the responder chain: the Edit menu is what makes ⌘Z, ⌘X, ⌘C, ⌘V
// and ⌘A reach a text field at all, since AppKit routes key equivalents
// through the menu. Undo and Redo are the exception, with their own
// target that picks the text's undo or the doc's (`EditUndo.swift`).
//
// The File menu makes things: an item in the list shown, an item from
// the quick entry's bar, a workspace (the app asks for the name and the
// engine does the work).

import AppKit
import MonoplanMacKit

enum MainMenu {
    static func build(
        newWorkspace: Selector, quickEntry: Selector, settings: Selector, target: AnyObject, undo: EditUndo
    ) -> NSMenu {
        let main = NSMenu()

        let app = NSMenu()
        let aboutItem = app.addItem(withTitle: String(localized: "About Monoplan"),
                                    action: #selector(Links.showAbout(_:)), keyEquivalent: "")
        aboutItem.target = Links.shared
        app.addItem(.separator())
        let settingsItem = app.addItem(withTitle: String(localized: "Settings…"), action: settings, keyEquivalent: ",")
        settingsItem.target = target
        app.addItem(.separator())
        app.addItem(withTitle: String(localized: "Hide Monoplan"), action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let hideOthers = app.addItem(withTitle: String(localized: "Hide Others"),
                                     action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        app.addItem(withTitle: String(localized: "Show All"), action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        app.addItem(.separator())
        app.addItem(withTitle: String(localized: "Quit Monoplan"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        main.addItem(submenu(app, title: "Monoplan"))

        let file = NSMenu(title: String(localized: "File"))
        // The toolbar's "+", through the responder chain to the window's
        // split view controller: disabled where the toolbar has none.
        file.addItem(withTitle: String(localized: "New Item"),
                     action: #selector(MainSplitViewController.newItemAtTop(_:)), keyEquivalent: "")
        // Shows the global shortcut as it is set now (`QuickEntryKey`).
        let quickEntryItem = file.addItem(withTitle: String(localized: "Quick Entry"), action: quickEntry, keyEquivalent: "")
        quickEntryItem.target = target
        QuickEntryKey.shared.item = quickEntryItem
        file.delegate = QuickEntryKey.shared
        // ⇧⌘N, Finder's new-folder chord.
        let newWorkspaceItem = file.addItem(withTitle: String(localized: "New Workspace…"), action: newWorkspace, keyEquivalent: "n")
        newWorkspaceItem.keyEquivalentModifierMask = [.command, .shift]
        newWorkspaceItem.target = target
        file.addItem(.separator())
        file.addItem(withTitle: String(localized: "Close"), action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        main.addItem(submenu(file, title: file.title))

        let edit = NSMenu(title: String(localized: "Edit"))
        // The editing text's undo while a field has focus, the doc's
        // otherwise (`EditUndo.swift`).
        let undoItem = edit.addItem(withTitle: String(localized: "Undo"), action: #selector(EditUndo.undo(_:)), keyEquivalent: "z")
        undoItem.target = undo
        let redoItem = edit.addItem(withTitle: String(localized: "Redo"), action: #selector(EditUndo.redo(_:)), keyEquivalent: "z")
        redoItem.keyEquivalentModifierMask = [.command, .shift]
        redoItem.target = undo
        edit.addItem(.separator())
        edit.addItem(withTitle: String(localized: "Cut"), action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: String(localized: "Copy"), action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: String(localized: "Paste"), action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: String(localized: "Select All"), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        edit.addItem(.separator())
        // The item in the panel, through the responder chain to the
        // window's split view controller, which disables them with none.
        edit.addItem(withTitle: String(localized: "Duplicate"),
                     action: #selector(MainSplitViewController.duplicateItem(_:)), keyEquivalent: "d")
        // Plain M and S, shown here and taken by the window's own key
        // handling (`MainSplitViewController.rowKey`); the menu items
        // themselves answer clicks only. Star reads Unstar when every
        // item it would take is starred.
        let moveItem = edit.addItem(withTitle: String(localized: "Move…"),
                                    action: #selector(MainSplitViewController.moveItems(_:)), keyEquivalent: "m")
        moveItem.keyEquivalentModifierMask = []
        let starItem = edit.addItem(withTitle: String(localized: "Star"),
                                    action: #selector(MainSplitViewController.starItems(_:)), keyEquivalent: "s")
        starItem.keyEquivalentModifierMask = []
        // ⌘⌫, as Finder's Move to Bin.
        edit.addItem(withTitle: String(localized: "Move to Bin"),
                     action: #selector(MainSplitViewController.moveItemToBin(_:)), keyEquivalent: "\u{8}")
        edit.addItem(.separator())
        // Search's overlay, through the responder chain to the window's
        // split view controller: disabled with no window in front.
        edit.addItem(withTitle: String(localized: "Find…"),
                     action: #selector(MainSplitViewController.openSearch(_:)), keyEquivalent: "f")
        main.addItem(submenu(edit, title: edit.title))

        // The notes' formatting (spec/notes-plan.md §4), through the responder chain to the notes' text view
        // (`NotesTextView`): disabled anywhere else. Ticked for the
        // selection's styles and the caret's line type.
        let format = NSMenu(title: String(localized: "Format"))
        let styles: [(String, Selector, String, NSEvent.ModifierFlags)] = [
            (String(localized: "Bold"), #selector(NotesTextView.notesBold(_:)), "b", [.command]),
            (String(localized: "Italic"), #selector(NotesTextView.notesItalic(_:)), "i", [.command]),
            (String(localized: "Strikethrough"), #selector(NotesTextView.notesStrike(_:)), "x", [.command, .shift]),
            (String(localized: "Highlight"), #selector(NotesTextView.notesHighlight(_:)), "h", [.command, .shift]),
            (String(localized: "Code"), #selector(NotesTextView.notesCode(_:)), "e", [.command]),
        ]
        for (title, action, key, modifiers) in styles {
            format.addItem(withTitle: title, action: action, keyEquivalent: key).keyEquivalentModifierMask = modifiers
        }
        format.addItem(withTitle: String(localized: "Link…"), action: #selector(NotesTextView.notesLink(_:)), keyEquivalent: "k")
        format.addItem(.separator())
        for (tag, kind) in NotesTextView.lineTypes.enumerated() {
            format.addItem(withTitle: NotesSlashPanel.label(kind), action: #selector(NotesTextView.notesLineType(_:)),
                           keyEquivalent: "").tag = tag
        }
        main.addItem(submenu(format, title: format.title))

        let view = NSMenu(title: String(localized: "View"))
        // AppKit retitles this to "Exit Full Screen" while the window is in
        // full screen. ⌃⌘F is the system binding; fn-F keeps working too.
        let fullScreen = view.addItem(withTitle: String(localized: "Enter Full Screen"),
                                      action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f")
        fullScreen.keyEquivalentModifierMask = [.control, .command]
        main.addItem(submenu(view, title: view.title))

        let window = NSMenu(title: String(localized: "Window"))
        window.addItem(withTitle: String(localized: "Minimize"), action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        window.addItem(withTitle: String(localized: "Zoom"), action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        main.addItem(submenu(window, title: window.title))
        NSApp.windowsMenu = window

        let help = NSMenu(title: String(localized: "Help"))
        let links: [(String, Selector)] = [
            (String(localized: "Website"), #selector(Links.openWebsite(_:))),
            (String(localized: "Privacy Policy"), #selector(Links.openPrivacyPolicy(_:))),
            (String(localized: "Acknowledgements"), #selector(Links.showAcknowledgements(_:))),
        ]
        for (title, action) in links {
            help.addItem(withTitle: title, action: action, keyEquivalent: "").target = Links.shared
        }
        main.addItem(submenu(help, title: help.title))
        // AppKit puts its search field at the top of this one.
        NSApp.helpMenu = help

        return main
    }

    private static func submenu(_ menu: NSMenu, title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.submenu = menu
        return item
    }
}

/// Keeps File › Quick Entry's shortcut the one Settings › General has:
/// read again each time AppKit looks at the menu; none once removed. The
/// global shortcut swallows the keystroke itself (`GlobalHotKey`). A
/// singleton because `NSMenu.delegate` is weak.
final class QuickEntryKey: NSObject, NSMenuDelegate {
    static let shared = QuickEntryKey()
    weak var item: NSMenuItem?

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard let item else { return }
        let shortcut = QuickEntryShortcut.load()
        var modifiers: NSEvent.ModifierFlags = []
        if let bits = shortcut?.modifiers {
            if bits & QuickEntryShortcut.command != 0 { modifiers.insert(.command) }
            if bits & QuickEntryShortcut.shift != 0 { modifiers.insert(.shift) }
            if bits & QuickEntryShortcut.option != 0 { modifiers.insert(.option) }
            if bits & QuickEntryShortcut.control != 0 { modifiers.insert(.control) }
        }
        item.keyEquivalent = shortcut?.menuKey ?? ""
        item.keyEquivalentModifierMask = modifiers
    }
}

/// Targets for menu items that open a page in the browser. A singleton
/// because `NSMenuItem.target` is weak.
final class Links: NSObject {
    static let shared = Links()

    /// The system's About panel, with the website as a link under the
    /// version where the credits go (third-party credits are
    /// Acknowledgements, in the Help menu).
    @objc func showAbout(_ sender: Any?) {
        let site = "monoplan.app"
        let centred = NSMutableParagraphStyle()
        centred.alignment = .center
        let credits = NSAttributedString(string: site, attributes: [
            .link: URL(string: "https://monoplan.app/")!,
            .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize),
            .paragraphStyle: centred,
        ])
        NSApp.orderFrontStandardAboutPanel(options: [.credits: credits])
    }

    /// The acknowledgements window, made on first use and kept.
    private var acknowledgements: NSWindow?

    /// `ACKNOWLEDGEMENTS.md` (the Kit's `Acknowledgements`) as it is, in
    /// a window of its own: the icon sets and the Apache License 2.0
    /// their terms ask the app to carry.
    @objc func showAcknowledgements(_ sender: Any?) {
        if acknowledgements == nil {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 620, height: 640),
                styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
            window.title = String(localized: "Acknowledgements")
            window.isReleasedWhenClosed = false
            let scroll = NSTextView.scrollableTextView()
            let text = scroll.documentView as! NSTextView
            text.isEditable = false
            text.textContainerInset = NSSize(width: 16, height: 16)
            // Monospaced: the licence is laid out in columns of spaces.
            text.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
            text.textColor = .labelColor
            text.string = Acknowledgements.markdown
            window.contentView = scroll
            window.center()
            acknowledgements = window
        }
        NSApp.activate()
        acknowledgements?.makeKeyAndOrderFront(nil)
    }

    @objc func openWebsite(_ sender: Any?) {
        NSWorkspace.shared.open(URL(string: "https://monoplan.app/")!)
    }

    @objc func openPrivacyPolicy(_ sender: Any?) {
        NSWorkspace.shared.open(URL(string: "https://monoplan.app/privacy/")!)
    }
}
