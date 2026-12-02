import Foundation
import Darwin

/// Ends the session with a reason for the user: a "failed" status line, which
/// Resources/relay.sh hands to session.sh.
func fail(_ message: String) -> Never {
    print(failedStatusLine(message))
    fflush(stdout)
    exit(1)
}

func serviceConnection() -> NSXPCConnection {
    let connection = NSXPCConnection(machServiceName: "local.varcovpn.tunnelservice", options: .privileged)
    connection.remoteObjectInterface = NSXPCInterface(with: TunnelControl.self)
    connection.resume()
    return connection
}

/// `vpn-launch service-version`: prints the version the service answers with. The
/// service pins the code hash of this program, so an answer also says that the
/// installed service accepts this copy of VARCO. Without one the exit status is
/// `serviceRefusedExit` and nothing is printed.
func askServiceVersion() -> Never {
    let connection = serviceConnection()
    var answer: String?
    let proxy = connection.synchronousRemoteObjectProxyWithErrorHandler { _ in }
    (proxy as? TunnelControl)?.version { answer = $0 }
    connection.invalidate()
    guard let answer else { exit(serviceRefusedExit) }
    print(answer)
    exit(0)
}

let args = CommandLine.arguments
if args.count == 2, args[1] == serviceVersionRequest { askServiceVersion() }
guard args.count == 4 else { fail("Invalid VPN launch request.") }
let kind = args[1]
let dir = URL(fileURLWithPath: args[3], isDirectory: true)
let stop = dir.appendingPathComponent("stop")
let fm = FileManager.default
let config: Data
do {
    config = try launchConfiguration(kind: kind, profile: URL(fileURLWithPath: args[2]), session: dir)
} catch let error as CompanionFileError {
    fail(error.localizedDescription)
} catch {
    fail("Could not read the configuration or a referenced certificate or key.")
}
// The app marks a session that has a login and writes the login to the standard input
// of session.sh, which hands that descriptor to this process only. It is never an
// argument, an environment variable or a file of the user.
var login: Data?
if kind == "openvpn", fm.fileExists(atPath: dir.appendingPathComponent("auth-request").path) {
    guard let received = readLogin(from: STDIN_FILENO) else {
        fail("The VPN login did not reach the VPN service. Quit and reopen VARCO, then connect again.")
    }
    login = received
}
let connection = serviceConnection()
guard let remote = connection.synchronousRemoteObjectProxyWithErrorHandler({ _ in
    fail("Cannot reach the approved VARCO service. Check its status in Settings.")
}) as? TunnelControl else { fail("Cannot open the VPN service.") }
remote.start(kind, configuration: config, credentials: login,
             output: .standardOutput) { message in if !message.isEmpty { fail(message) } }
// This process stays for the whole session: it must not keep the login.
let loginBytes = login?.count ?? 0
login?.resetBytes(in: 0..<loginBytes)
login = nil
while true {
    var result: Int32 = -1
    remote.poll(fm.fileExists(atPath: stop.path) || !fm.fileExists(atPath: dir.path)) { result = $0 }
    if result >= 0 { connection.invalidate(); exit(result) }
    sleep(1)
}
