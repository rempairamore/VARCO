import Foundation

struct Problem: LocalizedError {
    let message: String
    init(_ text: String) { message = text }
    var errorDescription: String? { message }
}

enum Kind: String, Codable {
    case openvpn, wireguard, door
    var title: String {
        switch self { case .openvpn: return "OpenVPN"; case .wireguard: return "WireGuard"; case .door: return "Door knocking" }
    }
}

struct Profile: Identifiable, Codable, Hashable {
    var id = UUID()
    var name: String
    var sourcePath: String? = nil
    var path: String
    var kind: Kind
    var usesKeychain: Bool? = nil
    var systemService: UUID? = nil
    var knocking = false
    var host = ""
    var sequence = ""
    var interval = 200
    var pause = 500

    var checkHost: String?
    var checkPort: Int?
    var periodicChecks: Bool?
    // Older profiles always monitored after activation.
    var checksEnabled: Bool { periodicChecks ?? true }
    var checkMinutes: Int?
    var autoReopen: Bool?
    var openOnLaunch: Bool?
    /// The symbol the user chose for this profile, from `ProfileLook.icons`. Nil for
    /// a profile from before the choice existed: `ProfileLook.icon` picks one.
    var icon: String?
    /// The colour behind that symbol, from `ProfileLook.tints`. Nil: one is derived
    /// from the id (`ProfileLook.tint`).
    var tint: String?
    var targetHost: String { (checkHost ?? "").isEmpty ? host : (checkHost ?? host) }
    var probeArgs: [String] { [targetHost, String(checkPort ?? 0)] }

    /// The knock sequence as arguments for knock, after checking everything a knocking
    /// profile needs. The rules are the functions below, one per field, so that the
    /// editor (Sources/ProfileForm.swift) applies the same ones field by field.
    func ports() throws -> [String] {
        if let problem = Profile.nameProblem(name) { throw Problem(problem) }
        guard knocking else { return [] }
        if let problem = Profile.hostProblem(host) { throw Problem(problem) }
        guard Profile.portRange.contains(checkPort ?? 0) else {
            throw Problem("Set a protected TCP check port (1–65535) in Edit profile.")
        }
        if let problem = Profile.checkHostProblem(targetHost) { throw Problem(problem) }
        if kind == .door && checksEnabled && !Profile.minuteRange.contains(checkMinutes ?? 5) {
            throw Problem("Choose a check interval from 1 to 10080 minutes.")
        }
        guard Profile.delayRange.contains(interval), Profile.delayRange.contains(pause) else {
            throw Problem("Use delays of 0–60000 ms.")
        }
        return try Profile.knockSequence(sequence)
    }

    static let portRange = 1...65535
    static let delayRange = 0...60000
    static let minuteRange = 1...10080

    static func nameProblem(_ name: String) -> String? {
        name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Enter a profile name." : nil
    }

