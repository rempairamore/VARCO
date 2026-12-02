import Foundation

// Checks for the app's side of the status contract (Sources/SessionStatus.swift): the
// codes are the ones Resources/relay.sh publishes, a status file and an event line are
// read as documented there, files of an older version degrade instead of failing, the
// final status is never a stale one, and the door derives from the phase alone.
// The run prints each failure and exits 1.

@main enum SessionStatusCheck {
    static var failures: [String] = []
    static var count = 0

    static func expect(_ label: String, _ condition: Bool) {
        count += 1
        if !condition { failures.append(label) }
    }

    static func main() {
        codesMatchTheWorkers()
        statusFilesAreRead()
        olderFilesDegrade()
        finalStatusIsTerminal()
        snapshotLooksForTheMarkerFirst()
        eventLinesAreRead()
        connectionTimeIsReadFromTheEvents()
        doorDerivesFromThePhase()
        menuBarShowsTheSession()
        quitAsksOnlyInPerson()
        for failure in failures { print("FAILED " + failure) }
        print("Session status: \(count) checks, \(failures.count) failed.")
        exit(failures.isEmpty ? 0 : 1)
    }

    // MARK: The codes

    /// The list relay.sh accepts, read from the script itself.
    static func workerCodes() -> [String] {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let script = (try? String(contentsOf: root.appendingPathComponent("Resources/relay.sh"), encoding: .utf8)) ?? ""
        for line in script.components(separatedBy: "\n") where line.hasPrefix("status_codes=\"") {
            return line.dropFirst("status_codes=\"".count).dropLast().split(separator: " ").map(String.init)
        }
        return []
    }

    static func codesMatchTheWorkers() {
        let workers = workerCodes()
        let app = SessionPhase.allCases.map { $0.rawValue }
        expect("codes: relay.sh accepts \(workers), the app knows \(app)", workers == app && !app.isEmpty)
        expect("codes: only disconnected and failed may be final",
               SessionPhase.allCases.filter { $0.isFinal } == [.disconnected, .failed])
        expect("codes: a phase has no label", SessionPhase.allCases.allSatisfy { !$0.label.isEmpty })
    }

    // MARK: The status file

    static func statusFilesAreRead() {
        for phase in SessionPhase.allCases {
            let read = SessionStatus(fileContent: phase.rawValue + "\tSome text\u{2026}\n")
            expect("status: \(phase.rawValue) was not read", read == SessionStatus(phase: phase, message: "Some text\u{2026}"))
        }
        expect("status: the message of a connected WireGuard session was changed",
               SessionStatus(fileContent: "connected\tTunnel up \u{B7} Latest handshake 29/11 10:00:02\n")?.message == "Tunnel up \u{B7} Latest handshake 29/11 10:00:02")
        // A code without a text still decides the phase; the label stands in.
        expect("status: a code with an empty text was not read as that phase",
               SessionStatus(fileContent: "reconnecting\t\n") == SessionStatus(phase: .reconnecting, message: "Reconnecting"))
        // Only the first line counts, and a further tab is not a separator.
        expect("status: a second line was read", SessionStatus(fileContent: "connected\tUp\nfailed\tDown\n") == SessionStatus(phase: .connected, message: "Up"))
        expect("status: a tab in the text was not flattened", SessionStatus(fileContent: "failed\tone\ttwo")?.message == "one two")
        expect("status: CRLF left a carriage return", SessionStatus(fileContent: "connected\tUp\r\n")?.message == "Up")
        expect("status: an empty file produced a status", SessionStatus(fileContent: "") == nil && SessionStatus(fileContent: "\n \n") == nil)
        expect("status: idle is not the disconnected phase", SessionStatus.idle.phase == .disconnected && !SessionStatus.idle.message.isEmpty)
    }

