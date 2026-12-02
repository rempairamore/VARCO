import SwiftUI
import AppKit

/// The symbol of a profile on a disc of its colour (`ProfileLook`).
struct ProfileBadge: View {
    let icon: String
    let tint: String
    var size: CGFloat = 30

    init(profile: Profile, size: CGFloat = 30) {
        icon = ProfileLook.icon(profile)
        tint = ProfileLook.tint(profile)
        self.size = size
    }

    init(icon: String, tint: String, size: CGFloat = 30) {
        self.icon = icon
        self.tint = tint
        self.size = size
    }

    var body: some View {
        ZStack {
            Circle().fill(ProfileBadge.colour(tint).gradient)
            Image(systemName: icon)
                .font(.system(size: size * 0.45, weight: .semibold))
                .foregroundStyle(.white)
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    /// The system colour of a name of `ProfileLook.tints`.
    static func colour(_ name: String) -> Color {
        let colour: NSColor
        switch name {
        case "blue": colour = .systemBlue
        case "teal": colour = .systemTeal
        case "green": colour = .systemGreen
        case "yellow": colour = .systemYellow
        case "orange": colour = .systemOrange
        case "red": colour = .systemRed
        case "pink": colour = .systemPink
        case "purple": colour = .systemPurple
        case "indigo": colour = .systemIndigo
        default: colour = .systemGray
        }
        return Color(nsColor: colour)
    }
}

/// The name of a profile, after the mark of its protocol for a VPN. A knocking profile
/// has no mark: in the popover it is in a section of its own.
struct ProfileTitle: View {
    let profile: Profile

    var body: some View {
        HStack(spacing: 5) {
            if profile.kind != .door {
                KindMark(kind: profile.kind, size: 13)
                    .foregroundStyle(.secondary)
                    .help(profile.kind.title)
                    .accessibilityHidden(true)
            }
            Text(profile.name).lineLimit(1).font(.system(size: 13, weight: .medium))
        }
    }
}

/// The switch of a VPN, in the popover and in the profiles window, drawn like the iOS
/// one. On is green; a switch that cannot be used, because another VPN is on, is
/// plainly grey.
struct VPNSwitchStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        VPNSwitch(configuration: configuration)
    }
}

private struct VPNSwitch: View {
    let configuration: ToggleStyleConfiguration
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        let on = configuration.isOn
        // A button, so that keyboard navigation reaches it; disabled, it ignores clicks.
        Button { configuration.isOn.toggle() } label: {
            ZStack(alignment: on ? .trailing : .leading) {
                Capsule().fill(on ? Color(nsColor: .systemGreen) : (enabled ? Color.primary.opacity(0.16) : Theme.lockedTrack))
                Circle().fill(enabled ? Color.white : Theme.lockedKnob)
                    .shadow(color: .black.opacity(enabled ? 0.22 : 0), radius: 1.5, y: 1)
                    .padding(2)
            }
            .frame(width: 40, height: 24)
            .contentShape(Capsule())
        }
        .buttonStyle(Bare())
        .animation(.easeOut(duration: 0.15), value: on)
        // VoiceOver gets a real switch.
        .accessibilityRepresentation {
            Toggle(isOn: configuration.$isOn) { configuration.label }
        }
    }
}

/// The switch that connects and disconnects a VPN profile, in the popover and in the
/// profiles window. While another VPN is on, or while this one disconnects, it is grey
/// and its tooltip says why.
struct VPNToggle: View {
    @EnvironmentObject var m: Model
    let profile: Profile

    var body: some View {
        let current = profile.id == m.active
        let stopping = current && m.phase == .stopping
        let reason: String? = current
            ? (stopping ? "The VPN is disconnecting." : nil)
            : (m.whyUnavailable(profile) ?? (m.active != nil ? "Disconnect the current VPN first." : nil))
        Toggle(isOn: Binding(get: { current && !stopping }, set: { on in
            if on { m.connect(profile) } else { m.stop() }
        })) { Text(profile.name) }
            .toggleStyle(VPNSwitchStyle())
            .disabled(reason != nil)
            .help(reason ?? (current ? "Disconnect" : "Connect"))
            .accessibilityHint(reason ?? (current ? "Disconnects the VPN" : "Connects the VPN"))
    }
}

/// A button drawn only by its label. Unlike `.plain`, it does not fade a disabled
/// switch: the locked colours already say that it cannot be used.
private struct Bare: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { configuration.label }
}

/// The knock button of a door, in the popover and in the profiles window: a hand on a
/// capsule, red while the door is closed, orange while a check or a knock runs, green
/// once the door is found open. Clicking it checks the door and knocks when it is closed.
struct KnockButton: View {
    @EnvironmentObject var m: Model
    @ObservedObject var monitor: DoorMonitor
    let profile: Profile

    var body: some View {
        let status = monitor.states[profile.id] ?? .inactive
        let monitoring = monitor.isMonitoring(profile.id)
        let look = monitor.look(profile)
        let reason = m.whyUnavailable(profile) ?? (status == .checking ? "A check is running." : nil)
        let resumes = profile.checksEnabled && !monitoring
        let colour: Color = look == .open ? Color(nsColor: .systemGreen) : (look == .busy ? Theme.caution : Theme.error)
        Button { m.activateDoor(profile) } label: {
            Image(systemName: "hand.raised.fill").font(.system(size: 11, weight: .bold)).foregroundStyle(.white)
                .frame(width: 40, height: 24)
                .background(Capsule().fill(colour))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        // A busy door keeps its colour; only a door that cannot be knocked fades.
        .disabled(reason != nil)
        .opacity(m.whyUnavailable(profile) != nil ? 0.4 : 1)
        .help(reason ?? (look == .open
            ? "The door is open. Click to check it again and knock if it has closed."
            : (look == .busy ? "Checking the door…"
               : (resumes ? "Knock, and monitor the door again" : "The door is closed. Click to knock."))))
        .accessibilityLabel((look == .open ? "Door open. Check again: " : (look == .busy ? "Checking: " : "Knock: ")) + profile.name)
        .accessibilityHint(reason ?? "")
        .contextMenu {
            Button("Knock now") { m.activateDoor(profile) }.disabled(reason != nil)
            if profile.checksEnabled && monitoring {
                Button("Stop monitoring") { monitor.stop(profile.id) }
            }
        }
    }
}
