// The item panel's place row (`place`, spec/place-plan.md), and its
// lookup: the list row's way of working (`ListField.swift`), in the
// same box (`panelBox`), filled only under the pointer and as a
// search box. At rest it is
// the place's label on one line (cut with an ellipsis when it
// is longer; the panel puts the address under the map), or a muted
// "Location" when there is none. Under the pointer a set place shows a ✕
// at the box's end, which takes it off the item. A click turns the row
// into a search box with a list under it: one run of rows, no
// headings, in the order of the iOS place editor
// (apple/MonoplanIOS/Monoplan/ItemPlaceEditor.swift): the typed text
// as a bare label, the account's known places that match (from the
// engine, nothing leaves the device), then Apple's search results from
// three characters on (MapKit; the query goes to Apple, as the web's
// goes to Photon). The list floats under the box in a window of its
// own (`FloatingList`), not in the panel's column and not an overlay
// on it: the place row is the panel's last, so an overlay ran off the
// window's bottom edge where no scrolling reached it, and a window can
// pass that edge (and sits over the map). It is as tall as its rows up
// to a cap, scrolling past it.
// A click on a row writes it at once. Return takes the
// highlighted row, else the typed text; the arrow keys move the
// highlight; Escape, or the caret leaving the box, shuts it with the
// place as it was.

import MapKit
import MonoplanCore
import MonoplanMacKit
import SwiftUI

struct PlaceField: View {
    let place: Place?
    /// Known places matching the text (all for none).
    let knownPlaces: (String, @escaping ([PlaceSuggestion]) -> Void) -> Void
    /// Bottom padding for the row (negative when it ends the panel's
    /// block, see `ItemPanel.fields`), at rest and as a search box
    /// alike, so opening the box moves nothing under it. The list is
    /// in a window of its own and is not touched by it.
    let trim: CGFloat
    /// Write the place, or clear it with nil. `exact` for a known
    /// place, which is already whole.
    let set: (Place?, _ exact: Bool) -> Void

    @State private var query = ""
    /// The search box is open.
    @State private var picking = false
    /// The search box has had the caret since it opened: only then is
    /// the caret leaving it a reason to shut.
    @State private var armed = false
    @State private var known: [PlaceSuggestion] = []
    @State private var highlight: Int?
    /// The pointer is over the box at rest: the ✕ shows.
    @State private var hovered = false
    @StateObject private var search = MacPlaceSearch()
    @FocusState private var focused: Bool