    static func olderFilesDegrade() {
        // What the workers of 0.7.3 wrote: the text alone.
        for text in ["Connected \u{B7} OpenVPN", "Tunnel up \u{B7} Latest handshake 29/11 10:00:02", "OpenVPN \u{B7} GET_CONFIG",
                     "Checking gw.example TCP 443 (nc -zv -w 1)\u{2026}", "Port knocking failed."] {
            expect("older status: \"\(text)\" is not shown as connecting with its text",
                   SessionStatus(fileContent: text + "\n") == SessionStatus(phase: .connecting, message: text))
        }
        expect("older status: a requested disconnect is not recognised",
               SessionStatus(fileContent: "Disconnected\n") == SessionStatus(phase: .disconnected, message: "Disconnected"))
        // Unknown codes, wrong case, a code without a tab: text, never a phase.
        expect("unknown code: taken as a phase", SessionStatus(fileContent: "bogus\ttext\n") == SessionStatus(phase: .connecting, message: "bogus text"))
        expect("unknown code: upper case taken as a phase", SessionStatus(fileContent: "CONNECTED\tUp\n")?.phase == .connecting)
        expect("unknown code: a code without a tab taken as a phase", SessionStatus(fileContent: "connected\n") == SessionStatus(phase: .connecting, message: "connected"))
        expect("unknown code: a code followed by a space taken as a phase", SessionStatus(fileContent: "connected Up\n")?.phase == .connecting)
        // Bytes that are not text were replaced when the file was decoded; nothing here may trap.
        let odd = String(decoding: [0xFF, 0xFE, 0x09, 0x00, 0x41] as [UInt8], as: UTF8.self)
        expect("unreadable status: not degraded to connecting", SessionStatus(fileContent: odd)?.phase == .connecting)
        expect("unreadable status: a lone tab produced a status", SessionStatus(fileContent: "\t\n") == nil)
    }

    static func finalStatusIsTerminal() {
        let done = SessionStatus(phase: .disconnected, message: "Disconnected")
        let broken = SessionStatus(phase: .failed, message: "Port knocking failed.")
        expect("final: a disconnected session was changed", SessionStatus.final(done) == done)
        expect("final: a failed session was changed", SessionStatus.final(broken) == broken)
        for phase in SessionPhase.allCases where !phase.isFinal {
            let ended = SessionStatus.final(SessionStatus(phase: phase, message: "last words"))
            expect("final: a session that finished as \(phase.rawValue) did not end as failed with its text",
                   ended == SessionStatus(phase: .failed, message: "last words"))
        }
        let silent = SessionStatus.final(nil)
        expect("final: a session without a status did not end as failed", silent.phase == .failed && !silent.message.isEmpty)
    }

    // MARK: The order of the two looks

    /// A session directory whose worker ends the session (final status, then the
    /// marker) after the given number of questions about it were answered.
    final class EndingSession {
        private var questions = 0
        private let endsAfter: Int
        let before = "connected\tConnected \u{B7} OpenVPN\n"
        let after = "disconnected\tDisconnected\n"

        init(endsAfter: Int) { self.endsAfter = endsAfter }

        private func ended() -> Bool {
            defer { questions += 1 }
            return questions >= endsAfter
        }

        func exists(_ file: String) -> Bool { file == "finished" ? ended() : false }
        func read(_ file: String) -> String? { file == "status" ? (ended() ? after : before) : nil }
    }

