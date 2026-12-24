#if canImport(UIKit)
import UIKit

/// The rows under the finger during a drag: pictures of the dragged
/// rows, the grabbed one on top, in a view over the whole window so
/// they can leave the list. The stack holds the finger where it took
/// hold of the grabbed row, and stands a little larger than the rows it
/// was lifted from, which is what says a drag is on.
final class DndTouchDragStack: UIView {
    /// How much larger the lifted rows are drawn, where there is room:
    /// a row as wide as the screen grows only as far as its edges
    /// (`edgeMargin` short of them), so its corners stay in sight.
    var liftScale: CGFloat = 1.1
    static let edgeMargin: CGFloat = 2
    static let liftDuration: TimeInterval = 0.12
    static let landDuration: TimeInterval = 0.2
    /// Each card under the lead sits this much lower, and fainter.
    private static let depthStep: CGFloat = 4

    struct Card {
        /// A picture of the row.
        let view: UIView
        /// Where the card sits over the row, in this view's
        /// coordinates: the row's frame, in from its sides by `inset`.
        let frame: CGRect
        /// How far the picture (the whole row's) runs past the card
        /// on either side.
        let inset: CGFloat
    }

    private let stack = UIView()
    private let badge = UILabel()
    /// From the finger to the stack's centre, fixed at the lift.
    private var hold = CGPoint.zero

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        addSubview(stack)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// Lift `lead` (the grabbed row) with up to two of `others` under
    /// it; `count` is every row dragged, for the badge. `touch` is the
    /// finger, in this view's coordinates.
    func lift(lead: Card, others: [Card], count: Int, touch: CGPoint, cardColor: UIColor, animated: Bool) {
        stack.bounds = CGRect(origin: .zero, size: lead.frame.size)
        stack.center = CGPoint(x: lead.frame.midX, y: lead.frame.midY)
        hold = CGPoint(x: stack.center.x - touch.x, y: stack.center.y - touch.y)

        // Deepest first, so the lead is drawn last, on top.
        let under = Array(others.prefix(2))
        for (i, card) in under.enumerated().reversed() {
            let depth = CGFloat(i + 1)
            let holder = makeCard(card, size: lead.frame.size, color: cardColor, shadow: false)
            // From where the row sat to its place under the lead.
            holder.frame = convert(card.frame, to: stack)
            stack.addSubview(holder)
            let rest = CGRect(
                x: 0, y: depth * Self.depthStep, width: lead.frame.width, height: lead.frame.height)
            let settle = {
                holder.frame = rest
                holder.alpha = 1 - 0.1 * depth
            }
            if animated {
                UIView.animate(withDuration: Self.landDuration, delay: 0, options: .curveEaseOut, animations: settle)
            } else {
                settle()
            }
        }
        let top = makeCard(lead, size: lead.frame.size, color: cardColor, shadow: true)
        top.frame = CGRect(origin: .zero, size: lead.frame.size)
        stack.addSubview(top)

        if count > 1 {
            badge.text = "\(count)"
            badge.font = .preferredFont(forTextStyle: .footnote).bold()
            badge.textColor = .white
            badge.backgroundColor = tintColor
            badge.textAlignment = .center
            let side = max(22, badge.intrinsicContentSize.height + 4)
            let width = max(side, badge.intrinsicContentSize.width + 12)
            badge.frame = CGRect(x: lead.frame.width - width - 4, y: -side / 2, width: width, height: side)
            badge.layer.cornerRadius = side / 2
            badge.layer.masksToBounds = true
            stack.addSubview(badge)
        }

        let room = (bounds.width - 2 * Self.edgeMargin) / max(lead.frame.width, 1)
        let by = max(1, min(liftScale, room))
        let scale = CGAffineTransform(scaleX: by, y: by)
        if animated {
            UIView.animate(withDuration: Self.liftDuration, delay: 0, options: .curveEaseOut) {
                self.stack.transform = scale
            }
        } else {
            stack.transform = scale
        }
    }

    private func makeCard(_ card: Card, size: CGSize, color: UIColor, shadow: Bool) -> UIView {
        let holder = UIView()
        let face = UIView(frame: CGRect(origin: .zero, size: size))
        face.backgroundColor = color
        face.layer.cornerRadius = DndTouchRowView.corner
        face.layer.cornerCurve = .continuous
        face.layer.masksToBounds = true
        // The selection's colour over the backing: a lifted row looks
        // as a picked row does.
        let wash = UIView(frame: face.bounds)
        wash.backgroundColor = tintColor.withAlphaComponent(DndTouchRowView.fillAlpha)
        face.addSubview(wash)
        card.view.frame = CGRect(x: -card.inset, y: 0, width: size.width + 2 * card.inset, height: size.height)
        face.addSubview(card.view)
        holder.addSubview(face)
        if shadow {
            holder.layer.shadowColor = UIColor.black.cgColor
            holder.layer.shadowOpacity = 0.18
            holder.layer.shadowRadius = 12
            holder.layer.shadowOffset = CGSize(width: 0, height: 4)
        }
        return holder
    }

    /// The finger moved (this view's coordinates).
    func follow(_ touch: CGPoint) {
        stack.center = CGPoint(x: touch.x + hold.x, y: touch.y + hold.y)
    }

    /// The stack's frame, unscaled, for a harness.
    var stackFrame: CGRect {
        CGRect(
            x: stack.center.x - stack.bounds.width / 2, y: stack.center.y - stack.bounds.height / 2,
            width: stack.bounds.width, height: stack.bounds.height)
    }

    /// Set the stack down on `frame` (this view's coordinates; nil:
    /// where it is), back at the rows' size, then go.
    func land(on frame: CGRect?, animated: Bool, then done: @escaping () -> Void) {
        let finish = {
            self.removeFromSuperview()
            done()
        }
        guard animated else { return finish() }
        UIView.animate(
            withDuration: Self.landDuration, delay: 0, options: [.curveEaseOut, .beginFromCurrentState],
            animations: {
                self.stack.transform = .identity
                if let frame { self.stack.center = CGPoint(x: frame.midX, y: frame.midY) }
                self.badge.alpha = 0
                for card in self.stack.subviews.dropLast(self.badge.superview == nil ? 1 : 2) {
                    card.alpha = 0
                }
            },
            completion: { _ in finish() })
    }
}

private extension UIFont {
    func bold() -> UIFont {
        fontDescriptor.withSymbolicTraits(.traitBold).map { UIFont(descriptor: $0, size: 0) } ?? self
    }
}
#endif