    private var typed: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        Group {
            if picking {
                // The list hangs under the box in its own window, so
                // it takes no room in the panel.
                searchBox.background {
                    // macOS 15 on: the list is the system's
                    // (`PlaceSuggestions`).
                    if #unavailable(macOS 15.0), !candidates.isEmpty {
                        FloatingList { dropdown }
                    }
                }
                // A click anywhere but the box and its list shuts it,
                // the place as it was: most of the window takes no
                // caret, so the caret leaving is not enough.
                .background(ClickOutside(action: finish))
            } else {
                shown
            }
        }
        .padding(.bottom, trim)
        .onChange(of: query) {
            // A row of the system's list was taken: it wrote its
            // marked text into the box.
            if let taken = Candidate.taken(query, known: known, results: search.results) {
                return pick(taken)
            }
            highlight = nil
            loadKnown()
            search.update(typed)
        }
        .onChange(of: focused) {
            if focused {
                armed = true
                loadKnown()
            } else if armed {
                finish()
            }
        }
    }

    // MARK: Rows

    /// The place at rest: its label on one line, or a muted "Location".
    private var shown: some View {
        Button {
            picking = true
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                PanelGlyph(image: NavArt.pin)
                    .foregroundStyle(place == nil ? .textMuted : .textSecondary)
                    .frame(width: 20)
                Text(verbatim: place?.label ?? String(localized: "Location"))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .foregroundStyle(place == nil ? .textMuted : .textPrimary)
                    // Room for the ✕.
                    .padding(.trailing, place == nil ? 0 : 20)
            }
            // The whole box takes the click, not just its text.
            .panelBox(filled: false)
        }
        .buttonStyle(.plain)
        .help(place?.label ?? "")
        .accessibilityHint(Text("Searches for another place"))
        .overlay(alignment: .trailing) {
            if place != nil, hovered {
                Button {
                    set(nil, false)
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.textSecondary)
                        .frame(width: 20, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .hoverCircle()
                .help("Remove place")
                .accessibilityLabel("Remove place")
            }
        }
        .onHover { hovered = $0 }
    }

    private var searchBox: some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.textSecondary)
                .frame(width: 20)
            TextField("Search places", text: $query)
                .textFieldStyle(.plain)
                .autocorrectionDisabled()
                .focused($focused)
                .onSubmit(submit)
                .onExitCommand(perform: finish)
                .onKeyPress(.downArrow) { step(1) }
                .onKeyPress(.upArrow) { step(-1) }
                .modifier(PlaceSuggestions(rows: candidates))
        }
        .panelBox()
        // The caret, a turn after the box appears: asked for while the
        // field is still being installed, the window hands the caret to
        // its first field instead (the item's title).
        .onAppear { DispatchQueue.main.async { focused = true } }
    }

    /// The candidates, in a box under the search box and as wide: as
    /// tall as its rows up to a cap, scrolling past it.
    private var dropdown: some View {
        let rows = candidates
        return ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(rows.enumerated()), id: \.offset) { index, candidate in
                        CandidateRow(candidate: candidate, highlighted: highlight == index) {
                            pick(candidate)
                        }
                        .onHover { if $0 { highlight = index } }
                        .id(index)
                    }
                }
                .padding(4)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 220)
            .fixedSize(horizontal: false, vertical: true)
            // The arrow keys can walk the highlight out of sight.
            .onChange(of: highlight) {
                guard let highlight, rows.indices.contains(highlight) else { return }
                proxy.scrollTo(highlight)
            }
        }
        // No ground of its own: the floating window's glass is it.
    }

    // MARK: Candidates

    private var candidates: [Candidate] {
        var rows: [Candidate] = []
        if !typed.isEmpty { rows.append(.typed(typed)) }
        rows += known.map(Candidate.known)
        rows += search.results.map(Candidate.result)
        return rows
    }

    private func step(_ by: Int) -> KeyPress.Result {
        // The system's list walks itself.
        if #available(macOS 15.0, *) { return .ignored }
        let count = candidates.count
        guard count > 0 else { return .ignored }
        highlight = max(0, min(count - 1, (highlight.map { $0 + by }) ?? (by > 0 ? 0 : count - 1)))
        return .handled
    }

    private func submit() {
        let rows = candidates
        if let highlight, rows.indices.contains(highlight) {
            pick(rows[highlight])
        } else if !typed.isEmpty {
            pick(.typed(typed))
        } else {
            finish()
        }
    }

    private func pick(_ candidate: Candidate) {
        switch candidate {
        case .typed(let label):
            // The engine takes a known place of exactly that label
            // whole (what `item set --place <label>` does).
            set(Place(label: label), false)
        case .known(let row):
            set(row.place, true)
        case .result(let result):
            search.resolve(result) { set($0, false) }
        }
        finish()
    }

    /// Back to the field as it was: no text, no list.
    private func finish() {
        query = ""
        highlight = nil
        picking = false
        armed = false
        focused = false
    }

    private func loadKnown() {
        let asked = typed
        knownPlaces(asked) { rows in
            // A reply for text since changed is stale.
            if asked == typed { known = rows }
        }
    }
}

private enum Candidate {
    case typed(String)
    case known(PlaceSuggestion)
    case result(MKLocalSearchCompletion)

    // The system's list (`textInputSuggestions`) says which row was
    // taken only by writing that row's text into the box. So each
    // row's text is its name, then a character that cannot be typed
    // and shows as nothing naming its kind, then one more such
    // character per row before it in its kind.
    private static let typedMark: Character = "\u{2061}"
    private static let knownMark: Character = "\u{2062}"
    private static let resultMark: Character = "\u{2063}"
    private static let countMark: Character = "\u{2064}"

    /// The text the system writes into the box for this row, the
    /// `index`th of its kind.
    func completion(_ index: Int) -> String {
        let tail = String(repeating: Self.countMark, count: index)
        switch self {
        case .typed(let label): return label + String(Self.typedMark)
        case .known(let row): return row.place.label + String(Self.knownMark) + tail
        case .result(let result): return result.title + String(Self.resultMark) + tail
        }
    }

