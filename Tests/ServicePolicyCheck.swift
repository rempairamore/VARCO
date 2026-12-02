import Foundation

// Negative and positive cases for Service/Policy.swift, the security boundary of the
// privileged service. Every case has a label; the run prints each failure and exits 1.

let privateKey = "YAnz5TF+lXXJte14tji3zlMNq+hd2rYUIgJBgB3fBmk="
let publicKey = "xTIBA5rboUvnH4htodjb6e697QjLERt1NAB4mZqp8Dg="
let presharedKey = "FpCyhws9cxwWoV4xELtfJvjJN+zQVRPISllRWgeopVE="

@main enum ServicePolicyCheck {
    static var failures: [String] = []
    static var count = 0

    static func check(_ data: Data, _ kind: String) -> Result<String, PolicyError> {
        do {
            return .success(String(decoding: try checkedConfiguration(data, kind: kind), as: UTF8.self))
        } catch let error as PolicyError {
            return .failure(error)
        } catch {
            failures.append("unexpected error type: \(error)")
            return .failure(PolicyError(line: nil, reason: "unexpected"))
        }
    }

    /// The configuration must be accepted and rebuilt exactly as `expected`.
    static func accept(_ label: String, _ kind: String, _ text: String, _ expected: String) {
        count += 1
        switch check(Data(text.utf8), kind) {
        case .success(let output):
            if output != expected { failures.append("ACCEPT \(label): rebuilt as \(output.debugDescription), expected \(expected.debugDescription)") }
        case .failure(let error):
            failures.append("ACCEPT \(label): refused with \"\(error.localizedDescription)\"")
        }
    }

    /// The configuration must be refused on `line`, and the message must contain `mention`.
    static func reject(_ label: String, _ kind: String, _ text: String, line: Int?, _ mention: String) {
        reject(label, kind, Data(text.utf8), line: line, mention)
    }

    static func reject(_ label: String, _ kind: String, _ data: Data, line: Int?, _ mention: String) {
        count += 1
        switch check(data, kind) {
        case .success(let output):
            failures.append("REJECT \(label): accepted as \(output.debugDescription)")
        case .failure(let error):
            let message = error.localizedDescription
            if error.line != line { failures.append("REJECT \(label): reported line \(String(describing: error.line)), expected \(String(describing: line)) (\(message))") }
            if !message.contains(mention) { failures.append("REJECT \(label): message \"\(message)\" does not mention \"\(mention)\"") }
            if let line, !message.hasPrefix("Line \(line): ") { failures.append("REJECT \(label): message \"\(message)\" does not start with the line number") }
        }
    }

    static func expect(_ label: String, _ condition: Bool) {
        count += 1
        if !condition { failures.append(label) }
    }

    static func main() {
        openVPNAccepted()
        openVPNRejected()
        openVPNAdditions()
        openVPNIgnoredLines()
        wireGuardAccepted()
        wireGuardRejected()
        general()
        for failure in failures { print("FAILED " + failure) }
        print("Service policy: \(count) checks, \(failures.count) failed.")
        exit(failures.isEmpty ? 0 : 1)
    }

    // MARK: OpenVPN

    static let ovpnHead = "client\ndev tun\nproto udp\nremote vpn.example.com 1194\n"

    static func openVPNAccepted() {
        accept("ovpn minimal with inline ca", "openvpn",
               "client\ndev tun\nproto udp\nauth-user-pass\n<ca>\ncertificate\n</ca>",
               "client\ndev tun\nproto udp\nauth-user-pass\n<ca>\ncertificate\n</ca>\n")
        let realistic = """
            # Office gateway
            client
            dev tun
            proto udp
            remote vpn.example.com 1194
            remote backup.example.com 443 tcp
            remote-random
            resolv-retry infinite
            nobind
            persist-key
            persist-tun
            remote-cert-tls server
            verify-x509-name "C=IT, O=Example, CN=gateway" subject
            auth SHA256
            cipher AES-256-GCM
            data-ciphers AES-256-GCM:CHACHA20-POLY1305
            tls-version-min 1.2
            key-direction 1
            auth-user-pass
            auth-nocache
            redirect-gateway def1
            route 10.20.0.0 255.255.0.0
            dhcp-option DNS 10.20.0.53
            dhcp-option DNS fd00::53
            dhcp-option DNS6 fd00::54
            dhcp-option DOMAIN corp.example.com
            dhcp-option DOMAIN-SEARCH lab.example.com
            keepalive 10 60
            verb 3
            ; old style comment
            <ca>
            -----BEGIN CERTIFICATE-----
            MIIBszCCAVmgAwIBAgIUQ1Z4dGVzdC9vbmx5K2Jhc2U2NA==
            -----END CERTIFICATE-----
            </ca>
            <tls-crypt>
            -----BEGIN OpenVPN Static key V1-----
            0123456789abcdef0123456789abcdef
            -----END OpenVPN Static key V1-----
            </tls-crypt>
            """
        let expected = realistic.split(separator: "\n").filter { !$0.hasPrefix("#") && !$0.hasPrefix(";") }.joined(separator: "\n") + "\n"
        accept("ovpn realistic profile", "openvpn", realistic, expected)
        // A line is handed over as it was written, without the space around it; "dev" is rebuilt.
        accept("ovpn CRLF, tabs and indentation", "openvpn", "client\r\n\tdev\ttun  \r\n\tproto\tudp \r\n  nobind\r\n", "client\ndev tun\nproto\tudp\nnobind\n")
        accept("ovpn UTF-8 byte order mark", "openvpn", "\u{FEFF}client\ndev tun\n", "client\ndev tun\n")
        accept("ovpn non-ASCII and backslash inside a comment", "openvpn", "# universit\u{E0} \\ plugin x\nclient\n", "client\n")
        accept("ovpn every inline block", "openvpn",
               "client\n<ca>\na\n</ca>\n<cert>\nb\n</cert>\n<key>\nc\n</key>\n<tls-auth>\nd\n</tls-auth>\n<tls-crypt>\ne\n</tls-crypt>\n<tls-crypt-v2>\ng\n</tls-crypt-v2>\n<extra-certs>\nf\n</extra-certs>\n",
               "client\n<ca>\na\n</ca>\n<cert>\nb\n</cert>\n<key>\nc\n</key>\n<tls-auth>\nd\n</tls-auth>\n<tls-crypt>\ne\n</tls-crypt>\n<tls-crypt-v2>\ng\n</tls-crypt-v2>\n<extra-certs>\nf\n</extra-certs>\n")
        accept("ovpn directive names inside a block are data", "openvpn", "client\n<ca>\nplugin x\nup /bin/sh\n</ca>\n", "client\n<ca>\nplugin x\nup /bin/sh\n</ca>\n")
        let longest = "tls-cipher " + String(repeating: "A", count: 243)
        accept("ovpn 254-character line", "openvpn", "client\n" + longest + "\n", "client\n" + longest + "\n")
        let longInline = String(repeating: "B", count: 600)
        accept("ovpn long line inside an inline block", "openvpn", "client\n<ca>\n" + longInline + "\n</ca>\n", "client\n<ca>\n" + longInline + "\n</ca>\n")
        accept("ovpn dhcp-option domain with underscore and trailing digits", "openvpn", "dhcp-option DOMAIN _lab.corp-1.example\n", "dhcp-option DOMAIN _lab.corp-1.example\n")
    }

