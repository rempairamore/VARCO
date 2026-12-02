import AppKit
import Combine
import Network

enum DoorAccess: String {
    case inactive = "Inactive", checking = "Checking…", open = "Open", closed = "Closed or unreachable"
}

/// How the last round of a door ended. It stays when a one-shot monitor has finished,
/// so that "Open now" leaves an answer behind.
struct DoorResult: Equatable {
    let open: Bool
    /// What happened, in a few words.
    let message: String
    let date: Date

    static let foundOpen = "Open"
    static let opened = "Opened by knocking"
    static let stillClosed = "Still closed after knocking"

    /// When the round ended: the time alone for today, with the date otherwise.
    func stamp(now: Date = Date(), calendar: Calendar = .current) -> String {
        let today = calendar.isDate(date, inSameDayAs: now)
        return date.formatted(date: today ? .omitted : .abbreviated, time: .standard)
    }
}

/// What VARCO says about a door next to its lamp: in the profile pane, in the popover
/// row and in the tooltip of the lamp.
enum DoorSummary {
    static let off = "Monitoring off"
    static let stopped = "Monitoring stopped"

    /// `status` is the state of the monitor (`inactive` without one), `issue` what the
    /// monitor reports as wrong, `result` how the last round ended.
    static func text(_ profile: Profile, status: DoorAccess, issue: String?, result: DoorResult?,
                     now: Date = Date(), calendar: Calendar = .current) -> String {
        if status == .checking { return status.rawValue }
        let time = result.map { " \u{B7} " + $0.stamp(now: now, calendar: calendar) } ?? ""
        if profile.checksEnabled && status != .inactive {
            // A watched door: its state, and when it was last checked.
            return (issue ?? status.rawValue) + time
        }
        // Nobody watches this door. What the last "Open now" came to stays readable.
        if let result { return result.message + time }
        return profile.checksEnabled ? stopped : off
    }
}

/// What the user is told about a door that nobody is looking at.
enum DoorEvent: Equatable {
    /// A door that was open is closed.
    case closed
    /// VARCO was to open the door by itself, and it is still closed.
    case notOpened
}

/// What a monitor remembers of a door between two rounds, to tell a change from a
/// state: a door that stays closed is reported once, not at every check.
struct DoorMemory: Equatable {
    /// The answer of the last round. Nil before the first.
    var open: Bool?
    /// The user knows that the door is closed: they were told, or they asked for the
    /// round themselves and saw its result.
    var known = false

    /// Takes the result of a round and returns what to tell the user, if anything.
    /// `knocked`: the round tried to open the door. `attended`: the user asked for
    /// this round in person ("Open now").
    mutating func take(open now: Bool, knocked: Bool, attended: Bool) -> DoorEvent? {
        let before = open
        open = now
        if now {
            known = false
            return nil
        }
        if attended || known {
            known = true
            return nil
        }
        if knocked {
            known = true
            return .notOpened
        }
        if before == true {
            known = true
            return .closed
        }
        // Closed from the first check, and nothing was to open it: a state, not a change.
        return nil
    }
}

/// When a watched door is checked next. A check is due at a point in time, not after
/// a length of sleep: a sleeping task does not count the time the Mac is asleep, so a
/// monitor that slept for its whole interval would check hours late after a night.
enum DoorSchedule {
    /// How long after a wake or a network change the doors are checked again: such
    /// changes come in bursts, and the network needs a moment to work.
    static let settle: TimeInterval = 4
    /// The longest a monitor sleeps before it looks at the clock again. A request for
    /// an earlier check ends the sleep at once; this is for a clock that moved.
    static let slice: TimeInterval = 5

    /// The shortest time between two knocks nobody asked for. A burst of wakes and
    /// network changes brings checks forward; it must not repeat the sequence each time.
    static let knockSpacing: TimeInterval = 60

    /// Whether a door that reopens by itself may be knocked now, given its last knock.
    static func mayKnockUnasked(last: Date?, now: Date) -> Bool {
        guard let last else { return true }
        return now.timeIntervalSince(last) >= knockSpacing
    }

