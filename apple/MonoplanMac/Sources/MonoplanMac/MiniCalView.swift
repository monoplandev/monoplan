// The mini calendar: primavera-ui's `@primavera-ui/minical` on AppKit
// (its contract is that package's `src/spec.md`; the web shows the same
// one in its date pickers, `js/web/src/CalendarPicker.tsx`). A month at
// a glance whose weeks slide into one another as one continuous run of
// days. The state and the arithmetic are `MiniCal` in the Kit; this is
// the drawing, the pointer, the keys and the slide's clock.
//
// One view drawn whole, the web's measures kept (224 pt wide at most, a
// 26 pt week row, a 24 pt day): the strip of weeks is drawn at the
// model's offset inside a clip, so a slide is only that number moving,
// and a change mid-slide starts from wherever it has got to. No
// `NSDatePicker`, no subviews.
//
// It keeps no selection of its own: `onPick` says which day was
// clicked and the host decides what that means.

import AppKit
import MonoplanMacKit
import QuartzCore

final class MiniCalView: NSView {
    /// A day was clicked, or taken with Return / Space. Called a turn
    /// of the run loop later, so the host may take this view down.
    var onPick: ((CalDay) -> Void)?
    /// Whether the grid takes the keyboard (Tab to it, then the arrow
    /// keys). Off where a text box beside it must keep the caret.
    var takesKeys = false
    /// Whether a view wider than the calendar has it at its left edge
    /// (the sidebar's, in line with the rows under it) and not centred.
    var leading = false { didSet { if leading != oldValue { needsDisplay = true } } }

    private(set) var model: MiniCal
    private let calendar: Calendar

    private enum Target: Equatable {
        case day(CalDay)
        case previous, next, today
    }

    private enum Metrics {
        static let maxWidth = 224.0
        static let header = 31.0
        static let head = 22.0
        static let row = MiniCal.rowHeight
        static let dayWidth = 26.0
        static let dayHeight = 24.0
        static let radius = 6.0
        static let nav = 22.0
        static let todayButton = 20.0
    }

    private var hovered: Target?
    private var pressed: Target?
    /// Where the pointer last was, to find what a slide has carried
    /// under it.
    private var pointer: NSPoint?
    private var link: CADisplayLink?
    private var seenSlide = 0
    private var slideStart = 0.0
    private var lastTick = 0.0
    /// The viewport's height in points, eased beside a slide when the
    /// month's week count changes (without `fixedWeeks`).
    private var viewportHeight: Double
    private var heightFrom = 0.0
    /// How dim each day in the strip is drawn, 0 (in the month) to 1 (a
    /// spill-over day): days fade between the two as a slide carries
    /// them out of or into the month.
    private var dim: [CalDay: Double] = [:]
    /// The month the days were last dimmed against at rest: where a
    /// day with no level of its own yet starts a slide from.
    private var previousMonth: CalDay
    private var label: (month: CalDay, room: Double, text: NSAttributedString)?
    private var elements: [NSAccessibilityElement]?
    private var dayObserver: NSObjectProtocol?

    /// `calendar` gives today, the week's first day and the words.
    init(calendar: Calendar, month: CalDay? = nil, fixedWeeks: Bool = true) {
        self.calendar = calendar
        let model = MiniCal(
            today: Self.today(calendar), month: month,
            weekStart: calendar.firstWeekday - 1, fixedWeeks: fixedWeeks)
        self.model = model
        viewportHeight = Double(model.viewRows) * Metrics.row
        previousMonth = model.month
        super.init(frame: .zero)
        setAccessibilityRole(.group)
        setAccessibilityLabel(String(localized: "Calendar"))
        addTrackingArea(NSTrackingArea(
            rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow, .inVisibleRect],
            owner: self, userInfo: nil))
        // Today rolls over at midnight, and on waking past one.
        dayObserver = NotificationCenter.default.addObserver(
            forName: .NSCalendarDayChanged, object: nil, queue: .main
        ) { [weak self] _ in self?.update { _ in } }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not built from a nib") }

