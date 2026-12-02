import Foundation

// The app's check of a VPN configuration. It has no rules of its own: it builds the text
// vpn-launch would send (Service/Companions.swift) and gives it to the policy of the
// service (Service/Policy.swift), both compiled into the app. What passes here is what
// the service accepts on Connect. Foundation only, so Tests/ProfileCheck.swift runs it.

/// Why a configuration cannot be used, with the line of the text the user sees.
struct ConfigurationProblem: LocalizedError, Equatable {
    /// 1-based line of the configuration as stored and edited, when the problem has one.
    let line: Int?
    /// Set when the problem is in the file that this directive names on `line`.
    let companion: String?
    let reason: String

    var errorDescription: String? {
        guard let line else { return reason }
        if let companion {
            return "Line " + String(line) + ", in the file named by \"" + companion + "\": " + reason
        }
        return "Line " + String(line) + ": " + reason
    }
}

enum ConfigurationCheck {
    /// The file name extensions an import accepts.
    static let importableExtensions = ["ovpn", "conf"]

    /// Checks a configuration the way Connect will: the files an OpenVPN profile names
    /// are read from `folder` and put inline as vpn-launch does, then the result goes
    /// through the policy of the service. Throws `ConfigurationProblem`.
    static func verify(_ text: String, kind: Kind, companions folder: URL) throws {
        guard kind != .door else { return }
        let sent: InlinedConfiguration
        do {
            sent = try configurationForService(text, kind: kind.rawValue, relativeTo: folder)
        } catch let error as CompanionFileError {
            let place = (folder.path as NSString).abbreviatingWithTildeInPath
            throw ConfigurationProblem(line: error.line, companion: nil,
                reason: "the file named by \"" + error.directive + "\" is missing or cannot be read. A name without a folder is looked up in " + place + ".")
        }
        do {
            _ = try checkedConfiguration(Data(sent.text.utf8), kind: kind.rawValue)
        } catch let error as PolicyError {
            guard let line = error.line else {
                throw ConfigurationProblem(line: nil, companion: nil, reason: error.reason)
            }
            // The policy counts the lines of what it was sent; the user reads the original.
            let origin = sent.origin(ofLine: line)
            throw ConfigurationProblem(line: origin.line, companion: origin.companion, reason: error.reason)
        }
    }

    /// Tells a WireGuard configuration from an OpenVPN one by what it contains. The file
    /// name extension decides only when the content shows neither.
    static func kind(of text: String, pathExtension: String) -> Kind {
        var looksLikeOpenVPN = false
        for raw in text.components(separatedBy: .newlines) {
            var line = raw.trimmingCharacters(in: CharacterSet(charactersIn: " \t\r\u{FEFF}"))
            if let comment = line.firstIndex(of: "#") {
                line = String(line[..<comment]).trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
            }
            if line.isEmpty || line.hasPrefix(";") { continue }
            let lowered = line.lowercased()
            if lowered == "[interface]" || lowered == "[peer]" { return .wireguard }
            let word = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).first.map(String.init) ?? ""
            if VPNPolicy.openVPNDirectives.contains(word) || companionDirectives.contains(word.lowercased()) {
                looksLikeOpenVPN = true
            }
            // An inline block, whatever it holds.
            if line.hasPrefix("<") && line.hasSuffix(">") {
                looksLikeOpenVPN = true
            }
        }
        if looksLikeOpenVPN { return .openvpn }
        return pathExtension.lowercased() == "ovpn" ? .openvpn : .wireguard
    }

    /// The text of a configuration file. UTF-8, or UTF-16 when the file says so with a
    /// byte order mark, as Windows editors write it.
    static func text(of data: Data) throws -> String {
        guard data.count <= VPNPolicy.maximumBytes else {
            throw ConfigurationProblem(line: nil, companion: nil, reason: "The configuration is larger than 2 MB.")
        }
        let marked = data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF])
        if marked, let text = String(data: data, encoding: .utf16) { return normalised(text) }
        guard let text = String(data: data, encoding: .utf8) else {
            throw ConfigurationProblem(line: nil, companion: nil, reason: "The file is not text (UTF-8).")
        }
        return normalised(text)
    }

    /// The configuration of a profile as vpn-launch will read it on Connect: UTF-8, and
    /// nothing else. A linked profile of an older version may be any file.
    static func storedText(atPath path: String) throws -> String {
        guard let data = FileManager.default.contents(atPath: path) else {
            throw ConfigurationProblem(line: nil, companion: nil, reason: "The configuration file cannot be read.")
        }
        guard let text = String(data: data, encoding: .utf8) else {
            throw ConfigurationProblem(line: nil, companion: nil, reason: "The configuration file is not text (UTF-8).")
        }
        return text
    }

    /// A configuration as the app stores it: without a byte order mark at its start,
    /// which neither OpenVPN nor wg-quick expects.
    static func normalised(_ text: String) -> String {
        guard text.unicodeScalars.first == "\u{FEFF}" else { return text }
        return String(String.UnicodeScalarView(text.unicodeScalars.dropFirst()))
    }

    /// True when an OpenVPN configuration asks for a username and a password, which
    /// VARCO takes from the login saved with the profile.
    static func needsLogin(_ text: String) -> Bool {
        text.range(of: #"(?m)^[ \t]*auth-user-pass[ \t]*(?:[#;].*)?\r?$"#, options: .regularExpression) != nil
    }

    /// The comparison an import uses to find the profile a file was imported as.
    static func samePath(_ first: String, _ second: String) -> Bool {
        URL(fileURLWithPath: first).standardizedFileURL.path == URL(fileURLWithPath: second).standardizedFileURL.path
    }
}