    /// When the next check is due after one that ended at `finished`: the regular
    /// interval, or sooner when a check was asked for while that one ran.
    static func next(after finished: Date, minutes: Int, requested: Date?) -> Date {
        let regular = finished.addingTimeInterval(TimeInterval(minutes) * 60)
        guard let requested else { return regular }
        return min(regular, max(requested, finished))
    }

    /// A deadline brought forward to `wanted`, never pushed back.
    static func broughtForward(_ current: Date?, to wanted: Date) -> Date {
        guard let current else { return wanted }
        return min(current, wanted)
    }

    /// How long to sleep before looking again, or zero when the check is due.
    static func pause(until deadline: Date, now: Date) -> TimeInterval {
        max(0, min(slice, deadline.timeIntervalSince(now)))
    }
}

// The VPN supervisor and its green menu icon are independent of these monitors.
@MainActor
final class DoorMonitor: ObservableObject {
    @Published private(set) var states: [UUID: DoorAccess] = [:]
    @Published private(set) var issues: [UUID: String] = [:]
    /// How the last round of each door ended, also for a door that is not watched.
    @Published private(set) var results: [UUID: DoorResult] = [:]

    /// One watched door. Its task is the only thing that checks or knocks for it, one
    /// round after the other, so two runs for the same profile never overlap.
    private struct Watch {
        let token: UUID
        let profile: Profile
        let ports: [String]
        let task: Task<Void, Never>
        /// When the next round is due. Nil while a round runs, unless one more was
        /// asked for meanwhile.
        var deadline: Date?
        /// The next round may knock even for a profile that does not reopen by itself.
        var open: Bool
        /// The user asked for that round in person and looks at its result.
        var attended: Bool
        /// The sleep between two rounds. Cancelling it makes the task look at the
        /// deadline again.
        var nap: Task<Void, Never>?
        /// When this door was last knocked, for the spacing of unasked knocks.
        var knockedAt: Date?
    }
    private var watches: [UUID: Watch] = [:]
    private var children: [UUID: Process] = [:]
    private var memory: [UUID: DoorMemory] = [:]
    private var wake: NSObjectProtocol?
    private let network = NWPathMonitor()
    private var networkKnown = false

    var record: ((String, String) -> Void)?
    /// Called for a change the user should hear of while not looking: see `DoorMemory`.
    /// The last argument says what was found.
    var notify: ((Profile, DoorEvent, String) -> Void)?
    /// Where knock is, asked when a round needs it: a monitor outlives dependency scans.
    var knock: () -> String = { "" }

