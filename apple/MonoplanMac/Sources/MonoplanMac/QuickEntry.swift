// Quick entry (spec/quick-entry.md): a shortcut from anywhere opens a
// glass bar with a text area, "Quick entry", that wraps and grows a
// line at a time, and under it the list it goes to (the Inbox unless
// another is picked) on the left, a grey cancel and a blue tick on the
// right. Return or the tick adds the text to that list (the Inbox is
// Home's, which is what the window's Inbox capture does too), its first
// line the title and the rest the notes, and shuts the bar; ⇧↩ or ⌥↩ breaks the line; Escape
// or the cross shuts it and drops the text. A click anywhere else only
// hides it: the text is still there on the next open.
//
// The bar is a non-activating panel, so opening it over another app
// leaves that app in front and the window where it was: the panel takes
// the keyboard without the app coming forward. Search's glass and
// shadow (`SearchPanel.backdrop`), and its arrival.

import AppKit
import MonoplanCore
import MonoplanMacKit
import SwiftUI

final class QuickEntryController: NSObject, NSWindowDelegate, NSTextViewDelegate {
    private let engine: EngineController
    private var panel: QuickEntryPanel?
    private let text = EntryTextView()
    private let scroll = NSScrollView()
    private lazy var confirmButton = RoundButton(
        symbol: "checkmark", fill: .accent, ink: .surface1,
        label: String(localized: "Add"), target: self, action: #selector(confirm))
    /// Where the item goes: the Inbox unless another list is picked,
    /// in the item panel's list field (`ListField`), search and all.
    private let lists = QuickEntryLists()
    private lazy var listPicker = NSHostingView(rootView: QuickEntryListPicker(
        model: lists, closed: { [weak self] in self?.focusText() }))
    private lazy var cancelButton = RoundButton(
        symbol: "xmark", fill: ColorToken.textPrimary.tint(0.1), ink: .textSecondary,
        label: String(localized: "Cancel"), target: self, action: #selector(cancel))
    /// A create is out: Return again must not add the item twice.
    private var sending = false
    private var shortcutObserver: NSObjectProtocol?
    /// Where the bar's glass tops out on screen, kept as it grows.
    private var glassTop: CGFloat = 0

    static let width: CGFloat = 560
    static let font = NSFont.systemFont(ofSize: 18)
    /// The text's inset from the glass's edges.
    static let inset = NSEdgeInsets(top: 16, left: 20, bottom: 0, right: 20)
    /// The gap between the text and the buttons, and under the buttons.
    static let buttonGap: CGFloat = 10
    static let bottom: CGFloat = 14
    /// The list field's least width while its search box is open.
    static let pickerWidth: CGFloat = 130
    /// The text area grows a line at a time from `minLines`, and
    /// scrolls past `maxLines`.
    static let minLines = 2
    static let maxLines = 8

    init(engine: EngineController) {
        self.engine = engine
        super.init()
        GlobalHotKey.shared.onPress = { [weak self] in self?.toggle() }
        GlobalHotKey.shared.register(QuickEntryShortcut.load())
        // Settings › General's recorder writes the default; follow it.
        shortcutObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: nil, queue: .main
        ) { _ in
            let shortcut = QuickEntryShortcut.load()
            guard !QuickEntryRecording.active, GlobalHotKey.shared.registered != shortcut else { return }
            GlobalHotKey.shared.register(shortcut)
        }
    }

    // MARK: Showing

    func toggle() {
        if let panel, panel.isKeyWindow { hide() } else { show() }
    }

    func show() {
        let panel = self.panel ?? makePanel()
        self.panel = panel
        let visible = panel.isVisible
        place()
        if !visible { panel.alphaValue = 0 }
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(text)
        // The caret at the end of a kept draft, not the whole selected.
        text.setSelectedRange(NSRange(location: text.string.utf16.count, length: 0))
        text.scrollRangeToVisible(text.selectedRange())
        if !visible { panel.appear() }
        updateConfirm()
        readLists()
    }

    /// Every workspace's active lists, read again at each open so the
    /// field has what the sidebar has. A pick whose list has gone falls
    /// back to the Inbox.
    private func readLists() {
        engine.calls?.run({ engine in
            try engine.workspaces().map { workspace in
                NavSection(
                    workspace: workspace,
                    lists: try engine.lists(workspace: workspace.home ? nil : workspace.docId, filter: .all))
            }
        }) { [weak self] result in
            guard let self, case .success(let sections) = result else { return }
            self.lists.sections = sections
        }
    }

    /// The caret back in the text, as the list field shuts.
    private func focusText() {
        DispatchQueue.main.async { [weak self] in
            guard let self, let panel = self.panel, panel.isVisible else { return }
            panel.makeFirstResponder(self.text)
        }
    }

    private func hide() {
        panel?.orderOut(nil)
    }

    /// Centred on the screen the pointer is on, its top a fifth of the
    /// way down.
    private func place() {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        guard let area = screen?.visibleFrame else { return }
        glassTop = area.maxY - area.height / 5
        resize(midX: area.midX)
    }

    /// The text's lines, clamped, and the buttons' row under them; the
    /// glass's top stays put, so it grows downwards.
    private func resize(midX: CGFloat? = nil) {
        guard let panel else { return }
        let lineHeight = ceil(NSLayoutManager().defaultLineHeight(for: Self.font))
        var used = lineHeight
        if let layout = text.layoutManager, let container = text.textContainer {
            layout.ensureLayout(for: container)
            used = max(lineHeight, ceil(layout.usedRect(for: container).height))
        }
        let textHeight = min(max(used, lineHeight * CGFloat(Self.minLines)), lineHeight * CGFloat(Self.maxLines))
        let glass = Self.inset.top + textHeight + Self.buttonGap + RoundButton.side + Self.bottom
        let margin = SearchPanel.margin
        let size = NSSize(width: Self.width + 2 * margin, height: glass + 2 * margin)
        let x = (midX ?? panel.frame.midX) - size.width / 2
        let frame = NSRect(x: x, y: glassTop - glass - margin, width: size.width, height: size.height)
        guard frame != panel.frame else { return }
        panel.setFrame(frame, display: true)
    }

    private func makePanel() -> QuickEntryPanel {
        let panel = QuickEntryPanel()
        panel.delegate = self

        text.isRichText = false
        text.importsGraphics = false
        text.allowsUndo = true
        text.drawsBackground = false
        text.font = Self.font
        text.textColor = .textPrimary
        text.typingAttributes = [.font: Self.font, .foregroundColor: NSColor.textPrimary]
        text.textContainerInset = .zero
        text.textContainer?.lineFragmentPadding = 0
        text.textContainer?.widthTracksTextView = true
        text.isVerticallyResizable = true
        text.isHorizontallyResizable = false
        text.autoresizingMask = [.width]
        text.minSize = .zero
        text.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        text.placeholder = NSAttributedString(
            string: String(localized: "Quick entry"),
            attributes: [.foregroundColor: NSColor.textMuted, .font: Self.font])
        text.setAccessibilityLabel(String(localized: "Quick entry"))
        text.delegate = self

        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = text

        let buttons = NSStackView(views: [cancelButton, confirmButton])
        buttons.orientation = .horizontal
        buttons.spacing = 8

        listPicker.setContentHuggingPriority(.required, for: .vertical)
        listPicker.setContentHuggingPriority(.required, for: .horizontal)
        listPicker.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let content = NSView()
        for view in [scroll, buttons, listPicker] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: content.topAnchor, constant: Self.inset.top),
            scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: Self.inset.left),
            scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -Self.inset.right),
            buttons.topAnchor.constraint(equalTo: scroll.bottomAnchor, constant: Self.buttonGap),
            buttons.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -14),
            buttons.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -Self.bottom),
            // Its text under the text area's, level with the buttons.
            // Its content under the text area's, its fill bleeding past.
            listPicker.leadingAnchor.constraint(
                equalTo: content.leadingAnchor, constant: Self.inset.left - PanelBox.inset),
            listPicker.centerYAnchor.constraint(equalTo: buttons.centerYAnchor),
            // Its own width (`QuickEntryListPicker`), short of the buttons.
            listPicker.trailingAnchor.constraint(lessThanOrEqualTo: buttons.leadingAnchor, constant: -12),
        ])
        text.frame = NSRect(
            x: 0, y: 0, width: Self.width - Self.inset.left - Self.inset.right, height: 0)

        panel.contentView = SearchPanel.backdrop(around: content)
        return panel
    }

    // MARK: Acting

    /// The first line is the item's title; any lines after it are its
    /// notes, written in the same go (an item's title is one line).
    @objc func confirm() {
        let entry = text.string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !entry.isEmpty, !sending else { return }
        guard let calls = engine.calls else {
            NSSound.beep()
            return
        }
        let parts = entry.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
        let title = parts[0].trimmingCharacters(in: .whitespaces)
        let notes = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespacesAndNewlines) : ""
        let target = lists.target
        sending = true
        calls.run({ engine in
            let id = try engine.addItem(workspace: target.workspace, list: target.list, text: title, top: false)
            if !notes.isEmpty {
                // The item is made either way: a failed notes write is
                // not a reason to send it again.
                _ = try? engine.editNotes(
                    workspace: target.workspace, id: id, base: "", text: notes,
                    session: UInt64.random(in: 1...UInt64.max))
            }
        }) { [weak self] result in
            guard let self else { return }
            self.sending = false
            switch result {
            case .success:
                self.clear()
                self.hide()
            case .failure(let error):
                // The text stays, to send again.
                NSLog("MonoplanMac: quick entry: %@", engineErrorMessage(error))
                NSSound.beep()
            }
        }
    }

    @objc func cancel() {
        clear()
        hide()
    }

    /// Back to an empty Inbox entry.
    private func clear() {
        lists.target = .inbox
        lists.picking = false
        text.string = ""
        text.undoManager?.removeAllActions()
        textChanged()
    }

    private func updateConfirm() {
        confirmButton.isEnabled = !text.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func textChanged() {
        updateConfirm()
        resize()
        text.needsDisplay = true
    }

    func textDidChange(_ notification: Notification) {
        textChanged()
    }

    /// Return adds, ⇧↩ or ⌥↩ breaks the line, Escape drops it all.
    func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)):
            let mods = NSApp.currentEvent?.modifierFlags.intersection(.deviceIndependentFlagsMask) ?? []
            if mods.contains(.shift) || mods.contains(.option) {
                textView.insertNewlineIgnoringFieldEditor(nil)
            } else {
                confirm()
            }
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            cancel()
            return true
        default:
            return false
        }
    }

    /// A click elsewhere: out of the way, the draft kept.
    func windowDidResignKey(_ notification: Notification) {
        hide()
    }
}

