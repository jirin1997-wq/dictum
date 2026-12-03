import SwiftUI

/// A child of `FlowLayout` that goes under the child before it, on a row of its own, instead of next to it: the
/// suggestions under an open speaker-name field. The chips after the field keep their place in its row, so the list
/// leaves no gap beside the field.
struct FlowBelowPrevious: LayoutValueKey {
    static let defaultValue = false
}

/// Places children left to right and wraps to a new line when the row is full.
/// Used for the speaker chips, so long lists wrap instead of running off the edge.
struct FlowLayout: Layout {
    var spacing: CGFloat = 8
    var lineSpacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        return arrange(subviews, maxWidth: maxWidth).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let points = arrange(subviews, maxWidth: bounds.width).points
        for (subview, point) in zip(subviews, points) {
            subview.place(at: CGPoint(x: bounds.minX + point.x, y: bounds.minY + point.y),
                          proposal: ProposedViewSize(subview.sizeThatFits(.unspecified)))
        }
    }

    /// The position of every child and the size of the whole. A child marked `FlowBelowPrevious` waits until the row
    /// it belongs to is full, then goes under that row, starting where the child before it starts.
    private func arrange(_ subviews: Subviews, maxWidth: CGFloat) -> (points: [CGPoint], size: CGSize) {
        var points = [CGPoint](repeating: .zero, count: subviews.count)
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var widest: CGFloat = 0
        var previousX: CGFloat = 0
        var below: [(index: Int, x: CGFloat)] = []

        // Places the waiting children from `top` down; returns where the next row starts.
        func placeBelow(from top: CGFloat) -> CGFloat {
            var top = top
            for item in below {
                let size = subviews[item.index].sizeThatFits(.unspecified)
                let left = max(0, min(item.x, maxWidth - size.width))
                points[item.index] = CGPoint(x: left, y: top)
                widest = max(widest, left + size.width)
                top += size.height + lineSpacing
            }
            below.removeAll()
            return top
        }

        for (index, subview) in subviews.enumerated() {
            if subview[FlowBelowPrevious.self] {
                below.append((index, previousX))
                continue
            }
            let size = subview.sizeThatFits(.unspecified)
            if x > 0, x + size.width > maxWidth {
                y = placeBelow(from: y + rowHeight + lineSpacing)
                x = 0
                rowHeight = 0
            }
            points[index] = CGPoint(x: x, y: y)
            previousX = x
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
            widest = max(widest, x - spacing)
        }
        var bottom = y + rowHeight
        if !below.isEmpty { bottom = placeBelow(from: bottom + lineSpacing) - lineSpacing }
        return (points, CGSize(width: min(widest, maxWidth), height: bottom))
    }
}
