import AppKit
import ImageIO
import UniformTypeIdentifiers

// Draws the Tunnel artwork: the app icon (an iconset for Resources/VARCO.icns and
// docs/varco-icon.png) and Preview.png for the README. Run Artwork/make-artwork.sh;
// it compiles this file with Sources/TunnelGlyph.swift and Sources/MenuBarArt.swift,
// so the preview shows the glyphs exactly as the status item draws them.

@main
enum MakeArtwork {
    static func main() throws {
        let arguments = CommandLine.arguments
        guard arguments.count == 3 else {
            FileHandle.standardError.write(Data("usage: make-artwork PROJECT_ROOT ICONSET_DIRECTORY\n".utf8))
            exit(2)
        }
        let root = URL(fileURLWithPath: arguments[1], isDirectory: true)
        let iconset = URL(fileURLWithPath: arguments[2], isDirectory: true)
        try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
        for points in [16, 32, 128, 256, 512] {
            try write(icon(pixels: points), to: iconset.appendingPathComponent("icon_\(points)x\(points).png"))
            try write(icon(pixels: points * 2), to: iconset.appendingPathComponent("icon_\(points)x\(points)@2x.png"))
        }
        try write(icon(pixels: 256), to: root.appendingPathComponent("docs/varco-icon.png"))
        try write(preview(), to: root.appendingPathComponent("Preview.png"))
    }

    // MARK: The app icon

