import AppKit
import Foundation

// Checks for what the app does with configurations and with its profile list:
// - a configuration is checked on import and in the editor with the pipeline of a
//   Connect (vpn-launch's text, then the policy of the service), and a refusal names
//   the line of the text the user sees (Sources/ConfigurationCheck.swift);
// - the engine is told from the content of a file;
// - profiles.json is read record by record and nothing unreadable is lost
//   (Sources/ProfileStore.swift, Profile's decoding in Sources/Core.swift);
// - what saving a profile does with its login (LoginPlan in Sources/Authentication.swift;
//   the Keychain itself is never touched here);
// - the configuration editor keeps what is typed (Sources/PlainTextEditor.swift).
// Everything runs on files in a temporary directory. The run prints each failure and exits 1.

@main enum ProfileCheck {
    static var failures: [String] = []
    static var count = 0

    static func expect(_ label: String, _ condition: Bool) {
        count += 1
        if !condition { failures.append(label) }
    }

    @MainActor static func main() {
        let scratch = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("varco-profiles-" + UUID().uuidString)
        try! FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        checkIsThePipelineOfAConnect(scratch)
        problemsNameTheLineTheUserSees(scratch)
        kindComesFromTheContent()
        textOfAFile()
        profilesDecodeWithDefaults()
        listIsReadRecordByRecord(scratch)
        damagedListIsSetAside(scratch)
        loginPlans()
        editorKeepsWhatIsTyped()
        try? FileManager.default.removeItem(at: scratch)
        for failure in failures { print("FAILED " + failure) }
        print("Profiles and configurations: \(count) checks, \(failures.count) failed.")
        exit(failures.isEmpty ? 0 : 1)
    }

    static func write(_ text: String, to url: URL) {
        try! FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try! Data(text.utf8).write(to: url)
    }

    /// What `ConfigurationCheck.verify` says: nil when the configuration is accepted.
    static func problem(_ text: String, _ kind: Kind, _ folder: URL) -> ConfigurationProblem? {
        do {
            try ConfigurationCheck.verify(text, kind: kind, companions: folder)
            return nil
        } catch let problem as ConfigurationProblem {
            return problem
        } catch {
            failures.append("verify threw an unexpected error: \(error)")
            return ConfigurationProblem(line: nil, companion: nil, reason: "unexpected")
        }
    }

    static let wireGuardKey = "YAnz5TF+lXXJte14tji3zlMNq+hd2rYUIgJBgB3fBmk="

    // MARK: One validator

