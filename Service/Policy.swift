import Foundation

// The security boundary of the privileged service. The code-signing pin and the
// console-user check only identify who is asking; this file decides what root will
// run. Keep it dependency-free (Foundation only): the app compiles it too.

/// A refused configuration. `line` is 1-based in the text given to `checkedConfiguration`.
struct PolicyError: LocalizedError, Equatable {
    let line: Int?
    let reason: String
    var errorDescription: String? {
        guard let line else { return reason }
        return "Line " + String(line) + ": " + reason
    }
}

/// Validates a configuration and returns the text the service may hand to the engine.
/// The result is rebuilt from accepted lines only, so the engine's own parser cannot
/// reinterpret a refused directive through a continuation, quoting, a comment or an
/// inline-block mismatch. Throws `PolicyError` naming the line and the directive or key.
func checkedConfiguration(_ data: Data, kind: String) throws -> Data {
    guard data.count <= VPNPolicy.maximumBytes else {
        throw PolicyError(line: nil, reason: "The configuration is larger than 2 MB.")
    }
    guard var input = String(data: data, encoding: .utf8) else {
        throw PolicyError(line: nil, reason: "The configuration is not UTF-8 text.")
    }
    if input.unicodeScalars.first == "\u{FEFF}" {
        input = String(String.UnicodeScalarView(input.unicodeScalars.dropFirst()))
    }
    let lines = input.components(separatedBy: "\n")
    let output: [String]
    switch kind {
    case "openvpn": output = try VPNPolicy.openVPN(lines)
    case "wireguard": output = try VPNPolicy.wireGuard(lines)
    default: throw PolicyError(line: nil, reason: "Unknown VPN type.")
    }
    guard !output.isEmpty else {
        throw PolicyError(line: nil, reason: "The configuration has no settings.")
    }
    return Data((output.joined(separator: "\n") + "\n").utf8)
}

enum VPNPolicy {
    static let maximumBytes = 2_000_000

    /// OpenVPN reads at most 254 characters per option line and refuses longer ones.
    /// Enforce it here so a directive hidden in the tail of a long line never depends
    /// on the engine's parser.
    static let maximumOpenVPNLine = 254

    /// Blocks whose content is inline key or certificate material.
    static let openVPNInlineBlocks = ["ca", "cert", "key", "tls-crypt", "tls-crypt-v2", "tls-auth", "extra-certs"]

    /// Every OpenVPN directive the service accepts. None of them runs a command, loads
    /// code, reads a file path or sets environment for scripts (checked against the
    /// OpenVPN 2.7 manual). The service starts OpenVPN with --script-security 2 for its
    /// own packaged DNS helper, so adding a directive that names a script, a plugin or a
    /// file (up, down, route-up, ipchange, tls-verify, plugin, config, askpass, setenv,
    /// dns-updown, management, log, writepid, cd, chroot, user, ...) would hand root to
    /// the profile. Do not add one.
    static let openVPNDirectives: Set<String> = [
        // Mode and transport
        "client",
        "tls-client",
        "pull",
        "pull-filter",              // only filters what the server pushes
        "dev",                      // only "dev tun" (see below)
        "dev-type",                 // only "dev-type tun"
        "proto",
        "remote",
        "port",
        "rport",
        "remote-random",
        "remote-random-hostname",
        "nobind",
        "float",
        "topology",
        "disable-dco",
        // Retry and timers
        "resolv-retry",
        "connect-retry",
        "connect-retry-max",
        "connect-timeout",
        "server-poll-timeout",
        "explicit-exit-notify",
        "keepalive",
        "ping",
        "ping-restart",
        "ping-exit",
        "ping-timer-rem",
        "inactive",
        "hand-window",
        "tran-window",
        "tls-timeout",
        "tls-exit",
        "reneg-sec",
        "reneg-bytes",
        "reneg-pkts",
        "persist-key",
        "persist-tun",
        // Authentication and cryptography
        "auth-user-pass",           // only without a file argument (see below)
        "auth-nocache",
        "auth-retry",
        "remote-cert-tls",
        "remote-cert-eku",
        "remote-cert-ku",
        "ns-cert-type",
        "verify-x509-name",
        "auth",
        "cipher",
        "data-ciphers",
        "data-ciphers-fallback",
        "ncp-ciphers",              // the name of data-ciphers before OpenVPN 2.5
        "key-direction",
        "tls-version-min",
        "tls-cipher",
        "tls-ciphersuites",
        "tls-groups",
        "push-peer-info",
        // Framing and buffers
        "tun-mtu",
        "tun-mtu-extra",
        "fragment",
        "mssfix",
        "sndbuf",
        "rcvbuf",
        "fast-io",
        "comp-lzo",
        "compress",
        "allow-compression",
        // Routing and DNS: built-in /sbin/route and the packaged DNS helper
        "route",
        "route-ipv6",
        "route-metric",
        "route-delay",
        "route-nopull",
        "redirect-gateway",
        "redirect-private",
        "block-ipv6",
        "dhcp-option",              // only DNS and domain sub-options (see below)
        // Logging detail (output stays inside the service)
        "verb",
        "mute",
        "mute-replay-warnings",
    ]

