import Foundation

// The app's side of the status contract with the session workers. The format is
// described at the top of Resources/relay.sh. This file uses Foundation only, so that
// Tests/SessionStatusCheck.swift can compile it without the app.

/// The state of the VPN session. The raw values are the codes the workers write: keep
/// this list equal to `status_codes` in Resources/relay.sh.
enum SessionPhase: String, CaseIterable {
    case checking
    case knocking
    case authorizing
    case connecting
    case reconnecting
    case connected
    case stalled
    case stopping
    case disconnected
    case failed

    /// A session that reached one of these has ended.
    var isFinal: Bool { self == .disconnected || self == .failed }

    /// A short name for the phase, for places that have no message of a worker to show.
    var label: String {
        switch self {
        case .checking: return "Checking the protected port"
        case .knocking: return "Knocking"
        case .authorizing: return "Contacting the VPN service"
        case .connecting: return "Connecting"
        case .reconnecting: return "Reconnecting"
        case .connected: return "Connected"
        case .stalled: return "Not responding"
        case .stopping: return "Disconnecting"
        case .disconnected: return "Disconnected"
        case .failed: return "Connection failed"
        }
    }
}

/// What a session reports about itself: the phase decides, the message is for reading.
struct SessionStatus: Equatable {
    var phase: SessionPhase
    var message: String

    /// No session.
    static let idle = SessionStatus(phase: .disconnected, message: SessionPhase.disconnected.label)

    init(phase: SessionPhase, message: String) {
        self.phase = phase
        self.message = message
    }

    /// Reads the content of a session's `status` file: `code<TAB>text`.
    ///
    /// A session started by a version that wrote the text alone, or anything else that
    /// does not begin with a known code, is shown as its text with the phase
    /// `connecting`: such a session is neither confirmed nor ended as far as the app
    /// can tell. The one exception is the word the older workers ended a requested
    /// disconnect with. Returns nil when there is no text at all.
    init?(fileContent: String) {
        let line = fileContent.split(whereSeparator: { $0.isNewline }).first.map(String.init) ?? ""
        let fields = line.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false)
        if fields.count == 2, let phase = SessionPhase(rawValue: String(fields[0])) {
            let text = SessionStatus.readable(fields[1])
            self.init(phase: phase, message: text.isEmpty ? phase.label : text)
            return
        }
        let text = SessionStatus.readable(Substring(line))
        if text.isEmpty { return nil }
        self.init(phase: text == SessionStatus.legacyDisconnected ? .disconnected : .connecting, message: text)
    }

    /// The final status of a session whose worker created `finished`, given the last
    /// status it reported. A session cannot end in a phase that is not final: one that
    /// seems to (no status, or a status from an older version) counts as failed, with
    /// what it said as the reason.
    static func final(_ reported: SessionStatus?) -> SessionStatus {
        guard let reported else {
            return SessionStatus(phase: .failed, message: "The session ended without saying why.")
        }
        if reported.phase.isFinal { return reported }
        return SessionStatus(phase: .failed, message: reported.message)
    }

    private static let legacyDisconnected = "Disconnected"

    private static func readable(_ text: Substring) -> String {
        text.replacingOccurrences(of: "\t", with: " ").trimmingCharacters(in: .whitespaces)
    }
}

/// One look at a session directory.
enum SessionSnapshot: Equatable {
    /// The worker has not finished. The status is nil until it reports one.
    case running(SessionStatus?)
    /// The worker has finished, with this final status.
    case finished(SessionStatus)

    /// Looks through the two functions it is given: whether a file of the session
    /// exists, and the content of one.
    ///
    /// The order matters. session.sh writes the final status and then creates
    /// `finished`, so the marker is looked for first: a status read after the marker
    /// was seen is the final one. Read the other way round, a session that ends between
    /// the two steps would be closed with the status it had before.
    static func take(exists: (String) -> Bool, read: (String) -> String?) -> SessionSnapshot {
        let finished = exists("finished")
        let reported = read("status").flatMap { SessionStatus(fileContent: $0) }
        return finished ? .finished(SessionStatus.final(reported)) : .running(reported)
    }
}

/// One line of a session's `events` file: `epoch<TAB>code<TAB>text`.
struct SessionEvent: Equatable {
    let date: Date
    /// Nil for a line written by a version that had no codes (`epoch<TAB>text`).
    let phase: SessionPhase?
    let text: String