    static func openVPNRejected() {
        // Anything that runs a command or script.
        for hook in ["up", "down", "route-up", "route-pre-down", "ipchange", "tls-verify", "auth-user-pass-verify",
                     "client-connect", "client-disconnect", "learn-address", "dns-updown", "iproute", "down-pre", "up-restart"] {
            reject("ovpn script directive \(hook)", "openvpn", ovpnHead + hook + " /tmp/run.sh\n", line: 5, "\"\(hook)\" is not supported")
        }
        // Anything that loads code, reads or writes a path, or changes the script policy.
        for directive in ["plugin", "config", "script-security", "setenv", "setenv-safe", "askpass", "management",
                          "management-client-user", "log", "log-append", "status", "writepid", "cd", "chroot", "user", "group",
                          "tmp-dir", "pkcs12", "pkcs11-providers", "providers", "engine", "crl-verify", "capath", "dh",
                          "secret", "tls-crypt-v2", "http-proxy", "socks-proxy", "auth-gen-token-secret", "daemon",
                          "dev-node", "lladdr", "ifconfig", "route-gateway", "block-outside-dns", "dns", "peer-fingerprint",
                          "ca", "cert", "key", "tls-auth", "tls-crypt", "extra-certs", "machine-readable-output", "echo"] {
            reject("ovpn directive \(directive)", "openvpn", ovpnHead + directive + " value\n", line: 5, "\"\(directive)\" is not supported")
        }
        reject("ovpn brief example", "openvpn", String(repeating: "nobind\n", count: 13) + "route-noexec\n", line: 14,
               "OpenVPN directive \"route-noexec\" is not supported.")
        reject("ovpn -- prefixed directive", "openvpn", "client\n--plugin module\n", line: 2, "\"--plugin\" is not supported")
        reject("ovpn -- prefixed allowed directive", "openvpn", "--client\n", line: 1, "\"--client\" is not supported")
        reject("ovpn double-quoted directive", "openvpn", "\"plugin\" module\n", line: 1, "on this line is not supported")
        reject("ovpn single-quoted directive", "openvpn", "'up' /tmp/x\n", line: 1, "on this line is not supported")
        reject("ovpn quote glued to directive", "openvpn", "client\nup\"\" /tmp/x\n", line: 2, "not supported")
        reject("ovpn uppercase directive (OpenVPN is case-sensitive)", "openvpn", "CLIENT\n", line: 1, "\"CLIENT\" is not supported")
        reject("ovpn mixed-case hook", "openvpn", "client\nUp /tmp/x\n", line: 2, "\"Up\" is not supported")
        reject("ovpn backslash continuation", "openvpn", "client\nremote host \\\nup /tmp/x\n", line: 2, "Backslashes")
        reject("ovpn backslash escape in argument", "openvpn", "remote ho\\st 1194\n", line: 1, "Backslashes")
        reject("ovpn non-ASCII directive", "openvpn", "client\nr\u{0435}mote host 1194\n", line: 2, "non-ASCII")
        reject("ovpn non-ASCII argument", "openvpn", "remote caf\u{E9}.example 1194\n", line: 1, "non-ASCII")
        reject("ovpn NUL byte", "openvpn", "client\nnobind\u{0}up x\n", line: 2, "control characters")
        reject("ovpn carriage return inside a line", "openvpn", "nobind\rup /tmp/x\nclient\n", line: 1, "control characters")
        reject("ovpn vertical tab separator", "openvpn", "client\nnobind\u{0B}plugin x\n", line: 2, "control characters")
        reject("ovpn escape character", "openvpn", "client\n\u{1B}[2Jnobind\n", line: 2, "control characters")
        reject("ovpn auth-user-pass with a file", "openvpn", "client\nauth-user-pass private-file\n", line: 2, "\"auth-user-pass\" is supported only without a file")
        reject("ovpn dev tap", "openvpn", "dev tap\n", line: 1, "\"dev tun\"")
        for name in ["tun0x", "utun3", "tun1234", "tun-1", "/dev/tun0", "tun0/../x", "tunnel", "TUN", "tap0"] {
            reject("ovpn dev \(name)", "openvpn", "dev \(name)\n", line: 1, "\"dev tun\"")
        }
        reject("ovpn dev with the number as a second argument", "openvpn", "dev tun 0\n", line: 1, "\"dev tun\"")
        reject("ovpn dev with extra argument", "openvpn", "dev tun extra\n", line: 1, "\"dev tun\"")
        reject("ovpn dev null", "openvpn", "dev null\n", line: 1, "\"dev tun\"")
        // Inline blocks.
        reject("ovpn unterminated block", "openvpn", "client\n<ca>\nunterminated\n", line: 2, "<ca> is never closed")
        reject("ovpn mismatched closing tag", "openvpn", "<ca>\nx\n</cert>\nplugin x\n", line: 3, "<ca> contains")
        reject("ovpn closing tag with trailing directive", "openvpn", "<ca>\nx\n</ca> plugin x\n", line: 3, "<ca> contains")
        reject("ovpn closing tag glued to text", "openvpn", "<ca>\nx\n</ca>plugin\n", line: 3, "<ca> contains")
        reject("ovpn nested block", "openvpn", "<ca>\n<key>\nx\n</key>\n</ca>\n", line: 2, "<ca> contains")
        reject("ovpn closing tag without a block", "openvpn", "client\n</ca>\nplugin x\n", line: 2, "not supported")
        reject("ovpn unknown inline block", "openvpn", "<plugin>\nx\n</plugin>\n", line: 1, "not supported")
        reject("ovpn uppercase inline block", "openvpn", "<CA>\nx\n</CA>\n", line: 1, "not supported")
        reject("ovpn connection block", "openvpn", "<connection>\nremote a 1\n</connection>\n", line: 1, "not supported")
        reject("ovpn block tag with a space", "openvpn", "<ca >\nx\n</ca >\n", line: 1, "not supported")
        // Line length: OpenVPN stops reading at 254 characters.
        reject("ovpn 255-character line", "openvpn", "client\ntls-cipher " + String(repeating: "A", count: 244) + "\n", line: 2, "longer than 254")
        reject("ovpn directive hidden behind a long line", "openvpn", "remote " + String(repeating: "a", count: 248) + "plugin /tmp/x.so\n", line: 1, "longer than 254")
        // dhcp-option reaches the DNS helper that runs as root.
        reject("ovpn dhcp-option without a setting", "openvpn", "dhcp-option\n", line: 1, "\"dhcp-option\" needs")
        reject("ovpn dhcp-option WINS", "openvpn", "dhcp-option WINS 10.0.0.1\n", line: 1, "\"WINS\" is not supported")
        reject("ovpn dhcp-option NTP", "openvpn", "dhcp-option NTP 10.0.0.1\n", line: 1, "\"NTP\" is not supported")
        reject("ovpn dhcp-option PROXY_HTTP", "openvpn", "dhcp-option PROXY_HTTP proxy 8080\n", line: 1, "\"PROXY_HTTP\" is not supported")
        reject("ovpn dhcp-option lowercase dns", "openvpn", "dhcp-option dns 10.0.0.1\n", line: 1, "\"dns\" is not supported")
        reject("ovpn dhcp-option DNS hostname", "openvpn", "dhcp-option DNS resolver.example\n", line: 1, "\"dhcp-option DNS\" needs exactly one IP address")
        reject("ovpn dhcp-option DNS shell characters", "openvpn", "dhcp-option DNS 1.1.1.1;id\n", line: 1, "\"dhcp-option DNS\" needs")
        reject("ovpn dhcp-option DNS quoted", "openvpn", "dhcp-option DNS \"1.1.1.1\"\n", line: 1, "\"dhcp-option DNS\" needs")
        reject("ovpn dhcp-option DNS two addresses", "openvpn", "dhcp-option DNS 1.1.1.1 8.8.8.8\n", line: 1, "\"dhcp-option DNS\" needs")
        reject("ovpn dhcp-option DNS out of range", "openvpn", "dhcp-option DNS 1.1.1.256\n", line: 1, "\"dhcp-option DNS\" needs")
        reject("ovpn dhcp-option DNS6 with IPv4", "openvpn", "dhcp-option DNS6 1.1.1.1\n", line: 1, "\"dhcp-option DNS6\" needs")
        reject("ovpn dhcp-option DNS6 with scope", "openvpn", "dhcp-option DNS6 fe80::1%en0\n", line: 1, "\"dhcp-option DNS6\" needs")
        for hostile in ["a;b", "$(id)", "`id`", "a|b", "a&b", "a/b", "a*b", "a?b", "[a-z]", "a'b", "a\"b", "a>b", "-n", "a..b", ".a", "a=b", "a,b", "a:b", "~root", "{a,b}", "a!b", "10.0.0.1"] {
            reject("ovpn dhcp-option DOMAIN \(hostile)", "openvpn", "dhcp-option DOMAIN \(hostile)\n", line: 1, "needs exactly one plain domain name")
            reject("ovpn dhcp-option DOMAIN-SEARCH \(hostile)", "openvpn", "dhcp-option DOMAIN-SEARCH \(hostile)\n", line: 1, "needs exactly one plain domain name")
        }
        reject("ovpn dhcp-option DOMAIN two names", "openvpn", "dhcp-option DOMAIN a.example b.example\n", line: 1, "needs exactly one plain domain name")
        reject("ovpn dhcp-option ADAPTER_DOMAIN_SUFFIX missing value", "openvpn", "dhcp-option ADAPTER_DOMAIN_SUFFIX\n", line: 1, "needs exactly one plain domain name")
        reject("ovpn line number counts comments and blank lines", "openvpn", "# one\n\n; three\nclient\n\nplugin x\n", line: 6, "\"plugin\" is not supported")
        reject("ovpn error does not echo a strange first word", "openvpn", "client\ns3cr3t!value$(x) more\n", line: 2, "on this line is not supported")
    }

