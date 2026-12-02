import Foundation
import Darwin
import CryptoKit

/// What the service runs and where it keeps its state. The installed service uses the
/// defaults; the checks point it at a scratch directory.
final class ServiceContext {
    let runtime: URL
    let run: URL
    let log: ServiceLog
    /// The version this service was built as, such as "0.7.3 (17)". Build.command
    /// takes it from Info.plist, so it is the version of the app in the same package.
    let version: String
    /// Serialises every change to session state.
    let queue = DispatchQueue(label: "local.varcovpn.tunnelservice.sessions")
    /// The service owns one tunnel at a time.
    var busy = false

    init(runtime: URL = URL(fileURLWithPath: "/Library/PrivilegedHelperTools/local.varcovpn.runtime", isDirectory: true),
         run: URL = URL(fileURLWithPath: "/private/var/run", isDirectory: true),
         log: ServiceLog = ServiceLog(),
         version: String = "") {
        self.runtime = runtime
        self.run = run
        self.log = log
        self.version = version
    }

    /// What the installed package says root runs, for the first line of the log.
    func packagedEngines() -> String {
        guard let data = try? Data(contentsOf: runtime.appendingPathComponent("manifest.json")),
              let manifest = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let engines = manifest["engines"] as? [[String: Any]] else { return "no manifest" }
        let names = engines.compactMap { engine -> String? in
            guard let formula = engine["formula"] as? String else { return nil }
            return formula + " " + ((engine["version"] as? String) ?? "?")
        }
        return names.isEmpty ? "no engines" : names.joined(separator: ", ")
    }
}

/// A short, non-reversible label that lets two log entries be matched to the same
/// configuration without recording any of it.
func fingerprint(_ data: Data) -> String {
    SHA256.hash(data: data).prefix(6).map { String(format: "%02x", $0) }.joined()
}

/// One client connection. It may start one supervisor (tunnel.sh) and stop it again.
final class Session: NSObject, TunnelControl {
    let uid: uid_t
    let context: ServiceContext
    var process: Process?
    var directory: URL?
    var exitCode: Int32 = 1
    var invalidated = false
    var polls = 0

    init(uid: uid_t, context: ServiceContext) {
        self.uid = uid
        self.context = context
    }

    func cancel() {
        if let directory { try? Data().write(to: directory.appendingPathComponent("stop")) }
    }

