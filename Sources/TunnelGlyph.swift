import CoreGraphics

/// The Tunnel glyph of the status item: an outer arch, an inner arch and the ground
/// line, drawn in a box of 18 by 18 points with y pointing down, as in the design.
/// CoreGraphics only, so that Artwork/MakeArtwork.swift draws the same picture for
/// the README preview.
enum TunnelGlyph {
    static let side: CGFloat = 18
    static let lineWidth: CGFloat = 1.6
    /// The dash of the inner arch while a session is under way.
    static let dash: [CGFloat] = [2.2, 2.4]
    /// How many steps the dash takes to move by one whole pattern.
    static let workingPhases = 8

    enum Look: Equatable {
        /// No session: both arches drawn as lines.
        case idle
        /// Under way: the inner arch dashed, the dash moved on by `phase` steps.
        case working(phase: Int)
        /// Connected: the inner arch filled with light up to `fill` (0 to 1) of its
        /// height, and the whole glyph in the accent colour.
        case connected(fill: CGFloat)
    }

    /// Draws `look` into a context whose y axis points down and whose unit is one
    /// point of the 18-point box. `ink` is used for lines, `light` for the filled arch.
    static func draw(_ look: Look, in context: CGContext, ink: CGColor, light: CGColor) {
        context.saveGState()
        defer { context.restoreGState() }
        context.setLineWidth(lineWidth)
        context.setLineCap(.round)
        context.setLineJoin(.round)
        context.setStrokeColor(ink)

        context.addPath(arch(left: 2, right: 16, top: 9))
        context.addPath(line(from: CGPoint(x: 1, y: 16.5), to: CGPoint(x: 17, y: 16.5)))
        context.strokePath()

        switch look {
        case .idle:
            context.addPath(arch(left: 6, right: 12, top: 11.5))
            context.strokePath()
        case .working(let phase):
            let pattern = dash.reduce(0, +)
            let step = CGFloat(phase % workingPhases) * pattern / CGFloat(workingPhases)
            context.setLineDash(phase: -step, lengths: dash)
            context.addPath(arch(left: 6, right: 12, top: 11.5))
            context.strokePath()
        case .connected(let fill):
            // The light rises from the ground until it fills the inner arch.
            let shape = arch(left: 5.4, right: 12.6, top: 11.5, closed: true)
            let top = shape.boundingBox.minY
            let level = 16.5 - (16.5 - top) * min(max(fill, 0), 1)
            context.saveGState()
            context.clip(to: CGRect(x: 0, y: level, width: side, height: side - level))
            context.addPath(shape)
            context.setFillColor(light)
            context.fillPath()
            context.restoreGState()
            if fill < 1 {
                context.addPath(arch(left: 6, right: 12, top: 11.5))
                context.strokePath()
            }
        }
    }

    /// An arch standing on the ground line: two legs and a half circle between them.
    private static func arch(left: CGFloat, right: CGFloat, top: CGFloat, closed: Bool = false) -> CGPath {
        let radius = (right - left) / 2
        let path = CGMutablePath()
        path.move(to: CGPoint(x: left, y: 16.5))
        path.addLine(to: CGPoint(x: left, y: top))
        // Increasing angles from the left through the top (y down) to the right.
        path.addArc(center: CGPoint(x: left + radius, y: top), radius: radius,
                    startAngle: .pi, endAngle: 2 * .pi, clockwise: false)
        path.addLine(to: CGPoint(x: right, y: 16.5))
        if closed { path.closeSubpath() }
        return path
    }

    private static func line(from start: CGPoint, to end: CGPoint) -> CGPath {
        let path = CGMutablePath()
        path.move(to: start)
        path.addLine(to: end)
        return path
    }
}