    /// The directives added to the first allowlist, each in a form the OpenVPN 2.7
    /// manual gives for a client and in one it does not. None takes a file, runs a
    /// command or sets the environment of a script.
    static let additions: [(directive: String, accepted: [String], refused: [String], mention: String)] = [
        ("pull-filter", ["pull-filter ignore redirect-gateway", "pull-filter accept \"route 10.\"", "pull-filter reject dhcp-option"],
         ["pull-filter", "pull-filter ignore", "pull-filter drop redirect-gateway", "pull-filter IGNORE route"], "needs accept, ignore or reject"),
        ("dev-type", ["dev-type tun"], ["dev-type", "dev-type tap", "dev-type tun tap", "dev-type /dev/tun0"], "is supported only with \"tun\""),
        ("port", ["port 1194"], ["port", "port openvpn", "port 1194 udp", "port -1"], "needs one number"),
        ("rport", ["rport 443"], ["rport", "rport https", "rport 443 443"], "needs one number"),
        ("disable-dco", ["disable-dco"], ["disable-dco 1"], "takes no arguments"),
        ("server-poll-timeout", ["server-poll-timeout 4"], ["server-poll-timeout", "server-poll-timeout 4s"], "needs one number"),
        ("ping-exit", ["ping-exit 60", "ping-exit 60 # one minute"], ["ping-exit", "ping-exit -1", "ping-exit 60 120"], "needs one number"),
        ("inactive", ["inactive 3600", "inactive 3600 100000"], ["inactive", "inactive never", "inactive 1 2 3"], "needs 1 to 2 numbers"),
        ("hand-window", ["hand-window 30"], ["hand-window", "hand-window 3e1"], "needs one number"),
        ("tran-window", ["tran-window 3600"], ["tran-window soon"], "needs one number"),
        ("tls-timeout", ["tls-timeout 4"], ["tls-timeout 4.5"], "needs one number"),
        ("tls-exit", ["tls-exit"], ["tls-exit now"], "takes no arguments"),
        ("reneg-bytes", ["reneg-bytes 0", "reneg-bytes 64000000"], ["reneg-bytes 64M", "reneg-bytes 1234567890123"], "needs one number"),
        ("reneg-pkts", ["reneg-pkts 1000000"], ["reneg-pkts"], "needs one number"),
        ("remote-cert-eku", ["remote-cert-eku 1.3.6.1.5.5.7.3.1", "remote-cert-eku \"TLS Web Server Authentication\""], ["remote-cert-eku"], "needs a value"),
        ("remote-cert-ku", ["remote-cert-ku", "remote-cert-ku a0", "remote-cert-ku 80 08 88"], ["remote-cert-ku digitalSignature", "remote-cert-ku 0x80", "remote-cert-ku 12345"], "needs hexadecimal values"),
        ("ns-cert-type", ["ns-cert-type server", "ns-cert-type client"], ["ns-cert-type", "ns-cert-type Server", "ns-cert-type server client"], "is supported only with \"client\" or \"server\""),
        ("ncp-ciphers", ["ncp-ciphers AES-256-GCM:AES-128-GCM"], ["ncp-ciphers"], "needs a value"),
        ("tls-groups", ["tls-groups X25519:secp256r1"], ["tls-groups"], "needs a value"),
        ("push-peer-info", ["push-peer-info"], ["push-peer-info all"], "takes no arguments"),
        ("route-metric", ["route-metric 50"], ["route-metric", "route-metric low"], "needs one number"),
        ("route-delay", ["route-delay", "route-delay 2", "route-delay 2 30"], ["route-delay soon", "route-delay 1 2 3"], "takes at most 2 numbers"),
        ("route-nopull", ["route-nopull"], ["route-nopull routes"], "takes no arguments"),
        ("redirect-private", ["redirect-private", "redirect-private def1 bypass-dns", "redirect-private !ipv4 ipv6"],
         ["redirect-private /tmp/x", "redirect-private def1 DEF1", "redirect-private def2"], "has a flag that is not supported"),
        ("block-ipv6", ["block-ipv6"], ["block-ipv6 on"], "takes no arguments"),
        ("mute-replay-warnings", ["mute-replay-warnings"], ["mute-replay-warnings 1"], "takes no arguments"),
    ]

