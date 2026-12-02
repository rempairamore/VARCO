import Foundation
import Darwin

// What vpn-launch does before it talks to the service, kept out of main.swift so that
// Tests/ClientCheck.swift can run it.

/// The directory against which relative file names in an OpenVPN profile are resolved:
/// the one the app recorded in `configuration-base` when the profile is its private copy
/// of an imported file, otherwise the directory of the profile itself.
func companionBase(profile: URL, session: URL) -> URL {
    let recorded = session.appendingPathComponent("configuration-base")
    if let path = try? String(contentsOf: recorded, encoding: .utf8) {
        return URL(fileURLWithPath: path)
    }
    return profile.deletingLastPathComponent()
}

/// The configuration to send to the service. Everything is read here, as the requesting
/// user, before the privilege boundary: the profile and, for OpenVPN, the certificates
/// and keys it names.
func launchConfiguration(kind: String, profile: URL, session: URL) throws -> Data {
    let text = try String(contentsOf: profile, encoding: .utf8)
    let base = companionBase(profile: profile, session: session)
    // The app checks a configuration with this same function before it stores it.
    return Data(try configurationForService(text, kind: kind, relativeTo: base).text.utf8)
}

/// Reads the login the app wrote to the descriptor that session.sh passed down: a
/// username line and a password line.
///
/// Reading stops after the second line end or at the end of the input, so it does not
/// depend on the writer closing its end. Returns nil when nothing arrives within
/// `seconds`, when the input is empty, or when it exceeds `limit` bytes. Whether the
/// bytes are an acceptable login is for the service to decide.
func readLogin(from descriptor: Int32, limit: Int = 16 * 1024, within seconds: TimeInterval = 5) -> Data? {
    let deadline = Date().addingTimeInterval(seconds)
    var login = Data()
    // One allocation, so that growing never leaves a partial copy somewhere else.
    login.reserveCapacity(limit + 1024)
    var buffer = [UInt8](repeating: 0, count: 1024)
    // The buffer held part of the login: do not leave it behind.
    defer { buffer.withUnsafeMutableBytes { _ = memset_s($0.baseAddress, $0.count, 0, $0.count) } }
    while login.filter({ $0 == 10 }).count < 2 {
        let remaining = deadline.timeIntervalSinceNow
        guard remaining > 0 else { return nil }
        var state = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
        let ready = poll(&state, 1, Int32(min(remaining * 1000, 1000).rounded(.up)))
        if ready < 0 && errno != EINTR { return nil }
        if ready <= 0 { continue }
        let count = read(descriptor, &buffer, buffer.count)
        if count < 0 && errno == EINTR { continue }
        if count < 0 { return nil }
        if count == 0 { break }
        login.append(contentsOf: buffer[0..<count])
        guard login.count <= limit else {
            login.resetBytes(in: 0..<login.count)
            return nil
        }
    }
    return login.isEmpty ? nil : login
}
