// Layout maths for StackedDisplay. Pure functions over rectangles, so they can be tested
// without monitors. Coordinates are in points, with the origin at the top left.
import CoreGraphics

/// The smallest rectangle containing all of `rs`. Empty input gives `.zero`.
func union(_ rs: [CGRect]) -> CGRect { rs.dropFirst().reduce(rs.first ?? .zero) { $0.union($1) } }

/// Shift a set of monitor bounds so that the top left of their union is (0, 0).
func normalise(_ bounds: [String: CGRect]) -> [String: CGRect] {
    let u = union(Array(bounds.values))
    return bounds.mapValues { $0.offsetBy(dx: -u.minX, dy: -u.minY) }
}

/// Push monitors apart by `gap` points per bezel, so the picture skips what a bezel would hide.
func applyGap(_ rects: [String: CGRect], gap: CGFloat) -> [String: CGRect] {
    guard gap > 0 else { return rects }
    return rects.mapValues { r in
        let cols = Set(rects.values.filter { $0.maxX <= r.minX + 1 }.map { $0.maxX.rounded() }).count
        let rows = Set(rects.values.filter { $0.maxY <= r.minY + 1 }.map { $0.maxY.rounded() }).count
        return r.offsetBy(dx: gap * CGFloat(cols), dy: gap * CGFloat(rows))
    }
}

/// Frame for the layer that holds the whole merged picture, inside the window on one monitor.
/// `rel` is that monitor's rectangle within the canvas. The layer uses AppKit's bottom-left
/// origin, so the vertical offset is measured from the bottom of the canvas.
func sliceFrame(rel: CGRect, canvas: CGSize) -> CGRect {
    CGRect(x: -rel.minX, y: -(canvas.height - rel.maxY), width: canvas.width, height: canvas.height)
}