    static func snapshotLooksForTheMarkerFirst() {
        let connected = SessionStatus(phase: .connected, message: "Connected \u{B7} OpenVPN")
        let disconnected = SessionStatus(phase: .disconnected, message: "Disconnected")

        let running = EndingSession(endsAfter: 100)
        expect("snapshot: a running session is not reported as running with its status",
               SessionSnapshot.take(exists: running.exists, read: running.read) == .running(connected))

        let over = EndingSession(endsAfter: 0)
        expect("snapshot: a finished session is not reported with its final status",
               SessionSnapshot.take(exists: over.exists, read: over.read) == .finished(disconnected))

        // The worker ends the session between the two looks. Whatever this look reports,
        // it must not close the session with the status from before; the next look does.
        let racing = EndingSession(endsAfter: 1)
        let first = SessionSnapshot.take(exists: racing.exists, read: racing.read)
        expect("snapshot: a session that ended between the two looks was closed as \(first)", first == .running(disconnected))
        expect("snapshot: the look after that did not close the session",
               SessionSnapshot.take(exists: racing.exists, read: racing.read) == .finished(disconnected))

        // No status at all.
        expect("snapshot: a session without a status is not running without one",
               SessionSnapshot.take(exists: { _ in false }, read: { _ in nil }) == .running(nil))
        if case .finished(let final) = SessionSnapshot.take(exists: { _ in true }, read: { _ in nil }) {
            expect("snapshot: a marker without a status did not end as failed", final.phase == .failed)
        } else {
            expect("snapshot: a marker without a status was not taken as the end", false)
        }
        // A session of an older version that ended with an error text.
        expect("snapshot: an older failure text did not end as failed",
               SessionSnapshot.take(exists: { _ in true }, read: { _ in "Port knocking failed.\n" })
                   == .finished(SessionStatus(phase: .failed, message: "Port knocking failed.")))
        expect("snapshot: an older requested disconnect did not end as disconnected",
               SessionSnapshot.take(exists: { _ in true }, read: { _ in "Disconnected\n" }) == .finished(disconnected))
    }

    // MARK: The event log

    static func eventLinesAreRead() {
        let event = SessionEvent(line: "1795945619\tconnecting\tOpenVPN stage: AUTH")
        expect("event: a line with a code was not read",
               event?.date == Date(timeIntervalSince1970: 1_795_945_619) && event?.phase == .connecting && event?.text == "OpenVPN stage: AUTH")
        let older = SessionEvent(line: "1795945619\tConnected \u{B7} OpenVPN")
        expect("event: a line of an older version was not read as text", older?.phase == nil && older?.text == "Connected \u{B7} OpenVPN")
        let unknown = SessionEvent(line: "1795945619\tbogus\ttext")
        expect("event: an unknown code was taken as a phase", unknown?.phase == nil && unknown?.text == "bogus text")
        for line in ["", "no time", "abc\tconnected\ttext", "1795945619", "1795945619\t", "nan\tconnected\ttext", "1795945619\tconnected\t"] {
            expect("event: \"\(line)\" produced an entry", SessionEvent(line: line) == nil)
        }
    }

    static func connectionTimeIsReadFromTheEvents() {
        // A session found connected when the app starts: since when, by its event log.
        let openvpn = ["100\tchecking\tChecking gw:22", "103\tconnecting\tStarting OpenVPN", "110\tconnected\tConnected \u{B7} OpenVPN"]
        expect("since: the confirmation of an OpenVPN session was not found",
               SessionEvent.connectedSince(in: openvpn) == Date(timeIntervalSince1970: 110))
        // WireGuard writes a line per handshake: the first of the run counts.
        let wireguard = ["100\tconnecting\tTunnel up \u{B7} Waiting for first handshake", "105\tconnected\tTunnel up \u{B7} Latest handshake 1",
                         "230\tconnected\tTunnel up \u{B7} Latest handshake 2", "355\tconnected\tTunnel up \u{B7} Latest handshake 3", ""]
        expect("since: a new handshake restarted the time", SessionEvent.connectedSince(in: wireguard) == Date(timeIntervalSince1970: 105))
        // After a break the time starts again.
        let again = openvpn + ["500\treconnecting\tReconnecting", "520\tchecking\tChecking gw:22", "521\tknocking\tKnocking", "530\tconnected\tConnected \u{B7} OpenVPN"]
        expect("since: a reconnection did not restart the time", SessionEvent.connectedSince(in: again) == Date(timeIntervalSince1970: 530))
        // A knock that is repeated while the tunnel is up is a note, not a break.
        let noted = wireguard + ["400\tchecking\tChecking gw:22", "401\tknocking\tKnocking"]
        expect("since: a note of a repeated knock ended the connection", SessionEvent.connectedSince(in: noted) == Date(timeIntervalSince1970: 105))
        expect("since: a session that is not connected has a connection time",
               SessionEvent.connectedSince(in: openvpn + ["500\treconnecting\tReconnecting"]) == nil
                   && SessionEvent.connectedSince(in: []) == nil
                   && SessionEvent.connectedSince(in: ["110\tConnected \u{B7} OpenVPN"]) == nil)
    }