    /// The app's check and a Connect must agree on every configuration: both go through
    /// `configurationForService` and `checkedConfiguration`. Here the second road is
    /// taken as vpn-launch takes it, from files, and the two answers are compared.
    static func checkIsThePipelineOfAConnect(_ scratch: URL) {
        let folder = scratch.appendingPathComponent("imported from")
        let stored = scratch.appendingPathComponent("stored")
        let session = scratch.appendingPathComponent("session")
        try! FileManager.default.createDirectory(at: session, withIntermediateDirectories: true)
        write("-----BEGIN CERTIFICATE-----\nAAAA\n-----END CERTIFICATE-----\n", to: folder.appendingPathComponent("ca.crt"))
        write("not <a> certificate\n", to: folder.appendingPathComponent("odd.crt"))
        write(folder.path, to: session.appendingPathComponent("configuration-base"))
        let head = "client\ndev tun\nproto udp\nremote vpn.example.com 1194\n"
        let samples: [(label: String, kind: Kind, text: String, accepted: Bool)] = [
            ("plain profile", .openvpn, head, true),
            ("profile with a certificate file", .openvpn, head + "ca ca.crt\nverb 3\n", true),
            ("certificate file behind a byte order mark", .openvpn, "\u{FEFF}ca ca.crt\n" + head, true),
            ("missing certificate file", .openvpn, head + "ca absent.crt\n", false),
            ("certificate file the policy refuses", .openvpn, head + "ca odd.crt\n", false),
            // Accepted by the import of 0.7.3 and refused on Connect:
            ("user", .openvpn, head + "user nobody\n", false),
            ("setenv", .openvpn, head + "setenv SAFE 1\n", false),
            ("auth-user-pass with a file", .openvpn, head + "auth-user-pass creds.txt\n", false),
            ("inline auth-user-pass", .openvpn, head + "<auth-user-pass>\nname\nsecret\n</auth-user-pass>\n", false),
            ("upper case directive", .openvpn, "CLIENT\n", false),
            ("typographic quotes", .openvpn, head + "verify-x509-name \u{201C}CN=server\u{201D} name\n", false),
            ("typographic dash", .openvpn, head + "remote\u{2013}random\n", false),
            // Refused on Connect by 0.7.3 and accepted now:
            ("provider directives", .openvpn, head + "mute-replay-warnings\nserver-poll-timeout 4\npull-filter ignore redirect-gateway\ndev tun0\nport 1194\n", true),
            ("lines for other clients", .openvpn, head + "ignore-unknown-option block-outside-dns\nsetenv opt block-outside-dns\nblock-outside-dns\n", true),
            ("WireGuard profile", .wireguard, "[Interface]\nPrivateKey = \(wireGuardKey)\nAddress = 10.0.0.2/32 # home\n[Peer]\nPublicKey = \(wireGuardKey)\nAllowedIPs = 0.0.0.0/0\n", true),
            ("WireGuard with a byte order mark", .wireguard, "\u{FEFF}[Interface]\nAddress = 10.0.0.2/32\n", true),
            ("WireGuard Table", .wireguard, "[Interface]\nAddress = 10.0.0.2/32\nTable = off\n", false),
            ("WireGuard hook", .wireguard, "[Interface]\nPostUp = touch /tmp/x\n", false),
            ("WireGuard given an OpenVPN profile", .wireguard, head, false),
            ("empty", .openvpn, "\n\n", false),
        ]
        for sample in samples {
            let app = problem(sample.text, sample.kind, folder)
            expect("check: \(sample.label) was \(app == nil ? "accepted" : "refused (\(app!.localizedDescription))")", (app == nil) == sample.accepted)

            // The road of a Connect: vpn-launch reads the stored profile and the recorded
            // folder, the service checks what it was sent.
            let file = stored.appendingPathComponent(sample.kind == .wireguard ? "profile.conf" : "profile.ovpn")
            write(sample.text, to: file)
            var service: String?
            do {
                let sent = try launchConfiguration(kind: sample.kind.rawValue, profile: file, session: session)
                _ = try checkedConfiguration(sent, kind: sample.kind.rawValue)
            } catch let error as PolicyError {
                service = error.reason
            } catch {
                service = "companion"
            }
            expect("check: the app and a Connect disagree about \(sample.label) (app: \(app?.reason ?? "accepted"), Connect: \(service ?? "accepted"))",
                   (app == nil) == (service == nil))
            if let app, let service, service != "companion" {
                expect("check: the app gives another reason than the service for \(sample.label)", app.reason == service)
            }
        }
        // A door has no configuration.
        expect("check: a door profile was checked", problem("anything", .door, folder) == nil)
    }