    /// The host the knock is sent to. It becomes an argument of knock.
    static func hostProblem(_ host: String) -> String? {
        guard host.range(of: #"^[a-zA-Z0-9:][a-zA-Z0-9.:%_-]*$"#, options: .regularExpression) != nil,
              !host.contains(where: { $0.isWhitespace }), host.utf8.count <= 253 else {
            return "Enter a valid hostname or IP address."
        }
        return nil
    }

    /// The host whose port is checked. It becomes an argument of nc.
    static func checkHostProblem(_ target: String) -> String? {
        guard !target.hasPrefix("-"), target.utf8.count <= 253,
              target.range(of: #"^[a-zA-Z0-9:.%_-]+$"#, options: .regularExpression) != nil,
              !target.contains(where: { $0.isWhitespace }) else { return "Invalid check host." }
        return nil
    }

    /// Reads a knock sequence such as `1234:tcp, 5678:udp` into the form knock takes.
    static func knockSequence(_ sequence: String) throws -> [String] {
        let entries = sequence.lowercased().split { $0 == "," || $0.isWhitespace }
        guard !entries.isEmpty else { throw Problem("Enter the ports to knock, such as 1234:tcp, 5678:udp.") }
        guard entries.count <= 64 else { throw Problem("Use at most 64 ports.") }
        return try entries.map {
            let parts = $0.split(separator: ":", omittingEmptySubsequences: false)
            guard parts.count <= 2, let port = UInt16(parts[0]), port > 0,
                  parts.count == 1 || ["tcp", "udp"].contains(String(parts[1])) else {
                throw Problem("Invalid port: \($0). Use a value such as 1234:tcp or 1234:udp.")
            }
            return "\(port):" + (parts.count == 1 ? "tcp" : String(parts[1]))
        }
    }

    /// True when the two differ in nothing but how the profile is shown: its name,
    /// icon and colour. The only change that is safe while a session started from this
    /// profile is running.
    func differsOnlyInAppearance(from other: Profile) -> Bool {
        var renamed = other
        renamed.name = name
        renamed.icon = icon
        renamed.tint = tint
        return renamed == self
    }
}

extension Profile {
    /// Reads a profile from the list file. Only what identifies a profile is required:
    /// its `id` and its `kind`. Every other field falls back to the value a new profile
    /// has, so that a record written by another version, or edited by hand, still loads.
    /// (An initialiser in an extension leaves the memberwise one in place.)
    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        id = try fields.decode(UUID.self, forKey: .id)
        kind = try fields.decode(Kind.self, forKey: .kind)
        name = try fields.decodeIfPresent(String.self, forKey: .name) ?? "Unnamed profile"
        path = try fields.decodeIfPresent(String.self, forKey: .path) ?? ""
        sourcePath = try fields.decodeIfPresent(String.self, forKey: .sourcePath)
        usesKeychain = try fields.decodeIfPresent(Bool.self, forKey: .usesKeychain)
        systemService = try fields.decodeIfPresent(UUID.self, forKey: .systemService)
        knocking = try fields.decodeIfPresent(Bool.self, forKey: .knocking) ?? false
        host = try fields.decodeIfPresent(String.self, forKey: .host) ?? ""
        sequence = try fields.decodeIfPresent(String.self, forKey: .sequence) ?? ""
        interval = try fields.decodeIfPresent(Int.self, forKey: .interval) ?? 200
        pause = try fields.decodeIfPresent(Int.self, forKey: .pause) ?? 500
        checkHost = try fields.decodeIfPresent(String.self, forKey: .checkHost)
        checkPort = try fields.decodeIfPresent(Int.self, forKey: .checkPort)
        periodicChecks = try fields.decodeIfPresent(Bool.self, forKey: .periodicChecks)
        checkMinutes = try fields.decodeIfPresent(Int.self, forKey: .checkMinutes)
        autoReopen = try fields.decodeIfPresent(Bool.self, forKey: .autoReopen)
        openOnLaunch = try fields.decodeIfPresent(Bool.self, forKey: .openOnLaunch)
        icon = try fields.decodeIfPresent(String.self, forKey: .icon)
        tint = try fields.decodeIfPresent(String.self, forKey: .tint)
    }
}

struct CommandResult {
    var code: Int32
    var output: String
}

/// A command that did not finish in the time it was given, and was stopped.
struct CommandTimeout: LocalizedError {
    let executable: String
    let seconds: TimeInterval
    var errorDescription: String? {
        "\((executable as NSString).lastPathComponent) did not answer within \(Int(seconds.rounded(.up))) seconds."
    }
}

/// What a command printed so far, collected while it runs.
private final class CommandOutput {
    private let lock = NSLock()
    private var data = Data()
    /// Signalled when the pipe reached its end.
    let ended = DispatchSemaphore(value: 0)

    func append(_ chunk: Data) {
        lock.lock()
        data.append(chunk)
        lock.unlock()
    }

