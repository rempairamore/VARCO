import SwiftUI
import AppKit

/// The profile selected in the sidebar of the profiles window, in the grouped boxes of
/// System Settings: its badge, name and switch (the knock button for a door) on top,
/// then the connection or the door, the port knocking, and the buttons that change it.
struct ProfileDetail: View {
    @EnvironmentObject private var m: Model
    let profile: Profile
    let edit: () -> Void
    let configuration: () -> Void
    let remove: () -> Void
    let showLogs: () -> Void

    private var vpn: Bool { profile.kind != .door }
    private var current: Bool { m.active == profile.id }

    var body: some View {
        Form {
            Section {
                ProfileHero(profile: profile)
                if let failure = m.lastFailure, failure.profile == profile.id {
                    FailureLine(failure: failure, showLogs: showLogs)
                } else if let issue = m.whyUnavailable(profile) {
                    // This is why the switch or the knock button cannot be used.
                    IssueLine(text: issue)
                }
            }
            if vpn { connection } else { door }
            Section {
                if profile.knocking {
                    LabeledContent("Knock host") { Text(profile.host).textSelection(.enabled) }
                    LabeledContent("Sequence") {
                        let ports = profile.sequence.split { $0.isWhitespace || $0 == "," }
                        PortFlow {
                            ForEach(Array(ports.enumerated()), id: \.offset) { port in
                                Text(String(port.element)).font(.system(.callout, design: .monospaced))
                                    .foregroundStyle(.primary)
                                    .padding(.horizontal, 7).padding(.vertical, 3)
                                    .background(.quaternary, in: Capsule()).fixedSize()
                            }
                        }
                        .accessibilityElement(children: .combine)
                    }
                    if let port = profile.checkPort {
                        LabeledContent("Protected endpoint") {
                            Text("\(profile.targetHost) · TCP \(port)").textSelection(.enabled)
                        }
                    }
                } else {
                    LabeledContent("Port knocking") { Text("Off") }
                }
            } header: {
                Text("Port knocking")
            } footer: {
                actions
            }
        }
        .formStyle(.grouped)
    }

    private var connection: some View {
        Section("Connection") {
            LabeledContent("Status") { VPNStatusText(profile: profile) }
            LabeledContent("Mode") { Text("In the background, with the engine installed with VARCO") }
            LabeledContent("Configuration file") {
                HStack(spacing: 8) {
                    Text(URL(fileURLWithPath: profile.path).lastPathComponent)
                        .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                        .help(profile.path)
                    Button("Show in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: profile.path)])
                    }
                    .help("Show the configuration file of " + profile.name + " in the Finder")
                }
            }
        }
    }

    private var door: some View {
        Section("Door") {
            LabeledContent("Status") {
                HStack(spacing: 6) {
                    DoorLamp(monitor: m.doors, profile: profile)
                    DoorStatusText(monitor: m.doors, profile: profile)
                }
            }
            LabeledContent("Periodic checks") {
                HStack(spacing: 8) {
                    let minutes = profile.checkMinutes ?? 5
                    Text(!profile.checksEnabled ? "Off" : (minutes == 1 ? "Every minute" : "Every \(minutes) minutes"))
                    StopMonitoringButton(monitor: m.doors, profile: profile)
                }
            }
        }
    }

    private var actions: some View {
        let busy = "Disconnect this profile before changing it."
        return HStack(spacing: 8) {
            Button("Edit…", action: edit).disabled(current)
                .help(current ? busy : "Change the settings of " + profile.name)
            if vpn {
                Button("Edit configuration…", action: configuration).disabled(current)
                    .help(current ? busy : "Edit the configuration file of " + profile.name)
            }
            Spacer()
            Button("Remove profile…", role: .destructive, action: remove).disabled(current)
                .foregroundStyle(current ? Color.secondary : Theme.error)
                .help(current ? "Disconnect this profile before removing it." : "Remove " + profile.name + " from VARCO")
        }
        .foregroundStyle(.primary)
        .padding(.top, 6)
    }
}

/// The top of the pane: the badge, the name, the protocol, and what turns the profile
/// on: the switch of a VPN, the knock button of a door.
private struct ProfileHero: View {
    @EnvironmentObject var m: Model
    let profile: Profile

    var body: some View {
        HStack(spacing: 14) {
            ProfileBadge(profile: profile, size: 52)
            VStack(alignment: .leading, spacing: 3) {
                Text(profile.name).font(.title2.weight(.semibold)).lineLimit(2).textSelection(.enabled)
                HStack(spacing: 5) {
                    KindMark(kind: profile.kind, size: 12)
                    Text(profile.kind.title + (profile.knocking && profile.kind != .door ? " · Port knocking" : ""))
                }
                .font(.callout).foregroundStyle(.secondary)
            }
            Spacer(minLength: 12)
            if profile.kind == .door {
                KnockButton(monitor: m.doors, profile: profile)
            } else {
                VPNToggle(profile: profile)
            }
        }
        .padding(.vertical, 6)
    }
}

/// The state of a VPN profile in words: connected with the time, the phase of the
/// session that is under way, or not connected.
private struct VPNStatusText: View {
    @EnvironmentObject var m: Model
    let profile: Profile

    var body: some View {
        let current = m.active == profile.id
        if current, m.door == .connected, let since = m.connectedSince {
            HStack(spacing: 5) {
                Circle().fill(Color(nsColor: .systemGreen)).frame(width: 7, height: 7).accessibilityHidden(true)
                Text("Connected for")
                Text(since, style: .timer).monospacedDigit()
            }
            .foregroundStyle(Theme.ok)
            .accessibilityElement(children: .combine)
        } else if current {
            Text(m.message).foregroundStyle(Theme.caution)
        } else {
            Text(SessionStatus.idle.message)
        }
    }
}

/// The ports of a knock sequence, on as many lines as they need.
private struct PortFlow: Layout {
    private func arrange(_ width: CGFloat, _ subviews: Subviews) -> (points: [CGPoint], size: CGSize) {
        var points: [CGPoint] = []
        var x: CGFloat = 0, y: CGFloat = 0, height: CGFloat = 0, used: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > 0 && x + size.width > width { x = 0; y += height + 5; height = 0 }
            points.append(CGPoint(x: x, y: y))
            used = max(used, x + size.width)
            x += size.width + 6
            height = max(height, size.height)
        }
        return (points, CGSize(width: used, height: y + height))
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(proposal.width ?? .infinity, subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (view, point) in zip(subviews, arrange(bounds.width, subviews).points) {
            view.place(at: CGPoint(x: bounds.minX + point.x, y: bounds.minY + point.y), anchor: .topLeading, proposal: .unspecified)
        }
    }
}
