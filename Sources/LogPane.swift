import SwiftUI
import AppKit
import UniformTypeIdentifiers

/// The events of this run, for the Logs pane. What is kept and how is in
/// Sources/LogBook.swift.
@MainActor
final class ActivityLog: ObservableObject {
    @Published private(set) var book = LogBook()

    /// Oldest first.
    var entries: [LogEntry] { book.entries }

    func record(_ profile: String, _ message: String, category: String? = nil, at date: Date = Date()) {
        book.record(profile: profile, message: message, category: category, at: date)
    }

    func clear() {
        book.clear()
    }
}

/// The log, in the Logs pane of the profiles window.
struct LogPane: View {
    @ObservedObject var log: ActivityLog
    @State private var query = ""
    @State private var selection = Set<UUID>()
    @State private var serviceLogExists = false
    @State private var confirmingClear = false
    @State private var exportProblem = ""

    /// The entries Copy and Export take: the selected ones, or all that are shown.
    /// Oldest first, as a log file reads.
    private func chosen(from shown: [LogEntry]) -> [LogEntry] {
        let picked = shown.filter { selection.contains($0.id) }
        return (picked.isEmpty ? shown : picked).reversed()
    }

    private func copy(_ entries: [LogEntry]) {
        let board = NSPasteboard.general
        board.clearContents()
        board.setString(LogBook.text(entries), forType: .string)
    }

    private func export(_ entries: [LogEntry]) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "VARCO log " + Date().formatted(.iso8601.year().month().day()) + ".txt"
        panel.allowedContentTypes = [.plainText]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try Data(LogBook.text(entries).utf8).write(to: url, options: .atomic)
            exportProblem = ""
        } catch {
            exportProblem = "The log could not be saved. " + error.localizedDescription
        }
    }

    private func lookForServiceLog() {
        serviceLogExists = FileManager.default.fileExists(atPath: ServiceLogLine.path)
    }

    var body: some View {
        let shown = log.book.shown(matching: query)
        VStack(spacing: 0) {
            LogBar(query: $query, shown: shown.count, total: log.entries.count,
                   selected: shown.filter { selection.contains($0.id) }.count,
                   serviceLogExists: serviceLogExists,
                   copy: { copy(chosen(from: shown)) },
                   export: { export(chosen(from: shown)) },
                   clear: { confirmingClear = true },
                   revealServiceLog: {
                       NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: ServiceLogLine.path)])
                   })
            if !exportProblem.isEmpty {
                Text(exportProblem).font(.callout).foregroundStyle(Theme.error)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 12).padding(.bottom, 8)
            }
            Divider()
            if shown.isEmpty {
                Text(log.entries.isEmpty
                     ? "Connection and port knocking events will appear here."
                     : "No event matches the search.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(shown, selection: $selection) { entry in
                    LogRow(entry: entry)
                }
                .onCopyCommand { [NSItemProvider(object: LogBook.text(chosen(from: shown)) as NSString)] }
            }
        }
        .frame(minWidth: 480, maxWidth: .infinity, minHeight: 280, maxHeight: .infinity)
        .onAppear { lookForServiceLog() }
        // The pane stays on screen while the window goes to the back and returns: look
        // again whenever a window of VARCO comes to the front.
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in lookForServiceLog() }
        .confirmationDialog("Clear the log?", isPresented: $confirmingClear) {
            Button("Clear \(log.entries.count) events", role: .destructive) {
                log.clear()
                selection.removeAll()
            }
        } message: {
            Text("The events of this run are removed from this window. The log of the VPN service is not touched.")
        }
    }
}

/// The search field and the actions above the list.
private struct LogBar: View {
    @Binding var query: String
    let shown: Int
    let total: Int
    let selected: Int
    let serviceLogExists: Bool
    let copy: () -> Void
    let export: () -> Void
    let clear: () -> Void
    let revealServiceLog: () -> Void

    private var count: String {
        shown == total ? "\(total) events" : "\(shown) of \(total) events"
    }

    var body: some View {
        HStack(spacing: 10) {
            HStack(spacing: 5) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                TextField("Search the log", text: $query).textFieldStyle(.plain)
                    .accessibilityLabel("Search the log")
                if !query.isEmpty {
                    Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).foregroundStyle(.secondary)
                        .accessibilityLabel("Clear the search").help("Clear the search")
                }
            }
            .padding(.horizontal, 8).padding(.vertical, 5)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
            .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(Color.secondary.opacity(0.3)) }
            .frame(minWidth: 140, maxWidth: 260)
            Text(count).font(.caption).foregroundStyle(.secondary).fixedSize()
            Spacer(minLength: 0)
            Button(selected == 0 ? "Copy all" : "Copy selected", action: copy)
                .disabled(shown == 0)
                .help(selected == 0 ? "Copy the events shown, as text" : "Copy the \(selected) selected events, as text")
            Button("Export…", action: export)
                .disabled(shown == 0)
                .help(selected == 0 ? "Save the events shown to a text file" : "Save the selected events to a text file")
            Button("Clear", action: clear).disabled(total == 0)
                .help("Remove all events from this window")
            if serviceLogExists {
                Button("Service log", action: revealServiceLog)
                    .help("Show the log file of the VPN service in Finder: " + ServiceLogLine.path)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 9)
    }
}

private struct LogRow: View {
    let entry: LogEntry

    private var heading: String {
        guard let category = entry.category else { return entry.profile }
        return entry.profile + " \u{B7} " + category
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(entry.latest.formatted(date: .abbreviated, time: .standard))
                .font(.callout).monospacedDigit().foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(heading).font(.headline)
                    if entry.count > 1 {
                        Text("\u{D7}\(entry.count)").font(.caption.monospacedDigit())
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(.quaternary, in: Capsule())
                            .help("Reported \(entry.count) times since " + entry.date.formatted(date: .abbreviated, time: .standard))
                            .accessibilityLabel("\(entry.count) times")
                    }
                }
                Text(entry.message).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 3)
    }
}