    static func problemsNameTheLineTheUserSees(_ scratch: URL) {
        let folder = scratch.appendingPathComponent("lines")
        write("one\ntwo\nthree\n", to: folder.appendingPathComponent("ca.crt"))
        write("fine\nnot <fine>\n", to: folder.appendingPathComponent("odd.crt"))

        // The directive and its line, as the audit asked for.
        var found = problem(String(repeating: "nobind\n", count: 13) + "route-noexec\n", .openvpn, folder)
        expect("lines: unexpected problem \(String(describing: found))",
               found == ConfigurationProblem(line: 14, companion: nil, reason: "OpenVPN directive \"route-noexec\" is not supported."))
        expect("lines: unexpected wording", found?.localizedDescription == "Line 14: OpenVPN directive \"route-noexec\" is not supported.")

        // After a file was put inline, the service counts more lines than the user sees:
        // "plugin" is line 4 here and line 9 of what the service is sent.
        found = problem("client\nca ca.crt\nnobind\nplugin x\n", .openvpn, folder)
        expect("lines: a line after an inlined file is reported as \(String(describing: found?.line)), expected 4", found?.line == 4)
        expect("lines: a line of the profile was attributed to a file", found?.companion == nil)

        // A problem inside the file points at the line that names it.
        found = problem("client\nnobind\nca odd.crt\n", .openvpn, folder)
        expect("lines: a problem in a named file is reported as \(String(describing: found))", found?.line == 3 && found?.companion == "ca")
        expect("lines: unexpected wording for a named file",
               found?.localizedDescription == "Line 3, in the file named by \"ca\": The inline block <ca> contains \"<\" or \">\".")

        // A file that is not there is its own error, with the line and the folder.
        found = problem("client\n\ncert client.crt\n", .openvpn, folder)
        expect("lines: a missing file is reported as \(String(describing: found))", found?.line == 3 && found?.companion == nil)
        let wording = found?.localizedDescription ?? ""
        expect("lines: unexpected wording for a missing file: \(wording)",
               wording.hasPrefix("Line 3: the file named by \"cert\" is missing or cannot be read.") && wording.contains("lines"))
        expect("lines: the name of a missing file is repeated", !wording.contains("client.crt"))

        // What the editor could not prevent before: characters the service refuses.
        found = problem("client\nremote \u{201C}vpn.example.com\u{201D} 1194\n", .openvpn, folder)
        expect("lines: typographic quotes are reported as \(String(describing: found))", found?.line == 2 && found?.reason.contains("non-ASCII") == true)

        found = problem("[Interface]\nAddress = 10.0.0.2/32\nTable = off\n", .wireguard, folder)
        expect("lines: WireGuard problem \(String(describing: found))", found?.line == 3 && found?.reason == "WireGuard key \"Table\" is not supported.")
        found = problem("", .wireguard, folder)
        expect("lines: an empty configuration has a line", found?.line == nil && found?.reason == "The configuration has no settings.")

        // Whether a profile needs a login is read from the same text.
        expect("login: auth-user-pass was not seen", ConfigurationCheck.needsLogin("client\n  auth-user-pass  \r\nverb 3\n"))
        expect("login: a profile without auth-user-pass needs a login", !ConfigurationCheck.needsLogin("client\n# auth-user-pass\nauth-nocache\n"))
    }

    // MARK: Import

    static func kindComesFromTheContent() {
        let openvpn = "client\ndev tun\nremote vpn.example.com 1194\n<ca>\nx\n</ca>\n"
        let wireguard = "[Interface]\nAddress = 10.0.0.2/32\n[Peer]\nAllowedIPs = 0.0.0.0/0\n"
        expect("kind: an OpenVPN profile named .conf", ConfigurationCheck.kind(of: openvpn, pathExtension: "conf") == .openvpn)
        expect("kind: an OpenVPN profile named .ovpn", ConfigurationCheck.kind(of: openvpn, pathExtension: "ovpn") == .openvpn)
        expect("kind: a WireGuard profile named .conf", ConfigurationCheck.kind(of: wireguard, pathExtension: "conf") == .wireguard)
        expect("kind: a WireGuard profile named .ovpn", ConfigurationCheck.kind(of: wireguard, pathExtension: "OVPN") == .wireguard)
        expect("kind: lower case section with a comment and a byte order mark",
               ConfigurationCheck.kind(of: "\u{FEFF}# mine\r\n  [interface]  # home\r\nAddress = 10.0.0.2\r\n", pathExtension: "txt") == .wireguard)
        expect("kind: a section name inside a comment", ConfigurationCheck.kind(of: "# [Interface]\nclient\nremote a 1\n", pathExtension: "conf") == .openvpn)
        expect("kind: only inline blocks", ConfigurationCheck.kind(of: "<ca>\nx\n</ca>\n", pathExtension: "conf") == .openvpn)
        expect("kind: only a file reference", ConfigurationCheck.kind(of: "ca ca.crt\n", pathExtension: "conf") == .openvpn)
        // Content that shows neither: the extension decides, as it did before.
        expect("kind: unknown content named .ovpn", ConfigurationCheck.kind(of: "hello\n", pathExtension: "ovpn") == .openvpn)
        expect("kind: unknown content named .conf", ConfigurationCheck.kind(of: "hello\n", pathExtension: "conf") == .wireguard)
        expect("kind: empty file named .conf", ConfigurationCheck.kind(of: "", pathExtension: "conf") == .wireguard)

        expect("paths: the same file under two spellings", ConfigurationCheck.samePath("/tmp/a/../b/client.ovpn", "/tmp/b/client.ovpn"))
        expect("paths: two files", !ConfigurationCheck.samePath("/tmp/a/client.ovpn", "/tmp/b/client.ovpn"))
    }