    /// What the arguments of a directive must look like.
    enum ArgumentRule {
        /// No argument at all.
        case none
        /// Decimal numbers, as many as the range says.
        case numbers(ClosedRange<Int>)
        /// Exactly one argument, one of these words.
        case word([String])
        /// Any number of arguments, each one of these words.
        case flags([String])
        /// Any number of hexadecimal values.
        case hexadecimal
        /// At least one argument.
        case some
    }

    /// The directives added after the first allowlist are accepted only in the forms the
    /// OpenVPN 2.7 manual gives for a client. A directive without an entry here keeps
    /// the rule of the first allowlist: its arguments are checked lexically only.
    static let openVPNArguments: [String: ArgumentRule] = [
        "dev-type": .word(["tun"]),
        "port": .numbers(1...1),
        "rport": .numbers(1...1),
        "disable-dco": .none,
        "server-poll-timeout": .numbers(1...1),
        "ping-exit": .numbers(1...1),
        "inactive": .numbers(1...2),
        "hand-window": .numbers(1...1),
        "tran-window": .numbers(1...1),
        "tls-timeout": .numbers(1...1),
        "tls-exit": .none,
        "reneg-bytes": .numbers(1...1),
        "reneg-pkts": .numbers(1...1),
        "remote-cert-eku": .some,
        "remote-cert-ku": .hexadecimal,
        "ns-cert-type": .word(["client", "server"]),
        "ncp-ciphers": .some,
        "tls-groups": .some,
        "push-peer-info": .none,
        "route-metric": .numbers(1...1),
        "route-delay": .numbers(0...2),
        "route-nopull": .none,
        "redirect-private": .flags(["local", "autolocal", "def1", "bypass-dhcp", "bypass-dns", "block-local", "ipv4", "ipv6", "!ipv4", "!ipv6"]),
        "block-ipv6": .none,
        "mute-replay-warnings": .none,
    ]

    /// Whole lines that OpenVPN 2 on macOS does not act on, written for other clients:
    /// the Windows-only DNS settings with the two spellings that keep other platforms
    /// from failing on them, a hint for OpenVPN Connect, and an option OpenVPN ignores
    /// since 2.4. The service drops them: they never reach OpenVPN, so `setenv` and
    /// `ignore-unknown-option` stay refused in every other form. A line counts only when
    /// it is exactly one of these.
    static let ignoredOpenVPNLines: Set<[String]> = [
        ["block-outside-dns"],
        ["ignore-unknown-option", "block-outside-dns"],
        ["setenv", "opt", "block-outside-dns"],
        ["register-dns"],
        ["setenv", "CLIENT_CERT", "0"],
        ["setenv", "CLIENT_CERT", "1"],
        ["tun-ipv6"],
    ]

