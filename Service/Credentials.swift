import Foundation
import Darwin

/// Why the service refused a login. The message never repeats any part of it.
struct CredentialError: LocalizedError, Equatable {
    let reason: String
    var errorDescription: String? { reason }
}

enum LoginLimits {
    /// Bytes of UTF-8 in the username and in the password. The app applies the same limit.
    static let maximumField = 255
    /// Two fields and their line ends.
    static let maximumBytes = 2 * maximumField + 2
}

/// Checks the login a client sent for an OpenVPN session and returns it in the form
/// OpenVPN reads from a file: the username and the password, one line each.
///
/// Accepted: exactly two non-empty lines of valid UTF-8 without control characters,
/// each within `LoginLimits.maximumField` bytes. The line end after the password is
/// optional. Anything else is refused: a third line would be ignored by OpenVPN, and
/// a control character has no place in a login.
func checkedCredentials(_ data: Data) throws -> Data {
    guard data.count <= LoginLimits.maximumBytes else {
        throw CredentialError(reason: "The VPN login is too long.")
    }
    var fields = data.split(separator: 10, omittingEmptySubsequences: false)
    // "name\npassword\n" splits into the two fields and an empty tail.
    if fields.count == 3, fields[2].isEmpty { fields.removeLast() }
    guard fields.count == 2 else {
        throw CredentialError(reason: "The VPN login must be a username and a password.")
    }
    var result = Data()
    for field in fields {
        guard !field.isEmpty else {
            throw CredentialError(reason: "The VPN login must be a username and a password.")
        }
        guard field.count <= LoginLimits.maximumField else {
            throw CredentialError(reason: "The VPN login is too long.")
        }
        guard let text = String(data: Data(field), encoding: .utf8), !text.unicodeScalars.contains(where: isControl) else {
            throw CredentialError(reason: "The VPN login contains characters that cannot be used.")
        }
        result.append(field)
        result.append(10)
    }
    return result
}

/// C0 controls (this includes a carriage return), DEL and the C1 controls.
private func isControl(_ scalar: Unicode.Scalar) -> Bool {
    scalar.value < 0x20 || (0x7F...0x9F).contains(scalar.value)
}

/// Creates `url` readable by its owner only and writes `data` to it. The file must not
/// exist yet, and a symbolic link in its place is not followed.
func writePrivateFile(_ data: Data, to url: URL) throws {
    let descriptor = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard descriptor >= 0 else {
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
    defer { close(descriptor) }
    // The mode given to open(2) is subject to the umask; this one is not.
    guard fchmod(descriptor, 0o600) == 0 else {
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
    var offset = 0
    while offset < data.count {
        let written = data.withUnsafeBytes { buffer in
            Darwin.write(descriptor, buffer.baseAddress! + offset, buffer.count - offset)
        }
        if written < 0 && errno == EINTR { continue }
        guard written > 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        offset += written
    }
}
