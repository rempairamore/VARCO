import Foundation

// Checks for the parts of the privileged service that do not need launchd or root:
// the status forwarder, the diagnostic log, the cleanup of stale tunnel state, the
// check of a login, and a whole session (Service/Session.swift) driven directly instead of over XPC, with a
// stand-in supervisor in a scratch runtime. The run prints each failure and exits 1.

@main enum ServiceSupportCheck {
    static var failures: [String] = []
    static var count = 0

    static func expect(_ label: String, _ condition: Bool) {
        count += 1
        if !condition { failures.append(label) }
    }

    static func main() {
        signal(SIGPIPE, SIG_IGN)
        let scratch = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("varco-support-" + UUID().uuidString)
        try! FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        forwarderDeliversLines()
        forwarderNeverBlocksOnAStalledReader()
        forwarderSurvivesAClosedReader()
        forwarderStopsWhenAStrayWriterKeepsThePipe()
        logIsBoundedAndClean(scratch)
        staleStateIsRemoved(scratch)
        loginsAreChecked(scratch)
        sessionsRunAndStop(scratch)
        sessionsKeepTheLoginPrivate(scratch)
        try? FileManager.default.removeItem(at: scratch)
        for failure in failures { print("FAILED " + failure) }
        print("Service support: \(count) checks, \(failures.count) failed.")
        exit(failures.isEmpty ? 0 : 1)
    }

    // MARK: Status forwarder

    static func makePipe() -> (read: Int32, write: Int32) {
        var ends: [Int32] = [-1, -1]
        precondition(pipe(&ends) == 0)
        return (ends[0], ends[1])
    }

    static func writeAll(_ descriptor: Int32, _ text: String) {
        let bytes = Array(text.utf8)
        var offset = 0
        while offset < bytes.count {
            let written = bytes[offset...].withUnsafeBytes { write(descriptor, $0.baseAddress, $0.count) }
            if written <= 0 { return }
            offset += written
        }
    }

