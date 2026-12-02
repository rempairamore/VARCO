import Foundation

// The content of the Logs pane: what is kept, how repeated lines are collapsed, what
// a search finds and what a copy or an export writes. Foundation only, so that
// Tests/InterfaceCheck.swift can compile it without the app.

struct LogEntry: Identifiable, Equatable {
    let id: UUID
    /// When the line was reported, the first time.
    let date: Date
    let profile: String
    /// The line as it was reported last.
    var message: String
    /// What kind of line this is, when its source says: the code of a session event
    /// (`connecting`, `failed`…), `door` for a door monitor, `VPN service` for a line of
    /// the service log. Nil for what the app itself notes.
    let category: String?
    /// How many times in a row the profile reported this line, and when last.
    var count = 1
    var latest: Date

    init(date: Date, profile: String, message: String, category: String?) {
        id = UUID()
        self.date = date
        self.profile = profile
        self.message = message
        self.category = category
        latest = date
    }

    /// True when the search text occurs in the profile, the category or the message.
    func matches(_ query: String) -> Bool {
        let wanted = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if wanted.isEmpty { return true }
        return [profile, category ?? "", message].contains {
            $0.range(of: wanted, options: [.caseInsensitive, .diacriticInsensitive]) != nil
        }
    }
}

struct LogBook: Equatable {
    static let capacity = 1000

    /// Oldest first, in the order of their latest date.
    private(set) var entries: [LogEntry] = []

    /// The category of the door monitors' lines.
    static let door = "door"
    /// The category of the lines taken from the log of the VPN service.
    static let service = "VPN service"
    /// A category whose lines replace one another: a connected WireGuard tunnel reports
    /// `connected` again whenever the time of its latest handshake changes.
    static let renewed = "connected"

    /// Adds a line. A line that says again what the profile said last is not added a
    /// second time: that entry counts it and takes its time. A door that is checked
    /// every five minutes would otherwise fill the log with one answer.
    mutating func record(profile: String, message: String, category: String? = nil, at date: Date = Date()) {
        var entry = LogEntry(date: date, profile: profile, message: message, category: category)
        if let last = entries.lastIndex(where: { $0.profile == profile }), repeats(entries[last], entry) {
            entry = entries.remove(at: last)
            entry.count += 1
            entry.latest = date
            entry.message = message
        }
        // A line that arrives late (a session event is read up to a second after it was
        // written, the service log when a session has ended) goes where its time puts it.
        var position = entries.count
        while position > 0 && entries[position - 1].latest > entry.latest { position -= 1 }
        entries.insert(entry, at: position)
        if entries.count > LogBook.capacity { entries.removeFirst(entries.count - LogBook.capacity) }
    }

    /// True when `line` only says again what `last`, the latest entry of its profile, said.
    private func repeats(_ last: LogEntry, _ line: LogEntry) -> Bool {
        guard last.category == line.category, line.date >= last.latest else { return false }
        return last.message == line.message || line.category == LogBook.renewed
    }

    mutating func clear() {
        entries.removeAll()
    }

    /// The entries a search shows, newest first.
    func shown(matching query: String) -> [LogEntry] {
        entries.reversed().filter { $0.matches(query) }
    }

    private static let stamp: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter
    }()

    /// One entry as a line of text: time, profile, category, message, tab-separated.
    static func line(_ entry: LogEntry, timeZone: TimeZone = .current) -> String {
        stamp.timeZone = timeZone
        var message = entry.message.replacingOccurrences(of: "\n", with: " ")
        if entry.count > 1 {
            message += " (\(entry.count) times since " + stamp.string(from: entry.date) + ")"
        }
        return [stamp.string(from: entry.latest), entry.profile, entry.category ?? "", message].joined(separator: "\t")
    }

    /// What Copy and Export write: one line per entry, in the order given.
    static func text(_ entries: [LogEntry], timeZone: TimeZone = .current) -> String {
        entries.map { line($0, timeZone: timeZone) + "\n" }.joined()
    }
}

/// One line of the diagnostic log the VPN service keeps (Service/ServiceLog.swift and
/// `log` in Resources/tunnel.sh): `2026-11-29 10:00:02 tunnel[123]: OpenVPN: TLS error`.
/// The file is readable by every user so that the app can show it, and by the rules of
/// the service it never holds configurations, keys or logins.
struct ServiceLogLine: Equatable {
    static let path = "/Library/Logs/VARCO/tunnel-service.log"

    let date: Date
    /// `service` or `tunnel`.
    let source: String
    let message: String

    init?(line: String, timeZone: TimeZone = .current) {
        // The time has a fixed width; the source ends at the bracket of the process number.
        guard line.count > 20, let bracket = line.firstIndex(of: "["),
              let colon = line.range(of: "]: ", range: bracket..<line.endIndex) else { return nil }
        let stampEnd = line.index(line.startIndex, offsetBy: 19)
        guard stampEnd < bracket, line[stampEnd] == " " else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        formatter.timeZone = timeZone
        guard let date = formatter.date(from: String(line[..<stampEnd])) else { return nil }
        let source = String(line[line.index(after: stampEnd)..<bracket])
        let message = String(line[colon.upperBound...]).trimmingCharacters(in: .whitespaces)
        guard source == "service" || source == "tunnel", !message.isEmpty else { return nil }
        self.date = date
        self.source = source
        self.message = message
    }

    /// The lines of `text` written at `since` or later, the last `limit` of them. The
    /// log counts whole seconds, so a line of the second in which `since` falls counts.
    static func lines(in text: String, since: Date, limit: Int = 40, timeZone: TimeZone = .current) -> [ServiceLogLine] {
        let from = Date(timeIntervalSince1970: since.timeIntervalSince1970.rounded(.down))
        let found = text.split(separator: "\n").compactMap { ServiceLogLine(line: String($0), timeZone: timeZone) }
        return Array(found.filter { $0.date >= from }.suffix(limit))
    }

    /// The end of the log file, at most `bytes` long, or nil when there is none. It
    /// reads a file: call it away from the main thread.
    static func tail(of path: String = ServiceLogLine.path, bytes: UInt64 = 65536) -> String? {
        guard let file = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? file.close() }
        guard let size = try? file.seekToEnd() else { return nil }
        let start = size > bytes ? size - bytes : 0
        guard (try? file.seek(toOffset: start)) != nil, let data = try? file.readToEnd() else { return nil }
        let text = String(decoding: data, as: UTF8.self)
        // A tail that starts inside a line loses that line.
        guard start > 0, let newline = text.firstIndex(of: "\n") else { return text }
        return String(text[text.index(after: newline)...])
    }
}