    static func textOfAFile() {
        expect("text: plain UTF-8", (try? ConfigurationCheck.text(of: Data("client\n".utf8))) == "client\n")
        expect("text: the byte order mark is kept", (try? ConfigurationCheck.text(of: Data("\u{FEFF}client\n".utf8))) == "client\n")
        expect("text: stored text keeps a byte order mark", ConfigurationCheck.normalised("\u{FEFF}[Interface]\n") == "[Interface]\n")
        expect("text: text without a mark was changed", ConfigurationCheck.normalised("client\r\n") == "client\r\n")
        var wide = Data([0xFF, 0xFE])
        wide.append("client\r\n".data(using: .utf16LittleEndian)!)
        expect("text: UTF-16 as Windows writes it", (try? ConfigurationCheck.text(of: wide)) == "client\r\n")
        expect("text: bytes that are not text were accepted", (try? ConfigurationCheck.text(of: Data([0x63, 0xFF, 0xFE, 0x0A]))) == nil)
        expect("text: an oversized file was accepted", (try? ConfigurationCheck.text(of: Data(count: VPNPolicy.maximumBytes + 1))) == nil)
    }

    // MARK: Profile list

    static let office = "11111111-1111-4111-8111-111111111111"
    static let home = "22222222-2222-4222-8222-222222222222"
    static let other = "33333333-3333-4333-8333-333333333333"

    static func profilesDecodeWithDefaults() {
        // Only the identifier and the kind are needed. The decoder of 0.7.3 refused a
        // record without "pause", and with it the whole list.
        let minimal = Data("{\"id\":\"\(office)\",\"kind\":\"wireguard\"}".utf8)
        let decoded = try? JSONDecoder().decode(Profile.self, from: minimal)
        expect("decode: a record with only id and kind was refused", decoded != nil)
        if let decoded {
            let fresh = Profile(id: decoded.id, name: "Unnamed profile", path: "", kind: .wireguard)
            expect("decode: missing fields did not take the values of a new profile", decoded == fresh)
        }
        expect("decode: a record without an identifier was accepted", (try? JSONDecoder().decode(Profile.self, from: Data("{\"kind\":\"door\",\"name\":\"x\"}".utf8))) == nil)
        expect("decode: an unknown kind was accepted", (try? JSONDecoder().decode(Profile.self, from: Data("{\"id\":\"\(office)\",\"kind\":\"ikev2\"}".utf8))) == nil)
        expect("decode: a field of the wrong type was accepted", (try? JSONDecoder().decode(Profile.self, from: Data("{\"id\":\"\(office)\",\"kind\":\"door\",\"pause\":\"long\"}".utf8))) == nil)

        // Every field survives a round trip, and the list is still what 0.7.3 reads and writes.
        var full = Profile(name: "Office", path: "/tmp/office.ovpn", kind: .openvpn)
        full.sourcePath = "/tmp/original/office.ovpn"
        full.usesKeychain = true
        full.systemService = UUID()
        full.knocking = true
        full.host = "gate.example.org"
        full.sequence = "1000:tcp 2000:udp"
        full.interval = 150
        full.pause = 900
        full.checkHost = "inside.example.org"
        full.checkPort = 443
        full.periodicChecks = false
        full.checkMinutes = 7
        full.autoReopen = true
        full.openOnLaunch = true
        let door = Profile(name: "Door", path: "", kind: .door, knocking: true)
        let plain = try! JSONEncoder().encode([full, door])
        expect("decode: a list written by 0.7.3 is read differently", (try? ProfileList.decode(plain))?.profiles == [full, door])
        expect("decode: a list written by 0.7.3 has unreadable records", (try? ProfileList.decode(plain))?.unreadable.isEmpty == true)
        let written = try! ProfileList.encode([full, door])
        expect("decode: the list is no longer an array of profiles", (try? JSONDecoder().decode([Profile].self, from: written)) == [full, door])
    }

    static func sameJSON(_ first: Data, _ second: Data) -> Bool {
        guard let a = try? JSONSerialization.jsonObject(with: first, options: .fragmentsAllowed) as? NSObject,
              let b = try? JSONSerialization.jsonObject(with: second, options: .fragmentsAllowed) as? NSObject else { return false }
        return a.isEqual(b)
    }

