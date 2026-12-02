import SwiftUI
import AppKit
import UniformTypeIdentifiers

/// What the profiles window shows on the right of its sidebar: a profile, a part of the
/// settings of VARCO, or the log.
enum WindowPane: Hashable {
    case profile(UUID)
    case general, service, engines, logs
}

/// The pane of the profiles window. It lives outside the view so that the popover can
/// open the window on the log (StatusBar.showLogs).
@MainActor
final class WindowRoute: ObservableObject {
    @Published var pane: WindowPane?
}

/// The profiles window, laid out like System Settings: the profiles and the settings in
/// a sidebar, what is selected on the right.
struct Dashboard: View {
    @EnvironmentObject var m: Model
    @ObservedObject var route: WindowRoute
    @State private var query = ""
    @State private var editing: Profile?
    @State private var configuration: Profile?
    @State private var deleting: Profile?
    @State private var dropTargeted = false

    /// Imports the files dropped on the window. The file names arrive one by one and
    /// later, on other threads; the import runs once, on the main thread, when all of
    /// them are there.
    @MainActor private func importDropped(_ providers: [NSItemProvider]) -> Bool {
        let files = providers.filter { $0.canLoadObject(ofClass: URL.self) }
        guard !files.isEmpty else { return false }
        let model = m
        let dropped = DroppedFiles()
        let all = DispatchGroup()
        for file in files {
            all.enter()
            _ = file.loadObject(ofClass: URL.self) { url, _ in
                if let url, url.isFileURL { dropped.add(url) }
                all.leave()
            }
        }
        all.notify(queue: .main) {
            let urls = dropped.sorted
            if !urls.isEmpty { model.importFiles(urls) }
        }
        return true
    }

    private func newDoor() {
        editing = Profile(name: "New door", path: "", kind: .door, knocking: true, periodicChecks: false)
    }

    private func showLogs() { route.pane = .logs }

    var body: some View {
        NavigationSplitView {
            ProfilesSidebar(route: route, query: $query, importFiles: { m.importFiles() }, newDoor: newDoor)
                .draculaSurface(Theme.Dracula.sidebar)
                .navigationSplitViewColumnWidth(min: 210, ideal: 240, max: 320)
        } detail: {
            VStack(spacing: 0) {
                WindowNotices(showLogs: showLogs)
                detail.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .draculaSurface()
        }
        .background(WindowTitle(title: title))
        .onAppear {
            if route.pane == nil, let first = m.active ?? m.profiles.first?.id { route.pane = .profile(first) }
        }
        .onDrop(of: [UTType.fileURL], isTargeted: $dropTargeted) { importDropped($0) }
        .overlay {
            if dropTargeted {
                RoundedRectangle(cornerRadius: 8).strokeBorder(Color.accentColor, lineWidth: 3).padding(4)
                    .allowsHitTesting(false)
            }
        }
        // Show what an import added or updated.
        .onChange(of: m.lastImported) { imported in
            if let imported { route.pane = .profile(imported) }
        }
        .onChange(of: m.profiles.map(\.id)) { ids in
            if case .profile(let id) = route.pane, !ids.contains(id) {
                route.pane = ids.first.map(WindowPane.profile)
            } else if route.pane == nil, let last = ids.last {
                route.pane = .profile(last)
            }
        }
        .sheet(item: $configuration) { ConfigurationEditor(profile: $0).environmentObject(m) }
        .sheet(item: $editing) { Editor(profile: $0, loginIssue: m.loginIssues[$0.id]).environmentObject(m) }
        .alert("VARCO", isPresented: Binding(get: { !m.notice.isEmpty }, set: { if !$0 { m.notice = "" } })) {
            Button("OK") { m.notice = "" }
        } message: { Text(m.notice) }
        .confirmationDialog("Remove this profile from VARCO?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } })) {
            if let target = deleting {
                Button("Remove \(target.name)", role: .destructive) {
                    do { try m.remove(target) }
                    catch { m.notice = error.localizedDescription }
                }
            }
        }
    }

    private var title: String {
        switch route.pane {
        case .profile(let id): return m.profiles.first { $0.id == id }?.name ?? "VARCO"
        case .general: return "General"
        case .service: return "VPN service"
        case .engines: return "Engines and knock"
        case .logs: return "Logs"
        case nil: return "VARCO"
        }
    }

    @ViewBuilder private var detail: some View {
        switch route.pane {
        case .profile(let id):
            if let profile = m.profiles.first(where: { $0.id == id }) {
                ProfileDetail(profile: profile, edit: { editing = profile }, configuration: { configuration = profile },
                              remove: { deleting = profile }, showLogs: showLogs)
                    .id(profile.id)
            } else {
                NothingSelected(importFiles: { m.importFiles() }, newDoor: newDoor)
            }
        case .general: GeneralPane()
        case .service: ServicePane()
        case .engines: EnginesPane()
        case .logs: LogPane(log: m.log)
        case nil: NothingSelected(importFiles: { m.importFiles() }, newDoor: newDoor)
        }
    }
}

/// Gives the window it is in a title: the name of the pane, for the title bar, the
/// Window menu and Mission Control. The window is AppKit's (StatusBar.makeWindow), so
/// SwiftUI's navigation title does not reach it.
private struct WindowTitle: NSViewRepresentable {
    let title: String