    init() {
        // After a wake or on another network the last answer says nothing.
        wake = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.recheckSoon() }
        }
        network.pathUpdateHandler = { [weak self] _ in
            Task { @MainActor in self?.networkChanged() }
        }
        network.start(queue: DispatchQueue(label: "local.varcovpn.client.network"))
    }

    func isMonitoring(_ id: UUID) -> Bool { watches[id] != nil }

    /// How the knock button and the sidebar show a door (`ProfileLook.knock`).
    func look(_ p: Profile) -> ProfileLook.Knock {
        let status = states[p.id] ?? .inactive
        return ProfileLook.knock(watched: p.checksEnabled && status != .inactive, status: status, lastOpen: results[p.id]?.open)
    }

    private func networkChanged() {
        // The monitor reports the current path once when it starts.
        guard networkKnown else {
            networkKnown = true
            return
        }
        recheckSoon()
    }

    /// Brings the next check of every watched door forward to `delay` seconds from now.
    func recheckSoon(after delay: TimeInterval = DoorSchedule.settle) {
        let wanted = Date().addingTimeInterval(delay)
        for id in Array(watches.keys) {
            let current = watches[id]?.deadline
            watches[id]?.deadline = DoorSchedule.broughtForward(current, to: wanted)
            watches[id]?.nap?.cancel()
        }
    }

    /// Runs a program for a door. With a limit it is stopped when it takes longer; with
    /// `capture` what it printed is returned.
    private func run(_ path: String, _ args: [String], id: UUID, limit: TimeInterval? = nil,
                     capture: Bool = false) async throws -> (code: Int32, output: String) {
        try Task.checkCancellation()
        let child = Process()
        let pipe = capture ? Pipe() : nil
        child.executableURL = URL(fileURLWithPath: path)
        child.arguments = args
        child.standardInput = FileHandle.nullDevice
        child.standardOutput = pipe ?? FileHandle.nullDevice
        child.standardError = pipe ?? FileHandle.nullDevice
        children[id] = child
        defer { if children[id] === child { children[id] = nil } }
        let result: (code: Int32, output: String) = try await withCheckedThrowingContinuation { continuation in
            child.terminationHandler = { ended in
                // The few lines of nc fit in the pipe, so they are all there by now.
                let printed = pipe.map { String(decoding: $0.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self) } ?? ""
                let code = ended.terminationReason == .exit ? ended.terminationStatus : 128 + ended.terminationStatus
                continuation.resume(returning: (code, printed))
            }
            do { try child.run() } catch {
                child.terminationHandler = nil
                continuation.resume(throwing: error)
                return
            }
            if let limit {
                DispatchQueue.global().asyncAfter(deadline: .now() + limit) {
                    if child.isRunning { child.terminate() }
                }
            }
        }
        try Task.checkCancellation()
        return result
    }

    private func probe(_ p: Profile) async throws -> PortProbe.Outcome {
        let arguments = PortProbe.arguments(host: p.targetHost, port: p.checkPort ?? 0)
        let result = try await run(PortProbe.executable, arguments, id: p.id, limit: PortProbe.limit, capture: true)
        let outcome = PortProbe.outcome(exit: result.code, output: result.output)
        guard outcome != .unusable else { throw Problem("Invalid port check configuration.") }
        return outcome
    }

    /// Watches a door: one check now and, for a profile with periodic checks, one at
    /// every interval. With `open` the first check knocks when it finds the port
    /// closed; otherwise only a profile that reopens by itself knocks. `attended` says
    /// that the user asked for the opening in person: an opening VARCO starts by
    /// itself reports its failure with a notification.
    func start(_ p: Profile, ports: [String], open: Bool, attended: Bool = true) {
        if let watch = watches[p.id], watch.profile == p, watch.ports == ports {
            // Already watched: ask its own task for a round now, not a second run beside it.
            watches[p.id]?.open = watch.open || open
            if open { watches[p.id]?.attended = attended }
            watches[p.id]?.deadline = Date()
            watches[p.id]?.nap?.cancel()
            states[p.id] = .checking
            return
        }
        stop(p.id)
        states[p.id] = .checking
        let token = UUID()
        let task = Task { [weak self] in
            guard let self else { return }
            await self.watch(p, ports: ports, token: token)
        }
        watches[p.id] = Watch(token: token, profile: p, ports: ports, task: task, deadline: nil, open: open, attended: attended)
    }

    private func owns(_ token: UUID, _ id: UUID) -> Bool {
        !Task.isCancelled && watches[id]?.token == token
    }

    private func watch(_ p: Profile, ports: [String], token: UUID) async {
        while owns(token, p.id) {
            let asked = watches[p.id]?.open ?? false
            let attended = asked && watches[p.id]?.attended == true
            watches[p.id]?.open = false
            watches[p.id]?.deadline = nil
            let unasked = p.autoReopen == true
                && DoorSchedule.mayKnockUnasked(last: watches[p.id]?.knockedAt, now: Date())
            let unresolved = await round(p, ports: ports, mayKnock: asked || unasked, attended: attended)
            guard owns(token, p.id) else { return }
            // A name that cannot be found is no answer (at login the network may not be
            // up yet): an opening that was asked for waits for the next round, which a
            // network change brings forward.
            if unresolved && asked && p.checksEnabled { watches[p.id]?.open = true }
            if !p.checksEnabled {
                // One-shot, unless it was asked again while this round ran.
                if watches[p.id]?.open == true { continue }
                watches[p.id] = nil
                states[p.id] = nil
                return
            }
            let next = DoorSchedule.next(after: Date(), minutes: p.checkMinutes ?? 5, requested: watches[p.id]?.deadline)
            watches[p.id]?.deadline = next
            while owns(token, p.id), let deadline = watches[p.id]?.deadline {
                let pause = DoorSchedule.pause(until: deadline, now: Date())
                if pause <= 0 { break }
                let nap = Task { _ = try? await Task.sleep(nanoseconds: UInt64(pause * 1_000_000_000)) }
                watches[p.id]?.nap = nap
                await nap.value
                if owns(token, p.id) { watches[p.id]?.nap = nil }
            }
        }
    }

    /// One check of the port and, when it is closed and `mayKnock`, one knock with its
    /// verification. True when the host name could not be found, so nothing was tried.
    private func round(_ p: Profile, ports: [String], mayKnock: Bool, attended: Bool) async -> Bool {
        var knocked = false
        do {
            let found = try await probe(p)
            if found == .unresolved {
                // Without a network every name is unknown, and a knock could not leave.
                let message = "Cannot find \(p.targetHost). Check the name and the network."
                record?(p.name, message)
                states[p.id] = .closed
                issues[p.id] = message
                conclude(p, open: false, knocked: false, attended: attended, message: message)
                return true
            }
            let open = found == .open
            record?(p.name, open ? "Protected port is open" : "Protected port is closed or unreachable")
            states[p.id] = open ? .open : .closed
            issues[p.id] = nil
            guard !open && mayKnock else {
                conclude(p, open: open, knocked: false, attended: attended,
                         message: open ? DoorResult.foundOpen : DoorAccess.closed.rawValue)
                return false
            }
            knocked = true
            watches[p.id]?.knockedAt = Date()
            let knock = self.knock()
            guard !knock.isEmpty else { throw Problem("Port is closed. Install knock, then click Check again in Engines and knock.") }
            record?(p.name, "Sending knock sequence")
            let result = try await run(knock, ["-d", String(p.interval), p.host] + ports, id: p.id)
            guard result.code == 0 else { throw Problem("Port knocking failed.") }
            try await Task.sleep(nanoseconds: UInt64(p.pause) * 1_000_000)
            let verified = try await probe(p) == .open
            record?(p.name, verified ? "Port opened after knocking" : "Port still closed after knocking")
            states[p.id] = verified ? .open : .closed
            if !verified && !p.checksEnabled { issues[p.id] = "The door did not confirm open." }
            conclude(p, open: verified, knocked: true, attended: attended,
                     message: verified ? DoorResult.opened : DoorResult.stillClosed)
        } catch {
            if Task.isCancelled { return false }
            states[p.id] = .closed
            record?(p.name, error.localizedDescription)
            issues[p.id] = error.localizedDescription
            conclude(p, open: false, knocked: knocked, attended: attended, message: error.localizedDescription)
        }
        return false
    }

    /// Keeps the result of a round and tells the user about a change (`DoorMemory`).
    private func conclude(_ p: Profile, open: Bool, knocked: Bool, attended: Bool, message: String) {
        results[p.id] = DoorResult(open: open, message: message, date: Date())
        var remembered = memory[p.id] ?? DoorMemory()
        let event = remembered.take(open: open, knocked: knocked, attended: attended)
        memory[p.id] = remembered
        if let event { notify?(p, event, message) }
    }

    /// Shows why a door could not be started at all, where its result would be.
    func report(_ problem: String, for id: UUID) {
        issues[id] = problem
        results[id] = DoorResult(open: false, message: problem, date: Date())
    }

    func stop(_ id: UUID) {
        if let watch = watches.removeValue(forKey: id) {
            watch.task.cancel()
            watch.nap?.cancel()
        }
        if let child = children.removeValue(forKey: id), child.isRunning { child.terminate() }
        states[id] = nil
        issues[id] = nil
        results[id] = nil
        memory[id] = nil
    }

    func stopAll() {
        for id in Array(watches.keys) { stop(id) }
    }
}
