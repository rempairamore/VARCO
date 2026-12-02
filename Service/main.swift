import Foundation
import Darwin
import SystemConfiguration

// Build.command generates `serviceVersion` from Info.plist, next to `clientRequirement`.
let context = ServiceContext(version: serviceVersion)

final class Service: NSObject, NSXPCListenerDelegate {
    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        var console: uid_t = 0
        _ = SCDynamicStoreCopyConsoleUser(nil, &console, nil)
        guard console != 0, connection.effectiveUserIdentifier == console else {
            context.log.write("connection refused: uid " + String(connection.effectiveUserIdentifier) + " is not the console user")
            return false
        }
        let session = Session(uid: console, context: context)
        connection.exportedInterface = NSXPCInterface(with: TunnelControl.self)
        connection.exportedObject = session
        connection.invalidationHandler = { context.queue.async { session.invalidated = true; session.cancel() } }
        connection.resume()
        return true
    }
}

// The service writes status lines to a descriptor owned by the client. A client that
// went away must surface as an error on that write, not end the service.
signal(SIGPIPE, SIG_IGN)
context.log.write("service started, version " + context.version + " (" + context.packagedEngines() + ")")
// No session can be running yet, so anything a killed supervisor left is stale.
for action in removeStaleTunnelState(run: context.run) { context.log.write(action) }
let service = Service()
let listener = NSXPCListener(machServiceName: "local.varcovpn.tunnelservice")
listener.setConnectionCodeSigningRequirement(clientRequirement)
listener.delegate = service
listener.resume()
RunLoop.main.run()