    static func openVPNAdditions() {
        for addition in additions {
            for line in addition.accepted {
                accept("ovpn added directive: \(line)", "openvpn", "client\n" + line + "\n", "client\n" + line + "\n")
            }
            for line in addition.refused {
                reject("ovpn added directive, refused form: \(line)", "openvpn", "client\n" + line + "\n", line: 2,
                       "OpenVPN directive \"\(addition.directive)\" " + addition.mention)
            }
            expect("\(addition.directive) is not in the allowlist", VPNPolicy.openVPNDirectives.contains(addition.directive))
        }
        // Every directive that was added has a form it is limited to, and a case above.
        let first: Set<String> = ["allow-compression", "auth", "auth-nocache", "auth-retry", "auth-user-pass", "cipher", "client", "comp-lzo",
                                  "compress", "connect-retry", "connect-retry-max", "connect-timeout", "data-ciphers", "data-ciphers-fallback",
                                  "dev", "dhcp-option", "explicit-exit-notify", "fast-io", "float", "fragment", "keepalive", "key-direction",
                                  "mssfix", "mute", "nobind", "persist-key", "persist-tun", "ping", "ping-restart", "ping-timer-rem", "proto",
                                  "pull", "rcvbuf", "redirect-gateway", "remote", "remote-cert-tls", "remote-random", "remote-random-hostname",
                                  "reneg-sec", "resolv-retry", "route", "route-ipv6", "sndbuf", "tls-cipher", "tls-ciphersuites", "tls-client",
                                  "tls-version-min", "topology", "tun-mtu", "tun-mtu-extra", "verb", "verify-x509-name"]
        let added = VPNPolicy.openVPNDirectives.subtracting(first)
        expect("an added directive has no case in this suite: \(added.subtracting(additions.map { $0.directive }).sorted())",
               added == Set(additions.map { $0.directive }))
        expect("an added directive has no argument rule: \(added.subtracting(VPNPolicy.openVPNArguments.keys).sorted())",
               added.subtracting(VPNPolicy.openVPNArguments.keys) == ["pull-filter"])
        expect("an argument rule names a directive that is not accepted", Set(VPNPolicy.openVPNArguments.keys).isSubset(of: VPNPolicy.openVPNDirectives))

        // "dev tun" with a device number, as profiles written for other systems have it:
        // OpenVPN on macOS takes the next free utun either way, and gets "dev tun".
        accept("ovpn dev tun0 is handed over as dev tun", "openvpn", "client\ndev tun0\nnobind\n", "client\ndev tun\nnobind\n")
        accept("ovpn dev tun12 and dev-type", "openvpn", "dev\ttun12\ndev-type tun\n", "dev tun\ndev-type tun\n")
        // The inline form of tls-crypt-v2; the form that names a file stays refused.
        accept("ovpn inline tls-crypt-v2", "openvpn", "client\n<tls-crypt-v2>\n-----BEGIN OpenVPN tls-crypt-v2 client key-----\nAAAA\n-----END OpenVPN tls-crypt-v2 client key-----\n</tls-crypt-v2>\n",
               "client\n<tls-crypt-v2>\n-----BEGIN OpenVPN tls-crypt-v2 client key-----\nAAAA\n-----END OpenVPN tls-crypt-v2 client key-----\n</tls-crypt-v2>\n")
        reject("ovpn tls-crypt-v2 with a file", "openvpn", "client\ntls-crypt-v2 client.key\n", line: 2, "\"tls-crypt-v2\" is not supported")
        reject("ovpn tls-crypt-v2 block closed by tls-crypt", "openvpn", "<tls-crypt-v2>\nx\n</tls-crypt>\nup /tmp/x\n", line: 3, "<tls-crypt-v2> contains")
        // A provider profile of the kind that was imported and then refused on Connect.
        let provider = """
            client
            dev tun0
            proto udp
            remote vpn.example.com
            port 1194
            resolv-retry infinite
            nobind
            persist-key
            persist-tun
            remote-cert-tls server
            remote-cert-eku "TLS Web Server Authentication"
            server-poll-timeout 4
            mute-replay-warnings
            ncp-ciphers AES-256-GCM:AES-128-GCM
            pull-filter ignore "dhcp-option DNS6"
            ignore-unknown-option block-outside-dns
            setenv opt block-outside-dns
            block-outside-dns
            setenv CLIENT_CERT 0
            tun-ipv6
            reneg-sec 0
            verb 3
            """
        var kept: [String] = []
        for line in provider.split(separator: "\n").map(String.init) {
            if line.contains("block-outside-dns") || line.hasPrefix("setenv") || line == "tun-ipv6" { continue }
            kept.append(line == "dev tun0" ? "dev tun" : line)
        }
        let handedOver = kept.joined(separator: "\n") + "\n"
        accept("ovpn provider profile", "openvpn", provider, handedOver)
    }

