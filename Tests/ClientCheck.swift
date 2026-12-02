import Foundation

// Checks for what vpn-launch does before it talks to the service: putting the files an
// OpenVPN profile names into the configuration (Service/Companions.swift) and reading
// the login from the descriptor it inherited (Service/Client/Launch.swift). The result
// of the first is fed to the service policy, which is what happens to it in production.
// The run prints each failure and exits 1.

@main enum ClientCheck {
    static var failures: [String] = []
    static var count = 0

    static func expect(_ label: String, _ condition: Bool) {
        count += 1
        if !condition { failures.append(label) }
    }

    static func main() {
        signal(SIGPIPE, SIG_IGN)
        let scratch = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("varco-client-" + UUID().uuidString)
        try! FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        companionFilesAreInlined(scratch)
        sentLinesLeadBackToTheProfile(scratch)
        launchConfigurationFollowsTheRecordedBase(scratch)
        loginIsReadFromADescriptor()
        try? FileManager.default.removeItem(at: scratch)
        for failure in failures { print("FAILED " + failure) }
        print("Client: \(count) checks, \(failures.count) failed.")
        exit(failures.isEmpty ? 0 : 1)
    }

    static func write(_ text: String, to url: URL) {
        try! FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try! Data(text.utf8).write(to: url)
    }

    // MARK: Companion files

