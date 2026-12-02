import Foundation

// Foundation only: vpn-launch and the app both compile this file. vpn-launch uses it to
// build what it sends to the service; the app uses it to check a configuration, when
// it is imported or edited, against exactly that text.

/// A file named by an OpenVPN directive could not be read. The message names the
/// directive and its line, never the path.
struct CompanionFileError: LocalizedError, Equatable {
    /// The directive in lower case, for example "ca".
    let directive: String
    /// 1-based line of the directive in the text that was passed in.
    let line: Int
    var errorDescription: String? {
        "Line " + String(line) + ": the file named by \"" + directive + "\" could not be read."
    }
}

/// The OpenVPN directives whose file VARCO reads as the user and puts into the
/// configuration, because the service accepts no directive that names a file.
let companionDirectives = ["ca", "cert", "key", "tls-auth", "tls-crypt", "tls-crypt-v2", "extra-certs"]

/// A line of a profile that was replaced by the content of the file it names.
struct InlinedCompanion: Equatable {
    /// The directive in lower case, for example "ca".
    let directive: String
    /// 1-based line of the directive in the text that was passed in.
    let line: Int
    /// How many lines the replacement is longer than the one line it replaced.
    let addedLines: Int
}

/// A configuration as vpn-launch sends it to the service, and where its lines came from.
struct InlinedConfiguration: Equatable {
    let text: String
    /// In the order of the text.
    let companions: [InlinedCompanion]

    /// The line of the original text that line `sent` of `text` came from, and the
    /// directive of the file it was read from when it is not a line of the original.
    /// The service numbers the lines of what it was sent; the user reads the original.
    func origin(ofLine sent: Int) -> (line: Int, companion: String?) {
        var shift = 0
        for companion in companions {
            let first = companion.line + shift
            if sent < first { break }
            if sent <= first + companion.addedLines { return (companion.line, companion.directive) }
            shift += companion.addedLines
        }
        return (sent - shift, nil)
    }
}

/// What vpn-launch sends to the service for a profile: an OpenVPN configuration with
/// the files it names put inline, a WireGuard configuration as it is. `kind` is the
/// name the service knows the engine by.
func configurationForService(_ original: String, kind: String, relativeTo base: URL) throws -> InlinedConfiguration {
    // The service ignores a byte order mark. Without it here too, a directive on the
    // first line is found whether the file has one or not; the line numbers stay.
    var text = original
    if text.unicodeScalars.first == "\u{FEFF}" {
        text = String(String.UnicodeScalarView(text.unicodeScalars.dropFirst()))
    }
    guard kind == "openvpn" else { return InlinedConfiguration(text: text, companions: []) }
    return try inlinedConfiguration(of: text, relativeTo: base)
}

/// Replaces every `ca`, `cert`, `key`, `tls-auth`, `tls-crypt`, `tls-crypt-v2` and
/// `extra-certs` line that names a file with the inline block OpenVPN accepts in its place.
///
/// The file name may be bare, in double quotes or in single quotes, and a relative one
/// is resolved against `base`. `tls-auth file 1` also yields `key-direction 1`. A
/// trailing `#` or `;` comment on the line is dropped. Everything else is returned
/// unchanged. Throws `CompanionFileError` for a file that cannot be read as UTF-8 text.
/// The result also lists the lines that were replaced.
func inlinedConfiguration(of text: String, relativeTo base: URL) throws -> InlinedConfiguration {
    let names = companionDirectives.joined(separator: "|")
    let pattern = #"(?im)^[ \t]*("# + names + #")[ \t]+(?:"([^"\r\n]+)"|'([^'\r\n]+)'|([^\s#;]+))(?:[ \t]+([01]))?[ \t]*(?:[#;][^\r\n]*)?\r?$"#
    let regex = try NSRegularExpression(pattern: pattern)
    let original = text as NSString
    let result = NSMutableString(string: text)
    let directory = base.appendingPathComponent("", isDirectory: true)
    // Read in the order of the text, so that the first unreadable file is the one reported.
    var replacements: [(range: NSRange, text: String)] = []
    var companions: [InlinedCompanion] = []
    for match in regex.matches(in: text, range: NSRange(location: 0, length: original.length)) {
        let option = original.substring(with: match.range(at: 1)).lowercased()
        guard let capture = (2...4).map({ match.range(at: $0) }).first(where: { $0.location != NSNotFound }) else { continue }
        let filename = original.substring(with: capture)
        let file = URL(fileURLWithPath: filename, relativeTo: directory)
        let line = lineNumber(of: match.range.location, in: original)
        guard let data = try? String(contentsOf: file, encoding: .utf8) else {
            throw CompanionFileError(directive: option, line: line)
        }
        var replacement = "<" + option + ">\n" + data + "\n</" + option + ">"
        if match.range(at: 5).location != NSNotFound {
            replacement += "\nkey-direction " + original.substring(with: match.range(at: 5))
        }
        replacements.append((match.range, replacement))
        // The match is within one line, so every line end of the replacement is new.
        let added = replacement.utf8.filter { $0 == 10 }.count
        companions.append(InlinedCompanion(directive: option, line: line, addedLines: added))
    }
    // Replace from the end, so that the ranges of the earlier matches stay valid.
    for replacement in replacements.reversed() {
        result.replaceCharacters(in: replacement.range, with: replacement.text)
    }
    return InlinedConfiguration(text: result as String, companions: companions)
}

/// 1-based number of the line that holds the UTF-16 offset `location`.
private func lineNumber(of location: Int, in text: NSString) -> Int {
    var line = 1
    var index = 0
    while index < location {
        if text.character(at: index) == 10 { line += 1 }
        index += 1
    }
    return line
}
