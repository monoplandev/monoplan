#if canImport(UIKit)
import UIKit

/// One row of a `DndTouchListView`: the host's content over the
/// selection's fill, and at the trailing edge the circle that says
/// whether the row is picked, shown while the list is selecting and
/// uncovered by a swipe to the left.
final class DndTouchRowView: UIView {
    /// The room the circle takes at the trailing edge while selecting.
    static let markRoom: CGFloat = 40
    /// The fill's distance from the list's sides, and its corners.
    static let fillInset: CGFloat = 8
    static let corner: CGFloat = 12
    /// The selection's colour: the tint, this strong, over the page.
    /// A picked row's fill and a lifted row's card share it.
    static let fillAlpha: CGFloat = 0.16

    var key = ""
    let content: UIView
    private let fill = UIView()
    /// A card's ground, under the fill and the content: shown by lists
    /// whose rows are cards (`DndTouchListView.rowGroundColor`).
    private let ground = UIView()
    private let mark = UIImageView()

    private(set) var selected = false
    /// The row is the one the list was asked to show
    /// (`DndTouchListView.reveal(_:mark:)`): a grey fill, where a
    /// picked row's is the tint.
    private(set) var marked = false
    private(set) var selecting = false
    /// How far a swipe has pulled the content to the left (0 or less).
    private(set) var swipe: CGFloat = 0
    /// The swipe has gone far enough to pick the row on release: the
    /// circle shows what the release would leave.
    private var swipeArmed = false

    init(content: UIView) {
        self.content = content
        super.init(frame: .zero)
        fill.isUserInteractionEnabled = false
        fill.layer.cornerRadius = Self.corner
        fill.layer.cornerCurve = .continuous
        fill.alpha = 0
        ground.isUserInteractionEnabled = false
        ground.layer.cornerRadius = Self.corner
        ground.layer.cornerCurve = .continuous
        ground.isHidden = true
        addSubview(ground)
        addSubview(fill)
        mark.contentMode = .center
        mark.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .title3)
        mark.alpha = 0
        addSubview(mark)
        addSubview(content)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// Bottom of the fill held back from the row's, for gapped rows.
    var fillGap: CGFloat = 0 { didSet { if fillGap != oldValue { setNeedsLayout() } } }

    /// The colour of the card the row stands on, in the fill's frame;
    /// nil for a plain row.
    var groundColor: UIColor? {
        didSet {
            ground.backgroundColor = groundColor
            ground.isHidden = groundColor == nil
        }
    }

    func set(selected: Bool, first: Bool, last: Bool, selecting: Bool, marked: Bool = false) {
        self.selected = selected
        self.selecting = selecting
        // A picked row is drawn picked, marked or not.
        let marked = marked && !selected
        // The colour stays through a fade out.
        if selected || marked || !self.marked { paintFill(marked: marked) }
        self.marked = marked
        fill.alpha = selected || marked ? 1 : 0
        // A run of picked rows reads as one shape: only its ends round.
        var corners: CACornerMask = []
        if first || marked { corners.formUnion([.layerMinXMinYCorner, .layerMaxXMinYCorner]) }
        if last || marked { corners.formUnion([.layerMinXMaxYCorner, .layerMaxXMaxYCorner]) }
        fill.layer.maskedCorners = corners
        // While selecting, a tap anywhere on the row is the list's.
        content.isUserInteractionEnabled = !selecting
        drawMark()
        setNeedsLayout()
    }

    func setSwipe(_ offset: CGFloat, armed: Bool) {
        swipe = offset
        swipeArmed = armed
        drawMark()
        setNeedsLayout()
        layoutIfNeeded()
    }

    private func drawMark() {
        // Mid-swipe the circle shows the state the release would leave.
        let on = swipeArmed ? !selected : selected
        mark.image = UIImage(systemName: on ? "checkmark.circle.fill" : "circle")
        mark.tintColor = on ? tintColor : .tertiaryLabel
        mark.alpha = selecting || swipe < 0 ? 1 : 0
    }

    private func paintFill(marked: Bool) {
        fill.backgroundColor = marked ? .systemFill : tintColor.withAlphaComponent(Self.fillAlpha)
    }

    override func tintColorDidChange() {
        super.tintColorDidChange()
        paintFill(marked: marked)
        drawMark()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        fill.frame = CGRect(
            x: Self.fillInset, y: 0,
            width: bounds.width - 2 * Self.fillInset, height: bounds.height - fillGap)
        ground.frame = fill.frame
        let room = selecting ? Self.markRoom : 0
        mark.frame = CGRect(
            x: bounds.width - Self.fillInset - Self.markRoom, y: 0,
            width: Self.markRoom, height: bounds.height - fillGap)
        // The content gives the circle its room while selecting; a
        // swipe slides it further, uncovering the circle before then.
        content.frame = CGRect(x: swipe, y: 0, width: bounds.width - room, height: bounds.height - fillGap)
        if !selecting, swipe < 0 {
            content.frame.size.width = bounds.width
        }
    }
}
#endif
