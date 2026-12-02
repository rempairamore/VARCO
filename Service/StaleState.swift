import Foundation

/// Removes what a supervisor left behind when it was killed before it could clean up:
/// its private working directories (a WireGuard one holds the configuration with the
/// private key) and a WireGuard interface that nobody supervises any more.
///
/// Call it only while no session is running, that is when the service starts. It
/// touches nothing outside `run` and `wireguard`, and only names VARCO itself creates.
/// Returns one line per action for the log.
func removeStaleTunnelState(run: URL, wireguard: URL? = nil) -> [String] {
    let files = FileManager.default
    // wg-quick keeps its name files and control sockets in <run>/wireguard.
    let wireguard = wireguard ?? run.appendingPathComponent("wireguard", isDirectory: true)
    var actions: [String] = []
    let names = (try? files.contentsOfDirectory(atPath: run.path)) ?? []
    for name in names.sorted() {
        let item = run.appendingPathComponent(name)
        guard isRealDirectory(item) else { continue }
        if let suffix = suffix(of: name, after: "varco."), isTemporarySuffix(suffix) {
            // tunnel.sh names the interface after its working directory: v<suffix>.
            actions += removeInterface(named: "v" + suffix, in: wireguard)
        } else if let suffix = suffix(of: name, after: "varco-auth."), isTemporarySuffix(suffix) {
            // The credential channel of an OpenVPN session started by VARCO 0.7.3 or
            // earlier. Later versions keep the login inside the session directory.
        } else if let suffix = suffix(of: name, after: "varco-session-"), UUID(uuidString: suffix) != nil {
            // The validated configuration the service wrote for a session.
        } else {
            continue
        }
        if (try? files.removeItem(at: item)) != nil {
            actions.append("removed leftover " + name)
        }
    }
    return actions
}

/// Removing the control socket is how `wg-quick down` stops a tunnel: wireguard-go exits,
/// the utun interface goes with it and wg-quick's monitor restores routes and DNS.
private func removeInterface(named name: String, in wireguard: URL) -> [String] {
    let files = FileManager.default
    let nameFile = wireguard.appendingPathComponent(name + ".name")
    guard let content = try? String(contentsOf: nameFile, encoding: .utf8) else { return [] }
    var actions: [String] = []
    let interface = content.trimmingCharacters(in: .whitespacesAndNewlines)
    if isInterfaceName(interface) {
        let socket = wireguard.appendingPathComponent(interface + ".sock")
        if (try? files.removeItem(at: socket)) != nil {
            actions.append("stopped leftover WireGuard interface " + interface)
        }
    }
    try? files.removeItem(at: nameFile)
    return actions
}

private func isRealDirectory(_ url: URL) -> Bool {
    let type = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType
    return type == .typeDirectory
}

private func suffix(of name: String, after prefix: String) -> String? {
    name.hasPrefix(prefix) ? String(name.dropFirst(prefix.count)) : nil
}

/// mktemp(1) replaces each X of the template with a letter or a digit.
private func isTemporarySuffix(_ text: String) -> Bool {
    text.count == 8 && text.unicodeScalars.allSatisfy(isASCIIAlphanumeric)
}

private func isInterfaceName(_ text: String) -> Bool {
    guard text.hasPrefix("utun"), (5...9).contains(text.count) else { return false }
    return text.dropFirst(4).unicodeScalars.allSatisfy { ("0"..."9").contains($0) }
}

private func isASCIIAlphanumeric(_ scalar: Unicode.Scalar) -> Bool {
    switch scalar {
    case "a"..."z", "A"..."Z", "0"..."9": return true
    default: return false
    }
}
