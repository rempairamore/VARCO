import Foundation

/// What the profile editor holds while the user types, and what is wrong with it field
/// by field. Foundation only, so that Tests/InterfaceCheck.swift can compile it without
/// the app. The rules themselves are the ones of `Profile.ports()` in Core.swift.
struct ProfileForm: Equatable {
    /// The fields of the editor, in the order in which the form shows them.
    enum Field: Hashable {
        case name, username, password, host, checkHost, port, sequence, interval, pause, minutes
    }

    /// Why a field keeps the profile from being saved.
    struct Issue: Equatable {
        let message: String
        /// The field is empty. The editor says so quietly until the user has been there.
        let missing: Bool
    }

    var profile: Profile
    /// The numbers as they are typed.
    var port: String
    var interval: String
    var pause: String
    var minutes: String

    init(_ profile: Profile) {
        self.profile = profile
        port = profile.checkPort.map { String($0) } ?? ""
        interval = String(profile.interval)
        pause = String(profile.pause)
        minutes = String(profile.checkMinutes ?? 5)
    }

    private static func trimmed(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A whole number in the range, written with digits only.
    static func number(_ text: String, in range: ClosedRange<Int>) -> Int? {
        let digits = trimmed(text)
        guard !digits.isEmpty, digits.utf8.allSatisfy({ (48...57).contains($0) }),
              let value = Int(digits), range.contains(value) else { return nil }
        return value
    }

    private static func numberIssue(_ text: String, in range: ClosedRange<Int>, label: String) -> Issue? {
        if number(text, in: range) != nil { return nil }
        return Issue(message: "\(label) must be a whole number from \(range.lowerBound) to \(range.upperBound).",
                     missing: trimmed(text).isEmpty)
    }

    /// Every field that keeps the profile from being saved. The login fields are not
    /// here: what they need depends on the saved login (see `loginIssue`).
    var issues: [Field: Issue] {
        var found: [Field: Issue] = [:]
        let name = ProfileForm.trimmed(profile.name)
        if let problem = Profile.nameProblem(name) {
            found[.name] = Issue(message: problem, missing: true)
        }
        if profile.knocking {
            let host = ProfileForm.trimmed(profile.host)
            if let problem = Profile.hostProblem(host) {
                found[.host] = Issue(message: problem, missing: host.isEmpty)
            }
            let checkHost = ProfileForm.trimmed(profile.checkHost ?? "")
            if !checkHost.isEmpty, Profile.checkHostProblem(checkHost) != nil {
                found[.checkHost] = Issue(message: "Enter a valid hostname or IP address, or leave this empty to check the knock host.", missing: false)
            }
            found[.port] = ProfileForm.numberIssue(port, in: Profile.portRange, label: "The check port")
            let sequence = ProfileForm.trimmed(profile.sequence)
            do {
                _ = try Profile.knockSequence(sequence)
            } catch {
                found[.sequence] = Issue(message: error.localizedDescription, missing: sequence.isEmpty)
            }
            found[.interval] = ProfileForm.numberIssue(interval, in: Profile.delayRange, label: "The delay between ports")
            found[.pause] = ProfileForm.numberIssue(pause, in: Profile.delayRange, label: "The delay after knocking")
        }
        if profile.kind == .door && profile.checksEnabled {
            found[.minutes] = ProfileForm.numberIssue(minutes, in: Profile.minuteRange, label: "The check interval")
        }
        return found
    }

    /// The profile to save: names and hosts without the spaces around them and the
    /// numbers read. Nil while a field has an issue.
    var result: Profile? {
        guard issues.isEmpty else { return nil }
        var edited = profile
        edited.name = ProfileForm.trimmed(profile.name)
        if edited.knocking {
            edited.host = ProfileForm.trimmed(profile.host)
            // An empty check host stays as it was stored, nil or empty: both mean the
            // knock host, and a profile must not look changed because of it.
            if let checkHost = profile.checkHost { edited.checkHost = ProfileForm.trimmed(checkHost) }
            edited.sequence = ProfileForm.trimmed(profile.sequence)
            edited.checkPort = ProfileForm.number(port, in: Profile.portRange)
            edited.interval = ProfileForm.number(interval, in: Profile.delayRange) ?? edited.interval
            edited.pause = ProfileForm.number(pause, in: Profile.delayRange) ?? edited.pause
        }
        if edited.kind == .door && edited.checksEnabled {
            edited.checkMinutes = ProfileForm.number(minutes, in: Profile.minuteRange)
        }
        return edited
    }

    /// What is wrong with one field of a login that is being typed, or nil. The limits
    /// are the ones a Connect applies (LoginPrompt.payload and the service).
    static func loginIssue(_ value: String) -> Issue? {
        if value.utf8.count > 255 {
            return Issue(message: "This is too long for a VPN login (255 bytes at most).", missing: false)
        }
        if value.rangeOfCharacter(from: .controlCharacters) != nil {
            return Issue(message: "This contains characters that cannot be used in a VPN login.", missing: false)
        }
        return nil
    }
}