    /// `dhcp-option` sub-options that reach the DNS helper, which runs as root.
    static let dhcpAddressOptions: Set<String> = ["DNS", "DNS6"]
    static let dhcpDomainOptions: Set<String> = ["DOMAIN", "DOMAIN-SEARCH", "ADAPTER_DOMAIN_SUFFIX"]

    // MARK: OpenVPN

    static func openVPN(_ lines: [String]) throws -> [String] {
        var output: [String] = []
        var block: (name: String, line: Int)?
        for (index, raw) in lines.enumerated() {
            let number = index + 1
            let line = trimmed(raw)
            if line.isEmpty || isComment(line) { continue }
            try requirePlainASCII(line, number)
            if let open = block {
                if line == "</" + open.name + ">" {
                    block = nil
                } else if line.contains("<") || line.contains(">") {
                    throw PolicyError(line: number, reason: "The inline block <" + open.name + "> contains \"<\" or \">\".")
                }
                output.append(line)
                continue
            }
            guard line.count <= maximumOpenVPNLine else {
                throw PolicyError(line: number, reason: "The line is longer than " + String(maximumOpenVPNLine) + " characters.")
            }
            if let name = openVPNInlineBlocks.first(where: { line == "<" + $0 + ">" }) {
                block = (name, number)
                output.append(line)
                continue
            }
            let words = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            let directive = words[0]
            // OpenVPN ends a line at a word that begins with "#" or ";".
            let arguments = Array(words.dropFirst().prefix(while: { !isComment($0) }))
            if ignoredOpenVPNLines.contains([directive] + arguments) { continue }
            guard openVPNDirectives.contains(directive) else {
                throw PolicyError(line: number, reason: "OpenVPN directive " + quoted(directive) + " is not supported.")
            }
            switch directive {
            case "auth-user-pass":
                guard words.count == 1 else {
                    throw PolicyError(line: number, reason: "OpenVPN directive \"auth-user-pass\" is supported only without a file. Enter the login in Edit.")
                }
            case "dev":
                guard words.count == 2, isTunnelDevice(words[1]) else {
                    throw PolicyError(line: number, reason: "OpenVPN directive \"dev\" is supported only as \"dev tun\", with or without a number after \"tun\".")
                }
                // On macOS OpenVPN takes the next free utun device whatever the number
                // says, so every accepted form is handed over as the one that was
                // always accepted.
                output.append("dev tun")
                continue
            case "dhcp-option":
                try checkDHCPOption(words, number)
            case "pull-filter":
                guard arguments.count >= 2, ["accept", "ignore", "reject"].contains(arguments[0]) else {
                    throw PolicyError(line: number, reason: "OpenVPN directive \"pull-filter\" needs accept, ignore or reject and the pushed option it applies to.")
                }
            default:
                if let rule = openVPNArguments[directive] {
                    try checkArguments(arguments, rule, of: directive, number)
                }
            }
            output.append(line)
        }
        if let open = block {
            throw PolicyError(line: open.line, reason: "The inline block <" + open.name + "> is never closed.")
        }
        return output
    }

    /// "tun", or "tun" and a device number as profiles written for other systems have it.
    private static func isTunnelDevice(_ name: String) -> Bool {
        guard name.hasPrefix("tun") else { return false }
        let digits = name.dropFirst(3)
        return digits.count <= 3 && digits.unicodeScalars.allSatisfy { ("0"..."9").contains($0) }
    }