    /// Lines for other clients that OpenVPN 2 on macOS does not act on are dropped, in
    /// exactly these spellings. They never reach OpenVPN.
    static func openVPNIgnoredLines() {
        let dropped = ["block-outside-dns", "ignore-unknown-option block-outside-dns", "setenv opt block-outside-dns", "register-dns",
                       "setenv CLIENT_CERT 0", "setenv CLIENT_CERT 1", "tun-ipv6"]
        for line in dropped {
            accept("ovpn dropped line: \(line)", "openvpn", "client\n" + line + "\nnobind\n", "client\nnobind\n")
        }
        accept("ovpn dropped line with spacing and a comment", "openvpn", "client\n  setenv\topt   block-outside-dns  # Windows only\n", "client\n")
        expect("the list of dropped OpenVPN lines changed",
               VPNPolicy.ignoredOpenVPNLines == Set(dropped.map { $0.split(separator: " ").map(String.init) }))
        reject("ovpn only dropped lines", "openvpn", "block-outside-dns\ntun-ipv6\n", line: nil, "no settings")
        // Everything else these directives can say is still refused.
        let refused: [(String, String)] = [
            ("setenv opt up /tmp/x", "setenv"), ("setenv opt script-security 3", "setenv"), ("setenv opt block-outside-dns extra", "setenv"),
            ("setenv opt", "setenv"), ("setenv CLIENT_CERT 2", "setenv"), ("setenv CLIENT_CERT", "setenv"), ("setenv PATH /tmp", "setenv"),
            ("setenv FORWARD_COMPATIBLE 1", "setenv"), ("setenv client_cert 0", "setenv"), ("setenv-safe CLIENT_CERT 0", "setenv-safe"),
            ("ignore-unknown-option up", "ignore-unknown-option"), ("ignore-unknown-option block-outside-dns up", "ignore-unknown-option"),
            ("ignore-unknown-option", "ignore-unknown-option"), ("block-outside-dns now", "block-outside-dns"),
            ("Block-Outside-DNS", "Block-Outside-DNS"), ("register-dns now", "register-dns"), ("tun-ipv6 1", "tun-ipv6"),
        ]
        for (line, directive) in refused {
            reject("ovpn not a dropped line: \(line)", "openvpn", "client\n" + line + "\n", line: 2, "\"\(directive)\" is not supported")
        }
        accept("ovpn a dropped spelling inside a block is data", "openvpn", "<ca>\nblock-outside-dns\n</ca>\n", "<ca>\nblock-outside-dns\n</ca>\n")
    }

