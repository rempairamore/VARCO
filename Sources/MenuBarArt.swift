import AppKit

/// The pictures of the status item, made from the Tunnel glyph (Sources/TunnelGlyph.swift).
/// Everything but the connected glyph is a template image, which macOS tints for a
/// light or a dark menu bar. The connected glyph keeps its colour: mint on a dark menu
/// bar, a darker green of the same hue on a light one. The menu bar is the system's, so
/// the Dracula colours of the popover and the window (Theme) do not apply here.
enum MenuBarArt {
    static let size = NSSize(width: TunnelGlyph.side, height: TunnelGlyph.side)

    /// No session.
    static let idle = template { TunnelGlyph.draw(.idle, in: $0, ink: black, light: black) }

    /// The frames of a session under way: the dash of the inner arch moves on.
    static let working: [NSImage] = (0..<TunnelGlyph.workingPhases).map { phase in
        template { TunnelGlyph.draw(.working(phase: phase), in: $0, ink: black, light: black) }
    }
    /// How long each working frame stays. Slow on purpose: it says "busy", not "look".
    static let workingStep: UInt64 = 120_000_000
    /// The same with Reduce Motion: the dashed arch, still.
    static var workingStill: NSImage { working[0] }

    /// The frames of the light rising when the tunnel is confirmed; the last is full.
    static let connecting: [NSImage] = (1...6).map { connected(fill: CGFloat($0) / 6) }
    static let connectingStep: UInt64 = 45_000_000
    /// The tunnel is confirmed.
    static var connected: NSImage { connecting[connecting.count - 1] }

    /// The idle glyph with a badge: the last VPN session failed.
    static let failed = failed(from: idle)

    /// Whether an appearance is a dark one (also the vibrant appearances of the menu bar).
    static func isDark(_ appearance: NSAppearance) -> Bool {
        let match = appearance.bestMatch(from: [.aqua, .darkAqua, .vibrantLight, .vibrantDark])
        return match == .darkAqua || match == .vibrantDark
    }

    /// The colour of the connected glyph for a menu bar of this appearance: mint
    /// (#6BF0C9) on a dark one, #0A7557 on a light one, where mint is too pale (about
    /// 1.4:1 against white; #0A7557 reaches 5.6:1).
    static func accent(dark: Bool) -> CGColor {
        dark ? CGColor(srgbRed: 107 / 255, green: 240 / 255, blue: 201 / 255, alpha: 1)
             : CGColor(srgbRed: 10 / 255, green: 117 / 255, blue: 87 / 255, alpha: 1)
    }

    private static let black = CGColor(gray: 0, alpha: 1)

    private static func template(_ draw: @escaping (CGContext) -> Void) -> NSImage {
        let image = NSImage(size: size, flipped: true) { _ in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            draw(context)
            return true
        }
        image.isTemplate = true
        return image
    }

    /// Not a template: it picks its colour from the appearance it is drawn in, and is
    /// never cached, so a menu bar that turns dark or light redraws it in the other colour.
    private static func connected(fill: CGFloat) -> NSImage {
        let image = NSImage(size: size, flipped: true) { _ in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            let colour = accent(dark: isDark(NSAppearance.currentDrawing()))
            TunnelGlyph.draw(.connected(fill: fill), in: context, ink: colour, light: colour)
            return true
        }
        image.cacheMode = .never
        image.isTemplate = false
        return image
    }

    /// The glyph with a small badge in the lower right corner. A template image like
    /// the glyph it is made from.
    static func failed(from glyph: NSImage) -> NSImage {
        let image = NSImage(size: glyph.size, flipped: false) { bounds in
            glyph.draw(in: bounds)
            guard let context = NSGraphicsContext.current?.cgContext else { return true }
            let radius = bounds.width * 0.23
            let centre = CGPoint(x: bounds.maxX - radius, y: bounds.minY + radius)
            func disc(_ r: CGFloat, at point: CGPoint = centre) -> CGRect {
                CGRect(x: point.x - r, y: point.y - r, width: r * 2, height: r * 2)
            }
            // A gap around the badge keeps it apart from the glyph behind it.
            context.setBlendMode(.clear)
            context.fillEllipse(in: disc(radius + bounds.width * 0.06))
            context.setBlendMode(.normal)
            context.setFillColor(NSColor.black.cgColor)
            context.fillEllipse(in: disc(radius))
            // The exclamation mark is cut out of the badge.
            context.setBlendMode(.clear)
            let stroke = radius * 0.34
            let stem = CGRect(x: centre.x - stroke / 2, y: centre.y - radius * 0.12, width: stroke, height: radius * 0.72)
            context.addPath(CGPath(roundedRect: stem, cornerWidth: stroke / 2, cornerHeight: stroke / 2, transform: nil))
            context.fillPath()
            context.fillEllipse(in: disc(stroke * 0.6, at: CGPoint(x: centre.x, y: centre.y - radius * 0.5)))
            return true
        }
        image.isTemplate = true
        return image
    }
}