    private static func checkArguments(_ arguments: [String], _ rule: ArgumentRule, of directive: String, _ number: Int) throws {
        let name = "OpenVPN directive \"" + directive + "\""
        switch rule {
        case .none:
            guard arguments.isEmpty else {
                throw PolicyError(line: number, reason: name + " takes no arguments.")
            }
        case .numbers(let count):
            let plain = arguments.allSatisfy { (1...12).contains($0.count) && $0.unicodeScalars.allSatisfy { ("0"..."9").contains($0) } }
            guard plain, count.contains(arguments.count) else {
                let wanted: String
                switch (count.lowerBound, count.upperBound) {
                case (1, 1): wanted = " needs one number."
                case (0, _): wanted = " takes at most " + String(count.upperBound) + " numbers."
                default: wanted = " needs " + String(count.lowerBound) + " to " + String(count.upperBound) + " numbers."
                }
                throw PolicyError(line: number, reason: name + wanted)
            }
        case .word(let choices):
            guard arguments.count == 1, choices.contains(arguments[0]) else {
                throw PolicyError(line: number, reason: name + " is supported only with " + choices.map { "\"" + $0 + "\"" }.joined(separator: " or ") + ".")
            }
        case .flags(let choices):
            guard arguments.allSatisfy(choices.contains) else {
                throw PolicyError(line: number, reason: name + " has a flag that is not supported.")
            }
        case .hexadecimal:
            let hexadecimal = arguments.allSatisfy { argument in
                (1...4).contains(argument.count) && argument.unicodeScalars.allSatisfy { scalar in
                    switch scalar {
                    case "0"..."9", "a"..."f", "A"..."F": return true
                    default: return false
                    }
                }
            }
            guard hexadecimal else {
                throw PolicyError(line: number, reason: name + " needs hexadecimal values.")
            }
        case .some:
            guard !arguments.isEmpty else {
                throw PolicyError(line: number, reason: name + " needs a value.")
            }
        }
    }

    /// The values end up in the environment of the DNS helper that OpenVPN runs as root.
    private static func checkDHCPOption(_ words: [String], _ number: Int) throws {
        guard words.count >= 2 else {
            throw PolicyError(line: number, reason: "OpenVPN directive \"dhcp-option\" needs a setting such as DNS or DOMAIN.")
        }
        let option = words[1]
        if dhcpAddressOptions.contains(option) {
            let valid = words.count == 3 && (isIPv6(words[2]) || (option == "DNS" && isIPv4(words[2])))
            guard valid else {
                throw PolicyError(line: number, reason: "\"dhcp-option " + option + "\" needs exactly one IP address.")
            }
        } else if dhcpDomainOptions.contains(option) {
            guard words.count == 3, isDomainName(words[2]) else {
                throw PolicyError(line: number, reason: "\"dhcp-option " + option + "\" needs exactly one plain domain name.")
            }
        } else {
            throw PolicyError(line: number, reason: "\"dhcp-option\" setting " + quoted(option) + " is not supported. Only DNS, DNS6, DOMAIN, DOMAIN-SEARCH and ADAPTER_DOMAIN_SUFFIX are.")
        }
    }

    // MARK: WireGuard

    enum WireGuardSection: String {
        case interface = "[Interface]"
        case peer = "[Peer]"
    }

    struct WireGuardKey {
        let name: String
        let section: WireGuardSection
        let expectation: String
        /// Returns the normalised value, or nil when the value is refused.
        let normalise: (String) -> String?
    }

    /// Every accepted WireGuard key. wg-quick expands Address and DNS unquoted in a root
    /// shell, so each value is checked against its own grammar; nothing that could glob,
    /// split, quote or start an option survives. Hooks (PreUp, PostUp, PreDown, PostDown),
    /// Table, SaveConfig and FwMark are refused.
    static let wireGuardKeys: [WireGuardKey] = [
        WireGuardKey(name: "PrivateKey", section: .interface, expectation: "a 44-character base64 key", normalise: key),
        WireGuardKey(name: "Address", section: .interface, expectation: "IP addresses, optionally with a prefix length, separated by commas", normalise: { list($0, item: isAddressOrNetwork) }),
        WireGuardKey(name: "DNS", section: .interface, expectation: "IP addresses or domain names separated by commas", normalise: { list($0, item: { isIPv4($0) || isIPv6($0) || isDomainName($0) }) }),
        WireGuardKey(name: "ListenPort", section: .interface, expectation: "a port number from 0 to 65535", normalise: { number($0, 0...65535) }),
        WireGuardKey(name: "MTU", section: .interface, expectation: "a number from 68 to 65535", normalise: { number($0, 68...65535) }),
        WireGuardKey(name: "PublicKey", section: .peer, expectation: "a 44-character base64 key", normalise: key),
        WireGuardKey(name: "PresharedKey", section: .peer, expectation: "a 44-character base64 key", normalise: key),
        WireGuardKey(name: "AllowedIPs", section: .peer, expectation: "IP addresses or networks separated by commas", normalise: { list($0, item: isAddressOrNetwork) }),
        WireGuardKey(name: "Endpoint", section: .peer, expectation: "host:port, with brackets only around an IPv6 address", normalise: endpoint),
        WireGuardKey(name: "PersistentKeepalive", section: .peer, expectation: "\"off\" or a number of seconds up to 65535", normalise: { $0.lowercased() == "off" ? "off" : number($0, 0...65535) }),
    ]