/// A list the bar can add to: a typed call's workspace (nil for Home)
/// and the list's id.
struct QuickEntryTarget: Equatable {
    var workspace: String?
    var list: String

    static let inbox = QuickEntryTarget(workspace: nil, list: MainWindowModel.inbox)
}

/// The workspaces' lists as last read and the one picked.
final class QuickEntryLists: ObservableObject {
    @Published var sections: [NavSection] = [] {
        didSet {
            // A pick whose list has gone: back to the Inbox.
            if !options(target.workspace).contains(where: { $0.id == target.list }) { target = .inbox }
        }
    }
    @Published var target = QuickEntryTarget.inbox
    /// The search box is open.
    @Published var picking = false

    private func section(_ workspace: String?) -> NavSection? {
        sections.first { $0.target == workspace }
    }

    /// A workspace's Inbox, then its active lists: the item panel's
    /// rows (`MainWindowModel.moveLists`).
    func options(_ workspace: String?) -> [PanelList] {
        [PanelList(id: MainWindowModel.inbox, name: String(localized: "Inbox"), icon: nil)]
            + (section(workspace)?.userLists ?? []).map { PanelList(id: $0.id, name: $0.name, icon: $0.icon) }
    }

    /// Every workspace but the picked one's.
    var others: [PanelListGroup] {
        sections.filter { $0.target != target.workspace }.map {
            PanelListGroup(
                workspace: $0.target, name: Self.label($0.workspace), shared: !$0.workspace.home,
                lists: options($0.target))
        }
    }

