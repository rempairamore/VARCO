import SwiftUI
import AppKit

/// The colours of VARCO, in one place. Everything else follows the system appearance.
enum Theme {
    /// The accent for text, symbols and thin lines: the colour of the connected glyph in
    /// the menu bar (`MenuBarArt.accent`), mint in the dark appearance and a darker green
    /// of the same hue in the light one, where mint is too pale.
    static let accent = Color(nsColor: NSColor(name: nil) { appearance in
        NSColor(cgColor: MenuBarArt.accent(dark: MenuBarArt.isDark(appearance))) ?? .systemGreen
    })

    /// Something went wrong.
    static let error = Color(nsColor: .systemRed)
    /// Something needs attention, or is under way.
    static let caution = Color(nsColor: .systemOrange)

    /// A colour for each appearance, as sRGB values such as 0xDCDCDC.
    static func dynamic(light: UInt32, dark: UInt32) -> Color {
        func colour(_ v: UInt32) -> NSColor {
            NSColor(srgbRed: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255,
                    blue: CGFloat(v & 0xFF) / 255, alpha: 1)
        }
        return Color(nsColor: NSColor(name: nil) { appearance in
            colour(appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light)
        })
    }

    /// Green that reads as text on the popover: Apple's accessible green in the light
    /// appearance, the system green in the dark one.
    static let ok = dynamic(light: 0x248A3D, dark: 0x30D158)
    /// The track and the knob of a switch that cannot be used now: plainly grey, so it
    /// does not look like a switch that is off and can be turned on.
    static let lockedTrack = dynamic(light: 0xDCDCDC, dark: 0x3A3A3C)
    static let lockedKnob = dynamic(light: 0xB4B4B4, dark: 0x5E5E60)
}
