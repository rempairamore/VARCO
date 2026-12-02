import Foundation

@main
enum KeychainCheck {
    static func main() throws {
        let id = UUID(), service = UUID()
        defer { try? Vault.write(nil, for: id) }
        for login in [VPNLogin(username: "test user", password: ""),
                      VPNLogin(username: "", password: "dummy password"),
                      VPNLogin(username: "user", password: "quote \" à")] {
            try Vault.write(BoundLogin(service: service, login: login), for: id)
            let saved = try Vault.read(id)
            precondition(saved?.service == service && saved?.login == login)
        }
        try Vault.write(nil, for: id)
        let deleted = try Vault.read(id)
        precondition(deleted == nil)
        print("Keychain write, update, read and delete checks passed.")
    }
}
