import SwiftUI
import AppKit

// The settings of VARCO, as panes of the profiles window: General (starting at login
// and the version), the VPN service, and the engines with knock. The VPN service runs
// its own packaged copy of the engines, so those are shown as installed with VARCO,
// next to what Homebrew has now; only knock is run from Homebrew. The service and the
// engines are checked when their pane appears, away from the main thread
// (Model.checkService, Model.checkInstallation).

struct GeneralPane: View {
    var body: some View {
        Form {
            GeneralSettings()
            Section {
                LabeledContent("Version") {
                    Text(AppVersion.number(Bundle.main.infoDictionary)).textSelection(.enabled)
                }
            }
        }
        .formStyle(.grouped)
    }
}

struct ServicePane: View {
    @EnvironmentObject var m: Model

    var body: some View {
        Form { ServiceSettings() }
            .formStyle(.grouped)
            .onAppear { m.checkService() }
    }
}

struct EnginesPane: View {
    @EnvironmentObject var m: Model

    var body: some View {
        Form {
            EngineSettings()
            KnockSettings()
        }
        .formStyle(.grouped)
        .onAppear { m.checkInstallation() }
    }
}

/// A box of a settings pane, with its title above and an explanation below.
private struct SettingsSection<Content: View>: View {
    let title: String
    var note: String? = nil
    @ViewBuilder let content: () -> Content

    var body: some View {
        Section {
            content()
        } header: {
            Text(title)
        } footer: {
            if let note {
                Text(note).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// The mark in front of a line: fine, still being checked, needs attention, or not there.
private struct StateMark: View {
    enum Kind {
        case fine, pending, attention, absent
    }
    let kind: Kind

    var body: some View {
        switch kind {
        case .fine:
            Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.okFill).accessibilityLabel("OK")
        case .pending:
            Image(systemName: "circle.dashed").foregroundStyle(.secondary).accessibilityLabel("Checking")
        case .attention:
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.caution).accessibilityLabel("Needs attention")
        case .absent:
            Image(systemName: "minus.circle").foregroundStyle(.secondary).accessibilityLabel("Not installed")
        }
    }
}

private struct GeneralSettings: View {
    /// What macOS says, asked when the pane appears and after every change.
    @State private var state = LoginItem.State.off
    @State private var problem = ""
    @AppStorage(AppearanceChoice.key) private var appearance = AppearanceChoice.system

    private func change(_ on: Bool) {
        do {
            try LoginItem.set(on)
            problem = ""
        } catch {
            problem = "macOS did not change the login item. " + error.localizedDescription
        }
        state = LoginItem.state
    }

    var body: some View {
        SettingsSection(title: "General",
                        note: "The appearance of this window and of the popover. Dark uses the Dracula colours; the menu bar follows macOS.") {
            LabeledContent("Appearance") {
                Picker("Appearance", selection: $appearance) {
                    ForEach(AppearanceChoice.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
            }
            Toggle("Start VARCO at login", isOn: Binding(get: { state != .off }, set: { change($0) }))
            if state == .needsApproval {
                HStack(alignment: .firstTextBaseline) {
                    IssueLine(text: "VARCO is switched off under Login Items in System Settings, so it does not start at login.")
                    Spacer()
                    Button("Open Login Items…") { LoginItem.openSystemSettings() }
                }
            }
            if !problem.isEmpty {
                Text(problem).font(.caption).foregroundStyle(Theme.error).fixedSize(horizontal: false, vertical: true)
            }
        }
        .onAppear { state = LoginItem.state }
        // The user may come back from System Settings with another answer.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            state = LoginItem.state
        }
    }
}

private struct ServiceSettings: View {
    @EnvironmentObject var m: Model

    var body: some View {
        SettingsSection(title: "VPN service",
                        note: "The service connects and disconnects the VPNs as root. It is installed with the VARCO package.") {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                StateMark(kind: m.service == nil ? .pending : (m.service == .ready ? .fine : .attention))
                Text(m.service?.message ?? "Checking the VPN service…").fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
            }
            HStack {
                Spacer()
                if m.service?.canBeAllowed == true {
                    Button("Open Login Items…") { LoginItem.openSystemSettings() }
                        .help("Open System Settings where the VPN service of VARCO is allowed")
                }
                Button("Check again") { m.checkService() }.disabled(m.service == nil)
            }
        }
        // Back from System Settings, the answer may be another.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if let state = m.service, state != .ready { m.checkService() }
        }
    }
}

private struct EngineSettings: View {
    @EnvironmentObject var m: Model

    var body: some View {
        SettingsSection(title: "VPN engines installed with VARCO",
                        note: "The VPN service runs its own protected copy of the engines, taken from Homebrew when VARCO was built.") {
            if m.runtime == nil {
                Text("Checking…").foregroundStyle(.secondary)
            }
            ForEach(m.engines, id: \.kind) { engine in
                VStack(alignment: .leading, spacing: 3) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        StateMark(kind: engine.included ? .fine : .absent)
                        Text(engine.kind.title)
                        Spacer()
                        Text(engine.summary).font(.system(.callout, design: .monospaced)).foregroundStyle(.secondary)
                            .textSelection(.enabled).multilineTextAlignment(.trailing)
                    }
                    if let hint = engine.hint {
                        Text(hint).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                            .padding(.leading, 24)
                    }
                }
            }
        }
    }
}

private struct KnockSettings: View {
    @EnvironmentObject var m: Model

    var body: some View {
        let version = m.tools.versions["knock"]
        let ready = m.tools.ready("knock")
        // The path remembered from an earlier scan still serves when Homebrew did not answer.
        let unchecked = version == nil && m.tools.binaries["knock"] != nil && !m.scanning
        SettingsSection(title: "Port knocking", note: "Knocking profiles use the knock program from Homebrew.") {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                StateMark(kind: ready || unchecked ? .fine : (m.scanning ? .pending : .absent))
                Text("knock")
                Spacer()
                Text(version.map { "knock " + $0 } ?? (m.scanning ? "Checking…" : (unchecked ? "Installed (version not checked)" : "Not installed")))
                    .font(.system(.callout, design: .monospaced)).foregroundStyle(.secondary).textSelection(.enabled)
                if version != nil && !ready && !m.scanning { Text("Incomplete").foregroundStyle(Theme.caution) }
            }
            if !ready && !unchecked && !m.scanning {
                HStack(spacing: 6) {
                    Text("Install it with").foregroundStyle(.secondary)
                    Text("brew install knock").font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                }
            }
            TextField("Path to brew", text: $m.custom, prompt: Text("Found automatically"))
                .help("Leave it blank to find Homebrew automatically")
            HStack(alignment: .firstTextBaseline) {
                Text(m.diagnosis).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                Button(m.scanning ? "Checking…" : "Check again") { m.refresh() }.disabled(m.scanning)
            }
        }
    }
}