    static func wireGuard(_ lines: [String]) throws -> [String] {
        var output: [String] = []
        var section: WireGuardSection?
        for (index, raw) in lines.enumerated() {
            let number = index + 1
            var line = trimmed(raw)
            if line.isEmpty || isComment(line) { continue }
            try requirePlainASCII(line, number)
            // wg and wg-quick both end a line at the first "#".
            if let comment = line.firstIndex(of: "#") {
                line = trimmed(String(line[..<comment]))
                if line.isEmpty { continue }
            }
            if let header = [WireGuardSection.interface, .peer].first(where: { $0.rawValue.lowercased() == line.lowercased() }) {
                section = header
                output.append(header.rawValue)
                continue
            }
            guard let equals = line.firstIndex(of: "=") else {
                throw PolicyError(line: number, reason: "Expected [Interface], [Peer] or \"Key = value\".")
            }
            let name = trimmed(String(line[..<equals]))
            let value = trimmed(String(line[line.index(after: equals)...]))
            guard let rule = wireGuardKeys.first(where: { $0.name.lowercased() == name.lowercased() }) else {
                throw PolicyError(line: number, reason: "WireGuard key " + quoted(name) + " is not supported.")
            }
            guard let current = section else {
                throw PolicyError(line: number, reason: "WireGuard key \"" + rule.name + "\" appears before [Interface] or [Peer].")
            }
            guard current == rule.section else {
                throw PolicyError(line: number, reason: "WireGuard key \"" + rule.name + "\" belongs in " + rule.section.rawValue + ".")
            }
            // Never echo the value: it may be a private key.
            guard let normalised = rule.normalise(value) else {
                throw PolicyError(line: number, reason: "WireGuard key \"" + rule.name + "\" must be " + rule.expectation + ".")
            }
            output.append(rule.name + " = " + normalised)
        }
        return output
    }

    // MARK: Shared lexical rules

    private static func trimmed(_ text: String) -> String {
        text.trimmingCharacters(in: CharacterSet(charactersIn: " \t\r"))
    }

    private static func isComment(_ line: String) -> Bool {
        let first = line.unicodeScalars.first
        return first == "#" || first == ";"
    }

    /// Printable ASCII and tabs only, and no backslash: both engines give backslashes and
    /// control characters a meaning of their own.
    private static func requirePlainASCII(_ line: String, _ number: Int) throws {
        let plain = line.unicodeScalars.allSatisfy { ($0.value >= 32 && $0.value <= 126 && $0 != "\\") || $0.value == 9 }
        guard plain else {
            throw PolicyError(line: number, reason: "Backslashes, control characters and non-ASCII characters are supported only in comments.")
        }
    }

    /// Echo a refused name only when it looks like one, so an error never repeats a
    /// stray secret or control sequence.
    private static func quoted(_ name: String) -> String {
        let safe = !name.isEmpty && name.count <= 48 && name.unicodeScalars.allSatisfy(isNameScalar)
        return safe ? "\"" + name + "\"" : "on this line"
    }