    static func companionFilesAreInlined(_ scratch: URL) {
        let base = scratch.appendingPathComponent("original files")
        let elsewhere = scratch.appendingPathComponent("elsewhere")
        write("CA-BODY", to: base.appendingPathComponent("ca.crt"))
        write("CERT-BODY\n", to: base.appendingPathComponent("keys/client one.crt"))
        write("KEY-BODY", to: base.appendingPathComponent("client key.pem"))
        write("QUOTE-BODY", to: base.appendingPathComponent("it's.pem"))
        write("TA-BODY", to: base.appendingPathComponent("ta.key"))
        write("CRYPT-BODY", to: elsewhere.appendingPathComponent("crypt.key"))
        write("EXTRA-BODY", to: base.appendingPathComponent("extra.pem"))
        write("V2-BODY", to: base.appendingPathComponent("client v2.key"))

        let profile = [
            "client",
            "remote vpn.example 1194",
            "ca ca.crt",
            "  CERT \"keys/client one.crt\"   # the client certificate",
            "key 'client key.pem'\r",
            "\ttls-auth ta.key 1 ; shared",
            "tls-crypt " + elsewhere.appendingPathComponent("crypt.key").path,
            "extra-certs ./extra.pem",
            "tls-crypt-v2 \"client v2.key\"",
            "Extra-Certs \"it's.pem\"",
            "key-direction 0",
            "verb 3",
        ].joined(separator: "\n") + "\n"
        let expected = [
            "client",
            "remote vpn.example 1194",
            "<ca>\nCA-BODY\n</ca>",
            "<cert>\nCERT-BODY\n\n</cert>",
            // The carriage return of a CRLF line stays where the line ended.
            "<key>\nKEY-BODY\n</key>\r",
            "<tls-auth>\nTA-BODY\n</tls-auth>\nkey-direction 1",
            "<tls-crypt>\nCRYPT-BODY\n</tls-crypt>",
            "<extra-certs>\nEXTRA-BODY\n</extra-certs>",
            "<tls-crypt-v2>\nV2-BODY\n</tls-crypt-v2>",
            "<extra-certs>\nQUOTE-BODY\n</extra-certs>",
            "key-direction 0",
            "verb 3",
        ].joined(separator: "\n") + "\n"
        let inlined = (try? inlinedConfiguration(of: profile, relativeTo: base))?.text
        expect("companions: unexpected result:\n\(inlined ?? "nil")", inlined == expected)

        // What production does next: the policy takes the result and refuses the original.
        let accepted = [
            "client",
            "remote vpn.example 1194",
            "ca ca.crt",
            "cert \"keys/client one.crt\"",
            "key 'client key.pem'",
            "tls-auth ta.key 1",
            "verb 3",
        ].joined(separator: "\n") + "\n"
        if let text = (try? inlinedConfiguration(of: accepted, relativeTo: base))?.text {
            let checked = try? checkedConfiguration(Data(text.utf8), kind: "openvpn")
            let rebuilt = checked.map { String(decoding: $0, as: UTF8.self) } ?? ""
            expect("companions: the policy refused an inlined profile", checked != nil)
            expect("companions: the policy dropped inlined content", ["CA-BODY", "CERT-BODY", "KEY-BODY", "TA-BODY", "key-direction 1"].allSatisfy { rebuilt.contains($0) })
        } else {
            expect("companions: a profile with readable files was refused", false)
        }
        // A profile saved with CRLF line ends takes the same road.
        let windows = accepted.replacingOccurrences(of: "\n", with: "\r\n")
        if let text = (try? inlinedConfiguration(of: windows, relativeTo: base))?.text {
            let checked = try? checkedConfiguration(Data(text.utf8), kind: "openvpn")
            let rebuilt = checked.map { String(decoding: $0, as: UTF8.self) } ?? ""
            expect("companions: the policy refused an inlined CRLF profile", checked != nil)
            expect("companions: the policy dropped inlined content of a CRLF profile",
                   ["CA-BODY", "CERT-BODY", "KEY-BODY", "TA-BODY", "key-direction 1", "verb 3"].allSatisfy { rebuilt.contains($0) })
        } else {
            expect("companions: a CRLF profile with readable files was refused", false)
        }
        expect("companions: the policy accepts a file name, so inlining would not be needed",
               (try? checkedConfiguration(Data(accepted.utf8), kind: "openvpn")) == nil)

        // Lines that are not file references stay as they are.
        let untouched = [
            "<ca>",
            "key material that is not a directive",
            "</ca>",
            "# ca ca.crt",
            "; cert ca.crt",
            "cert-file ca.crt",
            "keysize 256",
            "pkcs12 ca.crt",
            "auth-user-pass",
            "ca",
            "tls-auth ta.key 1 extra",
        ].joined(separator: "\n") + "\n"
        let kept = (try? inlinedConfiguration(of: untouched, relativeTo: base))?.text
        expect("companions: a line that names no companion file was changed:\n\(kept ?? "nil")",
               kept == untouched)
        expect("companions: text without directives was changed", (try? inlinedConfiguration(of: "", relativeTo: base).text) == "")

        // A file that is missing or is not text names the directive and its line, not the path.
        write("", to: base.appendingPathComponent("binary.p12"))
        try! Data([0xFF, 0xFE, 0x00, 0x80]).write(to: base.appendingPathComponent("binary.p12"))
        let failing: [(String, CompanionFileError)] = [
            ("client\n\nca missing-secret-name.crt\n", CompanionFileError(directive: "ca", line: 3)),
            ("KEY binary.p12\n", CompanionFileError(directive: "key", line: 1)),
            ("ca ca.crt\r\ncert ca.crt\r\ntls-crypt nowhere/crypt.key\r\n", CompanionFileError(directive: "tls-crypt", line: 3)),
            // The first unreadable file is the one reported.
            ("ca ca.crt\ncert absent.crt\nkey absent.key\n", CompanionFileError(directive: "cert", line: 2)),
            // A name that is neither bare nor properly quoted is taken literally, and no such file exists.
            ("key 'it's.pem'\n", CompanionFileError(directive: "key", line: 1)),
        ]
        for (text, expectedError) in failing {
            do {
                _ = try inlinedConfiguration(of: text, relativeTo: base)
                expect("companions: an unreadable file was accepted (\(expectedError.directive))", false)
            } catch let error as CompanionFileError {
                expect("companions: wrong error \(error) for \(expectedError.directive)", error == expectedError)
                expect("companions: the message repeats the file name", !error.localizedDescription.contains("missing-secret-name"))
            } catch {
                expect("companions: unexpected error type \(error)", false)
            }
        }
        expect("companions: unexpected wording",
               CompanionFileError(directive: "ca", line: 3).localizedDescription == "Line 3: the file named by \"ca\" could not be read.")
    }