    static func readAll(_ descriptor: Int32) -> String {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 65536)
        while true {
            let count = read(descriptor, &buffer, buffer.count)
            if count <= 0 { break }
            data.append(contentsOf: buffer[0..<count])
        }
        return String(decoding: data, as: UTF8.self)
    }

    /// Runs a forwarder on its own thread. The semaphore is signalled when it returns.
    static func start(_ forwarder: StatusForwarder) -> DispatchSemaphore {
        let done = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            forwarder.run()
            done.signal()
        }
        return done
    }

    static func forwarderDeliversLines() {
        let supervisor = makePipe()
        let client = makePipe()
        let forwarder = StatusForwarder(source: supervisor.read, destination: client.write)
        let done = start(forwarder)
        let long = String(repeating: "x", count: 2 * StatusForwarder.maximumLine)
        writeAll(supervisor.write, "connecting\tConnecting to VPN\u{2026}\nconnected\tConnected \u{B7} OpenVPN\n" + long + "\nfailed\tlast words")
        close(supervisor.write)
        expect("forwarder: did not finish after the supervisor closed its end", done.wait(timeout: .now() + 5) == .success)
        let lines = readAll(client.read).components(separatedBy: "\n")
        close(client.read)
        expect("forwarder: lines were not delivered in order: \(lines.map { $0.prefix(30) })",
               lines.count == 5 && lines[0] == "connecting\tConnecting to VPN\u{2026}" && lines[1] == "connected\tConnected \u{B7} OpenVPN"
                   && lines[3] == "failed\tlast words" && lines[4].isEmpty)
        expect("forwarder: an overlong line was not cut to one atomic write", lines.count == 5 && lines[2].utf8.count == StatusForwarder.maximumLine)
        expect("forwarder: counted drops although the reader kept up", forwarder.dropped == 0)
        // Only the error that ends a session waits for a slow reader. It is the status
        // line with the code "failed" (the format is described in Resources/relay.sh).
        expect("forwarder: a failed line is not essential", StatusForwarder.isEssential(Data("failed\tx".utf8)))
        expect("forwarder: the failure line the client prints is not essential", StatusForwarder.isEssential(Data(failedStatusLine("x").utf8)))
        expect("forwarder: a line of another state is essential",
               !StatusForwarder.isEssential(Data("connected\tx".utf8)) && !StatusForwarder.isEssential(Data("failed x".utf8)))
        expect("forwarder: the marker of the old format is still essential", !StatusForwarder.isEssential(Data("VPN_ERROR x".utf8)))
        // A reason is one field on one line, whatever the error text contained.
        expect("failure line: not the code, a tab and the reason", failedStatusLine("The engine failed.") == "failed\tThe engine failed.")
        expect("failure line: a tab or a line break survived in the reason",
               failedStatusLine("one\ttwo\nthree\r\nfour") == "failed\tone two three four")
        expect("forwarder: a line of the removed credential channel is still essential", !StatusForwarder.isEssential(Data("AUTH_ENDPOINT /x/login".utf8)))
    }

    static func forwarderNeverBlocksOnAStalledReader() {
        let supervisor = makePipe()
        let client = makePipe()
        let forwarder = StatusForwarder(source: supervisor.read, destination: client.write)
        let done = start(forwarder)
        // Far more than a pipe holds, while nobody reads the client's end.
        let total = 20_000
        let written = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            for index in 0..<total { writeAll(supervisor.write, "Tunnel up \u{B7} status line number \(index)\n") }
            close(supervisor.write)
            written.signal()
        }
        expect("forwarder: the supervisor blocked although the service should drain its pipe", written.wait(timeout: .now() + 20) == .success)
        expect("forwarder: did not finish with a stalled reader", done.wait(timeout: .now() + 20) == .success)
        expect("forwarder: nothing was dropped, so the reader was not actually stalled", forwarder.dropped > 0)
        let lines = readAll(client.read).split(separator: "\n", omittingEmptySubsequences: false)
        close(client.read)
        let whole = lines.dropLast().allSatisfy { $0.hasPrefix("Tunnel up \u{B7} status line number ") && Int($0.split(separator: " ").last ?? "") != nil }
        expect("forwarder: a partial line reached the client", whole && lines.last == "")
        expect("forwarder: delivered plus dropped does not add up (\(lines.count - 1) + \(forwarder.dropped))", lines.count - 1 + forwarder.dropped == total)
    }

    static func forwarderSurvivesAClosedReader() {
        let supervisor = makePipe()
        let client = makePipe()
        close(client.read)
        let forwarder = StatusForwarder(source: supervisor.read, destination: client.write)
        let done = start(forwarder)
        writeAll(supervisor.write, "one\nfailed\ttwo\nthree\n")
        close(supervisor.write)
        expect("forwarder: did not finish after the reader closed", done.wait(timeout: .now() + 5) == .success)
        expect("forwarder: lines to a closed reader were not counted as dropped", forwarder.dropped == 3)
    }

    static func forwarderStopsWhenAStrayWriterKeepsThePipe() {
        let supervisor = makePipe()
        let client = makePipe()
        let forwarder = StatusForwarder(source: supervisor.read, destination: client.write)
        let done = start(forwarder)
        writeAll(supervisor.write, "Disconnected\n")
        // The writing end stays open, as if a descendant of the supervisor had inherited it.
        expect("forwarder: stopped although the supervisor is still running", done.wait(timeout: .now() + 1) == .timedOut)
        forwarder.finish(within: 0.2)
        expect("forwarder: kept waiting for a stray writer after the supervisor exited", done.wait(timeout: .now() + 5) == .success)
        expect("forwarder: lost the last line", readAll(client.read) == "Disconnected\n")
        close(client.read)
        close(supervisor.write)
    }

    // MARK: Diagnostic log

    static func logIsBoundedAndClean(_ scratch: URL) {
        let path = scratch.appendingPathComponent("logs/tunnel-service.log").path
        let log = ServiceLog(path: path, limit: 4_000)
        log.write("service started")
        log.write("two\nlines \u{1B}[31mred\u{7}")
        var text = (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
        var lines = text.split(separator: "\n")
        expect("log: expected two lines, found \(lines.count)", lines.count == 2)
        expect("log: line is not stamped: \(lines.first ?? "")",
               lines.first?.range(of: #"^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2} service\[\d+\]: service started$"#, options: .regularExpression) != nil)
        expect("log: control characters were written", lines.count == 2 && lines[1].hasSuffix(": twolines [31mred"))
        let attributes = try? FileManager.default.attributesOfItem(atPath: path)
        expect("log: file mode is not 0644", (attributes?[.posixPermissions] as? NSNumber)?.intValue == 0o644)

        // The supervisor appends through its own descriptor, as it does through stderr.
        guard let child = log.descriptorForChild() else {
            expect("log: no descriptor for the supervisor", false)
            return
        }
        for index in 0..<100 { child.write(Data("tunnel line \(index) \(String(repeating: "y", count: 60))\n".utf8)) }
        log.trim()
        child.write(Data("after trim\n".utf8))
        log.write("still writing")
        text = (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
        lines = text.split(separator: "\n")
        expect("log: not emptied in place at the limit: \(text.utf8.count) bytes", lines.count == 2 && lines[0] == "after trim" && lines[1].hasSuffix("still writing"))
        let older = (try? String(contentsOfFile: path + ".1", encoding: .utf8)) ?? ""
        expect("log: the older file should hold at most the limit and end with the newest lines",
               older.utf8.count <= 4_000 && older.hasSuffix("tunnel line 99 " + String(repeating: "y", count: 60) + "\n"))

        // A log that only the service writes to stays bounded too.
        for index in 0..<2_000 { log.write("connection refused: uid \(index) is not the console user") }
        let size = ((try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? NSNumber)?.intValue ?? -1
        expect("log: grew to \(size) bytes with a 4000-byte limit", size >= 0 && size < 40_000)
        try? child.close()

        // A log that cannot be opened must not stop the service.
        let unusable = ServiceLog(path: scratch.appendingPathComponent("missing/deeper/x.log").path)
        unusable.write("ignored")
        unusable.trim()
        expect("log: handed out a descriptor without a file", unusable.descriptorForChild() == nil)
    }

    // MARK: Stale state

    static func staleStateIsRemoved(_ scratch: URL) {
        let files = FileManager.default
        let run = scratch.appendingPathComponent("run")
        let wireguard = run.appendingPathComponent("wireguard")
        try! files.createDirectory(at: wireguard, withIntermediateDirectories: true)
        func directory(_ name: String) {
            try! files.createDirectory(at: run.appendingPathComponent(name), withIntermediateDirectories: false)
            try! Data("x".utf8).write(to: run.appendingPathComponent(name).appendingPathComponent("file"))
        }
        func file(_ url: URL, _ text: String = "") { try! Data(text.utf8).write(to: url) }
        func exists(_ url: URL) -> Bool { files.fileExists(atPath: url.path) }

        // A killed WireGuard supervisor: working directory, name file, control socket.
        directory("varco.Ab3dE6gH")
        file(wireguard.appendingPathComponent("vAb3dE6gH.name"), "utun7\n")
        file(wireguard.appendingPathComponent("utun7.sock"))
        // A killed OpenVPN supervisor, the credential channel of a version that still had
        // one, and a session directory.
        directory("varco.Zz9yX8wV")
        directory("varco-auth.Qq1Ww2Ee")
        let session = "varco-session-" + UUID().uuidString
        directory(session)
        // A name file that does not hold an interface name must not turn into a path.
        directory("varco.Hh4Jj5Kk")
        file(wireguard.appendingPathComponent("vHh4Jj5Kk.name"), "../../victim\n")
        file(scratch.appendingPathComponent("victim.sock"))
        // Things that are not VARCO's, or only look like it.
        file(wireguard.appendingPathComponent("wg0.name"), "utun9\n")
        file(wireguard.appendingPathComponent("utun9.sock"))
        directory("varco.short")
        directory("varco-session-not-a-uuid")
        directory("varco-auth.toolong123")
        directory("other.Ab3dE6gH")
        file(run.appendingPathComponent("varco.Mm7Nn8Pp"))
        try! files.createSymbolicLink(at: run.appendingPathComponent("varco.Ll1Ll2Ll"), withDestinationURL: run.appendingPathComponent("other.Ab3dE6gH"))

        let actions = removeStaleTunnelState(run: run)
        for gone in ["varco.Ab3dE6gH", "varco.Zz9yX8wV", "varco-auth.Qq1Ww2Ee", session, "varco.Hh4Jj5Kk"] {
            expect("stale: \(gone) was left behind", !exists(run.appendingPathComponent(gone)))
        }
        expect("stale: the WireGuard name file was left behind", !exists(wireguard.appendingPathComponent("vAb3dE6gH.name")))
        expect("stale: the control socket of the leftover interface was left behind", !exists(wireguard.appendingPathComponent("utun7.sock")))
        expect("stale: a name file with a path was followed", exists(scratch.appendingPathComponent("victim.sock")) && !exists(wireguard.appendingPathComponent("vHh4Jj5Kk.name")))
        for kept in ["varco.short", "varco-session-not-a-uuid", "varco-auth.toolong123", "other.Ab3dE6gH", "varco.Mm7Nn8Pp", "varco.Ll1Ll2Ll"] {
            expect("stale: \(kept) is not VARCO's and was removed", (try? files.attributesOfItem(atPath: run.appendingPathComponent(kept).path)) != nil)
        }
        expect("stale: another tunnel's files were touched", exists(wireguard.appendingPathComponent("wg0.name")) && exists(wireguard.appendingPathComponent("utun9.sock")))
        expect("stale: the file inside a directory reached through a symlink was removed", exists(run.appendingPathComponent("other.Ab3dE6gH/file")))
        expect("stale: actions were not reported: \(actions)",
               actions.contains("stopped leftover WireGuard interface utun7") && actions.contains("removed leftover varco.Ab3dE6gH") && actions.count == 6)
        expect("stale: a second pass found more work", removeStaleTunnelState(run: run).isEmpty)
    }

    // MARK: Sessions

    /// A supervisor that reports how it was started and then follows the knobs the
    /// check hides in harmless directives of the configuration.
    static let standInSupervisor = """
        #!/bin/bash
        kind=$1; profile=$2; prefix=$3; engine=$4; stop=$6; login=${7:-}
        echo "started $kind arguments=$# engine=${engine#$prefix/} lc=$LC_ALL openssl=$OPENSSL_CONF path=$PATH home=$HOME"
        echo "supervisor diagnostic line" >&2
        if [[ -n "$login" ]]; then
            where=same
            [[ "${login%/*}" == "${stop%/*}" && "${login%/*}" == "${profile%/*}" ]] || where=elsewhere
            echo "login file=${login##*/} directory=$where mode=$(/usr/bin/stat -f %Lp "$login") directory-mode=$(/usr/bin/stat -f %Lp "${login%/*}") lines=$(/usr/bin/wc -l < "$login" | /usr/bin/tr -d ' ')"
            /bin/cp "$login" "$prefix/login-seen"
        fi
        echo "profile lines: $(/usr/bin/grep -c . "$profile")"
        if /usr/bin/grep -q '^verb 9$' "$profile"; then echo "failed\tthe engine failed"; exit 7; fi
        if /usr/bin/grep -q '^mute 7$' "$profile"; then
            i=0
            while (( i++ < 30000 )); do echo "Connecting to VPN, attempt $i"; done
        fi
        while [[ ! -f "$stop" ]]; do echo "Connected"; /bin/sleep 0.05; done
        echo "stopping"
        exit 0

        """

    final class Reply<Value> {
        private let ready = DispatchSemaphore(value: 0)
        private var value: Value?
        func set(_ value: Value) {
            self.value = value
            ready.signal()
        }
        func wait() -> Value? {
            ready.wait(timeout: .now() + 10) == .success ? value : nil
        }
    }

    static func start(_ session: Session, _ kind: String, _ text: String, credentials: String? = nil, output: Int32) -> String? {
        let reply = Reply<String>()
        session.start(kind, configuration: Data(text.utf8), credentials: credentials.map { Data($0.utf8) },
                      output: FileHandle(fileDescriptor: output, closeOnDealloc: false)) { reply.set($0) }
        return reply.wait()
    }

    static func poll(_ session: Session, stop: Bool) -> Int32? {
        let reply = Reply<Int32>()
        session.poll(stop) { reply.set($0) }
        return reply.wait()
    }

    /// Asks the session to stop and returns its exit code, or nil if it never ended.
    static func stop(_ session: Session, within seconds: TimeInterval = 8) -> Int32? {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if let code = poll(session, stop: true), code >= 0 { return code }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return nil
    }

    static func readLine(_ descriptor: Int32) -> String {
        var bytes: [UInt8] = []
        var byte: UInt8 = 0
        while read(descriptor, &byte, 1) == 1, byte != 10 { bytes.append(byte) }
        return String(decoding: bytes, as: UTF8.self)
    }

    static func sessionsRunAndStop(_ scratch: URL) {
        let files = FileManager.default
        let runtime = scratch.appendingPathComponent("runtime")
        let run = scratch.appendingPathComponent("session-run")
        try! files.createDirectory(at: runtime.appendingPathComponent("bin"), withIntermediateDirectories: true)
        try! files.createDirectory(at: run, withIntermediateDirectories: true)
        try! Data(standInSupervisor.utf8).write(to: runtime.appendingPathComponent("tunnel.sh"))
        try! Data("#!/bin/bash\n".utf8).write(to: runtime.appendingPathComponent("bin/openvpn"))
        try! files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: runtime.appendingPathComponent("bin/openvpn").path)
        try! Data(#"{"engines": [{"formula": "openvpn", "version": "2.7.9"}, {"formula": "bash"}]}"#.utf8).write(to: runtime.appendingPathComponent("manifest.json"))
        let logPath = scratch.appendingPathComponent("session.log").path
        let context = ServiceContext(runtime: runtime, run: run, log: ServiceLog(path: logPath), version: "9.8.7 (65)")
        func logText() -> String { (try? String(contentsOfFile: logPath, encoding: .utf8)) ?? "" }
        func sessionDirectories() -> [String] { ((try? files.contentsOfDirectory(atPath: run.path)) ?? []).filter { $0.hasPrefix("varco-session-") } }
        let uid = getuid()
        // The question the app asks before a Connect: the version, and nothing else happens.
        let asked = Reply<String>()
        Session(uid: uid, context: context).version { asked.set($0) }
        expect("session: the service does not answer with its version", asked.wait() == "9.8.7 (65)")
        expect("session: asking for the version started or logged something", sessionDirectories().isEmpty && logText().isEmpty && !context.busy)
        expect("session: manifest summary is \(context.packagedEngines())", context.packagedEngines() == "openvpn 2.7.9, bash ?")

        // A status channel that is not a pipe is refused before anything is started.
        var pair: [Int32] = [-1, -1]
        if socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 {
            let refused = start(Session(uid: uid, context: context), "openvpn", "client\n", output: pair[0])
            expect("session: a socket was accepted as the status channel (\(refused ?? "no answer"))",
                   refused == "The VPN service accepts its status channel only as a pipe.")
            expect("session: a refused channel started or kept something", sessionDirectories().isEmpty && !context.busy)
            close(pair[0]); close(pair[1])
        } else {
            expect("session: socketpair failed", false)
        }

        // A normal session: started, exclusive, stopped on request, cleaned up.
        let client = makePipe()
        let session = Session(uid: uid, context: context)
        expect("session: a valid configuration was not started", start(session, "openvpn", "client\n# note\ndev tun\nnobind\n", output: client.write) == "")
        close(client.write)
        expect("session: the supervisor did not get the fixed arguments and environment",
               readLine(client.read) == "started openvpn arguments=6 engine=bin/openvpn lc=C openssl=/dev/null path=/usr/bin:/bin:/usr/sbin:/sbin home=/var/root")
        expect("session: the supervisor did not get the rebuilt configuration", readLine(client.read) == "profile lines: 3")
        let directories = sessionDirectories()
        expect("session: expected one session directory, found \(directories)", directories.count == 1)
        if let directory = directories.first {
            let mode = ((try? files.attributesOfItem(atPath: run.appendingPathComponent(directory).path))?[.posixPermissions] as? NSNumber)?.intValue
            expect("session: the session directory is not private", mode == 0o700)
            expect("session: a login file exists although the client sent none", !files.fileExists(atPath: run.appendingPathComponent(directory).appendingPathComponent("login").path))
        }
        expect("session: a running session reported an exit code", poll(session, stop: false) == -1)
        let second = makePipe()
        expect("session: a second tunnel was not refused", start(Session(uid: uid, context: context), "openvpn", "client\n", output: second.write) == "Another VPN session is active.")
        expect("session: the same session started twice", start(session, "openvpn", "client\n", output: second.write) == "Another VPN session is active.")
        close(second.write)
        close(second.read)
        expect("session: stop was not honoured", stop(session) == 0)
        let rest = readAll(client.read)
        close(client.read)
        expect("session: the last status line was lost or the client's descriptor stayed open", rest.hasSuffix("stopping\n"))
        expect("session: the session directory was left behind", sessionDirectories().isEmpty)
        expect("session: the service still thinks a tunnel is active", !context.busy)
        var log = logText()
        for needle in ["start requested by uid \(uid) (openvpn, configuration ", ": supervisor started", "supervisor diagnostic line", ": supervisor exited with status 0"] {
            expect("session: the log does not contain \"\(needle)\"", log.contains(needle))
        }

        // The policy decides. Its message reaches the client; the log only says where.
        let refused = makePipe()
        let answer = start(Session(uid: uid, context: context), "openvpn", "client\nup /tmp/secret-hook.sh\n", output: refused.write)
        expect("session: unexpected refusal message \(answer ?? "nil")", answer == "Line 2: OpenVPN directive \"up\" is not supported.")
        expect("session: unknown kind was not refused", start(Session(uid: uid, context: context), "ikev2\u{1B}[2J", "client\n", output: refused.write) == "Unknown VPN type.")
        expect("session: a missing engine was not reported",
               start(Session(uid: uid, context: context), "wireguard", "[Interface]\nAddress = 10.0.0.2/32\n", output: refused.write) == "The installed VARCO does not include WireGuard. Install it with Homebrew, then build and install VARCO again.")
        close(refused.write)
        expect("session: a refused request wrote to the client or kept its descriptor", readAll(refused.read).isEmpty)
        close(refused.read)
        expect("session: a refused request left state behind", sessionDirectories().isEmpty && !context.busy)
        log = logText()
        expect("session: the refusal was not logged with its line", log.contains(": configuration refused by the policy at line 2"))
        expect("session: the log repeats configuration text or control characters", !log.contains("secret-hook") && !log.contains("ikev2") && !log.contains("\u{1B}"))
        expect("session: a missing engine was not logged", log.contains(": the packaged wireguard client is missing"))

        // A supervisor that fails: the code is 1, its error line still reaches the client.
        let failing = makePipe()
        let failed = Session(uid: uid, context: context)
        expect("session: the failing session did not start", start(failed, "openvpn", "client\nverb 9\n", output: failing.write) == "")
        close(failing.write)
        expect("session: the supervisor's error did not reach the client", readAll(failing.read).hasSuffix("failed\tthe engine failed\n"))
        close(failing.read)
        expect("session: a failed supervisor was not reported as exit code 1", stop(failed) == 1)
        expect("session: the real exit status is not in the log", logText().contains(": supervisor exited with status 7"))

        // A client that never reads must not keep the session from stopping.
        let stalled = makePipe()
        let flooding = Session(uid: uid, context: context)
        expect("session: the flooding session did not start", start(flooding, "openvpn", "client\nmute 7\n", output: stalled.write) == "")
        Thread.sleep(forTimeInterval: 1.5)
        expect("session: stop was blocked by a client that does not read", stop(flooding) == 0)
        close(stalled.write)
        let delivered = readAll(stalled.read).split(separator: "\n")
        close(stalled.read)
        expect("session: nothing reached the stalled client's pipe before it filled", delivered.first?.hasPrefix("started openvpn") == true)
        expect("session: a partial line reached the client", delivered.allSatisfy { $0.hasPrefix("started ") || $0.hasPrefix("profile lines: ") || $0.hasPrefix("Connecting to VPN, attempt ") || $0 == "Connected" || $0 == "stopping" })
        let waited = Date().addingTimeInterval(5)
        while !logText().contains("status lines were not delivered"), Date() < waited { Thread.sleep(forTimeInterval: 0.05) }
        expect("session: dropped status lines were not logged", logText().contains("status lines were not delivered to a slow or closed client"))
        expect("session: state was left behind", sessionDirectories().isEmpty && !context.busy)
    }

    // MARK: Logins

    static func refusal(_ bytes: Data) -> String? {
        do {
            _ = try checkedCredentials(bytes)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    static func loginsAreChecked(_ scratch: URL) {
        let accepted: [(String, String)] = [
            ("name\nsecret\n", "name\nsecret\n"),
            ("name\nsecret", "name\nsecret\n"),
            ("first last\n p\u{E4}ss \u{1F511} w#rd; \n", "first last\n p\u{E4}ss \u{1F511} w#rd; \n"),
            (String(repeating: "u", count: 255) + "\n" + String(repeating: "p", count: 255) + "\n", String(repeating: "u", count: 255) + "\n" + String(repeating: "p", count: 255) + "\n"),
        ]
        for (input, expected) in accepted {
            let result = try? checkedCredentials(Data(input.utf8))
            expect("login: a valid login of \(input.utf8.count) bytes was refused or changed", result == Data(expected.utf8))
        }
        let pair = "The VPN login must be a username and a password."
        let long = "The VPN login is too long."
        let characters = "The VPN login contains characters that cannot be used."
        let refused: [(String, Data, String)] = [
            ("nothing", Data(), pair),
            ("one line", Data("name\n".utf8), pair),
            ("one line without end", Data("name".utf8), pair),
            ("empty username", Data("\nsecret\n".utf8), pair),
            ("empty password", Data("name\n\n".utf8), pair),
            ("three lines", Data("name\nsecret\nmore\n".utf8), pair),
            ("blank third line", Data("name\nsecret\n\n".utf8), pair),
            ("carriage returns", Data("name\r\nsecret\r\n".utf8), characters),
            ("tab", Data("name\nsec\tret\n".utf8), characters),
            ("escape", Data("name\nsec\u{1B}[2Jret\n".utf8), characters),
            ("NUL", Data([110, 0, 10, 115, 10]), characters),
            ("DEL", Data("name\nsec\u{7F}ret\n".utf8), characters),
            ("C1 control", Data("name\nsec\u{85}ret\n".utf8), characters),
            ("invalid UTF-8", Data([110, 10, 0xFF, 0xFE, 10]), characters),
            ("username of 256 bytes", Data((String(repeating: "u", count: 256) + "\np\n").utf8), long),
            ("password of 256 bytes", Data(("u\n" + String(repeating: "p", count: 256) + "\n").utf8), long),
            ("a megabyte", Data(repeating: 97, count: 1_000_000), long),
        ]
        for (label, bytes, expected) in refused {
            let answer = refusal(bytes)
            expect("login: \(label) gave \(answer ?? "no refusal")", answer == expected)
        }
        // A refusal never repeats what was sent.
        expect("login: a refusal repeats the login", refusal(Data("name\nhunter2\nmore\n".utf8))?.contains("hunter2") == false)

        // The file the service writes for OpenVPN.
        let file = scratch.appendingPathComponent("private-login")
        let previous = umask(0)
        defer { umask(previous) }
        do {
            try writePrivateFile(Data("name\nsecret\n".utf8), to: file)
            let mode = ((try? FileManager.default.attributesOfItem(atPath: file.path))?[.posixPermissions] as? NSNumber)?.intValue
            expect("login: the file mode is \(String(mode ?? -1, radix: 8)), not 600", mode == 0o600)
            expect("login: the file does not hold what was written", (try? Data(contentsOf: file)) == Data("name\nsecret\n".utf8))
        } catch {
            expect("login: the private file could not be written: \(error)", false)
        }
        expect("login: an existing file was overwritten", (try? writePrivateFile(Data("x".utf8), to: file)) == nil)
        let link = scratch.appendingPathComponent("private-link")
        let target = scratch.appendingPathComponent("private-target")
        try? FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        expect("login: a symbolic link was followed", (try? writePrivateFile(Data("x".utf8), to: link)) == nil && !FileManager.default.fileExists(atPath: target.path))
    }

    static func sessionsKeepTheLoginPrivate(_ scratch: URL) {
        let files = FileManager.default
        let runtime = scratch.appendingPathComponent("login-runtime")
        let run = scratch.appendingPathComponent("login-run")
        try! files.createDirectory(at: runtime.appendingPathComponent("bin"), withIntermediateDirectories: true)
        try! files.createDirectory(at: run, withIntermediateDirectories: true)
        try! Data(standInSupervisor.utf8).write(to: runtime.appendingPathComponent("tunnel.sh"))
        for engine in ["bin/openvpn", "bin/wg-quick"] {
            try! Data("#!/bin/bash\n".utf8).write(to: runtime.appendingPathComponent(engine))
            try! files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: runtime.appendingPathComponent(engine).path)
        }
        let logPath = scratch.appendingPathComponent("login.log").path
        let context = ServiceContext(runtime: runtime, run: run, log: ServiceLog(path: logPath))
        func logText() -> String { (try? String(contentsOfFile: logPath, encoding: .utf8)) ?? "" }
        func leftovers() -> [String] { (try? files.contentsOfDirectory(atPath: run.path)) ?? [] }
        let uid = getuid()
        let secret = "correct horse \u{1F40E} battery"
        let profile = "client\nauth-user-pass\n"

        // The login becomes a root-only file next to the configuration and its path the
        // seventh argument of the supervisor. Nothing else carries it.
        let client = makePipe()
        let session = Session(uid: uid, context: context)
        expect("login session: not started", start(session, "openvpn", profile, credentials: "office-user\n" + secret, output: client.write) == "")
        close(client.write)
        expect("login session: the supervisor did not get seven arguments", readLine(client.read).hasPrefix("started openvpn arguments=7 "))
        expect("login session: the login file is not private or not in the session directory",
               readLine(client.read) == "login file=login directory=same mode=600 directory-mode=700 lines=2")
        expect("login session: stop was not honoured", stop(session) == 0)
        let rest = readAll(client.read)
        close(client.read)
        let seen = try? Data(contentsOf: runtime.appendingPathComponent("login-seen"))
        expect("login session: the supervisor did not find the login as two lines", seen == Data(("office-user\n" + secret + "\n").utf8))
        expect("login session: the login reached the client's status channel", !rest.contains(secret) && !rest.contains("office-user"))
        expect("login session: the session directory with the login was left behind: \(leftovers())", leftovers().isEmpty)
        expect("login session: the log does not say that a login was supplied", logText().contains(": login supplied by the client"))

        // Refusals: nothing is written, nothing is started, and the log stays silent
        // about the content.
        let refused = makePipe()
        func expectRefusal(_ label: String, _ kind: String, _ text: String, login: String, _ expected: String) {
            let candidate = Session(uid: uid, context: context)
            let answer = start(candidate, kind, text, credentials: login, output: refused.write)
            expect("login session: " + label + " gave \(answer ?? "no answer")", answer == expected)
            // A login that was wrongly accepted started a session: end it, or the checks below wait for ever.
            if answer == "" { _ = stop(candidate) }
        }
        expectRefusal("three lines", "openvpn", profile, login: "office-user\n" + secret + "\nmore\n", "The VPN login must be a username and a password.")
        expectRefusal("an empty login", "openvpn", profile, login: "", "The VPN login must be a username and a password.")
        expectRefusal("a login for WireGuard", "wireguard", "[Interface]\nAddress = 10.0.0.2/32\n", login: "office-user\n" + secret + "\n", "Only an OpenVPN profile can be started with a login.")
        close(refused.write)
        expect("login session: a refused request wrote to the client or kept its descriptor", readAll(refused.read).isEmpty)
        close(refused.read)
        expect("login session: a refused login left state behind: \(leftovers())", leftovers().isEmpty && !context.busy)
        let log = logText()
        expect("login session: refusals were not logged", log.components(separatedBy: ": login refused (").count == 4)
        expect("login session: the log holds part of a login", !log.contains(secret) && !log.contains("horse") && !log.contains("office-user"))

        // A supervisor that fails at once (here: it is missing) must not leave the login behind.
        try! files.removeItem(at: runtime.appendingPathComponent("tunnel.sh"))
        let failing = makePipe()
        let failed = Session(uid: uid, context: context)
        expect("login session: the failing session did not start", start(failed, "openvpn", profile, credentials: "office-user\n" + secret + "\n", output: failing.write) == "")
        close(failing.write)
        expect("login session: a missing supervisor was not reported as exit code 1", stop(failed) == 1)
        close(failing.read)
        expect("login session: a failed supervisor left the login behind: \(leftovers())", leftovers().isEmpty && !context.busy)
    }
}
