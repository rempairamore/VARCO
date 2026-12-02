import SwiftUI
import AppKit

/// The popover of the status item: a header with the session, then the VPN and the
/// door profiles in two cards of six per page. It follows the system appearance; the
/// colours are in Sources/Theme.swift.
struct Tray: View {
    @EnvironmentObject var m: Model
    let manage: () -> Void
    let showLogs: () -> Void
    @State private var vpnPage = 0
    @State private var doorPage = 0

    var body: some View {
        let vpns = m.profiles.filter { $0.kind != .door }
        let doors = m.profiles.filter { $0.kind == .door }
        VStack(alignment: .leading, spacing: 10) {
            TrayHeader(manage: manage)
            TrayNotices(showLogs: showLogs)
            if m.profiles.isEmpty {
                Button("Import your first profile…") { manage(); m.importFiles() }
                    .buttonStyle(.borderedProminent)
            }
            if !vpns.isEmpty {
                TraySection(title: "VPN", profiles: vpns, page: $vpnPage) { TrayVPNRow(profile: $0, showLogs: showLogs) }
            }
            if !doors.isEmpty {
                TraySection(title: "Doors", profiles: doors, page: $doorPage) { TrayDoorRow(profile: $0) }
            }
            Divider()
            HStack {
                Button(action: manage) { Label("Manage profiles", systemImage: "gearshape") }
                Spacer()
                Button("Logs", action: showLogs)
                Spacer()
                Button { NSApp.terminate(nil) } label: {
                    Label(m.quitPending ? "Quitting…" : "Quit", systemImage: "power")
                        .padding(.horizontal, 5).frame(minHeight: 26)
                        .contentShape(Rectangle())
                }.disabled(m.quitPending)
                    .accessibilityLabel("Quit VARCO")
                    .help(m.active == nil ? "Quit VARCO" : "Disconnect VPN and quit VARCO")
            }.font(.callout).foregroundStyle(.secondary)
        }
        .buttonStyle(.plain).padding(16).frame(width: 350)
        .draculaSurface()
        .onAppear {
            // Open on the page of the VPN in use.
            if let index = vpns.firstIndex(where: { $0.id == m.active }) { vpnPage = Paging.page(of: index) }
        }
    }
}

/// The name, and on the right the VPN session in two short lines: its profile and its
/// state, with the time once the tunnel is confirmed.
private struct TrayHeader: View {
    @EnvironmentObject var m: Model
    let manage: () -> Void

    var body: some View {
        HStack(spacing: 7) {
            Image(nsImage: MenuBarArt.idle).renderingMode(.template).foregroundStyle(Theme.accent).accessibilityHidden(true)
            Text("VARCO").font(.system(size: 15, weight: .semibold, design: .rounded))
            Spacer(minLength: 8)
            TraySession()
            Button(action: manage) { Image(systemName: "slider.horizontal.3").font(.system(size: 13)) }
                .foregroundStyle(.secondary)
                .accessibilityLabel("Manage profiles").help("Manage profiles")
        }
    }
}

private struct TraySession: View {
    @EnvironmentObject var m: Model

    var body: some View {
        let door = m.door
        let name = m.profiles.first { $0.id == m.active }?.name
        Group {
            if door == .idle {
                Text(SessionStatus.idle.message).foregroundStyle(.secondary)
            } else {
                VStack(alignment: .trailing, spacing: 0) {
                    Text(name ?? "VPN").font(.system(size: 11, weight: .medium)).lineLimit(1).truncationMode(.middle)
                    if door == .connected, let since = m.connectedSince {
                        ConnectedTime(since: since).foregroundStyle(Theme.ok)
                    } else {
                        Text(m.message).lineLimit(1).truncationMode(.tail).foregroundStyle(Theme.caution)
                    }
                }
            }
        }
        .font(.system(size: 10.5))
        .frame(maxWidth: 190, alignment: .trailing)
        .help(door == .idle ? SessionStatus.idle.message : m.message)
        .accessibilityElement(children: .combine)
    }
}

/// "Connected ·" and the time since the tunnel was confirmed, counting.
private struct ConnectedTime: View {
    let since: Date

