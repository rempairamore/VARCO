import AppKit

/// The user closed the question about the login. Not an error: nothing is reported.
struct ConnectionCancelled: Error {}

/// The login of an OpenVPN profile for a Connect. (It was TerminalCredentials when the
/// login was typed into a Terminal window; nothing opens Terminal any more.)
enum LoginPrompt {
    /// The login in the form the service accepts: the username and the password, one
    /// line each. Asks in an alert for whichever of the two was not saved.
    /// The limits match Service/Credentials.swift.
    @MainActor static func payload(_ saved: VPNLogin) throws -> Data {
        var login = saved
        if login.username.isEmpty || login.password.isEmpty {
            let needName = login.username.isEmpty
            let prompt = NSAlert()
            prompt.messageText = needName ? "Enter your VPN username" : "Enter your VPN password"
            prompt.informativeText = "This value is used for this connection only."
            let field: NSTextField = needName ? NSTextField() : NSSecureTextField()
            field.frame = NSRect(x: 0, y: 0, width: 260, height: 24)
            prompt.accessoryView = field
            prompt.window.initialFirstResponder = field
            prompt.addButton(withTitle: "Connect")
            prompt.addButton(withTitle: "Cancel")
            NSApp.activate(ignoringOtherApps: true)
            guard prompt.runModal() == .alertFirstButtonReturn, !field.stringValue.isEmpty else {
                throw ConnectionCancelled()
            }
            if needName { login.username = field.stringValue } else { login.password = field.stringValue }
        }
        let fields = [login.username, login.password]
        guard fields.allSatisfy({ $0.utf8.count <= 255 }) else {
            throw Problem("The VPN username or password is too long.")
        }
        guard fields.allSatisfy({ $0.rangeOfCharacter(from: .controlCharacters) == nil }) else {
            throw Problem("The VPN username or password contains characters that cannot be used.")
        }
        return Data((fields.joined(separator: "\n") + "\n").utf8)
    }
}