    /// The row whose marked text `text` is, if it is one's. A mark
    /// that no longer finds its row gives the name as typed text.
    static func taken(_ text: String, known: [PlaceSuggestion], results: [MKLocalSearchCompletion]) -> Candidate? {
        guard let cut = text.firstIndex(where: { [typedMark, knownMark, resultMark].contains($0) }) else {
            return nil
        }
        let name = String(text[..<cut])
        let index = text[cut...].dropFirst().prefix { $0 == countMark }.count
        switch text[cut] {
        case knownMark where known.indices.contains(index) && known[index].place.label == name:
            return .known(known[index])
        case resultMark where results.indices.contains(index) && results[index].title == name:
            return .result(results[index])
        default:
            return .typed(name.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }
}

/// The candidates as the system's suggestions under the text field
/// (macOS 15 on): its surface, its keys, its way of shutting. Before
/// that nothing, and the field hangs a `FloatingList`.
private struct PlaceSuggestions: ViewModifier {
    let rows: [Candidate]

    func body(content: Content) -> some View {
        if #available(macOS 15.0, *) {
            content.textInputSuggestions {
                ForEach(Array(marked.enumerated()), id: \.offset) { _, row in
                    CandidateLabel(candidate: row.candidate)
                        .textInputCompletion(row.completion)
                }
            }
        } else {
            content
        }
    }

    /// Each row with its marked text: its place among its own kind.
    private var marked: [(candidate: Candidate, completion: String)] {
        var known = 0, results = 0
        return rows.map { row in
            switch row {
            case .typed: return (row, row.completion(0))
            case .known:
                known += 1
                return (row, row.completion(known - 1))
            case .result:
                results += 1
                return (row, row.completion(results - 1))
            }
        }
    }
}

/// One row of the list: an icon, the name, the address under it.
private struct CandidateRow: View {
    let candidate: Candidate
    let highlighted: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            CandidateLabel(candidate: candidate)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                // A tint, not a surface: the row is on glass.
                highlighted ? Color(nsColor: PaneColor.glassShade) : .clear,
                in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// A candidate's icon, its name, the address under it. The system's
/// list lights its chosen row in its accent, a full blue, and says so
/// through `backgroundProminence`: the row then takes the on-selection
/// inks (`spec/colors.md`, "On the selection"). The system's own
/// primary and secondary styles stay dark there.
private struct CandidateLabel: View {
    let candidate: Candidate
    @Environment(\.backgroundProminence) private var prominence

    private var lit: Bool { prominence == .increased }
    private var primary: Color { ink(.textPrimary) }
    private var secondary: Color { ink(.textSecondary) }

    /// The table's inks when lit, not the tint's: the fill is the
    /// system's.
    private func ink(_ token: ColorToken) -> Color {
        Color(nsColor: lit ? ColorToken.srgb(token.onSelection, alpha: 1) : token.nsColor)
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            icon
                .foregroundStyle(secondary)
                .frame(width: 16)
            VStack(alignment: .leading, spacing: 1) {
                title
                if let subtitle, !subtitle.isEmpty {
                    Text(verbatim: subtitle)
                        .font(.footnote)
                        .foregroundStyle(secondary)
                        .lineLimit(1)
                }
            }
            .foregroundStyle(primary)
            Spacer(minLength: 0)
        }
    }

    @ViewBuilder
    private var icon: some View {
        switch candidate {
        case .typed: Image(systemName: "character.cursor.ibeam")
        case .known: Image(systemName: "clock")
        case .result: PanelGlyph(image: NavArt.pin, size: 13)
        }
    }

    @ViewBuilder
    private var title: some View {
        switch candidate {
        case .typed(let label): Text("Use “\(label)”").lineLimit(1)
        case .known(let row): Text(verbatim: row.place.label).lineLimit(1)
        case .result(let result): Text(verbatim: result.title).lineLimit(1)
        }
    }

    private var subtitle: String? {
        switch candidate {
        case .typed: nil
        case .known(let row): row.place.address
        case .result(let result): result.subtitle
        }
    }
}

/// A list floating under the view it is the background of, as wide as
/// it: a borderless child window of the view's own, so it can pass the
/// window's edges and sits over AppKit views (the map). Its ground is
/// the system's glass (`SearchPanel.glass`: Liquid Glass on macOS 26,
/// the popover material before it), and the `shadow` token falls
/// around it from a second child window that takes no clicks, so the
/// band the shadow needs covers nothing. The window
/// never becomes key, so the caret stays in the search box while a row
/// is clicked. It follows the view as the panel scrolls, hides while
/// the view is scrolled out of sight, and goes above the view when the
/// screen has no room under it. The glass sits `rim` in from its
/// window's edges: flush with them, the window cut off the glass's own
/// edge and left only its corners' shading.
private struct FloatingList<Content: View>: NSViewRepresentable {
    @ViewBuilder let content: Content

