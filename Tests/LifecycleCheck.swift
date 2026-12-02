import Foundation
import AppKit
import Darwin

// Checks for the parts of the session and knocking lifecycle that are plain Swift:
// the port check's arguments and the reading of its result, the identity of a session
// worker, the patience with a disconnect, the guard for the active profile, commands
// with a time limit, the schedule of the door monitors and the monitors themselves,
// and how a profile is shown (Sources/ProfileLook.swift).
// The monitors run the real /usr/bin/nc against this Mac only (127.0.0.1) and a
// stand-in for knock. The run prints each failure and exits 1.

@main enum LifecycleCheck {
    static var failures: [String] = []
    static var count = 0

    static func expect(_ label: String, _ condition: Bool) {
        count += 1
        if !condition { failures.append(label) }
    }

    static func main() async {
        let scratch = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("varco-lifecycle-" + UUID().uuidString)
        try? FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }

        portCheckIsRead()
        workerIdentity()
        disconnectPatience()
        activeProfileGuard()
        profileLook()
        popoverPages()
        commandsHaveATimeLimit(scratch)
        doorSchedule()
        doorMemory()
        doorSummary()
        await doorMonitors(scratch)

        for failure in failures { print("FAILED " + failure) }
        print("Lifecycle: \(count) checks, \(failures.count) failed.")
        try? FileManager.default.removeItem(at: scratch)
        exit(failures.isEmpty ? 0 : 1)
    }

    // MARK: The port check

    static func portCheckIsRead() {
        expect("probe: the arguments lost the connection timeout",
               PortProbe.arguments(host: "gw.example", port: 443) == ["-zv", "-G", "1", "-w", "1", "gw.example", "443"])
        expect("probe: nc is not the system one", PortProbe.executable == "/usr/bin/nc")
        // The messages are the ones /usr/bin/nc of macOS 15 prints.
        expect("probe: exit 0 is not open", PortProbe.outcome(exit: 0, output: "Connection to 127.0.0.1 port 22 [tcp/ssh] succeeded!\n") == .open)
        expect("probe: a timeout is not closed",
               PortProbe.outcome(exit: 1, output: "nc: connectx to 192.0.2.1 port 443 (tcp) failed: Operation timed out\n") == .closed)
        expect("probe: a refusal is not closed",
               PortProbe.outcome(exit: 1, output: "nc: connectx to 127.0.0.1 port 1 (tcp) failed: Connection refused\n") == .closed)
        expect("probe: an unknown name is not told apart",
               PortProbe.outcome(exit: 1, output: "nc: getaddrinfo: nodename nor servname provided, or not known\n") == .unresolved)
        expect("probe: a refused port number is not unusable", PortProbe.outcome(exit: 1, output: "nc: port range not valid\n") == .unusable)
        expect("probe: a check stopped at its limit is not closed", PortProbe.outcome(exit: PortProbe.stoppedAtLimit, output: "") == .closed)
        expect("probe: a missing nc is not unusable", PortProbe.outcome(exit: 127, output: "") == .unusable)
        expect("probe: exit 1 without a message is not closed", PortProbe.outcome(exit: 1, output: "") == .closed)
    }

    // MARK: The identity of a session worker

    static func workerIdentity() {
        let boot = SystemFacts.bootSession()
        expect("identity: the boot session is not a UUID", boot.flatMap { UUID(uuidString: $0) } != nil)
        let me = getpid()
        guard let mine = SessionIdentity.current(pid: me) else {
            expect("identity: this process has no identity", false)
            return
        }
        // A session directory older than this is from before the restart.
        let booted = SystemFacts.bootTime()
        expect("identity: the boot time is not a moment before this process started",
               booted.map { $0 < Date() && $0.timeIntervalSince1970 <= Double(mine.started.seconds) + 1 && $0.timeIntervalSince1970 > 1_000_000_000 } == true)
        expect("identity: this process does not count as running", mine.state() == .running)
        expect("identity: the start time is not stable", SystemFacts.processStart(me) == mine.started)
        expect("identity: the file does not read back", SessionIdentity(fileContent: mine.fileContent) == mine)
        expect("identity: the file is not one line of four fields",
               mine.fileContent == "\(mine.boot)\t\(me)\t\(mine.started.seconds)\t\(mine.started.microseconds)\n")
        for broken in ["", "\n", "boot\t12", "boot\tx\t1\t2", "\t12\t1\t2", "boot\t1\t1\t2", "boot\t12\t1\tx", "boot\t12\t1\t2\t3"] {
            expect("identity: \"\(broken)\" was read as an identity", SessionIdentity(fileContent: broken) == nil)
        }

        // The same process number after a restart: whatever runs under it, the worker is gone.
        let before = SessionIdentity(boot: "11111111-2222-3333-4444-555555555555", pid: me, started: mine.started)
        expect("identity: another boot is not noticed", before.state() == .gone(.restarted))
        // A boot that cannot be read is not taken for another one.
        expect("identity: an unreadable boot counts as a restart",
               before.state(boot: nil, startOf: { _ in mine.started }) == .running)
        // The number was reused within this boot.
        let earlier = ProcessStart(seconds: mine.started.seconds - 5, microseconds: mine.started.microseconds)
        let reused = SessionIdentity(boot: mine.boot, pid: me, started: earlier)
        expect("identity: a reused process number is not noticed", reused.state() == .gone(.replaced))
        // launchd belongs to root: kill(1, 0) fails with EPERM, which the old check took
        // for a live worker. The kernel still says when it started.
        expect("identity: a process of another user has no start time", SystemFacts.processStart(1) != nil)
        expect("identity: a root process with the worker's number counts as the worker",
               SessionIdentity(boot: mine.boot, pid: 1, started: mine.started).state() == .gone(.replaced))
        expect("identity: process 0 has a start time", SystemFacts.processStart(0) == nil && SystemFacts.processStart(-1) == nil)

        // A worker that exited.
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["30"]
        do { try child.run() } catch {
            expect("identity: could not start a process to observe", false)
            return
        }
        let worker = SessionIdentity.current(pid: child.processIdentifier)
        expect("identity: a started process has no identity", worker != nil)
        expect("identity: a started process does not count as running", worker?.state() == .running)
        child.terminate()
        child.waitUntilExit()
        expect("identity: an exited worker still counts as running", worker?.state() == .gone(.exited))
    }

    // MARK: Patience with a disconnect

    static func disconnectPatience() {
        expect("patience: the worker is signalled at once", StopPatience.step(waited: 0, signalled: false) == .wait)
        expect("patience: a usual disconnect is interrupted", StopPatience.step(waited: 6, signalled: false) == .wait)
        expect("patience: no signal after the first wait",
               StopPatience.step(waited: StopPatience.signalAfter, signalled: false) == .signal)
        expect("patience: the signal is sent twice", StopPatience.step(waited: StopPatience.signalAfter + 1, signalled: true) == .wait)
        expect("patience: the session is never given up",
               StopPatience.step(waited: StopPatience.abandonAfter, signalled: true) == .abandon)
        expect("patience: a session that could not be signalled is never given up",
               StopPatience.step(waited: StopPatience.abandonAfter + 60, signalled: false) == .abandon)
        // A burst of wakes and network changes must not repeat a knock nobody asked for.
        let lastKnock = Date(timeIntervalSince1970: 1_000)
        expect("doors: a first unasked knock is held back", DoorSchedule.mayKnockUnasked(last: nil, now: lastKnock))
        expect("doors: an unasked knock is repeated within the minute",
               !DoorSchedule.mayKnockUnasked(last: lastKnock, now: lastKnock.addingTimeInterval(4)))
        expect("doors: an unasked knock is never repeated",
               DoorSchedule.mayKnockUnasked(last: lastKnock, now: lastKnock.addingTimeInterval(DoorSchedule.knockSpacing)))
        expect("patience: the limits are out of order",
               StopPatience.signalAfter < StopPatience.abandonAfter && StopPatience.abandonAfter <= 40)
        // tunnel.sh gives a VPN client 20 s to exit (child_patience): the app waits longer.
        expect("patience: a slow but proper disconnect is interrupted", StopPatience.signalAfter > 20)
        // A logout or a shutdown waits for the answer: it must come within seconds.
        expect("patience: a quit waits too long", StopPatience.quitAfter > 0 && StopPatience.quitAfter <= 10)
    }

    // MARK: The active profile

    static func activeProfileGuard() {
        var saved = Profile(name: "Office", path: "/tmp/office.ovpn", kind: .openvpn)
        saved.knocking = true
        saved.host = "gw.example"
        saved.sequence = "1000, 2000:udp"
        saved.checkPort = 443
        var renamed = saved
        renamed.name = "Office (new)"
        expect("guard: a new name alone is refused", renamed.differsOnlyInAppearance(from: saved))
        expect("guard: an unchanged profile is refused", saved.differsOnlyInAppearance(from: saved))
        var restyled = renamed
        restyled.icon = "house.fill"
        restyled.tint = "orange"
        expect("guard: a new icon and colour are refused", restyled.differsOnlyInAppearance(from: saved))
        let changes: [(String, (inout Profile) -> Void)] = [
            ("path", { $0.path = "/tmp/other.ovpn" }),
            ("source path", { $0.sourcePath = "/tmp/source.ovpn" }),
            ("kind", { $0.kind = .wireguard }),
            ("login flag", { $0.usesKeychain = true }),
            ("knocking", { $0.knocking = false }),
            ("knock host", { $0.host = "other.example" }),
            ("sequence", { $0.sequence = "1000" }),
            ("interval", { $0.interval = 300 }),
            ("pause", { $0.pause = 900 }),
            ("check host", { $0.checkHost = "check.example" }),
            ("check port", { $0.checkPort = 8443 }),
        ]
        for (field, change) in changes {
            var edited = renamed
            change(&edited)
            expect("guard: a change of the \(field) passes as a new name", !edited.differsOnlyInAppearance(from: saved))
        }
        var other = renamed
        other.id = UUID()
        expect("guard: another profile passes as a renamed one", !other.differsOnlyInAppearance(from: saved))
    }

    // MARK: How a profile is shown

    static func profileLook() {
        for symbol in ProfileLook.icons + [ProfileLook.doorSymbol, "hand.raised.fill"] {
            expect("look: \(symbol) is not a symbol of this macOS", NSImage(systemSymbolName: symbol, accessibilityDescription: nil) != nil)
        }
        expect("look: an icon is listed twice", Set(ProfileLook.icons).count == ProfileLook.icons.count)
        expect("look: a colour is listed twice", Set(ProfileLook.tints).count == ProfileLook.tints.count)

        var door = Profile(name: "NAS", path: "", kind: .door)
        let vpn = Profile(name: "Office", path: "/tmp/office.conf", kind: .wireguard)
        expect("look: a door without an icon has none of the list", ProfileLook.icons.contains(ProfileLook.icon(door)))
        expect("look: a VPN without an icon has none of the list", ProfileLook.icons.contains(ProfileLook.icon(vpn)))
        let derived = ProfileLook.tint(door)
        expect("look: a derived colour is not in the list", ProfileLook.tints.contains(derived))
        expect("look: a derived colour changes", (0..<5).allSatisfy { _ in ProfileLook.tint(door) == derived })
        let spread = Set((0..<200).map { _ in ProfileLook.tint(Profile(name: "x", path: "", kind: .door)) })
        expect("look: derived colours are all alike", spread.count >= 5)
        door.icon = "house.fill"
        door.tint = "orange"
        expect("look: the chosen icon is not shown", ProfileLook.icon(door) == "house.fill")
        expect("look: the chosen colour is not shown", ProfileLook.tint(door) == "orange")
        door.icon = "trash"
        door.tint = "chartreuse"
        expect("look: an icon from outside the list is shown", ProfileLook.icon(door) == "server.rack")
        expect("look: a colour from outside the list is shown", ProfileLook.tint(door) == derived)

        // The choice is kept in the list file, and a list without it still loads.
        door.icon = "cloud.fill"
        door.tint = "teal"
        let stored = (try? JSONEncoder().encode(door)).flatMap { try? JSONDecoder().decode(Profile.self, from: $0) }
        expect("look: the icon and colour are not saved", stored?.icon == "cloud.fill" && stored?.tint == "teal")
        let old = try? JSONDecoder().decode(Profile.self, from: Data("{\"id\":\"\(UUID())\",\"kind\":\"door\"}".utf8))
        expect("look: a profile without icon and colour is refused", old != nil && old?.icon == nil && old?.tint == nil)

        // The knock button: red until the door is known to be open.
        expect("knock: a running check is not busy", ProfileLook.knock(watched: true, status: .checking, lastOpen: true) == .busy)
        expect("knock: a watched open door is not green", ProfileLook.knock(watched: true, status: .open, lastOpen: false) == .open)
        expect("knock: a watched closed door is green", ProfileLook.knock(watched: true, status: .closed, lastOpen: true) == .closed)
        expect("knock: an unknown door is green", ProfileLook.knock(watched: false, status: .inactive, lastOpen: nil) == .closed)
        expect("knock: a door opened by Open now is red", ProfileLook.knock(watched: false, status: .inactive, lastOpen: true) == .open)
        expect("knock: a door still closed after Open now is green", ProfileLook.knock(watched: false, status: .inactive, lastOpen: false) == .closed)
    }

    // MARK: The pages of the popover

    static func popoverPages() {
        expect("pages: an empty section has no page", Paging.pages(0) == 1)
        expect("pages: six profiles take more than one page", Paging.pages(6) == 1)
        expect("pages: seven profiles fit on one page", Paging.pages(7) == 2)
        expect("pages: twelve profiles take a third page", Paging.pages(12) == 2)
        expect("pages: thirteen profiles take two pages", Paging.pages(13) == 3)
        expect("pages: the first page is not the first six", Paging.range(0, count: 8) == 0..<6)
        expect("pages: the last page is not the rest", Paging.range(1, count: 8) == 6..<8)
        // A list that became shorter while its last page was shown.
        expect("pages: a page past the end is shown", Paging.range(5, count: 8) == 6..<8)
        expect("pages: a negative page is shown", Paging.range(-1, count: 8) == 0..<6)
        expect("pages: an empty list has rows", Paging.range(0, count: 0).isEmpty)
        expect("pages: the sixth profile is not on the first page", Paging.page(of: 5) == 0)
        expect("pages: the seventh profile is not on the second page", Paging.page(of: 6) == 1)

        // The WireGuard mark: one disc, and the dragon with its parts, inside the box.
        let points = (WireGuardShape.disc + WireGuardShape.dragon).flatMap { $0 }
        expect("mark: the WireGuard disc is not one outline", WireGuardShape.disc.count == 1)
        expect("mark: the WireGuard dragon lost a part", WireGuardShape.dragon.count >= 3)
        expect("mark: the WireGuard outlines are empty", WireGuardShape.disc.allSatisfy { $0.count > 20 }
                                                         && WireGuardShape.dragon.allSatisfy { $0.count >= 3 })
        expect("mark: the WireGuard mark leaves its box", points.allSatisfy { (0...100).contains($0.x) && (0...100).contains($0.y) })
    }

    // MARK: Commands

    static func write(_ script: String, to url: URL) {
        try? script.write(to: url, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    }

    static func commandsHaveATimeLimit(_ scratch: URL) {
        let echoed = try? command("/bin/echo", ["hello"])
        expect("command: the output or the status was lost", echoed?.code == 0 && echoed?.output == "hello\n")
        let failed = try? command("/bin/sh", ["-c", "echo partial; exit 3"])
        expect("command: a failing command was not reported with its status", failed?.code == 3 && failed?.output == "partial\n")
        // More than a pipe holds: the command must not wait for a reader.
        let large = try? command("/bin/dd", ["if=/dev/zero", "bs=1024", "count=300"], timeout: 20)
        expect("command: a large output was cut or held the command", large?.code == 0 && large?.output.utf8.count == 300 * 1024)

        var began = Date()
        var timedOut = false
        do { _ = try command("/bin/sleep", ["30"], timeout: 0.5) } catch is CommandTimeout { timedOut = true } catch {}
        expect("command: a command that hangs was not stopped", timedOut && Date().timeIntervalSince(began) < 5)
        expect("command: the timeout has no readable message",
               CommandTimeout(executable: "/opt/homebrew/bin/brew", seconds: 0.5).localizedDescription == "brew did not answer within 1 seconds.")

        // A process the command leaves behind keeps the pipe open: its end is not waited for.
        began = Date()
        let left = try? command("/bin/sh", ["-c", "/bin/sleep 20 & echo done"], timeout: 15)
        expect("command: a process left behind held the command", left?.output == "done\n" && Date().timeIntervalSince(began) < 8)

        var missing = false
        do { _ = try command(scratch.appendingPathComponent("no-such-program").path, []) } catch { missing = true }
        expect("command: a missing program did not throw", missing)

        // A Homebrew that hangs ends the scan with a reason, within the limit of the scan.
        let brew = scratch.appendingPathComponent("brew")
        write("#!/bin/sh\nexec /bin/sleep 60\n", to: brew)
        began = Date()
        var reason = ""
        do { _ = try Installation.scan(brew.path, limit: 1) } catch { reason = error.localizedDescription }
        expect("scan: a hanging brew was not given up (\(reason))",
               reason.hasPrefix("Homebrew did not answer within 1 seconds.") && Date().timeIntervalSince(began) < 6)
        // One that answers is read as before.
        let prefix = scratch.appendingPathComponent("prefix")
        try? FileManager.default.createDirectory(at: prefix.appendingPathComponent("bin"), withIntermediateDirectories: true)
        write("#!/bin/sh\n", to: prefix.appendingPathComponent("bin/knock"))
        let calls = scratch.appendingPathComponent("brew-calls")
        write("#!/bin/sh\necho \"$*\" >> '\(calls.path)'\ncase \"$*\" in\n  \"list --formula --versions\") echo 'knock 0.8'; echo 'wget 1.0';;\n  *) echo '\(prefix.path)';;\nesac\n", to: brew)
        let scanned = try? Installation.scan(brew.path)
        expect("scan: a working brew was not read",
               scanned?.versions == ["knock": "0.8"] && scanned?.binaries["knock"] == prefix.path + "/bin/knock" && scanned?.ready("knock") == true)
        // Every call of brew can take seconds: only what the scan uses is asked.
        let asked = ((try? String(contentsOf: calls, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
        expect("scan: brew was asked \(asked)", asked == ["list --formula --versions", "--prefix knock"])
    }

    // MARK: The schedule of the door monitors

    static func doorSchedule() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        expect("schedule: the next check is not one interval later",
               DoorSchedule.next(after: now, minutes: 5, requested: nil) == now.addingTimeInterval(300))
        expect("schedule: a check asked for during a round is lost",
               DoorSchedule.next(after: now, minutes: 5, requested: now.addingTimeInterval(4)) == now.addingTimeInterval(4))
        expect("schedule: a request from the past is not due now",
               DoorSchedule.next(after: now, minutes: 5, requested: now.addingTimeInterval(-30)) == now)
        expect("schedule: a later request postpones the regular check",
               DoorSchedule.next(after: now, minutes: 1, requested: now.addingTimeInterval(600)) == now.addingTimeInterval(60))
        expect("schedule: a deadline was pushed back",
               DoorSchedule.broughtForward(now.addingTimeInterval(2), to: now.addingTimeInterval(4)) == now.addingTimeInterval(2))
        expect("schedule: a deadline was not brought forward",
               DoorSchedule.broughtForward(now.addingTimeInterval(300), to: now.addingTimeInterval(4)) == now.addingTimeInterval(4))
        expect("schedule: no deadline did not become the wanted one", DoorSchedule.broughtForward(nil, to: now) == now)
        // The deadline is a time of day. After a night asleep it is long past, whatever a
        // sleeping task counted: the check is due at once.
        let deadline = now.addingTimeInterval(300)
        expect("schedule: a monitor sleeps through its deadline", DoorSchedule.pause(until: deadline, now: now) == DoorSchedule.slice)
        expect("schedule: the last sleep is not cut to the deadline", abs(DoorSchedule.pause(until: deadline, now: deadline.addingTimeInterval(-1)) - 1) < 0.001)
        expect("schedule: a passed deadline is not due", DoorSchedule.pause(until: deadline, now: deadline.addingTimeInterval(8 * 3600)) == 0)
        expect("schedule: the settle time or the slice is unreasonable",
               DoorSchedule.settle >= 1 && DoorSchedule.settle <= 15 && DoorSchedule.slice >= 1 && DoorSchedule.slice <= 30)
    }

    // MARK: What a door monitor tells the user

    static func doorMemory() {
        // A watched door that was open and is closed: told once, not at every check.
        var watched = DoorMemory()
        expect("memory: an open door is reported", watched.take(open: true, knocked: false, attended: false) == nil)
        expect("memory: a door that closed is not reported", watched.take(open: false, knocked: false, attended: false) == .closed)
        expect("memory: a door that stays closed is reported again", watched.take(open: false, knocked: false, attended: false) == nil)
        expect("memory: a door that opened again is reported", watched.take(open: true, knocked: false, attended: false) == nil)
        expect("memory: a door that closed a second time is not reported", watched.take(open: false, knocked: false, attended: false) == .closed)

        // A door that was never open is a state, not a change.
        var never = DoorMemory()
        expect("memory: a door found closed at the first check is reported", never.take(open: false, knocked: false, attended: false) == nil)
        expect("memory: a door that was never open is reported later", never.take(open: false, knocked: false, attended: false) == nil)

        // Automatic reopening that fails: told once, until the door was open again.
        var reopening = DoorMemory()
        expect("memory: a failed automatic reopening is not reported", reopening.take(open: false, knocked: true, attended: false) == .notOpened)
        expect("memory: a reopening that keeps failing is reported at every check", reopening.take(open: false, knocked: true, attended: false) == nil)
        expect("memory: a reopening that worked is reported", reopening.take(open: true, knocked: true, attended: false) == nil)
        expect("memory: a reopening that fails again later is not reported", reopening.take(open: false, knocked: true, attended: false) == .notOpened)
        // A door that closed and was reopened by itself needs no word.
        var healed = DoorMemory()
        _ = healed.take(open: true, knocked: false, attended: false)
        expect("memory: a door that was reopened is reported as closed", healed.take(open: true, knocked: true, attended: false) == nil)

        // "Open now": the user looks at the result, and is not told again afterwards.
        var asked = DoorMemory()
        _ = asked.take(open: true, knocked: false, attended: false)
        expect("memory: the result of Open now is also a notification", asked.take(open: false, knocked: true, attended: true) == nil)
        expect("memory: a door the user saw closed is reported at the next check", asked.take(open: false, knocked: true, attended: false) == nil)
    }

    static func doorSummary() {
        let now = Date(timeIntervalSince1970: 1_795_948_000)
        let checked = now.addingTimeInterval(-90)
        let time = checked.formatted(date: .omitted, time: .standard)
        let oneShot = door("once", port: 22, periodic: false)
        let watched = door("watched", port: 22, periodic: true)

        // A one-shot door: nothing until "Open now" ran, then its result with the time.
        expect("summary: a one-shot door that never ran says something else than off",
               DoorSummary.text(oneShot, status: .inactive, issue: nil, result: nil, now: now) == "Monitoring off")
        let opened = DoorResult(open: true, message: DoorResult.opened, date: checked)
        expect("summary: Open now leaves no result with its time",
               DoorSummary.text(oneShot, status: .inactive, issue: nil, result: opened, now: now) == "Opened by knocking \u{B7} " + time)
        let closed = DoorResult(open: false, message: DoorResult.stillClosed, date: checked)
        expect("summary: an Open now that failed still reads Monitoring off",
               DoorSummary.text(oneShot, status: .inactive, issue: "The door did not confirm open.", result: closed, now: now)
                   == "Still closed after knocking \u{B7} " + time)
        expect("summary: a running check is not shown", DoorSummary.text(oneShot, status: .checking, issue: nil, result: closed, now: now) == "Checking\u{2026}")
        // The time has seconds; a result of another day has its date too.
        expect("summary: the time of a result has no seconds", time.filter { $0 == ":" }.count == 2)
        let yesterday = DoorResult(open: true, message: DoorResult.foundOpen, date: now.addingTimeInterval(-36 * 3600))
        expect("summary: a result of another day has no date",
               yesterday.stamp(now: now) == yesterday.date.formatted(date: .abbreviated, time: .standard) && yesterday.stamp(now: now) != yesterday.date.formatted(date: .omitted, time: .standard))

        // A watched door: its state, and when it was last checked.
        let found = DoorResult(open: true, message: DoorResult.foundOpen, date: checked)
        expect("summary: a watched open door does not say when it was checked",
               DoorSummary.text(watched, status: .open, issue: nil, result: found, now: now) == "Open \u{B7} " + time)
        expect("summary: the problem of a watched door is not shown",
               DoorSummary.text(watched, status: .closed, issue: "Port knocking failed.", result: nil, now: now) == "Port knocking failed.")
        expect("summary: a stopped monitor reads like a one-shot door",
               DoorSummary.text(watched, status: .inactive, issue: nil, result: nil, now: now) == "Monitoring stopped")
    }

    // MARK: The door monitors

    /// A listening TCP socket on this Mac, and its port.
    static func listener() -> (descriptor: Int32, port: Int)? {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return nil }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_port = 0
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0, listen(descriptor, 16) == 0 else { return nil }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(descriptor, $0, &length) }
        }
        guard named == 0 else { return nil }
        return (descriptor, Int(UInt16(bigEndian: address.sin_port)))
    }

    static func door(_ name: String, port: Int, periodic: Bool, reopen: Bool = false) -> Profile {
        var profile = Profile(name: name, path: "", kind: .door)
        profile.knocking = true
        profile.host = "127.0.0.1"
        profile.sequence = "7000"
        profile.interval = 0
        profile.pause = 0
        profile.checkPort = port
        profile.periodicChecks = periodic
        profile.checkMinutes = 60
        profile.autoReopen = reopen
        return profile
    }

    @MainActor final class Journal {
        var lines: [String] = []
        func count(_ name: String, _ message: String) -> Int { lines.filter { $0 == name + ": " + message }.count }
    }

    @MainActor static func until(_ seconds: TimeInterval, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 30_000_000)
        }
        return condition()
    }

    @MainActor static func doorMonitors(_ scratch: URL) async {
        guard let open = listener(), let unused = listener() else {
            expect("doors: could not open a local port to check", false)
            return
        }
        // A port nobody listens on: the connection is refused at once.
        close(unused.descriptor)
        defer { close(open.descriptor) }

        // The stand-in for knock records when it starts and when it ends.
        let knocks = scratch.appendingPathComponent("knocks")
        let knock = scratch.appendingPathComponent("knock")
        write("#!/bin/sh\necho \"start $*\" >> '\(knocks.path)'\n/bin/sleep 0.4\necho end >> '\(knocks.path)'\n", to: knock)
        func knockLines() -> [String] {
            ((try? String(contentsOf: knocks, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
        }

        let monitor = DoorMonitor()
        let journal = Journal()
        monitor.record = { name, message in journal.lines.append(name + ": " + message) }
        monitor.knock = { knock.path }
        // What the user would be notified of.
        let told = Journal()
        monitor.notify = { profile, event, detail in told.lines.append("\(profile.name): \(event): \(detail)") }
        let closedMessage = "Protected port is closed or unreachable"

        // A watched door that is open.
        let front = door("front", port: open.port, periodic: true)
        monitor.start(front, ports: ["7000:tcp"], open: false)
        expect("doors: a started monitor is not checking", monitor.states[front.id] == .checking && monitor.isMonitoring(front.id))
        expect("doors: an open port was not found open", await until(5) { monitor.states[front.id] == .open })
        expect("doors: an open port was knocked", knockLines().isEmpty)
        expect("doors: the result of a check is not kept", monitor.results[front.id]?.open == true && monitor.results[front.id]?.message == DoorResult.foundOpen)

        // A watched door that is closed. Watching is not opening: without "Open now" and
        // without automatic reopening nothing is sent.
        let back = door("back", port: unused.port, periodic: true)
        monitor.start(back, ports: ["7000:tcp"], open: false)
        expect("doors: a closed port was not found closed", await until(5) { monitor.states[back.id] == .closed })
        try? await Task.sleep(nanoseconds: 300_000_000)
        expect("doors: a monitor that was not asked to open knocked", knockLines().isEmpty)
        expect("doors: a periodic monitor stopped after one round", monitor.isMonitoring(back.id) && monitor.isMonitoring(front.id))

        // The next check is an hour away. A wake or a network change brings it forward,
        // for every watched door, without a second run beside the first.
        expect("doors: a round ran before it was due", journal.count("back", closedMessage) == 1 && journal.count("front", "Protected port is open") == 1)
        monitor.recheckSoon(after: 0.2)
        monitor.recheckSoon(after: 0.3)
        expect("doors: the doors were not checked again after the request",
               await until(5) { journal.count("back", closedMessage) == 2 && journal.count("front", "Protected port is open") == 2 })
        try? await Task.sleep(nanoseconds: 600_000_000)
        expect("doors: two requests in a burst caused more than one check", journal.count("back", closedMessage) == 2)
        expect("doors: a recheck knocked for a profile that does not reopen", knockLines().isEmpty)

        // "Open now" for a door that is already watched: its own task knocks, once, and
        // asking twice does not start a second run beside the first.
        monitor.start(back, ports: ["7000:tcp"], open: true)
        expect("doors: Open now gives no sign that it started", monitor.states[back.id] == .checking)
        expect("doors: Open now did not knock", await until(5) { knockLines().first == "start -d 0 127.0.0.1 7000:tcp" })
        monitor.start(back, ports: ["7000:tcp"], open: true)
        expect("doors: the knock was not verified", await until(5) { journal.count("back", "Port still closed after knocking") == 2 })
        expect("doors: two knocks ran at the same time, or one was cut short", knockLines() == ["start -d 0 127.0.0.1 7000:tcp", "end", "start -d 0 127.0.0.1 7000:tcp", "end"])
        expect("doors: the door is not shown as closed after a knock that opened nothing", monitor.states[back.id] == .closed)
        // The user asked and looks at the answer, and the door was never open: no notification.
        expect("doors: a door that was closed all along, or the result of Open now, is a notification", told.lines.isEmpty)

        // A profile that reopens by itself knocks without being asked.
        try? FileManager.default.removeItem(at: knocks)
        let side = door("side", port: unused.port, periodic: true, reopen: true)
        monitor.start(side, ports: ["7000:tcp"], open: false)
        expect("doors: a profile that reopens by itself did not knock", await until(5) { knockLines() == ["start -d 0 127.0.0.1 7000:tcp", "end"] })
        // Nobody is looking at a door that reopens by itself: its failure is told.
        expect("doors: a failed automatic reopening is not notified",
               await until(5) { told.lines == ["side: notOpened: Still closed after knocking"] })

        // Without periodic checks "Open now" is one round.
        let once = door("once", port: unused.port, periodic: false)
        monitor.start(once, ports: ["7000:tcp"], open: true)
        expect("doors: a one-shot door did not finish", await until(5) { !monitor.isMonitoring(once.id) })
        expect("doors: a one-shot door did not knock", journal.count("once", "Sending knock sequence") == 1)
        expect("doors: a one-shot door that stayed closed says nothing", monitor.issues[once.id] == "The door did not confirm open.")
        // The monitor is gone, its result is not: "Open now" leaves an answer behind.
        expect("doors: a one-shot door leaves no result",
               monitor.states[once.id] == nil && monitor.results[once.id]?.open == false && monitor.results[once.id]?.message == DoorResult.stillClosed)
        expect("doors: the result of a one-shot door has no time", abs(monitor.results[once.id]?.date.timeIntervalSinceNow ?? -100) < 5)
        expect("doors: the summary of a one-shot door still reads Monitoring off",
               DoorSummary.text(once, status: .inactive, issue: monitor.issues[once.id], result: monitor.results[once.id]).hasPrefix("Still closed after knocking \u{B7} "))
        // The same opening started by VARCO itself ("Open when VARCO starts") is told.
        let late = door("late", port: unused.port, periodic: false)
        monitor.start(late, ports: ["7000:tcp"], open: true, attended: false)
        expect("doors: a door VARCO could not open by itself is not notified",
               await until(5) { told.lines.last == "late: notOpened: Still closed after knocking" })
        expect("doors: Open now was notified", !told.lines.contains { $0.hasPrefix("once") } && told.lines.count == 2)

        // Without knock the reason is shown, and the monitor goes on.
        monitor.knock = { "" }
        monitor.start(back, ports: ["7000:tcp"], open: true)
        expect("doors: a missing knock is not reported",
               await until(5) { monitor.issues[back.id] == "Port is closed. Install knock, then click Check again in Engines and knock." })
        expect("doors: a missing knock ended the monitor", monitor.isMonitoring(back.id))

        // Stopping.
        monitor.stop(back.id)
        expect("doors: a stopped monitor is still listed", !monitor.isMonitoring(back.id) && monitor.states[back.id] == nil && monitor.issues[back.id] == nil)
        expect("doors: a stopped monitor keeps its last result", monitor.results[back.id] == nil)
        let rounds = journal.lines.count
        monitor.recheckSoon(after: 0.1)
        expect("doors: the other monitors did not go on", await until(5) { journal.count("front", "Protected port is open") == 3 })
        try? await Task.sleep(nanoseconds: 400_000_000)
        expect("doors: a stopped monitor checked again", journal.lines.count > rounds && journal.count("back", closedMessage) == 5)

        // A watched door that closes: the user is told once, with what was found.
        if let third = listener() {
            let porch = door("porch", port: third.port, periodic: true)
            monitor.start(porch, ports: ["7000:tcp"], open: false)
            expect("doors: the porch was not found open", await until(5) { monitor.states[porch.id] == .open })
            let before = told.lines.count
            close(third.descriptor)
            monitor.recheckSoon(after: 0.1)
            expect("doors: a door that closed is not notified",
                   await until(5) { told.lines.last == "porch: closed: Closed or unreachable" })
            monitor.recheckSoon(after: 0.1)
            expect("doors: the porch was not checked again", await until(5) { journal.count("porch", closedMessage) == 2 })
            expect("doors: a door that stays closed is notified at every check, or another door was",
                   told.lines.count == before + 1)
        } else {
            expect("doors: could not open a third local port", false)
        }

        // A door that cannot be started at all shows why where its result would be.
        let broken = door("broken", port: unused.port, periodic: false)
        monitor.report("Enter a valid hostname or IP address.", for: broken.id)
        expect("doors: a door that could not start shows nothing",
               monitor.issues[broken.id] == "Enter a valid hostname or IP address." && monitor.results[broken.id]?.open == false
                   && !monitor.isMonitoring(broken.id))

        monitor.stopAll()
        expect("doors: stopAll left a monitor", !monitor.isMonitoring(front.id) && !monitor.isMonitoring(side.id))
    }
}
