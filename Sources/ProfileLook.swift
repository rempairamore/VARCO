import Foundation

/// How a profile is shown in the popover and in the profiles window: a symbol the user
/// chose (home, office, server…) on a disc of a colour the user chose, and the symbol
/// of its kind. Names only, Foundation only, so that Tests/InterfaceCheck.swift checks
/// the catalogue; the colours themselves are in Sources/ProfileBadge.swift.
enum ProfileLook {
    /// The symbols a profile can have, in the order of the editor. SF Symbols names,
    /// all available on macOS 13.
    static let icons = [
        "house.fill", "building.2.fill", "briefcase.fill", "building.columns.fill",
        "server.rack", "externaldrive.fill", "cloud.fill", "globe",
        "desktopcomputer", "laptopcomputer", "cpu.fill", "network",
        "lock.fill", "key.fill", "airplane", "cup.and.saucer.fill",
        "graduationcap.fill", "cart.fill", "gamecontroller.fill", "star.fill",
    ]

    /// The colours a profile can have, in the order of the editor. Each name is one
    /// system colour in Sources/ProfileBadge.swift.
    static let tints = ["blue", "teal", "green", "yellow", "orange", "red", "pink", "purple", "indigo", "graphite"]

    /// The symbol of the profile: the one chosen, or one that suits its kind.
    static func icon(_ profile: Profile) -> String {
        if let icon = profile.icon, icons.contains(icon) { return icon }
        return profile.kind == .door ? "server.rack" : "globe"
    }

    /// The colour of the profile: the one chosen, or one that follows from its id, so
    /// that profiles from before the choice existed differ from each other and keep
    /// their colour from one launch to the next.
    static func tint(_ profile: Profile) -> String {
        if let tint = profile.tint, tints.contains(tint) { return tint }
        let bytes = withUnsafeBytes(of: profile.id.uuid) { Array($0) }
        let sum = bytes.reduce(0) { $0 + Int($1) }
        // Graphite is left for those who choose it.
        return tints[sum % (tints.count - 1)]
    }

    /// The SF Symbol of a knocking profile. A VPN has the mark of its protocol instead
    /// (Sources/ProtocolMarks.swift).
    static let doorSymbol = "door.left.hand.closed"

    /// The colour of the knock button of a door.
    enum Knock: Equatable {
        /// Closed, or not known to be open: knocking opens it.
        case closed
        /// A check or a knock is running.
        case busy
        /// Found open.
        case open
    }

    /// What the knock button of a door shows. `status` is the state of its monitor
    /// (`inactive` without one), `lastOpen` whether the last round found it open.
    /// A watched door shows what its monitor last found; a door nobody watches shows
    /// how its last "Open now" ended.
    static func knock(watched: Bool, status: DoorAccess, lastOpen: Bool?) -> Knock {
        if status == .checking { return .busy }
        if watched { return status == .open ? .open : .closed }
        return lastOpen == true ? .open : .closed
    }
}

/// The pages of a section of the popover: six profiles each.
enum Paging {
    static let perPage = 6

    /// How many pages `count` profiles take; one when there are none.
    static func pages(_ count: Int) -> Int { max(1, (count + perPage - 1) / perPage) }

    /// A page that exists: the list may have become shorter since it was chosen.
    static func clamp(_ page: Int, count: Int) -> Int { min(max(page, 0), pages(count) - 1) }

    /// The indices of the profiles on a page.
    static func range(_ page: Int, count: Int) -> Range<Int> {
        let start = clamp(page, count: count) * perPage
        return start..<min(start + perPage, count)
    }

    /// The page on which the profile at `index` is.
    static func page(of index: Int) -> Int { max(index, 0) / perPage }
}