    /// The service numbers the lines of what it was sent. The app shows a refusal next
    /// to the text the user edits, so a sent line must lead back to its line there.
    static func sentLinesLeadBackToTheProfile(_ scratch: URL) {
        let base = scratch.appendingPathComponent("origins")
        write("one\ntwo\nthree", to: base.appendingPathComponent("ca.crt"))
        write("single", to: base.appendingPathComponent("ta.key"))
        let profile = "client\nca ca.crt\nnobind\ntls-auth ta.key 1\nverb 3\n"
        guard let sent = try? inlinedConfiguration(of: profile, relativeTo: base) else {
            expect("origins: a readable profile was refused", false)
            return
        }
        expect("origins: unexpected list \(sent.companions)", sent.companions == [
            InlinedCompanion(directive: "ca", line: 2, addedLines: 4),
            InlinedCompanion(directive: "tls-auth", line: 4, addedLines: 3),
        ])
        // Sent lines: 1 client, 2-6 the <ca> block, 7 nobind, 8-10 <tls-auth>, 11 key-direction, 12 verb.
        let expected: [(sent: Int, line: Int, companion: String?)] = [
            (1, 1, nil), (2, 2, "ca"), (4, 2, "ca"), (6, 2, "ca"), (7, 3, nil), (8, 4, "tls-auth"), (11, 4, "tls-auth"), (12, 5, nil), (13, 6, nil),
        ]
        for item in expected {
            let origin = sent.origin(ofLine: item.sent)
            expect("origins: sent line \(item.sent) led to \(origin), expected line \(item.line) \(item.companion ?? "-")",
                   origin.line == item.line && origin.companion == item.companion)
        }
        // The same numbers through the policy: "verb" is on line 5 of the profile and 12 of what is sent.
        let refused = profile.replacingOccurrences(of: "verb 3", with: "plugin x")
        if let text = try? inlinedConfiguration(of: refused, relativeTo: base) {
            do {
                _ = try checkedConfiguration(Data(text.text.utf8), kind: "openvpn")
                expect("origins: the policy accepted a plugin", false)
            } catch let error as PolicyError {
                expect("origins: the policy reported line \(String(describing: error.line)), expected 12", error.line == 12)
                expect("origins: line 12 does not lead back to line 5", error.line.map { text.origin(ofLine: $0).line } == 5)
            } catch {
                expect("origins: unexpected error \(error)", false)
            }
        }

        // What is sent for each kind. A byte order mark is dropped, as the service does,
        // so that a file reference on the first line is found with or without it.
        let marked = "\u{FEFF}ca ca.crt\nclient\n"
        let openvpn = try? configurationForService(marked, kind: "openvpn", relativeTo: base)
        expect("sent: a first line behind a byte order mark was not put inline", openvpn?.text == "<ca>\none\ntwo\nthree\n</ca>\nclient\n")
        let wireguard = try? configurationForService("\u{FEFF}[Interface]\nca ca.crt\n", kind: "wireguard", relativeTo: base)
        expect("sent: a WireGuard configuration was rewritten", wireguard == InlinedConfiguration(text: "[Interface]\nca ca.crt\n", companions: []))
    }

    static func launchConfigurationFollowsTheRecordedBase(_ scratch: URL) {
        let original = scratch.appendingPathComponent("imported from")
        let stored = scratch.appendingPathComponent("stored")
        let session = scratch.appendingPathComponent("session")
        try! FileManager.default.createDirectory(at: session, withIntermediateDirectories: true)
        write("ORIGINAL-CA", to: original.appendingPathComponent("ca.crt"))
        let profile = stored.appendingPathComponent("profile.ovpn")
        write("client\nca ca.crt\n", to: profile)

        // Without a recorded base, names resolve next to the profile, where nothing is.
        expect("launch: the base is not the profile's directory", companionBase(profile: profile, session: session).standardizedFileURL.path == stored.standardizedFileURL.path)
        expect("launch: a missing companion file was accepted", (try? launchConfiguration(kind: "openvpn", profile: profile, session: session)) == nil)

        // The app records where an imported profile came from.
        write(original.path, to: session.appendingPathComponent("configuration-base"))
        let data = try? launchConfiguration(kind: "openvpn", profile: profile, session: session)
        expect("launch: the recorded base was not used", data == Data("client\n<ca>\nORIGINAL-CA\n</ca>\n".utf8))

        // A WireGuard configuration is sent as it is, and a missing profile is an error.
        let wireguard = stored.appendingPathComponent("wg.conf")
        write("[Interface]\nkey = value\nca ca.crt\n", to: wireguard)
        expect("launch: a WireGuard configuration was rewritten",
               (try? launchConfiguration(kind: "wireguard", profile: wireguard, session: session)) == Data("[Interface]\nkey = value\nca ca.crt\n".utf8))
        expect("launch: a missing profile was accepted",
               (try? launchConfiguration(kind: "openvpn", profile: stored.appendingPathComponent("absent.ovpn"), session: session)) == nil)
    }