    // MARK: The door

    static func doorDerivesFromThePhase() {
        let profile = UUID()
        for phase in SessionPhase.allCases {
            expect("door: \(phase.rawValue) without a session is not idle", DoorState(active: nil, phase: phase) == .idle)
            let expected: DoorState = phase == .connected ? .connected : (phase.isFinal ? .idle : .inProgress)
            expect("door: \(phase.rawValue) with a session is not \(expected)", DoorState(active: profile, phase: phase) == expected)
        }
    }

    // MARK: The status item

    static func menuBarShowsTheSession() {
        let profile = UUID()
        func state(_ active: UUID?, _ phase: SessionPhase, failure: SessionFailure? = nil, failed: String? = nil) -> MenuBarState {
            MenuBarState(active: active, phase: phase, profile: active == nil ? nil : "Office", failure: failure, failedProfile: failed)
        }
        // Every phase of a session has a picture that is not the idle one, and words
        // that say what is going on.
        for phase in SessionPhase.allCases where !phase.isFinal {
            let shown = state(profile, phase)
            let expected: MenuBarGlyph = phase == .connected ? .connected : .working
            expect("menu bar: \(phase.rawValue) is not drawn as \(expected)", shown.glyph == expected)
            expect("menu bar: \(phase.rawValue) is described as disconnected, or without the profile",
                   shown.title.contains("Office") && !shown.title.lowercased().contains("disconnected") && !shown.title.contains("No VPN"))
        }
        expect("menu bar: connecting is not said", state(profile, .connecting).title == "VARCO \u{B7} Office \u{B7} Connecting\u{2026}")
        expect("menu bar: connected is not said", state(profile, .connected).title == "VARCO \u{B7} Office connected")
        expect("menu bar: reconnecting reads like connected", state(profile, .reconnecting).title.contains("Reconnecting"))
        expect("menu bar: an unlisted session has no name to show", MenuBarState(active: profile, phase: .connected, profile: nil, failure: nil, failedProfile: nil).title == "VARCO \u{B7} VPN connected")

        // Without a session: idle, or the last failure until it is dismissed.
        expect("menu bar: no session is not idle", state(nil, .disconnected) == MenuBarState(active: nil, phase: .failed, profile: nil, failure: nil, failedProfile: nil)
               && state(nil, .disconnected).glyph == .idle && state(nil, .disconnected).title == "VARCO \u{B7} No VPN connected")
        let failure = SessionFailure(profile: profile, message: "The VPN server rejected authentication.", date: Date())
        let failed = state(nil, .failed, failure: failure, failed: "Office")
        expect("menu bar: a failed session looks like an idle one", failed.glyph == .failed)
        expect("menu bar: a failed session does not say which profile and why",
               failed.title == "VARCO \u{B7} Office failed: The VPN server rejected authentication.")
        // A new session, or one that is still running, counts for more than an old failure.
        expect("menu bar: an old failure hides a session", state(profile, .connecting, failure: failure, failed: "Office").glyph == .working
               && state(profile, .connected, failure: failure, failed: "Office").glyph == .connected)
        // For one poll a session can show its final phase while it is still the active one.
        expect("menu bar: a session that just failed is drawn as working", state(profile, .failed, failure: failure, failed: "Office").glyph == .failed)
    }

    // MARK: Quit

    static func quitAsksOnlyInPerson() {
        let profile = UUID()
        for phase in SessionPhase.allCases {
            let door = DoorState(active: profile, phase: phase)
            // A logout, a restart or a shutdown is never held up by a question.
            expect("quit: \(phase.rawValue) asks during a logout", !QuitConfirmation.needed(door: door, phase: phase, inPerson: false))
            let ask = !phase.isFinal && phase != .stopping
            expect("quit: \(phase.rawValue) in person: asking should be \(ask)", QuitConfirmation.needed(door: door, phase: phase, inPerson: true) == ask)
        }
        expect("quit: without a session there is a question", !QuitConfirmation.needed(door: DoorState(active: nil, phase: .disconnected), phase: .disconnected, inPerson: true))
    }
}