    private static func isNameScalar(_ scalar: Unicode.Scalar) -> Bool {
        isAlphanumeric(scalar) || scalar == "-" || scalar == "_"
    }

    private static func isAlphanumeric(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar {
        case "a"..."z", "A"..."Z", "0"..."9": return true
        default: return false
        }
    }

    // MARK: Value grammars

    static func isIPv4(_ text: String) -> Bool {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        return parts.allSatisfy { part in
            guard (1...3).contains(part.count), part.unicodeScalars.allSatisfy({ ("0"..."9").contains($0) }) else { return false }
            return Int(part)! <= 255
        }
    }

    static func isIPv6(_ text: String) -> Bool {
        let allowed = text.unicodeScalars.allSatisfy { scalar in
            switch scalar {
            case "0"..."9", "a"..."f", "A"..."F", ":", ".": return true
            default: return false
            }
        }
        guard allowed, text.contains(":"), text.count <= 45 else { return false }
        var address = in6_addr()
        return inet_pton(AF_INET6, text, &address) == 1
    }

    /// An address, or an address with a prefix length.
    static func isAddressOrNetwork(_ text: String) -> Bool {
        let parts = text.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.count <= 2 else { return false }
        let limit: Int
        if isIPv4(parts[0]) {
            limit = 32
        } else if isIPv6(parts[0]) {
            limit = 128
        } else {
            return false
        }
        return parts.count == 1 || number(parts[1], 0...limit) != nil
    }

    /// Dot-separated labels of letters, digits, "-" and "_". A label never starts or ends
    /// with "-", and the name contains at least one letter so a mistyped address is not
    /// taken for a name.
    static func isDomainName(_ text: String) -> Bool {
        guard !text.isEmpty, text.count <= 253 else { return false }
        guard text.unicodeScalars.contains(where: { ("a"..."z").contains($0) || ("A"..."Z").contains($0) }) else { return false }
        return text.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { label in
            guard !label.isEmpty, label.count <= 63, label.first != "-", label.last != "-" else { return false }
            return label.unicodeScalars.allSatisfy(isNameScalar)
        }
    }

    /// Decimal digits only, within `range`. Returns the number without leading zeros.
    static func number(_ text: String, _ range: ClosedRange<Int>) -> String? {
        guard (1...5).contains(text.count), text.unicodeScalars.allSatisfy({ ("0"..."9").contains($0) }),
              let value = Int(text), range.contains(value) else { return nil }
        return String(value)
    }

    /// A 32-byte key in base64: 43 characters and one "=". The last character before the
    /// padding carries only four bits, which wg(8) checks too.
    static func key(_ text: String) -> String? {
        let scalars = Array(text.unicodeScalars)
        guard scalars.count == 44, scalars[43] == "=" else { return nil }
        let body = scalars[0..<43].allSatisfy { isAlphanumeric($0) || $0 == "+" || $0 == "/" }
        guard body, "AEIMQUYcgkosw048".unicodeScalars.contains(scalars[42]) else { return nil }
        return text
    }

    /// Comma-separated items, each accepted by `item`. Returns them joined by ", ".
    static func list(_ text: String, item: (String) -> Bool) -> String? {
        let items = text.split(separator: ",", omittingEmptySubsequences: false).map { trimmed(String($0)) }
        guard !items.isEmpty, items.allSatisfy(item) else { return nil }
        return items.joined(separator: ", ")
    }

    /// `host:port` or `[IPv6]:port`.
    static func endpoint(_ text: String) -> String? {
        guard let colon = text.lastIndex(of: ":") else { return nil }
        let host = String(text[..<colon])
        guard let port = number(String(text[text.index(after: colon)...]), 1...65535) else { return nil }
        if host.hasPrefix("[") && host.hasSuffix("]") {
            let inner = String(host.dropFirst().dropLast())
            return isIPv6(inner) ? "[" + inner + "]:" + port : nil
        }
        return isIPv4(host) || isDomainName(host) ? host + ":" + port : nil
    }
}