    func makeNSView(context: Context) -> FloatingListAnchor { FloatingListAnchor() }

    func updateNSView(_ view: FloatingListAnchor, context: Context) {
        view.show(AnyView(content))
    }

    static func dismantleNSView(_ view: FloatingListAnchor, coordinator: ()) {
        view.close()
    }
}

final class FloatingListAnchor: NSView {
    var prefersAbove = false
    /// As wide as the content asks, centred on the view (and kept on
    /// its screen), not as wide as the view.
    var sizesToContent = false
    /// The gap between the view and the list.
    private static let gap: CGFloat = 6

    private static let radius: CGFloat = 10
    /// The clear band around the glass that the shadow falls in.
    private static let margin = SearchPanel.margin
    /// The clear band between the glass and its own window's edges,
    /// room for the glass's edge.
    private static let rim: CGFloat = 4

    private var content = AnyView(EmptyView())
    private var panel: NSPanel?
    /// The shadow's window, under the list's and larger by `margin`.
    private var cast: NSPanel?
    private weak var host: FloatingListHost?
    private var scrolled: NSObjectProtocol?

    func show(_ content: AnyView) {
        self.content = content
        place()
    }

    func close() {
        if let scrolled { NotificationCenter.default.removeObserver(scrolled) }
        scrolled = nil
        hide()
        panel = nil
        cast = nil
    }

    private func hide() {
        for window in [cast, panel] {
            guard let window else { continue }
            window.parent?.removeChildWindow(window)
            window.orderOut(nil)
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else { return close() }
        // The panel's scroll view moves this view without laying it
        // out: follow it.
        if scrolled == nil, let clip = enclosingScrollView?.contentView {
            clip.postsBoundsChangedNotifications = true
            scrolled = NotificationCenter.default.addObserver(
                forName: NSView.boundsDidChangeNotification, object: clip, queue: .main
            ) { [weak self] _ in self?.place() }
        }
        // Once the view has its frame.
        DispatchQueue.main.async { [weak self] in self?.place() }
    }

    override func layout() {
        super.layout()
        place()
    }

    private func place() {
        guard let window, bounds.width > 0 else { return }
        guard !visibleRect.isEmpty else { return hide() }
        let panel = self.panel ?? makePanel()
        self.panel = panel
        let cast = self.cast ?? makeShadow()
        self.cast = cast
        guard let host else { return }
        let width: CGFloat, height: CGFloat
        if sizesToContent {
            host.rootView = content
            (width, height) = (ceil(host.fittingSize.width), ceil(host.fittingSize.height))
        } else {
            host.rootView = AnyView(content.frame(width: bounds.width))
            (width, height) = (bounds.width, host.fittingSize.height)
        }
        guard width > 0, height > 0 else { return hide() }
        let anchor = window.convertToScreen(convert(bounds, to: nil))
        let screen = window.screen?.visibleFrame
        var x = sizesToContent ? anchor.midX - width / 2 : anchor.minX
        if sizesToContent, let screen {
            x = max(screen.minX + Self.gap, min(x, screen.maxX - Self.gap - width))
        }
        var y = anchor.minY - Self.gap - height
        // No room under the view on this screen: above it, when there
        // is room there.
        if let screen, prefersAbove || y < screen.minY,
           anchor.maxY + Self.gap + height <= screen.maxY {
            y = anchor.maxY + Self.gap
        }
        let frame = NSRect(x: x, y: y, width: width, height: height)
        // The shadow's window is cut away under the glass, so the two
        // must line up. Its band can pass the screen's edge where the
        // glass does not (a list near the top of a full-screen window),
        // and should the system then move the window, the shadow is
        // moved back inside it and the window clips what is past the
        // edge.
        let wanted = frame.insetBy(dx: -Self.margin, dy: -Self.margin)
        cast.setFrame(wanted, display: true)
        cast.contentView?.subviews.first?.frame = NSRect(
            x: wanted.minX - cast.frame.minX, y: wanted.minY - cast.frame.minY,
            width: wanted.width, height: wanted.height)
        panel.setFrame(frame.insetBy(dx: -Self.rim, dy: -Self.rim), display: true)
        if cast.parent == nil { window.addChildWindow(cast, ordered: .above) }
        if panel.parent == nil { window.addChildWindow(panel, ordered: .above) }
    }

    private func makePanel() -> NSPanel {
        let panel = Self.clearPanel()
        let host = FloatingListHost(rootView: AnyView(EmptyView()))
        self.host = host
        let glass = SearchPanel.glass(around: host, radius: Self.radius)
        let root = NSView()
        glass.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(glass)
        NSLayoutConstraint.activate([
            glass.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: Self.rim),
            glass.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -Self.rim),
            glass.topAnchor.constraint(equalTo: root.topAnchor, constant: Self.rim),
            glass.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -Self.rim),
        ])
        panel.contentView = root
        return panel
    }

    /// The shadow in a window of its own: it lies over the search box
    /// and whatever else is near the list, and must take no clicks.
    private func makeShadow() -> NSPanel {
        let panel = Self.clearPanel()
        panel.ignoresMouseEvents = true
        // In a plain view, so `place` can set it against the window.
        let root = NSView()
        root.addSubview(PanelShadow(margin: Self.margin, radius: Self.radius))
        panel.contentView = root
        return panel
    }

    private static func clearPanel() -> NSPanel {
        let panel = UnconstrainedPanel(
            contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        // The shadow is `PanelShadow`'s, around the rounded glass.
        panel.hasShadow = false
        return panel
    }
}