    // MARK: Login

    static func makePipe() -> (read: Int32, write: Int32) {
        var ends: [Int32] = [-1, -1]
        precondition(pipe(&ends) == 0)
        return (ends[0], ends[1])
    }

    static func send(_ bytes: Data, to descriptor: Int32) {
        bytes.withUnsafeBytes { buffer in
            _ = Darwin.write(descriptor, buffer.baseAddress, buffer.count)
        }
    }

    static func loginIsReadFromADescriptor() {
        // What the app does: the login is in the pipe and the writing end is closed
        // before the reader even exists.
        var ends = makePipe()
        send(Data("name\np\u{E4}ss word\n".utf8), to: ends.write)
        close(ends.write)
        expect("login: not read from a closed pipe", readLogin(from: ends.read) == Data("name\np\u{E4}ss word\n".utf8))
        close(ends.read)

        // A writer that keeps its end open must not make the reader wait for the end.
        ends = makePipe()
        send(Data("name\nsecret\n".utf8), to: ends.write)
        var started = Date()
        expect("login: not read while the writer is still there", readLogin(from: ends.read, within: 5) == Data("name\nsecret\n".utf8))
        expect("login: waited for the writer to close", Date().timeIntervalSince(started) < 2)
        close(ends.write)
        close(ends.read)

        // A login that arrives in pieces.
        ends = makePipe()
        let writer = ends.write
        Thread.detachNewThread {
            for piece in ["na", "me\nsec", "ret", "\n"] {
                send(Data(piece.utf8), to: writer)
                Thread.sleep(forTimeInterval: 0.05)
            }
        }
        expect("login: pieces were not put together", readLogin(from: ends.read, within: 5) == Data("name\nsecret\n".utf8))
        close(ends.write)
        close(ends.read)

        // An incomplete login is passed on as it is: the service refuses it.
        ends = makePipe()
        send(Data("name\n".utf8), to: ends.write)
        close(ends.write)
        expect("login: an incomplete login was not returned as it arrived", readLogin(from: ends.read) == Data("name\n".utf8))
        close(ends.read)

        // Nothing to read: the null device, and a pipe nobody writes to.
        let null = open("/dev/null", O_RDONLY)
        expect("login: the null device produced a login", readLogin(from: null) == nil)
        close(null)
        ends = makePipe()
        started = Date()
        expect("login: an idle pipe produced a login", readLogin(from: ends.read, within: 0.3) == nil)
        let waited = Date().timeIntervalSince(started)
        expect("login: the wait for an idle pipe was \(waited) s, not about 0.3 s", waited >= 0.25 && waited < 3)
        close(ends.write)
        close(ends.read)

        // More than the limit is refused, whatever it contains.
        ends = makePipe()
        send(Data(repeating: 120, count: 300), to: ends.write)
        close(ends.write)
        expect("login: input beyond the limit was accepted", readLogin(from: ends.read, limit: 200) == nil)
        close(ends.read)
        ends = makePipe()
        send(Data(repeating: 120, count: 200), to: ends.write)
        close(ends.write)
        expect("login: input at the limit was refused", readLogin(from: ends.read, limit: 200)?.count == 200)
        close(ends.read)
    }
}
