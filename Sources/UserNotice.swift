import Foundation

// What VARCO tells the user through Notification Centre, and when. Foundation only, so
// that Tests/InterfaceCheck.swift can compile this file; Sources/Notifier.swift posts.

struct UserNotice: Equatable {
    let title: String
    let body: String
    /// A later notice with the same identifier replaces this one in Notification Centre.
    let identifier: String

    /// The notice for a VPN session that has ended, or nil when there is nothing to
    /// tell: the user asked for the disconnect, or the session ended properly.
    ///
    /// `confirmed`: the tunnel was up at least once. `watching`: VARCO is the app in
    /// front. A connect that fails in front of the user is shown where they are
    /// looking, in the pane and the popover row of the profile; a tunnel that was up
    /// and went away is always worth a notice.
    static func sessionEnded(_ final: SessionStatus, asked: Bool, confirmed: Bool, watching: Bool, profile: String) -> UserNotice? {
        guard final.phase == .failed, !asked else { return nil }
        if watching && !confirmed { return nil }
        let title = confirmed ? profile + ": VPN disconnected" : profile + ": VPN connection failed"
        return UserNotice(title: title, body: final.message, identifier: "session")
    }

    /// A watched door that was open and no longer is.
    static func doorClosed(profile: String, id: UUID, detail: String) -> UserNotice {
        UserNotice(title: profile + ": the door closed", body: detail, identifier: "door-" + id.uuidString)
    }

    /// A door that VARCO was to open by itself, and could not.
    static func doorNotOpened(profile: String, id: UUID, detail: String) -> UserNotice {
        UserNotice(title: profile + ": the door could not be opened", body: detail, identifier: "door-" + id.uuidString)
    }
}
