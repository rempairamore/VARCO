import Foundation

// Checks for what the interface shows, where that is plain Swift: the content of the
// Logs pane (Sources/LogBook.swift), the fields of the profile editor and what is
// wrong with them (Sources/ProfileForm.swift, against Profile.ports in Core.swift), the
// engines of the installed runtime compared with Homebrew (Sources/RuntimeManifest.swift,
// against the manifest Service/package-runtime.py writes) and when the user is notified
// (Sources/UserNotice.swift), and what the answer of the VPN service to the app's
// question means (Sources/ServiceRegistration.swift, against Service/Protocol.swift and
// Build.command). No view is created and nothing of the app is started.
// The run prints each failure and exits 1.

@main enum InterfaceCheck {
    static var failures: [String] = []
    static var count = 0

    static func expect(_ label: String, _ condition: Bool) {
        count += 1
        if !condition { failures.append(label) }
    }

    static func main() {
        let scratch = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("varco-interface-" + UUID().uuidString)
        try? FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)

        logCollapsesRepeatedLines()
        logKeepsTheOrderOfTime()
        logIsSearchedAndWritten()
        serviceLogIsRead(scratch)
        editorShowsEveryProblem()
        editorAgreesWithTheProfileRules()
        editorCleansWhatItSaves()
        runtimeIsRead(scratch)
        enginesAreComparedWithHomebrew()
        serviceIsAskedItself()
        sessionEndIsNotified()