    /// The picked workspace's name when it is a shared one.
    var sharedName: String? {
        guard let found = section(target.workspace)?.workspace, !found.home else { return nil }
        return Self.label(found)
    }

    var current: ListFieldValue {
        let list = options(target.workspace).first { $0.id == target.list }
        return ListFieldValue(
            listId: target.list, label: list?.name ?? String(localized: "Inbox"), icon: list?.icon,
            dated: false, locked: false)
    }

    private static func label(_ workspace: WorkspaceInfo) -> String {
        workspace.home ? String(localized: "Personal") : (workspace.name ?? workspace.docId)
    }
}

/// The bar's list field: the item panel's, picking where the new item
/// goes rather than moving one.
struct QuickEntryListPicker: View {
    @ObservedObject var model: QuickEntryLists
    let closed: () -> Void

    var body: some View {
        ListField(
            current: model.current, workspaceName: model.sharedName,
            lists: model.options(model.target.workspace), others: model.others,
            pick: { model.target.list = $0 },
            pickAcross: { model.target = QuickEntryTarget(workspace: $0, list: $1) },
            opened: { model.picking = true },
            closed: {
                model.picking = false
                closed()
            },
            hint: Text("Picks the list the item is added to"),
            filled: false)
        // As wide as the list's name at rest; open, the search box is
        // at least `pickerWidth`.
        .frame(minWidth: model.picking ? QuickEntryController.pickerWidth : nil, alignment: .leading)
        .fixedSize(horizontal: true, vertical: false)
        // The box's fill reaches `PanelBox.inset` past its content on
        // each side: room for it inside the hosting view, which clips.
        .padding(.horizontal, PanelBox.inset)
    }
}

