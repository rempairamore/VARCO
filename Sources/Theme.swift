import SwiftUI
import AppKit

/// The colours of VARCO, in one place. In the light appearance VARCO follows the system;
/// in the dark one it uses the Dracula palette (draculatheme.com). The menu bar is the
/// system's, so the status item keeps its own colours (MenuBarArt).
enum Theme {
    /// The colours of Dracula that VARCO uses, as sRGB values.
    enum Dracula {
        static let background: UInt32 = 0x282A36
        /// Darker than the background, for the sidebar, as Dracula's editor themes do.
        static let sidebar: UInt32 = 0x21222C
        static let currentLine: UInt32 = 0x44475A
        static let comment: UInt32 = 0x6272A4
        static let green: UInt32 = 0x50FA7B
        static let orange: UInt32 = 0xFFB86C
        static let purple: UInt32 = 0xBD93F9
        static let red: UInt32 = 0xFF5555
    }

    static func isDark(_ appearance: NSAppearance) -> Bool {
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }

    static func srgb(_ v: UInt32) -> NSColor {
        NSColor(srgbRed: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255,
                blue: CGFloat(v & 0xFF) / 255, alpha: 1)
    }

    /// A colour for each appearance, as sRGB values such as 0xDCDCDC.
    static func dynamic(light: UInt32, dark: UInt32) -> Color {
        Color(nsColor: NSColor(name: nil) { srgb(isDark($0) ? dark : light) })
    }

    /// The system's colour in the light appearance, a Dracula one in the dark.
    static func dracula(_ dark: UInt32, light: NSColor) -> Color {
        Color(nsColor: NSColor(name: nil) { isDark($0) ? srgb(dark) : light })
    }

    /// The accent for text, symbols and thin lines: a dark green in the light appearance
    /// (#0A7557, 5.6:1 against white), Dracula's purple in the dark one.
    static let accent = dynamic(light: 0x0A7557, dark: Dracula.purple)
    /// Something went wrong.
    static let error = dracula(Dracula.red, light: .systemRed)
    /// Something needs attention, or is under way.
    static let caution = dracula(Dracula.orange, light: .systemOrange)
    /// Green that reads as text: Apple's accessible green in the light appearance.
    static let ok = dynamic(light: 0x248A3D, dark: Dracula.green)
    /// Green for fills and lamps: a switch that is on, a door found open.
    static let okFill = dracula(Dracula.green, light: .systemGreen)
    /// A symbol on one of those fills: white, or Dracula's background on its bright colours.
    static let onFill = dracula(Dracula.background, light: .white)
    /// The track and the knob of a switch that cannot be used now: plainly grey, so it
    /// does not look like a switch that is off and can be turned on.
    static let lockedTrack = dynamic(light: 0xDCDCDC, dark: Dracula.currentLine)
    static let lockedKnob = dynamic(light: 0xB4B4B4, dark: Dracula.comment)
}

/// The appearance chosen under General: macOS's, or always light or dark. It is kept in
/// the preferences as `appearance`; StatusBar gives it to the profiles window, whose
/// sheets take it from there, and to the popover. The menu bar and the system alerts
/// stay with macOS.
enum AppearanceChoice: String, CaseIterable {
    case system, light, dark
    static let key = "appearance"

    static var current: AppearanceChoice {
        AppearanceChoice(rawValue: UserDefaults.standard.string(forKey: key) ?? "") ?? .system
    }

    var title: String {
        switch self {
        case .system: return "System"
        case .light: return "Light"
        case .dark: return "Dark"
        }
    }

    /// nil follows macOS.
    var appearance: NSAppearance? {
        switch self {
        case .system: return nil
        case .light: return NSAppearance(named: .aqua)
        case .dark: return NSAppearance(named: .darkAqua)
        }
    }
}

extension UserDefaults {
    /// The choice, observable with key-value observing: the property has the name of the key.
    @objc dynamic var appearance: String? { string(forKey: AppearanceChoice.key) }
}

/// Dracula's background and accent on a surface (the popover, the profiles window and
/// its sheets) in the dark appearance; nothing at all in the light one. The text stays
/// the system's, near-white in the dark appearance: setting a foreground, even the
/// system's own, would undo the shades macOS gives secondary values and the sidebar of
/// a window in the background. It changes values, never the structure of the views, so
/// switching the appearance keeps their state.
private struct DraculaSurface: ViewModifier {
    @Environment(\.colorScheme) private var scheme
    let background: UInt32

    func body(content: Content) -> some View {
        let dark = scheme == .dark
        content
            .tint(dark ? Color(nsColor: Theme.srgb(Theme.Dracula.purple)) : nil)
            .scrollContentBackground(dark ? .hidden : .automatic)
            .background(dark ? Color(nsColor: Theme.srgb(background)) : Color.clear)
    }
}

extension View {
    func draculaSurface(_ background: UInt32 = Theme.Dracula.background) -> some View {
        modifier(DraculaSurface(background: background))
    }
}