    static func listIsReadRecordByRecord(_ scratch: URL) {
        let folder = scratch.appendingPathComponent("list")
        try! FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let good = "{\"id\":\"\(office)\",\"name\":\"Office\",\"path\":\"/tmp/office.ovpn\",\"kind\":\"openvpn\",\"knocking\":false,\"host\":\"\",\"sequence\":\"\",\"interval\":200,\"pause\":500}"
        let sparse = "{\"id\":\"\(home)\",\"name\":\"Home\",\"path\":\"/tmp/home.conf\",\"kind\":\"wireguard\"}"
        let future = "{\"id\":\"\(other)\",\"name\":\"Later\",\"path\":\"/tmp/later\",\"kind\":\"ikev2\",\"extra\":{\"a\":[1,2.5,null,true]}}"
        let twice = "{\"id\":\"\(office)\",\"name\":\"Office again\",\"path\":\"/tmp/copy.ovpn\",\"kind\":\"openvpn\"}"
        let text = "[" + [good, future, sparse, "42", twice, "\"note\""].joined(separator: ",\n") + "]"
        let data = Data(text.utf8)

        // What 0.7.3 did with this file: nothing loads, and nothing can be saved.
        expect("list: the plain decoder reads a list with a foreign record", (try? JSONDecoder().decode([Profile].self, from: data)) == nil)

        let stored = try? ProfileList.decode(data)
        expect("list: readable profiles \(stored?.profiles.map(\.name) ?? [])", stored?.profiles.map(\.name) == ["Office", "Home"])
        expect("list: \(stored?.unreadable.count ?? -1) records kept aside, expected 4", stored?.unreadable.count == 4)
        if let unreadable = stored?.unreadable, unreadable.count == 4 {
            expect("list: the foreign record was changed", sameJSON(unreadable[0], Data(future.utf8)))
            expect("list: the number was changed", sameJSON(unreadable[1], Data("42".utf8)))
            expect("list: the second record of an identifier was changed", sameJSON(unreadable[2], Data(twice.utf8)))
            expect("list: the string was changed", sameJSON(unreadable[3], Data("\"note\"".utf8)))
        }

        // Through the file: load, change, save, load again.
        let url = folder.appendingPathComponent("profiles.json")
        try! data.write(to: url)
        var file = ProfileFile(url: url)
        var profiles = (try? file.load()) ?? []
        expect("file: loaded \(profiles.count) profiles, expected 2", profiles.count == 2)
        expect("file: a list with unreadable records counts as damaged", !file.damaged)
        expect("file: unexpected remark \(file.remark ?? "nil")",
               file.remark?.hasPrefix("4 profiles in the list could not be read and are not shown. They stay in profiles.json") == true)
        profiles[0].name = "Office renamed"
        profiles.append(Profile(name: "New door", path: "", kind: .door, knocking: true))
        let kept = try? file.save(profiles)
        expect("file: saving a readable list set a file aside", kept == .some(nil))
        expect("file: the save left other files behind: \((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [])",
               (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) == ["profiles.json"])
        var again = ProfileFile(url: url)
        let reloaded = (try? again.load()) ?? []
        expect("file: after the save the profiles are \(reloaded.map(\.name))", reloaded == profiles)
        expect("file: after the save \(again.unreadable.count) unreadable records are left, expected 4", again.unreadable.count == 4)
        if again.unreadable.count == 4 {
            expect("file: the foreign record did not survive the save", sameJSON(again.unreadable[0], Data(future.utf8)))
            expect("file: the second record of an identifier did not survive the save", sameJSON(again.unreadable[2], Data(twice.utf8)))
        }
        // Removing every profile still keeps them. The second record of an identifier
        // is a profile again once the first one is gone.
        _ = try? again.save([])
        var emptied = ProfileFile(url: url)
        expect("file: an emptied list shows something else than the hidden record", (try? emptied.load())?.map(\.name) == ["Office again"])
        expect("file: an emptied list lost unreadable records", emptied.unreadable.count == 3)

        var single = ProfileFile(url: folder.appendingPathComponent("one.json"))
        try! Data("[\(good),{\"kind\":\"door\"}]".utf8).write(to: single.url)
        _ = try? single.load()
        expect("file: unexpected remark for one record: \(single.remark ?? "nil")",
               single.remark?.hasPrefix("1 profile in the list could not be read and is not shown. It stays in one.json") == true)

        // No file yet: an empty list, and the first save creates it.
        var fresh = ProfileFile(url: folder.appendingPathComponent("new/profiles.json"))
        try! FileManager.default.createDirectory(at: fresh.url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let first = Profile(name: "First", path: "", kind: .door)
        expect("file: a missing file is not an empty list", (try? fresh.load())?.isEmpty == true && fresh.remark == nil)
        expect("file: the first save failed", (try? fresh.save([first])) == .some(nil))
        expect("file: the first save wrote something else", (try? JSONDecoder().decode([Profile].self, from: Data(contentsOf: fresh.url))) == [first])
    }

    static func damagedListIsSetAside(_ scratch: URL) {
        let folder = scratch.appendingPathComponent("damaged")
        try! FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("profiles.json")
        let wreck = Data("[{\"id\":\"\(office)\",\"name\":\"Off".utf8)
        try! wreck.write(to: url)
        var file = ProfileFile(url: url)
        let loaded = try? file.load()
        expect("damaged: the load failed or found profiles", loaded?.isEmpty == true)
        expect("damaged: the file does not count as damaged", file.damaged)
        expect("damaged: unexpected remark \(file.remark ?? "nil")",
               file.remark?.contains("is damaged and could not be read") == true && file.remark?.contains("kept under a new name") == true)
        expect("damaged: loading changed the file", (try? Data(contentsOf: url)) == wreck)

        // 2026-11-29 10:15:00 in this Mac's time zone, whatever that is.
        var parts = DateComponents()
        parts.year = 2026
        parts.month = 11
        parts.day = 29
        parts.hour = 10
        parts.minute = 15
        let moment = Calendar(identifier: .gregorian).date(from: parts)!
        let profile = Profile(name: "First", path: "", kind: .door)
        let kept = (try? file.save([profile], now: moment)) ?? nil
        expect("damaged: the file was set aside as \(kept?.lastPathComponent ?? "nothing")", kept?.lastPathComponent == "profiles.damaged-20261129-101500.json")
        expect("damaged: the copy is not the damaged file", kept.flatMap { try? Data(contentsOf: $0) } == wreck)
        expect("damaged: the new list was not written", (try? JSONDecoder().decode([Profile].self, from: Data(contentsOf: url))) == [profile])
        expect("damaged: the file still counts as damaged", !file.damaged)
        expect("damaged: a second save set a file aside again", (try? file.save([profile, profile], now: moment)) == .some(nil))

        // The same second again, for another damaged file: the first copy is not replaced.
        try! Data("{}".utf8).write(to: url)
        var second = ProfileFile(url: url)
        _ = try? second.load()
        expect("damaged: a file that is not a list was read", second.damaged)
        let other = (try? second.save([], now: moment)) ?? nil
        expect("damaged: the second copy is named \(other?.lastPathComponent ?? "nothing")", other?.lastPathComponent == "profiles.damaged-20261129-101500-2.json")
        expect("damaged: the first copy was replaced", kept.flatMap { try? Data(contentsOf: $0) } == wreck)

        // A file that cannot be read at all is not replaced by an empty list: the load
        // fails, and Model refuses to save.
        let blocked = folder.appendingPathComponent("blocked.json")
        try! FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: true)
        var unreadable = ProfileFile(url: blocked)
        expect("damaged: a file that cannot be read was loaded as a list", (try? unreadable.load()) == nil)
    }

