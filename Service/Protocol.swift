import Foundation

@objc protocol TunnelControl {
    /// `credentials` is the login of an OpenVPN session ("username\npassword\n"), or nil
    /// when the profile needs none. The service validates it (Service/Credentials.swift)
    /// and keeps it in a root-only file for as long as the tunnel runs.
    func start(_ kind: String, configuration: Data, credentials: Data?, output: FileHandle,
               withReply reply: @escaping (String) -> Void)
    func poll(_ stop: Bool, withReply reply: @escaping (Int32) -> Void)
    /// The version the service was built as: the one of the app it was packaged with.
    /// It changes nothing. A client the service does not accept never gets an answer,
    /// which is how the app learns that it and the service are from different builds.
    func version(withReply reply: @escaping (String) -> Void)
}

/// `vpn-launch service-version` asks for that version, prints it and exits 0.
let serviceVersionRequest = "service-version"

/// Its exit status when the service did not take the call: it is not running, or it
/// pins another client than this one.
let serviceRefusedExit: Int32 = 3

// The `output` descriptor carries status lines for the user's session, in the format
// described at the top of Resources/relay.sh: code<TAB>text[<TAB>detail]. The
// supervisor writes them through the service. The client prints one itself only to
// end a session with an error, its own or one the service replied with.

/// How a status line that reports the failure of the session begins.
let failedStatusPrefix = "failed\t"

/// The status line for a failure. The reason is kept on one line and in one field.
func failedStatusLine(_ reason: String) -> String {
    let separators = CharacterSet.newlines.union(CharacterSet(charactersIn: "\t"))
    let words = reason.components(separatedBy: separators).filter { !$0.isEmpty }
    return failedStatusPrefix + words.joined(separator: " ")
}
