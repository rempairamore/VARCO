import ServiceManagement

/// "Start VARCO at login": the app registered as a login item of the signed-in user
/// (SMAppService, macOS 13). macOS keeps the registration, so the state is always
/// asked, never stored by VARCO.
enum LoginItem {
    enum State: Equatable {
        case off
        case on
        /// Registered, but switched off by the user under Login Items in System Settings.
        case needsApproval
    }

    /// It asks the system: call it when a view appears or after a change, not from `body`.
    static var state: State {
        switch SMAppService.mainApp.status {
        case .enabled: return .on
        case .requiresApproval: return .needsApproval
        default: return .off
        }
    }

    static func set(_ on: Bool) throws {
        if on {
            try SMAppService.mainApp.register()
        } else {
            try SMAppService.mainApp.unregister()
        }
    }

    /// Opens System Settings → General → Login Items, where login items and background
    /// services such as the VPN service of VARCO are allowed.
    static func openSystemSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }
}