    func start(_ kind: String, configuration: Data, credentials: Data?, output: FileHandle,
               withReply reply: @escaping (String) -> Void) {
        let context = self.context
        let log = context.log
        let runtime = context.runtime
        context.queue.async {
            guard !self.invalidated, !context.busy, self.process == nil else { reply("Another VPN session is active."); return }
            let name = UUID().uuidString
            let tag = "session " + String(name.prefix(8))
            let dir = context.run.appendingPathComponent("varco-session-" + name)
            // The pin and the console-user check say who is asking. Only the policy
            // decides what root runs, so every request is recorded before it is judged.
            let label = ["openvpn", "wireguard"].contains(kind) ? kind : "unknown type"
            log.trim()
            log.write(tag + ": start requested by uid " + String(self.uid) + " (" + label + ", configuration " + fingerprint(configuration) + ")")
            let bytes: Data
            do {
                bytes = try checkedConfiguration(configuration, kind: kind)
            } catch {
                // The message may quote a word of the configuration. Log only where it was.
                let place = (error as? PolicyError)?.line.map { " at line " + String($0) } ?? ""
                log.write(tag + ": configuration refused by the policy" + place)
                reply(error.localizedDescription)
                return
            }
            // The login is checked like the configuration: nothing unchecked reaches a file
            // that root hands to the VPN client. The log never says more than "refused".
            var login: Data?
            if let credentials {
                guard kind == "openvpn" else {
                    log.write(tag + ": login refused (only OpenVPN takes one)")
                    reply("Only an OpenVPN profile can be started with a login.")
                    return
                }
                do {
                    login = try checkedCredentials(credentials)
                } catch {
                    log.write(tag + ": login refused (not a username and a password within the limits)")
                    reply(error.localizedDescription)
                    return
                }
            }
            // Whatever happens next, the checked copy does not stay in memory.
            defer {
                let count = login?.count ?? 0
                login?.resetBytes(in: 0..<count)
            }
            let engine = runtime.appendingPathComponent(kind == "openvpn" ? "bin/openvpn" : "bin/wg-quick")
            guard FileManager.default.isExecutableFile(atPath: engine.path) else {
                log.write(tag + ": the packaged " + label + " client is missing")
                // The words the app uses for the same finding (Model.availabilityIssue).
                let name = kind == "openvpn" ? "OpenVPN" : "WireGuard"
                reply("The installed VARCO does not include " + name + ". Install it with Homebrew, then build and install VARCO again.")
                return
            }
            // The supervisor writes status lines to a pipe the service drains; see StatusForwarder.
            var ends: [Int32] = [-1, -1]
            let client = dup(output.fileDescriptor)
            // Only a pipe: the forwarder relies on poll() saying that a write will not
            // block, which a socket (with a low send watermark) does not promise. A
            // client that never reads could then hold the tunnel up for good.
            var info = stat()
            guard client >= 0, fstat(client, &info) == 0, (info.st_mode & S_IFMT) == S_IFIFO else {
                if client >= 0 { close(client) }
                log.write(tag + ": refused a status channel that is not a pipe")
                reply("The VPN service accepts its status channel only as a pipe.")
                return
            }
            guard pipe(&ends) == 0 else {
                close(client)
                log.write(tag + ": could not create the status channel")
                reply("The VPN service could not create its status channel.")
                return
            }
            let forwarder = StatusForwarder(source: ends[0], destination: client)
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                let config = dir.appendingPathComponent(kind == "openvpn" ? "profile.ovpn" : "profile.conf")
                try bytes.write(to: config)
                var arguments = [runtime.appendingPathComponent("tunnel.sh").path, kind, config.path, runtime.path, engine.path,
                                 runtime.appendingPathComponent("bin/wg").path, dir.appendingPathComponent("stop").path]
                if let login {
                    // The login lives in the session directory, which only root can enter and
                    // which goes when the supervisor exits or this start fails. OpenVPN reads
                    // it again when it has to authenticate anew, so it stays for the session.
                    let file = dir.appendingPathComponent("login")
                    try writePrivateFile(login, to: file)
                    arguments.append(file.path)
                    log.write(tag + ": login supplied by the client")
                }
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/bin/bash")
                p.arguments = arguments
                // A fixed environment: nothing here may point into a user-writable tree.
                p.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": "/var/root", "USER": "root", "LOGNAME": "root", "LC_ALL": "C",
                                 "VARCO_SERVICE_PID": String(getpid()), "OPENSSL_CONF": "/dev/null", "OPENSSL_MODULES": runtime.appendingPathComponent("modules").path,
                                 "OPENSSL_ENGINES": runtime.appendingPathComponent("engines").path]
                p.standardOutput = FileHandle(fileDescriptor: ends[1], closeOnDealloc: false)
                p.standardInput = FileHandle.nullDevice
                // Diagnostics of the supervisor and of wg-quick go to the service log.
                p.standardError = log.descriptorForChild() ?? FileHandle.nullDevice
                p.terminationHandler = { child in context.queue.async {
                    self.exitCode = child.terminationStatus == 0 ? 0 : 1
                    self.process = nil
                    self.directory = nil
                    try? FileManager.default.removeItem(at: dir)
                    context.busy = false
                    log.write(tag + ": supervisor exited with status " + String(child.terminationStatus))
                    forwarder.finish(within: 3)
                } }
                try p.run()
                context.busy = true
                self.process = p
                self.directory = dir
                // Only the supervisor may hold the writing end, or the forwarder never sees it close.
                close(ends[1])
                Thread.detachNewThread {
                    forwarder.run()
                    if forwarder.dropped > 0 {
                        log.write(tag + ": " + String(forwarder.dropped) + " status lines were not delivered to a slow or closed client")
                    }
                }
                log.write(tag + ": supervisor started")
                reply("")
            } catch {
                close(ends[1])
                forwarder.abandon()
                try? FileManager.default.removeItem(at: dir)
                log.write(tag + ": could not start the supervisor")
                reply(error.localizedDescription)
            }
        }
    }

    /// Answers with the version of the service. It reads and changes nothing, so it is
    /// answered at once, whatever a session is doing.
    func version(withReply reply: @escaping (String) -> Void) {
        reply(context.version)
    }

    func poll(_ stop: Bool, withReply reply: @escaping (Int32) -> Void) {
        context.queue.async {
            if stop { self.cancel() }
            // A session can last for days: keep the log bounded while it runs.
            self.polls += 1
            if self.polls % 60 == 0 { self.context.log.trim() }
            reply(self.process == nil ? self.exitCode : -1)
        }
    }
}