    deinit {
        if let dayObserver { NotificationCenter.default.removeObserver(dayObserver) }
    }

    /// Change the calendar: every setter of `MiniCal`. A month change
    /// made here slides, once the view is on screen.
    func update(_ change: (inout MiniCal) -> Void) {
        model.today = Self.today(calendar)
        model.canSlide = window?.occlusionState.contains(.visible) == true
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let rowsBefore = model.viewRows
        change(&model)
        if model.slideSerial != seenSlide {
            seenSlide = model.slideSerial
            if model.slide != nil { startSlide() }
        }
        if model.slide == nil { landed() }
        if model.viewRows != rowsBefore { invalidateIntrinsicContentSize() }
        refreshHover()
        elements = nil
        needsDisplay = true
    }

    private static func today(_ calendar: Calendar) -> CalDay {
        let c = calendar.dateComponents([.year, .month, .day], from: Date())
        return CalDay(year: c.year ?? 1970, month: c.month ?? 1, day: c.day ?? 1)
    }

    // MARK: Layout

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override var intrinsicContentSize: NSSize {
        NSSize(
            width: Metrics.maxWidth,
            height: Metrics.header + Metrics.head + Double(model.viewRows) * Metrics.row)
    }

    /// The calendar's own box: the view's width up to the cap, centred
    /// unless `leading`.
    private var box: NSRect {
        let width = min(bounds.width, Metrics.maxWidth)
        let x = leading ? 0 : ((bounds.width - width) / 2).rounded()
        return NSRect(x: x, y: 0, width: width, height: bounds.height)
    }

    private var viewport: NSRect {
        let box = box
        return NSRect(x: box.minX, y: Metrics.header + Metrics.head, width: box.width, height: viewportHeight)
    }

    private func rowTop(_ index: Int) -> Double {
        viewport.minY + Double(index) * Metrics.row - model.offset
    }

    /// The day's button: narrower than its column, a point inside the
    /// row top and bottom.
    private func dayRect(row: Int, column: Int) -> NSRect {
        let box = box
        let columnWidth = box.width / 7
        let width = min(columnWidth, Metrics.dayWidth)
        return NSRect(
            x: box.minX + Double(column) * columnWidth + (columnWidth - width) / 2,
            y: rowTop(row) + 1, width: width, height: Metrics.dayHeight)
    }

    private func navRect(_ target: Target) -> NSRect {
        let box = box
        let y = (Metrics.header - Metrics.nav) / 2
        let x = target == .next ? box.maxX - Metrics.nav : box.maxX - 2 * Metrics.nav - 2
        return NSRect(x: x, y: y, width: Metrics.nav, height: Metrics.nav)
    }

    /// Beside the month label, only while another month is shown.
    private var todayRect: NSRect? {
        guard !model.month.sameMonth(as: model.today) else { return nil }
        let label = monthLabel.size()
        return NSRect(
            x: box.minX + 4 + label.width.rounded(.up) + 6, y: (Metrics.header - Metrics.todayButton) / 2,
            width: Metrics.todayButton, height: Metrics.todayButton)
    }

    private func target(at point: NSPoint) -> Target? {
        if navRect(.previous).contains(point) { return .previous }
        if navRect(.next).contains(point) { return .next }
        if todayRect?.contains(point) == true { return .today }
        let viewport = viewport
        guard viewport.contains(point) else { return nil }
        let row = Int(((point.y - viewport.minY + model.offset) / Metrics.row).rounded(.down))
        let column = Int(((point.x - viewport.minX) / (viewport.width / 7)).rounded(.down))
        guard model.rows.indices.contains(row), (0..<7).contains(column),
              dayRect(row: row, column: column).contains(point)
        else { return nil }
        return .day(model.rows[row].shifted(days: column))
    }

