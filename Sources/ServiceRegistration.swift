import Foundation

/// What macOS says about the VPN service the package installs.
enum ServiceState: Equatable {
    case ready
    /// This is not the copy of VARCO the package installed.
    case otherCopy
    /// The package was never installed, or its service was removed.
    case notInstalled
    /// Installed, but macOS does not run it: it is switched off under Login Items, or
    /// the installation did not complete. `detail` is the technical wording.
    case notRunning(detail: String)
    /// macOS runs a service, but not the one of this app: it does not accept the
    /// client of this copy of VARCO, or it answers with another version. Only the
    /// package installs the two together. `detail` is the technical wording.
    case otherBuild(detail: String)
    /// The package was installed while this app was running: the copy in memory is
    /// the old one, and only a restart of the app brings the new one.
    case appReplaced
    /// macOS did not answer in time.
    case noAnswer
    /// The service did not answer in time.
    case silent

    /// What the user reads.
    var message: String {
        switch self {
        case .ready:
            return "The VPN service is running."
        case .otherCopy:
            return "Open the installed copy of VARCO in Applications."
        case .notInstalled:
            return "The VPN service of VARCO is not installed. Install VARCO from its package."
        case .notRunning:
            return "macOS is not running the VPN service of VARCO. Allow VARCO under System Settings → General → Login Items, then try again. If VARCO is not listed there, install it again."
        case .otherBuild:
            return "The installed VPN service is from another build of VARCO than this app, so the two cannot work together. Install the VARCO package again."
        case .appReplaced:
            return "VARCO was updated while it was running. Quit VARCO and open it again."
        case .noAnswer:
            return "macOS did not answer when asked about the VARCO service. Try again in a moment."
        case .silent:
            return "The VPN service of VARCO did not answer. Try again in a moment. If it stays that way, restart the Mac."
        }
    }

    /// For the log.
    var detail: String? {
        switch self {
        case .notRunning(let detail), .otherBuild(let detail):
            return detail
        default:
            return nil
        }
    }

    /// Login Items in System Settings is where this can be put right.
    var canBeAllowed: Bool {
        if case .notRunning = self { return true }
        return false
    }
}

/// The question the app puts to the installed service itself, through vpn-launch
/// (`vpn-launch service-version`, Service/Client/main.swift). launchd only says that a
/// job is loaded. The service pins the code hash of the client it was built with, so
/// only an answer says that this app can use it.
enum ServiceCheck {
    /// The same words as `serviceVersionRequest` and `serviceRefusedExit` in
    /// Service/Protocol.swift, which the app does not compile. A check compares them.
    static let argument = "service-version"
    static let refusedExit: Int32 = 3

    /// What the result of the client means for an app whose own version is `expected`.
    /// `onDisk` is the version of the app bundle as it is installed now: when it is no
    /// longer the one this process started with, installing again would change nothing.
    static func state(exit: Int32, output: String, expected: String, onDisk: String? = nil) -> ServiceState {
        if let onDisk, !onDisk.isEmpty, onDisk != expected { return .appReplaced }
        let answer = output.trimmingCharacters(in: .whitespacesAndNewlines)
        if exit == refusedExit {
            return .otherBuild(detail: "The VPN service did not accept the client of this app (vpn-launch \(argument) exited with status \(exit)).")
        }
        guard exit == 0 else {
            return .otherBuild(detail: "vpn-launch \(argument) exited with status \(exit).")
        }
        guard answer == expected, !expected.isEmpty else {
            let theirs = answer.isEmpty ? "no version" : "version " + String(answer.prefix(40))
            let ours = expected.isEmpty ? "no version" : "version " + expected
            return .otherBuild(detail: "The VPN service answered with \(theirs); this app has \(ours).")
        }
        return .ready
    }
}

enum ServiceRegistration {
    /// Asks launchd for the system job, and then the service itself. It runs launchctl
    /// and vpn-launch and waits for them: call it away from the main thread.
    static func state() -> ServiceState {
        guard Bundle.main.bundleURL.standardizedFileURL.path == "/Applications/VARCO.app" else {
            return .otherCopy
        }
        let plist = "/Library/LaunchDaemons/local.varcovpn.tunnelservice.plist"
        guard FileManager.default.fileExists(atPath: plist) else { return .notInstalled }
        let result: CommandResult
        do {
            result = try command("/bin/launchctl", ["print", "system/local.varcovpn.tunnelservice"], timeout: 5)
        } catch {
            return .noAnswer
        }
        guard result.code == 0 else {
            return .notRunning(detail: "launchctl print system/local.varcovpn.tunnelservice exited with status \(result.code).")
        }
        return answer()
    }

    /// launchd has the job. Whether it is the service of this app is for the service
    /// to say: an app and a service from different builds cannot talk to each other.
    private static func answer() -> ServiceState {
        guard let client = Bundle.main.url(forAuxiliaryExecutable: "vpn-launch") else {
            return .otherBuild(detail: "vpn-launch is not in the app bundle.")
        }
        let result: CommandResult
        do {
            result = try command(client.path, [ServiceCheck.argument], timeout: 5)
        } catch is CommandTimeout {
            return .silent
        } catch {
            return .otherBuild(detail: "vpn-launch could not be started: " + error.localizedDescription)
        }
        // Bundle.main keeps the Info.plist it read at launch; the file says what is installed.
        let installed = NSDictionary(contentsOf: Bundle.main.bundleURL.appendingPathComponent("Contents/Info.plist")) as? [String: Any]
        return ServiceCheck.state(exit: result.code, output: result.output,
                                  expected: AppVersion.number(Bundle.main.infoDictionary),
                                  onDisk: installed.map(AppVersion.number))
    }
}
