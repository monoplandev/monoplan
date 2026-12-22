// The bar over the keyboard while the notes are typed
// (spec/notes-plan.md §4, "iOS"), there being no Format menu: what a
// line is, a file put in, how deep a line is nested, and the styles of
// what is selected or typed next. It scrolls sideways where it doesn't fit.

import MonoplanCore
import UIKit

final class NotesBar: UIView {
    private weak var view: NotesTextView?
    /// Each button, and whether it is on and can be used at the caret.
    private var buttons: [(button: UIButton, on: (NotesTextView) -> Bool, usable: (NotesTextView) -> Bool)] = []

    /// Files, with an account to hold them.
    private var attach = UIButton()

    private static let height: CGFloat = 44

    init(view: NotesTextView) {
        self.view = view
        super.init(frame: CGRect(x: 0, y: 0, width: 320, height: Self.height + 12))
        autoresizingMask = .flexibleWidth

        let glass = UIVisualEffectView(effect: UIGlassEffect())
        glass.cornerConfiguration = .capsule()
        glass.clipsToBounds = true
        let scroll = UIScrollView()
        scroll.showsHorizontalScrollIndicator = false
        scroll.alwaysBounceHorizontal = false
        let row = UIStackView()
        glass.contentView.addSubview(scroll)
        scroll.addSubview(row)
        addSubview(glass)
        for each in [glass, scroll, row] { each.translatesAutoresizingMaskIntoConstraints = false }
        NSLayoutConstraint.activate([
            glass.leadingAnchor.constraint(equalTo: safeAreaLayoutGuide.leadingAnchor, constant: 8),
            glass.trailingAnchor.constraint(equalTo: safeAreaLayoutGuide.trailingAnchor, constant: -8),
            glass.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            glass.heightAnchor.constraint(equalToConstant: Self.height),
            scroll.leadingAnchor.constraint(equalTo: glass.contentView.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: glass.contentView.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: glass.contentView.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: glass.contentView.bottomAnchor),
            row.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor, constant: 8),
            row.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor, constant: -8),
            row.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
            row.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
            row.heightAnchor.constraint(equalTo: scroll.frameLayoutGuide.heightAnchor),
        ])

        let kinds: [(String, String, NotesLineKind)] = [
            ("checklist", String(localized: "Checklist"), .check(false)),
            ("list.bullet", String(localized: "Bulleted list"), .bullet),
            ("list.number", String(localized: "Numbered list"), .number(1)),
        ]
        for (symbol, title, kind) in kinds {
            add(to: row, symbol, title, on: { $0.lineKind.isSame(as: kind) }) { $0.run(.setKind(kind: kind)) }
        }
        let heading = add(to: row, "textformat.size", String(localized: "Heading"), on: {
            if case .heading = $0.lineKind { return true }
            return false
        }, does: { _ in })
        heading.showsMenuAsPrimaryAction = true
        heading.menu = UIMenu(children: [UIDeferredMenuElement.uncached { [weak self] done in
            done(self?.headings() ?? [])
        }])
        attach = add(to: row, "paperclip", String(localized: "Upload file"), does: { _ in })
        attach.showsMenuAsPrimaryAction = true
        attach.menu = UIMenu(children: [
            UIAction(title: String(localized: "Photo Library"), image: UIImage(systemName: "photo.on.rectangle")) {
                [weak view] _ in view?.pickFiles(.photos)
            },
            UIAction(title: String(localized: "Choose File"), image: UIImage(systemName: "folder")) {
                [weak view] _ in view?.pickFiles(.files)
            },
        ])
        attach.configuration?.image = UIGraphicsImageRenderer(size: CGSize(width: 18, height: 18)).image { _ in
            UIImage(named: "Upload")?.draw(in: CGRect(x: 0, y: 0, width: 18, height: 18))
        }.withRenderingMode(.alwaysTemplate)
        add(to: row, "decrease.indent", String(localized: "Outdent"), usable: { $0.lineKind.isList }) { $0.run(.outdent) }
        add(to: row, "increase.indent", String(localized: "Indent"), usable: { $0.lineKind.isList }) { $0.run(.indent) }
        let styles: [(String, String, NotesInline)] = [
            ("bold", String(localized: "Bold"), .bold),
            ("italic", String(localized: "Italic"), .italic),
            ("strikethrough", String(localized: "Strikethrough"), .strike),
            ("highlighter", String(localized: "Highlight"), .highlight),
            ("chevron.left.forwardslash.chevron.right", String(localized: "Code"), .code),
        ]
        for (symbol, title, style) in styles {
            add(to: row, symbol, title, on: { $0.styled(style) }) { $0.toggle(style) }
        }
        add(to: row, "link", String(localized: "Link"), on: {
            NotesRules.link($0.textStorage.string as NSString, around: $0.selectedRange.location) != nil
        }) { $0.link() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not from a nib") }

    @discardableResult
    private func add(
        to row: UIStackView, _ symbol: String, _ title: String,
        on: @escaping (NotesTextView) -> Bool = { _ in false },
        usable: @escaping (NotesTextView) -> Bool = { _ in true },
        does: @escaping (NotesTextView) -> Void
    ) -> UIButton {
        var look = UIButton.Configuration.plain()
        look.image = UIImage(systemName: symbol)
        look.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(pointSize: 16, weight: .medium)
        let button = UIButton(configuration: look, primaryAction: UIAction { [weak self] _ in
            if let view = self?.view { does(view) }
        })
        button.configurationUpdateHandler = { button in
            button.configuration?.baseForegroundColor = button.isSelected ? .tintColor : .label
            button.configuration?.background.backgroundColor = .clear
        }
        button.accessibilityLabel = title
        button.showsLargeContentViewer = true
        button.largeContentTitle = title
        button.widthAnchor.constraint(equalToConstant: 44).isActive = true
        row.addArrangedSubview(button)
        buttons.append((button, on, usable))
        return button
    }

    private func headings() -> [UIAction] {
        guard let view else { return [] }
        let kinds: [(String, NotesLineKind)] = [
            (String(localized: "Heading 1"), .heading(1)), (String(localized: "Heading 2"), .heading(2)),
            (String(localized: "Heading 3"), .heading(3)), (String(localized: "Text"), .text),
        ]
        return kinds.map { title, kind in
            UIAction(title: title, state: view.lineKind == kind ? .on : .off) { [weak view] _ in
                // Picking what the line is already would make it text.
                guard let view, view.lineKind != kind else { return }
                view.run(.setKind(kind: kind))
            }
        }
    }

    /// The caret or the text is elsewhere: what is on there.
    func follow() {
        guard let view, view.isFirstResponder else { return }
        if attach.isHidden == view.canAttach { attach.isHidden = !view.canAttach }
        for (button, on, usable) in buttons {
            let isOn = on(view), can = usable(view)
            if button.isSelected != isOn { button.isSelected = isOn }
            if button.isEnabled != can { button.isEnabled = can }
        }
    }
}