    // MARK: Words

    /// "January 2027", or "Jan 2027" where the full name would leave no
    /// room for the today button before the paging ones (a narrow
    /// sidebar). By the room alone, so paging never changes the form of
    /// one month's name.
    private var monthLabel: NSAttributedString {
        let room = navRect(.previous).minX - box.minX - 4 - 6 - Metrics.todayButton
        if let label, label.month == model.month, label.room == room { return label.text }
        var made = monthText("MMMMy")
        if made.size().width > room { made = monthText("MMMy") }
        label = (model.month, room, made)
        return made
    }

    private func monthText(_ template: String) -> NSAttributedString {
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.locale = calendar.locale ?? .current
        formatter.timeZone = calendar.timeZone
        formatter.setLocalizedDateFormatFromTemplate(template)
        var text = date(model.month).map(formatter.string) ?? ""
        text = text.prefix(1).capitalized + text.dropFirst()
        return NSAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: 12, weight: .medium),
            .foregroundColor: NSColor.textPrimary,
        ])
    }

    /// Noon of the day: an hour either way at a clock change stays
    /// inside the day meant.
    private func date(_ day: CalDay) -> Date? {
        calendar.date(from: DateComponents(year: day.year, month: day.month, day: day.day, hour: 12))
    }

    private func spoken(_ day: CalDay) -> String {
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.locale = calendar.locale ?? .current
        formatter.timeZone = calendar.timeZone
        formatter.dateStyle = .full
        return date(day).map(formatter.string) ?? day.stamp
    }

    // MARK: Drawing

    private struct Palette {
        let text = NSColor.textPrimary
        let muted = NSColor.textSecondary
        let faint = NSColor.textMuted
        /// The line under a day with an event (the web's `--minical-event`).
        let event = NSColor.textMuted.withAlphaComponent(0.4)
        let hover = PaneColor.shade(.load())
        let accent = NSColor.accent
        /// Today's fill: black in light, white in dark, as the web's.
        let today = NSColor.textPrimary
        /// The number on today's fill.
        let onFill = NSColor.surface1
        let selected = NSColor.selection

        /// A day's number: the text colour, towards the faint one as
        /// the day is dimmed (0 to 1).
        func ink(dim: Double) -> NSColor {
            if dim <= 0 { return text }
            if dim >= 1 { return faint }
            guard let from = text.usingColorSpace(.sRGB), let to = faint.usingColorSpace(.sRGB) else { return text }
            return from.blended(withFraction: dim, of: to) ?? text
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let palette = Palette()
        drawHeader(palette)
        drawHead(palette)
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(rect: viewport).addClip()
        for index in model.rows.indices { drawRow(index, palette) }
        NSGraphicsContext.restoreGraphicsState()
    }

    private func drawHeader(_ palette: Palette) {
        let label = monthLabel
        let size = label.size()
        label.draw(at: NSPoint(x: box.minX + 4, y: ((Metrics.header - size.height) / 2).rounded()))

        for target in [Target.previous, .next] {
            let rect = navRect(target)
            let lit = hovered == target
            if lit { fill(rect, radius: 6, palette.hover) }
            // The web's 10 pt chevrons: up for back, down for on.
            let path = NSBezierPath()
            let x = rect.midX - 5
            let y = rect.midY - 5
            let up = target == .previous
            path.move(to: NSPoint(x: x + 2, y: y + (up ? 6.5 : 3.5)))
            path.line(to: NSPoint(x: x + 5, y: y + (up ? 3.5 : 6.5)))
            path.line(to: NSPoint(x: x + 8, y: y + (up ? 6.5 : 3.5)))
            path.lineWidth = 1.5
            path.lineCapStyle = .round
            path.lineJoinStyle = .round
            (lit ? palette.text : palette.muted).setStroke()
            path.stroke()
        }

        if let rect = todayRect {
            let lit = hovered == .today
            if lit { fill(rect, radius: 4, palette.hover) }
            let config = NSImage.SymbolConfiguration(pointSize: 10, weight: .medium)
                .applying(.init(paletteColors: [lit ? palette.text : palette.muted]))
            if let image = NSImage(systemSymbolName: "arrow.uturn.backward", accessibilityDescription: nil)?
                .withSymbolConfiguration(config) {
                let size = image.size
                image.draw(
                    in: NSRect(
                        x: (rect.midX - size.width / 2).rounded(), y: (rect.midY - size.height / 2).rounded(),
                        width: size.width, height: size.height),
                    from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            }
        }
    }

    /// The two-letter weekday headings.
    private func drawHead(_ palette: Palette) {
        let box = box
        let symbols = calendar.shortStandaloneWeekdaySymbols
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 10), .foregroundColor: palette.faint,
        ]
        for column in 0..<7 {
            let name = String(symbols[(column + model.weekStart) % 7].prefix(2))
            let rect = NSRect(
                x: box.minX + Double(column) * box.width / 7, y: Metrics.header,
                width: box.width / 7, height: Metrics.head)
            draw(name, in: rect, attributes)
        }
    }

    private func drawRow(_ index: Int, _ palette: Palette) {
        let top = rowTop(index)
        let viewport = viewport
        guard top < viewport.maxY, top + Metrics.row > viewport.minY else { return }
        let first = model.rows[index]
        let columnWidth = viewport.width / 7
        let marks = (0..<7).map { model.marks(first.shifted(days: $0)) }

        // Bands run cell to cell under the days: today's week, or the
        // stretch of the range this row holds.
        if model.isCurrentWeek(first) {
            fill(NSRect(x: viewport.minX, y: top, width: viewport.width, height: Metrics.row), radius: 6, palette.hover)
        }
        if let from = marks.firstIndex(where: \.inRange), let to = marks.lastIndex(where: \.inRange) {
            let rect = NSRect(
                x: viewport.minX + Double(from) * columnWidth, y: top,
                width: Double(to - from + 1) * columnWidth, height: Metrics.row)
            fill(rect, radius: 6, palette.accent.withAlphaComponent(0.09))
        }

        for column in 0..<7 {
            let day = first.shifted(days: column)
            let mark = marks[column]
            let rect = dayRect(row: index, column: column)
            let fade = mark.disabled ? 0.35 : 1

            // One fill, the last that applies winning, as the web's rules.
            var ground: NSColor?
            var ink = palette.ink(dim: dim[day] ?? (mark.outside ? 1 : 0))
            if hovered == .day(day), !mark.disabled { ground = palette.hover }
            if mark.preview { ground = palette.accent.withAlphaComponent(0.22) }
            if mark.today {
                ground = palette.today
                ink = palette.onFill
            }
            // The web's `--minical-selected-bg` / `-text`.
            if mark.selected {
                ground = palette.selected
                ink = palette.text.onSelection
            }
            if let ground { fill(rect, radius: Metrics.radius, ground.withAlphaComponent(ground.alphaComponent * fade)) }

            // A ring: the previewed day's at full strength over the
            // marked day's.
            if mark.preview || mark.marked {
                let ring = palette.accent.withAlphaComponent((mark.preview ? 1 : 0.4) * fade)
                stroke(rect, radius: Metrics.radius, ring, width: 1)
            }
            if mark.focused, window?.firstResponder === self {
                stroke(rect, radius: Metrics.radius, palette.accent, width: 2)
            }
            draw(String(day.day), in: rect, [
                .font: NSFont.systemFont(ofSize: 11),
                .foregroundColor: ink.withAlphaComponent(ink.alphaComponent * fade),
            ])
            // A line under the number, two digits wide whatever the day
            // (the web's `.minical-day[data-event]`).
            if mark.event {
                let line = mark.today || mark.selected || mark.outside ? ink : palette.event
                line.withAlphaComponent(line.alphaComponent * fade).setFill()
                NSRect(x: (rect.midX - 7).rounded(), y: rect.maxY - 4, width: 14, height: 1).fill(using: .sourceOver)
            }
        }
    }

    private func fill(_ rect: NSRect, radius: Double, _ color: NSColor) {
        color.setFill()
        NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
    }

    /// A line inside the rect's edge.
    private func stroke(_ rect: NSRect, radius: Double, _ color: NSColor, width: Double) {
        let inset = width / 2
        let path = NSBezierPath(
            roundedRect: rect.insetBy(dx: inset, dy: inset), xRadius: radius - inset, yRadius: radius - inset)
        path.lineWidth = width
        color.setStroke()
        path.stroke()
    }

    private func draw(_ text: String, in rect: NSRect, _ attributes: [NSAttributedString.Key: Any]) {
        let string = NSAttributedString(string: text, attributes: attributes)
        let size = string.size()
        string.draw(at: NSPoint(
            x: (rect.midX - size.width / 2).rounded(), y: (rect.midY - size.height / 2).rounded()))
    }

    // MARK: Sliding

    private func startSlide() {
        // Every day now in the strip starts from how dim it was drawn.
        var levels: [CalDay: Double] = [:]
        for row in model.rows {
            for column in 0..<7 {
                let day = row.shifted(days: column)
                levels[day] = dim[day] ?? (day.sameMonth(as: previousMonth) ? 0 : 1)
            }
        }
        dim = levels
        heightFrom = viewportHeight
        slideStart = CACurrentMediaTime()
        lastTick = slideStart
        if link == nil {
            let link = displayLink(target: self, selector: #selector(tick))
            link.add(to: .main, forMode: .common)
            self.link = link
        }
    }

    @objc private func tick() {
        guard let slide = model.slide else { return landed() }
        let now = CACurrentMediaTime()
        let t = (now - slideStart) / MiniCal.slideSeconds
        guard t < 1 else {
            model.settle()
            landed()
            refreshHover()
            needsDisplay = true
            return
        }
        let eased = MiniCal.slideEase(t)
        model.offset = slide.from + (slide.to - slide.from) * eased
        let height = Double(model.viewRows) * Metrics.row
        viewportHeight = heightFrom + (height - heightFrom) * eased
        // Days head for dim or full at one rate, so a turn back
        // mid-slide fades back from where they had got to.
        let step = (now - lastTick) / MiniCal.slideSeconds
        lastTick = now
        for (day, level) in dim {
            let goal = day.sameMonth(as: model.month) ? 0.0 : 1.0
            dim[day] = goal > level ? min(goal, level + step) : max(goal, level - step)
        }
        refreshHover()
        needsDisplay = true
    }

    /// At rest: no clock, every day as dim as its month makes it.
    private func landed() {
        link?.invalidate()
        link = nil
        dim = [:]
        previousMonth = model.month
        viewportHeight = Double(model.viewRows) * Metrics.row
        elements = nil
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window == nil, model.slide != nil else { return }
        model.settle()
        landed()
    }

    // MARK: Pointer

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseEntered(with event: NSEvent) { moved(event) }
    override func mouseMoved(with event: NSEvent) { moved(event) }
    override func mouseDragged(with event: NSEvent) { moved(event) }

    override func mouseExited(with event: NSEvent) {
        pointer = nil
        refreshHover()
    }

    private func moved(_ event: NSEvent) {
        pointer = convert(event.locationInWindow, from: nil)
        refreshHover()
    }

    private func refreshHover() {
        let now = pointer.flatMap(target(at:))
        guard now != hovered else { return }
        hovered = now
        needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) {
        pressed = target(at: convert(event.locationInWindow, from: nil))
    }

    override func mouseUp(with event: NSEvent) {
        defer { pressed = nil }
        guard let pressed, pressed == target(at: convert(event.locationInWindow, from: nil)) else { return }
        activate(pressed)
    }

    private func activate(_ target: Target) {
        switch target {
        case .previous: update { $0.page(by: -1) }
        case .next: update { $0.page(by: 1) }
        case .today: update { $0.showToday() }
        case let .day(day):
            var picked = false
            update { picked = $0.pick(day) }
            if picked { report(day) }
        }
    }

    private func report(_ day: CalDay) {
        DispatchQueue.main.async { [weak self] in self?.onPick?(day) }
    }

    // MARK: Keys

    override var acceptsFirstResponder: Bool { takesKeys }
    override var canBecomeKeyView: Bool { takesKeys }

    override func becomeFirstResponder() -> Bool {
        needsDisplay = true
        return super.becomeFirstResponder()
    }

    override func resignFirstResponder() -> Bool {
        needsDisplay = true
        return super.resignFirstResponder()
    }

    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard flags.isDisjoint(with: [.command, .control, .option]) else { return super.keyDown(with: event) }
        let shift = flags.contains(.shift)
        let key: MiniCalKey
        switch event.keyCode {
        case 123: key = .left
        case 124: key = .right
        case 126: key = .up
        case 125: key = .down
        case 115: key = .home
        case 119: key = .end
        case 116: key = shift ? .yearUp : .pageUp
        case 121: key = shift ? .yearDown : .pageDown
        case 36, 76, 49: // Return, Enter, Space
            let day = model.focusedDay
            var picked = false
            update { picked = $0.pick(day) }
            if picked { report(day) }
            return
        default: return super.keyDown(with: event)
        }
        update { _ = $0.move(key) }
    }

    // MARK: Accessibility

    override func isAccessibilityElement() -> Bool { true }

    /// The header's buttons, then the days of the month shown.
    override func accessibilityChildren() -> [Any]? {
        if let elements { return elements }
        var made: [NSAccessibilityElement] = []
        func add(_ role: NSAccessibility.Role, _ label: String, _ target: Target, _ rect: @escaping () -> NSRect?) {
            let element = Element(view: self, rect: rect) { [weak self] in self?.activate(target) }
            element.setAccessibilityRole(role)
            element.setAccessibilityLabel(label)
            element.setAccessibilityParent(self)
            made.append(element)
        }
        if todayRect != nil {
            add(.button, String(localized: "Today"), .today) { [weak self] in self?.todayRect }
        }
        add(.button, String(localized: "Previous month"), .previous) { [weak self] in self?.navRect(.previous) }
        add(.button, String(localized: "Next month"), .next) { [weak self] in self?.navRect(.next) }
        for first in model.monthRows {
            for column in 0..<7 {
                let day = first.shifted(days: column)
                let marks = model.marks(day)
                let label = marks.event ? String(localized: "\(spoken(day)), has an event") : spoken(day)
                add(.button, label, .day(day)) { [weak self] in
                    guard let self, let row = self.model.rows.firstIndex(of: first) else { return nil }
                    return self.dayRect(row: row, column: column)
                }
                made.last?.setAccessibilitySelected(marks.selected)
                made.last?.setAccessibilityEnabled(!marks.disabled)
            }
        }
        elements = made
        return made
    }

    private final class Element: NSAccessibilityElement {
        private weak var view: NSView?
        private let rect: () -> NSRect?
        private let press: () -> Void

        init(view: NSView, rect: @escaping () -> NSRect?, press: @escaping () -> Void) {
            self.view = view
            self.rect = rect
            self.press = press
            super.init()
        }

        override func accessibilityFrame() -> NSRect {
            guard let view, let window = view.window, let rect = rect() else { return .zero }
            return window.convertToScreen(view.convert(rect, to: nil))
        }

        override func accessibilityPerformPress() -> Bool {
            press()
            return true
        }
    }
}