    // MARK: WireGuard

    static func wireGuardAccepted() {
        accept("wg minimal", "wireguard", "[Interface]\nAddress = 10.0.0.1/32\n[Peer]\nAllowedIPs = 0.0.0.0/0",
               "[Interface]\nAddress = 10.0.0.1/32\n[Peer]\nAllowedIPs = 0.0.0.0/0\n")
        let realistic = """
            # Home
            [Interface]
            PrivateKey = \(privateKey)
            Address = 10.8.0.2/24, fd42:42:42::2/64
            DNS = 10.8.0.1, fd42:42:42::1, corp.example.com
            MTU = 1420
            ListenPort = 51820

            [Peer]
            PublicKey = \(publicKey)
            PresharedKey = \(presharedKey)
            AllowedIPs = 0.0.0.0/0, ::/0
            Endpoint = vpn.example.com:51820
            PersistentKeepalive = 25
            """
        let expected = realistic.split(separator: "\n").filter { !$0.hasPrefix("#") }.joined(separator: "\n") + "\n"
        accept("wg realistic profile", "wireguard", realistic, expected)
        accept("wg key case, spacing and trailing comments are normalised", "wireguard",
               "[interface]\r\nprivatekey=\(privateKey)   # mine\r\naddress =10.0.0.2 ,10.0.0.3/32\r\n[PEER]\r\n  publickey\t=\t\(publicKey)\r\nENDPOINT = [2001:db8::1]:51820\r\npersistentkeepalive = OFF\r\n",
               "[Interface]\nPrivateKey = \(privateKey)\nAddress = 10.0.0.2, 10.0.0.3/32\n[Peer]\nPublicKey = \(publicKey)\nEndpoint = [2001:db8::1]:51820\nPersistentKeepalive = off\n")
        accept("wg IPv4 endpoint and zero keepalive", "wireguard",
               "[Peer]\nPublicKey = \(publicKey)\nEndpoint = 203.0.113.7:443\nPersistentKeepalive = 0\nAllowedIPs = 192.168.0.0/16\n",
               "[Peer]\nPublicKey = \(publicKey)\nEndpoint = 203.0.113.7:443\nPersistentKeepalive = 0\nAllowedIPs = 192.168.0.0/16\n")
        accept("wg several peers", "wireguard",
               "[Interface]\nAddress = 10.0.0.2\n[Peer]\nAllowedIPs = 10.1.0.0/16\n[Peer]\nAllowedIPs = 10.2.0.0/16\n",
               "[Interface]\nAddress = 10.0.0.2\n[Peer]\nAllowedIPs = 10.1.0.0/16\n[Peer]\nAllowedIPs = 10.2.0.0/16\n")
        accept("wg comment-only and semicolon lines are dropped", "wireguard",
               "[Interface]\n   # note\n; PostUp = touch /tmp/x\nMTU = 1280 # small\n", "[Interface]\nMTU = 1280\n")
    }