        try? FileManager.default.removeItem(at: scratch)
        for failure in failures { print("FAILED " + failure) }
        print("Interface: \(count) checks, \(failures.count) failed.")
        exit(failures.isEmpty ? 0 : 1)
    }

    /// 2026-11-29 10:26:40 UTC.
    static let start = Date(timeIntervalSince1970: 1_795_948_000)
    static func at(_ seconds: TimeInterval) -> Date { start.addingTimeInterval(seconds) }
    static let utc = TimeZone(identifier: "UTC")!

    // MARK: The log

    static func logCollapsesRepeatedLines() {
        var book = LogBook()
        // A door that is checked again and again gives one entry, not one per check.
        for minute in 0..<4 {
            book.record(profile: "Door", message: "Protected port is open", category: LogBook.door, at: at(Double(minute) * 300))
        }
        expect("log: a repeated line was added again", book.entries.count == 1)
        expect("log: a repeated line is not counted", book.entries.first?.count == 4)
        expect("log: a repeated line lost its first or its latest time",
               book.entries.first?.date == at(0) && book.entries.first?.latest == at(900))
        // Lines of another profile in between do not break the run.
        book.record(profile: "Office", message: "Connection requested", at: at(950))
        book.record(profile: "Door", message: "Protected port is open", category: LogBook.door, at: at(1200))
        expect("log: another profile's line broke the run", book.entries.count == 2 && book.entries.last?.count == 5)
        expect("log: the repeated line did not move to its latest time", book.entries.map { $0.profile } == ["Office", "Door"])
        // A change is a new entry, and so is the old state when it comes back.
        book.record(profile: "Door", message: "Protected port is closed or unreachable", category: LogBook.door, at: at(1500))
        book.record(profile: "Door", message: "Protected port is open", category: LogBook.door, at: at(1800))
        expect("log: a change of state was collapsed", book.entries.count == 4 && book.entries.last?.count == 1)
        // The same words from another source are not the same line.
        book.record(profile: "Door", message: "Protected port is open", at: at(1810))
        expect("log: lines of two categories were collapsed", book.entries.count == 5)

        // A connected WireGuard tunnel reports its handshake time again and again: one
        // entry that shows the latest.
        var tunnel = LogBook()
        tunnel.record(profile: "WG", message: "Starting WireGuard\u{2026}", category: "connecting", at: at(0))
        tunnel.record(profile: "WG", message: "Tunnel up \u{B7} Latest handshake 29/11 10:00:02", category: "connected", at: at(2))
        tunnel.record(profile: "WG", message: "Tunnel up \u{B7} Latest handshake 29/11 10:02:05", category: "connected", at: at(125))
        tunnel.record(profile: "WG", message: "Tunnel up \u{B7} Latest handshake 29/11 10:04:09", category: "connected", at: at(249))
        expect("log: every handshake of a connected tunnel is an entry", tunnel.entries.count == 2)
        expect("log: the connected entry does not show the latest handshake",
               tunnel.entries.last?.message == "Tunnel up \u{B7} Latest handshake 29/11 10:04:09" && tunnel.entries.last?.count == 3)
        // The stages of a connect have the same category and are not one line.
        var stages = LogBook()
        stages.record(profile: "VPN", message: "Looking up the VPN server\u{2026}", category: "connecting", at: at(0))
        stages.record(profile: "VPN", message: "Signing in to the VPN\u{2026}", category: "connecting", at: at(1))
        expect("log: two stages of a connect were collapsed", stages.entries.count == 2)

        // The log keeps the latest entries only.
        var long = LogBook()
        for index in 0..<(LogBook.capacity + 25) {
            long.record(profile: "P", message: "line \(index)", at: at(Double(index)))
        }
        expect("log: the log grows without limit", long.entries.count == LogBook.capacity)
        expect("log: the oldest entries were not the ones dropped",
               long.entries.first?.message == "line 25" && long.entries.last?.message == "line \(LogBook.capacity + 24)")
        long.clear()
        expect("log: clear left entries", long.entries.isEmpty)
    }

    static func logKeepsTheOrderOfTime() {
        // Session events are read up to a second after they were written, and the lines
        // of the service log only when a session has ended: both arrive late.
        var book = LogBook()
        book.record(profile: "VPN", message: "Connection requested", at: at(0.4))
        book.record(profile: "Door", message: "Protected port is open", category: LogBook.door, at: at(5.2))
        book.record(profile: "VPN", message: "Starting OpenVPN\u{2026}", category: "connecting", at: at(3))
        book.record(profile: "VPN", message: "OpenVPN: TLS error", category: LogBook.service, at: at(4))
        expect("log: a late line was not put where its time belongs",
               book.entries.map { $0.message } == ["Connection requested", "Starting OpenVPN\u{2026}", "OpenVPN: TLS error", "Protected port is open"])
        expect("log: the window does not show the newest entry first",
               book.shown(matching: "").map { $0.message }.first == "Protected port is open")
        // A late line never counts as a repeat of something said after it.
        var late = LogBook()
        late.record(profile: "VPN", message: "Reconnecting\u{2026}", category: "reconnecting", at: at(10))
        late.record(profile: "VPN", message: "Reconnecting\u{2026}", category: "reconnecting", at: at(8))
        expect("log: an older line was counted into a newer one", late.entries.count == 2)
    }

    static func logIsSearchedAndWritten() {
        var book = LogBook()
        book.record(profile: "Office VPN", message: "Starting OpenVPN\u{2026}", category: "connecting", at: at(0))
        book.record(profile: "Office VPN", message: "OpenVPN: the server rejected the certificate", category: LogBook.service, at: at(1))
        book.record(profile: "Garden door", message: "Protected port is open", category: LogBook.door, at: at(2))
        book.record(profile: "Garden door", message: "Protected port is open", category: LogBook.door, at: at(62))
        expect("search: an empty search hides entries", book.shown(matching: "  ").count == 3)
        expect("search: the message is not searched, or the case matters", book.shown(matching: "CERTIFICATE").count == 1)
        expect("search: the profile is not searched", book.shown(matching: "garden").count == 1)
        expect("search: the category is not searched", book.shown(matching: "vpn service").map { $0.category } == [LogBook.service])
        expect("search: something that occurs nowhere was found", book.shown(matching: "wireguard").isEmpty)

        // What Copy and Export write: one line per entry with date, seconds, profile,
        // category and message.
        let lines = LogBook.text(book.entries, timeZone: utc).components(separatedBy: "\n")
        expect("text: not one line per entry", lines.count == 4 && lines.last == "")
        expect("text: a line has no date with seconds, profile, category and message",
               lines[0] == "2026-11-29 10:26:40\tOffice VPN\tconnecting\tStarting OpenVPN\u{2026}")
        expect("text: a repeated line does not say how often and since when",
               lines[2] == "2026-11-29 10:27:42\tGarden door\tdoor\tProtected port is open (2 times since 2026-11-29 10:26:42)")
        var odd = LogBook()
        odd.record(profile: "P", message: "two\nlines", at: at(0))
        expect("text: a line break inside a message breaks the line", LogBook.text(odd.entries, timeZone: utc) == "2026-11-29 10:26:40\tP\t\ttwo lines\n")
    }

    static func serviceLogIsRead(_ scratch: URL) {
        let line = ServiceLogLine(line: "2026-11-29 10:26:42 tunnel[4711]: OpenVPN: TLS error", timeZone: utc)
        expect("service log: a line of tunnel.sh was not read",
               line?.date == at(2) && line?.source == "tunnel" && line?.message == "OpenVPN: TLS error")
        let service = ServiceLogLine(line: "2026-11-29 10:26:40 service[311]: session 1a2b3c4d: start requested by uid 501 (openvpn, configuration 0123456789ab)", timeZone: utc)
        expect("service log: a line of the service was not read",
               service?.source == "service" && service?.message.hasPrefix("session 1a2b3c4d: start requested") == true)
        for bad in ["", "no time here", "2026-11-29 10:26:42 other[1]: text", "2026-11-29 10:26:42 tunnel[1]: ", "2026-13-45 10:26:42 tunnel[1]: text", "2026-11-29 10:26:42 tunnel: text"] {
            expect("service log: \"\(bad)\" was read as a line", ServiceLogLine(line: bad, timeZone: utc) == nil)
        }
        let text = """
        2026-11-29 10:20:00 service[311]: session aaaaaaaa: supervisor exited with status 0
        2026-11-29 10:26:40 service[311]: session bbbbbbbb: start requested by uid 501 (openvpn, configuration 0123456789ab)
        garbage in between
        2026-11-29 10:26:42 tunnel[4711]: OpenVPN: TLS error
        2026-11-29 10:26:43 service[311]: session bbbbbbbb: supervisor exited with status 1

        """
        // A session that began at 10:26:40.7 owns the lines from 10:26:40 on: the log
        // counts whole seconds.
        let mine = ServiceLogLine.lines(in: text, since: at(0.7), timeZone: utc)
        expect("service log: the lines of the session are not the ones since its start",
               mine.map { $0.message } == ["session bbbbbbbb: start requested by uid 501 (openvpn, configuration 0123456789ab)",
                                           "OpenVPN: TLS error", "session bbbbbbbb: supervisor exited with status 1"])
        expect("service log: the limit does not keep the latest lines",
               ServiceLogLine.lines(in: text, since: at(-3600), limit: 2, timeZone: utc).map { $0.source } == ["tunnel", "service"])

        // Only the end of a large file is read, from the start of a line.
        let file = scratch.appendingPathComponent("tunnel-service.log")
        let filler = String(repeating: "2026-11-29 09:00:00 service[311]: an older line of the service log\n", count: 200)
        let whole = filler + "2026-11-29 10:26:42 tunnel[4711]: the last line\n"
        try? Data(whole.utf8).write(to: file)
        let tail = ServiceLogLine.tail(of: file.path, bytes: 300) ?? ""
        expect("service log: more than the end of the file was read", tail.utf8.count <= 300 && tail.hasSuffix("the last line\n"))
        expect("service log: the tail starts inside a line", tail.hasPrefix("2026-11-29 09:00:00 service[311]: "))
        expect("service log: a small file is not read whole", ServiceLogLine.tail(of: file.path, bytes: 1_000_000) == whole)
        expect("service log: a missing file is not nil", ServiceLogLine.tail(of: scratch.appendingPathComponent("none").path) == nil)
    }

    // MARK: The profile editor

    static func newDoor() -> Profile {
        // What "New knocking profile…" opens the editor with.
        Profile(name: "New door", path: "", kind: .door, knocking: true, periodicChecks: false)
    }

    static func goodDoor() -> Profile {
        var profile = newDoor()
        profile.host = "gw.example.org"
        profile.sequence = "7000, 8000:udp"
        profile.checkPort = 22
        return profile
    }

    static func editorShowsEveryProblem() {
        // A new door: every empty field is pointed out at once, in the order of the form.
        let empty = ProfileForm(newDoor())
        expect("editor: a new door does not point out host, port and sequence together",
               Set(empty.issues.keys) == [.host, .port, .sequence])
        expect("editor: an empty field is not told from a wrong one",
               empty.issues.values.allSatisfy { $0.missing })
        expect("editor: an invalid profile can be saved", empty.result == nil)
        expect("editor: an empty sequence is answered with the limits of the delays",
               empty.issues[.sequence]?.message == "Enter the ports to knock, such as 1234:tcp, 5678:udp.")

        var wrong = ProfileForm(goodDoor())
        wrong.profile.name = "   "
        wrong.profile.host = "bad host"
        wrong.profile.checkHost = "-oProxyCommand"
        wrong.port = "70000"
        wrong.profile.sequence = "7000, http"
        wrong.interval = "-1"
        wrong.pause = "1.5"
        wrong.profile.periodicChecks = true
        wrong.minutes = "0"
        expect("editor: not every wrong field is reported",
               Set(wrong.issues.keys) == [.name, .host, .checkHost, .port, .sequence, .interval, .pause, .minutes])
        expect("editor: a wrong value is taken for a missing one",
               wrong.issues[.host]?.missing == false && wrong.issues[.port]?.missing == false && wrong.issues[.name]?.missing == true)
        expect("editor: the wrong port of a sequence is not named", wrong.issues[.sequence]?.message.contains("http") == true)
        expect("editor: the range of a number is not said",
               wrong.issues[.port]?.message == "The check port must be a whole number from 1 to 65535.")

        // Only the fields that apply are checked.
        var vpn = ProfileForm(Profile(name: "Office", path: "/tmp/office.ovpn", kind: .openvpn))
        vpn.port = "nonsense"
        vpn.minutes = "nonsense"
        expect("editor: a VPN without knocking is checked for knock fields", vpn.issues.isEmpty && vpn.result != nil)
        vpn.profile.knocking = true
        expect("editor: switching knocking on does not ask for its fields", Set(vpn.issues.keys) == [.host, .port, .sequence])
        var oneShot = ProfileForm(goodDoor())
        oneShot.minutes = "0"
        expect("editor: the interval of a door without periodic checks is checked", oneShot.issues.isEmpty)

        // The login, as it is typed.
        expect("editor: an ordinary login is refused", ProfileForm.loginIssue("user@example.org") == nil && ProfileForm.loginIssue("") == nil)
        expect("editor: a login the service would refuse as too long is accepted",
               ProfileForm.loginIssue(String(repeating: "a", count: 256)) != nil && ProfileForm.loginIssue(String(repeating: "a", count: 255)) == nil)
        expect("editor: a login with a control character is accepted", ProfileForm.loginIssue("user\tname") != nil)
    }

    /// Whether `Profile.ports`, the check every Connect and every door start applies, accepts it.
    static func accepted(_ profile: Profile) -> Bool {
        (try? profile.ports()) != nil
    }

    static func editorAgreesWithTheProfileRules() {
        // What the editor lets through is what a Connect accepts, and the other way round.
        // Each sample says whether it may be saved.
        var samples: [(label: String, form: ProfileForm, valid: Bool)] = []
        samples.append(("a good door", ProfileForm(goodDoor()), true))
        samples.append(("a new door", ProfileForm(newDoor()), false))
        for (label, valid, change) in [
            ("a host with a space inside", false, { (form: inout ProfileForm) in form.profile.host = "gw example" }),
            ("a host that begins with a dash", false, { form in form.profile.host = "-gw" }),
            ("an IPv6 host", true, { form in form.profile.host = "fe80::1%en0" }),
            ("a check host that begins with a dash", false, { form in form.profile.checkHost = "-v" }),
            ("a check host", true, { form in form.profile.checkHost = "10.0.0.1" }),
            ("port 0", false, { form in form.port = "0" }),
            ("port 65535", true, { form in form.port = "65535" }),
            ("port 65536", false, { form in form.port = "65536" }),
            ("65 ports", false, { form in form.profile.sequence = Array(repeating: "7000", count: 65).joined(separator: ",") }),
            ("64 ports", true, { form in form.profile.sequence = Array(repeating: "7000", count: 64).joined(separator: " ") }),
            ("a port with a wrong protocol", false, { form in form.profile.sequence = "7000:icmp" }),
            ("port 0 in the sequence", false, { form in form.profile.sequence = "0:tcp" }),
            ("a delay of 60000", true, { form in form.interval = "60000" }),
            ("a delay of 60001", false, { form in form.pause = "60001" }),
            ("a check every 10080 minutes", true, { form in form.profile.periodicChecks = true; form.minutes = "10080" }),
            ("a check every 10081 minutes", false, { form in form.profile.periodicChecks = true; form.minutes = "10081" }),
            ("an empty name", false, { form in form.profile.name = "" }),
        ] as [(String, Bool, (inout ProfileForm) -> Void)] {
            var form = ProfileForm(goodDoor())
            change(&form)
            samples.append((label, form, valid))
        }
        for sample in samples {
            expect("editor: \(sample.label): saving should be \(sample.valid ? "possible" : "refused")", (sample.form.result != nil) == sample.valid)
            if let result = sample.form.result {
                expect("editor: \(sample.label) can be saved but cannot be used", accepted(result))
            } else {
                // The same values, written into the profile as they are typed.
                var raw = sample.form.profile
                raw.checkPort = Int(sample.form.port)
                raw.interval = Int(sample.form.interval) ?? -1
                raw.pause = Int(sample.form.pause) ?? -1
                raw.checkMinutes = Int(sample.form.minutes)
                expect("editor: \(sample.label) is refused by the editor and accepted by a Connect", !accepted(raw))
            }
        }
    }

    static func editorCleansWhatItSaves() {
        var form = ProfileForm(goodDoor())
        form.profile.name = "  Garden door \n"
        form.profile.host = " gw.example.org  "
        form.profile.checkHost = "\t10.0.0.7 "
        form.profile.sequence = " 7000, 8000:udp "
        form.port = " 2222 "
        form.interval = "250"
        form.pause = " 0"
        // A host copied with a space around it is fine: the space is not part of it.
        expect("editor: spaces around a host are reported as a wrong host", form.issues.isEmpty)
        let saved = form.result
        expect("editor: the name is saved with the spaces around it", saved?.name == "Garden door")
        expect("editor: the host is saved with the spaces around it", saved?.host == "gw.example.org" && saved?.checkHost == "10.0.0.7")
        expect("editor: the numbers are not saved as typed", saved?.checkPort == 2222 && saved?.interval == 250 && saved?.pause == 0)
        expect("editor: what is saved cannot be used", saved.map { accepted($0) } == true)
        expect("editor: the knock goes to a host with spaces", (try? saved?.ports()) == ["7000:tcp", "8000:udp"])

        // A profile that is opened and saved unchanged is the same profile: the model
        // refuses any other change to the connected one.
        var stored = goodDoor()
        stored.checkHost = nil
        expect("editor: an untouched profile comes back changed", ProfileForm(stored).result == stored)
        stored.checkHost = ""
        expect("editor: an empty check host comes back changed", ProfileForm(stored).result == stored)
        var renamed = ProfileForm(stored)
        renamed.profile.name = "Other name"
        expect("editor: a new name is more than a new name", renamed.result?.differsOnlyInAppearance(from: stored) == true)
    }

    // MARK: The runtime

    /// A manifest with the keys Service/package-runtime.py writes.
    static let manifest = """
    {
      "schema": 1,
      "homebrew_prefix": "/opt/homebrew",
      "neutral_prefix": "/var/empty/hb",
      "engines": [
        {"engine": "openvpn", "formula": "openvpn", "version": "2.6.14", "arch": "arm64", "minos": "15.0", "path": "bin/openvpn"},
        {"engine": "wireguard", "formula": "wireguard-tools", "version": "1.0.20250521", "arch": "arm64", "minos": "15.0", "path": "bin/wg"},
        {"engine": "wireguard", "formula": "wireguard-go", "version": "0.0.20250522", "arch": "arm64", "minos": "15.0", "path": "bin/wireguard-go"},
        {"engine": "wireguard", "formula": "bash", "version": "5.3.3", "arch": "arm64", "minos": "15.0", "path": "bin/bash"}
      ],
      "openvpn_dns_helper": "libexec/dns-updown",
      "files": [{"path": "bin/openvpn", "formula": "openvpn", "version": "2.6.14", "sha256": "00"}]
    }
    """

    static func runtimeIsRead(_ scratch: URL) {
        let read = RuntimeManifest(data: Data(manifest.utf8))
        expect("runtime: the manifest was not read", read?.engines.count == 4 && read?.engines.first?.version == "2.6.14")
        expect("runtime: something that is no manifest was read",
               RuntimeManifest(data: Data("[]".utf8)) == nil && RuntimeManifest(data: Data("{\"schema\": 1}".utf8)) == nil)
        // A file outside the Cellar has no formula and no version.
        let loose = RuntimeManifest(data: Data("{\"engines\": [{\"engine\": \"openvpn\", \"formula\": null, \"version\": null, \"path\": \"bin/openvpn\"}]}".utf8))
        expect("runtime: an engine without a version makes the manifest unreadable", loose?.engines.first?.version == nil && loose != nil)

        // The app reads the keys the packaging script writes.
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let script = (try? String(contentsOf: root.appendingPathComponent("Service/package-runtime.py"), encoding: .utf8)) ?? ""
        for key in ["\"engines\": engines", "\"engine\": kind", "\"formula\": entry[\"formula\"]", "\"version\": entry[\"version\"]", "\"manifest.json\""] {
            expect("runtime: package-runtime.py no longer writes \(key)", script.contains(key))
        }

        // One look at a runtime directory.
        let runtime = scratch.appendingPathComponent("runtime")
        try? FileManager.default.createDirectory(at: runtime.appendingPathComponent("bin"), withIntermediateDirectories: true)
        expect("runtime: an empty runtime has engines", RuntimeSnapshot.take(from: runtime.path) == RuntimeSnapshot(manifest: nil, present: []))
        try? Data(manifest.utf8).write(to: runtime.appendingPathComponent("manifest.json"))
        let openvpn = runtime.appendingPathComponent("bin/openvpn")
        try? Data("#!/bin/sh\n".utf8).write(to: openvpn)
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: openvpn.path)
        // Not executable: wg-quick that cannot be started is not an engine.
        try? Data("#!/bin/sh\n".utf8).write(to: runtime.appendingPathComponent("bin/wg-quick"))
        try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: runtime.appendingPathComponent("bin/wg-quick").path)
        let snapshot = RuntimeSnapshot.take(from: runtime.path)
        expect("runtime: the snapshot does not hold the manifest and the engines that can be started",
               snapshot.manifest == read && snapshot.present == [.openvpn])
        expect("runtime: the engine program is not the one Model checks",
               RuntimeManifest.executable(for: .wireguard) == "/Library/PrivilegedHelperTools/local.varcovpn.runtime/bin/wg-quick"
                   && RuntimeManifest.executable(for: .openvpn) == "/Library/PrivilegedHelperTools/local.varcovpn.runtime/bin/openvpn")
    }

    // MARK: The VPN service

    static func serviceIsAskedItself() {
        // The app does not compile Service/Protocol.swift: its copies of the request
        // and of the exit status must be the ones vpn-launch uses.
        expect("service: the app asks vpn-launch for something else than it answers", ServiceCheck.argument == serviceVersionRequest)
        expect("service: the app expects another exit status for a refusal", ServiceCheck.refusedExit == serviceRefusedExit)

        // An answer with the version of this app: the service accepts this client and
        // comes from the same build.
        let mine = AppVersion.number(["CFBundleShortVersionString": "0.7.3", "CFBundleVersion": "17"])
        expect("service: the version of the app is not the plain one", mine == "0.7.3 (17)")
        expect("service: a version without a build number is not plain", AppVersion.number(["CFBundleShortVersionString": "1.0"]) == "1.0" && AppVersion.number(nil) == "")
        expect("service: the same version is not ready", ServiceCheck.state(exit: 0, output: "0.7.3 (17)\n", expected: mine) == .ready)
        // The package was installed while the app ran: the new client and the new
        // service agree with each other, and only this process is the old one.
        expect("service: an app replaced on disk is told to install again",
               ServiceCheck.state(exit: 0, output: "0.8.0 (18)\n", expected: mine, onDisk: "0.8.0 (18)") == .appReplaced)
        expect("service: an unchanged app on disk is taken for a replaced one",
               ServiceCheck.state(exit: 0, output: "0.7.3 (17)\n", expected: mine, onDisk: mine) == .ready)

        // No answer: the service pins another client. launchd alone would say "running".
        let refused = ServiceCheck.state(exit: serviceRefusedExit, output: "", expected: mine)
        var isOtherBuild = false
        if case .otherBuild = refused { isOtherBuild = true }
        expect("service: a refused client is not another build", isOtherBuild)
        expect("service: another build does not say to install the package again",
               refused.message == "The installed VPN service is from another build of VARCO than this app, so the two cannot work together. Install the VARCO package again.")
        expect("service: another build has no wording for the log", refused.detail?.contains("status 3") == true)
        expect("service: another build is put right under Login Items", !refused.canBeAllowed)
        expect("service: a refusal with output counts as an answer", ServiceCheck.state(exit: serviceRefusedExit, output: "0.7.3 (17)\n", expected: mine) != .ready)

        // An answer with another version: the same client, an older or newer service.
        let older = ServiceCheck.state(exit: 0, output: "0.7.2 (16)\n", expected: mine)
        expect("service: another version is ready", older != .ready && older.message == refused.message)
        expect("service: the log does not name both versions",
               older.detail == "The VPN service answered with version 0.7.2 (16); this app has version 0.7.3 (17).")
        expect("service: an empty answer is ready", ServiceCheck.state(exit: 0, output: "\n", expected: mine) != .ready)
        expect("service: an app without a version is ready", ServiceCheck.state(exit: 0, output: "", expected: "") != .ready)
        expect("service: a client that failed is ready", ServiceCheck.state(exit: 1, output: "0.7.3 (17)\n", expected: mine) != .ready)
        // The answer is shown in the log: never more of it than a version needs.
        let long = ServiceCheck.state(exit: 0, output: String(repeating: "9", count: 500), expected: mine)
        expect("service: a long answer goes to the log whole", (long.detail?.count ?? 0) < 120)

        // Build.command gives the service the text the app compares it with, from the
        // Info.plist the bundle gets.
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let build = (try? String(contentsOf: root.appendingPathComponent("Build.command"), encoding: .utf8)) ?? ""
        for piece in ["version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Info.plist)",
                      "build=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' Info.plist)",
                      #"printf 'let serviceVersion = "%s (%s)"\n' "$version" "$build""#,
                      #"--version "$version""#,
                      "cp Info.plist \"$app/Contents/\""] {
            expect("service: Build.command no longer has \(piece)", build.contains(piece))
        }
        let plist = (try? Data(contentsOf: root.appendingPathComponent("Info.plist")))
            .flatMap { try? PropertyListSerialization.propertyList(from: $0, format: nil) } as? [String: Any]
        let real = AppVersion.number(plist)
        expect("service: Info.plist gives no version with a build number (\(real))",
               real.range(of: #"^[0-9]+(\.[0-9]+)* \([0-9]+(\.[0-9]+)*\)$"#, options: .regularExpression) != nil)

        // The other answers of macOS and of the service keep their own words.
        expect("service: a service that is not loaded is not put right under Login Items", ServiceState.notRunning(detail: "x").canBeAllowed)
        expect("service: a silent service has the words of a silent macOS", ServiceState.silent.message != ServiceState.noAnswer.message && ServiceState.silent.detail == nil)
    }

    static func enginesAreComparedWithHomebrew() {
        let read = RuntimeManifest(data: Data(manifest.utf8))
        let both = RuntimeSnapshot(manifest: read, present: [.openvpn, .wireguard])
        let same = ["openvpn": "2.6.14", "wireguard-tools": "1.0.20250521", "wireguard-go": "0.0.20250522", "knock": "0.8"]

        // What is shown is what root runs, not what Homebrew has.
        let openvpn = EngineStatus(kind: .openvpn, runtime: both, homebrew: same)
        expect("engines: the packaged version is not shown", openvpn.included && openvpn.summary == "openvpn 2.6.14")
        expect("engines: the same version in Homebrew gives a hint", openvpn.hint == nil)
        let wireguard = EngineStatus(kind: .wireguard, runtime: both, homebrew: same)
        expect("engines: not every packaged program of WireGuard is shown",
               wireguard.summary == "wireguard-tools 1.0.20250521, wireguard-go 0.0.20250522, bash 5.3.3" && wireguard.hint == nil)

        // After brew upgrade the runtime still holds the old engine: say so.
        var upgraded = same
        upgraded["openvpn"] = "2.7.0"
        let stale = EngineStatus(kind: .openvpn, runtime: both, homebrew: upgraded)
        expect("engines: the Homebrew version is shown as the installed one", stale.summary == "openvpn 2.6.14")
        expect("engines: a newer Homebrew version gives no hint to build again",
               stale.hint == "Homebrew now has openvpn 2.7.0. VARCO keeps using its own copy: build VARCO again and install the new package to use the Homebrew one.")
        expect("engines: the hint of one engine shows on the other", EngineStatus(kind: .wireguard, runtime: both, homebrew: upgraded).hint == nil)
        // Homebrew keeps older versions beside the new one until cleanup.
        upgraded["openvpn"] = "2.6.14, 2.7.0"
        expect("engines: the packaged version among Homebrew's gives a hint", EngineStatus(kind: .openvpn, runtime: both, homebrew: upgraded).hint == nil)
        // Without Homebrew, or without the formula there, the runtime still works.
        expect("engines: an engine that Homebrew no longer has is reported",
               EngineStatus(kind: .openvpn, runtime: both, homebrew: [:]).hint == nil && EngineStatus(kind: .openvpn, runtime: both, homebrew: [:]).included)

        // An engine the package does not contain.
        let onlyOpenVPN = RuntimeSnapshot(manifest: read, present: [.openvpn])
        let absent = EngineStatus(kind: .wireguard, runtime: onlyOpenVPN, homebrew: ["openvpn": "2.6.14"])
        expect("engines: a missing engine is shown as included", !absent.included && absent.summary == "Not included")
        expect("engines: a missing engine does not say how to get it",
               absent.hint == "Install it with Homebrew (brew install wireguard-tools wireguard-go), then build VARCO again and install the new package.")
        let installedSince = EngineStatus(kind: .wireguard, runtime: onlyOpenVPN, homebrew: same)
        expect("engines: an engine that Homebrew has by now does not say to build again",
               installedSince.hint == "Homebrew has it: build VARCO again and install the new package to include it.")

        // A runtime installed by a package that wrote no manifest.
        let old = EngineStatus(kind: .openvpn, runtime: RuntimeSnapshot(manifest: nil, present: [.openvpn]), homebrew: same)
        expect("engines: an engine without a manifest is not shown as included", old.included && old.summary == "Included" && old.hint != nil)
        expect("engines: nothing installed is not shown as missing",
               !EngineStatus(kind: .openvpn, runtime: RuntimeSnapshot(manifest: nil, present: []), homebrew: [:]).included)
    }

    // MARK: Notifications

    static func sessionEndIsNotified() {
        let dropped = SessionStatus(phase: .failed, message: "OpenVPN exited before disconnect was requested.")
        let closed = SessionStatus(phase: .disconnected, message: "Disconnected")

        // A tunnel that was up and went away by itself: always, with the profile and the reason.
        let notice = UserNotice.sessionEnded(dropped, asked: false, confirmed: true, watching: false, profile: "Office")
        expect("notice: a dropped VPN is not notified with its profile and reason",
               notice == UserNotice(title: "Office: VPN disconnected", body: "OpenVPN exited before disconnect was requested.", identifier: "session"))
        expect("notice: a dropped VPN is not notified while VARCO is in front",
               UserNotice.sessionEnded(dropped, asked: false, confirmed: true, watching: true, profile: "Office") != nil)

        // A disconnect the user asked for: never, however it went.
        for confirmed in [true, false] {
            for watching in [true, false] {
                expect("notice: a requested disconnect is notified",
                       UserNotice.sessionEnded(closed, asked: true, confirmed: confirmed, watching: watching, profile: "Office") == nil)
                expect("notice: a requested disconnect that went wrong is notified",
                       UserNotice.sessionEnded(dropped, asked: true, confirmed: confirmed, watching: watching, profile: "Office") == nil)
                expect("notice: a session that ended properly is notified",
                       UserNotice.sessionEnded(closed, asked: false, confirmed: confirmed, watching: watching, profile: "Office") == nil)
            }
        }

        // A connect that fails: where the user is looking when VARCO is in front,
        // otherwise as a notice.
        let refused = SessionStatus(phase: .failed, message: "The VPN server rejected authentication.")
        expect("notice: a failed connect in front of the user is notified",
               UserNotice.sessionEnded(refused, asked: false, confirmed: false, watching: true, profile: "Office") == nil)
        expect("notice: a failed connect behind the user's back is not notified",
               UserNotice.sessionEnded(refused, asked: false, confirmed: false, watching: false, profile: "Office")?.title == "Office: VPN connection failed")

        // Doors: the profile in the title, one notice per door.
        let id = UUID()
        let door = UserNotice.doorClosed(profile: "Garden", id: id, detail: "Closed or unreachable")
        expect("notice: a closed door does not name its profile", door.title == "Garden: the door closed" && door.body == "Closed or unreachable")
        expect("notice: the notices of two doors replace each other",
               door.identifier == UserNotice.doorNotOpened(profile: "Garden", id: id, detail: "x").identifier
                   && door.identifier != UserNotice.doorClosed(profile: "Garden", id: UUID(), detail: "x").identifier)
    }
}
