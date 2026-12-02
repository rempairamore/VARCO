import SwiftUI
import AppKit

/// The sidebar of the profiles window: a search field, the VPN profiles, the knocking
/// profiles and the settings of VARCO, each in its section, and the button that adds a
/// profile at the bottom.
struct ProfilesSidebar: View {
    @EnvironmentObject var m: Model
    @ObservedObject var route: WindowRoute
    @Binding var query: String
    let importFiles: () -> Void
    let newDoor: () -> Void

    private func matches(_ text: String) -> Bool {
        let wanted = query.trimmingCharacters(in: .whitespaces)
        return wanted.isEmpty || text.localizedCaseInsensitiveContains(wanted)
    }

    var body: some View {
        let shown = m.profiles.filter { matches($0.name) }
        let vpns = shown.filter { $0.kind != .door }
        let doors = shown.filter { $0.kind == .door }
        let settings = SettingsItem.all.filter { matches($0.title) }
        List(selection: $route.pane) {
            if !vpns.isEmpty {
                Section("VPN") {
                    ForEach(vpns) { SidebarProfileRow(monitor: m.doors, profile: $0).tag(WindowPane.profile($0.id)) }
                }
            }
            if !doors.isEmpty {
                Section("Door knocking") {
                    ForEach(doors) { SidebarProfileRow(monitor: m.doors, profile: $0).tag(WindowPane.profile($0.id)) }
                }
            }
            if !settings.isEmpty {
                Section("VARCO") {
                    ForEach(settings) { item in
                        HStack(spacing: 8) {
                            SettingsIcon(symbol: item.symbol, colour: item.colour)
                            Text(item.title)
                        }
                        .tag(item.pane)
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .overlay {
            if shown.isEmpty && settings.isEmpty {
                Text("No results").foregroundStyle(.secondary)
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            SidebarSearchField(text: $query).padding(.horizontal, 10).padding(.top, 4).padding(.bottom, 6)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            Menu {
                Button("Import VPN profile…", action: importFiles)
                Button("New knocking profile…", action: newDoor)
            } label: {
                Label("Add or import…", systemImage: "plus")
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .help("Import a WireGuard or OpenVPN profile, or add a knocking profile")
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16).padding(.vertical, 10)
        }
    }
}

/// An item of the VARCO section of the sidebar.
struct SettingsItem: Identifiable {
    let pane: WindowPane
    let title: String
    let symbol: String
    let colour: Color
    var id: String { title }

    static let all = [
        SettingsItem(pane: .general, title: "General", symbol: "gearshape.fill", colour: Color(nsColor: .systemGray)),
        SettingsItem(pane: .service, title: "VPN service", symbol: "lock.shield.fill", colour: Color(nsColor: .systemBlue)),
        SettingsItem(pane: .engines, title: "Engines and knock", symbol: "shippingbox.fill", colour: Color(nsColor: .systemOrange)),
        SettingsItem(pane: .logs, title: "Logs", symbol: "doc.text.fill", colour: Color(nsColor: .systemGray)),
    ]
}

/// A white symbol on a rounded square of colour, like the icons of System Settings.
struct SettingsIcon: View {
    let symbol: String
    let colour: Color

    var body: some View {
        RoundedRectangle(cornerRadius: 5).fill(colour.gradient)
            .overlay(Image(systemName: symbol).font(.system(size: 12, weight: .semibold)).foregroundStyle(.white))
            .frame(width: 22, height: 22)
            .accessibilityHidden(true)
    }
}

/// A profile in the sidebar: its badge and its name, with a dot while it is in use.
/// Green for a connected VPN and for a door found open, orange while a VPN connects or
/// a door is being checked.
private struct SidebarProfileRow: View {
    @EnvironmentObject var m: Model
    @ObservedObject var monitor: DoorMonitor
    let profile: Profile

    private var lamp: (colour: Color, words: String)? {
        if profile.kind == .door {
            switch monitor.look(profile) {
            case .open: return (Color(nsColor: .systemGreen), "Open")
            case .busy: return (Theme.caution, "Checking")
            case .closed: return nil
            }
        }
        guard m.active == profile.id else { return nil }
        return m.door == .connected ? (Color(nsColor: .systemGreen), "Connected") : (Theme.caution, m.message)
    }

    var body: some View {
        let lamp = lamp
        HStack(spacing: 8) {
            ProfileBadge(profile: profile, size: 22)
            Text(profile.name).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 4)
            if let lamp {
                Circle().fill(lamp.colour).frame(width: 7, height: 7).help(lamp.words).accessibilityHidden(true)
            }
        }
        .help(profile.name)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(profile.name + ", " + profile.kind.title)
        .accessibilityValue(lamp?.words ?? "")
    }
}

/// The search field at the top of the sidebar. AppKit's, for its look and its clear
/// button; the window has no toolbar of its own to put a SwiftUI one in on macOS 13.
struct SidebarSearchField: NSViewRepresentable {
    @Binding var text: String

    func makeNSView(context: Context) -> NSSearchField {
        let field = NSSearchField()
        field.placeholderString = "Search"
        field.sendsSearchStringImmediately = true
        field.target = context.coordinator
        field.action = #selector(Coordinator.changed(_:))
        field.setAccessibilityLabel("Search profiles and settings")
        return field
    }

    func updateNSView(_ field: NSSearchField, context: Context) {
        context.coordinator.text = $text
        if field.stringValue != text { field.stringValue = text }
    }

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    final class Coordinator: NSObject {
        var text: Binding<String>
        init(text: Binding<String>) { self.text = text }

        @objc func changed(_ sender: NSSearchField) { text.wrappedValue = sender.stringValue }
    }
}