/// The bar's text area: a plain text view that shows its placeholder
/// while empty (`NSTextView` has no public one).
final class EntryTextView: NSTextView {
    var placeholder: NSAttributedString?

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard string.isEmpty, let placeholder else { return }
        placeholder.draw(at: NSPoint(x: textContainerInset.width, y: textContainerInset.height))
    }
}

/// Borderless and non-activating: it takes the keyboard while the app
/// in front stays in front. Over every Space and full-screen app.
final class QuickEntryPanel: SearchPanel {
    init() {
        super.init(styleMask: [.borderless, .nonactivatingPanel])
        level = .floating
        hidesOnDeactivate = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
    }

    /// The app may not be active, so the main menu's Edit items never
    /// get the keys: the field's editing commands are sent here.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard mods == .command || mods == [.command, .shift] else { return super.performKeyEquivalent(with: event) }
        let action: Selector?
        switch (event.charactersIgnoringModifiers?.lowercased(), mods.contains(.shift)) {
        case ("x", false): action = #selector(NSText.cut(_:))
        case ("c", false): action = #selector(NSText.copy(_:))
        case ("v", false): action = #selector(NSText.paste(_:))
        case ("a", false): action = #selector(NSText.selectAll(_:))
        case ("z", false): action = Selector(("undo:"))
        case ("z", true): action = Selector(("redo:"))
        default: action = nil
        }
        if let action, NSApp.sendAction(action, to: nil, from: self) { return true }
        return super.performKeyEquivalent(with: event)
    }
}

/// The bar's two buttons: a filled circle with a symbol on it, dimmed
/// while it cannot act.
final class RoundButton: NSButton {
    private let fill: NSColor
    private let ink: NSColor
    static let side: CGFloat = 28

    init(symbol: String, fill: NSColor, ink: NSColor, label: String, target: AnyObject, action: Selector) {
        self.fill = fill
        self.ink = ink
        super.init(frame: NSRect(x: 0, y: 0, width: Self.side, height: Self.side))
        self.target = target
        self.action = action
        isBordered = false
        title = ""
        let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .bold)
        image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)?.withSymbolConfiguration(config)
        imagePosition = .imageOnly
        contentTintColor = ink
        toolTip = label
        setAccessibilityLabel(label)
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: Self.side),
            heightAnchor.constraint(equalToConstant: Self.side),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isEnabled: Bool {
        didSet { needsDisplay = true }
    }

    /// A button's alignment rect is inset from its frame by its bezel's
    /// margins, so the 28 × 28 constraints left a frame taller than
    /// wide. This one draws no bezel: the frame is the circle's square.
    override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsetsZero }

    override func draw(_ dirtyRect: NSRect) {
        // The tokens are dynamic: resolved under this view's appearance
        // before their alpha is read.
        let alpha: CGFloat = isEnabled ? 1 : 0.4
        effectiveAppearance.performAsCurrentDrawingAppearance {
            guard let fill = fill.usingColorSpace(.sRGB), let ink = ink.usingColorSpace(.sRGB) else { return }
            fill.withAlphaComponent(fill.alphaComponent * alpha).setFill()
            // A circle whatever the bounds come to.
            let side = min(bounds.width, bounds.height)
            NSBezierPath(ovalIn: NSRect(
                x: bounds.midX - side / 2, y: bounds.midY - side / 2, width: side, height: side)).fill()
            guard let image else { return }
            let size = image.size
            let rect = NSRect(
                x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2,
                width: size.width, height: size.height)
            let tinted = NSImage(size: size, flipped: false) { r in
                image.draw(in: r)
                ink.withAlphaComponent(ink.alphaComponent * alpha).set()
                r.fill(using: .sourceAtop)
                return true
            }
            tinted.draw(in: rect)
        }
    }
}

/// Settings › General's recorder is taking a shortcut: the registered
/// one is let go meanwhile, or pressing it would open the bar rather
/// than be recorded.
enum QuickEntryRecording {
    static var active = false {
        didSet {
            guard active != oldValue else { return }
            GlobalHotKey.shared.register(active ? nil : QuickEntryShortcut.load())
        }
    }
}