    // MARK: Login

    static func loginPlans() {
        let login = VPNLogin(username: "name", password: "word")
        func plan(_ change: LoginChange, kind: Kind = .openvpn, saved: Bool, bound: Bool = false) -> LoginPlan? {
            try? LoginPlan.make(change, kind: kind, saved: saved, bound: bound)
        }
        // Saving a profile whose login stays needs nothing from the Keychain, so it works
        // while the item cannot be read.
        expect("login: keeping a saved login touches the Keychain", plan(.keep, saved: true) == LoginPlan(usesKeychain: true, step: .nothing))
        expect("login: keeping no login", plan(.keep, saved: false) == LoginPlan(usesKeychain: nil, step: .nothing))
        expect("login: a new login", plan(.replace(login), saved: false) == LoginPlan(usesKeychain: true, step: .write(login)))
        expect("login: replacing does not depend on the old item", plan(.replace(login), saved: true, bound: true) == LoginPlan(usesKeychain: true, step: .write(login)))
        expect("login: half a login is a login", plan(.replace(VPNLogin(username: "name", password: "")), saved: false)?.step == .write(VPNLogin(username: "name", password: "")))
        expect("login: an empty replacement was accepted", plan(.replace(VPNLogin()), saved: true) == nil)
        expect("login: removing", plan(.remove, saved: true) == LoginPlan(usesKeychain: nil, step: .delete))
        expect("login: removing what is not there", plan(.remove, saved: false) == LoginPlan(usesKeychain: nil, step: .nothing))
        // A login of an older version, saved for a macOS VPN service, is stored for the
        // profile when the user saves the profile: the gate AI.md asks to keep.
        expect("login: a bound login is not stored again on save", plan(.keep, saved: true, bound: true) == LoginPlan(usesKeychain: true, step: .rebind))
        expect("login: a bound flag without a login", plan(.keep, saved: false, bound: true) == LoginPlan(usesKeychain: nil, step: .nothing))
        expect("login: a profile that is not OpenVPN has a login", plan(.replace(login), kind: .wireguard, saved: false) == LoginPlan(usesKeychain: nil, step: .nothing))
        expect("login: a door has a login", plan(.keep, kind: .door, saved: false) == LoginPlan(usesKeychain: nil, step: .nothing))
        for issue in [LoginIssue.unreadable, .missing, .bound] {
            expect("login: no advice for \(issue)", !issue.advice.isEmpty)
        }
    }

