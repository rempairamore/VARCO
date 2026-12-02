import Foundation
import Security

struct VPNLogin: Codable, Equatable {
    var username = ""
    var password = ""
    var isEmpty: Bool { username.isEmpty && password.isEmpty }
}

struct BoundLogin: Codable {
    let service: UUID?
    let login: VPNLogin
}

/// What saving an edited profile does with its login. Editing a profile does not show
/// the saved login, so keeping it needs nothing from the Keychain.
enum LoginChange: Equatable {
    case keep
    case replace(VPNLogin)
    case remove
}

/// What a `LoginChange` comes to for one profile, decided without reading the Keychain.
struct LoginPlan: Equatable {
    enum Step: Equatable {
        /// The Keychain is not touched.
        case nothing
        case write(VPNLogin)
        case delete
        /// The saved login was stored for a macOS VPN service by an older version. It
        /// is used only once the user saved the profile again (see AI.md), which
        /// stores it for the profile alone: the one step that reads the item.
        case rebind
    }
    /// The value of `Profile.usesKeychain` to save.
    let usesKeychain: Bool?
    let step: Step

    /// `saved`: the stored profile has a login. `bound`: that login still belongs to a
    /// macOS VPN service.
    static func make(_ change: LoginChange, kind: Kind, saved: Bool, bound: Bool) throws -> LoginPlan {
        guard kind == .openvpn else {
            // Only an OpenVPN profile has a login.
            return LoginPlan(usesKeychain: nil, step: .nothing)
        }
        switch change {
        case .keep:
            if saved && bound { return LoginPlan(usesKeychain: true, step: .rebind) }
            return LoginPlan(usesKeychain: saved ? true : nil, step: .nothing)
        case .replace(let login):
            guard !login.isEmpty else {
                throw Problem("Enter the new login, or keep the saved one.")
            }
            return LoginPlan(usesKeychain: true, step: .write(login))
        case .remove:
            return LoginPlan(usesKeychain: nil, step: saved ? .delete : .nothing)
        }
    }
}

/// What is known to be wrong with the saved login of a profile. Found when a connect
/// needed the login, never by opening Edit.
enum LoginIssue: Equatable {
    case unreadable
    case missing
    /// Saved for a macOS VPN service by an older version, and not confirmed since.
    case bound

    /// What Edit says about it.
    var advice: String {
        switch self {
        case .unreadable:
            return "The saved login could not be read from the Keychain. Enter it again here, or connect once more and allow access."
        case .missing:
            return "The saved login is no longer in the Keychain. Enter it again."
        case .bound:
            return "This login was saved for a macOS VPN service. Click Save to use it with this profile."
        }
    }
}

enum Vault {
    private static func key(_ profile: UUID) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "local.varcovpn.client.openvpn",
         kSecAttrAccount as String: profile.uuidString]
    }
    private static func check(_ status: OSStatus) throws {
        guard status == errSecSuccess else {
            throw Problem("Keychain: " + ((SecCopyErrorMessageString(status, nil) as String?) ?? String(status)))
        }
    }
    static func read(_ id: UUID) throws -> BoundLogin? {
        var query = key(id)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        try check(status)
        guard let bytes = result as? Data else { throw Problem("Could not read the Keychain item.") }
        guard let item = try? JSONDecoder().decode(BoundLogin.self, from: bytes) else {
            throw Problem("The Keychain item of this profile is not a login VARCO can read.")
        }
        return item
    }
    static func write(_ item: BoundLogin?, for id: UUID) throws {
        let query = key(id)
        guard let item else {
            let status = SecItemDelete(query as CFDictionary)
            if status != errSecItemNotFound { try check(status) }
            return
        }
        let data = try JSONEncoder().encode(item)
        let attributes = [kSecValueData as String: data]
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecSuccess { return }
        if status != errSecItemNotFound {
            // An item that cannot be updated, for instance one that cannot be read any
            // more, is replaced: the new login must not depend on the old one.
            let removed = SecItemDelete(query as CFDictionary)
            guard removed == errSecSuccess || removed == errSecItemNotFound else {
                try check(status)
                return
            }
        }
        var new = query
        new[kSecValueData as String] = data
        new[kSecAttrLabel as String] = "VARCO · OpenVPN"
        // The item goes to the login keychain, a file, where this attribute has no
        // effect: there the item is protected by its access list, which names the code
        // signature of this app. With the ad hoc signature of a local build that is the
        // hash of one build, so macOS asks again after VARCO was built anew (README).
        new[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        try check(SecItemAdd(new as CFDictionary, nil))
    }
}

