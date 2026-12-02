import Foundation

// The TCP check of a protected port, as the app runs it for the door monitors.
// Resources/session.sh runs the same command for a VPN profile; a test compares the
// two. Foundation only, so that Tests/LifecycleCheck.swift can compile this file.

enum PortProbe {
    static let executable = "/usr/bin/nc"

    /// The longest the whole check may take. The connection attempt has its own limit
    /// of one second; looking a name up has none.
    static let limit: TimeInterval = 5

    /// `-G` is the connection timeout of macOS nc. `-w` alone does not limit the
    /// attempt: a firewall that drops packets, which is what a closed knock port looks
    /// like, would hold the check for 75 seconds.
    static func arguments(host: String, port: Int) -> [String] {
        ["-zv", "-G", "1", "-w", "1", host, String(port)]
    }

    enum Outcome: Equatable {
        case open
        /// Closed, filtered or unreachable: nothing answered.
        case closed
        /// The host name is not known. Without a network every name is.
        case unresolved
        /// The check itself could not run: nc is missing or refused its arguments.
        case unusable
    }

    /// The exit status a process ended with when the check was stopped at its limit.
    static let stoppedAtLimit: Int32 = 128 + SIGTERM

    /// Reads what nc reported. It exits 1 for every failure, so only its message tells
    /// an unknown name from a closed port.
    static func outcome(exit: Int32, output: String) -> Outcome {
        switch exit {
        case 0:
            return .open
        case 1:
            if output.contains("getaddrinfo") { return .unresolved }
            if output.contains("port range not valid") { return .unusable }
            return .closed
        case stoppedAtLimit:
            return .closed
        default:
            return .unusable
        }
    }
}