    var collected: Data {
        lock.lock()
        defer { lock.unlock() }
        return data
    }
}

/// Runs a command and returns its exit status and standard output. It blocks the
/// calling thread, for `timeout` seconds at most: call it away from the main thread.
/// A command that is still running then is stopped and `CommandTimeout` is thrown.
func command(_ executable: String, _ arguments: [String], timeout: TimeInterval = 30) throws -> CommandResult {
    let process = Process(), pipe = Pipe()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    process.standardOutput = pipe
    process.standardError = FileHandle.nullDevice
    process.standardInput = FileHandle.nullDevice
    let exited = DispatchSemaphore(value: 0)
    process.terminationHandler = { _ in exited.signal() }
    // Read while the command runs, so that a full pipe cannot hold it.
    let output = CommandOutput()
    let reader = pipe.fileHandleForReading
    reader.readabilityHandler = { handle in
        let chunk = handle.availableData
        if chunk.isEmpty {
            handle.readabilityHandler = nil
            output.ended.signal()
        } else {
            output.append(chunk)
        }
    }
    do { try process.run() } catch {
        reader.readabilityHandler = nil
        throw error
    }
    if exited.wait(timeout: .now() + timeout) == .timedOut {
        process.terminate()
        if exited.wait(timeout: .now() + 2) == .timedOut { kill(process.processIdentifier, SIGKILL) }
        reader.readabilityHandler = nil
        throw CommandTimeout(executable: executable, seconds: timeout)
    }
    // A process the command left behind may keep the pipe open: do not wait for it.
    _ = output.ended.wait(timeout: .now() + 2)
    reader.readabilityHandler = nil
    return CommandResult(code: process.terminationStatus, output: String(decoding: output.collected, as: UTF8.self))
}

struct Installation {
    var brew = ""
    var versions: [String: String] = [:]
    var binaries: [String: String] = [:]
    static let packages = ["openvpn", "wireguard-tools", "wireguard-go", "knock"]
    /// The programs VARCO runs from Homebrew itself. The VPN engines run from the
    /// packaged runtime: for them only the installed version is asked.
    static let files = ["knock": ["bin/knock"]]
    func ready(_ pkg: String) -> Bool {
        versions[pkg] != nil && (Self.files[pkg] ?? []).allSatisfy { binaries[($0 as NSString).lastPathComponent] != nil }
    }
    /// Asks Homebrew what is installed. It runs brew several times, each of which can
    /// take seconds, so the whole scan has `limit` seconds: a brew that hangs ends the
    /// scan with an error instead of leaving it running for ever.
    static func scan(_ custom: String, limit: TimeInterval = 45) throws -> Installation {
        let deadline = Date().addingTimeInterval(limit)
        var result = Installation()
        let candidates = custom.isEmpty ? ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"] : [custom]
        guard let brew = candidates.first(where: { $0.hasPrefix("/") && FileManager.default.isExecutableFile(atPath: $0) }) else {
            throw Problem("Homebrew was not found. Check the path to brew.")
        }
        func query(_ args: [String]) throws -> String {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { throw CommandTimeout(executable: brew, seconds: limit) }
            let r: CommandResult
            do { r = try command(brew, args, timeout: remaining) } catch is CommandTimeout {
                throw Problem("Homebrew did not answer within \(Int(limit)) seconds. Run brew in Terminal to see why, then check again.")
            }
            guard r.code == 0 else { throw Problem("Homebrew could not complete the check.") }
            return r.output.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        result.brew = brew
        let installed = try query(["list", "--formula", "--versions"])
        for line in installed.components(separatedBy: .newlines) {
            let fields = line.split(separator: " ").map(String.init)
            guard let key = fields.first, fields.count > 1, Self.packages.contains(key) else { continue }
            result.versions[key] = fields.dropFirst().joined(separator: ", ")
            guard let files = Self.files[key] else { continue }
            let root = try query(["--prefix", key])
            for file in files {
                let full = root + "/" + file
                if FileManager.default.isExecutableFile(atPath: full) { result.binaries[(file as NSString).lastPathComponent] = full }
            }
        }
        return result
    }
}