    // MARK: Editor

    @MainActor static func editorKeepsWhatIsTyped() {
        // The system settings that are on by default on a new Mac, whatever this Mac has.
        UserDefaults.standard.setVolatileDomain([
            "NSAutomaticQuoteSubstitutionEnabled": true,
            "NSAutomaticDashSubstitutionEnabled": true,
            "NSAutomaticTextReplacementEnabled": true,
            "NSAutomaticSpellingCorrectionEnabled": true,
        ], forName: UserDefaults.argumentDomain)
        let ordinary = NSTextView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
        if !(ordinary.isAutomaticQuoteSubstitutionEnabled && ordinary.isAutomaticDashSubstitutionEnabled) {
            // Without this the checks below would pass for any text view.
            expect("editor: an ordinary text view does not follow the forced settings, so the check proves nothing", false)
        }
        let scroll = PlainTextEditor.makeScrollView()
        guard let view = scroll.documentView as? NSTextView else {
            expect("editor: the scroll view has no text view", false)
            return
        }
        expect("editor: quotes are substituted", !view.isAutomaticQuoteSubstitutionEnabled)
        expect("editor: dashes are substituted", !view.isAutomaticDashSubstitutionEnabled)
        expect("editor: text is replaced", !view.isAutomaticTextReplacementEnabled)
        expect("editor: spelling is corrected", !view.isAutomaticSpellingCorrectionEnabled)
        expect("editor: words are completed", !view.isAutomaticTextCompletionEnabled)
        expect("editor: links are detected", !view.isAutomaticLinkDetectionEnabled)
        expect("editor: data is detected", !view.isAutomaticDataDetectionEnabled)
        expect("editor: spelling is checked", !view.isContinuousSpellCheckingEnabled)
        expect("editor: spaces are adjusted around pasted words", !view.smartInsertDeleteEnabled)
        expect("editor: rich text", !view.isRichText)
        expect("editor: no undo", view.allowsUndo)
        expect("editor: no find bar", view.usesFindBar)
        expect("editor: not editable", view.isEditable)
        expect("editor: the font is not monospaced", view.font?.isFixedPitch == true)

        // The text arrives unchanged, and comes back unchanged.
        let typed = "verify-x509-name \"CN=server\" name\n--remote 'a' -- b...\n(c) 1/2\n"
        view.string = typed
        expect("editor: the text was changed", view.string == typed)

        // A refused line is selected by its number.
        let text = "client\r\ndev tun\n\nlast"
        func line(_ number: Int) -> String? {
            PlainTextEditor.range(ofLine: number, in: text).map { (text as NSString).substring(with: $0) }
        }
        expect("editor: line 1 is \(line(1) ?? "nil")", line(1) == "client\r")
        expect("editor: line 2 is \(line(2) ?? "nil")", line(2) == "dev tun")
        expect("editor: line 3 is \(line(3) ?? "nil")", line(3) == "")
        expect("editor: line 4 is \(line(4) ?? "nil")", line(4) == "last")
        expect("editor: line 5 exists", line(5) == nil)
        expect("editor: line 0 exists", line(0) == nil)
        expect("editor: a line of an empty text", PlainTextEditor.range(ofLine: 1, in: "") == NSRange(location: 0, length: 0))
    }
}