    final class Carrier: NSView {
        var title = "" { didSet { window?.title = title } }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if !title.isEmpty { window?.title = title }
        }
    }

    func makeNSView(context: Context) -> Carrier { Carrier() }
    func updateNSView(_ view: Carrier, context: Context) {
        if view.title != title { view.title = title }
    }
}

/// What belongs to no profile: a session whose profile is no longer listed, and its
/// failure. Above every pane, because it matters wherever the window is.
private struct WindowNotices: View {
    @EnvironmentObject var m: Model
    let showLogs: () -> Void

    var body: some View {
        if m.hasUnlistedSession || m.unlistedFailure != nil {
            VStack(alignment: .leading, spacing: 10) {
                if m.hasUnlistedSession {
                    HStack {
                        IssueLine(text: "A VPN without a profile here is running.")
                        Spacer()
                        Button("Disconnect") { m.stop() }.accessibilityLabel("Disconnect VPN")
                    }
                }
                if let failure = m.unlistedFailure {
                    FailureLine(failure: failure, showLogs: showLogs)
                }
            }
            .padding(.horizontal, 20).padding(.vertical, 12)
            Divider()
        }
    }
}

/// The right side when no profile is selected: how to add the first one, or where to
/// choose one.
private struct NothingSelected: View {
    @EnvironmentObject var m: Model
    let importFiles: () -> Void
    let newDoor: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            Image(nsImage: MenuBarArt.idle).renderingMode(.template).resizable().frame(width: 40, height: 40)
                .foregroundStyle(.secondary).accessibilityHidden(true)
            if m.profiles.isEmpty {
                Text("No profiles yet").font(.title3.weight(.semibold))
                Text("Import a WireGuard or OpenVPN profile, or add a knocking profile. You can also drop .ovpn and .conf files on this window.")
                    .multilineTextAlignment(.center).foregroundStyle(.secondary).frame(maxWidth: 380)
                HStack {
                    Button("Import VPN profile…", action: importFiles).buttonStyle(.borderedProminent)
                    Button("New knocking profile…", action: newDoor)
                }
            } else {
                Text("Choose a profile in the sidebar.").foregroundStyle(.secondary)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// The files of one drop, collected from the threads that deliver them.
private final class DroppedFiles: @unchecked Sendable {
    private let lock = NSLock()
    private var urls: [URL] = []

    func add(_ url: URL) {
        lock.lock()
        urls.append(url)
        lock.unlock()
    }

    /// In the order of their paths, so that the notice lists them the same way every time.
    var sorted: [URL] {
        lock.lock()
        defer { lock.unlock() }
        return urls.sorted { $0.path < $1.path }
    }
}