    init?(line: String) {
        let fields = line.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
        guard fields.count >= 2, let epoch = Double(fields[0]), epoch.isFinite else { return nil }
        date = Date(timeIntervalSince1970: epoch)
        if fields.count == 3, let known = SessionPhase(rawValue: String(fields[1])) {
            phase = known
            text = String(fields[2])
        } else {
            phase = nil
            text = fields.dropFirst().joined(separator: " ")
        }
        if text.isEmpty { return nil }
    }

    /// Since when the tunnel has been confirmed without a break, read from the lines
    /// of an `events` file. For a session that was already connected when the app
    /// started; nil when the file does not say.
    ///
    /// A connected WireGuard tunnel writes a `connected` line whenever its handshake
    /// time changes, so the answer is the first line of the last run of them. The
    /// `checking` and `knocking` lines around that run can be notes of a repeated
    /// knock (see `note` in Resources/relay.sh), which are not states of the tunnel:
    /// only a state the tunnel itself reports ends the run.
    static func connectedSince(in lines: [String]) -> Date? {
        var since: Date?
        for line in lines.reversed() {
            guard let event = SessionEvent(line: line), let phase = event.phase else { continue }
            if phase == .connected {
                since = event.date
            } else if phase != .checking && phase != .knocking {
                break
            }
        }
        return since
    }
}

/// How the last session, or the last attempt to start one, went wrong. The model keeps
/// it until the next connect or until the user dismisses it.
struct SessionFailure: Equatable {
    /// What the user can do about it besides trying again.
    enum Remedy: Equatable {
        /// The VPN service is installed but macOS does not run it: Login Items in
        /// System Settings is where it is allowed.
        case loginItems
    }

    /// The profile the session belonged to, when it is known.
    let profile: UUID?
    let message: String
    let date: Date
    var remedy: Remedy? = nil
}

/// What the door in the menu bar and in the popover stands for. It derives from the
/// phase and from nothing else: no view compares the text of a status.
enum DoorState: Equatable {
    /// No session.
    case idle
    /// A session exists and is not confirmed, or no longer is: checking, knocking,
    /// starting, reconnecting, stalled, stopping.
    case inProgress
    /// The tunnel is confirmed.
    case connected

    init(active: UUID?, phase: SessionPhase) {
        if active == nil || phase.isFinal {
            self = .idle
        } else if phase == .connected {
            self = .connected
        } else {
            self = .inProgress
        }
    }
}

/// Which picture the status item shows (Sources/MenuBarArt.swift, described in AI.md).
enum MenuBarGlyph: Equatable {
    /// No session: the two arches of the tunnel.
    case idle
    /// A session that is not confirmed, or no longer is: the inner arch dashed, moving.
    case working
    /// The tunnel is confirmed: the inner arch filled with light, in the accent colour.
    case connected
    /// No session, and the last one ended with an error nobody dismissed yet: the
    /// arches with a badge.
    case failed
}

/// What the status item shows and says. It derives from the phase of the session and
/// from the last failure, never from the text of a status.
struct MenuBarState: Equatable {
    let glyph: MenuBarGlyph
    /// The tooltip and the accessibility label.
    let title: String

    /// `profile` is the name of the active profile, `failedProfile` the name of the
    /// profile the failure belongs to; either is nil when it is not in the list.
    init(active: UUID?, phase: SessionPhase, profile: String?, failure: SessionFailure?, failedProfile: String?) {
        let name = profile ?? "VPN"
        switch DoorState(active: active, phase: phase) {
        case .connected:
            glyph = .connected
            title = "VARCO \u{B7} " + name + " connected"
        case .inProgress:
            glyph = .working
            title = "VARCO \u{B7} " + name + " \u{B7} " + phase.label + "\u{2026}"
        case .idle:
            if let failure {
                glyph = .failed
                title = "VARCO \u{B7} " + (failedProfile ?? "VPN") + " failed: " + failure.message
            } else {
                glyph = .idle
                title = "VARCO \u{B7} No VPN connected"
            }
        }
    }
}

/// Whether a quit asks first. Only a quit the user asked for in person does, and only
/// while it would take a VPN down: a logout, a restart or a shutdown is never held up
/// by a question, and a session that is already ending needs none.
enum QuitConfirmation {
    static func needed(door: DoorState, phase: SessionPhase, inPerson: Bool) -> Bool {
        inPerson && door != .idle && phase != .stopping
    }
}