    /// The icon on the 1024 grid of macOS: a body of 824 with a corner radius of 185,
    /// a little shadow below it. The arches are designed in a box of 110.
    static func icon(pixels: Int) -> CGImage {
        bitmap(width: pixels, height: pixels) { context in
            let scale = CGFloat(pixels) / 1024
            // y down, in units of the 1024 grid.
            context.translateBy(x: 0, y: CGFloat(pixels))
            context.scaleBy(x: scale, y: -scale)
            let body = CGPath(roundedRect: CGRect(x: 100, y: 100, width: 824, height: 824),
                              cornerWidth: 185, cornerHeight: 185, transform: nil)
            context.saveGState()
            // Shadow offsets are in device space, where y points up.
            context.setShadow(offset: CGSize(width: 0, height: -10 * scale), blur: 22 * scale, color: colour(0x000000, 0.32))
            context.addPath(body)
            context.setFillColor(colour(0x0B3B3C))
            context.fillPath()
            context.restoreGState()

            context.saveGState()
            context.addPath(body)
            context.clip()
            let depth = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
                                   colors: [colour(0x0F4A4B), colour(0x072A2B)] as CFArray, locations: [0, 1])!
            context.drawLinearGradient(depth, start: CGPoint(x: 512, y: 100), end: CGPoint(x: 512, y: 924), options: [])
            context.translateBy(x: 100, y: 100)
            context.scaleBy(x: 824 / 110, y: 824 / 110)
            // From the mouth of the tunnel to the light at its end.
            for (left, right, top, shade) in [(14.0, 96.0, 55.0, 0x145C5A), (26, 84, 59, 0x1E7F7A),
                                              (37, 73, 63, 0x2BA597), (46, 64, 67, 0x6BF0C9)] as [(CGFloat, CGFloat, CGFloat, UInt32)] {
                context.addPath(arch(left: left, right: right, top: top, bottom: 96))
                context.setFillColor(colour(shade))
                context.fillPath()
            }
            context.addPath(CGPath(roundedRect: CGRect(x: 10, y: 96, width: 90, height: 4), cornerWidth: 2, cornerHeight: 2, transform: nil))
            context.setFillColor(colour(0x6BF0C9, 0.35))
            context.fillPath()
            context.restoreGState()
        }
    }

    static func arch(left: CGFloat, right: CGFloat, top: CGFloat, bottom: CGFloat) -> CGPath {
        let radius = (right - left) / 2
        let path = CGMutablePath()
        path.move(to: CGPoint(x: left, y: bottom))
        path.addLine(to: CGPoint(x: left, y: top))
        path.addArc(center: CGPoint(x: left + radius, y: top), radius: radius, startAngle: .pi, endAngle: 2 * .pi, clockwise: false)
        path.addLine(to: CGPoint(x: right, y: bottom))
        path.closeSubpath()
        return path
    }

    // MARK: The README preview

    /// The app icon and the four states of the status item on a light and a dark menu
    /// bar. Laid out in points, drawn at twice that.
    static func preview() -> CGImage {
        let width: CGFloat = 1030, height: CGFloat = 350, scale: CGFloat = 2
        return bitmap(width: Int(width * scale), height: Int(height * scale)) { context in
            context.scaleBy(x: scale, y: scale)
            let graphics = NSGraphicsContext(cgContext: context, flipped: false)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = graphics
            defer { NSGraphicsContext.restoreGraphicsState() }
            // Positions below are measured from the top.
            func rect(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> CGRect {
                CGRect(x: x, y: height - y - h, width: w, height: h)
            }
            func text(_ string: String, _ x: CGFloat, _ y: CGFloat, size: CGFloat, weight: NSFont.Weight, grey: CGFloat) {
                let font = NSFont.systemFont(ofSize: size, weight: weight)
                let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor(white: grey, alpha: 1)]
                NSAttributedString(string: string, attributes: attributes).draw(at: CGPoint(x: x, y: height - y - font.ascender))
            }

            context.setFillColor(colour(0xF5F1EB))
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))

            text("VARCO", 33, 26, size: 30, weight: .bold, grey: 0.1)
            text("Tunnel", 34, 64, size: 15, weight: .regular, grey: 0.25)
            context.draw(icon(pixels: 460), in: rect(13, 88, 230, 230))
            text("App icon", 34, 318, size: 17, weight: .semibold, grey: 0.1)

            text("Menu bar", 303, 40, size: 22, weight: .bold, grey: 0.1)
            let states: [(String, (NSAppearance) -> NSImage)] = [
                ("Idle", { _ in MenuBarArt.idle }),
                ("Connecting", { _ in MenuBarArt.working[2] }),
                ("Connected", { _ in MenuBarArt.connected }),
                ("Failed", { _ in MenuBarArt.failed }),
            ]
            let bars: [(appearance: NSAppearance, fill: UInt32, ink: NSColor, clock: CGFloat, y: CGFloat)] = [
                (NSAppearance(named: .aqua)!, 0xE5E4E1, NSColor(white: 0.1, alpha: 1), 0.2, 128),
                (NSAppearance(named: .darkAqua)!, 0x2A2D33, NSColor(white: 0.95, alpha: 1), 0.92, 218),
            ]
            for (column, (label, picture)) in states.enumerated() {
                let x = 303 + CGFloat(column) * 180
                text(label, x + 2, 96, size: 15, weight: .semibold, grey: 0.1)
                for bar in bars {
                    let shape = CGPath(roundedRect: rect(x, bar.y, 165, 70), cornerWidth: 14, cornerHeight: 14, transform: nil)
                    context.addPath(shape)
                    context.setFillColor(colour(bar.fill))
                    context.fillPath()
                    let image = picture(bar.appearance)
                    let place = rect(x + 22, bar.y + 15, 40, 40)
                    bar.appearance.performAsCurrentDrawingAppearance {
                        (image.isTemplate ? tinted(image, bar.ink) : image).draw(in: place)
                    }
                    text("09:41", x + 78, bar.y + 22, size: 21, weight: .semibold, grey: bar.clock)
                }
            }
        }
    }

    /// A template image in one colour, as macOS shows it in the menu bar.
    static func tinted(_ image: NSImage, _ ink: NSColor) -> NSImage {
        NSImage(size: image.size, flipped: false) { bounds in
            image.draw(in: bounds)
            ink.set()
            bounds.fill(using: .sourceAtop)
            return true
        }
    }

    // MARK: Plumbing

    static func bitmap(width: Int, height: Int, _ draw: (CGContext) -> Void) -> CGImage {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.interpolationQuality = .high
        draw(context)
        return context.makeImage()!
    }

    static func write(_ image: CGImage, to url: URL) throws {
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
    }

    static func colour(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
        CGColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
    }
}