    static func wireGuardRejected() {
        let head = "[Interface]\nAddress = 10.0.0.2/32\n"
        for hook in ["PostUp", "PreUp", "PostDown", "PreDown", "Table", "SaveConfig", "FwMark"] {
            reject("wg \(hook)", "wireguard", head + hook + " = value\n", line: 3, "WireGuard key \"\(hook)\" is not supported.")
        }
        reject("wg uppercase POSTUP (wg-quick matches keys without case)", "wireguard", head + "POSTUP = touch /tmp/x\n", line: 3, "\"POSTUP\" is not supported")
        reject("wg lowercase postup", "wireguard", head + "postup = touch /tmp/x\n", line: 3, "\"postup\" is not supported")
        reject("wg key hidden behind an equals sign", "wireguard", head + "=PostUp = x\n", line: 3, "not supported")
        reject("wg key with a comment inside", "wireguard", head + "PostUp#x = touch /tmp/x\n", line: 3, "Expected [Interface], [Peer]")
        reject("wg unknown section", "wireguard", "[Interface]\n[Hook]\nPostUp = x\n", line: 2, "Expected [Interface], [Peer]")
        reject("wg key before any section", "wireguard", "Address = 10.0.0.2/32\n", line: 1, "\"Address\" appears before")
        reject("wg interface key in a peer", "wireguard", "[Peer]\nDNS = 1.1.1.1\n", line: 2, "\"DNS\" belongs in [Interface]")
        reject("wg peer key in the interface", "wireguard", "[Interface]\nEndpoint = a.example:1\n", line: 2, "\"Endpoint\" belongs in [Peer]")
        reject("wg empty value", "wireguard", "[Interface]\nAddress =\n", line: 2, "\"Address\" must be")
        reject("wg backslash", "wireguard", "[Interface]\nAddress = 10.0.0.2\\\n", line: 2, "Backslashes")
        reject("wg non-ASCII value", "wireguard", "[Interface]\nDNS = caf\u{E9}.example\n", line: 2, "non-ASCII")
        // wg-quick expands Address and DNS unquoted in a root shell.
        for hostile in ["/var/root/[[:graph:]][[:graph:]][[:graph:]]", "/etc/*", "10.0.0.?", "[a-z]", "{a,b}", "$(id)", "`id`", "a;b", "a|b",
                        "a b", "'a'", "\"a\"", "-setdnsservers", "a..b", "~root", "a&b", "a>b", "1.1.1", "1.1.1.1.1", "999.1.1.1", "1.1.1.1/8", "a%b", "a!b"] {
            reject("wg DNS \(hostile)", "wireguard", "[Interface]\nDNS = 1.1.1.1, \(hostile)\n", line: 2, "\"DNS\" must be IP addresses or domain names")
        }
        for hostile in ["/var/root/*", "10.0.0.[12]/32", "10.0.0.2/33", "10.0.0.2/", "10.0.0.2/-1", "10.0.0.2/3 2", "fd00::1/129", "fd00::zz/64",
                        "host.example/24", "10.0.0.2 10.0.0.3", "10.0.0.2/32/1", "$(id)", "10.0.0.2;id", "*", "0x0a.0.0.1", "+1.2.3.4", "fe80::1%en0/64", ""] {
            reject("wg Address \(hostile)", "wireguard", "[Interface]\nAddress = \(hostile), 10.9.9.9\n", line: 2, "\"Address\" must be IP addresses")
            reject("wg AllowedIPs \(hostile)", "wireguard", "[Peer]\nAllowedIPs = 10.9.9.9/32,\(hostile)\n", line: 2, "\"AllowedIPs\" must be IP addresses or networks")
        }
        for bad in ["abc", "-1", "1e3", "67", "65536", "999999", "0x5dc", "1420;id", "$(id)", "*", "14 20"] {
            reject("wg MTU \(bad)", "wireguard", "[Interface]\nMTU = \(bad)\n", line: 2, "\"MTU\" must be a number from 68 to 65535")
        }
        for bad in ["65536", "-1", "http", "51820/udp", "*", "5 1"] {
            reject("wg ListenPort \(bad)", "wireguard", "[Interface]\nListenPort = \(bad)\n", line: 2, "\"ListenPort\" must be a port number")
            reject("wg PersistentKeepalive \(bad)", "wireguard", "[Peer]\nPersistentKeepalive = \(bad)\n", line: 2, "\"PersistentKeepalive\" must be")
        }
        let shortKey = String(privateKey.dropLast(2)) + "="
        let badTail = String(privateKey.dropLast(2)) + "l="
        for (label, value) in [("too short", shortKey), ("too long", privateKey + "="), ("no padding", String(privateKey.dropLast()) + "A"),
                               ("invalid final bits", badTail), ("glob", String(repeating: "*", count: 43) + "="),
                               ("url-safe alphabet", privateKey.replacingOccurrences(of: "+", with: "-")),
                               ("command", "$(cat /etc/passwd)"), ("space inside", "YAnz5TF+lXXJte14tji3 lMNq+hd2rYUIgJBgB3fBmk=")] {
            reject("wg PrivateKey \(label)", "wireguard", "[Interface]\nPrivateKey = \(value)\n", line: 2, "\"PrivateKey\" must be a 44-character base64 key")
            reject("wg PublicKey \(label)", "wireguard", "[Peer]\nPublicKey = \(value)\n", line: 2, "\"PublicKey\" must be a 44-character base64 key")
            reject("wg PresharedKey \(label)", "wireguard", "[Peer]\nPresharedKey = \(value)\n", line: 2, "\"PresharedKey\" must be a 44-character base64 key")
        }
        for bad in ["vpn.example.com", "vpn.example.com:", "vpn.example.com:0", "vpn.example.com:65536", "vpn.example.com:https", ":51820",
                    "[vpn.example.com]:51820", "[10.0.0.1]:51820", "2001:db8::1:51820", "[2001:db8::1]", "[2001:db8::1]51820", "[[2001:db8::1]]:51820",
                    "vpn.example.com:51820 extra", "vpn_[a-z].example:51820", "$(id):51820", "a/b:51820", "*:51820", "-x.example:51820", "[::1%lo0]:51820"] {
            reject("wg Endpoint \(bad)", "wireguard", "[Peer]\nEndpoint = \(bad)\n", line: 2, "\"Endpoint\" must be host:port")
        }
        reject("wg error never echoes a key value", "wireguard", "[Interface]\nPrivateKey = not-a-key-\(privateKey)\n", line: 2, "44-character")
        if case .failure(let error) = check(Data("[Interface]\nPrivateKey = not-a-key-\(privateKey)\n".utf8), "wireguard") {
            expect("wg error message leaked the refused value", !error.localizedDescription.contains("YAnz5TF"))
        }
    }