    var body: some View {
        HStack(spacing: 3) {
            Text("Connected ·")
            Text(since, style: .timer).monospacedDigit()
        }
    }
}

/// What belongs to no row: a session whose profile is no longer listed, and its failure.
private struct TrayNotices: View {
    @EnvironmentObject var m: Model
    let showLogs: () -> Void

    var body: some View {
        if m.hasUnlistedSession {
            HStack {
                Text("A VPN without a profile here is running.").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Disconnect") { m.stop() }.font(.caption.weight(.semibold)).foregroundStyle(Theme.accent)
                    .accessibilityLabel("Disconnect VPN")
            }
        }
        if let unlistedFailure = m.unlistedFailure {
            FailureLine(failure: unlistedFailure, showLogs: showLogs, compact: true)
        }
    }
}

/// A card of profiles, six per page, with arrows on both sides of its title when there
/// is more than one page.
private struct TraySection<Row: View>: View {
    let title: String
    let profiles: [Profile]
    @Binding var page: Int
    @ViewBuilder let row: (Profile) -> Row

    var body: some View {
        let pages = Paging.pages(profiles.count)
        let current = Paging.clamp(page, count: profiles.count)
        VStack(spacing: 4) {
            HStack(spacing: 8) {
                if pages > 1 { arrow("chevron.left", "Previous page", enabled: current > 0) { page = current - 1 } }
                Spacer()
                Text(title).font(.system(size: 12, weight: .semibold))
                if pages > 1 {
                    Text("page \(current + 1) of \(pages)").font(.system(size: 11)).foregroundStyle(.secondary)
                }
                Spacer()
                if pages > 1 { arrow("chevron.right", "Next page", enabled: current < pages - 1) { page = current + 1 } }
            }
            .frame(minHeight: 22)
            .accessibilityElement(children: .contain)
            ForEach(profiles[Paging.range(current, count: profiles.count)]) { row($0) }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color.primary.opacity(0.05)))
    }

    private func arrow(_ symbol: String, _ label: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 9.5, weight: .bold))
                .frame(width: 22, height: 22)
                .background(Circle().fill(Color.primary.opacity(0.08)))
                .contentShape(Circle())
        }
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.35)
        .accessibilityLabel(label + " of " + title)
        .help(label)
    }
}

/// A VPN profile: its badge, the mark of its protocol and its name, and a switch that
/// connects it. While one VPN is on, the switches of the others are grey.
private struct TrayVPNRow: View {
    @EnvironmentObject var m: Model
    let profile: Profile
    let showLogs: () -> Void

    var body: some View {
        let current = profile.id == m.active
        let connected = current && m.door == .connected
        let unavailable = m.whyUnavailable(profile)
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                ProfileBadge(profile: profile, size: 26)
                VStack(alignment: .leading, spacing: 1) {
                    ProfileTitle(profile: profile)
                    Group {
                        if connected, let since = m.connectedSince {
                            ConnectedTime(since: since)
                        } else {
                            Text(current ? m.phase.label : (unavailable ?? profile.kind.title + (profile.knocking ? " · Knocking" : "")))
                        }
                    }
                    .font(.system(size: 11)).foregroundStyle(connected ? Theme.ok : (current ? Theme.caution : Color.secondary))
                    .lineLimit(1)
                }
                Spacer(minLength: 4)
                VPNToggle(profile: profile)
            }
            if let failure = m.lastFailure, failure.profile == profile.id {
                FailureLine(failure: failure, showLogs: showLogs, compact: true).padding(.leading, 36).padding(.bottom, 4)
            }
        }
        .padding(.vertical, 3)
    }
}

/// A knocking profile: its badge, its name, the state of the door and the knock button.
private struct TrayDoorRow: View {
    @EnvironmentObject var m: Model
    let profile: Profile

    var body: some View {
        HStack(spacing: 10) {
            ProfileBadge(profile: profile, size: 26)
            VStack(alignment: .leading, spacing: 1) {
                ProfileTitle(profile: profile)
                DoorStatusText(monitor: m.doors, profile: profile)
                    .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 4)
            KnockButton(monitor: m.doors, profile: profile)
        }
        .padding(.vertical, 3)
    }
}