/// A floating list's window: where it is put, past the screen's edge
/// or not. Kept on the screen, the shadow's window (the larger) moved
/// and the glass's did not, and the shadow's cut-out showed beside the
/// glass (a full-screen window, a list near its top).
private final class UnconstrainedPanel: NSPanel {
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

/// Calls `action` on a mouse press in this view's window that is not
/// on the view this is the background of. The press goes on to do
/// what it would have.
struct ClickOutside: NSViewRepresentable {
    let action: () -> Void

    func makeNSView(context: Context) -> ClickOutsideView { ClickOutsideView() }

    func updateNSView(_ view: ClickOutsideView, context: Context) {
        view.action = action
    }

    static func dismantleNSView(_ view: ClickOutsideView, coordinator: ()) {
        view.stop()
    }
}

final class ClickOutsideView: NSView {
    var action: () -> Void = {}
    private var monitor: Any?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        stop()
        guard window != nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { [weak self] event in
            self?.pressed(event)
            return event
        }
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }

    private func pressed(_ event: NSEvent) {
        guard let window else { return }
        // Only this window's: the list is a window of its own (ours
        // or the system's), and a press there is a pick.
        guard event.window === window,
              !bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        // After the press has landed: shutting first would move what
        // is under the pointer.
        DispatchQueue.main.async { [weak self] in self?.action() }
    }
}

/// The floating list's content. Its window is never key, so a click on
/// a row has to count as it lands.
private final class FloatingListHost: NSHostingView<AnyView> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// Apple's place search as-you-type (`MKLocalSearchCompleter`), and the
/// follow-up search that turns a picked suggestion into coordinates,
/// as on iOS (`PlaceSearch`). No location permission: results are not
/// biased to where the Mac is.
final class MacPlaceSearch: NSObject, ObservableObject, MKLocalSearchCompleterDelegate {
    @Published private(set) var results: [MKLocalSearchCompletion] = []
    private let completer = MKLocalSearchCompleter()

    override init() {
        super.init()
        completer.delegate = self
        completer.resultTypes = [.pointOfInterest, .address]
    }

    /// Nothing is asked of Apple under three characters, as on the web.
    func update(_ query: String) {
        guard query.count >= 3 else {
            completer.cancel()
            results = []
            return
        }
        completer.queryFragment = query
    }

    func completerDidUpdateResults(_ completer: MKLocalSearchCompleter) {
        results = Array(completer.results.prefix(6))
    }

    func completer(_ completer: MKLocalSearchCompleter, didFailWithError error: Error) {
        results = []
    }

    /// A suggestion as a place: its name, where it is, and its address.
    /// If the follow-up search fails the suggestion's own text is kept,
    /// without coordinates.
    func resolve(_ result: MKLocalSearchCompletion, completion: @escaping (Place) -> Void) {
        let address = result.subtitle.isEmpty ? nil : result.subtitle
        MKLocalSearch(request: MKLocalSearch.Request(completion: result)).start { response, _ in
            let place: Place
            if let item = response?.mapItems.first {
                let at = item.placemark.coordinate
                place = Place(
                    label: item.name ?? result.title, lat: at.latitude, lon: at.longitude,
                    address: address ?? item.placemark.title)
            } else {
                place = Place(label: result.title, address: address)
            }
            DispatchQueue.main.async { completion(place) }
        }
    }
}