    // MARK: Both engines

    static func general() {
        reject("unknown kind", "ikev2", "client\n", line: nil, "Unknown VPN type")
        reject("empty kind", "", "client\n", line: nil, "Unknown VPN type")
        reject("ovpn empty", "openvpn", "", line: nil, "no settings")
        reject("ovpn comments only", "openvpn", "# a\n; b\n\n", line: nil, "no settings")
        reject("wg empty", "wireguard", "\n\n", line: nil, "no settings")
        reject("ovpn invalid UTF-8", "openvpn", Data([0x63, 0x6C, 0xFF, 0xFE, 0x0A]), line: nil, "not UTF-8")
        reject("wg invalid UTF-8", "wireguard", Data([0x5B, 0xC3, 0x28]), line: nil, "not UTF-8")
        let filler = Data(String(repeating: "nobind\n", count: 300_000).utf8)
        expect("oversized fixture is larger than the limit", filler.count > VPNPolicy.maximumBytes)
        reject("ovpn oversized input", "openvpn", filler, line: nil, "larger than 2 MB")
        reject("wg oversized input", "wireguard", filler, line: nil, "larger than 2 MB")
        let atLimit = Data(String(repeating: "nobind\n", count: VPNPolicy.maximumBytes / 7).utf8)
        expect("input at the size limit is accepted", atLimit.count <= VPNPolicy.maximumBytes && (try? checkedConfiguration(atLimit, kind: "openvpn")) != nil)
        // An OpenVPN profile is not a WireGuard profile and the reverse.
        reject("wg given an OpenVPN profile", "wireguard", "client\ndev tun\n", line: 1, "Expected [Interface], [Peer]")
        reject("ovpn given a WireGuard profile", "openvpn", "[Interface]\nPostUp = id\n", line: 1, "not supported")

        // Pin the exact allowlists: a new entry must be a deliberate, reviewed change.
        let directives = "allow-compression auth auth-nocache auth-retry auth-user-pass block-ipv6 cipher client comp-lzo compress connect-retry connect-retry-max connect-timeout data-ciphers data-ciphers-fallback dev dev-type dhcp-option disable-dco explicit-exit-notify fast-io float fragment hand-window inactive keepalive key-direction mssfix mute mute-replay-warnings ncp-ciphers nobind ns-cert-type persist-key persist-tun ping ping-exit ping-restart ping-timer-rem port proto pull pull-filter push-peer-info rcvbuf redirect-gateway redirect-private remote remote-cert-eku remote-cert-ku remote-cert-tls remote-random remote-random-hostname reneg-bytes reneg-pkts reneg-sec resolv-retry route route-delay route-ipv6 route-metric route-nopull rport server-poll-timeout sndbuf tls-cipher tls-ciphersuites tls-client tls-exit tls-groups tls-timeout tls-version-min topology tran-window tun-mtu tun-mtu-extra verb verify-x509-name"
        expect("the OpenVPN directive allowlist changed: \(VPNPolicy.openVPNDirectives.sorted().joined(separator: " "))",
               VPNPolicy.openVPNDirectives.sorted() == directives.split(separator: " ").map(String.init))
        expect("the OpenVPN inline block list changed", VPNPolicy.openVPNInlineBlocks.sorted() == ["ca", "cert", "extra-certs", "key", "tls-auth", "tls-crypt", "tls-crypt-v2"])
        expect("the dhcp-option allowlist changed", VPNPolicy.dhcpAddressOptions.union(VPNPolicy.dhcpDomainOptions).sorted() == ["ADAPTER_DOMAIN_SUFFIX", "DNS", "DNS6", "DOMAIN", "DOMAIN-SEARCH"])
        expect("the WireGuard key allowlist changed",
               VPNPolicy.wireGuardKeys.map { $0.name + ($0.section == .interface ? "@i" : "@p") }.sorted()
                   == ["Address@i", "AllowedIPs@p", "DNS@i", "Endpoint@p", "ListenPort@i", "MTU@i", "PersistentKeepalive@p", "PresharedKey@p", "PrivateKey@i", "PublicKey@p"])
        // No allowlisted directive may be one that names a script, a plugin or a file.
        let neverAllowed = ["up", "down", "route-up", "route-pre-down", "ipchange", "tls-verify", "auth-user-pass-verify", "client-connect",
                            "client-disconnect", "learn-address", "dns-updown", "plugin", "config", "script-security", "setenv", "askpass",
                            "management", "log", "log-append", "status", "writepid", "cd", "chroot", "user", "group", "tmp-dir", "dns",
                            "setenv-safe", "ignore-unknown-option", "iproute", "daemon", "pkcs12", "dh", "crl-verify", "http-proxy-user-pass",
                            "tls-crypt-v2", "block-outside-dns", "register-dns", "tun-ipv6"]
        expect("a script, plugin or file directive is in the allowlist", VPNPolicy.openVPNDirectives.isDisjoint(with: neverAllowed))
    }
}
